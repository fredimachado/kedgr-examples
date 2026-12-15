#!/usr/bin/env bash
# Shared helpers for the harness (host side, inside the runner, and tests).

PASS_COUNT="${PASS_COUNT:-0}"
FAIL_COUNT="${FAIL_COUNT:-0}"

die() {
  printf 'harness: %s\n' "$*" >&2
  exit 1
}

d() {
  docker "$@"
}

# complete_listing CMD...: print stdout of CMD only when it exits 0 and writes
# nothing to stderr. A listing with a warning or error never establishes absence.
complete_listing() {
  local out errors
  errors="$(mktemp "${TMPDIR:-/tmp}/kx-listing.XXXXXX")" || return 1
  if ! out="$("$@" </dev/null 2>"$errors")" || [[ -s "$errors" ]]; then
    cat -- "$errors" >&2
    rm -f -- "$errors"
    return 1
  fi
  rm -f -- "$errors"
  printf '%s' "$out"
}

expect_code() {
  local label="$1" want="$2" got="$3" output="${4:-}"
  if [[ "$got" -eq "$want" ]]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS %s\n' "$label"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL %s: want code %s, got %s\n' "$label" "$want" "$got" >&2
    [[ -n "$output" ]] && printf '%s\n' "$output" >&2
  fi
}

expect_eq() {
  local label="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS %s\n' "$label"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL %s:\n  want: %q\n  got:  %q\n' "$label" "$want" "$got" >&2
  fi
}

expect_contains() {
  local label="$1" text="$2" want="$3"
  if [[ "$text" == *"$want"* ]]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS %s\n' "$label"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL %s: expected output to contain %q\n  got: %s\n' "$label" "$want" "$text" >&2
  fi
}

expect_not_contains() {
  local label="$1" text="$2" unwanted="$3"
  if [[ "$text" != *"$unwanted"* ]]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS %s\n' "$label"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL %s: expected output NOT to contain %q\n  got: %s\n' "$label" "$unwanted" "$text" >&2
  fi
}

# wait_until_ok SECONDS CMD...: poll CMD until it succeeds or SECONDS of elapsed
# wall-clock time pass. Returns 0 on success, 1 on timeout (never calls die).
wait_until_ok() {
  local limit="$1"
  shift
  local deadline=$((SECONDS + limit))
  while true; do
    if "$@"; then
      return 0
    fi
    if (( SECONDS >= deadline )); then
      return 1
    fi
    sleep 1
  done
}

wait_until() {
  local limit="$1" what="$2"
  shift 2
  wait_until_ok "$limit" "$@" || die "timed out waiting for $what"
}

finish() {
  printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
  [[ "$FAIL_COUNT" -eq 0 ]]
}
