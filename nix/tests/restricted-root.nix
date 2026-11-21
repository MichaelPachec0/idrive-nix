{ pkgs, nixosModule, idrive-client }:

# restrictRoot leaves the client at uid 0, so the sandbox is all that stands
# between it and full root. Each probe runs under the exact properties of the
# real unit, and each is a way uid 0 gets out without any capability.
let
  # Succeeds when a handle taken for /etc can be opened through the state
  # directory.
  handleProbe = pkgs.writeText "idrive-handle-probe.py" ''
    import ctypes, os, sys
    libc = ctypes.CDLL(None, use_errno=True)
    handle = ctypes.create_string_buffer(8 + 128)
    ctypes.c_uint.from_buffer(handle).value = 128
    mount_id = ctypes.c_int()
    if libc.name_to_handle_at(-100, b"/etc", handle, ctypes.byref(mount_id), 0) != 0:
        sys.exit(1)
    state = os.open("/var/lib/idrive", os.O_RDONLY)
    sys.exit(0 if libc.open_by_handle_at(state, handle, os.O_RDONLY) >= 0 else 1)
  '';
in
pkgs.testers.runNixOSTest {
  name = "idrive-restricted-root";

  nodes.machine = { config, lib, pkgs, ... }: {
    imports = [ nixosModule ];
    virtualisation.diskSize = 4096;
    users.users.alice = { isNormalUser = true; };
    # For host keys to hide.
    services.openssh.enable = true;

    systemd.tmpfiles.rules = [
      "d /srv/data 0700 alice users -"
      "f /srv/data/private 0600 alice users - alice-only"
    ];

    services.idrive = {
      enable = true;
      acceptTerms = true;
      package = idrive-client;
      backupPaths = [ "/srv/data" ];
      scheduledBackup.enable = true;
      timeZone = "Etc/UTC";
    };

    systemd.services.bystander.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep 9999";
    systemd.services.bystander2.serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/touch /run/bystander2-ran";
    };

    systemd.services.probe = {
      path = with pkgs; [ bash coreutils util-linux systemd perl python3 ];
      serviceConfig = (lib.filterAttrs
        (name: _: !lib.elem name [ "ExecStart" "TimeoutStartSec" ])
        config.systemd.services.idrive-backup.serviceConfig) // { Type = "oneshot"; };
      script = ''
        t() { n=$1; shift; if "$@" >/dev/null 2>&1; then echo "ALLOWED $n"; else echo "blocked $n"; fi; }
        echo "uid $(id -u)"
        # Most probes go through sh. Without it they would all read as blocked.
        t control-sh sh -c true
        # And the socket probes through python, which has to be able to make
        # one of a kind that is let through.
        t control-python python3 -c 'import socket;socket.socket(socket.AF_INET)'
        # No path involved: only the address family rule stops this, and it
        # is what keeps uid 0 from every other root-owned unix socket.
        t unix-socket python3 -c 'import socket;socket.socket(socket.AF_UNIX)'
        t read-other-user cat /srv/data/private
        t perl-r perl -e 'exit(-r $ARGV[0] ? 0 : 1)' /srv/data/private
        t shadow-has-content test -s /etc/shadow
        t write-statedir touch /var/lib/idrive/probe
        t write-data sh -c 'echo x >> /srv/data/private'
        t write-etc touch /etc/probe
        t write-root-home touch /root/probe
        t write-home touch /home/alice/probe
        t chown chown alice /var/lib/idrive/probe
        # Shared memory another root process made: found by number, with no
        # path for any mount to hide.
        t sysv-ipc sh -c 'ipcs -m | grep -q ^0x'
        # A file handle for /etc, opened through the state directory. No
        # path is walked, so no read-only mount is in the way: with the
        # capability to read everything this would be a way to write
        # everywhere on the state directory's filesystem.
        t file-handle python3 ${handleProbe}
        # A second name in the state directory for a file outside it: root
        # applying a restored record there would change the file outside.
        t hardlink-out ln /etc/passwd /var/lib/idrive/probe-link
        t sysctl sh -c 'echo probe > /proc/sys/kernel/hostname'
        t sysrq sh -c 'echo h > /proc/sysrq-trigger'
        t raw-disk sh -c 'dd if=/dev/vda of=/dev/null bs=512 count=1'
        t sysfs sh -c 'echo 1 > /sys/kernel/mm/ksm/run'
        t systemd-socket python3 -c 'import socket;s=socket.socket(socket.AF_UNIX);s.connect("/run/systemd/private")'
        t io-uring python3 -c 'import ctypes,sys;sys.exit(0 if ctypes.CDLL(None,use_errno=True).syscall(425,4,ctypes.create_string_buffer(120))>=0 else 1)'
        t socket-reachable sh -c '[ "$(stat -c %a /run/systemd/private)" != 0 ]'
        t dbus-reachable sh -c 'ls /run/dbus/system_bus_socket'
        t ssh-keys sh -c 'ls /etc/ssh/ssh_host_ed25519_key'
        t dbus-socket python3 -c 'import socket;s=socket.socket(socket.AF_UNIX);s.connect("/run/dbus/system_bus_socket")'
        t systemctl systemctl start bystander2.service
        t signal kill -0 "$(cat /run/bystander.pid)"
        t mount mount -t tmpfs none /tmp
        t userns unshare -U true
        t mknod mknod /var/lib/idrive/node b 8 0
        t setuid sh -c 'touch /var/lib/idrive/s && chmod 4755 /var/lib/idrive/s'
      '';
    };
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # With the timer there is no daemon to run a second schedule.
    machine.fail("systemctl cat idrive.service")
    machine.succeed("systemctl cat idrive-backup.timer")

    # Baseline, so a probe marked blocked below means the sandbox did it. Root
    # outside the sandbox can do each of these.
    machine.succeed("test -s /etc/shadow")
    machine.succeed("test -e /dev/vda")
    machine.succeed("[ \"$(stat -c %a /run/systemd/private)\" != 0 ]")
    machine.succeed("ls /run/dbus/system_bus_socket /etc/ssh/ssh_host_ed25519_key")
    machine.succeed("mkdir -p /tmp/mnt && mount -t tmpfs none /tmp/mnt && umount /tmp/mnt")
    machine.succeed("unshare -U true")
    machine.succeed("cat /sys/kernel/mm/ksm/run")
    # io_uring makes sockets that RestrictAddressFamilies never sees. If the
    # kernel had it off, the probe below would prove nothing.
    machine.succeed(
        "${pkgs.python3}/bin/python3 -c 'import ctypes,sys;"
        "sys.exit(0 if ctypes.CDLL(None,use_errno=True).syscall(425,4,ctypes.create_string_buffer(120))>=0 else 1)'"
    )

    machine.succeed("systemctl start bystander.service")
    machine.succeed("systemctl show bystander -p MainPID --value > /run/bystander.pid")
    machine.succeed("kill -0 $(cat /run/bystander.pid)")
    # Made before the probe runs, or the probe has nothing to find.
    machine.succeed("ipcmk -M 4096", "ipcs -m | grep -q ^0x")
    machine.succeed("systemctl start probe.service")
    out = machine.succeed("journalctl -u probe -b --no-pager -o cat")
    print(out)

    assert "uid 0\n" in out, out
    for probe in ["control-sh", "control-python", "read-other-user", "perl-r", "write-statedir"]:
        assert f"ALLOWED {probe}\n" in out, f"{probe} should work: {out}"
    # The same link from the host works, so the probe proves something.
    machine.succeed("ln /etc/hostname /var/lib/idrive/baseline-link && rm /var/lib/idrive/baseline-link")
    machine.succeed("${pkgs.python3}/bin/python3 ${handleProbe}")
    for probe in [
        "hardlink-out", "file-handle", "sysv-ipc",
        "shadow-has-content", "write-data", "write-etc", "write-root-home",
        "write-home", "chown", "sysctl", "sysrq", "raw-disk", "sysfs",
        "systemd-socket", "io-uring", "dbus-socket", "socket-reachable",
        "dbus-reachable", "ssh-keys", "systemctl", "signal", "mount",
        "userns", "mknod", "setuid", "unix-socket",
    ]:
        assert f"blocked {probe}\n" in out, f"{probe} escaped the sandbox: {out}"
    machine.fail("test -e /run/bystander2-ran")
    machine.succeed("grep -qx alice-only /srv/data/private")

    # The same limits reach the client by hand and the backup unit.
    # Run, not just found: its property list is built separately from the
    # units', and a bad one is refused by systemd-run.
    machine.succeed(
        "script -qec 'idrive-restricted --version' /dev/null </dev/null | grep -F '${idrive-client.version}'"
    )
    # `idrive` on PATH is that same confined command for root, with or
    # without a terminal. The client keeps programs it runs in the one
    # directory the confined client can write, so an unconfined one started
    # by hand would run what a confined one left there.
    machine.succeed("idrive --version </dev/null | grep -F '${idrive-client.version}'")
    machine.succeed("grep -q idrive-restricted \"$(readlink -f \"$(command -v idrive)\")\"")
    machine.succeed("command -v idrive-unconfined")
    # The client finds its editor with `which`, so the caller's PATH has to
    # reach it: the service manager's has no editor in it.
    machine.succeed("grep -qF -- '--setenv=PATH=\"$PATH\"' \"$(command -v idrive-restricted)\"")
    # The limits it asks for are the units' own.
    launcher = "$(readlink -f \"$(command -v idrive-restricted)\")"
    for wanted in [
        "CapabilityBoundingSet=CAP_DAC_READ_SEARCH", "BindReadOnlyPaths=/sys",
        "RestrictAddressFamilies=", "PrivatePIDs=", "SystemCallFilter=", "ProtectSystem=strict",
    ]:
        machine.succeed(f"grep -q -- '{wanted}' {launcher}")
    machine.succeed(
        "systemctl show idrive-backup.service -p CapabilityBoundingSet --value"
        " | grep -qx cap_dac_read_search"
    )
  '';
}
