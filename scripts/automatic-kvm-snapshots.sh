#!/usr/bin/env bash
set -Eeuo pipefail

PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'

readonly DATE_BIN="${DATE_BIN:-date}"
readonly FLOCK_BIN="${FLOCK_BIN:-flock}"
readonly LOCK_FILE="${LOCK_FILE:-/run/lock/automatic-kvm-snapshots.lock}"
readonly RETENTION="${RETENTION:-3}"
readonly SNAPSHOT_PREFIX="${SNAPSHOT_PREFIX:-cronjob_}"
readonly VIRSH_BIN="${VIRSH_BIN:-virsh}"

# Only handle snapshots for whitelisted VMs.
readonly -a VM_BACKUP_WHITELIST=("AlmaLinux-VM1" "AlmaLinux-VM2")

log() {
  local timestamp

  timestamp=$("$DATE_BIN" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || printf 'unknown-time')
  printf '%s %s\n' "$timestamp" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

require_command() {
  local command=$1

  command -v "$command" >/dev/null 2>&1 || die "required command not found: $command"
}

validate_config() {
  [[ "$RETENTION" =~ ^[1-9][0-9]*$ ]] || die "RETENTION must be a positive integer"

  require_command "$DATE_BIN"
  require_command "$FLOCK_BIN"
  require_command "$VIRSH_BIN"
}

take_lock() {
  local lock_dir

  lock_dir=$(dirname "$LOCK_FILE")
  [[ -d "$lock_dir" ]] || die "lock directory does not exist: $lock_dir"

  exec 9>>"$LOCK_FILE" || die "unable to open lock file: $LOCK_FILE"
  "$FLOCK_BIN" -n 9 || die "another snapshot run is already active"
}

read_command_lines() {
  local -n destination=$1
  shift

  local output
  destination=()

  if ! output=$("$@"); then
    return 1
  fi

  [[ -n "$output" ]] || return 0
  # shellcheck disable=SC2034 # destination is a nameref to the caller's array.
  mapfile -t destination <<<"$output"
}

array_contains() {
  local needle=$1
  shift

  local item
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done

  return 1
}

list_all_vms() {
  read_command_lines "$1" "$VIRSH_BIN" list --all --name
}

list_snapshots() {
  local vm=$1

  read_command_lines "$2" "$VIRSH_BIN" snapshot-list --domain "$vm" --name
}

cron_snapshots_from() {
  local -n source_snapshots=$1
  local -n cron_destination=$2

  local snapshot
  cron_destination=()

  for snapshot in "${source_snapshots[@]}"; do
    [[ "$snapshot" == "$SNAPSHOT_PREFIX"* ]] && cron_destination+=("$snapshot")
  done
}

sort_snapshots_by_name() {
  local -n snapshots=$1

  ((${#snapshots[@]} > 0)) || return 0
  mapfile -t snapshots < <(printf '%s\n' "${snapshots[@]}" | LC_ALL=C sort)
}

snapshot_exists() {
  local snapshot_name=$1
  shift

  array_contains "$snapshot_name" "$@"
}

create_snapshot() {
  local vm=$1
  local snapshot_name=$2

  log "Creating snapshot $snapshot_name for $vm"
  "$VIRSH_BIN" snapshot-create-as --domain "$vm" --name "$snapshot_name"
}

delete_snapshot() {
  local vm=$1
  local snapshot_name=$2

  log "Deleting snapshot $snapshot_name for $vm"
  "$VIRSH_BIN" snapshot-delete --domain "$vm" --snapshotname "$snapshot_name"
}

prune_old_snapshots() {
  local vm=$1
  local -a snapshots
  local -a cron_snapshots
  local delete_count
  local index

  if ! list_snapshots "$vm" snapshots; then
    log "ERROR: failed to list snapshots for $vm"
    return 1
  fi

  cron_snapshots_from snapshots cron_snapshots
  sort_snapshots_by_name cron_snapshots

  ((${#cron_snapshots[@]} > RETENTION)) || return 0

  delete_count=$((${#cron_snapshots[@]} - RETENTION))
  for ((index = 0; index < delete_count; index++)); do
    if ! delete_snapshot "$vm" "${cron_snapshots[$index]}"; then
      log "ERROR: failed to delete snapshot ${cron_snapshots[$index]} for $vm"
      return 1
    fi
  done
}

backup_vm() {
  local vm=$1
  local snapshot_name=$2
  local -a snapshots

  if ! list_snapshots "$vm" snapshots; then
    log "ERROR: failed to list snapshots for $vm"
    return 1
  fi

  if snapshot_exists "$snapshot_name" "${snapshots[@]}"; then
    log "Snapshot $snapshot_name already exists for $vm; pruning old snapshots only"
    prune_old_snapshots "$vm"
    return $?
  fi

  if ! create_snapshot "$vm" "$snapshot_name"; then
    log "ERROR: failed to create snapshot $snapshot_name for $vm"
    return 1
  fi

  if ! list_snapshots "$vm" snapshots; then
    log "ERROR: failed to verify snapshots for $vm"
    return 1
  fi

  if ! snapshot_exists "$snapshot_name" "${snapshots[@]}"; then
    log "ERROR: created snapshot $snapshot_name for $vm was not found in snapshot-list output"
    return 1
  fi

  prune_old_snapshots "$vm"
}

snapshot_name_for_run() {
  local timestamp

  if ! timestamp=$("$DATE_BIN" -u '+%Y_%m_%d_%H%M%SZ'); then
    die "failed to generate snapshot timestamp"
  fi

  printf '%s%s\n' "$SNAPSHOT_PREFIX" "$timestamp"
}

main() {
  local snapshot_name
  local -a all_vms
  local vm
  local failures=0

  validate_config
  take_lock

  if ! list_all_vms all_vms; then
    die "failed to list VMs"
  fi

  snapshot_name=$(snapshot_name_for_run)

  for vm in "${VM_BACKUP_WHITELIST[@]}"; do
    if ! array_contains "$vm" "${all_vms[@]}"; then
      log "Skipping $vm: VM not found"
      continue
    fi

    if ! backup_vm "$vm" "$snapshot_name"; then
      failures=$((failures + 1))
    fi
  done

  if ((failures > 0)); then
    die "$failures VM snapshot operation(s) failed"
  fi
}

main "$@"
