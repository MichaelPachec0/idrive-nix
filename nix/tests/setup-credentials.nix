{ pkgs, nixosModule, idrive-client }:

pkgs.testers.runNixOSTest {
  name = "idrive-setup-credentials";

  nodes.machine = { config, pkgs, ... }: {
    imports = [ nixosModule ];
    virtualisation.diskSize = 4096;

    # Stands in for whatever a secret manager would place here. The point
    # of the test is the plumbing around the file, not the file's origin.
    systemd.tmpfiles.rules = [
      "f /run/idrive-password 0400 root root - NotARealPassword123"
      "f /run/idrive-username 0400 root root - nobody@invalid.example"
      "f /run/idrive-enckey 0400 root root - NotARealEncryptionKey456"
    ];

    # usernameFile rather than username, so the account name is read at
    # setup time instead of baked into a store path. The store is world
    # readable, so a plain string there is visible to every user on the
    # machine; this asserts the file path works, since it is the one the
    # README recommends for a secret manager.
    services.idrive = {
      enable = true;
      acceptTerms = true;
      package = idrive-client;
      usernameFile = "/run/idrive-username";
      passwordFile = "/run/idrive-password";
      encryptionKeyFile = "/run/idrive-enckey";
      timeZone = "Etc/UTC";
    };
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # The credentials cannot be real and the VM has no network, so setup
    # must fail. What is asserted is that it fails the RIGHT way: after the
    # real client took the password on the terminal and tried to connect.
    machine.wait_until_fails("systemctl is-active idrive-setup.service")
    machine.succeed("systemctl is-failed idrive-setup.service")

    out = machine.succeed("journalctl -u idrive-setup.service --no-pager")

    # The client only shows the password prompt on a terminal. Piped input
    # gets Invalid_arguments from the helper at this point instead, so this
    # is what proves the pseudo-terminal does its job.
    assert "answering: password" in out, (
        f"setup did not reach the client's password prompt: {out}"
    )
    assert "Failed to authenticate" in out, (
        f"setup did not get as far as an authentication attempt: {out}"
    )
    assert "Invalid_arguments" not in out, (
        f"the helper refused the login as if stdin were not a terminal: {out}"
    )

    # The packaging fault this would otherwise mask must not be present.
    assert "_helpers__servicepath" not in out, (
        f"the Python helper could not resolve its service path: {out}"
    )

    # The password must never reach the journal, whatever the client
    # printed.
    assert "NotARealPassword123" not in out, (
        "the password leaked into the journal"
    )

    # A failed setup must not stamp itself as done, or a later rebuild
    # would skip setup forever and leave a machine that never registers.
    machine.fail("test -e /var/lib/idrive/.setup-done")

    # And the daemon must not have started against an unconfigured profile:
    # idrive.service requires the setup unit, so a failed setup keeps it
    # from running rather than leaving it to exit cleanly and look fine.
    machine.fail("systemctl is-active idrive.service")

    # This VM has no network, so setup must have marked itself for retry, and
    # the retry path must really run it again without a reboot.
    machine.succeed("test -e /var/lib/idrive/.setup-retry")
    machine.succeed("systemctl is-active idrive-setup-retry.timer")
    machine.succeed("systemctl start idrive-setup-retry.service")
    machine.wait_until_succeeds(
        "[ \"$(journalctl -u idrive-setup.service | grep -c 'answering: password')\" -ge 2 ]",
        timeout=120,
    )
    machine.wait_until_fails("systemctl is-active idrive-setup.service")
    machine.fail("test -e /var/lib/idrive/.setup-done")

    # The password file itself is untouched and still unreadable to others.
    machine.succeed("test -f /run/idrive-password")
    machine.succeed("stat -c %a /run/idrive-password | grep -qx 400")

    # usernameFile keeps the account name out of the world-readable store,
    # which is the only thing it promises. Assert that promise directly
    # rather than trusting that reading a file implies it.
    setup_script = machine.succeed(
        "systemctl cat idrive-setup.service"
        " | sed -n 's/^ExecStart=//p' | head -n1"
    ).strip()
    machine.fail(f"grep -q nobody@invalid.example {setup_script}")

    # The encryption key gets the same treatment as the password: read at
    # setup time, kept out of the store, and redacted from anything this
    # module logs. Losing it means losing the backups, so it is the one
    # secret here that cannot be reissued.
    machine.fail(f"grep -q NotARealEncryptionKey456 {setup_script}")
    assert "NotARealEncryptionKey456" not in out, (
        "the encryption key leaked into the journal"
    )


    # A username that comes from a file stays out of the journal as well.
    # It was still read and typed: the client echoes the name it was given,
    # and that echo is what got redacted.
    assert "nobody@invalid.example" not in out, "the username leaked into the journal"
    assert "[redacted]" in out, f"the username file was not read: {out}"
  '';
}
