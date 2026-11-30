{ pkgs, lib, nixosModule, idrive-client }:

# Evaluation only: whether acceptTerms gates the module is a property of the
# generated configuration, so no VM is needed to prove it.
let
  evalWith = settings: (pkgs.nixos ({ ... }: {
    imports = [ nixosModule ];
    boot.loader.grub.enable = false;
    fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
    system.stateVersion = "26.05";
    users.users.alice = { isNormalUser = true; };
    services.idrive = { package = idrive-client; timeZone = "Etc/UTC"; } // settings;
  })).config;

  warned = config: lib.any (lib.hasInfix "will not do any work") config.warnings;
  ours = lib.filterAttrs (name: _: lib.hasPrefix "idrive" name);
  createdAnything = config:
    ours config.systemd.services != { }
    || ours config.systemd.timers != { }
    || ours config.systemd.user.services != { }
    || lib.any (m: lib.hasPrefix "/run/idrive" m.where) config.systemd.mounts
    || lib.any (lib.hasInfix "idrive") config.systemd.tmpfiles.rules
    || config.users.users ? idrive
    || config.users.users.alice.linger == true
    || lib.any (p: lib.hasPrefix "idrive" (p.name or "")) config.environment.systemPackages
    || config.virtualisation.oci-containers.containers ? idrive;

  native = { enable = true; };
  container = { enable = true; backend = "container"; };
  perUser = { userServices = [ "alice" ]; };
  withSetup = {
    enable = true;
    username = "someone@example.invalid";
    passwordFile = "/run/idrive-password";
  };

  # Every block the module has, so that one which lost its gate shows.
  everything = {
    enable = true;
    user = "idrive";
    readAllFiles = true;
    backupPaths = [ "/srv/data" ];
    scheduledBackup.enable = true;
    permissionManifest.paths = [ "/srv/data" ];
    usernameFile = "/run/idrive-user";
    passwordFile = "/run/idrive-password";
    userServices = [ "alice" ];
  };

  refused = lib.all (s: let c = evalWith s; in warned c && !createdAnything c)
    [ native container perUser withSetup everything ];
  accepted = lib.all (s:
    let c = evalWith (s // { acceptTerms = true; }); in !warned c && createdAnything c)
    [ native container perUser withSetup everything ];
  # The root sandbox is attached to each unit separately, and only one of
  # them is probed in a VM. A unit that lost it would run the client as full
  # root with every other check green.
  sandboxed = unit:
    let s = unit.serviceConfig; in
    s.CapabilityBoundingSet == [ "CAP_DAC_READ_SEARCH" ]
    && s.RestrictAddressFamilies == [ "AF_INET" "AF_INET6" "AF_NETLINK" ]
    && lib.elem "/sys" s.BindReadOnlyPaths
    && s.PrivatePIDs && s.PrivateDevices && s.NoNewPrivileges
    && s.ProtectSystem == "strict"
    && lib.all (name: lib.any (lib.hasInfix name) s.SystemCallFilter)
      [ "io_uring_setup" "io_uring_enter" "io_uring_register" "open_by_handle_at" "name_to_handle_at" ]
    && (s.PrivateIPC or false)
    && lib.elem "-/run/systemd/private" s.InaccessiblePaths;
  rootSetup = { enable = true; acceptTerms = true; username = "someone@example.invalid"; passwordFile = "/run/idrive-password"; };
  daemonUnits = (evalWith rootSetup).systemd.services;
  timerConfig = evalWith (rootSetup // {
    scheduledBackup.enable = true;
    backupPaths = [ "/srv/data" ];
    permissionManifest.paths = [ "/srv/data" ];
  });
  timerUnits = timerConfig.systemd.services;
  # The hand-run command carries the same settings as a list of properties.
  launcherText = (lib.findFirst (p: (p.name or "") == "idrive-restricted") null
    timerConfig.environment.systemPackages).text;
  launcherSandboxed = lib.all (w: lib.hasInfix w launcherText) [
    "PrivateIPC=true" "PrivatePIDs=true" "PrivateDevices=true" "NoNewPrivileges=true"
    "io_uring_setup" "io_uring_enter" "io_uring_register" "open_by_handle_at"
    "name_to_handle_at" "/run/systemd/private"
  ];
  # The mount check waits for what the backup waits for; run earlier it
  # reports a disk that is merely not up yet.
  mountCheckWiring =
    let mc = timerUnits.idrive-mount-check; in
    lib.elem "network-online.target" mc.after
    && lib.elem "idrive-permission-manifest.service" mc.after
    && lib.elem "idrive-backup.service" mc.before
    && lib.elem "idrive-mount-check.service" timerUnits.idrive-backup.requires
    && lib.elem "network-online.target" mc.wants
    && (mc.unitConfig.WantsMountsFor or [ ]) == timerUnits.idrive-backup.unitConfig.WantsMountsFor;
  allSandboxed = launcherSandboxed && lib.all sandboxed
    [ daemonUnits.idrive daemonUnits.idrive-setup timerUnits.idrive-backup timerUnits.idrive-setup ];
  # Setup still starts with no daemon to pull it in, and the manifest is
  # written before the backup that uploads it.
  timerWiring =
    !(timerUnits ? idrive)
    && lib.elem "multi-user.target" timerUnits.idrive-setup.wantedBy
    && lib.elem "idrive-permission-manifest.service" timerUnits.idrive-backup.wants
    && lib.elem "idrive-permission-manifest.service" timerUnits.idrive-backup.after;

  # Hidden from the client unless they are to be backed up: hidden and backed
  # up would be an empty file under a green run.
  hides = paths: lib.elem "-/etc/shadow"
    (evalWith { enable = true; acceptTerms = true; scheduledBackup.enable = true; backupPaths = paths; })
      .systemd.services.idrive-backup.serviceConfig.InaccessiblePaths;
  hiding = hides [ "/srv/data" ] && !hides [ "/etc" ] && !hides [ "/etc/shadow" ] && !hides [ "/" ];

  rejects = settings: lib.any (a: !a.assertion)
    (evalWith ({ enable = true; acceptTerms = true; } // settings)).assertions;
  rejections = lib.all rejects [
    { backupPaths = [ "/etc/" ]; }
    { backupPaths = [ /srv/data ]; }
    { scheduledBackup.enable = true; backupPaths = [ "/" ]; }
    { backupPaths = [ "/srv//data" ]; }
    { backupPaths = [ "/srv/../etc" ]; }
    { backupPaths = [ "/srv/my data" ]; }
    { writablePaths = [ "/srv/restore/" ]; }
    { user = "idrive"; readAllFiles = true; backupPaths = [ "/srv/data" ]; }
    { user = "idrive"; readAllFiles = true; scheduledBackup.enable = true; backupPaths = [ "/var/lib" ]; }
  ] && !rejects { backupPaths = [ "/srv/data" "/" ]; };

  # Nothing asked for, nothing to warn about.
  quiet = !warned (evalWith { });
in
assert lib.assertMsg refused "without acceptTerms the module must warn and create nothing";
assert lib.assertMsg accepted "with acceptTerms the module must create its units and not warn";
assert lib.assertMsg quiet "a host that does not use the module must not be warned";
assert lib.assertMsg allSandboxed "every unit that runs the client as root must carry the root sandbox";
assert lib.assertMsg mountCheckWiring "the mount check waits for the network and the mounts, as the backup does, and the backup requires it";
assert lib.assertMsg timerWiring "with the timer: no daemon, setup started at boot, manifest before the backup";
assert lib.assertMsg hiding "shadow is hidden from the client exactly when it is not being backed up";
assert lib.assertMsg rejections "malformed paths and unusable combinations must fail evaluation";
pkgs.runCommand "idrive-terms-gate" { } "touch $out"
