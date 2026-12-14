#!/bin/bash
#
# CLI tests for backupManager.sh.
#
# Everything runs against the test environment (/tmp/backupManager-testEnv), so
# no real backup destination is touched. Failure paths are exercised with a stub
# `rsync` injected first in PATH: that keeps the tests offline and makes the
# command line received by rsync observable.
#
# Usage: tests/run-tests.sh

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$SCRIPT_DIR/backupManager.sh"
TEST_ENV_DIR="/tmp/backupManager-testEnv"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# The real notify-send must not pop up on every successful test run. This no-op
# stub is shared by the whole suite; the notification test prepends its own
# logging stub, which wins.
mkdir -p "$WORK_DIR/bin-noise"
cat > "$WORK_DIR/bin-noise/notify-send" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod +x "$WORK_DIR/bin-noise/notify-send"
export PATH="$WORK_DIR/bin-noise:$PATH"

PASSED=0
FAILED=0

pass() {
  PASSED=$((PASSED + 1))
  printf 'ok   - %s\n' "$1"
}

fail() {
  FAILED=$((FAILED + 1))
  printf 'FAIL - %s\n' "$1"
  [ -n "${2:-}" ] && printf '       %s\n' "$2"
}

# assertThat <description> <expected-exit-code> <command...>
# Runs the command, compares its exit code and keeps the output in $OUT.
assertExit() {
  local description="$1"
  local expected="$2"
  shift 2

  local actual
  OUT="$("$@" 2>&1)"
  actual=$?
  if [ "$actual" -eq "$expected" ]; then
    pass "$description"
  else
    fail "$description" "expected exit $expected, got $actual"
    printf '%s\n' "$OUT" | sed 's/^/       | /'
  fi
}

assertContains() {
  local description="$1"
  local needle="$2"
  if printf '%s' "$OUT" | grep -Fq -- "$needle"; then
    pass "$description"
  else
    fail "$description" "output does not contain: $needle"
    printf '%s\n' "$OUT" | sed 's/^/       | /'
  fi
}

assertNotContains() {
  local description="$1"
  local needle="$2"
  if printf '%s' "$OUT" | grep -Fq -- "$needle"; then
    fail "$description" "output should not contain: $needle"
    printf '%s\n' "$OUT" | sed 's/^/       | /'
  else
    pass "$description"
  fi
}

assertPathExists() {
  local description="$1"
  local path="$2"
  if [ -e "$path" ]; then
    pass "$description"
  else
    fail "$description" "missing path: $path"
  fi
}

assertPathAbsent() {
  local description="$1"
  local path="$2"
  if [ -e "$path" ]; then
    fail "$description" "unexpected path: $path"
  else
    pass "$description"
  fi
}

# Build a PATH prefix holding a stub rsync.
#   - RSYNC_LOG: file receiving one line per invocation
#   - RSYNC_EXIT: exit code returned by the stub
makeRsyncStub() {
  local bin_dir="$1"
  mkdir -p "$bin_dir"
  cat > "$bin_dir/rsync" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$RSYNC_LOG"
exit "${RSYNC_EXIT:-0}"
STUB
  chmod +x "$bin_dir/rsync"
}

runScript() {
  "$SCRIPT" "$@"
}

# ---------------------------------------------------------------- --help

assertExit "--help exits 0" 0 runScript --help
HELP_OUTPUT="$OUT"

for task in backupAllDataZ backupVirtManager backupServers syncBackups all; do
  OUT="$HELP_OUTPUT"
  assertContains "--help documents --run $task" "--run $task"
done

OUT="$HELP_OUTPUT"
assertContains "--help documents the backupServers <host> form" "backupServers <host>"
assertContains "--help documents --test" "/tmp/backupManager-testEnv"
assertContains "--help documents the exit codes" "Exit codes"
assertContains "--help documents exit code 2 for invalid input" "invalid argument"
assertContains "--help documents exit code 3 for a concurrent run" "single-instance lock"

assertExit "-h behaves like --help" 0 runScript -h

# ------------------------------------------------- argument validation

assertExit "unknown argument exits 2" 2 runScript --nope
assertExit "unknown task exits 2" 2 runScript --run bogus
assertContains "unknown task prints usage" "Usage"
assertExit "unknown host exits 2" 2 runScript --run backupServers bogus
assertExit "an empty host is not read as every host" 2 runScript --run backupServers ""
assertExit "--run without task exits 2" 2 runScript --run
assertExit "an invalid task is rejected before --help is honoured" 2 runScript --run bogus --help

# Validation happens before the first rsync: with a failing stub and an
# assertion on the log staying empty, any rsync call would be visible.
makeRsyncStub "$WORK_DIR/bin-invalid"
: > "$WORK_DIR/rsync-invalid.log"
OUT="$(
  PATH="$WORK_DIR/bin-invalid:$PATH" \
  RSYNC_LOG="$WORK_DIR/rsync-invalid.log" \
  RSYNC_EXIT=0 \
  "$SCRIPT" --test --run backupServers bogus 2>&1
)"
if [ -s "$WORK_DIR/rsync-invalid.log" ]; then
  fail "invalid host runs no rsync" "rsync was invoked"
else
  pass "invalid host runs no rsync"
fi

# ---------------------------------------------- no arguments, no tty

assertExit "no argument with a non-tty stdin exits 2" 2 bash -c "'$SCRIPT' < /dev/null"

# ------------------------------------------------------- test mode runs

# A marker inside the test environment proves it is recreated on every run.
mkdir -p "$TEST_ENV_DIR"
: > "$TEST_ENV_DIR/stale-marker"

assertExit "--test --run backupServers laura exits 0" 0 runScript --test --run backupServers laura

assertPathAbsent "test mode recreates the environment" "$TEST_ENV_DIR/stale-marker"
assertPathExists "one host backs up /home" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/laura/home/sample.txt"
assertPathExists "one host backs up docker volumes" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/laura/var/lib/docker/volumes/sample.txt"
assertPathAbsent "one host does not copy the other hosts" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/andrew/etc/sample.txt"
assertPathAbsent "one host does not copy homelab" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/homelab/etc/sample.txt"
assertContains "test mode announces the environment path" "$TEST_ENV_DIR"

assertExit "--test --run backupServers backs up every host" 0 runScript --test --run backupServers
for server in andrew laura homelab; do
  assertPathExists "all hosts: $server backed up" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/$server/etc/sample.txt"
done

assertExit "--test --run backupAllDataZ exits 0" 0 runScript --test --run backupAllDataZ
assertPathExists "AllDataZ backed up to homelab" "$TEST_ENV_DIR/homelab/media/local/AllDataZ/sample.txt"
assertPathAbsent "AllDataZ replicate prunes deleted files" "$TEST_ENV_DIR/homelab/media/local/AllDataZ/toBeDeleted"

assertExit "--test --run backupVirtManager exits 0" 0 runScript --test --run backupVirtManager
assertPathExists "virt-manager backed up" "$TEST_ENV_DIR/media/local/backup-vg--bkVirtpool/sample.txt"

assertExit "--test --run backupServers --run backupVirtManager --run syncBackups exits 0" 0 \
  runScript --test --run backupServers --run backupVirtManager --run syncBackups
assertPathExists "servers mirror synced to homelab" "$TEST_ENV_DIR/homelab/media/local/backup/remote/laura/etc/sample.txt"
assertPathExists "virt-manager mirror synced to homelab" "$TEST_ENV_DIR/homelab/media/local/backup-virt-manager/sample.txt"

assertExit "--test --run all exits 0" 0 runScript --test --run all
assertPathExists "all: servers backed up" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/andrew/home/sample.txt"
assertPathExists "all: AllDataZ backed up" "$TEST_ENV_DIR/homelab/media/local/AllDataZ/sample.txt"
assertPathExists "all: virt-manager synced" "$TEST_ENV_DIR/homelab/media/local/backup-virt-manager/sample.txt"

# --------------------------------------------------- repeated --run

makeRsyncStub "$WORK_DIR/bin-repeat"
: > "$WORK_DIR/rsync-repeat.log"
OUT="$(
  PATH="$WORK_DIR/bin-repeat:$PATH" \
  RSYNC_LOG="$WORK_DIR/rsync-repeat.log" \
  "$SCRIPT" --test --run backupAllDataZ --run backupVirtManager 2>&1
)"
STATUS=$?
[ "$STATUS" -eq 0 ] && pass "repeated --run exits 0" || fail "repeated --run exits 0" "exit $STATUS"
if [ "$(wc -l < "$WORK_DIR/rsync-repeat.log")" -eq 2 ]; then
  pass "repeated --run executes both tasks"
else
  fail "repeated --run executes both tasks" "rsync called $(wc -l < "$WORK_DIR/rsync-repeat.log") time(s)"
fi

# ---------------------------------------------- logging without a tty

if grep -q -- '--progress' "$WORK_DIR/rsync-repeat.log"; then
  fail "no --progress when stdout is not a tty" "--progress was passed to rsync"
else
  pass "no --progress when stdout is not a tty"
fi

assertNotContains "no tput escape sequence when stdout is not a tty" "$(printf '\033')"

# ------------------------------------------------------- failure paths

makeRsyncStub "$WORK_DIR/bin-fail"
: > "$WORK_DIR/rsync-fail.log"
OUT="$(
  PATH="$WORK_DIR/bin-fail:$PATH" \
  RSYNC_LOG="$WORK_DIR/rsync-fail.log" \
  RSYNC_EXIT=23 \
  "$SCRIPT" --test --run backupAllDataZ 2>&1
)"
STATUS=$?
[ "$STATUS" -ne 0 ] && pass "a failed rsync exits non-zero" || fail "a failed rsync exits non-zero" "exit $STATUS"
assertContains "a failed rsync is reported" "failed"

# A failure on one task must not abort the following ones.
: > "$WORK_DIR/rsync-fail.log"
OUT="$(
  PATH="$WORK_DIR/bin-fail:$PATH" \
  RSYNC_LOG="$WORK_DIR/rsync-fail.log" \
  RSYNC_EXIT=23 \
  "$SCRIPT" --test --run backupAllDataZ --run backupVirtManager 2>&1
)"
STATUS=$?
[ "$STATUS" -ne 0 ] && pass "combined failure exits non-zero" || fail "combined failure exits non-zero" "exit $STATUS"
if [ "$(wc -l < "$WORK_DIR/rsync-fail.log")" -eq 2 ]; then
  pass "a failing task does not abort the next one"
else
  fail "a failing task does not abort the next one" "rsync called $(wc -l < "$WORK_DIR/rsync-fail.log") time(s)"
fi

# A failed directory on one host must not abort the remaining ones. The stub
# delegates to the real rsync, then reports a failure for a single directory,
# so the copies still happen and the failure stays reproducible offline.
makeRsyncStub "$WORK_DIR/bin-flaky"
cat > "$WORK_DIR/bin-flaky/rsync" <<STUB
#!/bin/bash
printf '%s\\n' "\$*" >> "\$RSYNC_LOG"
$(command -v rsync) "\$@"
case "\$*" in
  *laura/etc*) exit 23 ;;
esac
exit 0
STUB
chmod +x "$WORK_DIR/bin-flaky/rsync"
: > "$WORK_DIR/rsync-flaky.log"
OUT="$(
  PATH="$WORK_DIR/bin-flaky:$PATH" \
  RSYNC_LOG="$WORK_DIR/rsync-flaky.log" \
  "$SCRIPT" --test --run backupServers 2>&1
)"
STATUS=$?
[ "$STATUS" -ne 0 ] && pass "one bad directory fails the run" || fail "one bad directory fails the run" "exit $STATUS"
assertPathExists "one bad directory does not stop the other directories" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/laura/var/log/sample.txt"
assertPathExists "one bad directory does not stop the other hosts" "$TEST_ENV_DIR/media/local/backup-vg--bkServers/remote/homelab/etc/sample.txt"

# The interactive menu must propagate a failure instead of exiting 0.
if command -v script > /dev/null 2>&1; then
  : > "$WORK_DIR/rsync-menu.log"
  OUT="$(
    printf '4\n1\n' | \
    PATH="$WORK_DIR/bin-fail:$PATH" \
    RSYNC_LOG="$WORK_DIR/rsync-menu.log" \
    RSYNC_EXIT=23 \
    script -qec "'$SCRIPT' --test" /dev/null 2>&1
  )"
  STATUS=$?
  [ "$STATUS" -ne 0 ] && pass "the menu propagates a server backup failure" || fail "the menu propagates a server backup failure" "exit $STATUS"
else
  printf 'skip - the menu propagates a server backup failure (no script(1))\n'
fi

# ------------------------------------------------------ single-instance lock

# A slow stub keeps the first run inside its critical section.
mkdir -p "$WORK_DIR/bin-slow"
cat > "$WORK_DIR/bin-slow/rsync" <<'STUB'
#!/bin/bash
sleep 2
exit 0
STUB
chmod +x "$WORK_DIR/bin-slow/rsync"

PATH="$WORK_DIR/bin-slow:$PATH" "$SCRIPT" --test --run backupAllDataZ > /dev/null 2>&1 &
FIRST_PID=$!
sleep 1

OUT="$(PATH="$WORK_DIR/bin-slow:$PATH" "$SCRIPT" --test --run backupAllDataZ 2>&1)"
STATUS=$?

wait "$FIRST_PID"
FIRST_STATUS=$?

[ "$FIRST_STATUS" -eq 0 ] && pass "the first concurrent run succeeds" || fail "the first concurrent run succeeds" "exit $FIRST_STATUS"
[ "$STATUS" -eq 3 ] && pass "a concurrent run exits 3" || fail "a concurrent run exits 3" "exit $STATUS"
assertContains "a concurrent run explains itself" "Another backupManager run is in progress"

assertExit "the lock is released once the first run exits" 0 runScript --test --run backupAllDataZ

# ------------------------------------------------------------ notification

mkdir -p "$WORK_DIR/bin-notify"
cat > "$WORK_DIR/bin-notify/notify-send" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$NOTIFY_LOG"
STUB
chmod +x "$WORK_DIR/bin-notify/notify-send"

: > "$WORK_DIR/notify.log"
OUT="$(
  PATH="$WORK_DIR/bin-notify:$PATH" \
  NOTIFY_LOG="$WORK_DIR/notify.log" \
  "$SCRIPT" --test --run syncBackups 2>&1
)"
STATUS=$?
[ "$STATUS" -eq 0 ] && pass "the notified run succeeds" || fail "the notified run succeeds" "exit $STATUS"
if grep -Fq "Run succeeded: syncBackups" "$WORK_DIR/notify.log"; then
  pass "a successful run notifies the desktop"
else
  fail "a successful run notifies the desktop" "notification log empty or unexpected"
fi

# A failed run must stay silent: the exit code is the signal.
mkdir -p "$WORK_DIR/bin-notify-fail"
cat > "$WORK_DIR/bin-notify-fail/rsync" <<'STUB'
#!/bin/bash
exit 23
STUB
chmod +x "$WORK_DIR/bin-notify-fail/rsync"
cp "$WORK_DIR/bin-notify/notify-send" "$WORK_DIR/bin-notify-fail/notify-send"
: > "$WORK_DIR/notify-fail.log"
OUT="$(
  PATH="$WORK_DIR/bin-notify-fail:$PATH" \
  NOTIFY_LOG="$WORK_DIR/notify-fail.log" \
  "$SCRIPT" --test --run syncBackups 2>&1
)"
STATUS=$?
[ "$STATUS" -ne 0 ] && pass "the silent run fails" || fail "the silent run fails" "exit $STATUS"
if [ -s "$WORK_DIR/notify-fail.log" ]; then
  fail "a failed run does not notify" "notification was sent"
else
  pass "a failed run does not notify"
fi

# ------------------------------------------------------------ install

if [ -x "$SCRIPT_DIR/install.sh" ]; then
  pass "install.sh is executable"
else
  fail "install.sh is executable"
fi

PREFIX_DIR="$WORK_DIR/prefix"
assertExit "install.sh installs into PREFIX" 0 env PREFIX="$PREFIX_DIR" "$SCRIPT_DIR/install.sh"
assertPathExists "install.sh installs backupManager.sh" "$PREFIX_DIR/backupManager.sh"
if [ -x "$PREFIX_DIR/backupManager.sh" ]; then
  pass "installed copy is executable"
else
  fail "installed copy is executable"
fi

printf '\n# a local change\n' >> "$PREFIX_DIR/backupManager.sh"
assertExit "install.sh still succeeds when the installed copy differs" 0 env PREFIX="$PREFIX_DIR" "$SCRIPT_DIR/install.sh"
assertContains "install.sh warns when the installed copy differs" "differs"

# Installing over the clone itself must not try to copy the file onto itself.
assertExit "install.sh succeeds when PREFIX is the clone" 0 env PREFIX="$SCRIPT_DIR" "$SCRIPT_DIR/install.sh"
assertContains "install.sh reports that the clone needs no install" "nothing to install"

# ------------------------------------------------------------ summary

printf '\n%d passed, %d failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
