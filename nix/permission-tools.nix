{ lib, symlinkJoin, writeShellApplication, writeShellScript, acl, bubblewrap, coreutils, findutils, gawk, gnugrep, gnused }:

# The client stores file content and mtime only. Anything it creates on restore
# comes back 0777 root:root, and symlinks do not come back at all. These tools
# keep that metadata in two files inside each tree, so a tree that is backed up
# carries its own record. The file names are fixed because the restore side has
# to find them in a tree that may have moved.
let
  runtimeInputs = [ acl bubblewrap coreutils findutils gawk gnugrep gnused ];

  # The paths a record gives to the user and group the client runs as (root,
  # or those named), open to all and with no special bit: what the client
  # makes of everything it restores.
  restoredLooking = writeShellScript "idrive-restored-looking" ''
    LC_ALL=C ${gawk}/bin/awk -v user="$2" -v group="$3" 'BEGIN { RS = ""; FS = "\n" } {
      f = ""; o = 0; g = 0; u = 0; gr = 0; ot = 0; fl = 0
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^# file: /) f = substr($i, 9)
        else if ($i == "# owner: root" || $i == "# owner: " user) o = 1
        else if ($i ~ /^# group: /) g = 1
        else if ($i ~ /^# flags:/) fl = 1
        else if ($i == "user::rwx") u = 1
        else if ($i == "group::rwx") gr = 1
        else if ($i == "other::rwx") ot = 1
      }
      if (f != "" && o && g && u && gr && ot && !fl) print f
    }' "$1" | LC_ALL=C ${coreutils}/bin/sort -u
  '';

  # The part of a restore that writes. It runs with the tree as the only
  # writable thing in its mount namespace, so no path in a record can reach
  # outside it, whether through an escape setfacl decodes, a symlink already in
  # the tree, or one an earlier record created. The checks before it are a
  # second line, not the boundary.
  apply = writeShellScript "idrive-apply-permissions" ''
    set -u
    export PATH=${lib.makeBinPath [ acl coreutils findutils gnused ]}
    status=0
    cd /tree || exit 1

    # Only what the client could have made is touched: owned by root or by
    # the user the client runs as, and open to all, as everything it
    # restores is (a directory may also carry the setgid bit of the one it
    # was made in). The entry for anything else is left out and the thing
    # itself is not touched at all.
    #
    # The record goes by path, and in a tree in use a path may hold something
    # other than what was recorded there. Whoever owns a directory can move
    # another user's file onto a name the record gives to them, and would be
    # handed it; or put a setuid program of their own on a name the record
    # gives to root. Neither looks like a restored file. It also means a
    # run on a tree in use leaves the files in use alone: their setgid
    # directories, their owners, their modes.
    #
    # If the look fails nothing is applied.
    LC_ALL=C find . ! -type l ! \( \( -uid 0 -o -uid "$1" \) \
        \( -type d \( -perm 0777 -o -perm 2777 \) -o ! -type d -perm 0777 \) \) \
        -exec getfacl -p -- {} + > /scratch/found \
      || { echo "idrive-restore-permissions: could not look at every file, nothing was applied" >&2; exit 1; }
    # The names as getfacl writes them, to match the record's.
    sed -n 's/^# file: \(\.\/\)\?//p' /scratch/found > /scratch/other || exit 1
    LC_ALL=C ${gawk}/bin/awk '
      BEGIN { RS = ""; FS = "\n"; ORS = "\n\n" }
      FILENAME == ARGV[1] { n = split($0, names, "\n"); for (i = 1; i <= n; i++) skip["# file: " names[i]] = 1; next }
      { name = $1; sub(/^# file: \.\//, "# file: ", name) }
      !(name in skip)
    ' /scratch/other /work/acl > /scratch/acl || exit 1
    record=/scratch/acl
    if [ -s /scratch/other ]; then
      echo "idrive-restore-permissions: $(wc -l < /scratch/other) files and directories do not look restored (the client's own and open to all) and were left as they are" >&2
    fi

    # A path the manifest names may be gone from a partial restore. setfacl
    # says so and carries on with the rest.
    setfacl -P --restore="$record" || status=1

    # The two records come back 0777 like everything else. Closed here and
    # not by the caller, which has the whole machine in reach: in here a link
    # put in their place leads nowhere worth reaching.
    for record in .idrive-perms.acl .idrive-links; do
      if [ -f "$record" ] && [ ! -L "$record" ]; then chmod 0600 "$record" || status=1; fi
    done

    if [ -f /work/links ]; then
      while IFS= read -r -d "" path && IFS= read -r -d "" target && IFS= read -r -d "" who; do
        [ ! -e "$path" ] && [ ! -L "$path" ] || continue
        if [ ! -d "$(dirname -- "$path")" ]; then
          echo "idrive-restore-permissions: cannot recreate $path: no parent directory" >&2
          status=1
          continue
        fi
        ln -s -- "$target" "$path" || { status=1; continue; }
        chown -h -- "$who" "$path" || status=1
      done < /work/links
    fi
    exit "$status"
  '';

  save = writeShellApplication {
    name = "idrive-save-permissions";
    inherit runtimeInputs;
    text = ''
      usage() {
        echo "usage: idrive-save-permissions [--owner USER:GROUP] [--absent-list FILE] [--accept-open] [--accept-empty] DIR..." >&2
        exit 2
      }

      # --absent-list names a file listing, one to a line, the directories a
      # filesystem is expected at and is not. A tree on one of those is left
      # alone: what is at its path then is the empty directory underneath,
      # and a record of that would replace the real one and be backed up as
      # the newest. So is a tree that holds one, whose record would lose
      # everything on it. The list comes from outside because this may run
      # in a mount namespace where the tree is a mount point either way.
      owner=root:root
      absent=()
      accept_open=0
      accept_empty=0
      while [ $# -gt 0 ]; do
        case $1 in
          --accept-open) accept_open=1; shift ;;
          --accept-empty) accept_empty=1; shift ;;
          --owner) [ $# -ge 2 ] || usage; owner=$2; shift 2 ;;
          --absent-list)
            [ $# -ge 2 ] || usage
            while IFS= read -r line; do
              [ -z "$line" ] || absent+=("''${line%/}")
            done < "$2"
            shift 2 ;;
          --) shift; break ;;
          -*) usage ;;
          *) break ;;
        esac
      done
      [ $# -ge 1 ] || usage

      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT
      status=0

      for root in "$@"; do
        # An unplugged disk is not a failure, the same as for backupPaths.
        if [ ! -d "$root" ]; then
          echo "idrive-save-permissions: skipping $root: not a directory" >&2
          continue
        fi
        for mount in "''${absent[@]}"; do
          case ''${root%/}/ in
            "$mount"/*)
              echo "idrive-save-permissions: skipping $root: $mount is not mounted" >&2
              continue 2 ;;
          esac
          case $mount/ in
            "''${root%/}"/*)
              echo "idrive-save-permissions: skipping $root: $mount, inside it, is not mounted" >&2
              continue 2 ;;
          esac
        done

        # A record anyone can write is one the client restored and nobody
        # has applied yet: applying it is what closes it. The tree around it
        # is 0777 root for the same reason, and a record of that would
        # replace the one that knows better.
        if [ -n "$(find "$root/.idrive-perms.acl" -maxdepth 0 -type f -perm -o+w 2>/dev/null)" ]; then
          echo "idrive-save-permissions: $root holds a restored record that has not been applied." >&2
          echo "Run idrive-restore-permissions on it first; keeping that record" >&2
          status=1
          continue
        fi

        # Written outside the tree and moved in, so a failed scan leaves the
        # previous record in place and never a partial one.
        #
        # A file that goes away during the scan makes both tools exit
        # non-zero. On a tree in use that is most runs, and it is no reason
        # to keep an old record: only other errors are.
        #
        # Through cat, because getfacl does not notice that it could not
        # write: with the work directory full it stops short and exits 0,
        # and the short record would replace a whole one.
        scanned=0
        (cd "$root" && LC_ALL=C getfacl -R -p . 2> "$work/errors" | cat > "$work/acl"
          case "''${PIPESTATUS[0]}/''${PIPESTATUS[1]}" in 0/0 | 1/0) ;; *) exit 1 ;; esac) || scanned=1
        (cd "$root" && LC_ALL=C find . -type l -printf '%p\0%l\0%u:%g\0' 2>> "$work/errors" | cat > "$work/links"
          case "''${PIPESTATUS[0]}/''${PIPESTATUS[1]}" in 0/0 | 1/0) ;; *) exit 1 ;; esac) || scanned=1
        if [ "$scanned" != 0 ] || grep -v ': No such file or directory$' "$work/errors" >&2 || [ ! -s "$work/acl" ]; then
          echo "idrive-save-permissions: failed to scan $root, keeping the old record" >&2
          status=1
          continue
        fi

        # Part of a tree restored in place looks like this: root's, open to
        # all, and not so in the record there is. Recording that would lose
        # what the record knows about those files, which is the one thing
        # that can put them right.
        #
        # Files only. The client stores nothing else, so whatever it brings
        # back includes one, while a directory or socket that root made open
        # to all is an ordinary thing to find and would trip this for ever.
        if [ "$accept_open" -eq 0 ] && [ -f "$root/.idrive-perms.acl" ] && [ ! -L "$root/.idrive-perms.acl" ]; then
          fresh=()
          while IFS= read -r name; do
            # As getfacl writes it: \ooo for the odd byte.
            printf -v plain '%b' "$name"
            if [ -f "$root/$plain" ] && [ ! -L "$root/$plain" ]; then
              fresh+=("$name")
              [ "''${#fresh[@]}" -lt 10 ] || break
            fi
          done < <(LC_ALL=C comm -23 \
            <(${restoredLooking} "$work/acl" "''${owner%%:*}" "''${owner#*:}") \
            <(${restoredLooking} "$root/.idrive-perms.acl" "''${owner%%:*}" "''${owner#*:}"))
          if [ "''${#fresh[@]}" -gt 0 ]; then
            echo "idrive-save-permissions: in $root these are now open to everyone and belong to the user the client runs as, as files it restored do:" >&2
            printf '  %s\n' "''${fresh[@]}" >&2
            by=; [ "''${owner%%:*}" = root ] || by=" --restored-by ''${owner%%:*}"
            echo "Keeping the old record. If they were restored, run: idrive-restore-permissions$by $root" >&2
            echo "Any that are newer than the record stay open after that: set their owner and mode by hand." >&2
            echo "If they are meant to be so, run once: idrive-save-permissions --owner $owner --accept-open $root" >&2
            status=1
            continue
          fi
        fi

        # A tree with nothing left in it but the record: emptied by mistake,
        # and about to be restored. The record is what that restore needs.
        # (A new disk has no record on it either; nothing here can tell that
        # from a new tree.)
        if [ "$accept_empty" -eq 0 ] && [ -f "$root/.idrive-perms.acl" ] && [ ! -L "$root/.idrive-perms.acl" ]; then
          entries() { LC_ALL=C grep -a '^# file: ' "$1" | LC_ALL=C grep -acvxE '# file: (\.|\.idrive-perms\.acl|\.idrive-links|lost\+found)' || true; }
          before=$(entries "$root/.idrive-perms.acl")
          after=$(entries "$work/acl")
          if [ "$before" -gt 0 ] && [ "$after" -eq 0 ]; then
            echo "idrive-save-permissions: $root is empty and its record lists $before entries." >&2
            echo "Keeping the old record. If the tree is about to be restored, restore it and run: idrive-restore-permissions $root" >&2
            echo "If it is meant to be empty, run once: idrive-save-permissions --owner $owner --accept-empty $root" >&2
            status=1
            continue
          fi
        fi

        # The client has to be able to read these to back them up, and they
        # list every file name in the tree, so nobody else should.
        # The tree may belong to a user, who could plant a symlink at any
        # name known in advance. So the new file gets a random name, install
        # replaces that name rather than writing through it, and -T renames
        # over the record itself even if it has become a link to a directory.
        for pair in acl:.idrive-perms.acl links:.idrive-links; do
          source=$work/''${pair%%:*}
          target=$root/''${pair#*:}
          new=$(mktemp -- "$root/.idrive-new.XXXXXXXXXX")
          if ! install -m 0600 -o "''${owner%%:*}" -g "''${owner#*:}" "$source" "$new" \
            || ! mv -fT -- "$new" "$target"; then
            rm -f -- "$new"
            echo "idrive-save-permissions: could not write $target" >&2
            status=1
          fi
        done
      done

      exit "$status"
    '';
  };

  restore = writeShellApplication {
    name = "idrive-restore-permissions";
    inherit runtimeInputs;
    text = ''
      usage() {
        echo "usage: idrive-restore-permissions [--force] [--keep-special] [--allow-hard-links] [--restored-by USER] DIR" >&2
        exit 2
      }

      fail() {
        echo "idrive-restore-permissions: $1" >&2
        exit 1
      }

      force=0
      keep_special=0
      allow_links=0
      restored_by=0
      dir=
      while [ $# -gt 0 ]; do
        case $1 in
          --force) force=1 ;;
          --keep-special) keep_special=1 ;;
          --allow-hard-links) allow_links=1 ;;
          --restored-by)
            [ $# -ge 2 ] || usage
            restored_by=$(id -u -- "$2") || fail "no such user: $2"
            shift ;;
          -*) usage ;;
          *) [ -z "$dir" ] || usage; dir=$1 ;;
        esac
        shift
      done
      [ -n "$dir" ] || usage

      [ "$(id -u)" -eq 0 ] || fail "must run as root"
      [ -d "$dir" ] || fail "$dir is not a directory"
      dir=$(realpath -- "$dir")

      # The directory is opened once and everything after goes through that
      # one handle. With root as the service user the confined client can
      # write below the state directory while this runs, and could otherwise
      # put a different directory, or a link out of the tree, under the same
      # name between two of the steps here.
      exec 8< "$dir"
      tree=/proc/self/fd/8
      [ "$(readlink "$tree")" = "$dir" ] || fail "$dir changed while it was being opened, refusing"

      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT
      status=0

      # Both records are copied once, as what they are and not what a link
      # points at, and only the copies are read from here on.
      # Tested before the copy as well as after: cp would wait for ever on
      # a pipe put there, and stops with its own words on a directory.
      manifest=$work/manifest
      [ -f "$tree/.idrive-perms.acl" ] && [ ! -L "$tree/.idrive-perms.acl" ] \
        || fail "no .idrive-perms.acl in $dir"
      cp -P -- "$tree/.idrive-perms.acl" "$manifest"
      [ -f "$manifest" ] && [ ! -L "$manifest" ] || fail "no .idrive-perms.acl in $dir"
      links=$work/links
      if [ -e "$tree/.idrive-links" ] || [ -L "$tree/.idrive-links" ]; then
        [ ! -L "$tree/.idrive-links" ] || fail ".idrive-links is a symlink, refusing"
        [ -f "$tree/.idrive-links" ] || fail ".idrive-links is not a file, refusing"
        cp -P -- "$tree/.idrive-links" "$links"
        [ -f "$links" ] && [ ! -L "$links" ] || fail ".idrive-links is not a file, refusing"
      fi

      # A file with a second name may have that name outside the tree, and
      # an owner or mode set on it here lands there too: the namespace below
      # hides paths, not the file behind two of them. The client restores
      # every file as one of its own, so a restored tree has none.
      linked=$(cd "$tree" && find . ! -type d -links +1 | head -n 20) || true
      if [ -n "$linked" ] && [ "$allow_links" -eq 0 ]; then
        printf '%s\n' "$linked" | sed 's/^/  /' >&2
        fail "these have hard links, which a tree restored by the client never has.
      If this is a tree in use where they belong, and nobody but you could have
      made them, pass --allow-hard-links"
      fi

      # A restored manifest is 0777 like everything else, and applying one as
      # root can hand any file to anyone. It can be trusted only if nobody else
      # could have reached it: some root-owned directory above it must be
      # closed to other users, and nobody else may be able to replace that
      # directory. What sits below it does not matter, which matters because
      # the client makes its own Restore_Data 0777. Walking up, a closed
      # directory counts until a directory above it turns out to be replaceable.
      closed() {
        local path=$1 found=1 owner mode
        while [ "$path" != / ]; do
          path=$(dirname -- "$path")
          owner=$(stat -c %u -- "$path")
          mode=$(stat -c %a -- "$path")
          if [ "$owner" -ne 0 ] \
            || { [ $(( 8#$mode & 8#022 )) -ne 0 ] && [ $(( 8#$mode & 8#1000 )) -eq 0 ]; }; then
            found=1
          elif [ $(( 8#$mode & 8#077 )) -eq 0 ]; then
            found=0
          fi
        done
        return "$found"
      }

      if ! closed "$dir"; then
        if [ "$force" -eq 0 ]; then
          fail "refusing: $dir is not under a directory only root can enter, so
      its manifest could have been altered. Move the restored tree below a
      directory that root owns and nobody else can enter (with root as the
      service user the default restore location is one), or pass --force if
      nobody else can log in to this machine."
        fi
        echo "idrive-restore-permissions: warning: applying a manifest other users could reach" >&2
      fi

      # Checked even with --force: a record of a tree only names paths in it.
      # setfacl decodes octal escapes and is loose about header spacing, so
      # those forms are refused too rather than matched on their meaning. It
      # keeps one byte of an escape, so \456 is a dot as much as \056 is:
      # only the escapes getfacl writes are let through (three octal digits,
      # and a doubled backslash for a backslash in a name), never those two.
      # It also drops a trailing carriage return, which would hide a "..".
      # One grep and no pipeline: with pipefail a grep -q that stops early
      # would fail the pipeline and read as "nothing found".
      # Only "no line matched" lets it through: an error from grep, such as
      # a line too long for it, is not a clean record.
      checked=0
      LC_ALL=C grep -qaP \
        '^\s+#|^#(?! (file|owner|group|flags): )|^# file: (/|(.*/)?\.\.(/|$)|(?!([^\\]|\\\\|\\[0-3][0-7][0-7])*$)|([^\\]|\\\\|\\[0-3][0-7][0-7])*\\05[67]|.*\r)' \
        "$manifest" || checked=$?
      [ "$checked" -eq 1 ] || fail "the manifest names a path outside $dir or is malformed, refusing"

      # setuid, setgid and sticky are the bits worth the most to an attacker
      # and the least likely to matter in a restored data tree, so they take
      # an explicit request.
      if [ "$keep_special" -eq 1 ]; then
        cp "$manifest" "$work/acl"
      else
        if grep -qa '^# flags: ' "$manifest"; then
          echo "idrive-restore-permissions: not setting setuid/setgid/sticky bits from the record (--keep-special sets them, on restored files only):" >&2
          grep -a -B3 '^# flags: ' "$manifest" | sed -n 's/^# file: /  /p' >&2
        fi
        sed '/^# flags: /d' "$manifest" > "$work/acl"
      fi

      if [ -f "$links" ]; then
        # Kept as well as the namespace below: a record of a tree has no use
        # for "..".
        while IFS= read -r -d "" path && IFS= read -r -d "" _ && IFS= read -r -d "" _; do
          case /$path/ in
            */../*) fail "the link list names a path outside $dir, refusing" ;;
          esac
        done < "$links"
      fi

      # setfacl leaves a file with root when its recorded owner has no
      # account, and says nothing. That is the usual state of a machine being
      # rebuilt, where the result would be users locked out of their own
      # files under an exit status of 0.
      if [ -f "$work/acl" ]; then
        unknown=$(
          for kind in owner:passwd group:group; do
            sed -n "s/^# ''${kind%%:*}: //p" "$work/acl" | sort -u | while IFS= read -r name; do
              case $name in
                "" | *[!0-9]*) grep -qxF -- "$name" <(cut -d: -f1 "/etc/''${kind##*:}") || echo "  ''${kind%%:*} $name" ;;
              esac
            done
          done
        )
        if [ -n "$unknown" ]; then
          # Not applied in part: a file given its mode and left with root no
          # longer looks restored, and a second run would pass it by.
          echo "idrive-restore-permissions: not in /etc/passwd or /etc/group here, so their files would stay with root:" >&2
          printf '%s\n' "$unknown" >&2
          fail "nothing was applied. Create them and run this again"
        fi
      fi

      # passwd and group are there to resolve the owner names in the record.
      # The capabilities are the ones chown and chmod on other users' files
      # need; bwrap drops the rest.
      # No user namespace: the owners in the record have to be real ids.
      bwrap --unshare-ipc --unshare-pid --unshare-net --unshare-uts --die-with-parent \
        --ro-bind /nix/store /nix/store \
        --ro-bind /etc/passwd /etc/passwd --ro-bind /etc/group /etc/group \
        --ro-bind "$work" /work --bind-fd 8 /tree --tmpfs /scratch \
        --cap-add CAP_CHOWN --cap-add CAP_FOWNER --cap-add CAP_DAC_OVERRIDE --cap-add CAP_FSETID \
        -- ${apply} "$restored_by" || status=1

      # Anything newer than the manifest was not in it and is still 0777.
      left=$(cd "$tree" && find . ! -type l -perm -o+w)
      if [ -n "$left" ]; then
        echo "idrive-restore-permissions: still world writable in $dir (not in the manifest, or not the client's own):" >&2
        printf '%s\n' "$left" | sed 's/^/  /' >&2
        status=1
      fi

      exit "$status"
    '';
  };
in
symlinkJoin {
  name = "idrive-permission-tools";
  paths = [ save restore ];
  meta.platforms = lib.platforms.linux;
}
