#!/bin/bash

# Name: backupManager.sh
# Description: Manage backups for various local and remote resources.
# Author: Titux Metal <tituxmetal[at]lgdweb[dot]fr>
# Url: https://github.com/TituxMetal/backupManager
# Version: 2.1
# Revision: 2026.12.14
# License: MIT License

# Global variables
TEST_MODE=false
# Test environment, recreated on every --test run and never cleaned up at exit.
TEST_ENV_DIR="/tmp/backupManager-testEnv"
# Root prefix for every path used by the tasks; only --test changes it.
BASE_DIR=""
SERVERS=(andrew laura homelab)
DIRECTORIES=("/home" "/srv" "/var/log" "/etc" "/var/lib/docker/volumes")
# Tasks accepted by --run. This is the single source of truth for validation.
TASKS=(backupAllDataZ backupVirtManager backupServers syncBackups all)

# Single-instance lock: the timer and a manual run must never write to the same
# --delete mirror at the same time.
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/backupManager.lock"

# ssh options applied to every remote rsync. An unreachable host or a dead
# connection has to fail within minutes: without them a stuck ssh keeps the
# unit active forever and the timer silently skips every later tick.
SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=60 -o ServerAliveCountMax=5"

# Requested tasks, in command-line order, as two parallel arrays.
RUN_TASKS=()
RUN_HOSTS=()

# Populated by buildRsyncArgs, used by every task.
RSYNC_ARGS=()

usage() {
  cat <<'EOF'
Usage: backupManager.sh [--test] [--run <task> [host]]... [--help]

Run backup tasks without the interactive menu, for cron and systemd timers.

Options:
  --help, -h            Show this help and exit.
  --test                Use /tmp/backupManager-testEnv only. The directory is
                        recreated at the start of each run, never cleaned up at
                        exit, and printed so it can be inspected.
                        Combinable with --run.
  --run <task> [host]   Run a task directly, without the menu. Repeatable; the
                        tasks run in the order given.

Tasks:
  --run backupAllDataZ            Local AllDataZ -> homelab
  --run backupVirtManager         virt-manager -> virtpool slice
  --run backupServers             Every host in SERVERS
  --run backupServers <host>      One host only
  --run syncBackups               Servers mirror + virt-manager mirror -> homelab
  --run all                       The six menu entries

Without --run the interactive menu is shown when stdin is a terminal.

Exit codes:
  0  every requested task succeeded
  1  at least one task or one directory failed
  2  invalid argument, unknown task, unknown host, or no task without a terminal
  3  another run is already in progress (single-instance lock)

Output goes to the standard output: capture it with the systemd journal
(journalctl --user -u backupManager.service -f). No log file is written.
A --run sequence that succeeds also raises a desktop notification when
notify-send is available; a failed one stays visible through the exit code.

Examples:
  backupManager.sh --help
  backupManager.sh --run backupServers laura
  backupManager.sh --run backupServers --run syncBackups
  backupManager.sh --test --run all
EOF
}

# Function to print a message with formatting.
# Formatting and colours are used only when stdout is a terminal: under
# systemd, output stays one plain line per step.
# Usage: printMessage <message>
# Arguments:
#   - message: The message to be printed
printMessage() {
  local message="$1"
  if [ -t 1 ]; then  # Check if output is a terminal
    tput setaf 2
    echo -en "-------------------------------------------\n"
    echo -en "${message}\n"
    echo -en "-------------------------------------------\n"
    tput sgr0
  else
    echo -en "${message}\n"
  fi
}

# Function to report a successful --run sequence on the desktop, so a scheduled
# run leaves a visible trace. Best effort: a missing notify-send, a missing
# session bus or a failing notification never changes the exit code.
# Usage: notifySuccess <tasks...>
# Arguments:
#   - tasks: the task names that ran, joined in the message
notifySuccess() {
  command -v notify-send > /dev/null 2>&1 || return 0
  notify-send --app-name=backupManager "Backup Manager" "Run succeeded: $*" > /dev/null 2>&1
  return 0
}

# Function to build the common rsync arguments.
# --progress is added only when stdout is a terminal: a journal does not need
# a progress bar, and one plain line per step is easier to read there.
# Usage: buildRsyncArgs [extra rsync argument...]
# Arguments:
#   - extra arguments appended after the common ones
buildRsyncArgs() {
  RSYNC_ARGS=(-rltv --human-readable --stats --delete)
  if [ -t 1 ]; then
    RSYNC_ARGS+=(--progress)
  fi
  RSYNC_ARGS+=("$@")
}

# Function to create a directory.
# Quiet on purpose: the tasks print one line per step, and mkdir -v would add
# noise to the journal.
# Usage: createDir <directory_path>
#   <directory_path>: The path of the directory to be created.
# Returns non-zero when the directory cannot be created.
createDir() {
  mkdir -p "$1"
}

# Function to populate a directory with sample data
# Arguments:
#   $1: The name of the data
#   $2: The file to write the sample data to
populateDir() {
  local data="$1"
  local file="$2"
  echo "Sample data for $data" > "$file"
}

# Function to set up the test environment for the backupManager script.
# This function recreates the necessary source and destination directories for
# each server, as well as populates them with sample files for testing purposes.
# It also creates the source and destination directories for backupAllDataZ and
# backupVirtManager, and populates them with sample files.
# Finally, it creates the destination directory for syncBackups.
# The directory is recreated on every run and left in place afterwards.
# This function does not return any value.
setupTestEnvironment() {
  # Guard against wiping anything else than the dedicated test directory.
  if [ "$BASE_DIR" != "$TEST_ENV_DIR" ] || [ -z "$BASE_DIR" ]; then
    printMessage "Refusing to recreate unexpected test directory: $BASE_DIR"
    return 1
  fi

  printMessage "Setting up test environment in $BASE_DIR..."

  rm -rf "$BASE_DIR"
  createDir "$BASE_DIR" || return 1

  local serverDirs=("home" "srv" "etc" "var/lib/docker/volumes" "var/log")

  # Create source and destination directories for each server
  for server in "${SERVERS[@]}"; do
    for dir in "${serverDirs[@]}"; do
      # Create source test directories for backupServers
      createDir "$BASE_DIR/$server/$dir"
      # Create destination test directories for backupServers
      createDir "$BASE_DIR/media/local/backup-vg--bkServers/remote/$server/$dir"
      populateDir "/$server" "$BASE_DIR/$server/$dir/sample.txt"
    done
  done

  # Create source test directory for backupAllDataZ
  createDir "$BASE_DIR/media/local/AllDataZ--Local"
  # Create destination test directory for backupAllDataZ
  createDir "$BASE_DIR/homelab/media/local/AllDataZ"
  createDir "$BASE_DIR/homelab/media/local/AllDataZ/toBeDeleted"
  populateDir "/AllDataZ--Local" "$BASE_DIR/media/local/AllDataZ--Local/sample.txt"
  # Create source test direcory for backupVirtManager
  createDir "$BASE_DIR/home/titux/virt-manager"
  # Create destination test directory for backupVirtManager
  createDir "$BASE_DIR/media/local/backup-vg--bkVirtpool"

  populateDir "/virt-manager" "$BASE_DIR/home/titux/virt-manager/sample.txt"
  # Create destination test directories for syncBackups (servers + virt-manager)
  createDir "$BASE_DIR/homelab/media/local/backup"
  createDir "$BASE_DIR/homelab/media/local/backup-virt-manager"

  printMessage "Test environment setup completed."
  printMessage "Test environment: $BASE_DIR"
}

# Function to backup all data from localAllDataZ to remoteHomelabAllDataZ using rsync.
# Returns non-zero when rsync fails.
backupAllDataZ() {
  local localAllDataZ="/media/local/AllDataZ--Local"
  local remoteHomelabAllDataZ="supertux@homelab.local:/media/local/AllDataZ"
  buildRsyncArgs --exclude='lost+found' --exclude='/**/*.cache/' --exclude='/**/*.next/' --exclude='/**/dist/' --exclude='/**/node_modules/'

  if [ "$TEST_MODE" = true ]; then
    localAllDataZ="$BASE_DIR/media/local/AllDataZ--Local"
    remoteHomelabAllDataZ="$BASE_DIR/homelab/media/local/AllDataZ"

    printMessage "Source in test mode check: $localAllDataZ"
    printMessage "Dest in test mode check: $remoteHomelabAllDataZ"
  fi

  printMessage "Starting backup of AllDataZ..."

  if rsync -e "$SSH_COMMAND" "${RSYNC_ARGS[@]}" "$localAllDataZ/" "$remoteHomelabAllDataZ/"; then
    printMessage "Backup of AllDataZ completed successfully."
    return 0
  fi

  printMessage "Failed to backup AllDataZ."
  return 1
}

# Function to backup the virt-manager directory using rsync.
# The destination is a dedicated backup slice (VG backup-vg, owned by titux, no sudo needed).
# --sparse is mandatory: .qcow2 images are sparse files, without it rsync fills the holes.
# Returns non-zero when rsync fails.
backupVirtManager() {
  # Directory path of the virt-manager directory
  local virtManagerDir="/home/titux/virt-manager"
  # Directory path where the backup will be stored
  local backupDir="/media/local/backup-vg--bkVirtpool"
  buildRsyncArgs --sparse --exclude='lost+found'

  if [ "$TEST_MODE" = true ]; then
    # Directory path of the virt-manager directory in test mode
    virtManagerDir="$BASE_DIR/home/titux/virt-manager"
    # Directory path where the backup will be stored in test mode
    backupDir="$BASE_DIR/media/local/backup-vg--bkVirtpool"

    printMessage "Source in test mode check: $virtManagerDir"
    printMessage "Dest in test mode check: $backupDir"
  fi

  printMessage "Starting backup of virt-manager..."

  if rsync "${RSYNC_ARGS[@]}" "$virtManagerDir/" "$backupDir/"; then
    printMessage "Backup of virt-manager completed successfully."
    return 0
  fi

  printMessage "Failed to backup virt-manager."
  return 1
}

# Function to backup servers
# Parameters:
#   - serverName: The name of the server to backup
# Description:
#   This function performs a backup of specified directories on a remote server using rsync.
#   It creates the necessary directory structure on the backup destination and then performs
#   the rsync operation for each directory. If TEST_MODE is enabled, it uses a local directory
#   as the source and destination for testing purposes.
#   A failure on one directory is reported and does not stop the remaining ones.
# Returns:
#   Non-zero when at least one directory failed.
backupServers() {
  local serverName="$1"
  local fullServerName="supertux@${serverName}.lgdweb.ovh:"
  local backupBaseDir="/media/local/backup-vg--bkServers/remote/${serverName}"
  buildRsyncArgs --exclude='/lost+found' --exclude='/**/*.cache/' --exclude='/**/system@*' --exclude='/*_event-data/' --exclude='/**/letsencrypt' --exclude='/**/dummykey.pem'

  if [ "$TEST_MODE" = true ]; then
    fullServerName="$BASE_DIR/$serverName"
    backupBaseDir="$BASE_DIR/media/local/backup-vg--bkServers/remote/${serverName}"

    printMessage "Source in test mode check: $fullServerName"
    printMessage "Dest in test mode check: $backupBaseDir"
  fi

  # Perform the rsync operation for each directory using sudo on the remote side.
  # Every directory is created right before its transfer: a destination that
  # cannot be created fails that directory only, never the remaining ones.
  local status=0
  for dir in "${DIRECTORIES[@]}"; do
    if [ "$TEST_MODE" = true ]; then
      printMessage "Source in for loop: $fullServerName$dir/"
      printMessage "Dest in for loop: $backupBaseDir$dir/"
    fi

    if ! createDir "$backupBaseDir$dir"; then
      printMessage "Failed to create $backupBaseDir$dir for $serverName."
      status=1
      continue
    fi

    printMessage "Starting backup of $dir from $serverName..."

    # No "||": rsync failures must be visible in its exit code.
    if rsync -e "$SSH_COMMAND" "${RSYNC_ARGS[@]}" --rsync-path="sudo rsync" "$fullServerName$dir/" "$backupBaseDir$dir/"; then
      printMessage "Backup of $dir from $serverName completed successfully."
    else
      printMessage "Failed to backup $dir from $serverName."
      status=1
    fi
  done

  return "$status"
}

# Function to back up every server of SERVERS.
# A failure on one server is reported and does not stop the remaining ones.
# Returns non-zero when at least one server failed.
backupAllServers() {
  local status=0
  local server
  for server in "${SERVERS[@]}"; do
    backupServers "$server" || status=1
  done
  return "$status"
}

# Function to synchronize the servers mirror (remote/) with the homelab.
# Local source stays on the bkServers slice; destination is owned by supertux
# on the homelab (no sudo on either side).
# Returns non-zero when rsync fails.
syncServersBackups() {
  local localRemoteDir="/media/local/backup-vg--bkServers/remote"
  local homelabBackupDir="supertux@homelab.local:/media/local/backup/remote"
  buildRsyncArgs --exclude='lost+found'

  if [ "$TEST_MODE" = true ]; then
    localRemoteDir="$BASE_DIR/media/local/backup-vg--bkServers/remote"
    homelabBackupDir="$BASE_DIR/homelab/media/local/backup/remote"

    printMessage "Source in test mode check: $localRemoteDir"
    printMessage "Dest in test mode check: $homelabBackupDir"
  fi

  printMessage "Starting sync of servers backups with homelab..."

  if rsync -e "$SSH_COMMAND" "${RSYNC_ARGS[@]}" "$localRemoteDir/" "$homelabBackupDir/"; then
    printMessage "Sync of servers backups with homelab completed successfully."
    return 0
  fi

  printMessage "Failed to sync servers backups with homelab."
  return 1
}

# Function to synchronize the virt-manager mirror with the homelab.
# --sparse is mandatory: .qcow2 images are sparse files, without it rsync fills the holes.
# Returns non-zero when rsync fails.
syncVirtManagerBackup() {
  local localVirtBackupDir="/media/local/backup-vg--bkVirtpool"
  local homelabVirtBackupDir="supertux@homelab.local:/media/local/backup-virt-manager"
  buildRsyncArgs --sparse --exclude='lost+found'

  if [ "$TEST_MODE" = true ]; then
    localVirtBackupDir="$BASE_DIR/media/local/backup-vg--bkVirtpool"
    homelabVirtBackupDir="$BASE_DIR/homelab/media/local/backup-virt-manager"

    printMessage "Source in test mode check: $localVirtBackupDir"
    printMessage "Dest in test mode check: $homelabVirtBackupDir"
  fi

  printMessage "Starting sync of virt-manager backup with homelab..."

  if rsync -e "$SSH_COMMAND" "${RSYNC_ARGS[@]}" "$localVirtBackupDir/" "$homelabVirtBackupDir/"; then
    printMessage "Sync of virt-manager backup with homelab completed successfully."
    return 0
  fi

  printMessage "Failed to sync virt-manager backup with homelab."
  return 1
}

# Function to synchronize all local backups with the homelab (servers + virt-manager).
# Both steps run even when the first one fails.
# Returns non-zero when at least one step failed.
syncBackups() {
  local status=0
  syncServersBackups || status=1
  syncVirtManagerBackup || status=1
  return "$status"
}

# Function to run every task, as the "all" task and menu entry 6 do.
# Returns non-zero when at least one step failed.
runAllTasks() {
  local status=0
  backupAllDataZ || status=1
  backupVirtManager || status=1
  backupAllServers || status=1
  syncBackups || status=1
  return "$status"
}

# Function: runTask
# Description: runs one requested task, without stopping at the first failure.
# Arguments:
#   $1: the task name
#   $2: an optional host, only used by backupServers
# Returns: the task status
runTask() {
  local task="$1"
  local host="${2:-}"

  case "$task" in
    backupAllDataZ) backupAllDataZ ;;
    backupVirtManager) backupVirtManager ;;
    backupServers)
      if [ -n "$host" ]; then
        backupServers "$host"
      else
        backupAllServers
      fi ;;
    syncBackups) syncBackups ;;
    all) runAllTasks ;;
    *) return 2 ;;
  esac
}

# Function: isKnownTask
# Description: returns 0 when the argument is a task name accepted by --run.
isKnownTask() {
  local task
  for task in "${TASKS[@]}"; do
    if [ "$1" = "$task" ]; then
      return 0
    fi
  done
  return 1
}

# Function: isKnownServer
# Description: returns 0 when the argument is a host of the SERVERS array.
isKnownServer() {
  local server
  for server in "${SERVERS[@]}"; do
    if [ "$1" = "$server" ]; then
      return 0
    fi
  done
  return 1
}

# Function: requireKnownTask
# Description: records a requested task after validating its name and host.
# Validation happens while parsing, so an invalid command line exits 2 before
# anything runs, including before the test environment is recreated.
# Arguments:
#   $1: the task name
#   $2: an optional host, only accepted for backupServers
# Returns: 0 on success, 2 on an unknown task or host.
requireKnownTask() {
  local task="$1"
  local host="${2:-}"

  if ! isKnownTask "$task"; then
    printf 'Unknown task: %s\n\n' "$task" >&2
    usage >&2
    return 2
  fi

  if [ -n "$host" ] && ! isKnownServer "$host"; then
    printf 'Unknown host: %s\n\n' "$host" >&2
    usage >&2
    return 2
  fi

  RUN_TASKS+=("$task")
  RUN_HOSTS+=("$host")
  return 0
}

# Function: parseArgs
# Description: parses the command line into TEST_MODE, RUN_TASKS and RUN_HOSTS.
# Returns 0 to continue, 2 on an invalid argument. --help exits directly.
parseArgs() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --help|-h)
        usage
        exit 0 ;;
      --test)
        TEST_MODE=true
        shift ;;
      --run)
        if [ $# -lt 2 ]; then
          printf -- '--run requires a task\n\n' >&2
          usage >&2
          return 2
        fi
        local task="$2"
        local host=""
        shift 2
        # A host only follows backupServers, and never looks like an option.
        if [ "$task" = "backupServers" ] && [ $# -gt 0 ] && [ -n "$1" ] && [ "${1#--}" = "$1" ]; then
          host="$1"
          shift
        fi
        requireKnownTask "$task" "$host" || return 2 ;;
      *)
        printf 'Unknown argument: %s\n\n' "$1" >&2
        usage >&2
        return 2 ;;
    esac
  done
  return 0
}

# Function: acquireLock
# Description: takes the single-instance lock for the whole run. The descriptor
# stays open until the process exits, which releases it. Two runs sharing a
# --delete destination can delete what the other one is transferring, so the
# second one gives up immediately instead of interleaving.
# Returns 0 when the lock is held, 3 when another run holds it.
acquireLock() {
  if ! exec 9>"$LOCK_FILE"; then
    printf 'Cannot open the lock file: %s\n' "$LOCK_FILE" >&2
    return 3
  fi

  if ! flock -n 9; then
    printf 'Another backupManager run is in progress (%s).\n' "$LOCK_FILE" >&2
    return 3
  fi

  return 0
}

# Function: runRequestedTasks
# Description: runs every task collected from --run, in order.
# All requested tasks run: a failure on one is reported and does not abort the next.
# Returns 0 only when every requested task succeeded.
runRequestedTasks() {
  local status=0
  local index task host
  for index in "${!RUN_TASKS[@]}"; do
    task="${RUN_TASKS[$index]}"
    host="${RUN_HOSTS[$index]}"

    if ! runTask "$task" "$host"; then
      printMessage "Task $task failed."
      status=1
    fi
  done
  return "$status"
}

# Function: selectBackupTask
# Description: Displays a menu of backup tasks and performs the selected task based on user input.
# Returns the status of the selected task, 1 on an invalid choice.
selectBackupTask() {
  echo "1. Backup local AllDataZ to homelab"
  echo "2. Backup virt-manager"
  echo "3. Backup all servers"
  echo "4. Backup a specific server"
  echo "5. Sync local backups with homelab"
  echo "6. Run all backup tasks"
  read -r -p "Enter your choice: " choice

  case $choice in
    1) backupAllDataZ ;;
    2) backupVirtManager ;;
    3) backupAllServers ;;
    4)
       echo "Select the server to backup:"
       local selectedStatus=1
       select serverName in "${SERVERS[@]}"; do
         if [[ -n "$serverName" ]]; then
           backupServers "$serverName"
           selectedStatus=$?
           break
         else
           echo "Invalid choice. Please select a valid server number."
         fi
       done
       return "$selectedStatus" ;;
    5) syncBackups ;;
    6) runAllTasks ;;
    *)
      echo "Invalid choice" >&2
      return 1 ;;
  esac
}

main() {
  trap 'printMessage "Interrupted by user"; exit 130' INT

  parseArgs "$@" || return 2

  # Taken before anything touches a destination, the test environment included.
  acquireLock || return 3

  if [ "$TEST_MODE" = true ]; then
    printMessage "Test mode enabled"
    BASE_DIR="$TEST_ENV_DIR"
    setupTestEnvironment || return 1
  fi

  printMessage "Backup Manager Initialized"

  if [ ${#RUN_TASKS[@]} -eq 0 ]; then
    if [ ! -t 0 ]; then
      printf 'No task requested and stdin is not a terminal: use --run <task> or --help.\n' >&2
      return 2
    fi
    selectBackupTask
    return $?
  fi

  local status=0
  runRequestedTasks || status=$?
  if [ "$status" -eq 0 ]; then
    notifySuccess "${RUN_TASKS[*]}"
  fi
  return "$status"
}

main "$@"
exit $?
