#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/automatic-kvm-snapshots.sh"

declare -a TEMP_DIRS=()
tests_run=0
tests_failed=0

cleanup() {
  ((${#TEMP_DIRS[@]} == 0)) || rm -rf "${TEMP_DIRS[@]}"
}
trap cleanup EXIT

fail() {
  printf 'not ok - %s\n' "$1" >&2
  tests_failed=$((tests_failed + 1))
}

pass() {
  printf 'ok - %s\n' "$1"
}

run_test() {
  local name=$1
  shift

  tests_run=$((tests_run + 1))
  if "$@"; then
    pass "$name"
  else
    fail "$name"
  fi
}

assert_contains() {
  local needle=$1
  local file=$2

  grep -Fq -- "$needle" "$file"
}

assert_not_contains() {
  local needle=$1
  local file=$2

  ! grep -Fq -- "$needle" "$file"
}

create_fake_commands() {
  local fake_bin=$1

  cat >"$fake_bin/date" <<'FAKE_DATE'
#!/usr/bin/env bash
case "$*" in
  "-u +%Y_%m_%d_%H%M%SZ")
    printf '2026_06_29_100000Z\n'
    ;;
  "+%Y_%m_%d_%H%M%S%z")
    printf '2026_06_29_120000+0200\n'
    ;;
  *)
    printf '2026-06-29T12:00:00+0200\n'
    ;;
esac
FAKE_DATE
  chmod +x "$fake_bin/date"

  cat >"$fake_bin/virsh" <<'FAKE_VIRSH'
#!/usr/bin/env bash
set -Eeuo pipefail

state_dir=${VIRSH_STATE_DIR:?}
log_file=${VIRSH_LOG:?}
command_name=${1:?}
shift

snapshot_file() {
  printf '%s/snapshots_%s\n' "$state_dir" "$1"
}

domain_arg() {
  local domain=''
  while (($# > 0)); do
    case "$1" in
      --domain)
        domain=${2:?}
        shift 2
        ;;
      *)
        shift
        ;;
    esac
  done
  printf '%s\n' "$domain"
}

snapshot_arg() {
  local snapshot=''
  while (($# > 0)); do
    case "$1" in
      --snapshotname|--name)
        snapshot=${2:?}
        shift 2
        ;;
      *)
        shift
        ;;
    esac
  done
  printf '%s\n' "$snapshot"
}

case "$command_name" in
  list)
    [[ "${1:-}" == "--all" && "${2:-}" == "--name" ]]
    cat "$state_dir/vms"
    ;;
  snapshot-list)
    domain=$(domain_arg "$@")
    [[ -n "$domain" ]]
    file=$(snapshot_file "$domain")
    [[ ! -f "$file" ]] || cat "$file"
    ;;
  snapshot-create-as)
    domain=$(domain_arg "$@")
    snapshot=$(snapshot_arg "$@")
    [[ -n "$domain" && -n "$snapshot" ]]
    printf 'create %s %s\n' "$domain" "$snapshot" >>"$log_file"
    if [[ "${FAIL_CREATE_FOR:-}" == "$domain" ]]; then
      exit 42
    fi
    printf '%s\n' "$snapshot" >>"$(snapshot_file "$domain")"
    ;;
  snapshot-delete)
    domain=$(domain_arg "$@")
    snapshot=$(snapshot_arg "$@")
    [[ -n "$domain" && -n "$snapshot" ]]
    printf 'delete %s %s\n' "$domain" "$snapshot" >>"$log_file"
    file=$(snapshot_file "$domain")
    tmp_file="${file}.tmp"
    grep -Fxv -- "$snapshot" "$file" >"$tmp_file" || true
    mv "$tmp_file" "$file"
    ;;
  *)
    printf 'unexpected virsh command: %s\n' "$command_name" >&2
    exit 99
    ;;
esac
FAKE_VIRSH
  chmod +x "$fake_bin/virsh"
}

setup_fake_libvirt() {
  TEST_DIR=$(mktemp -d)
  TEMP_DIRS+=("$TEST_DIR")
  FAKE_BIN="$TEST_DIR/bin"
  STATE_DIR="$TEST_DIR/state"
  VIRSH_LOG_FILE="$TEST_DIR/virsh.log"
  OUTPUT_FILE="$TEST_DIR/output.log"
  mkdir -p "$FAKE_BIN" "$STATE_DIR"
  : >"$VIRSH_LOG_FILE"
  create_fake_commands "$FAKE_BIN"
}

run_snapshot_script() {
  PATH="$FAKE_BIN:$PATH" \
    VIRSH_BIN="$FAKE_BIN/virsh" \
    VIRSH_STATE_DIR="$STATE_DIR" \
    VIRSH_LOG="$VIRSH_LOG_FILE" \
    DATE_BIN="$FAKE_BIN/date" \
    LOCK_FILE="$TEST_DIR/automatic-kvm-snapshots.lock" \
    "$SCRIPT" >"$OUTPUT_FILE" 2>&1
}

test_shell_hygiene() {
  [[ "$(head -n 1 "$SCRIPT")" == '#!/usr/bin/env bash' ]] || return 1
  [[ -x "$SCRIPT" ]] || return 1
  command -v shellcheck >/dev/null 2>&1 || return 0
  shellcheck "$SCRIPT"
}

test_creates_snapshot_before_pruning_old_snapshots() {
  setup_fake_libvirt

  printf '%s\n' AlmaLinux-VM1 AlmaLinux-VM2 Unlisted-VM >"$STATE_DIR/vms"
  printf '%s\n' \
    cronjob_2026_06_26 \
    cronjob_2026_06_27 \
    cronjob_2026_06_28 >"$STATE_DIR/snapshots_AlmaLinux-VM1"
  : >"$STATE_DIR/snapshots_AlmaLinux-VM2"

  run_snapshot_script

  mapfile -t operations <"$VIRSH_LOG_FILE"
  [[ "${#operations[@]}" -ge 2 ]] || return 1
  [[ "${operations[0]}" == "create AlmaLinux-VM1 cronjob_2026_06_29_100000Z" ]] || return 1
  [[ "${operations[1]}" == "delete AlmaLinux-VM1 cronjob_2026_06_26" ]] || return 1
  assert_contains 'cronjob_2026_06_29_100000Z' "$STATE_DIR/snapshots_AlmaLinux-VM1" || return 1
  [[ "$(wc -l <"$STATE_DIR/snapshots_AlmaLinux-VM1")" -eq 3 ]] || return 1
  assert_not_contains 'Unlisted-VM' "$VIRSH_LOG_FILE"
}

test_reports_failure_but_continues_with_other_vms() {
  setup_fake_libvirt

  printf '%s\n' AlmaLinux-VM1 AlmaLinux-VM2 >"$STATE_DIR/vms"
  : >"$STATE_DIR/snapshots_AlmaLinux-VM1"
  : >"$STATE_DIR/snapshots_AlmaLinux-VM2"

  if FAIL_CREATE_FOR=AlmaLinux-VM1 run_snapshot_script; then
    return 1
  fi

  assert_contains 'create AlmaLinux-VM1 cronjob_2026_06_29_100000Z' "$VIRSH_LOG_FILE" || return 1
  assert_contains 'create AlmaLinux-VM2 cronjob_2026_06_29_100000Z' "$VIRSH_LOG_FILE" || return 1
  assert_contains 'failed to create snapshot cronjob_2026_06_29_100000Z for AlmaLinux-VM1' "$OUTPUT_FILE"
}

test_lock_file_is_not_truncated() {
  setup_fake_libvirt

  printf '%s\n' AlmaLinux-VM1 >"$STATE_DIR/vms"
  : >"$STATE_DIR/snapshots_AlmaLinux-VM1"
  printf 'existing lock metadata\n' >"$TEST_DIR/automatic-kvm-snapshots.lock"

  run_snapshot_script

  assert_contains 'existing lock metadata' "$TEST_DIR/automatic-kvm-snapshots.lock"
}

run_test "shell hygiene" test_shell_hygiene
run_test "creates snapshots before pruning old snapshots" test_creates_snapshot_before_pruning_old_snapshots
run_test "reports failures but continues with other VMs" test_reports_failure_but_continues_with_other_vms
run_test "lock file is not truncated" test_lock_file_is_not_truncated

printf '\n%d tests, %d failures\n' "$tests_run" "$tests_failed"
[[ "$tests_failed" -eq 0 ]]
