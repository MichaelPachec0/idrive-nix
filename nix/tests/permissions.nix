{ pkgs, nixosModule, idrive-client }:

pkgs.testers.runNixOSTest {
  name = "idrive-permissions";

  nodes.machine = { config, lib, pkgs, ... }: {
    imports = [ nixosModule ];
    virtualisation.diskSize = 4096;

    # A group the service user joins, owning data that is group-readable,
    # and a file readable only by root. The first is what supplementaryGroups
    # is for; the second is what readAllFiles is for.
    users.groups.backupdata = { };
    users.users.alice = { isNormalUser = true; };

    # A disk that can be taken away, and one that never shows up.
    virtualisation.fileSystems."/mnt/disk" = { device = "tmpfs"; fsType = "tmpfs"; options = [ "noauto" ]; };
    virtualisation.fileSystems."/mnt/gone" = {
      device = "/dev/disk/by-label/never-there";
      fsType = "ext4";
      options = [ "noauto" "nofail" "x-systemd.device-timeout=3s" ];
    };

    # Stands in for a running backup: it asks for the same views, so they
    # can be looked at for longer than a job without an account lasts.
    systemd.services.view-holder =
      let views = lib.filter (lib.hasSuffix ".mount") config.systemd.services.idrive-backup.wants;
      in {
        wants = views;
        after = views;
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };

    systemd.tmpfiles.rules = [
      "d /mnt/disk 0755 root root -"
      "d /mnt/gone 0755 root root -"
      "d /srv/vanishing 0755 root root -"
      "d /srv/shared 0750 root backupdata -"
      "f /srv/shared/groupreadable 0640 root backupdata - group-readable"
      "d /srv/secret 0700 root root -"
      "f /srv/secret/data 0600 root root - root-only"
      "d /srv/secret/sub 0700 root root -"
      "f /srv/secret/sub/deep 0600 root root - nested"
      # Another user's, behind a directory only they can enter: the view has
      # to get there on the two capabilities its mount is left with.
      "d /srv/secret/hers 0700 alice users -"
      "f /srv/secret/hers/note 0600 alice users - hers"
    ];

    services.idrive = {
      enable = true;
      acceptTerms = true;
      package = idrive-client;
      user = "idrive";
      group = "idrive";
      createUser = true;
      supplementaryGroups = [ "backupdata" ];
      readAllFiles = true;
      scheduledBackup.enable = true;
      umask = "0077";
      # The nested entry is covered by its parent's view. Mounting it too
      # used to fail the view service.
      backupPaths = [ "/srv/shared" "/srv/secret" "/srv/secret/sub" "/mnt/disk" "/mnt/gone" "/srv/vanishing" ];
      timeZone = "Etc/UTC";
    };
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # createUser actually created the account. Without this the unit fails
    # to start with a bare "Failed to determine user credentials", which is
    # the footgun this option exists to remove.
    machine.succeed("id idrive")
    machine.succeed("id -gn idrive | grep -qx idrive")

    # supplementaryGroups reaches the ACCOUNT, not just the unit. The unit's
    # SupplementaryGroups sets the daemon process's supplementary GIDs
    # directly and never touches /etc/group, so on its own it would leave
    # the documented interactive path (sudo -u idrive idrive
    # --account-setting, which runs outside systemd) without the access the
    # daemon has. This assertion is what caught that: it fails if the module
    # only wires the unit.
    machine.succeed("id -Gn idrive | grep -qw backupdata")

    # With the timer there is no daemon: for a non-root user its scheduler
    # would exit at once anyway.
    machine.fail("systemctl cat idrive.service")

    # The units carry the wiring the options claim to produce.
    machine.succeed("systemctl show idrive-backup.service -p User --value | grep -qx idrive")
    machine.succeed(
        "systemctl show idrive-backup.service -p SupplementaryGroups --value | grep -qw backupdata"
    )
    machine.succeed("systemctl show idrive-backup.service -p UMask --value | grep -qx 0077")
    machine.succeed("systemctl list-timers --all | grep -q idrive-backup.timer")

    # The state directory is owned by the service user, not root, so the
    # prepare step and the client can both write it.
    machine.succeed("stat -c %U /var/lib/idrive | grep -qx idrive")

    # The documented first-run command, run as the service user rather than
    # as root, which is what the README tells an operator to do once user is
    # not root. Driven only as far as its own authentication menu; no
    # credentials are needed and none exist in CI.
    setup = machine.succeed(
        "runuser -u idrive -- timeout 300 idrive --account-setting < /dev/null 2>&1; true"
    )
    assert "Login using IDrive credentials" in setup, (
        f"idrive --account-setting as a non-root user never reached its login"
        f" prompt: {setup}"
    )

    # Only the client writes anything under user_profile/, and it keys the
    # profile by the invoking user. So this is the direct evidence that a
    # non-root client resolved its service path into stateDir rather than
    # into the read-only store or its own cwd, and that the state directory
    # is genuinely writable by that user. The daemon alone cannot produce
    # this: it exits at once for any user but root.
    machine.succeed("test -d /var/lib/idrive/user_profile/idrive")
    machine.succeed("stat -c %U /var/lib/idrive/user_profile/idrive | grep -qx idrive")

    # Now the part that matters: prove the view, rather than trusting that a
    # unit property implies an effect.
    #
    # Baseline. As the service user outside the units, a 0600 root-owned file
    # is unreadable and a 0700 root-owned directory is unsearchable. If these
    # ever start succeeding, the test below proves nothing.
    machine.fail("runuser -u idrive -- cat /srv/secret/data")
    machine.fail("runuser -u idrive -- ls /srv/secret")

    # A view is there only while something uses it, and what uses it also
    # brings up the disk under it.
    machine.fail("mountpoint -q /run/idrive-view/srv/secret")
    machine.succeed("systemctl start view-holder.service")
    machine.wait_until_succeeds("mountpoint -q /run/idrive-view/srv/secret")
    machine.succeed("mountpoint -q /run/idrive-view/srv/shared")
    machine.wait_until_succeeds("mountpoint -q /run/idrive-view/mnt/disk")
    machine.succeed("mountpoint -q /mnt/disk")

    # A view is never made over an empty mount point, which a backup would
    # take for the data. The disk that is not there gets none.
    machine.fail("mountpoint -q /run/idrive-view/mnt/gone")

    # Take the disk away and its view goes too.
    machine.succeed("touch /mnt/disk/on-disk", "systemctl stop mnt-disk.mount")
    machine.wait_until_fails("mountpoint -q /run/idrive-view/mnt/disk")
    machine.fail("test -e /mnt/disk/on-disk")

    # A directory swapped for a new one is seen by the next user of the view,
    # because that one gets a new view.
    machine.succeed(
        "systemctl stop view-holder.service",
        "mv /srv/shared /srv/shared.old",
        "install -d -m 0750 -g backupdata /srv/shared",
        "echo swapped > /srv/shared/new && chgrp backupdata /srv/shared/new && chmod 640 /srv/shared/new",
        "cp -a /srv/shared.old/groupreadable /srv/shared/",
    )
    machine.wait_until_fails("mountpoint -q /run/idrive-view/srv/shared")
    machine.succeed("systemctl start view-holder.service")
    machine.wait_until_succeeds("grep -qx swapped /run/idrive-view/srv/shared/new")
    machine.wait_until_succeeds("mountpoint -q /run/idrive-view/mnt/disk")
    assert "hers" in machine.succeed(
        "systemd-run --wait --pipe --quiet --uid=idrive"
        " --property=BindReadOnlyPaths=/run/idrive-view/srv/secret:/srv/secret"
        " -- cat /srv/secret/hers/note"
    )
    in_view = (
        "systemd-run --wait --pipe --quiet --uid=idrive"
        " --property=BindReadOnlyPaths=/run/idrive-view/srv/secret:/srv/secret"
        " --property=NoNewPrivileges=yes -- "
    )

    # The client's own test is Perl -r, which reads the mode bits. cat alone is
    # not enough: a capability passes cat and fails this.
    assert "root-only" in machine.succeed(in_view + "cat /srv/secret/data")
    machine.succeed(
        in_view + "${pkgs.perl}/bin/perl -e 'exit(-r $ARGV[0] ? 0 : 1)' /srv/secret/data"
    )

    assert "nested" in machine.succeed(in_view + "cat /srv/secret/sub/deep")
    machine.succeed("test $(findmnt -rn | grep -c '^/run/idrive-view/') = 4")

    # Reading is all it gives.
    machine.fail(in_view + "sh -c 'echo tampered > /srv/secret/data'")
    machine.succeed("grep -qx root-only /srv/secret/data")

    # It changes nothing on the real file, and nobody else can reach it, the
    # service user included: only the units have it, through the bind.
    assert machine.succeed("stat -c '%a %U' /srv/secret/data").strip() == "600 root"
    machine.fail("runuser -u alice -- cat /run/idrive-view/srv/secret/data")
    machine.fail("runuser -u idrive -- cat /run/idrive-view/srv/secret/data")

    # The job names the disk that is not there, both ways it can tell: the
    # filesystem is not mounted, and its path is not a view. The account is a
    # stand-in, enough to get the job as far as its checks.
    # A directory that is deleted has had a view before, whose empty mount
    # point is still there. It must not be bound in its place, which would
    # bring the directory back empty and pass.
    machine.succeed(
        "systemctl stop view-holder.service",
        "rm -rf /srv/vanishing",
    )
    # Between runs, as it would be: the views of the last one are gone.
    machine.wait_until_fails("findmnt -rn | grep -q '^/run/idrive-view/'")
    machine.succeed(
        "runuser -u idrive -- mkdir -p /var/lib/idrive/user_profile/idrive/stand-in",
        "runuser -u idrive -- touch /var/lib/idrive/user_profile/idrive/stand-in/CONFIGURATION_FILE",
    )
    machine.fail("systemctl start idrive-backup.service")
    assert machine.succeed("cat /run/idrive-backup.not-mounted").strip() == "/mnt/gone"
    journal = machine.succeed("journalctl -u idrive-backup.service --no-pager")
    assert "not mounted: /mnt/gone" in journal, journal
    assert "no read-only view: /mnt/gone" in journal, journal
    assert "missing: /srv/vanishing" in journal, journal
    machine.fail("test -e /srv/vanishing")
    machine.fail("systemctl start idrive-backup.service")
    machine.fail("test -e /srv/vanishing")
    assert "no read-only view: /srv" not in journal, journal
    assert "no read-only view: /mnt/disk" not in journal, journal
    machine.succeed("rm -r /var/lib/idrive/user_profile/idrive/stand-in")
    # The job is over, and so are its views.
    machine.wait_until_fails("mountpoint -q /run/idrive-view/srv/secret")

    # An unlinked machine fails the job instead of reporting success.
    machine.fail("systemctl start idrive-backup.service")
    journal = machine.succeed("journalctl -u idrive-backup -b --no-pager -o cat")
    assert "expected one linked account" in journal, journal

    # The bind reached the real unit, and the client's own view of the set.
    machine.succeed(
        "systemctl show idrive-backup.service -p BindReadOnlyPaths --value"
        " | grep -q /run/idrive-view/srv/secret"
    )

    # supplementaryGroups covers the group-readable case on its own.
    shared = machine.succeed("runuser -u idrive -- cat /srv/shared/groupreadable")
    assert "group-readable" in shared, (
        f"supplementary group did not grant the read: {shared!r}"
    )

    # Self-update still refuses under a non-root user.
    machine.fail("runuser -u idrive -- idrive --check-update")

    # Root does not run this client by hand: it would do its housekeeping in
    # a directory the service user owns.
    assert "sudo -u idrive idrive" in machine.fail("idrive --version 2>&1")
  '';
}
