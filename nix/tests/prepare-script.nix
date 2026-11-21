{ runCommand, idrive-client, callPackage }:

let
  prepare = (callPackage ../start.nix { inherit idrive-client; }).mkPrepare {
    stateDir = "/tmp/idrive-state";
    timeZone = "Etc/UTC";
  };
in
runCommand "idrive-prepare-script" { } ''
  set -eu
  export HOME=$TMPDIR
  rm -rf /tmp/idrive-state

  "${prepare}/bin/idrive-prepare"
  test -d /tmp/idrive-state || { echo "state dir not created"; exit 1; }
  test -f /tmp/idrive-state/idrivecrontab.json || { echo "crontab json not created"; exit 1; }
  test -f /tmp/idrive-state/.idrive-version || { echo "version stamp missing"; exit 1; }

  # Running twice must not clobber user state. This is the property the old
  # idriveIt.orig copy-back hack got wrong for bind-mount users.
  echo "USERDATA" > /tmp/idrive-state/user_profile_marker
  # In daemon mode this file is the client's schedule.
  echo '{"schedule":"kept"}' > /tmp/idrive-state/idrivecrontab.json
  "${prepare}/bin/idrive-prepare"
  grep -q kept /tmp/idrive-state/idrivecrontab.json || {
    echo "second run emptied the client's schedule"; exit 1;
  }
  grep -q USERDATA /tmp/idrive-state/user_profile_marker || {
    echo "second run clobbered user state"; exit 1;
  }

  # A stale recorded version makes the client refuse every job, so prepare
  # has to fix it, but must not invent one for an account never set up.
  test ! -e /tmp/idrive-state/cache/version || { echo "invented cache/version"; exit 1; }
  mkdir -p /tmp/idrive-state/cache
  printf '0.0.0' > /tmp/idrive-state/cache/version
  "${prepare}/bin/idrive-prepare"
  [ "$(cat /tmp/idrive-state/cache/version)" = "${idrive-client.version}" ] || {
    echo "stale cache/version was left in place"; exit 1;
  }
  # Programs staged in the state directory are put back when they differ
  # from the package: a confined client can write there, and a client run by
  # hand would run what it left.
  py=/tmp/idrive-state/.app/Idrivelib/dependencies/python
  victim=$(find "$py" -type f -print -quit)
  echo tampered > "$victim"
  echo planted > "$py/planted.py"
  for f in /tmp/idrive-state/idevsutil*; do [ -e "$f" ] && echo tampered > "$f"; done
  "${prepare}/bin/idrive-prepare"
  if grep -qx tampered "$victim" || [ -e "$py/planted.py" ]; then
    echo "a changed helper tree was left in place"; exit 1
  fi
  for f in /tmp/idrive-state/idevsutil*; do
    [ -e "$f" ] || continue
    if grep -qx tampered "$f"; then echo "a changed transfer program was left in place"; exit 1; fi
  done
  # And an untouched one is left alone, so a running client keeps its files.
  before=$(stat -c %i "$py")
  "${prepare}/bin/idrive-prepare"
  [ "$(stat -c %i "$py")" = "$before" ] || { echo "the helper tree was replaced with nothing changed"; exit 1; }
  echo ok > $out
''
