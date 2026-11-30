# idrive-nix

A Nix flake that packages the proprietary iDrive Linux backup client. It
provides a package derivation, a NixOS module (native systemd service or
containerized), and an OCI image built with Nix.

GitHub: https://github.com/MichaelPachec0/idrive-nix

The client is proprietary software, so any consumer of this flake must set
`nixpkgs.config.allowUnfree = true`. Without it, evaluation fails with an
"unfree" error before the package ever builds.

## Requirements

- Nix with flakes enabled
- `nixpkgs.config.allowUnfree = true`
- An iDrive account (for actual backup/restore; not required to build)

## Flake usage

```nix
{
  inputs.idrive.url = "github:MichaelPachec0/idrive-nix";

  outputs = { nixpkgs, idrive, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      modules = [
        idrive.nixosModules.idrive
        {
          nixpkgs.overlays = [ idrive.overlays.default ];
          nixpkgs.config.allowUnfree = true;
          services.idrive = {
            enable = true;
            acceptTerms = true;
            backupPaths = [ "/srv/data" ];
            scheduledBackup.enable = true;
          };
        }
      ];
    };
  };
}
```

`scheduledBackup` is what makes `backupPaths` the backup set and runs it from a
timer. Without it the module only runs the client, and both the set and the
schedule have to be made inside it (`idrive --edit-job-sets backup`,
`idrive --scheduler`): until then nothing is backed up, and the unit still looks
healthy. An account has to be linked either way, see below.

This runs the client natively under systemd (`services.idrive.backend`
defaults to `"native"`). See "Container backend" below for the alternative.

### Accepting the terms

`services.idrive.acceptTerms` defaults to `false`. Until you have read
[IDrive's terms and conditions](https://www.idrive.com/terms-and-conditions)
and set it to `true`, the module does no work on either backend or for
`userServices`: it creates no services, launchers, containers or users, and
evaluation prints a warning saying so. The other examples in this README
leave the option out for brevity, but it is needed in all of them.

The package alone is also available directly as `idrive.packages.<system>.idrive-client`,
without the module. On its own it is of little use: the client writes into
its own install directory, which there is the read-only store, so linking an
account fails. The module's `idrive` command is a launcher that gives it a
writable copy under `stateDir` first.

## First-run login

Whichever backend you use, the client needs an account linked before it will
do anything. On a native install:

```
sudo idrive --account-setting
```

Run this as the user the service runs as, which is what plain `sudo` gives
you while `services.idrive.user` keeps its default of `root`. If you have
pointed that option at a different user, run setup as that user instead:

```
sudo -u alice idrive --account-setting
```

The client keys its profile by the invoking user (`user_profile/<user>` in
the state directory), so a profile created by root is not a profile the
daemon running as `alice` can use, and the two users writing into the same
state directory will collide on ownership.

Then, at the prompts:
- `1) Login using IDrive credentials`
  - enter your IDrive username
  - enter your IDrive password
- `1) Create new Backup Location`
  - enter a name for the backup location; do not leave it empty

Login state and settings are stored under `services.idrive.stateDir`
(`/var/lib/idrive` by default), so they persist across rebuilds.

For more `idrive` command-line options, see the
[IDrive documentation](https://www.idrive.com/readme).

### After linking an account by hand

With `scheduledBackup` there is nothing to restart: the next timer run backs
up. To run one now:

```
sudo systemctl start idrive-backup
```

Start backups that way and not with `sudo idrive --backup`: the unit is what
keeps the client's file scanner running for the length of the backup, and
without it the client can upload from an old file list and still report
success.

Without `scheduledBackup`, `idrive.service` runs whether or not an account is
linked and has to be restarted to pick the new one up, or it sits there doing
nothing:

```
sudo systemctl restart idrive
```

## Container backend

To run the client inside the Nix-built OCI image instead of natively under
systemd, set `backend = "container"` and point `container.imageFile` at the
flake's own image output:

```nix
services.idrive = {
  enable = true;
  backend = "container";
  backupPaths = [ "/srv/data" ];
  container.imageFile = idrive.packages.<system>.idrive-image;
};
```

This maps `backupPaths` to `/source/1`, `/source/2`, and so on inside the
container, and `services.idrive.stateDir` to the container's
`/opt/IDriveForLinux/idriveIt`, matching the layout of the original Docker
image exactly. `container.runtime` selects `podman` (default) or `docker`;
`container.image` is the image name:tag to run, defaulting to
`idrive-docker:<package version>`.

### Container first-run login takes two different commands, depending on state

Which login command works depends on whether an account already exists:

**If an account is already linked** (for example, after migrating state
from a previous native or Docker Hub install) and the container is staying
up, you can exec into the running container:

```
sudo podman exec -it idrive idrive --account-setting
```

(substitute `docker` for `podman` if `services.idrive.container.runtime =
"docker"`). The container name is `idrive`, matching the
`virtualisation.oci-containers.containers.idrive` attribute name.

**For first-time setup** the running container can be used the same way. If
you would rather not link an account inside the managed container, stop it
and run the image by hand against the same state directory:

```
sudo podman run --rm -it -v /var/lib/idrive:/opt/IDriveForLinux/idriveIt <image> idrive --account-setting
```

Replace `/var/lib/idrive` with your `services.idrive.stateDir` if you
changed it from the default, and `<image>` with your
`services.idrive.container.image` (or the tag your image was loaded with).
Once setup completes, restart the managed unit so it picks up the
now-linked account:

```
sudo systemctl restart podman-idrive.service
```

(or `docker-idrive.service` under the docker runtime.)

## Two shapes: one machine account, or one account per user

Decide which of these you want before configuring anything, because they
have different privilege requirements and different failure modes.

**One backup account for the whole machine.** `services.idrive.enable =
true`, a system service. It backs up whatever paths you list regardless of
who owns them, which is what you want for a server or a machine backed up
as a unit. Reading other users' files is the hard part; see the permission
model section below.

**Scheduled backups need root or `scheduledBackup`.** The client's scheduler
exits at once for any user but root, so a non-root service without
`scheduledBackup.enable` starts cleanly, reports success, and no schedule ever
runs. Evaluation warns about this. `userServices` has no timer yet, so the same
applies to it.

**One account per user.** `services.idrive.userServices = [ "alice" ]`, a
systemd user service per listed user. Each gets their own iDrive account,
profile, schedule and state directory under `~/.local/state/idrive`.

```nix
services.idrive = {
  package = pkgs.idrive-client;
  userServices = [ "alice" "bob" ];
};
```

The per-user shape needs no privilege at all: each user's own uid already
owns everything they back up, so neither `readAllFiles` nor
`supplementaryGroups` applies, and restoring into their own home
needs no `writablePaths` entry. If your situation is "a few people, each
backing up their own files", this is the simpler and safer shape.

Both can run on the same machine. Two things differ:

- **The interactive command.** `idrive` for the system service,
  `idrive-user` for a per-user one. Two different commands cannot share one
  name on `PATH`, and a command that means different things depending on
  who typed it would be worse than a longer name.
- **Lingering.** The module enables it for every user in `userServices`.
  Without it a user's systemd manager exits at logout and takes the backup
  service with it, which is not something you want to learn during a
  restore.

Per-user first-run setup is the ordinary one, run as yourself:

```
idrive-user --account-setting
```

## Automatic account setup from a secret

By default, linking a machine to an IDrive account is interactive: you run
`idrive --account-setting` once and answer its prompts. Supplying both
`username` and `passwordFile` has the module do it instead, on first start:

```nix
services.idrive = {
  enable = true;
  username = "someone@example.com";
  passwordFile = "/run/secrets/idrive-password";
};
```

The two options go together; setting one alone fails evaluation, because a
half specified setup would still sit waiting for a person.

`passwordFile` should come from a secret manager that decrypts at
activation, such as sops-nix or agenix, or from a systemd credential. Do
not point it into the Nix store, which is world readable. With sops-nix:

```nix
sops.secrets.idrive-password = {
  owner = config.services.idrive.user;
  mode = "0400";
};

services.idrive.passwordFile = config.sops.secrets.idrive-password.path;
```

The account name can come from a secret too. `username` is a plain string,
which means it is baked into the setup script in the Nix store where every
user on the machine can read it; `usernameFile` is read at setup time
instead:

```nix
sops.secrets.idrive-username = {
  owner = config.services.idrive.user;
  mode = "0400";
};

services.idrive = {
  usernameFile = config.sops.secrets.idrive-username.path;
  passwordFile = config.sops.secrets.idrive-password.path;
};
```

Set one of `username` or `usernameFile`, not both.

If your account uses a private encryption key rather than IDrive's own,
supply it the same way:

```nix
services.idrive.encryptionKeyFile = config.sops.secrets.idrive-enckey.path;
```

IDrive asks how backups are encrypted during setup, for every account, so
this is answered either way: left unset it accepts IDrive's key, and set it
supplies yours. The key cannot contain whitespace, which this module checks
before sending anything rather than letting the client reject it after the
password has already gone over the wire.

Treat that file as unrecoverable. IDrive cannot decrypt data encrypted with
a private key it never held, so losing the file loses the backups. It is
the one secret here that cannot be reissued by resetting something.

`usernameFile` keeps the account name out of the store, and setup redacts it
from the client output it logs. The client still writes the name into its own
files under `stateDir`, so treat it as an identifier worth not publishing
rather than as a secret in the sense the password is.

The password is read from that file and handed to the client on standard
input, so it never appears in the process table, in the unit's environment,
or in the journal.

### What this actually does, and where it is fragile

The client has no non-interactive login, and piping answers into it cannot
work: its helper refuses a stdin that is not a terminal. So the module runs
it on a pseudo-terminal and answers each prompt by its exact text.

Those prompts are a property of the client, not a documented interface. CI
runs the real client as far as its password prompt. Everything after a
successful login was read from the client's source and has only run against
a fake client, because reaching it needs a real account.

Setup stops rather than guessing:

- A prompt it does not recognise ends the run. From outside that looks the
  same as a client waiting on a dead network, so it is retried six times and
  then treated as failed credentials.
- Each prompt is answered once, so a run never tries a wrong password twice.
  Credentials that were sent and did not work are recorded (as a salted hash)
  and not sent again, by any boot, switch or start, until a secret file
  changes or you remove `.setup-failed` from the state directory.
- If the account already has backup locations, setup stops instead of
  choosing, because a wrong choice orphans an existing backup set.
- Two-factor accounts cannot be automated. SSO accounts neither, because that
  login continues in a browser.
- Success needs a zero exit status and the files only a completed login
  writes, rather than anything the client printed.
- After a network failure it retries every five minutes. A client that
  hangs is retried six times, since that may be the network or a prompt.
- `idrive.service`, where it runs, requires the setup unit, so the daemon
  does not start against a profile that was never created.

For the cases it stops at, run `sudo idrive --account-setting` once by hand
(`sudo -u <user> idrive --account-setting` with a service user other than
root).
An account that is already linked is left alone.

The secret files are only read until setup succeeds. Changing them afterwards
does nothing yet: on a profile that is already linked, setup declines the
client's offer to reconfigure and leaves it as it was, even with `.setup-done`
removed. After a password change, relink by hand with
`sudo idrive --account-setting`. A successful login stores an
encoded, unsalted credential under the state directory, so treat that
directory as being as sensitive as the secret itself.

Account setup for the container backend is not covered by this; run it
against the container as described above.

## Naming the device in the iDrive web interface

What iDrive shows as the device name is what it calls the backup location,
and the client derives its default from the machine's hostname. There is no
command-line flag that sets it, so this module sets it by answering the two
commands the client uses to ask (`uname -n`, and `hostname` as its
fallback):

```nix
services.idrive = {
  enable = true;
  deviceName = "nas-backup";
};
```

For per-user services, name each one separately. Without this every user's
client registers under the same hostname and the web interface shows
several devices with one name:

```nix
services.idrive = {
  userServices = [ "alice" "bob" ];
  userDeviceNames = {
    alice = "laptop-alice";
    bob = "laptop-bob";
  };
};
```

Three things to know before setting these:

- **Letters, digits, underscore and hyphen only, 4 to 64 characters.** The
  client rejects anything else at setup time, so spaces and dots do not
  work.
- **Set it before first account setup.** iDrive fixes the name when the
  client first registers the machine, so this option decides the name of a
  device that does not exist yet. It does not rename one that already does.
- **Renaming an existing device is a web interface operation.** Changing
  this option afterwards will not move a device that is already registered,
  because by then the name is server-side state.

Nothing else on the system is affected. The shims answer only for the
device name and only when one is configured; every other query, including
the architecture check that decides which transfer binaries get staged,
passes straight through to the real tools.

## Permission model: which files the service can actually read

By default `services.idrive.user` is `root`, and root reads everything. If
you narrow that to a dedicated account, read access becomes the thing you
have to think about, because a backup agent silently skips what it cannot
read: you get a backup that looks like it worked and is missing files.

**`ReadOnlyPaths` does not grant access.** `idrive.service` lists `backupPaths`
under systemd's `ReadOnlyPaths`, which only marks them read-only inside the
unit's own mount namespace. Ordinary Unix permissions still decide what the
service uid can open. Listing a path there does not make it readable.

The client tests each path with Perl's `-r` before reading it. That test
looks only at the mode bits against the owner and the file's own group. It
ignores ACLs and capabilities, even when a real read would work. A path that
fails it is skipped, and the job still says Success: a file gets one
`[INFORMATION]` line in the log, and a directory gets nothing at all. So a
`setfacl` grant, or `CAP_DAC_READ_SEARCH`, looks right and backs up nothing.

Three setups that do work:

**1. `supplementaryGroups`** - use when the data already belongs to a group
the service can join.

```nix
services.idrive = {
  user = "idrive";
  group = "idrive";
  supplementaryGroups = [ "media" ];
  backupPaths = [ "/srv/media" ];
  scheduledBackup.enable = true;
};
```

The group has to be the file's own group with read set, so `chgrp` works and
`setfacl` does not. This is the tightest option, but a new file with the wrong
group is unreadable until someone fixes it. `scheduledBackup` turns that into a
failed unit.

**2. `readAllFiles = true`** - non-root client that reads everything under
`backupPaths`.

```nix
services.idrive = {
  user = "idrive";
  group = "idrive";
  readAllFiles = true;
  backupPaths = [ "/srv/data" ];
  scheduledBackup.enable = true;
};
```

Root mounts a read-only `bindfs` view of each path under a root-only
directory, as a systemd mount unit with no network. Each view is tied to the
filesystem under it: it is not made before a disk is mounted, and it goes away
with the disk. With `scheduledBackup` a view is up only while a backup runs, so
every run reads the paths as they are then, and the job fails if one of its
views is missing. (`readAllFiles` needs `scheduledBackup`; evaluation fails
without it.) The backup unit binds it over
the real path in their own mount namespace, so the client sees `/srv/data`,
owns everything in it, and can change none of it. The client itself never runs
as root, and the real files are not touched. Only the units get the view, so a
client run by hand sees normal permissions.

**3. `user = "root"`** - the default, with `restrictRoot` on.

The units run as uid 0 with `CAP_DAC_READ_SEARCH` as their only capability:
they can read everything and write only `stateDir` and `writablePaths`. A
sandbox closes what uid 0 keeps without capabilities: raw disks, `/proc/sys`, `/sys`,
systemd and D-Bus sockets, and signals to other root processes. `sudo idrive` runs the client by hand under the same limits.
`sudo idrive-unconfined` runs it with full root, for a restore the limits do
not allow; it trusts every file in `stateDir`, which the confined client can
write, so it is not for everyday use. Set `restrictRoot = false` only if the client has
to write into a `writablePaths` directory owned by someone else.

Every setup can read your files and send them to IDrive; that is the job. What
differs is what a compromised client can do beyond that.

### Scheduled backups

`scheduledBackup.enable` adds a systemd timer. `backupPaths` becomes the backup
set, and replaces whatever the client holds if either side changes. Each run
checks every path with the same `-r` test the client uses, runs the job, and
reads the log it leaves. The unit fails if the job failed, if no job ran, or if
any path was left out, none of which the client's exit code shows. With the
network down the client waits instead of failing, so `scheduledBackup.timeout`
is what ends such a run.

With the timer on, `idrive.service` is not run: the client's own scheduler
would only be a second one. The client uploads what its own file list says
has changed, and a scanner process keeps that list; with none running it
uploads from the old list and still reports success. So each run starts the
scanner itself and waits for it before backing up. A schedule made inside the
client does nothing in this mode.

A run also fails, and says why, when a backup path is a symlink (the client
drops those from its set without an error; name the directory it points to),
when a filesystem declared in `fileSystems` that holds a backup path is not
mounted (or one below a backup path, unless it is `noauto`), and when the
client leaves a file out. A mount that does not answer within 20 seconds
(a network server gone) fails the run at once with `not answering: <mount>`,
and nothing is backed up in that run. Backup paths nested in one another are fine: only
the outer one goes into the client's set. `/` itself is not accepted.

With a service user other than root, run the client by hand as that user
(`sudo -u idrive idrive`); as root the command refuses.

`createUser` defaults to true, so setting `user` to something other than
`root` makes the module define that system account for you. Set it to false
if you manage the account yourself.

### Restore is the weak direction

The client stores file content and mtime, and nothing else. This was tested
against the real service, running as root:

- A file or directory the restore creates comes back `0777 root:root`, in any
  location. A `0600` file is world readable and writable until you fix it.
- A file that already exists keeps its current mode and owner, so a restore
  never repairs a mode that has changed.
- Symlinks do not come back. Hardlinks come back as separate files.
- Only files are stored. A directory with no file in it does not come back,
  nor does one that held only symlinks. `idrive-restore-permissions` names
  what it could not find; make those directories by hand with
  `mkdir -m 777` (it only touches what is open like a restored file) and run
  it again.
- Only the last part of the path is kept: `/srv/data` restored to location `X`
  lands in `X/data`. Its original location is therefore `/srv`, not `/`.

**Experimental.** The permission record and its two tools
(`idrive-save-permissions`, `idrive-restore-permissions`) have had less
testing than the backup itself, and review keeps finding corner cases in
them, mostly on machines where other users can write to the trees. The backup
does not depend on them. Treat what they restore as a starting point to
check, and prefer running the restore tool on a restored copy in the default
location over running it on a tree in use.

`services.idrive.permissionManifest` records what the client does not:

```nix
services.idrive.permissionManifest = {
  paths = [ "/srv/data" ];
  schedule = "*-*-* 01:30:00"; # before your backup
};
```

Each path gets `.idrive-perms.acl` and `.idrive-links` written inside it, so
they are backed up with the directory, as long as the directory is in your
backup set. After a restore:

```
sudo idrive-restore-permissions /var/lib/idrive/user_profile/root/<account>/Restore_Data/data
```

Then move the directory into place, for example with `cp -a`. Keep the restore
in the default location until this has run: it is inside the `0700` state
directory, so nobody else can reach the `0777` files in the meantime.

The tool stops if the directory is not under one only root can enter, because
a manifest another user could have edited can hand them any file when applied
as root. `--force` overrides that, for a machine nobody else logs in to. With a
non-root service user the state directory belongs to that user, so the default
restore location never passes and `--force` is always needed there; the path
is then `user_profile/<that user>/...`. It
does not set setuid, setgid and sticky bits from the record unless given
`--keep-special`, and lists the ones it did not set.

It touches only what looks restored: owned by root and open to everyone
(`0777`), as everything the client restores is. Anything else in the tree is
left exactly as it is, and counted. So on a tree in use it puts right the
files that were restored into it and nothing more; it does not reset the rest
of the tree to the record. With a client that does not run as root, add
`--restored-by <user>` so that user's `0777` files count as restored too.
Copy restored files with `cp -a`, which keeps them looking restored; `cp -r`
does not. Never use `--keep-special` on a tree that anyone but root can write
to.

Anything newer than the last record stays `0777`; the
tool lists those paths and exits non-zero. Hardlinks are not rebuilt.

After replacing a disk, stop `idrive-backup.timer` and
`idrive-permission-manifest.timer` (a `nixos-rebuild switch` starts them
again) before you mount the new, empty filesystem
at a recorded path, and start them again once the restore and
`idrive-restore-permissions` are done. An empty tree with no record in it is
recorded as it is, and the next backup uploads that as the newest record. If
that has happened, the record you need is an earlier version of
`.idrive-perms.acl` in the account's version history ("Restore versions" in
the client's menu). The guards below are there for when this order slips, and
are not a substitute for it.

The records follow the tree: once something is deleted, the next save drops
its entries, and the next backup uploads those records. To bring back part of
a tree that was deleted some time ago:

1. Stop `idrive-backup.timer` and `idrive-permission-manifest.timer`.
2. Restore the part to the default location. Only its last name is kept:
   `/srv/data/projects/x` lands in `Restore_Data/x`.
3. The record's paths start at the top of the tree, so rebuild that much of
   the path around the part. For a tree `/srv/data`:
   `mkdir -p Restore_Data/data/projects` and move `x` into it.
4. From the account's version history ("Restore versions" in the client's
   menu) fetch the versions of the tree's `.idrive-perms.acl` and
   `.idrive-links` from before the deletion, and put both in
   `Restore_Data/data`.
5. Run `idrive-restore-permissions` on `Restore_Data/data`. It complains
   about every recorded path that was not restored and exits 1 for that.
   Check the part itself: its files must have their owners and modes, and
   none of them may appear in the "still world writable" list. If they do,
   the paths did not line up; do not go on.
6. Copy the part into place with `cp -a`, then start the timers.

The restored files are open to everyone until step 5 has run, which is why
they stay in the default location until then. How many versions the service
keeps is theirs to decide; do not wait long.

Restore to the default location and copy into place afterwards, rather than
restoring straight into a recorded directory. The record is rewritten on a
schedule and before every scheduled backup, and files the client has just
restored are `0777 root:root`. The save tool guards against recording that:

- A tree whose own record is still world writable (restored, not yet applied)
  is not recorded again, and `idrive-permission-manifest.service` fails until
  `idrive-restore-permissions` has run on it.
- A tree in which files have newly turned up as `0777` and owned by root (or
  by the user the client runs as) is not
  recorded either. The unit names them and fails. Run
  `idrive-restore-permissions` on the tree if they were restored; if they are
  meant to be that way, run `idrive-save-permissions --accept-open <tree>` once (with
  `--owner user:group` as well when the client does not run as root; the
  unit's message gives the whole command).
- A tree with nothing left in it but its record (emptied by mistake) is not
  recorded: the unit fails and the old record stays. If it is meant to be
  empty, run `idrive-save-permissions --accept-empty <tree>` once (with
  `--owner user:group` as above).
- A tree on a declared filesystem that is not mounted, or with one inside it
  that is not mounted, is skipped and its old record kept (a `noauto`
  filesystem inside a tree is not counted: it is one that comes and goes). The journal says
  so; the unit does not fail for it.

`idrive-restore-permissions` refuses a tree that holds hard-linked files,
since a tree the client restored never does. On a tree in use where they
belong, pass `--allow-hard-links`.

Do a test restore of a small path before you rely on any of this.

`supplementaryGroups`, `readAllFiles`, `umask`, `createUser` and `restrictRoot` apply to
`backend = "native"` only. The containerized client runs as the image's own
root user, which the module cannot substitute, and setting one of them
alongside `backend = "container"` fails evaluation rather than doing nothing
quietly. `createUser` and `restrictRoot` are the exceptions: they are ignored
there.

## Migration from the old Docker image

If you are moving from the original `snorre0815/idrive-docker` /
`ghcr.io/snorre-k/idrive-docker` image to the native backend, copy the
existing volume contents into the new state directory:

```
docker cp idrive:/opt/IDriveForLinux/idriveIt/. /var/lib/idrive/
```

Then set `services.idrive.legacySourceLinks = true`. The old image addressed
backup sources as `/source/1`, `/source/2`, and so on; existing backup sets
are configured against those exact paths. `legacySourceLinks` recreates them
as symlinks on the host pointing at your real `backupPaths`, so those backup
sets keep working without reconfiguration. This option applies only to
`backend = "native"`: the container backend already reproduces `/source/N`
itself through its own volume mappings, and setting `legacySourceLinks` next
to `backend = "container"` fails evaluation rather than doing nothing
silently.

## Migration from IDrive version 2.x

If you are coming from IDrive client 2.x (the last release was 2.38), the
client migrates its own configuration to the 3.x format the first time you
run account setup against it. Take note of your existing backup schedules
before doing this:

```
sudo idrive --account-setting
```

(as the service user, per "First-run login" above)

You will see a prompt similar to:

```
Linux user "root" is already having an active script setup with path
"/IDriveForLinux/scripts/Idrivelib/lib/dashboard.pl".
Configuring the same user profile with current path will terminate and
delete all the existing scheduled jobs. Do you want to continue (y/n)?: y
```

Backup content and backup set definitions are kept, but scheduled jobs are
deleted and must be recreated afterward. If your restore location was
configured beneath the old `/IDriveForLinux` path, update it: this package
installs under the Nix store, and the client's own working paths are under
`services.idrive.stateDir`, not `/IDriveForLinux`.

## Self-update is blocked by design

The upstream client can normally update itself in place. This package
refuses that on purpose: `idrive --check-update`, `--handle-update`,
`--launch-update`, `-C`, and `--utilities UPDATEFROMDASHBOARD` all fail
rather than run.

This exists because of upstream issue #26, a family of reports where the
client's in-place updater half-applies and leaves an unparseable user
profile behind, with knock-on reports of the process pinning a CPU core at
100% and runaway CDPDBDUMP growth reaching 200 GB (see "Monitoring
CDPDBDUMP growth" below). Under Nix, the install tree is a read-only store
path, so that failure mode is unreachable: there is no writable installer
for a self-update to corrupt.

To upgrade, bump this flake's input in your own flake (`nix flake update
idrive`, or pin a specific `rev`) rather than running the updater. That
rebuilds against a newer pinned version of the client instead of mutating an
existing install.

## Versions

`idrive-client` (the default, `idrive.packages.<system>.idrive-client`) is
the newest version pinned in `nix/sources.json`.

### The vendor only serves the newest installer

Each pin in `nix/sources.json` is a download URL and the hash of what it
returned on the day it was pinned. The vendor's URL does not keep serving
that file: whatever `?ctag=` it carries, it returns the newest release. Once
a new version is out, every older pin fails to download with a hash mismatch.
A machine that already has the installer in its Nix store keeps building;
a fresh machine, or one that has collected garbage since, does not.

`nix/update.sh` adds a pin for the current release. That is the fix when you
want the new version. To keep building a version the vendor has stopped
serving, there are two ways.

**Keep your own copy of the installer and give it to Nix.** Save it while it
can still be fetched:

```
cp "$(nix build --no-link --print-out-paths .#idrive-client.src)" idriveforlinux-3.17.1.bin
```

On a machine that cannot fetch it, add that copy to the store under the name
and hash the pin expects. The name is the last part of the pinned URL,
`?ctag=` included:

```
nix-prefetch-url --type sha256 \
  --name 'idriveforlinux.bin?ctag=11192026' \
  file://$PWD/idriveforlinux-3.17.1.bin
```

It prints the store path and the hash; the build then finds the file and
does not go to the network. This lasts until the store path is garbage
collected. To not depend on that, build from the file directly:

```nix
services.idrive.package = pkgs.idrive-client.override {
  version = "3.17.1";
  installer = /path/to/idriveforlinux-3.17.1.bin;
};
```

The file is copied into the store as it is, with no hash check, so check it
yourself against the pin first (`nix hash file --sri --type sha256 <file>`).
A path like this one needs `--impure` in a flake unless the file is inside
the flake's own tree.

**Host the installers yourself and point the pins there.** Put each
installer at a URL that will keep returning the same bytes (a file server of
your own, an object store bucket, release assets of a repository you
control), one file per version, and change that version's `url` in
`nix/sources.json` to it. Leave `hash` as it is: it is the hash of the file,
wherever the file is served from, and a wrong upload fails the build
rather than being used.

```json
"3.17.1": {
  "url": "https://files.example.org/idrive/idriveforlinux-3.17.1.bin",
  "hash": "sha256-UnLzpvBGd515XBJUHZ5hMBEWjlyxNgOT/Uu+yrKQV0Y="
}
```

After `nix/update.sh` has pinned a new release, upload that installer and
change its `url` the same way, before the vendor replaces it again. Check
the vendor's terms before making the files reachable by anyone but you.

3.8.0 and older are not supported. In testing against a real account 3.8.0
could log in and back up, but every restore failed with `PROTOCOL VERSION
MISMATCH`, even for a file it had just uploaded. 3.9.0 is the oldest version
that completed a backup and restore.

## aarch64 support is built but not hardware-verified

This flake builds `idrive-client` for `aarch64-linux`, and CI builds the OCI
image on a native ARM runner for pull requests and pushes to `main`.
The checks are a different matter: `nix flake check` only evaluates the
checks for the system it runs on ("omitted these incompatible systems:
aarch64-linux" on any other), and CI runs it on `x86_64-linux` only, so no
check in this suite has ever run on ARM. Beyond that, no aarch64 hardware
or emulator was available during development to actually
run the client on that architecture. The client embeds a table of transfer
binary ("evsbin") candidates for different targets; the ARM entry used here
was selected from that table by matching the target triple, not confirmed
by running it. If you use this on aarch64, you are the first real-world
verification of that path; issues there are plausible and reports are
welcome.

## Timezone

`services.idrive.timeZone` controls the timezone the client sees for backup
schedules and log timestamps, both under the native and container backends.
It defaults to `config.time.timeZone` (falling back to `Etc/UTC` if that is
unset), so in most configurations you do not need to set it explicitly. Set
it directly if you want the client on a different timezone than the rest of
the host.

## Monitoring CDPDBDUMP growth

The client writes its own change-tracking database (`CDPDBDUMP`) under
`user_profile/<profile>/` inside the state directory, and it chooses that
location itself; there is no option in this module to relocate it, because
an earlier `dumpDir` option was removed after turning out to be inert
against the client's own hardcoded path. This directory is exactly what
grew to 200 GB in upstream issue #26's runaway-disk reports. Keep an eye on
disk usage under `services.idrive.stateDir` (or the container's mapped
volume); this module cannot cap or redirect that growth for you.

## No published image

This flake is for personal use and CI pushes nothing to a registry: the image
contains IDrive's proprietary client. Each machine builds it locally from
IDrive's own download, and the container backend loads it through
`container.imageFile`, so no registry is involved.

## What CI does not test

The flake's checks, including eight NixOS VM tests, cover packaging,
wrapping, the prepare script, the native service, the container backend,
and the image build. They do not and cannot cover real backup or restore
against iDrive's own servers, since that requires a live iDrive account and
credentials that CI does not have. They also never run on aarch64 at all:
CI builds the package and image on an ARM runner, but runs `nix flake
check` only on `x86_64-linux`, per the note above.
