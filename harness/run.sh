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
  echo "usage: harness/run.sh [--keep] [--images DIR] SCENARIO..." >&2
  exit 2
}

HARNESS_KEEP=0
HARNESS_BUNDLE_DIR=""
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
INTERRUPTED=0
INTERRUPT_RC=0
SIGNAL_COUNT=0

# shellcheck disable=SC2329 # invoked by EXIT trap
run_sh_exit() {
  local st=$?
  set +e
  trap '' INT TERM
  trap - EXIT
  if [[ "$BUILD_ARMED" -eq 1 && "$HARNESS_KEEP" -eq 0 ]]; then
    runner_image_cleanup "$BUILD_TOKEN" || st=1
  fi
  rm -rf -- "$BUILD_TMP"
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
IMAGE_ID="$(runner_image "$HARNESS_BUNDLE_DIR" "$BUILD_TOKEN")"

overall=0
for scenario in "${SCENARIOS[@]}"; do
  if [[ "$INTERRUPTED" -ne 0 ]]; then
    break
  fi

  (
    run_one "$IMAGE_ID" "$scenario"
  ) &
  CURRENT_CHILD=$!

  rc=0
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
        printf 'harness: child %s did not finish cleanup within %ss; terminating\n' \
          "$CURRENT_CHILD" "$HARNESS_CHILD_CLEANUP_TIMEOUT" >&2
        kill -KILL "$CURRENT_CHILD" 2>/dev/null || true
        wait "$CURRENT_CHILD" 2>/dev/null || true
        INTERRUPT_RC=1
        break
      fi
      sleep 0.1
    fi
  done
  CURRENT_CHILD=""

  # Stop the loop only on the parent's recorded interruption, not on a child exit >= 128 (F6).
  if [[ "$INTERRUPTED" -ne 0 ]]; then
    exit "$INTERRUPT_RC"
  fi

  if [[ "$rc" -eq 0 ]]; then
    printf 'PASS %s\n' "$scenario"
  else
    printf 'FAIL %s (exit %d)\n' "$scenario" "$rc"
    overall=1
  fi
done

exit "$overall"
