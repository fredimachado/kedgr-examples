#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

# shellcheck source=./lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=./outer.sh
source "$HARNESS_DIR/outer.sh"

usage() {
  echo "usage: harness/run.sh [--keep] [--images DIR] [--save DIR] SCENARIO..." >&2
  exit 2
}

HARNESS_KEEP=0
HARNESS_BUNDLE_DIR=""
HARNESS_SAVE_DIR=""
HARNESS_SAVE=0
SCENARIOS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep)
      HARNESS_KEEP=1
      shift
      ;;
    --images)
      [[ $# -ge 2 ]] || usage
      HARNESS_BUNDLE_DIR="$2"
      shift 2
      ;;
    --save)
      [[ $# -ge 2 ]] || usage
      HARNESS_SAVE_DIR="$2"
      HARNESS_SAVE=1
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        SCENARIOS+=("$1")
        shift
      done
      ;;
    -*)
      echo "harness: unknown option: $1" >&2
      usage
      ;;
    *)
      SCENARIOS+=("$1")
      shift
      ;;
  esac
done

[[ "${#SCENARIOS[@]}" -gt 0 ]] || usage

if [[ "$HARNESS_SAVE" -eq 1 ]]; then
  if [[ -n "$HARNESS_BUNDLE_DIR" ]]; then
    echo "harness: --save and --images are mutually exclusive" >&2
    exit 2
  fi
  if [[ "$HARNESS_KEEP" -eq 1 ]]; then
    echo "harness: --save and --keep are mutually exclusive" >&2
    exit 2
  fi
  if [[ -e "$HARNESS_SAVE_DIR" && ! -d "$HARNESS_SAVE_DIR" ]]; then
    die "save path exists and is not a directory: $HARNESS_SAVE_DIR"
  fi
  if [[ -d "$HARNESS_SAVE_DIR" ]]; then
    save_entries=""
    if ! save_entries="$(ls -A -- "$HARNESS_SAVE_DIR" 2>&1)"; then
      die "cannot inspect save directory '$HARNESS_SAVE_DIR': $save_entries"
    fi
    if [[ -n "$save_entries" ]]; then
      die "save directory must be empty or new: $HARNESS_SAVE_DIR"
    fi
  fi
  for s in "${SCENARIOS[@]}"; do
    if [[ "$s" == *.lib || "$s" == *.lib.sh || "$s" == */* || "$s" == *".."* ]]; then
      die "save mode rejects library or invalid scenario name: $s"
    fi
    if [[ -n "${HARNESS_SCENARIOS_DIR:-}" && -f "$HARNESS_SCENARIOS_DIR/$s.sh" ]]; then
      continue
    elif [[ -f "$HARNESS_DIR/scenarios/$s.sh" ]]; then
      if [[ "$s" != "noop" && ! -f "$HARNESS_DIR/scenarios/$s.images" ]]; then
        die "save mode requires images file for example scenario '$s'"
      fi
    else
      die "unknown scenario: $s"
    fi
  done
  mkdir -p -- "$HARNESS_SAVE_DIR"
  HARNESS_SAVE_DIR="$(cd "$HARNESS_SAVE_DIR" && pwd)"
fi

if [[ -n "${HARNESS_RUN_ID:-}" ]]; then
  validate_run_id "$HARNESS_RUN_ID" || exit 2
  if [[ "${#SCENARIOS[@]}" -gt 1 ]]; then
    echo "harness: HARNESS_RUN_ID cannot be used with more than one scenario" >&2
    exit 2
  fi
fi

if [[ -n "$HARNESS_BUNDLE_DIR" ]]; then
  [[ -d "$HARNESS_BUNDLE_DIR" ]] || die "bundle directory not found: $HARNESS_BUNDLE_DIR"
  HARNESS_BUNDLE_DIR="$(cd "$HARNESS_BUNDLE_DIR" && pwd)"
fi

BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/kx-build.XXXXXX")"
BUILD_TOKEN="$(rand_hex 16)"
BUILD_ARMED=0
IMAGE_ID=""
CURRENT_CHILD=""
ACTIVE_RUN_ID=""
ACTIVE_TOKEN=""
ACTIVE_RUN_DIR=""
INTERRUPTED=0
INTERRUPT_RC=0
SIGNAL_COUNT=0

# shellcheck disable=SC2329 # invoked by EXIT trap
run_sh_exit() {
  local st=$?
  set +e
  trap '' INT TERM
  trap - EXIT
  if [[ -n "${ACTIVE_RUN_DIR:-}" ]]; then
    local need_logs=0
    [[ "$st" -ne 0 || "$INTERRUPTED" -ne 0 ]] && need_logs=1
    if ! run_cleanup_run "$ACTIVE_RUN_ID" "$ACTIVE_TOKEN" "$ACTIVE_RUN_DIR" "$need_logs" 0 1; then
      [[ "$INTERRUPTED" -eq 0 ]] && st=1
    fi
    if [[ "$HARNESS_KEEP" -eq 0 && -d "$ACTIVE_RUN_DIR" ]]; then
      rm -rf -- "$ACTIVE_RUN_DIR"
    fi
    ACTIVE_RUN_ID=""
    ACTIVE_TOKEN=""
    ACTIVE_RUN_DIR=""
  fi
  if [[ "$BUILD_ARMED" -eq 1 && "$HARNESS_KEEP" -eq 0 ]]; then
    if ! runner_image_cleanup "$BUILD_TOKEN"; then
      [[ "$INTERRUPTED" -eq 0 ]] && st=1
    fi
  fi
  rm -rf -- "$BUILD_TMP"
  if [[ "$INTERRUPTED" -ne 0 && "$INTERRUPT_RC" -ne 0 ]]; then
    exit "$INTERRUPT_RC"
  fi
  exit "$st"
}
trap run_sh_exit EXIT

# shellcheck disable=SC2329 # invoked by INT/TERM traps
on_signal() {
  local code="$1"
  SIGNAL_COUNT=$((SIGNAL_COUNT + 1))
  if [[ "$SIGNAL_COUNT" -eq 1 ]]; then
    INTERRUPTED=1
    INTERRUPT_RC="$code"
    if [[ -n "$CURRENT_CHILD" ]]; then
      kill -TERM "$CURRENT_CHILD" 2>/dev/null || true
    fi
  else
    printf 'harness: received signal #%d while waiting for child %s cleanup\n' \
      "$SIGNAL_COUNT" "${CURRENT_CHILD:-none}" >&2
  fi
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

outer_env "$BUILD_TMP"
BUILD_ARMED=1
(
  if [[ "$HARNESS_SAVE" -eq 1 ]]; then
    runner_build_and_export "$HARNESS_SAVE_DIR"
    runner_image "$HARNESS_SAVE_DIR" "$BUILD_TOKEN" > "$BUILD_TMP/image_id"
  else
    runner_image "$HARNESS_BUNDLE_DIR" "$BUILD_TOKEN" > "$BUILD_TMP/image_id"
  fi
) &
CURRENT_CHILD=$!
if [[ "$INTERRUPTED" -ne 0 ]]; then
  kill -TERM "$CURRENT_CHILD" 2>/dev/null || true
fi
build_rc=0
build_deadline=0
while true; do
  if [[ "$INTERRUPTED" -eq 0 ]]; then
    set +e
    wait "$CURRENT_CHILD"
    build_rc=$?
    set -e
    if ! kill -0 "$CURRENT_CHILD" 2>/dev/null; then
      break
    fi
    build_deadline=$((SECONDS + HARNESS_CHILD_CLEANUP_TIMEOUT))
  else
    if [[ "$build_deadline" -eq 0 ]]; then
      build_deadline=$((SECONDS + HARNESS_CHILD_CLEANUP_TIMEOUT))
    fi
    if ! kill -0 "$CURRENT_CHILD" 2>/dev/null; then
      set +e
      wait "$CURRENT_CHILD"
      build_rc=$?
      set -e
      break
    fi
    if (( SECONDS >= build_deadline )); then
      kill -KILL "$CURRENT_CHILD" 2>/dev/null || true
      wait "$CURRENT_CHILD" 2>/dev/null || true
      break
    fi
    sleep 0.1
  fi
done
CURRENT_CHILD=""
if [[ "$INTERRUPTED" -ne 0 ]]; then
  exit "$INTERRUPT_RC"
fi
if [[ "$build_rc" -ne 0 ]] || [[ ! -s "$BUILD_TMP/image_id" ]]; then
  exit "${build_rc:-1}"
fi
IMAGE_ID="$(cat "$BUILD_TMP/image_id")"

overall=0
if [[ "$HARNESS_SAVE" -eq 1 ]]; then
  if [[ -n "${HARNESS_RUN_ID:-}" ]]; then
    SCEN_RUN_ID="$HARNESS_RUN_ID"
  else
    SCEN_RUN_ID="kx-$(rand_hex 4)"
  fi
  SCEN_TOKEN="$(rand_hex 16)"
  SCEN_RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kx-run.XXXXXX")"
  chmod 700 "$SCEN_RUN_DIR"
  mkdir -p "$SCEN_RUN_DIR/logs"
  ACTIVE_RUN_ID="$SCEN_RUN_ID"
  ACTIVE_TOKEN="$SCEN_TOKEN"
  ACTIVE_RUN_DIR="$SCEN_RUN_DIR"

  (
    HARNESS_BUNDLE_DIR="" HARNESS_SAVE=1 HARNESS_SAVE_DIR="$HARNESS_SAVE_DIR" \
      HARNESS_SAVE_OWNER="$(id -u):$(id -g)" \
      run_one "$IMAGE_ID" "${SCENARIOS[0]}" "$SCEN_RUN_ID" "$SCEN_TOKEN" "$SCEN_RUN_DIR" "${SCENARIOS[@]:1}"
  ) &
  CURRENT_CHILD=$!
  if [[ "$INTERRUPTED" -ne 0 ]]; then
    kill -TERM "$CURRENT_CHILD" 2>/dev/null || true
  fi

  rc=0
  child_killed=0
  cleanup_deadline=0
  while true; do
    if [[ "$INTERRUPTED" -eq 0 ]]; then
      set +e
      wait "$CURRENT_CHILD"
      rc=$?
      set -e
      if ! kill -0 "$CURRENT_CHILD" 2>/dev/null; then
        break
      fi
      cleanup_deadline=$((SECONDS + HARNESS_CHILD_CLEANUP_TIMEOUT))
    else
      if [[ "$cleanup_deadline" -eq 0 ]]; then
        cleanup_deadline=$((SECONDS + HARNESS_CHILD_CLEANUP_TIMEOUT))
      fi
      if ! kill -0 "$CURRENT_CHILD" 2>/dev/null; then
        set +e
        wait "$CURRENT_CHILD"
        rc=$?
        set -e
        break
      fi
      if (( SECONDS >= cleanup_deadline )); then
        printf 'harness: child %s for %s (token %s) did not finish cleanup within %ss; terminating and reconciling in parent\n' \
          "$CURRENT_CHILD" "$SCEN_RUN_ID" "$SCEN_TOKEN" "$HARNESS_CHILD_CLEANUP_TIMEOUT" >&2
        kill -KILL "$CURRENT_CHILD" 2>/dev/null || true
        wait "$CURRENT_CHILD" 2>/dev/null || true
        child_killed=1
        rc=1
        if [[ "$INTERRUPT_RC" -eq 0 ]]; then
          INTERRUPT_RC=1
        fi
        break
      fi
      sleep 0.1
    fi
  done
  CURRENT_CHILD=""

  need_logs=0
  if [[ "$rc" -ne 0 || "$INTERRUPTED" -ne 0 || "$child_killed" -ne 0 ]]; then
    need_logs=1
  fi
  if ! run_cleanup_run "$SCEN_RUN_ID" "$SCEN_TOKEN" "$SCEN_RUN_DIR" "$need_logs" 0 1; then
    [[ "$rc" -eq 0 ]] && rc=1
  fi
  if [[ -d "$SCEN_RUN_DIR" ]]; then
    rm -rf -- "$SCEN_RUN_DIR"
  fi
  ACTIVE_RUN_ID=""
  ACTIVE_TOKEN=""
  ACTIVE_RUN_DIR=""

  if [[ "$INTERRUPTED" -ne 0 || "$child_killed" -ne 0 ]]; then
    printf 'harness: interrupted save run %s (token %s)\n' "$SCEN_RUN_ID" "$SCEN_TOKEN" >&2
    exit "${INTERRUPT_RC:-1}"
  fi
  if [[ "$rc" -eq 0 ]]; then
    printf 'PASS save\n'
  else
    printf 'FAIL save (exit %d)\n' "$rc"
    overall=1
  fi
  exit "$overall"
fi

for scenario in "${SCENARIOS[@]}"; do
  if [[ "$INTERRUPTED" -ne 0 ]]; then
    break
  fi

  if [[ -n "${HARNESS_RUN_ID:-}" ]]; then
    SCEN_RUN_ID="$HARNESS_RUN_ID"
  else
    SCEN_RUN_ID="kx-$(rand_hex 4)"
  fi
  SCEN_TOKEN="$(rand_hex 16)"
  SCEN_RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kx-run.XXXXXX")"
  chmod 700 "$SCEN_RUN_DIR"
  mkdir -p "$SCEN_RUN_DIR/logs"
  ACTIVE_RUN_ID="$SCEN_RUN_ID"
  ACTIVE_TOKEN="$SCEN_TOKEN"
  ACTIVE_RUN_DIR="$SCEN_RUN_DIR"

  (
    run_one "$IMAGE_ID" "$scenario" "$SCEN_RUN_ID" "$SCEN_TOKEN" "$SCEN_RUN_DIR"
  ) &
  CURRENT_CHILD=$!
  if [[ "$INTERRUPTED" -ne 0 ]]; then
    kill -TERM "$CURRENT_CHILD" 2>/dev/null || true
  fi

  rc=0
  child_killed=0
  cleanup_deadline=0
  # Wait until the child exits; once interrupted, bound the wait by
  # HARNESS_CHILD_CLEANUP_TIMEOUT and never ignore repeated signals (F5).
  while true; do
    if [[ "$INTERRUPTED" -eq 0 ]]; then
      set +e
      wait "$CURRENT_CHILD"
      rc=$?
      set -e
      if ! kill -0 "$CURRENT_CHILD" 2>/dev/null; then
        break
      fi
      cleanup_deadline=$((SECONDS + HARNESS_CHILD_CLEANUP_TIMEOUT))
    else
      if [[ "$cleanup_deadline" -eq 0 ]]; then
        cleanup_deadline=$((SECONDS + HARNESS_CHILD_CLEANUP_TIMEOUT))
      fi
      if ! kill -0 "$CURRENT_CHILD" 2>/dev/null; then
        set +e
        wait "$CURRENT_CHILD"
        rc=$?
        set -e
        break
      fi
      if (( SECONDS >= cleanup_deadline )); then
        printf 'harness: child %s for %s (token %s) did not finish cleanup within %ss; terminating and reconciling in parent\n' \
          "$CURRENT_CHILD" "$SCEN_RUN_ID" "$SCEN_TOKEN" "$HARNESS_CHILD_CLEANUP_TIMEOUT" >&2
        kill -KILL "$CURRENT_CHILD" 2>/dev/null || true
        wait "$CURRENT_CHILD" 2>/dev/null || true
        child_killed=1
        rc=1
        if [[ "$INTERRUPT_RC" -eq 0 ]]; then
          INTERRUPT_RC=1
        fi
        break
      fi
      sleep 0.1
    fi
  done
  CURRENT_CHILD=""

  # Parent always reconciles container/volume cleanup after the child ends
  # (exit, signal, or SIGKILL), idempotently if the child already finished it.
  need_logs=0
  if [[ "$rc" -ne 0 || "$INTERRUPTED" -ne 0 || "$child_killed" -ne 0 ]]; then
    need_logs=1
  fi
  if ! run_cleanup_run "$SCEN_RUN_ID" "$SCEN_TOKEN" "$SCEN_RUN_DIR" "$need_logs" 0 1; then
    [[ "$rc" -eq 0 ]] && rc=1
  fi
  if [[ "$HARNESS_KEEP" -eq 0 && -d "$SCEN_RUN_DIR" ]]; then
    rm -rf -- "$SCEN_RUN_DIR"
  fi
  ACTIVE_RUN_ID=""
  ACTIVE_TOKEN=""
  ACTIVE_RUN_DIR=""

  # Stop the loop only on the parent's recorded interruption, not on a child exit >= 128 (F6).
  if [[ "$INTERRUPTED" -ne 0 || "$child_killed" -ne 0 ]]; then
    printf 'harness: interrupted run %s (token %s)\n' "$SCEN_RUN_ID" "$SCEN_TOKEN" >&2
    exit "${INTERRUPT_RC:-1}"
  fi

  if [[ "$rc" -eq 0 ]]; then
    printf 'PASS %s\n' "$scenario"
  else
    printf 'FAIL %s (exit %d)\n' "$scenario" "$rc"
    overall=1
  fi
done

if [[ "$INTERRUPTED" -ne 0 ]]; then
  exit "$INTERRUPT_RC"
fi
exit "$overall"
