{ pkgs }:

# The job's verdict, against a stub client that writes the logs the real one
# does. The behaviours below were each seen from the real client: exit 0 from a
# failed job, exit 0 with no log at all, and Success with files left out.
let
  stub = pkgs.writeShellScript "stub-client" ''
    job=$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet
    case "$1" in
      --version) exit 0 ;;
      --utilities)
        # The scanner: it holds a lock for as long as it lives.
        [ ! -f "$STUB_STATE/no-scanner" ] || exit 0
        mkdir -p "$(dirname "$job")/../CDP"
        # As the real one, it takes the lock only once there is a set.
        until [ -s "$job/BackupsetFile.enc" ]; do ${pkgs.coreutils}/bin/sleep 0.2; done
        # Then two locks, and a little later the file that says the rest of
        # its services are not coming.
        cdp=$(dirname "$job")/../CDP
        echo $$ > "$STUB_STATE/scanner.pid"
        [ -f "$STUB_STATE/no-halt" ] || { ${pkgs.coreutils}/bin/sleep 1; mkdir -p "$STUB_STATE/.app"; touch "$STUB_STATE/.app/.haltcdp"; } &
        # The watcher holds one lock and keeps a writer running that holds
        # the other, starting a new one when it dies.
        # -o so the lock dies with the writer and is not kept by its sleep,
        # which would leave the new writer waiting and no lock holder at all.
        exec ${pkgs.util-linux}/bin/flock -x "$cdp/watcher.lock" ${pkgs.runtimeShell} -c '
          while :; do
            ${pkgs.util-linux}/bin/flock -o -x "$1/dbwrite.lock" ${pkgs.coreutils}/bin/sleep 600 &
            echo $! > "$2/writer.pid"
            wait $! || true
          done' _ "$cdp" "$STUB_STATE"
        ;;
      --edit-job-sets)
        echo edit >> "$STUB_STATE/calls"
        # As the real one: an entry it will not take is dropped, said in
        # passing, and the set is still reported as updated.
        cp "$job/BackupsetFile.enc" "$job/BackupsetFile.enc.bkp" 2>/dev/null || true
        "$EDITOR" "$job/BackupsetFile.enc"
        while IFS= read -r entry; do
          if [ -L "$entry" ] || [ ! -e "$entry" ]; then
            echo "Skipped [$entry]. Reason: not a regular file"
            sed -i "\|^$entry\$|d" "$job/BackupsetFile.enc"
          elif grep -qxF -- "$(dirname "$entry")" "$job/BackupsetFile.enc"; then
            echo "Skipped [$entry]. Reason: Parent directory is already present."
            sed -i "\|^$entry\$|d" "$job/BackupsetFile.enc"
          fi
        done < <(cat "$job/BackupsetFile.enc")
        [ ! -f "$STUB_STATE/skip-unknown" ] || echo "Skipped [/tmp/idrive-job-data]. Reason: something new"
        [ -f "$STUB_STATE/reject-set" ] || echo "Backupset is updated."
        exit 0
        ;;
    esac
    # As the real one: without all of it, it would replace the scanner and
    # skip the scan.
    [ -f "$(dirname "$job")/../CDP/dbwrite.lock" ] && [ -f "$STUB_STATE/.app/.haltcdp" ] \
      || echo no-scanner >> "$STUB_STATE/calls"
    if [ -f "$STUB_STATE/replace-scanner" ]; then kill -9 "$(cat "$STUB_STATE/scanner.pid")"; fi
    if [ -f "$STUB_STATE/restart-writer" ]; then
      kill -9 "$(cat "$STUB_STATE/writer.pid")"; ${pkgs.coreutils}/bin/sleep 1
    fi
    # With the old set still beside the new one the real client only half
    # scans.
    [ ! -f "$job/BackupsetFile.enc.bkp" ] || echo half-scan >> "$STUB_STATE/calls"
    echo backup >> "$STUB_STATE/calls"
    n=$(wc -l < "$STUB_STATE/calls")
    mode=$(sed -n 1p "$STUB_STATE/modes")
    sed -i 1d "$STUB_STATE/modes"
    log=$job/LOGS/$((1700000000 + n))
    case "$mode" in
      nolog) ;;
      other-job) echo "Files failed to backup : 0" > "''${log}_Success_Scheduled" ;;
      nosummary) echo "Files considered for backup : 1" > "''${log}_Success_Manual" ;;
      failure) echo "Files failed to backup : 0" > "''${log}_Failure_Manual" ;;
      failed-files) echo "Files failed to backup : 3" > "''${log}_Success_Manual" ;;
      denied) printf 'Files failed to backup : 0\n[now] [INFORMATION] [/x]. Reason: Permission denied\n' > "''${log}_Success_Manual" ;;
      vanished) printf 'Files failed to backup : 0\n[now] [INFORMATION] [/tmp/idrive-job-data/gone]. Reason: No such file or directory\n' > "''${log}_Success_Manual" ;;
      hidden) printf 'Files failed to backup : 0\n[now] [INFORMATION] [/tmp/idrive-job-data/sub/ok]. Reason: No such file or directory\n' > "''${log}_Success_Manual" ;;
      *) printf 'Files considered for backup : 1\nFiles failed to backup : 0\n' > "''${log}_Success_Manual" ;;
    esac
    exit 0
  '';

  mkJob = paths: pkgs.callPackage ../backup-job.nix { } {
    client = "${stub}";
    stateDir = "/tmp/idrive-job-test";
    inherit paths;
    settleSeconds = 0;
    readyTimeout = 3;
    notMountedFile = "/tmp/idrive-job-not-mounted";
  };
  job = mkJob [ "/tmp/idrive-job-data" ];
  widerJob = mkJob [ "/tmp/idrive-job-data" "/tmp/idrive-job-more" ];
  nestedJob = mkJob [ "/tmp/idrive-job-data" "/tmp/idrive-job-data/sub" ];
  viewJob = pkgs.callPackage ../backup-job.nix { } {
    client = "${stub}";
    stateDir = "/tmp/idrive-job-test";
    paths = [ "/tmp/idrive-job-data" ];
    viewPaths = [ "/tmp/idrive-job-data" ];
    settleSeconds = 0;
    readyTimeout = 3;
    notMountedFile = "/tmp/idrive-job-not-mounted";
  };
in
pkgs.runCommand "idrive-backup-job-test" { } ''
  export STUB_STATE=/tmp/idrive-job-test
  # What a system user has. script would otherwise run the client through it.
  export SHELL=/bin/false
  data=/tmp/idrive-job-data

  reset() {
    chmod -R u+rwx "$data" 2>/dev/null || true
    rm -rf "$STUB_STATE" "$data"
    mkdir -p "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/LOGS" "$data/sub"
    touch "$STUB_STATE/user_profile/$(id -un)/acct/CONFIGURATION_FILE" "$STUB_STATE/calls" "$data/sub/ok"
    printf '%s\n' "$@" > "$STUB_STATE/modes"
  }
  expect() {
    want=$1; name=$2; rc=0
    ${job}/bin/idrive-backup-job > out 2>&1 || rc=$?
    if [ "$rc" != "$want" ]; then
      echo "FAIL $name: exit $rc, wanted $want"; cat out; exit 1
    fi
    echo "ok $name"
  }

  reset ok ok
  expect 0 "clean run"
  grep -qx /tmp/idrive-job-data "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 1 ]
  expect 0 "second run"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 1 ] || { echo "FAIL set pushed again with no change"; exit 1; }

  echo changed > "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"
  echo ok >> "$STUB_STATE/modes"
  expect 0 "set edited outside Nix"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 2 ] || { echo "FAIL Nix did not win"; exit 1; }
  grep -qx /tmp/idrive-job-data "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"

  # A path added in Nix reaches the client, and its set is what gets replaced.
  reset ok ok
  expect 0 "first set"
  mkdir -p /tmp/idrive-job-more
  ${widerJob}/bin/idrive-backup-job > out 2>&1 || { echo "FAIL wider set"; cat out; exit 1; }
  [ "$(grep -c edit "$STUB_STATE/calls")" = 2 ] || { echo "FAIL a set changed in Nix was not pushed"; exit 1; }
  grep -qx /tmp/idrive-job-more "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"
  echo "ok set changed in Nix"

  # The client drops an entry whose parent is in the set, in the words it
  # uses for one it could not take. Only the parent is sent, so nothing is
  # dropped and the run is not marked as having left something out.
  reset ok
  ${nestedJob}/bin/idrive-backup-job > out 2>&1 || { echo "FAIL nested set"; cat out; exit 1; }
  if grep -q 'left entries out' out; then echo "FAIL nested entry sent to the client"; cat out; exit 1; fi
  echo "ok nested paths"

  reset failure ok
  expect 0 "failure right after a set change is retried"

  reset ok failure failure
  expect 0 "first run"
  expect 1 "failure with an unchanged set is not retried"
  [ "$(grep -c backup "$STUB_STATE/calls")" = 2 ]

  reset failure failure
  expect 1 "failure twice"

  reset nolog nolog
  expect 1 "no log"
  grep -q 'did not run' out

  # The steady state failure: yesterday's Success log is still the newest.
  reset ok nolog
  expect 0 "run before a silent one"
  expect 1 "no log after an earlier success"
  grep -q 'did not run' out

  # Another job's log is not this run's.
  reset ok other-job
  expect 0 "run before another job"
  expect 1 "only another job logged"
  grep -q 'did not run' out

  reset failed-files
  expect 1 "failed files under Success"

  reset denied
  expect 1 "permission denied under Success"
  grep -q 'Permission denied' out

  reset ok
  touch "$STUB_STATE/reject-set"
  expect 1 "set rejected"
  [ "$(grep -c backup "$STUB_STATE/calls")" = 0 ] || { echo "FAIL ran with a rejected set"; exit 1; }

  reset ok
  rm "$STUB_STATE/user_profile/$(id -un)/acct/CONFIGURATION_FILE"
  expect 1 "no linked account"

  reset ok
  touch "$data/sub/locked"; chmod 000 "$data/sub/locked"
  expect 1 "unreadable file"
  grep -q 'unreadable: /tmp/idrive-job-data/sub/locked' out
  [ "$(grep -c backup "$STUB_STATE/calls")" = 1 ] || { echo "FAIL readable files were not backed up"; exit 1; }

  reset ok
  mkdir "$data/closed"; touch "$data/closed/hidden"; chmod 700 "$data/closed"; chmod 000 "$data/closed"
  expect 1 "unreadable directory"
  grep -q 'unreadable: /tmp/idrive-job-data/closed' out

  # The client drops a symlinked entry from the set and reports success, so
  # it has to be said here. The set is also sent again next time, or the
  # entry would stay dropped once it was fixed.
  reset ok ok
  mkdir /tmp/idrive-job-real; touch /tmp/idrive-job-real/file
  rm -rf "$data"; ln -s /tmp/idrive-job-real "$data"
  expect 1 "backup path is a symlink"
  grep -q 'symlink: /tmp/idrive-job-data' out
  grep -q 'left entries out' out
  rm "$data"; mv /tmp/idrive-job-real "$data"
  expect 0 "symlink replaced by the directory"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 2 ] || { echo "FAIL the set was not sent again"; exit 1; }
  grep -qx /tmp/idrive-job-data "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"

  # The same for a path that was not there when the set was first sent.
  reset ok ok
  rm -rf "$data"
  expect 1 "path missing at the first run"
  mkdir -p "$data/sub"; touch "$data/sub/ok"
  expect 0 "path present at the second run"
  grep -qx /tmp/idrive-job-data "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"

  # No scanner, no backup: the client would upload from a stale list.
  reset ok
  touch "$STUB_STATE/no-scanner"
  expect 1 "scanner does not start"
  grep -q 'scanner exited' out
  [ "$(grep -c backup "$STUB_STATE/calls")" = 0 ] || { echo "FAIL backed up without a scanner"; exit 1; }
  # And it is up for every backup that does run.
  reset ok ok
  expect 0 "scanner up"
  if grep -q no-scanner "$STUB_STATE/calls"; then echo "FAIL a backup ran before the scanner"; exit 1; fi

  # Its locks alone are not what the client looks for.
  reset ok
  touch "$STUB_STATE/no-halt"
  expect 1 "scanner half up"
  [ "$(grep -c backup "$STUB_STATE/calls")" = 0 ] || { echo "FAIL backed up with the scanner half up"; exit 1; }
  # A halt file from an earlier run does not count for this one.
  reset ok
  touch "$STUB_STATE/no-halt"; mkdir -p "$STUB_STATE/.app"; touch "$STUB_STATE/.app/.haltcdp"
  expect 1 "stale halt file"

  # The client replaced the scanner during the run: Success in the log, and
  # a scan that did not happen.
  reset ok
  touch "$STUB_STATE/replace-scanner"
  expect 1 "scanner replaced during the backup"
  grep -q 'did not last' out

  # Locks held by somebody else's scanner are not this run's: a client run
  # by hand, or the one the client starts after killing ours.
  # The job's own scanner is alive and waiting, and everything the client
  # looks for is there. Only whose locks they are is wrong.
  reset ok
  cdp=$STUB_STATE/user_profile/$(id -un)/acct/CDP
  mkdir -p "$cdp" "$STUB_STATE/.app"
  echo /tmp/idrive-job-data > "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc"
  ${pkgs.util-linux}/bin/setsid ${pkgs.util-linux}/bin/flock -x "$cdp/watcher.lock" \
    ${pkgs.util-linux}/bin/flock -x "$cdp/dbwrite.lock" sleep 600 &
  stray=$!
  sleep 1
  expect 1 "another client's scanner holds the locks"
  [ "$(grep -c backup "$STUB_STATE/calls")" = 0 ] || { echo "FAIL backed up on a stray scanner"; exit 1; }
  grep -q 'scanner did not start' out
  kill -- -"$stray" 2>/dev/null || kill "$stray" 2>/dev/null || true
  rm -f "$cdp"/*.lock

  # The writer died during the backup and the watcher started another. All
  # the locks are held again, by the right scanner, and the scan the client
  # was waiting for was dropped when the first one died.
  reset ok
  touch "$STUB_STATE/restart-writer"
  expect 1 "writer restarted during the backup"
  grep -q 'did not last' out

  # A log that says Success and has no summary is not one.
  reset nosummary nosummary
  expect 1 "success log without a summary"
  grep -q 'no summary' out

  # A file deleted between scan and upload is not a failure. The same reason
  # given for a file that is still there is.
  reset vanished
  expect 0 "file vanished during the run"
  reset hidden
  expect 1 "file left out with a misleading reason"

  # An empty mount point is a readable directory. Only the list says it is
  # not the disk.
  reset ok
  echo /tmp/idrive-job-data > /tmp/idrive-job-not-mounted
  expect 1 "filesystem not mounted"
  grep -q 'not mounted: /tmp/idrive-job-data' out
  [ "$(grep -c backup "$STUB_STATE/calls")" = 1 ] || { echo "FAIL the rest was not backed up"; exit 1; }
  [ "$(grep -c edit "$STUB_STATE/calls")" = 1 ] || { echo "FAIL the set was sent more than once"; exit 1; }
  # While nothing changes the set is not sent again: a run after a send is
  # one where the client only half scans.
  expect 1 "filesystem still not mounted"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 1 ] || { echo "FAIL the set was sent again with nothing changed"; exit 1; }
  : > /tmp/idrive-job-not-mounted
  expect 0 "filesystem mounted again"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 2 ] || { echo "FAIL the set was not sent again once the filesystem was back"; exit 1; }
  if grep -q half-scan "$STUB_STATE/calls"; then echo "FAIL a backup ran with the old set left beside the new"; exit 1; fi

  # The client leaves the old set beside the current one when the set is
  # opened by hand, or a run is cut short. Nothing is sent on the next run,
  # so the job has to clear it by itself or the client only half scans.
  reset ok ok
  expect 0 "set sent"
  cp "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc" \
    "$STUB_STATE/user_profile/$(id -un)/acct/Backup/DefaultBackupSet/BackupsetFile.enc.bkp"
  expect 0 "old set left by something else"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 1 ] || { echo "FAIL the set was sent again with nothing changed"; exit 1; }
  if grep -q half-scan "$STUB_STATE/calls"; then echo "FAIL a backup ran with an old set left by something else"; exit 1; fi

  # The client dropped an entry for a reason the job did not foresee. The
  # run is red, and the set goes again next time: nothing here says the
  # client's set is the one wanted.
  reset ok ok
  touch "$STUB_STATE/skip-unknown"
  expect 1 "entry skipped for an unknown reason"
  rm "$STUB_STATE/skip-unknown"
  expect 0 "set sent again after an unknown skip"
  [ "$(grep -c edit "$STUB_STATE/calls")" = 2 ] || { echo "FAIL the set was not sent again after an unknown skip"; exit 1; }

  # A path that should be the read-only view and is a plain directory:
  # whatever is in it, it is not what was to be backed up.
  reset ok ok
  rc=0; ${viewJob}/bin/idrive-backup-job > out 2>&1 || rc=$?
  [ "$rc" = 1 ] || { echo "FAIL a missing view: exit $rc, wanted 1"; cat out; exit 1; }
  grep -q 'no read-only view: /tmp/idrive-job-data' out || { echo "FAIL a missing view: not named"; cat out; exit 1; }
  echo "ok a missing view"

  # A mount that does not answer: red at once and by name, before anything
  # looks at a path on it.
  reset ok
  echo /tmp/idrive-job-data > /tmp/idrive-job-not-mounted.hung
  expect 1 "mount not answering"
  grep -q 'not answering: /tmp/idrive-job-data' out
  grep -q 'nothing was backed up' out
  [ ! -s "$STUB_STATE/calls" ] || { echo "FAIL mount not answering: the client was run"; cat "$STUB_STATE/calls"; exit 1; }
  rm -f /tmp/idrive-job-not-mounted.hung

  reset ok
  chmod -R u+rwx "$data"; rm -rf "$data"
  expect 1 "missing path"
  grep -q 'missing: /tmp/idrive-job-data' out
  mkdir -p "$data"

  touch $out
''
