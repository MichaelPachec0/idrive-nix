{ lib, writeShellApplication, coreutils, diffutils, util-linux, python3, tzdata, idrive-client }:

let
  # Name of the writable application directory mkPrepare builds inside
  # stateDir. Exported below so callers can address the entry points it
  # creates (idrive, idrivecron) without hardcoding the name a second time.
  appSubdir = ".app";
in
rec {
  inherit appSubdir;

  # stateExpr is a shell expression, already quoted, that evaluates to the
  # state directory. A system service knows that path at build time and
  # passes a literal; a per-user service does not, because it depends on
  # $HOME of whichever user the unit runs for, so it passes an expression
  # resolved when the unit runs. Everything below is identical either way,
  # which is the point: one implementation, two ways of naming the
  # directory.
  mkPrepareWith = { stateExpr, timeZone }:
    writeShellApplication {
      name = "idrive-prepare";
      runtimeInputs = [ coreutils diffutils util-linux ];
      text = ''
        set -euo pipefail

        state=${stateExpr}
        appsrc="${idrive-client}/opt/IDriveForLinux/bin"
        shipped="${idrive-client}/opt/IDriveForLinux/idriveIt"
        app="$state/${appSubdir}"
        stamp="$state/.idrive-version"
        pkgstamp="$state/.idrive-package"

        mkdir -p "$state" "$app"

        # One at a time. Units and a client run by hand all come through
        # here, and two of them replacing the same tree at once leave it
        # half made. The lock is on the directory itself, so there is no
        # lock file to plant something at.
        exec 9< "$state"
        flock -w 900 9 || {
          echo "idrive: $state stayed locked by another start of the client for 15 minutes, giving up" >&2
          exit 1
        }
        rm -rf "$app/Idrivelib/dependencies"/.python.new.* "$app/Idrivelib/dependencies"/.python.old.* \
          "$state"/.staging.* "$app"/.idrive.[0-9]* "$app"/.serviceLocation.[0-9]*

        # The vendor tree ships content (idevsutil binaries) inside the same
        # directory that holds mutable state (user_profile, cache,
        # idrivecrontab.json). Upstream works around this by keeping an
        # idriveIt.orig copy and restoring on every boot, which leaves bind
        # mount users with partial trees. Sync only the shipped files, only
        # when the package changes, and never touch state.
        #
        # Keyed on the package's store path, not on its version string. The
        # staged copies are real files carrying RUNPATHs into the store, so
        # they go stale whenever the store path changes - which a weekly
        # `nix flake update` does routinely, with the client's own version
        # still reading 3.14.0. A version-keyed gate skips re-staging then,
        # and the next `nix-collect-garbage -d` leaves the staged transfer
        # utilities pointing at deleted libraries: backups fail at runtime
        # with nothing wrong at build time. The version stamp is still
        # written, separately and unconditionally, because it is the
        # human-readable record of what is staged (and what the module's
        # own tests look for); it is just not what decides the sync.
        #
        # And compared by content on every run, so that a copy damaged or
        # changed since is put back. This is upkeep, not a defence: whoever
        # can write the state directory can change these again a moment
        # later. What keeps a confined client from handing code to an
        # unconfined one is that the command on PATH is the confined one.
        if [ -d "$shipped" ]; then
          for f in "$shipped"/idevsutil*; do
            [ -e "$f" ] || continue
            staged="$state/$(basename "$f")"
            if [ -L "$staged" ] || ! cmp -s "$f" "$staged"; then
              install -m 0755 "$f" "$state/.staging.$$"
              mv -fT "$state/.staging.$$" "$staged"
            fi
          done
        fi
        if [ ! -f "$pkgstamp" ] || [ "$(cat "$pkgstamp")" != "${idrive-client}" ]; then
          printf '%s\n' "${idrive-client}" > "$pkgstamp"
        fi
        printf '%s\n' "${idrive-client.version}" > "$stamp"

        # The client refuses every job with "Version mismatch detected" when
        # this file differs from its own version, and scheduled jobs then
        # stop without so much as a log entry. Its updater normally rewrites
        # it, and that updater is blocked here, so a pin bump has to do it.
        # Only when the file exists: account setup creates it.
        if [ -f "$state/cache/version" ] \
          && [ "$(cat "$state/cache/version")" != "${idrive-client.version}" ]; then
          printf '%s' "${idrive-client.version}" > "$state/cache/version"
        fi

        # The client resolves its own installation directory from $0:
        # "loadAppPath { my $absFile = getAbsPath($0); $appPath =
        # getCatfile(dirname($absFile), ""); }" with getAbsPath being Perl's
        # abs_path, which fully resolves symlinks. Every entry point the
        # package itself exposes therefore lands appPath inside the
        # read-only store, and the client needs that directory writable and
        # needs to find "<appPath>/.serviceLocation" there naming the state
        # directory. Without it, loadServicePath() fails and the client
        # falls back to createServiceDirectory(), which retreats with
        # "Cannot open directory <store path> Permission denied" during
        # --account-setting, and to setServicePath(".") - the process cwd -
        # under --cron, so state never reaches stateDir at all.
        #
        # So build a writable application directory here: every entry of the
        # package's bin/ mirrored as a symlink (reads resolve into the store
        # exactly as before), plus two things that must not be symlinks:
        #
        #   idrive           a real-file copy of the update-blocking wrapper.
        #                    A symlink would make abs_path($0) resolve
        #                    straight back into the store and defeat the
        #                    whole point. Being a copy of the wrapper (not of
        #                    the raw binary) is what keeps getBinaryPath() -
        #                    "<appPath>/idrive", used by the client's own
        #                    scheduleAutoUpdateCRON, doDirectAppUpdate and
        #                    isUpdateAvailable - pointing at a wrapper that
        #                    still refuses to self-update.
        #   .serviceLocation the state directory, read by loadServicePath().
        #
        # and one thing that must be a symlink:
        #
        #   idrivecron       the daemon entry point. The client's cron/
        #                    service mode refuses to start unless $0 names a
        #                    symlink ("unless(-l $0){... saferetreat(
        #                    'you_cant_run_supporting_service')}"), which is
        #                    why upstream's old Dockerfile invoked --cron
        #                    through "ln -s .../bin/idrive /etc/idrivecron".
        #                    Its abs_path is the wrapper copy above, so
        #                    appPath still resolves here and not to the
        #                    store.
        #
        # Nothing writes into the mirrored store paths: setup's dependency
        # check would extract into "<appPath>/Idrivelib/dependencies/evsbin"
        # only when hasEVSBinary() finds no usable idevsutil in the state
        # directory, and the staging step above put them there first.
        shopt -s dotglob nullglob

        # Drop mirror entries left by a previously installed package, so a
        # package change cannot leave a stale name behind. Only symlinks
        # into the store are considered: idrivecron points inside this
        # directory, and anything the client itself writes here is a real
        # file.
        for f in "$app"/*; do
          [ -L "$f" ] || continue
          case "$(readlink "$f")" in
            "$appsrc"/*) ;;
            /nix/store/*) rm -f "$f" ;;
          esac
        done

        for f in "$appsrc"/*; do
          case "$(basename "$f")" in
            idrive | .serviceLocation | Idrivelib) continue ;;
          esac
          ln -sfn "$f" "$app/$(basename "$f")"
        done

        # Idrivelib gets mirrored rather than symlinked wholesale, because
        # the vendored Python helper resolves the service path from its own
        # location the same way the Perl side resolves appPath from $0. With
        # Idrivelib a symlink into the store, that resolution lands in the
        # read-only store, the helper never finds the request file the client
        # just wrote, and every authentication fails with "'helpers' object
        # has no attribute '_helpers__servicepath'". Copying only
        # dependencies/python is enough to fix it (19M rather than the whole
        # 38M tree), and was verified by watching that error turn into a
        # real server response once the helper could resolve itself.
        # A state directory prepared by an older build has Idrivelib as a
        # symlink, and the prune loop above deliberately keeps symlinks that
        # point at the current package, so this one has to go explicitly.
        # Without it mkdir -p would follow the link and the writes below
        # would land in the read-only store.
        [ -L "$app/Idrivelib" ] && rm -f "$app/Idrivelib"
        mkdir -p "$app/Idrivelib/dependencies"
        for f in "$appsrc"/Idrivelib/*; do
          case "$(basename "$f")" in
            dependencies) continue ;;
          esac
          ln -sfn "$f" "$app/Idrivelib/$(basename "$f")"
        done
        for f in "$appsrc"/Idrivelib/dependencies/*; do
          case "$(basename "$f")" in
            python) continue ;;
          esac
          ln -sfn "$f" "$app/Idrivelib/dependencies/$(basename "$f")"
        done

        # Compared by content each time, as the transfer programs above.
        # The new copy is made beside the old and swapped
        # in, since another unit may be running from the old one.
        deps="$app/Idrivelib/dependencies"
        if [ -L "$deps/python" ] \
          || ! diff -rq --no-dereference "$appsrc/Idrivelib/dependencies/python" "$deps/python" >/dev/null 2>&1; then
          rm -rf "$deps/.python.new.$$" "$deps/.python.old.$$"
          cp -a "$appsrc/Idrivelib/dependencies/python" "$deps/.python.new.$$"
          chmod -R u+w "$deps/.python.new.$$"
          if [ -e "$deps/python" ] || [ -L "$deps/python" ]; then mv -T "$deps/python" "$deps/.python.old.$$"; fi
          mv -T "$deps/.python.new.$$" "$deps/python"
          rm -rf "$deps/.python.old.$$"
        fi

        shopt -u dotglob nullglob

        # Renamed into place, and only when it differs: other units run this
        # same step, and one of them may be starting the file right now.
        if [ -L "$app/idrive" ] || ! cmp -s "$appsrc/idrive" "$app/idrive"; then
          install -m 0755 "$appsrc/idrive" "$app/.idrive.$$"
          mv -fT "$app/.idrive.$$" "$app/idrive"
        fi
        ln -sfn "$app/idrive" "$app/idrivecron"
        # Only when it is wrong, and by rename: a client already running
        # reads this, and must never find it empty.
        if [ -L "$app/.serviceLocation" ] || [ "$(cat "$app/.serviceLocation" 2>/dev/null)" != "$state" ]; then
          printf '%s\n' "$state" > "$app/.serviceLocation.$$"
          mv -fT "$app/.serviceLocation.$$" "$app/.serviceLocation"
        fi

        # The client expects this file to exist before it starts. Upstream
        # requires bind mount users to touch it by hand first.
        [ -f "$state/idrivecrontab.json" ] || : > "$state/idrivecrontab.json"

        # Validate the timezone eagerly so a typo in services.idrive.timeZone
        # (or the image's build-time timeZone) surfaces here, at prepare
        # time, rather than silently producing backups stamped in UTC.
        # Runtime TZ delivery to the running daemon is the caller's job, not
        # this script's: the NixOS module sets it via the systemd unit's
        # environment, and the image sets it via its container env. Do not
        # re-add an `export TZ` here: it would die with this short-lived
        # process before the daemon ever started.
        if [ ! -f "${tzdata}/share/zoneinfo/${timeZone}" ]; then
          echo "idrive-prepare: unknown timezone '${timeZone}': no such zoneinfo file ${tzdata}/share/zoneinfo/${timeZone}" >&2
          exit 1
        fi
      '';
    };

  # The single entry point both backends run the client through, and the
  # one that goes on PATH for interactive use. It prepares the writable
  # application directory (see mkPrepare) and then execs the copy of the
  # wrapper that lives there, so the client resolves its own appPath to a
  # writable directory instead of the store. --cron is routed through the
  # idrivecron symlink because the client refuses that mode unless $0 is a
  # symlink; everything else runs through the regular-file copy, whose
  # abs_path is the same directory either way.
  mkLauncherWith = { name, stateExpr, timeZone }:
    let
      prepare = mkPrepareWith { inherit stateExpr timeZone; };
    in
    writeShellApplication {
      inherit name;
      text = ''
        set -euo pipefail

        "${prepare}/bin/idrive-prepare"

        app=${stateExpr}/${appSubdir}
        if [ "''${1:-}" = "--cron" ]; then
          exec "$app/idrivecron" "$@"
        fi
        exec "$app/idrive" "$@"
      '';
    };

  # First-run account setup, driven from a secret instead of a person.
  #
  # The client has no non-interactive login, and piped answers cannot work:
  # its helper refuses a stdin that is not a terminal. ./setup-driver.py runs
  # it on a pseudo-terminal instead and answers each prompt by its exact
  # text, stopping at anything it does not recognise.
  #
  # Verified against the real client up to and including the password
  # prompt. Everything after a successful login was read from the client's
  # source and has only run against the fake client in
  # nix/tests/setup-driver.nix, because reaching it needs a real account.
  mkSetup = { stateExpr, launcher, launcherBin, username ? null, usernameFile ? null
            , passwordFile, encryptionKeyFile ? null }:
    writeShellApplication {
      name = "idrive-setup";
      runtimeInputs = [ coreutils ];
      text = ''
        set -euo pipefail

        state=${stateExpr}
        stamp="$state/.setup-done"

        if [ -e "$stamp" ]; then
          echo "idrive-setup: already configured, nothing to do" >&2
          exit 0
        fi

        ${python3}/bin/python3 ${./setup-driver.py} \
          --client ${launcher}/bin/${launcherBin} \
          --state "$state" \
          ${if usernameFile != null
            then "--username-file ${lib.escapeShellArg (toString usernameFile)}"
            else "--username ${lib.escapeShellArg username}"} \
          --password-file ${lib.escapeShellArg (toString passwordFile)} \
          ${lib.optionalString (encryptionKeyFile != null)
            "--encryption-key-file ${lib.escapeShellArg (toString encryptionKeyFile)}"}

        printf '%s\n' "${idrive-client.version}" > "$stamp"
      '';
    };

  # System-wide use: the state directory is a fixed path chosen by the
  # module, known when the package is built.
  mkPrepare = { stateDir, timeZone }:
    mkPrepareWith { stateExpr = ''"${stateDir}"''; inherit timeZone; };

  mkLauncher = { stateDir, timeZone }:
    mkLauncherWith { name = "idrive"; stateExpr = ''"${stateDir}"''; inherit timeZone; };

  # Per-user use: the state directory follows the XDG base directory
  # specification under the invoking user's own home, so each user gets a
  # separate iDrive account, profile and schedule with no privilege
  # involved: their own uid already owns everything they back up.
  #
  # The default has to be spelled out rather than relying on the unit's
  # StateDirectory=, because the launcher also runs outside systemd for
  # interactive account setup, where no unit environment exists.
  userStateExpr = ''"''${XDG_STATE_HOME:-$HOME/.local/state}/idrive"'';

  mkUserPrepare = { timeZone }:
    mkPrepareWith { stateExpr = userStateExpr; inherit timeZone; };

  # Named idrive-user, not idrive, on purpose. A machine can run both a
  # system-wide backup account and per-user accounts, and two different
  # commands cannot share one name on PATH. A command whose meaning depends
  # on who typed it would be worse than a longer name.
  mkUserLauncher = { timeZone }:
    mkLauncherWith { name = "idrive-user"; stateExpr = userStateExpr; inherit timeZone; };
}
