#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Local acceptance check for H-h: cold offline replay of todo-dev from a saved
# bundle on an initially empty disposable daemon with external networking off.
# Invoked explicitly: bash harness/tests/cold-replay.sh <BUNDLE_DIR>
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
export REPO_ROOT
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../outer.sh
source "$HARNESS_DIR/outer.sh"
# shellcheck source=./daemon.sh
source "$TESTS_DIR/daemon.sh"

BUNDLE_SRC="${1:?usage: harness/tests/cold-replay.sh BUNDLE_DIR}"
[[ -d "$BUNDLE_SRC" ]] || die "bundle directory not found: $BUNDLE_SRC"
BUNDLE_SRC="$(cd "$BUNDLE_SRC" && pwd)"
[[ -f "$BUNDLE_SRC/runner/rootfs.tar" ]] || die "missing $BUNDLE_SRC/runner/rootfs.tar"
[[ -f "$BUNDLE_SRC/index.tsv" ]] || die "missing $BUNDLE_SRC/index.tsv"

CALLER_HOST="${DOCKER_HOST:-}"
[[ -n "$CALLER_HOST" ]] || die "DOCKER_HOST must be set"
test_daemon_supported || die "cold-replay.sh requires a Linux Docker host"

TEST_ROOT=""
test_cleanup() {
  local st=$?
  test_daemon_stop || true
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap test_cleanup EXIT

test_cold_offline_replay() {
  TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-cold-replay.XXXXXX")"
  test_env_init "$TEST_ROOT/test-client"

  export HARNESS_TEST_ROOTFS="$BUNDLE_SRC/runner/rootfs.tar"
  test_daemon_start --offline >/dev/null

  local pre_imgs
  pre_imgs="$(DOCKER_HOST="$TEST_DAEMON_HOST" complete_listing d image ls -aq)"
  expect_eq "cold_replay: offline disposable daemon starts empty" "" "$pre_imgs"

  local bundle_copy="$TEST_DAEMON_DIR/tmp/bundle"
  cp -R -- "$BUNDLE_SRC" "$bundle_copy"

  local out rc=0
  out="$(
    TMPDIR="$TEST_DAEMON_DIR/tmp" \
    DOCKER_HOST="$TEST_DAEMON_HOST" \
      bash "$HARNESS_DIR/run.sh" --images "$bundle_copy" todo-dev 2>&1
  )" || rc=$?
  printf '%s\n' "$out"

  expect_code "cold_replay: offline todo-dev exits 0" 0 "$rc" ""
  expect_contains "cold_replay: printed PASS todo-dev" "$out" "PASS todo-dev"
  expect_contains "cold_replay: POST /api/todos returned todo JSON" "$out" "POST /api/todos:"
  expect_contains "cold_replay: GET /api/todos returned stored todo" "$out" "PASS GET /api/todos: title matches sent title"

  local post_ps post_vol post_img
  post_ps="$(DOCKER_HOST="$TEST_DAEMON_HOST" complete_listing d ps -aq)"
  post_vol="$(DOCKER_HOST="$TEST_DAEMON_HOST" complete_listing d volume ls -q)"
  post_img="$(DOCKER_HOST="$TEST_DAEMON_HOST" complete_listing d image ls -aq)"
  expect_eq "cold_replay: no containers left on disposable daemon" "" "$post_ps"
  expect_eq "cold_replay: no volumes left on disposable daemon" "" "$post_vol"
  expect_eq "cold_replay: no images left on disposable daemon" "" "$post_img"
}

test_cold_offline_replay
finish
