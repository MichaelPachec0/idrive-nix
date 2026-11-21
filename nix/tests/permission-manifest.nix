{ pkgs, nixosModule, idrive-client }:

# The client restores everything as 0777 root:root and drops symlinks, as seen
# against the real service. That result is imitated here so the tools can be
# tested without an account.
pkgs.testers.runNixOSTest {
  name = "idrive-permission-manifest";

  nodes.machine = { ... }: {
    imports = [ nixosModule ];
    virtualisation.diskSize = 4096;
    users.users.alice.isNormalUser = true;
    # A disk that is not there, with its mount point as the tree.
    virtualisation.fileSystems."/srv/away" = { device = "tmpfs"; fsType = "tmpfs"; options = [ "noauto" ]; };
    systemd.tmpfiles.rules = [ "d /srv/away 0755 root root -" ];
    services.idrive = {
      enable = true;
      acceptTerms = true;
      package = idrive-client;
      timeZone = "Etc/UTC";
      permissionManifest.paths = [ "/srv/tree" "/srv/not-plugged-in" "/srv/away" ];
    };
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    machine.succeed(
        "mkdir -p /srv/tree/sub/deep",
        "echo secret > /srv/tree/sub/private.txt",
        "chown alice:users /srv/tree/sub/private.txt",
        "chmod 600 /srv/tree/sub/private.txt",
        "chown alice:users /srv/tree/sub/deep",
        "chmod 750 /srv/tree/sub/deep",
        "echo run > /srv/tree/tool",
        "chmod 4755 /srv/tree/tool",
        "ln -s sub/private.txt /srv/tree/link",
        "chown -h alice:users /srv/tree/link",
    )

    # A missing path must not fail the unit.
    machine.succeed("systemctl start idrive-permission-manifest.service")
    machine.succeed("systemctl list-timers | grep -q idrive-permission-manifest")
    assert machine.succeed("stat -c %a /srv/tree/.idrive-perms.acl").strip() == "600"
    assert machine.succeed("stat -c %a /srv/tree/.idrive-links").strip() == "600"

    # Owned by whoever has to read it for the backup.
    machine.succeed(
        "mkdir /srv/other",
        "idrive-save-permissions --owner alice:users /srv/other",
    )
    assert machine.succeed("stat -c %U /srv/other/.idrive-perms.acl").strip() == "alice"


    def restored(path):
        machine.succeed(
            f"rm -rf {path}",
            f"mkdir -p {path}",
            f"cp -r --no-preserve=all /srv/tree/. {path}/",
            f"rm -f {path}/link",
            f"chown -R root:root {path}",
            f"chmod -R 777 {path}",
        )


    def mode(path):
        return machine.succeed(f"stat -c '%a %U:%G' {path}").strip()


    # A world-reachable location is refused, and nothing is touched.
    restored("/srv/staging/tree")
    machine.fail("idrive-restore-permissions /srv/staging/tree")
    assert mode("/srv/staging/tree/sub/private.txt") == "777 root:root"

    # Nor can a user run it.
    machine.fail("su alice -s /bin/sh -c 'idrive-restore-permissions /srv/staging/tree'")

    # A closed directory is no help if a user can replace it.
    restored("/srv/open/closed/tree")
    machine.succeed("chmod 777 /srv/open", "chmod 700 /srv/open/closed")
    machine.fail("idrive-restore-permissions /srv/open/closed/tree")
    assert mode("/srv/open/closed/tree/sub/private.txt") == "777 root:root"

    # The default restore location, with the modes the client really leaves:
    # world writable from user_profile down, under the 0700 state directory.
    R = "/var/lib/idrive/user_profile/root/account/Restore_Data/tree"
    restored(R)
    machine.succeed("chmod 777 /var/lib/idrive/user_profile/root/account/Restore_Data")
    machine.succeed("chmod 777 /var/lib/idrive/user_profile/root/account")
    machine.succeed(f"idrive-restore-permissions {R}")
    assert mode(f"{R}/sub/private.txt") == "600 alice:users"
    assert mode(f"{R}/sub/deep") == "750 alice:users"
    assert machine.succeed(f"readlink {R}/link").strip() == "sub/private.txt"
    assert machine.succeed(f"stat -c %U {R}/link").strip() == "alice"
    # The record's own mode, since a restored one starts at 0777.
    assert mode(f"{R}/.idrive-perms.acl").startswith("600")
    # setuid is left out by default.
    assert mode(f"{R}/tool") == "755 root:root"

    restored(R)
    machine.succeed(f"idrive-restore-permissions --keep-special {R}")
    assert mode(f"{R}/tool") == "4755 root:root"

    # A file newer than the manifest is still 0777, which has to be loud.
    restored(R)
    machine.succeed(f"touch {R}/newer && chmod 777 {R}/newer")
    out = machine.fail(f"idrive-restore-permissions {R} 2>&1")
    assert "newer" in out, out

    # An owner with no account here is left as root by setfacl without a
    # word. Nothing is applied then, so that the run after the account is
    # made still finds the files looking restored.
    restored(R)
    machine.succeed(f"sed -i 's/^# owner: alice$/# owner: carol/' {R}/.idrive-perms.acl")
    out = machine.fail(f"idrive-restore-permissions {R} 2>&1")
    assert "owner carol" in out and "nothing was applied" in out, out
    assert mode(f"{R}/sub/private.txt") == "777 root:root", mode(f"{R}/sub/private.txt")
    machine.succeed(f"sed -i 's/^# owner: carol$/# owner: alice/' {R}/.idrive-perms.acl", f"idrive-restore-permissions {R}")
    assert mode(f"{R}/sub/private.txt") == "600 alice:users", mode(f"{R}/sub/private.txt")

    # --force gets past the location check.
    machine.succeed("idrive-restore-permissions --force /srv/staging/tree")
    assert mode("/srv/staging/tree/sub/private.txt") == "600 alice:users"

    # A record that reaches outside its tree is refused even with --force.
    # Every form has to name the real victim: a path that does not exist
    # fails by itself and would prove nothing. R is 8 directories deep.
    machine.succeed("touch /srv/victim && chmod 600 /srv/victim")
    up = "../" * 8
    dots = "\\\\056\\\\056/" * 8
    wrapped = "\\\\456\\\\456/" * 8
    wrapped_slash = "\\\\456\\\\456\\\\457" * 8
    headers = [
        f"# file: {up}srv/victim",
        "# file: /srv/victim",
        f"# file: ./a/../{up}srv/victim",
        f"# file: {dots}srv/victim",
        # setfacl keeps one byte of an escape, so these are ../ as well.
        f"# file: {wrapped}srv/victim",
        f"# file: {wrapped_slash}srv/victim",
        "# file: \\\\457srv/victim",
        "# file: a\\\\x/victim",
        f"#file: {up}srv/victim",
        f"  # file: {up}srv/victim",
    ]
    for header in headers:
        restored(R)
        # At the top, so a check that stops reading early would still see it,
        # and a check that skipped it would apply it.
        machine.succeed(
            f"printf '{header}\\n# owner: alice\\n# group: users\\n"
            f"user::rwx\\ngroup::rwx\\nother::rwx\\n\\n' > /tmp/evil",
            f"cat /tmp/evil {R}/.idrive-perms.acl > /tmp/evil2",
            f"cp /tmp/evil2 {R}/.idrive-perms.acl",
        )
        out = machine.fail(f"idrive-restore-permissions --force {R} 2>&1")
        assert "malformed, refusing" in out, f"{header}: {out}"
        assert mode("/srv/victim") == "600 root:root", header

    # A carriage return that setfacl would drop, hiding the "..".
    restored(R)
    machine.succeed(
        "printf '# file: ..\\r\\n# owner: alice\\n# group: users\\n"
        "user::rwx\\ngroup::rwx\\nother::rwx\\n\\n' > /tmp/evil",
        f"cat /tmp/evil {R}/.idrive-perms.acl > /tmp/evil2",
        f"cp /tmp/evil2 {R}/.idrive-perms.acl",
    )
    out = machine.fail(f"idrive-restore-permissions --force {R} 2>&1")
    assert "malformed, refusing" in out, out

    # The same for the link list.
    restored(R)
    machine.succeed(f"printf '{up}srv/planted\\0/etc/shadow\\0root:root\\0' > {R}/.idrive-links")
    out = machine.fail(f"idrive-restore-permissions --force {R} 2>&1")
    assert "link list names a path outside" in out, out
    machine.fail("test -L /srv/planted")

    # A link list that is itself a link is not followed.
    restored(R)
    machine.succeed("echo keep > /srv/aimed && chmod 644 /srv/aimed", f"ln -sfn /srv/aimed {R}/.idrive-links")
    machine.fail(f"idrive-restore-permissions {R}")
    assert mode("/srv/aimed").startswith("644")

    # Records that pass every text check and still point outside: through a
    # symlink the restored tree already holds, and through one an earlier link
    # record creates. Only the mount namespace stops these.
    restored(R)
    machine.succeed(
        "mkdir -p /srv/outside && touch /srv/outside/victim && chmod 600 /srv/outside/victim",
        f"ln -s /srv/outside {R}/door",
        "printf '# file: door/victim\\n# owner: alice\\n# group: users\\n"
        "user::rwx\\ngroup::rwx\\nother::rwx\\n\\n' > /tmp/evil",
        f"cat /tmp/evil {R}/.idrive-perms.acl > /tmp/evil2",
        f"cp /tmp/evil2 {R}/.idrive-perms.acl",
    )
    machine.execute(f"idrive-restore-permissions {R}")
    assert mode("/srv/outside/victim") == "600 root:root"
    # The rest of the record still applied.
    assert mode(f"{R}/sub/private.txt") == "600 alice:users"

    restored(R)
    machine.succeed(
        f"printf 'way\\0/srv/outside\\0root:root\\0way/planted\\0/etc/shadow\\0alice:users\\0' > {R}/.idrive-links"
    )
    machine.execute(f"idrive-restore-permissions {R}")
    machine.fail("test -e /srv/outside/planted || test -L /srv/outside/planted")

    # A user who owns a recorded tree cannot aim the root writer elsewhere.
    machine.succeed(
        "mkdir -p /srv/tree/sub/deep/x /srv/aim",
        "ln -s /srv/aim /srv/tree/.idrive-links.new",
        "rm -f /srv/tree/.idrive-links && ln -s /srv/aim /srv/tree/.idrive-links",
        "systemctl start idrive-permission-manifest.service",
        "test -z \"$(ls -A /srv/aim)\"",
        "test -f /srv/tree/.idrive-links && test ! -L /srv/tree/.idrive-links",
        "rm /srv/tree/.idrive-links.new",
    )
    # And the unit can write nowhere but the trees.
    machine.succeed(
        "systemctl show idrive-permission-manifest -p ProtectSystem --value | grep -qx strict"
    )

    # A restored tree is not recorded before its own record has been
    # applied: everything in it is 0777 root, and that would replace the
    # record that says what it should be.
    restored(R)
    kept = machine.succeed(f"sha256sum < {R}/.idrive-perms.acl")
    out = machine.fail(f"idrive-save-permissions {R} 2>&1")
    assert "has not been applied" in out, out
    assert machine.succeed(f"sha256sum < {R}/.idrive-perms.acl") == kept

    # Nor is a tree whose filesystem is away: what is at its path then is
    # the empty directory underneath.
    kept = machine.succeed("sha256sum < /srv/tree/.idrive-perms.acl")
    machine.succeed("echo /srv > /tmp/absent")
    out = machine.succeed("idrive-save-permissions --absent-list /tmp/absent -- /srv/tree 2>&1")
    assert "/srv is not mounted" in out, out
    assert machine.succeed("sha256sum < /srv/tree/.idrive-perms.acl") == kept
    # Or a tree with such a filesystem inside it: the record would lose
    # everything that was on it.
    machine.succeed("echo /srv/tree/sub > /tmp/absent")
    out = machine.succeed("idrive-save-permissions --absent-list /tmp/absent -- /srv/tree 2>&1")
    assert "inside it, is not mounted" in out, out
    assert machine.succeed("sha256sum < /srv/tree/.idrive-perms.acl") == kept
    machine.succeed(": > /tmp/absent", "idrive-save-permissions --absent-list /tmp/absent -- /srv/tree")

    # The unit works that out by itself, and from outside its own mount
    # namespace, where the tree is a mount point whether the disk is there
    # or not.
    machine.fail("mountpoint -q /srv/away")
    machine.succeed("systemctl start idrive-permission-manifest.service")
    machine.fail("test -e /srv/away/.idrive-perms.acl")
    assert "/srv/away is not mounted" in machine.succeed(
        "journalctl -u idrive-permission-manifest -b --no-pager -o cat"
    )
    machine.succeed("mount /srv/away", "systemctl start idrive-permission-manifest.service")
    machine.succeed("test -s /srv/away/.idrive-perms.acl")

    # One file restored in place, into a tree whose record survived: it is
    # root's and open to all, and the record says otherwise. That record is
    # kept, since it is what can put the file right.
    kept = machine.succeed("sha256sum < /srv/tree/.idrive-perms.acl")
    machine.succeed(
        "rm /srv/tree/sub/private.txt && echo secret > /srv/tree/sub/private.txt",
        "chown root:root /srv/tree/sub/private.txt && chmod 777 /srv/tree/sub/private.txt",
    )
    machine.fail("systemctl start idrive-permission-manifest.service")
    journal = machine.succeed("journalctl -u idrive-permission-manifest -b --no-pager -o cat")
    assert "sub/private.txt" in journal and "Keeping the old record" in journal, journal
    assert machine.succeed("sha256sum < /srv/tree/.idrive-perms.acl") == kept
    machine.succeed("idrive-restore-permissions --force /srv/tree")
    assert mode("/srv/tree/sub/private.txt") == "600 alice:users", mode("/srv/tree/sub/private.txt")
    # Run on a tree in use, it leaves the special bits there alone.
    assert mode("/srv/tree/tool") == "4755 root:root", mode("/srv/tree/tool")
    # A file the record gives to root, replaced by its directory's owner with
    # a setuid program of their own: it must not come out root's and setuid.
    machine.succeed(
        "mkdir /srv/tree/hers && install -m 755 ${pkgs.coreutils}/bin/id /srv/tree/hers/prog && chown alice /srv/tree/hers",
        "idrive-save-permissions /srv/tree",
        "rm /srv/tree/hers/prog && install -o alice -m 4755 ${pkgs.coreutils}/bin/id /srv/tree/hers/prog",
    )
    # And a file of root's, moved by her onto a name the record gives to her,
    # must not become hers.
    machine.succeed(
        "install -o alice -m 644 /dev/null /srv/tree/hers/mine",
        "idrive-save-permissions /srv/tree",
        "rm /srv/tree/hers/mine && install -m 600 /dev/null /srv/tree/hers/mine",
    )
    out = machine.succeed("idrive-restore-permissions --force /srv/tree 2>&1")
    assert "do not look restored" in out, out
    got = mode("/srv/tree/hers/prog")
    assert got == "4755 alice:root", got
    got = mode("/srv/tree/hers/mine")
    assert got == "600 root:root", got
    machine.succeed("rm -r /srv/tree/hers", "idrive-save-permissions /srv/tree")
    # The test has started the unit more often than systemd lets a unit be
    # started in ten seconds.
    machine.succeed("systemctl reset-failed idrive-permission-manifest.service")
    machine.succeed("systemctl start idrive-permission-manifest.service")
    # Unless that is how the file is meant to be, said once by hand.
    machine.succeed("touch /srv/tree/open && chmod 777 /srv/tree/open")
    machine.fail("idrive-save-permissions /srv/tree")
    machine.succeed("idrive-save-permissions --accept-open /srv/tree", "idrive-save-permissions /srv/tree")
    machine.succeed("rm /srv/tree/open", "idrive-save-permissions /srv/tree")
    # A directory root made open to all is not a restored file, nor a sign
    # of one.
    machine.succeed("mkdir -m 777 /srv/tree/dropbox", "idrive-save-permissions /srv/tree")
    machine.succeed("rmdir /srv/tree/dropbox", "idrive-save-permissions /srv/tree")

    # A tree emptied of all but its record: the record is kept. Losing a
    # part of it, however large, is ordinary.
    machine.succeed(
        "mkdir -p /srv/big/keep && for i in $(seq 1 40); do touch /srv/big/f$i; done; touch /srv/big/keep/one",
        "idrive-save-permissions /srv/big",
        "rm /srv/big/f*", "idrive-save-permissions /srv/big",
    )
    kept = machine.succeed("sha256sum < /srv/big/.idrive-perms.acl")
    machine.succeed("rm -r /srv/big/keep")
    out = machine.fail("idrive-save-permissions /srv/big 2>&1")
    assert "is empty and its record lists 2 entries" in out, out
    assert machine.succeed("sha256sum < /srv/big/.idrive-perms.acl") == kept
    machine.succeed("idrive-save-permissions --accept-empty /srv/big", "idrive-save-permissions /srv/big")

    # Restored into a setgid directory a file takes the directory's group,
    # not root's. It is as open as any other restored file.
    machine.succeed(
        "mkdir -m 2775 /srv/tree/shared && chgrp users /srv/tree/shared && install -o alice -g users -m 660 /dev/null /srv/tree/shared/pay",
        "idrive-save-permissions /srv/tree",
        "rm /srv/tree/shared/pay && install -m 777 /dev/null /srv/tree/shared/pay",
    )
    assert mode("/srv/tree/shared/pay") == "777 root:users", mode("/srv/tree/shared/pay")
    out = machine.fail("idrive-save-permissions /srv/tree 2>&1")
    assert "shared/pay" in out, out
    machine.succeed("rm -r /srv/tree/shared", "idrive-save-permissions /srv/tree")

    # A file with a second name is refused: that name may be outside the
    # tree, and what is set on it here would be set there.
    restored(R)
    machine.succeed(f"ln /srv/victim {R}/alias")
    out = machine.fail(f"idrive-restore-permissions {R} 2>&1")
    assert "hard links" in out and "./alias" in out, out
    assert mode("/srv/victim").startswith("600 root"), mode("/srv/victim")
    # A tree in use may have them, and its owner can say so.
    machine.succeed(f"rm {R}/alias && ln {R}/tool {R}/tool2")
    machine.fail(f"idrive-restore-permissions {R}")
    machine.succeed(f"idrive-restore-permissions --allow-hard-links {R} && rm {R}/tool2")

    # A file name with a space and an ordinary dot must still work, and one
    # with a backslash, which the record writes doubled.
    machine.succeed(
        "touch '/srv/tree/a b.txt' && chmod 640 '/srv/tree/a b.txt'",
        "mkdir '/srv/tree/back\\slash' && touch '/srv/tree/back\\slash/f' && chmod 640 '/srv/tree/back\\slash/f'",
        "systemctl start idrive-permission-manifest.service",
    )
    restored(R)
    machine.succeed(f"idrive-restore-permissions {R}")
    assert machine.succeed(f"stat -c %a '{R}/a b.txt'").strip() == "640"
    assert machine.succeed(f"stat -c %a '{R}/back\\slash/f'").strip() == "640"
  '';
}
