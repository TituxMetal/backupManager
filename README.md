# Backup Manager

A personal Bash script that mirrors backups with `rsync`:

- remote servers → the local `backup-vg--bkServers` slice;
- local `AllDataZ--Local` → the homelab;
- `~/virt-manager` → the local `backup-vg--bkVirtpool` slice;
- both local mirrors → the homelab.

It does **not** create snapshots, deduplicate, encrypt, or keep history: every destination is a
straight `rsync --delete` mirror of its source. If a file disappears at the source, it disappears at
the destination on the next run.

## Prerequisites

- `bash` 4 or newer;
- `rsync`, locally and on every remote host;
- `ssh`, with a key able to log in as `supertux` on the remote hosts;
- remote `sudo` for `rsync` (the server backups run as `--rsync-path="sudo rsync"`, because
  `/var/lib/docker/volumes` and `/var/log` are not readable otherwise).

## Installation

```bash
git clone https://github.com/TituxMetal/backupManager.git
cd backupManager
./install.sh
```

`install.sh` copies `backupManager.sh` to `${PREFIX:-$HOME/bin}/` with mode `755`, checks that
`rsync` and `ssh` are available, and warns when the installed copy differs from the one being
installed, then overwrites it.

## Usage

```bash
backupManager.sh --help
```

### Interactive menu

With no argument and a terminal on stdin, the script opens a menu:

```
1. Backup local AllDataZ to homelab
2. Backup virt-manager
3. Backup all servers
4. Backup a specific server
5. Sync local backups with homelab
6. Run all backup tasks
```

### Non-interactive tasks

`--run` executes a task directly, without the menu, and is repeatable; tasks run in the order given:

| Command | Effect |
|---|---|
| `backupManager.sh --run backupAllDataZ` | local `AllDataZ--Local` → homelab |
| `backupManager.sh --run backupVirtManager` | `~/virt-manager` → `backup-vg--bkVirtpool` |
| `backupManager.sh --run backupServers` | every host of `SERVERS` |
| `backupManager.sh --run backupServers laura` | one host only |
| `backupManager.sh --run syncBackups` | servers mirror + virt-manager mirror → homelab |
| `backupManager.sh --run all` | all of the above, in menu order |

Examples:

```bash
backupManager.sh --run backupServers --run syncBackups   # the routine run
backupManager.sh --run backupServers laura
backupManager.sh --test --run all
```

Every task name and every host name is validated **before the first `rsync`**: an unknown task or
an unknown host prints usage on stderr and exits `2` without running anything.

### Exit codes

| Code | Meaning |
|---|---|
| `0` | every requested task succeeded |
| `1` | at least one task, or one directory, failed |
| `2` | invalid argument, unknown task, unknown host, or no task with a non-tty stdin |
| `3` | another run is already in progress |

Every requested task runs: a failure on one host or one directory is reported and does not abort the
next one. The exit code is non-zero as soon as anything failed, so a scheduler can see the failure.

### One run at a time

Every run takes an exclusive `flock` on `${XDG_RUNTIME_DIR:-/tmp}/backupManager.lock` before it
touches a destination, the test environment included. A second run started while the first one is
still working exits `3` instead of interleaving with it: two concurrent `rsync --delete` passes on
the same mirror can delete files the other one is still transferring. The lock is released when the
process exits, however it exits.

### Desktop notification

A `--run` sequence that succeeds ends with a `notify-send` notification summarising the tasks that
ran, so a scheduled run leaves a visible trace. It is best effort: no `notify-send` on `PATH`, no
session bus, or a failing notification is ignored and never changes the exit code. A failed run is
not notified; it is visible as a failed unit and in the exit code.

## Test mode

`--test` moves the whole environment to `/tmp/backupManager-testEnv`: every source and destination
path, including the remote ones, is rewritten under that directory, so nothing under `/media/local`
is touched. The directory is recreated at the start of each run, left in place afterwards, and
printed so you can inspect it:

```bash
./backupManager.sh --test --run backupServers
```

`--test` combines with `--run`, which is how the non-interactive paths are exercised.

## Logging

The script writes nothing to a log file: everything goes to stdout, so the systemd journal is the
only log. That journal is persistent (`/var/log/journal`, the same base as the rest of the journal,
user units included), and nothing in the script rotates it. With a non-tty stdout, `tput` and
`rsync --progress` are skipped and each step is one plain line.

Every remote `rsync` is started with `-e "$SSH_COMMAND"`, which carries `BatchMode=yes`,
`ConnectTimeout=30`, `ServerAliveInterval=60` and `ServerAliveCountMax=5`. A host that is down or a
connection that dies is therefore reported as a failure within minutes instead of hanging: a stuck
`ssh` would keep the unit active and make the timer skip every later tick without a trace.

```bash
journalctl --user -u backupManager.service -f
```

## Configuration

There is no configuration file, and no plan to add one: this is a personal tool, and the arrays
below are edited in `backupManager.sh` (and then reinstalled with `./install.sh`).

| What | Where |
|---|---|
| Hosts to back up | `SERVERS` array at the top of the script (`andrew laura homelab`) |
| Where a host lands | `backupBaseDir` in `backupServers()`, default `/media/local/backup-vg--bkServers/remote/<host>` |
| Remote login | `fullServerName` in `backupServers()`, default `supertux@<host>.lgdweb.ovh` |
| Directories backed up per host | `DIRECTORIES` array (`/home`, `/srv`, `/var/log`, `/etc`, `/var/lib/docker/volumes`) |
| AllDataZ source and destination | `localAllDataZ` and `remoteHomelabAllDataZ` in `backupAllDataZ()` |
| AllDataZ excludes | the `--exclude=` arguments passed to `buildRsyncArgs` in `backupAllDataZ()` |
| virt-manager source and destination | `virtManagerDir` and `backupDir` in `backupVirtManager()` |
| Homelab mirrors | `homelabBackupDir` in `syncServersBackups()`, `homelabVirtBackupDir` in `syncVirtManagerBackup()` |
| Server excludes | the `--exclude=` arguments passed to `buildRsyncArgs` in `backupServers()` |
| Test environment | `TEST_ENV_DIR`, `/tmp/backupManager-testEnv` |

The common `rsync` options live in `buildRsyncArgs()`; `--sparse` is mandatory on the virt-manager
paths, because `.qcow2` images are sparse files and a copy without it fills the holes.

## Tests

```bash
./tests/run-tests.sh
```

The suite runs entirely against `/tmp/backupManager-testEnv`. Failure paths use a stub `rsync`
first in `PATH`, so no network access is needed.

## Scheduling

Routine run at fixed wall-clock hours (05:00, 11:00, 17:00, 23:00) with a systemd **user**
timer. Units live in `~/.config/systemd/user/`, not in this repository — they are
machine-specific. `%h` is used so nothing personal appears in them.

`~/.config/systemd/user/backupManager.service`:

```ini
[Unit]
Description=backupManager run

[Service]
Type=oneshot
# A run that never returns must not outlive the 6 h cadence.
TimeoutStartSec=5h
# ssh needs the forwarded gpg-agent socket, set at unit level only.
Environment=SSH_AUTH_SOCK=%t/gnupg/S.gpg-agent.ssh
ExecStart=%h/bin/backupManager.sh --run backupServers --run syncBackups
```

`~/.config/systemd/user/backupManager.timer`:

```ini
[Unit]
Description=backupManager at fixed hours

[Timer]
# Fixed wall-clock slots, so a reboot never shifts the schedule. A run started
# by hand does not move it either.
OnCalendar=*-*-* 05,11,17,23:00:00
# A missed slot is skipped: the next one is only a few hours away, and a
# catch-up run right after boot would meet a cold gpg cache anyway.
Persistent=false
Unit=backupManager.service

[Install]
WantedBy=timers.target
```

`OnCalendar` is a calendar timer, not a monotonic one: the four slots stay put across reboots
and manual starts. Use `systemd-analyze calendar '*-*-* 05,11,17,23:00:00'` to check the next
elapses.

```bash
systemctl --user daemon-reload
systemctl --user enable --now backupManager.timer
journalctl --user -u backupManager.service
```

Notes:

- `loginctl enable-linger` is intentionally **not** used: the session stays open, and if it dies the
  backups must fail loudly instead of silently running without the ssh agent.
- `TimeoutStartSec=5h` is shorter than the 6 h gap between slots on purpose: a hung run is killed
  before the next slot would be swallowed by it.
- `Persistent=false` is deliberate: a slot missed while the machine was off is skipped, never
  replayed at boot. After a reboot the gpg cache is empty anyway, so a manual run (or the next
  slot, once the key has been unlocked by hand) is the intended way back in. A manual run does not
  move the schedule.
- Set `SSH_AUTH_SOCK` at unit level, never with `systemctl --user set-environment` or
  `environment.d`: both are overwritten by `gcr-ssh-agent.socket`.
- `backupAllDataZ` and `backupVirtManager` stay manual.

## License

MIT.

## Author

Titux Metal <tituxmetal[at]lgdweb[dot]fr>
