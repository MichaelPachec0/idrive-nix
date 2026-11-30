{ lib, runtimeShell, writeShellApplication, writeShellScriptBin, writeText, coreutils, findutils, gnugrep, perl, util-linux }:

# One backup run for a systemd timer. The client's exit code says nothing: it
# is 0 for a failed job, for no stored login, and for a run that skipped files
# it could not read. So the verdict comes from the log the run leaves behind.
#
# paths is the backup set. Nix owns it, so it replaces whatever the client holds
# when either side changed. settleSeconds is the wait after pushing a set, while
# the client rescans.
#
# notMountedFile, when given, lists filesystems that should be mounted in or
# around the paths and are not. Their empty mount points would otherwise pass
# as directories with nothing in them.
#
# viewPaths are the paths that must be read through a bindfs view (non-root
# with readAllFiles). readyTimeout is how long the client's scanner gets to
# come up.
{ client, stateDir, paths, settleSeconds ? 15, notMountedFile ? null, viewPaths ? [ ]
, readyTimeout ? 90 }:
let
  # The client drops an entry whose parent is in the set too, and says so in
  # the same words as for an entry it could not take. Only the outer ones are
  # sent; the inner ones are still checked for readability.
  inside = outer: p: outer == p || lib.hasPrefix (if outer == "/" then outer else "${outer}/") p;
  setPaths = lib.unique (lib.filter (p: !lib.any (o: o != p && inside o p) paths) paths);
  setFile = writeText "idrive-backup-set" (lib.concatLines setPaths);

  # --edit-job-sets opens the set in an editor. This one writes the wanted set
  # and exits. The client's messages are keyed by editor name, hence nano.
  editor = writeShellScriptBin "nano" ''
    for target; do :; done
    ${coreutils}/bin/cat ${setFile} > "$target"
    # The client has just put the old set beside the one being edited, and
    # with that there its next scan only compares the two: a directory that
    # was already in the set is not walked. Removed here, before the client
    # asks for that scan.
    ${coreutils}/bin/rm -f "''${target%/*}"/BackupsetFile.enc.bkp
  '';

  # The client walks the set in Perl and drops what `-r` rejects. A file gets one
  # [INFORMATION] line and a directory gets none, and the job still says Success.
  # This repeats the same test, because `-r` reads the mode bits and ignores
  # ACLs, so `test -r` or find -readable would disagree with the client.
  checkReadable = writeText "idrive-check-readable.pl" ''
    use strict;
    use File::Find;
    my $bad = 0;
    sub report { $bad++; print "$_[0]\n" if $bad <= 50; }
    my @roots;
    for my $path (@ARGV) {
      # The client drops a set entry that is a symlink, and says the set was
      # updated all the same.
      if (-l $path) { report("symlink: $path (the client skips it; name what it points to)"); }
      elsif (-e $path) { push @roots, $path; }
      else { report("missing: $path"); }
    }
    find({ no_chdir => 1, wanted => sub {
      my $path = $File::Find::name;
      return if -l $path;
      if (-d _) {
        # opendir as well: a directory can pass the mode bits and still refuse,
        # and File::Find would then skip it without a word.
        if (-r $path && -x $path && opendir(my $handle, $path)) { closedir($handle); return; }
        $File::Find::prune = 1;
      } elsif (-r $path) {
        return;
      }
      # Gone since the directory was read: not there to back up either.
      return unless lstat($path);
      report("unreadable: $path");
    } }, @roots) if @roots;
    print "$bad path(s) will not be backed up\n" if $bad;
    exit($bad ? 1 : 0);
  '';
in
writeShellApplication {
  name = "idrive-backup-job";
  runtimeInputs = [ coreutils findutils gnugrep perl util-linux ];
  text = ''
    state=${lib.escapeShellArg stateDir}
    client=${lib.escapeShellArg client}
    settle=${toString settleSeconds}

    shopt -s nullglob
    configs=("$state/user_profile/$(id -un)"/*/CONFIGURATION_FILE)
    shopt -u nullglob
    if [ "''${#configs[@]}" -ne 1 ]; then
      echo "idrive-backup-job: expected one linked account, found ''${#configs[@]}" >&2
      exit 1
    fi
    job=$(dirname "''${configs[0]}")/Backup/DefaultBackupSet
    logs=$job/LOGS
    stamp=$state/.backup-set
    status=0

    # Scheduled and continuous jobs log to the same directory, and a continuous
    # one keeps touching its log. Only a manual log that was not there before
    # is this run's, whatever the clock or the other jobs did meanwhile.
    manual_logs() { find "$logs" -maxdepth 1 -name '*_Manual' -printf '%f\n' 2>/dev/null | sort || true; }
    # What decides whether the set is sent again: the set as Nix has it, as
    # the client has it, and what is wrong with the paths right now. The last
    # is there because the client drops a path that is missing when the set
    # is sent, so the set has to go again once the path is back. It is not
    # simply sent on every run while something is wrong: a run after a set
    # change is one where the client only half looks at the paths it already
    # knew.
    problems=""
    fingerprint() {
      { cat ${setFile}; cat "$job/BackupsetFile.enc" 2>/dev/null || true; printf '%s\n' "$problems"; } \
        | sha256sum | cut -d' ' -f1
    }

    # The client does not walk the disk when it backs up. It uploads what a
    # local database lists, and asks a scanner process to refresh that first.
    # With no scanner running it carries on with the old list and still says
    # Success, with every new file left out. So the scanner is started here,
    # for this run, and the backup waits until it holds its lock. Started by
    # the job, it also sees exactly the files the job does.
    #
    # "Running" is the client's own test, made before every backup: the
    # watcher and the database writer each hold a lock, and either a halt
    # file exists or two more services hold theirs. If the test fails the
    # client kills what is there, starts new ones and, finding the writer not
    # yet up a second later, skips the scan. So the same test is made here,
    # first, and waited for.
    #
    # Each lock has to be held by this run's scanner. Another one, left by a
    # client run by hand, may not see the files this job sees, and any file
    # on the machine can share an inode number.
    cdp=$(dirname "''${configs[0]}")/CDP
    halt=$state/.app/.haltcdp
    held() {
      local inode pid
      inode=$(stat -c %i "$cdp/$1" 2>/dev/null) || return 1
      while read -r _ _ _ _ pid _; do
        # Field 5 of stat, counted after the name, which may hold spaces.
        if [ "$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f3)" = "$scanner" ]; then
          return 0
        fi
      done < <(grep -E "FLOCK.*:$inode " /proc/locks || true)
      return 1
    }
    # The processes holding the two locks, to tell a writer that was
    # restarted during the backup from one that was there all along.
    holders() {
      local lock inode
      for lock in watcher.lock dbwrite.lock; do
        inode=$(stat -c %i "$cdp/$lock" 2>/dev/null) || continue
        # Only this run's: any file on the machine can share the number.
        grep -E "FLOCK.*:$inode " /proc/locks | while read -r _ _ _ _ pid _; do
          if [ "$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f3)" = "$scanner" ]; then
            echo "$lock $pid"
          fi
        done || true
      done | sort
    }
    scanner_ready() {
      held watcher.lock && held dbwrite.lock \
        && { [ -f "$halt" ] || { held cdpclient.lock && held cdpserver.lock; }; }
    }
    wait_for_scanner() {
      for _ in $(seq 1 ${toString readyTimeout}); do
        if scanner_ready; then return 0; fi
        if ! kill -0 -- -"$scanner" 2>/dev/null; then
          echo "idrive-backup-job: the client's scanner exited. Another IDrive client may be running, started by hand; it has to end first" >&2
          return 1
        fi
        sleep 1
      done
      echo "idrive-backup-job: the client's scanner did not start, so a backup would use a stale file list" >&2
      return 1
    }

    # Returns 1 only when the job itself failed. Files it left out still count
    # as a run, and turn the unit red through status.
    run_once() {
      local before log="" rc=0 failed scanning
      wait_for_scanner || return 1
      scanning=$(holders)
      before=$(manual_logs)
      "$client" --backup --silent </dev/null || rc=$?
      # Still this run's scanner? If the client replaced it, or it died, the
      # scan was skipped or cut short and the log says Success all the same.
      if ! scanner_ready || [ "$(holders)" != "$scanning" ]; then
        # Not retried: nothing here can bring this run's scanner back.
        echo "idrive-backup-job: the scanner did not last through the backup, so the file list may be stale" >&2
        exit 1
      fi
      for _ in $(seq 1 30); do
        log=$(comm -13 <(printf '%s\n' "$before") <(manual_logs) | tail -n 1)
        case "$log" in
          *Running*) sleep 1 ;;
          *) break ;;
        esac
      done
      if [ -z "$log" ]; then
        echo "idrive-backup-job: no new log, the job did not run (client exit $rc)" >&2
        return 1
      fi
      case "$log" in
        *_Success_*) ;;
        *)
          echo "idrive-backup-job: client reported $log" >&2
          return 1
          ;;
      esac
      grep -E 'Files (considered|backed up now|failed)' "$logs/$log" || true
      failed=$(grep -oE 'Files failed to backup ?: [0-9]+' "$logs/$log" | grep -oE '[0-9]+$' | sort -rn | head -n 1 || true)
      if [ -z "$failed" ]; then
        echo "idrive-backup-job: $log has no summary, so it is not taken as a success" >&2
        return 1
      fi
      if [ "$failed" != 0 ]; then
        status=1
      fi
      # Files the client left out. One that has simply been deleted since the
      # scan is not a problem, but the client gives the same reason for some
      # files it could not read, so the reason alone cannot tell them apart.
      if ! perl -ne '
          next unless /\[INFORMATION\] \[(.*)\]\. Reason:? *(.*)/;
          my ($file, $reason) = ($1, $2);
          next if index($reason, "No such file or directory") >= 0 && !lstat($file) && $!{ENOENT};
          print; $left = 1;
          END { exit($left ? 1 : 0) }
        ' "$logs/$log"; then
        status=1
      fi
    }

    ${lib.optionalString (notMountedFile != null) ''
      # A mount that does not answer (a network server gone) holds every
      # look at a path on it, this job's and the client's, until the unit's
      # timeout, with nothing said. Better red at once and by name.
      if [ -s ${lib.escapeShellArg "${notMountedFile}.hung"} ]; then
        sed 's/^/not answering: /' ${lib.escapeShellArg "${notMountedFile}.hung"}
        echo "nothing was backed up: a path on a mount that does not answer would hold the run"
        exit 1
      fi
    ''}
    dropped=0
    if ! check=$(perl ${checkReadable} ${lib.escapeShellArgs paths}); then
      status=1
      # These the client leaves out of the set.
      if grep -qE '^(missing|symlink): ' <<< "$check"; then
        dropped=1
        problems+=$(grep -E '^(missing|symlink): ' <<< "$check")$'\n'
      fi
    fi
    [ -z "$check" ] || printf '%s\n' "$check"
    ${lib.optionalString (notMountedFile != null) ''
      if [ -s ${lib.escapeShellArg notMountedFile} ]; then
        sed 's/^/not mounted: /' ${lib.escapeShellArg notMountedFile}
        status=1
        problems+=$(cat ${lib.escapeShellArg notMountedFile})$'\n'
      fi
    ''}
    ${lib.concatMapStrings (p: ''
      # A view that is not there leaves the real path, or an empty directory,
      # in its place.
      # A path that is a single file has no view and is read as it is.
      # Asked of the path itself, not looked up in the mount table: under a
      # stack of mounts on one path the table does not say which is on top.
      case "$([ ! -d ${lib.escapeShellArg p} ] && echo fuse || stat -f -c %T ${lib.escapeShellArg p} 2>/dev/null || true)" in
        fuse*) ;;
        *)
          echo "no read-only view: ${p} (is its filesystem mounted?)"
          status=1
          problems+="no view ${p}"$'\n'
          ;;
      esac
    '') viewPaths}

    # The launcher refreshes the client's files in the state directory when
    # the package changed. Once here, so that the scanner and the set update
    # below do not both do it at the same time.
    if ! prepared=$("$client" --version </dev/null 2>&1); then
      echo "idrive-backup-job: the client does not start:" >&2
      tail -n 5 <<< "$prepared" >&2
      exit 1
    fi

    # A halt file left from an earlier run would pass for this one's.
    rm -f "$halt"
    # Left by the client when its set was opened by hand, or by a run that
    # was cut short. With it there the next scan skips every directory that
    # was already in the set.
    rm -f "$job/BackupsetFile.enc.bkp"
    set -m
    "$client" --utilities --watcher-service </dev/null >/dev/null 2>&1 &
    scanner=$!
    set +m
    # Its own process group, so the writer it forks goes with it.
    # shellcheck disable=SC2329
    stop_scanner() {
      kill -- -"$scanner" 2>/dev/null || return 0
      for _ in $(seq 1 20); do
        kill -0 -- -"$scanner" 2>/dev/null || break
        sleep 0.5
      done
      kill -KILL -- -"$scanner" 2>/dev/null || true
      wait "$scanner" 2>/dev/null || true
    }
    trap stop_scanner EXIT

    attempts=1
    if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$(fingerprint)" ]; then
      echo "idrive-backup-job: updating the backup set"
      # Not waited for here: with no set yet the scanner has nothing to hold
      # its lock for. It is waited for before each backup.
      # script runs its command through $SHELL, which is nologin for a system
      # user. The pty is there because the client wants a terminal.
      out=$(EDITOR=${editor}/bin/nano TERM=dumb SHELL=${runtimeShell} \
        script -qec "$client --edit-job-sets backup" /dev/null </dev/null || true)
      if ! grep -q 'Backupset is updated' <<< "$out"; then
        echo "idrive-backup-job: the client did not accept the backup set" >&2
        tail -n 5 <<< "$out" >&2
        exit 1
      fi
      # The client keeps the set as it was next to the new one, and with
      # that file there the next scan only compares: a directory already in
      # the set, whose own timestamp has not changed, is not walked, and
      # what changed further down is not uploaded. Without the file the scan
      # is a full one.
      rm -f "$job/BackupsetFile.enc.bkp"
      if grep -q 'Skipped' <<< "$out"; then
        echo "idrive-backup-job: the client left entries out of the backup set:" >&2
        grep 'Skipped' <<< "$out" >&2 || true
        status=1
      fi
      if grep -q 'Skipped' <<< "$out" && [ "$dropped" = 0 ]; then
        # Left out for a reason not known here, so not one that can be
        # watched for. The set goes again next time.
        rm -f "$stamp"
      else
        fingerprint > "$stamp.tmp"
        mv "$stamp.tmp" "$stamp"
      fi
      # The scanner restarts its writer when the set changes.
      sleep "$settle"
      # The first backup after a set change has failed for no visible reason,
      # and passed when run again.
      attempts=2
    fi

    until run_once; do
      attempts=$((attempts - 1))
      if [ "$attempts" -le 0 ]; then
        exit 1
      fi
      sleep "$settle"
    done
    exit "$status"
  '';
}
