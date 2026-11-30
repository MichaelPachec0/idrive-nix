{ runCommand, python3, bash, coreutils, gnugrep }:

# Exercises nix/setup-driver.py against a fake client, because the paths past
# the password prompt cannot be reached in CI: they need a real account. The
# fake client refuses a stdin that is not a terminal, as the real one does
# (its helper checks sys.stdin.isatty() before asking for the password), and
# records every answer it receives, so each scenario can assert what was
# actually typed as well as how the run ended.
runCommand "idrive-setup-driver" {
  nativeBuildInputs = [ python3 bash coreutils gnugrep ];
  driver = ../setup-driver.py;
} ''
  set -u
  mkdir work
  cd work

  cat > client <<'FAKE'
  #!/usr/bin/env bash
  [ -t 0 ] || { echo "Invalid_arguments"; exit 1; }
  ask() { printf '%s' "$1"; IFS= read -r a; printf '%s\n' "$a" >> "$ANSWERS"; }
  linked() {
    mkdir -p "$STATE/user_profile/$(id -un)/someone/.userInfo" "$STATE/cache"
    echo encoded > "$STATE/user_profile/$(id -un)/someone/.userInfo/IDPWD"
    echo conf > "$STATE/user_profile/$(id -un)/someone/CONFIGURATION_FILE"
    echo someone > "$STATE/cache/idriveuser.txt"
  }
  keyfile() {
    mkdir -p "$STATE/user_profile/$(id -un)/someone/.userInfo"
    echo encoded > "$STATE/user_profile/$(id -un)/someone/.userInfo/IDPVT"
  }
  login() {
    printf 'Choose a method to authenticate your IDrive account:\n'
    printf '      1) Login using IDrive credentials\n'
    printf '      2) Login using the SSO account\n'
    ask 'Enter your choice: '
    ask 'Enter your IDrive username: '
    ask 'Enter your IDrive password: '
  }
  encmenu() {
    printf 'Configure your IDrive account with encryption key\n'
    printf '      1) Default encryption key\n      2) Private encryption key\n'
    ask 'Enter your choice: '
  }
  case "$SCENARIO" in
    default) login; encmenu; linked ;;
    private) login; encmenu
      ask 'Set your encryption key: '; ask 'Confirm your encryption key: '; keyfile; linked ;;
    existing-private) login; ask 'Enter your encryption key: '; keyfile; linked ;;
    rejected-key) login; ask 'Enter your encryption key: '; linked
      echo 'Invalid encryption key. Try again.'; exit 0 ;;
    key-not-used) login; encmenu; linked ;;
    device-menu) login
      printf 'Multiple backup locations are configured with this account. Enter your choice: \n'
      printf '      1) Create new Backup Location\n      2) Select from existing Backup Locations\n'
      ask 'Enter your choice: '; linked ;;
    two-factor) login; ask 'Enter the verification code: '; linked ;;
    unknown-prompt) login; ask 'Something IDrive added later: '; linked ;;
    wrong-password) login
      echo 'Failed to authenticate user "someone". Try again.'
      ask 'Enter your IDrive password: ' ;;
    silent-success) login ;;
    network-down) login
      echo 'Failed to authenticate user "someone". Failed to establish a new connection. Try again.' ;;
    bad-credentials) login
      echo 'Failed to authenticate user "someone". Username or Password not found. Try again.' ;;
    linked-but-failed) login; encmenu; linked; exit 1 ;;
    reconfigure) linked; ask 'Your account is already configured. Do you want to reconfigure it? (y/n)'; exit 1 ;;
    echoes-secret) login; IFS= read -r p < "$PASSWORD_COPY"; echo "debug $p"; exit 1 ;;
    helper-broken) login; echo "'helpers' object has no attribute '_helpers__servicepath'"; exit 1 ;;
    hangs) login; sleep 60 ;;
  esac
  FAKE
  sed -i 's/^  //' client
  sed -i "1s|.*|#!${bash}/bin/bash|" client
  chmod +x client

  printf 'hunter2-pass  \n' > pw
  printf 'priv-key-123\n' > key
  printf 'someone\n' > user
  fails=0

  # run NAME EXPECTED_EXIT EXPECTED_ANSWERS [driver args...]
  run() {
    name=$1; want=$2; answers=$3; shift 3
    rm -rf state answers out; mkdir state; : > answers
    got=0
    SCENARIO=$name STATE=$PWD/state ANSWERS=$PWD/answers PASSWORD_COPY=$PWD/pw \
      python3 "$driver" --client "$PWD/client" --state "$PWD/state" \
      --username-file user --password-file pw \
      --idle-timeout 2 --timeout 20 "$@" > out 2>&1 || got=$?
    have=$(paste -sd, answers)
    if [ "$got" != "$want" ] || [ "$have" != "$answers" ]; then
      echo "FAIL $name: exit $got (want $want), answers [$have] (want [$answers])"
      cat out
      fails=$((fails + 1))
    else
      echo "ok   $name"
    fi
  }

  run default 0 '1,someone,hunter2-pass,1'
  run private 0 '1,someone,hunter2-pass,2,priv-key-123,priv-key-123' --encryption-key-file key
  run existing-private 0 '1,someone,hunter2-pass,priv-key-123' --encryption-key-file key
  run reconfigure 0 'n'

  # The client exits 0 here with its login files already written.
  run rejected-key 1 '1,someone,hunter2-pass,priv-key-123' --encryption-key-file key
  grep -q 'rejected the encryption key' out || { echo "FAIL rejected-key: not named"; fails=$((fails + 1)); }
  # The key was typed and the output logged, so this is where it could leak.
  grep -q 'encryption key: \[redacted\]' out || { echo "FAIL rejected-key: output was not logged"; cat out; fails=$((fails + 1)); }
  if grep -q 'priv-key-123' out; then echo "FAIL rejected-key: the key reached the log"; fails=$((fails + 1)); fi
  # A key was supplied, so a run that stored none did not do what was asked.
  run key-not-used 1 '1,someone,hunter2-pass,2' --encryption-key-file key
  # A private-key account with no key supplied has nothing safe to answer.
  run existing-private 1 '1,someone,hunter2-pass'
  # Picking here could create a new device and orphan the old backup set.
  run device-menu 1 '1,someone,hunter2-pass'
  grep -q 'by hand' out || { echo "FAIL device-menu: no guidance"; fails=$((fails + 1)); }
  run two-factor 1 '1,someone,hunter2-pass'
  grep -q 'two-factor' out || { echo "FAIL two-factor: not named"; fails=$((fails + 1)); }
  # A prompt nobody knows looks the same as a client waiting on a dead
  # network, so it gets the same few retries and no more.
  run unknown-prompt 1 '1,someone,hunter2-pass'
  grep -qx 1 state/.setup-retry || { echo "FAIL unknown-prompt: no bounded retry"; fails=$((fails + 1)); }
  # One attempt only: retrying a bad secret risks locking the account.
  run wrong-password 1 '1,someone,hunter2-pass'
  # Exit status and files must both agree before setup counts as done.
  run silent-success 1 '1,someone,hunter2-pass'
  run linked-but-failed 1 '1,someone,hunter2-pass,1'
  # Only a network failure may be retried: retrying a rejected password is
  # how an account gets locked.
  run network-down 1 '1,someone,hunter2-pass'
  [ -e state/.setup-retry ] || { echo "FAIL network-down: no retry marker"; fails=$((fails + 1)); }
  run bad-credentials 1 '1,someone,hunter2-pass'
  [ ! -e state/.setup-retry ] || { echo "FAIL bad-credentials: would retry a bad password"; fails=$((fails + 1)); }
  run helper-broken 1 '1,someone,hunter2-pass'
  grep -q 'packaging fault' out || { echo "FAIL helper-broken: not named"; fails=$((fails + 1)); }
  run hangs 1 '1,someone,hunter2-pass'
  grep -qx 1 state/.setup-retry || { echo "FAIL hangs: no retry after a hang"; fails=$((fails + 1)); }
  [ ! -e state/.setup-failed ] || { echo "FAIL hangs: a hang counted as a rejection"; fails=$((fails + 1)); }
  # What the client had printed by then is logged, with the secrets out.
  grep -q 'client output so far' out || { echo "FAIL hangs: nothing logged"; fails=$((fails + 1)); }
  if grep -qE 'hunter2-pass|someone' out; then echo "FAIL hangs: a secret reached the log"; fails=$((fails + 1)); fi

  # again NAME EXPECTED_EXIT EXPECTED_ANSWERS: like run, on the state left by
  # the run before it.
  again() {
    name=$1; want=$2; answers=$3; shift 3
    : > answers; got=0
    SCENARIO=$name STATE=$PWD/state ANSWERS=$PWD/answers PASSWORD_COPY=$PWD/pw \
      python3 "$driver" --client "$PWD/client" --state "$PWD/state" \
      --username-file user --password-file "''${PW:-pw}" \
      --idle-timeout 2 --timeout 20 "$@" > out 2>&1 || got=$?
    have=$(paste -sd, answers)
    if [ "$got" != "$want" ] || [ "$have" != "$answers" ]; then
      echo "FAIL $name (again): exit $got (want $want), answers [$have] (want [$answers])"
      cat out
      fails=$((fails + 1))
    else
      echo "ok   $name (again)"
    fi
  }

  # The retry timer stops after a few hangs: it may be a prompt, not the
  # network.
  echo 6 > state/.setup-retry
  again hangs 1 '1,someone,hunter2-pass'
  [ ! -e state/.setup-retry ] || { echo "FAIL hangs: retried without end"; fails=$((fails + 1)); }
  # And the count does not start over at the next boot.
  again hangs 1 ""
  [ ! -e state/.setup-retry ] || { echo "FAIL hangs: the cap restarted"; fails=$((fails + 1)); }

  # Setup stopped for a person to finish it, and they did. The record of the
  # stopped run must not keep setup from seeing the linked profile.
  run device-menu 1 '1,someone,hunter2-pass'
  mkdir -p "state/user_profile/$(id -un)/someone/.userInfo" state/cache
  echo encoded > "state/user_profile/$(id -un)/someone/.userInfo/IDPWD"
  echo conf > "state/user_profile/$(id -un)/someone/CONFIGURATION_FILE"
  echo someone > state/cache/idriveuser.txt
  again reconfigure 0 'n'

  # A rejected key leaves a profile that looks linked, and a client that
  # would only ask whether to reconfigure. That must not pass as success.
  run rejected-key 1 '1,someone,hunter2-pass,priv-key-123' --encryption-key-file key
  again reconfigure 1 "" --encryption-key-file key
  grep -q 'not sent again' out || { echo "FAIL rejected-key: accepted on the next start"; cat out; fails=$((fails + 1)); }
  # Nor with the key file corrected, which is what the message asks for: the
  # profile still has no key in it.
  echo right-key-456 > key2
  again reconfigure 1 'n' --encryption-key-file key2
  grep -q 'holds no encryption key' out || { echo "FAIL rejected-key: keyless profile accepted"; cat out; fails=$((fails + 1)); }

  # A rejected password is sent once. Nothing reaches the client the second
  # time, however the unit came to be started again.
  run bad-credentials 1 '1,someone,hunter2-pass'
  [ -s state/.setup-failed ] || { echo "FAIL bad-credentials: not recorded"; fails=$((fails + 1)); }
  if grep -q 'hunter2' state/.setup-failed; then echo "FAIL the record holds the password"; fails=$((fails + 1)); fi
  again default 1 ""
  grep -q 'not sent again' out || { echo "FAIL resend: not explained"; fails=$((fails + 1)); }
  # The same when the client asks for the password again and does not
  # exit: that is a rejection too.
  run wrong-password 1 '1,someone,hunter2-pass'
  [ -s state/.setup-failed ] || { echo "FAIL wrong-password: not recorded"; fails=$((fails + 1)); }
  again default 1 ""
  grep -q 'not sent again' out || { echo "FAIL resend after a second prompt: not explained"; fails=$((fails + 1)); }
  run bad-credentials 1 '1,someone,hunter2-pass'
  # A changed secret is a new attempt, and success clears the record.
  printf 'other-pass\n' > pw2
  PW=pw2 again default 0 '1,someone,other-pass,1'
  [ ! -e state/.setup-failed ] || { echo "FAIL the record outlived a success"; fails=$((fails + 1)); }

  # A network failure is not a rejection, and its marker does not outlive the
  # next run: left behind, the timer would resend a password rejected later.
  run network-down 1 '1,someone,hunter2-pass'
  [ ! -e state/.setup-failed ] || { echo "FAIL network-down: counted as a rejection"; fails=$((fails + 1)); }
  again bad-credentials 1 '1,someone,hunter2-pass'
  [ ! -e state/.setup-retry ] || { echo "FAIL a stale retry marker survived a rejection"; fails=$((fails + 1)); }

  # The username came from a secret file, so it stays out of the log too.
  run bad-credentials 1 '1,someone,hunter2-pass'
  if grep -q 'someone' out; then echo "FAIL the username reached the log"; fails=$((fails + 1)); fi

  # Has to be a failing run: output is only logged on failure, so a secret
  # echoed during a successful one would never be at risk.
  run echoes-secret 1 '1,someone,hunter2-pass'
  grep -q 'debug \[redacted\]' out || { echo "FAIL echoes-secret: output was not logged"; fails=$((fails + 1)); }
  if grep -q 'hunter2-pass' out; then
    echo "FAIL echoes-secret: the password reached the log"
    fails=$((fails + 1))
  fi

  # Refused before the client is started, so nothing is typed, and for the
  # stated reason. SCENARIO is one that would link if it were reached.
  rm -rf state; mkdir state; : > answers
  printf '  \n' > blank
  if SCENARIO=default STATE=$PWD/state ANSWERS=$PWD/answers python3 "$driver" --client "$PWD/client" --state "$PWD/state" \
      --username-file user --password-file blank > out 2>&1; then
    echo "FAIL blank: an all-whitespace password was accepted"
    fails=$((fails + 1))
  fi
  grep -q 'is empty' out && [ ! -s answers ] || { echo "FAIL blank: not refused up front"; cat out; fails=$((fails + 1)); }
  printf 'two words\n' > badkey
  if SCENARIO=private STATE=$PWD/state ANSWERS=$PWD/answers python3 "$driver" --client "$PWD/client" --state "$PWD/state" \
      --username-file user --password-file pw --encryption-key-file badkey > out 2>&1; then
    echo "FAIL badkey: a key with whitespace was accepted"
    fails=$((fails + 1))
  fi
  grep -q 'contains whitespace' out && [ ! -s answers ] || { echo "FAIL badkey: not refused up front"; cat out; fails=$((fails + 1)); }

  [ "$fails" = 0 ] || exit 1
  touch $out
''
