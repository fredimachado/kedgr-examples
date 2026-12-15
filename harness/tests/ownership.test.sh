#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
export REPO_ROOT
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

for req in lib.sh outer.sh inner.sh run.sh servers.sh; do
  if [[ ! -f "$HARNESS_DIR/$req" ]]; then
    echo "FAIL: missing required file $HARNESS_DIR/$req" >&2
    exit 1
  fi
done

# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../outer.sh
source "$HARNESS_DIR/outer.sh"
# shellcheck source=./daemon.sh
source "$TESTS_DIR/daemon.sh"

CALLER_HOST="${DOCKER_HOST:-}"
CALLER_FAILED_LOGS_DIR="${HARNESS_FAILED_LOGS_DIR:-}"
REAL_DOCKER="$(command -v docker)"
REAL_MKDIR="$(command -v mkdir)"
REAL_CP="$(command -v cp)"

TEST_ROOT=""
BUNDLE_DIR=""
SCENARIOS_TMP=""
EXPECTED_FAIL_LOGS_DIR=""

wait_for_file() {
  local path="$1" pid="$2" limit="${3:-60}"
  local deadline=$((SECONDS + limit))
  while (( SECONDS < deadline )); do
    if [[ -f "$path" ]]; then
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    sleep 0.1
  done
  return 1
}

test_cleanup() {
  local st=$?
  test_daemon_stop || true
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap test_cleanup EXIT

import_tiny_image() {
  local tag="$1" label="$2"
  local d="$TEST_ROOT/import-$RANDOM"
  mkdir -p "$d"
  printf '%s\n' "$label" > "$d/marker.txt"
  tar -C "$d" -cf - marker.txt | docker import - "$tag" >/dev/null
  rm -rf -- "$d"
  docker image inspect --format '{{.Id}}' "$tag"
}

prepare_rootfs_bundle() {
  local out="$1"
  mkdir -p "$out/runner"
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
    cp -- "$HARNESS_TEST_ROOTFS" "$out/runner/rootfs.tar"
    (cd "$out/runner" && sha256sum rootfs.tar | sed 's/ \*/  /' > rootfs.sha256)
  else
    (
      DOCKER_HOST="$CALLER_HOST" outer_env "$TEST_ROOT/export-env"
      DOCKER_HOST="$CALLER_HOST" runner_build_and_export "$out"
    )
  fi
}

is_full_cid() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

# ============================================================================
# Group 1: Tests that need no Docker daemon (run on Linux and Windows)
# ============================================================================

test_run_sh_refuses_an_empty_docker_host() {
  local shim="$TEST_ROOT/shim-empty-host" log="$TEST_ROOT/empty-host.log"
  mkdir -p "$shim"
  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"
  : > "$log"

  local out rc=0
  out="$(env -u DOCKER_HOST PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" noop 2>&1)" || rc=$?
  expect_code "run_sh_refuses_an_empty_docker_host: non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "run_sh_refuses_an_empty_docker_host: names DOCKER_HOST" "$out" "DOCKER_HOST"
  expect_eq "run_sh_refuses_an_empty_docker_host: no docker calls" "" "$(cat "$log")"
}

test_a_forced_run_id_with_two_scenarios_is_refused() {
  local shim="$TEST_ROOT/shim-forced-id" log="$TEST_ROOT/forced-id.log"
  mkdir -p "$shim"
  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"
  : > "$log"

  local out rc=0
  out="$(HARNESS_RUN_ID=kx-11223344 PATH="$shim:$PATH" DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" noop noop 2>&1)" || rc=$?
  expect_code "a_forced_run_id_with_two_scenarios_is_refused: exit 2" 2 "$rc" "$out"
  expect_eq "a_forced_run_id_with_two_scenarios_is_refused: no docker calls" "" "$(cat "$log")"
}

test_ssh_wrapper_uses_only_the_run_config() {
  local fake_home="$TEST_ROOT/ssh-home"
  mkdir -p "$fake_home"
  local out
  out="$(
    HOME="$fake_home" HARNESS_HOME="$fake_home" bash -eu -c '
      source "$1"
      ssh_home_init
      ssh_config_add "web1" "172.26.0.10"
      printf "WHICH=%s\n" "$(command -v ssh)"
      ssh -G web1 | grep -E "^(identityfile|userknownhostsfile|identitiesonly) "
    ' -- "$HARNESS_DIR/servers.sh"
  )"
  expect_contains "ssh_wrapper: command -v ssh is wrapper" "$out" "WHICH=$fake_home/bin/ssh"
  expect_contains "ssh_wrapper: identityfile" "$out" "identityfile $fake_home/.ssh/id_ed25519"
  expect_contains "ssh_wrapper: userknownhostsfile" "$out" "userknownhostsfile $fake_home/.ssh/known_hosts"
  expect_contains "ssh_wrapper: identitiesonly yes" "$out" "identitiesonly yes"
}

# F15 (round 3): Readiness probes and diagnostic commands in servers.sh get
# per-call timeouts so a probe that never returns still fails within its limit.
test_f15_server_readiness_probe_timeout_bounds_stalled_probe() {
  local shim_a="$TEST_ROOT/shim-f15-info"
  mkdir -p "$shim_a"
  cat > "$shim_a/docker" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "exec" && "${3:-}" == "docker" && "${4:-}" == "info" ]]; then
  sleep 60
  exit 1
fi
exit 0
EOF
  chmod +x "$shim_a/docker"

  local t0 elapsed out_a rc_a=0
  t0=$SECONDS
  # shellcheck disable=SC2016 # $1 is expanded by inner bash -c
  out_a="$(
    timeout -k 2 15 env PATH="$shim_a:$PATH" SERVERS_PROBE_TIMEOUT=1 bash -eu -c '
      source "$1/lib.sh"
      source "$1/servers.sh"
      _server_wait "srv1" 2 "dockerd on srv1" docker exec srv1 docker info
    ' -- "$HARNESS_DIR" 2>&1
  )" || rc_a=$?
  elapsed=$((SECONDS - t0))
  expect_code "f15_stalled_docker_info: exits 1 (not external timeout)" 1 "$rc_a" "$out_a"
  expect_code "f15_stalled_docker_info: finished within limit" 1 "$((elapsed < 12 ? 1 : 0))" "elapsed=${elapsed}s"
  expect_contains "f15_stalled_docker_info: reports readiness timeout" "$out_a" "timed out waiting for dockerd on srv1"

  # Also test _server_systemd_ready + stalled _server_capture_diag commands
  local shim_b="$TEST_ROOT/shim-f15-all"
  mkdir -p "$shim_b"
  cat > "$shim_b/docker" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "exec" ]]; then
  sleep 60
  exit 1
fi
exit 0
EOF
  chmod +x "$shim_b/docker"

  local out_b rc_b=0
  t0=$SECONDS
  # shellcheck disable=SC2016 # $1 is expanded by inner bash -c
  out_b="$(
    timeout -k 2 20 env PATH="$shim_b:$PATH" SERVERS_PROBE_TIMEOUT=1 bash -eu -c '
      source "$1/lib.sh"
      source "$1/servers.sh"
      _server_wait "srv1" 2 "systemd on srv1" _server_systemd_ready "srv1"
    ' -- "$HARNESS_DIR" 2>&1
  )" || rc_b=$?
  elapsed=$((SECONDS - t0))
  expect_code "f15_stalled_systemd_and_diag: exits 1 (not external timeout)" 1 "$rc_b" "$out_b"
  expect_code "f15_stalled_systemd_and_diag: finished within limit" 1 "$((elapsed < 16 ? 1 : 0))" "elapsed=${elapsed}s"
  expect_contains "f15_stalled_systemd_and_diag: reports readiness timeout" "$out_b" "timed out waiting for systemd on srv1"
}

# ============================================================================
# Group 2: Tests on the disposable daemon (Linux only; skipped on Docker Desktop)
# ============================================================================

# F1: Unsafe HARNESS_RUN_ID rejected before any docker call; foreign cid/config untouched.
test_rejects_unsafe_harness_run_id() {
  local img victim_cid
  img="$(import_tiny_image "h1test-f1-victim:1" "f1-victim")"
  victim_cid="$(docker create --name kx-f1victim "$img" /bin/true)"

  local base="$TEST_DAEMON_DIR/tmp/f1-base"
  local foreign="$base/foreign"
  mkdir -p "$foreign/docker-config"
  printf '%s' "$victim_cid" > "$foreign/cid"
  printf '{"currentContext":"foreign-sentinel"}\n' > "$foreign/docker-config/config.json"
  local cfg_sha
  cfg_sha="$(sha256sum "$foreign/docker-config/config.json" | awk '{print $1}')"

  local shim="$TEST_DAEMON_DIR/tmp/shim-f1" log="$TEST_DAEMON_DIR/tmp/f1.log"
  mkdir -p "$shim"
  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"
  : > "$log"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  local bad
  for bad in "../foreign" "kx-a/b" "notkx-1234" "kx-.." "kx-bad space"; do
    local out rc=0
    out="$(TMPDIR="$base" HARNESS_RUN_ID="$bad" PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?
    expect_code "f1_unsafe_run_id ($bad): exit 2" 2 "$rc" "$out"
  done

  expect_eq "f1_unsafe_run_id: zero docker calls" "" "$(cat "$log")"
  expect_eq "f1_unsafe_run_id: foreign container still exists" "$victim_cid" "$(complete_listing docker ps -aq --no-trunc --filter "id=$victim_cid")"
  expect_eq "f1_unsafe_run_id: foreign cid untouched" "$victim_cid" "$(cat "$foreign/cid")"
  expect_eq "f1_unsafe_run_id: foreign config untouched" "$cfg_sha" "$(sha256sum "$foreign/docker-config/config.json" | awk '{print $1}')"

  docker rm --force --volumes "$victim_cid" >/dev/null 2>&1 || true
  docker rmi "$img" >/dev/null 2>&1 || true
}

# F2: Test process establishes private Docker env, ignores DOCKER_CONTEXT, verifies daemon ID.
test_f2_private_test_env_ignores_context() {
  local sent_home="$TEST_DAEMON_DIR/tmp/f2-sentinel-home"
  local marker="$TEST_DAEMON_DIR/tmp/f2-cred-called"
  local shim="$TEST_DAEMON_DIR/tmp/shim-f2"
  mkdir -p "$sent_home/.docker" "$shim"
  rm -f "$marker"

  cat > "$sent_home/.docker/config.json" <<'EOF'
{
  "credsStore": "f2sentinel",
  "currentContext": "h1test-nonexistent-remote"
}
EOF
  local sha_before
  sha_before="$(sha256sum "$sent_home/.docker/config.json" | awk '{print $1}')"

  cat > "$shim/docker-credential-f2sentinel" <<EOF
#!/bin/sh
echo called > "$marker"
exit 1
EOF
  chmod +x "$shim/docker-credential-f2sentinel"

  local out rc=0
  out="$(
    HOME="$sent_home" \
    DOCKER_CONTEXT="h1test-nonexistent-remote" \
    BUILDX_CONFIG="$sent_home/buildx-sentinel" \
    BUILDX_BUILDER="remote-sentinel-builder" \
    DOCKER_HOST="$DOCKER_HOST" \
    PATH="$shim:$PATH" \
    bash -eu -c '
      source "$1"
      source "$2"
      source "$3"
      declare -F test_env_init >/dev/null || { echo "missing test_env_init" >&2; exit 1; }
      tdir="$(mktemp -d "$4/f2-priv.XXXXXX")"
      trap "rm -rf -- \"$tdir\"" EXIT
      test_env_init "$tdir"
      printf "CTX=%s\n" "${DOCKER_CONTEXT:-}"
      printf "BXCFG=%s\n" "${BUILDX_CONFIG:-}"
      printf "BXBLD=%s\n" "${BUILDX_BUILDER:-}"
      printf "CFG=%s\n" "${DOCKER_CONFIG:-}"
      printf "ID=%s\n" "$(docker info --format "{{.ID}}")"
    ' -- "$HARNESS_DIR/lib.sh" "$HARNESS_DIR/outer.sh" "$TESTS_DIR/daemon.sh" "$TEST_DAEMON_DIR/tmp" 2>&1
  )" || rc=$?

  expect_code "f2_private_test_env: exits 0 under exported DOCKER_CONTEXT" 0 "$rc" "$out"
  expect_contains "f2_private_test_env: DOCKER_CONTEXT unset" "$out" "CTX="
  expect_contains "f2_private_test_env: BUILDX_CONFIG unset" "$out" "BXCFG="
  expect_contains "f2_private_test_env: BUILDX_BUILDER unset" "$out" "BXBLD="
  expect_not_contains "f2_private_test_env: not using sentinel config" "$out" "$sent_home/.docker"
  expect_not_contains "f2_private_test_env: not using sentinel buildx config" "$out" "$sent_home/buildx-sentinel"
  expect_not_contains "f2_private_test_env: not using sentinel buildx builder" "$out" "remote-sentinel-builder"
  expect_contains "f2_private_test_env: talks to disposable daemon ID" "$out" "ID=${TEST_DAEMON_ID:-__MISSING__}"
  expect_code "f2_private_test_env: sentinel cred helper not called" 0 "$([[ -f "$marker" ]] && echo 1 || echo 0)" "$out"
  expect_eq "f2_private_test_env: sentinel config untouched" "$sha_before" "$(sha256sum "$sent_home/.docker/config.json" | awk '{print $1}')"
}

# F3: Disposable daemon arms cleanup on CID file before create and cleans up when start fails.
test_f3_disposable_daemon_cleans_up_when_start_fails() {
  local before_ps before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"

  local out rc=0
  out="$(
    DOCKER_HOST="$DOCKER_HOST" \
    HARNESS_TEST_ROOTFS="$BUNDLE_DIR/runner/rootfs.tar" \
    TEST_DAEMON_CMD="/nonexistent-binary-f3" \
    bash -eu -c '
      HARNESS_DIR="$1"
      source "$1/lib.sh"
      source "$1/outer.sh"
      source "$2"
      test_daemon_start --offline
    ' -- "$HARNESS_DIR" "$TESTS_DIR/daemon.sh" 2>&1
  )" || rc=$?

  expect_code "f3_disposable_start_fail: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  local after_ps after_vol
  after_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  after_vol="$(complete_listing docker volume ls -q | sort)"
  expect_eq "f3_disposable_start_fail: created container cleaned up" "$before_ps" "$after_ps"
  expect_eq "f3_disposable_start_fail: anonymous volume cleaned up" "$before_vol" "$after_vol"

  # Defensive cleanup if test failed RED before F3 fix so subsequent tests start clean
  if [[ "$before_ps" != "$after_ps" ]]; then
    local leaked
    while IFS= read -r leaked; do
      [[ -n "$leaked" ]] && docker rm --force --volumes "$leaked" >/dev/null 2>&1 || true
    done < <(comm -13 <(printf '%s\n' "$before_ps" | grep -v '^$') <(printf '%s\n' "$after_ps" | grep -v '^$'))
  fi
}

# F4: Cleanup removes only a directory created by this invocation; inherited vars cleared.
test_f4_cleanup_never_deletes_inherited_run_base_dir() {
  local sentinel="$TEST_DAEMON_DIR/tmp/f4-inherited-sentinel"
  mkdir -p "$sentinel"
  echo "must-survive" > "$sentinel/keep.txt"

  local img_id
  img_id="$(
    outer_env "$TEST_DAEMON_DIR/tmp/f4-env"
    if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
      runner_image "$BUNDLE_DIR"
    else
      runner_image
    fi
  )"

  local rdir="$TEST_DAEMON_DIR/tmp/f4-run"
  mkdir -p "$rdir/logs"
  local rc=0
  # Direct run_claim with inherited RUN_BASE_DIR and RUN_OWNED_DIR pointing to sentinel
  (
    export RUN_BASE_DIR="$sentinel"
    export RUN_OWNED_DIR="$sentinel"
    # Re-source outer.sh to verify inherited lifecycle variables are cleared at source/claim
    # shellcheck source=../outer.sh
    source "$HARNESS_DIR/outer.sh"
    export RUN_ID="kx-f4claim1"
    export TOKEN="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    export RUN_DIR="$rdir"
    export HARNESS_KEEP=0
    outer_env "$rdir"
    run_claim "$img_id"
  ) || rc=$?

  expect_code "f4_inherited_dir: run_claim exits 0" 0 "$rc" ""
  expect_code "f4_inherited_dir: sentinel dir still exists" 1 "$([[ -f "$sentinel/keep.txt" ]] && echo 1 || echo 0)" "$sentinel"

  # Also verify run.sh ignores inherited RUN_BASE_DIR/RUN_OWNED_DIR
  mkdir -p "$sentinel"
  echo "must-survive-2" > "$sentinel/keep.txt"
  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out2 rc2=0
  out2="$(TMPDIR="$TEST_DAEMON_DIR/tmp" RUN_BASE_DIR="$sentinel" RUN_OWNED_DIR="$sentinel" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc2=$?
  expect_code "f4_inherited_dir (run.sh): exits 0" 0 "$rc2" "$out2"
  expect_code "f4_inherited_dir (run.sh): sentinel dir still exists" 1 "$([[ -f "$sentinel/keep.txt" ]] && echo 1 || echo 0)" "$sentinel"
  docker rmi "$img_id" >/dev/null 2>&1 || true
}

# F5a: Cancellation during a controlled in-flight docker create settles create and cleans up.
test_f5_term_during_inflight_create_cleans_up() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-f5-create"
  local inflight="$TEST_DAEMON_DIR/tmp/f5-inflight"
  local release="$TEST_DAEMON_DIR/tmp/f5-release"
  mkdir -p "$shim"
  rm -f "$inflight" "$release"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "run" ]]; then
  trap '' TERM
  touch "$inflight"
  for _ in \$(seq 1 60); do
    [[ -f "$release" ]] && break
    sleep 0.1
  done
  # Simulate real docker CLI whose --cidfile fd is already open before POST /containers/create settles.
  for ((i=1; i<=\$#; i++)); do
    if [[ "\${!i}" == "--cidfile" ]]; then
      next=\$((i+1))
      mkdir -p "\$(dirname "\${!next}")"
    fi
  done
  exec "$REAL_DOCKER" "\$@"
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_ps before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop >"$TEST_DAEMON_DIR/tmp/f5a.out" 2>&1 &
  local rpid=$!

  local reached=0
  if wait_for_file "$inflight" "$rpid" 60; then
    reached=1
  fi
  expect_code "f5_inflight_create: docker run entered in-flight window" 1 "$reached" "$(cat "$TEST_DAEMON_DIR/tmp/f5a.out")"

  kill -TERM "$rpid"
  sleep 0.4
  touch "$release"

  local rc=0
  wait "$rpid" || rc=$?
  # Brief pause to detect any leaked container created by an orphaned docker run
  sleep 0.5

  local after_ps after_vol
  after_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  after_vol="$(complete_listing docker volume ls -q | sort)"
  expect_code "f5_inflight_create: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "rc=$rc"
  expect_eq "f5_inflight_create: zero leaked containers" "$before_ps" "$after_ps"
  expect_eq "f5_inflight_create: zero leaked volumes" "$before_vol" "$after_vol"

  if [[ "$before_ps" != "$after_ps" ]]; then
    local leaked
    while IFS= read -r leaked; do
      [[ -n "$leaked" ]] && docker rm --force --volumes "$leaked" >/dev/null 2>&1 || true
    done < <(comm -13 <(printf '%s\n' "$before_ps" | grep -v '^$') <(printf '%s\n' "$after_ps" | grep -v '^$'))
  fi
}

# F5b: Repeated signals during cleanup do not interrupt cleanup or cause parent to exit early.
test_f5_repeated_signals_during_cleanup_finish_cleanup() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/f5-slow.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/ready
sleep 30
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-f5-cleanup"
  local in_rm="$TEST_DAEMON_DIR/tmp/f5-in-rm"
  local rm_done="$TEST_DAEMON_DIR/tmp/f5-rm-done"
  mkdir -p "$shim"
  rm -f "$in_rm" "$rm_done"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "rm" ]]; then
  touch "$in_rm"
  sleep 1.2
  "$REAL_DOCKER" "\$@"
  rc=\$?
  touch "$rm_done"
  exit \$rc
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" f5-slow >"$TEST_DAEMON_DIR/tmp/f5b.out" 2>&1 &
  local rpid=$!

  local found_cid="" ready=0 i
  for i in $(seq 1 60); do
    found_cid="$(docker ps -q --no-trunc --filter 'label=kedgr-examples.harness.token' | head -n1)"
    if [[ -n "$found_cid" ]] && docker exec "$found_cid" test -f /logs/ready >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 0.5
  done
  expect_code "f5_cleanup_signals: reached ready" 1 "$ready" "$(cat "$TEST_DAEMON_DIR/tmp/f5b.out")"

  kill -TERM "$rpid"
  local entered_rm=0
  for i in $(seq 1 60); do
    if [[ -f "$in_rm" ]]; then
      entered_rm=1
      break
    fi
    sleep 0.1
  done
  expect_code "f5_cleanup_signals: entered cleanup rm" 1 "$entered_rm" "$(cat "$TEST_DAEMON_DIR/tmp/f5b.out")"

  # Send two more signals while cleanup is in progress
  kill -TERM "$rpid" 2>/dev/null || true
  sleep 0.2
  kill -TERM "$rpid" 2>/dev/null || true

  local rc=0
  wait "$rpid" || rc=$?

  # Immediately upon parent exit, rm_done MUST already exist and container MUST be gone
  expect_code "f5_cleanup_signals: parent waited until rm finished" 1 "$([[ -f "$rm_done" ]] && echo 1 || echo 0)" "$(cat "$TEST_DAEMON_DIR/tmp/f5b.out")"
  expect_eq "f5_cleanup_signals: container gone on parent exit" "" "$(complete_listing docker ps -aq --no-trunc --filter "id=$found_cid")"
  expect_code "f5_cleanup_signals: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "rc=$rc"
}

# F6: Scenario exiting 137 on its own does not abort the scenario loop.
test_f6_scenario_exiting_137_runs_next_scenario() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/exits-137.sh" <<'EOF'
#!/usr/bin/env bash
exit 137
EOF

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" exits-137 noop 2>&1)" || rc=$?

  expect_code "f6_exit_137: overall exit 1" 1 "$rc" "$out"
  expect_contains "f6_exit_137: reports exits-137 failed" "$out" "FAIL exits-137 (exit 137)"
  expect_contains "f6_exit_137: next scenario noop still passed" "$out" "PASS noop"
  expect_eq "f6_exit_137: no containers left" "" "$(complete_listing docker ps -aq)"
}

# F8: Failed run preserves logs in a private dir and prints path; passing run does not.
test_f8_failed_run_preserves_logs_and_prints_path() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/fail-with-log.sh" <<'EOF'
#!/usr/bin/env bash
echo "diagnostic-payload-f8" > /logs/diag.txt
exit 1
EOF

  local logs_root="$TEST_DAEMON_DIR/tmp/f8-failed-logs"
  mkdir -p "$logs_root"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  # Passing run creates no failed-logs entry
  local pass_out pass_rc=0
  pass_out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$logs_root" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || pass_rc=$?
  expect_code "f8_logs: passing run exits 0" 0 "$pass_rc" "$pass_out"
  expect_eq "f8_logs: passing run creates no failed-log dir" "" "$(ls -A "$logs_root")"

  # Failing run preserves logs in a mode-700 dir and prints its path
  local fail_out fail_rc=0
  fail_out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$logs_root" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" fail-with-log 2>&1)" || fail_rc=$?
  expect_code "f8_logs: failing run exits 1" 1 "$fail_rc" "$fail_out"
  expect_contains "f8_logs: prints saved logs path" "$fail_out" "Failed run logs saved:"

  local saved_dir
  saved_dir="$(printf '%s\n' "$fail_out" | sed -n 's/^Failed run logs saved: //p' | tail -n1)"
  expect_code "f8_logs: saved dir exists" 1 "$([[ -n "$saved_dir" && -d "$saved_dir" ]] && echo 1 || echo 0)" "$fail_out"
  if [[ -n "$saved_dir" && -d "$saved_dir" ]]; then
    local perms
    perms="$(stat -c '%a' "$saved_dir" 2>/dev/null || stat -f '%Lp' "$saved_dir")"
    expect_eq "f8_logs: saved dir is private (700)" "700" "$perms"
    expect_eq "f8_logs: scenario diag.txt preserved" "diagnostic-payload-f8" "$(cat "$saved_dir/diag.txt" 2>/dev/null || true)"
    expect_code "f8_logs: runner-dockerd.log captured" 1 "$([[ -s "$saved_dir/runner-dockerd.log" ]] && echo 1 || echo 0)" "$(ls -la "$saved_dir")"
  fi
}

# F8 (round 2): HARNESS_FAILED_LOGS_DIR pointing at an existing regular file must
# report the save failure without printing a misleading saved message, and STILL
# remove the container and its anonymous volume.
test_f8_unusable_failed_logs_dir_still_removes_container_and_volume() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/f8-unusable-fail.sh" <<'EOF'
#!/usr/bin/env bash
echo "diag-unusable" > /logs/diag.txt
exit 1
EOF

  local bad_file="$TEST_DAEMON_DIR/tmp/f8-not-a-dir"
  touch "$bad_file"

  local before_ps before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$bad_file" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" f8-unusable-fail 2>&1)" || rc=$?

  local after_ps after_vol
  after_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  after_vol="$(complete_listing docker volume ls -q | sort)"

  expect_code "f8_unusable_logs: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "f8_unusable_logs: reports failure to save logs" "$out" "failed to save logs"
  expect_not_contains "f8_unusable_logs: no misleading saved message" "$out" "Failed run logs saved:"
  expect_eq "f8_unusable_logs: container still removed" "$before_ps" "$after_ps"
  expect_eq "f8_unusable_logs: volume still removed" "$before_vol" "$after_vol"
}

# F8 (round 3): A scenario that places a FIFO or a symlink to a host sentinel
# at /logs/runner-dockerd.log (and elsewhere in /logs) must not hang cleanup,
# must not overwrite the sentinel, and must still remove container and volume.
test_f8_fifo_and_symlink_in_logs_do_not_hang_or_clobber() {
  mkdir -p "$SCENARIOS_TMP"
  local logs_root="$TEST_DAEMON_DIR/tmp/f8-r3-logs"
  mkdir -p "$logs_root"
  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  # Case A: world-writable FIFO at /logs/runner-dockerd.log and /logs/extra.fifo
  cat > "$SCENARIOS_TMP/f8-fifo-fail.sh" <<'EOF'
#!/usr/bin/env bash
mkfifo -m 666 /logs/runner-dockerd.log
mkfifo -m 666 /logs/extra.fifo
echo "fifo-regular-diag" > /logs/diag.txt
exit 1
EOF

  local before_ps before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"

  local out_fifo rc_fifo=0
  out_fifo="$(
    timeout -k 2 45 env TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$logs_root" \
      HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
      bash "$HARNESS_DIR/run.sh" "${extra[@]}" f8-fifo-fail 2>&1
  )" || rc_fifo=$?

  expect_code "f8_fifo: exits 1 without hanging" 1 "$rc_fifo" "$out_fifo"
  expect_eq "f8_fifo: container removed" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "f8_fifo: volume removed" "$before_vol" "$(complete_listing docker volume ls -q | sort)"

  local saved_fifo
  saved_fifo="$(printf '%s\n' "$out_fifo" | sed -n 's/^Failed run logs saved: //p' | tail -n1)"
  expect_code "f8_fifo: saved dir exists" 1 "$([[ -n "$saved_fifo" && -d "$saved_fifo" ]] && echo 1 || echo 0)" "$out_fifo"
  if [[ -n "$saved_fifo" && -d "$saved_fifo" ]]; then
    local perms_fifo
    perms_fifo="$(stat -c '%a' "$saved_fifo" 2>/dev/null || stat -f '%Lp' "$saved_fifo")"
    expect_eq "f8_fifo: saved dir is 700" "700" "$perms_fifo"
    expect_code "f8_fifo: runner-dockerd.log is non-empty regular file" 1 \
      "$([[ -f "$saved_fifo/runner-dockerd.log" && ! -p "$saved_fifo/runner-dockerd.log" && ! -L "$saved_fifo/runner-dockerd.log" && -s "$saved_fifo/runner-dockerd.log" ]] && echo 1 || echo 0)" \
      "$(ls -la "$saved_fifo")"
    expect_eq "f8_fifo: regular diag.txt preserved" "fifo-regular-diag" "$(cat "$saved_fifo/diag.txt" 2>/dev/null || true)"
    expect_code "f8_fifo: extra.fifo not copied" 1 "$([[ ! -e "$saved_fifo/extra.fifo" && ! -p "$saved_fifo/extra.fifo" ]] && echo 1 || echo 0)" "$(ls -la "$saved_fifo")"
  fi

  # Case B: symlink at /logs/runner-dockerd.log and /logs/link-diag -> host sentinel
  local sentinel="$TEST_DAEMON_DIR/tmp/f8-r3-sentinel.txt"
  printf 'SENTINEL-UNTOUCHED\n' > "$sentinel"
  cat > "$SCENARIOS_TMP/f8-symlink-fail.sh" <<EOF
#!/usr/bin/env bash
ln -s "$sentinel" /logs/runner-dockerd.log
ln -s "$sentinel" /logs/link-diag
echo "sym-regular-diag" > /logs/diag.txt
exit 1
EOF

  local out_sym rc_sym=0
  out_sym="$(
    timeout -k 2 45 env TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$logs_root" \
      HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
      bash "$HARNESS_DIR/run.sh" "${extra[@]}" f8-symlink-fail 2>&1
  )" || rc_sym=$?

  expect_code "f8_symlink: exits 1 without hanging" 1 "$rc_sym" "$out_sym"
  expect_eq "f8_symlink: host sentinel untouched" "SENTINEL-UNTOUCHED" "$(cat "$sentinel")"
  expect_eq "f8_symlink: container removed" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "f8_symlink: volume removed" "$before_vol" "$(complete_listing docker volume ls -q | sort)"

  local saved_sym
  saved_sym="$(printf '%s\n' "$out_sym" | sed -n 's/^Failed run logs saved: //p' | tail -n1)"
  expect_code "f8_symlink: saved dir exists" 1 "$([[ -n "$saved_sym" && -d "$saved_sym" ]] && echo 1 || echo 0)" "$out_sym"
  if [[ -n "$saved_sym" && -d "$saved_sym" ]]; then
    expect_code "f8_symlink: runner-dockerd.log is non-empty regular file" 1 \
      "$([[ -f "$saved_sym/runner-dockerd.log" && ! -L "$saved_sym/runner-dockerd.log" && -s "$saved_sym/runner-dockerd.log" ]] && echo 1 || echo 0)" \
      "$(ls -la "$saved_sym")"
    expect_eq "f8_symlink: regular diag.txt preserved" "sym-regular-diag" "$(cat "$saved_sym/diag.txt" 2>/dev/null || true)"
    expect_code "f8_symlink: symlink link-diag not copied" 1 "$([[ ! -e "$saved_sym/link-diag" && ! -L "$saved_sym/link-diag" ]] && echo 1 || echo 0)" "$(ls -la "$saved_sym")"
  fi
}

# F16 (round 3): runner_build_and_export retains its build token and removes the
# labeled runner image (--no-prune) on both successful and failed exports so
# docker images -a is identical before and after.
test_f16_export_cleans_up_runner_image_on_success_and_failure() {
  local bundle_arg=""
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && bundle_arg="$BUNDLE_DIR"

  local before_imgs before_ps
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"

  # Case A: successful export
  local exp_ok="$TEST_DAEMON_DIR/tmp/f16-exp-ok"
  local out_ok rc_ok=0
  out_ok="$(
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      outer_env "$2/f16-ok-env"
      runner_build_and_export "$3" "$4"
    ' -- "$HARNESS_DIR" "$TEST_DAEMON_DIR/tmp" "$exp_ok" "$bundle_arg" 2>&1
  )" || rc_ok=$?

  expect_code "f16_export_ok: exits 0" 0 "$rc_ok" "$out_ok"
  local chk_out chk_rc=0
  chk_out="$(cd "$exp_ok/runner" && sha256sum -c rootfs.sha256 2>&1)" || chk_rc=$?
  expect_code "f16_export_ok: checksum verifies" 0 "$chk_rc" "$chk_out"
  expect_eq "f16_export_ok: containers unchanged" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "f16_export_ok: docker images -a identical after export" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"

  # Case B: failed export (injected docker export error)
  local shim_exp="$TEST_DAEMON_DIR/tmp/shim-f16-fail"
  mkdir -p "$shim_exp"
  cat > "$shim_exp/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "export" ]]; then
  echo "injected export failure" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_exp/docker"

  local exp_fail="$TEST_DAEMON_DIR/tmp/f16-exp-fail"
  local out_fail rc_fail=0
  out_fail="$(
    PATH="$shim_exp:$PATH" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      outer_env "$2/f16-fail-env"
      runner_build_and_export "$3" "$4"
    ' -- "$HARNESS_DIR" "$TEST_DAEMON_DIR/tmp" "$exp_fail" "$bundle_arg" 2>&1
  )" || rc_fail=$?

  expect_code "f16_export_fail: exits non-zero" 1 "$((rc_fail != 0 ? 1 : 0))" "$out_fail"
  expect_contains "f16_export_fail: reports export error" "$out_fail" "injected export failure"
  expect_eq "f16_export_fail: containers unchanged" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "f16_export_fail: docker images -a identical after failed export" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

# F5 (round 2): Create client that never returns on its own is bounded by
# HARNESS_SETTLE_TIMEOUT, prints run ID + token, and exits non-zero.
test_f5_stalled_create_bounds_wait_and_reconciles() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-f5-stall"
  local inflight="$TEST_DAEMON_DIR/tmp/f5-stall-inflight"
  mkdir -p "$shim"
  rm -f "$inflight"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "run" ]]; then
  trap '' TERM
  touch "$inflight"
  sleep 60
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_ps
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out_file="$TEST_DAEMON_DIR/tmp/f5-stall.out"
  local t0 t1 elapsed
  TMPDIR="$TEST_DAEMON_DIR/tmp" \
  HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
  HARNESS_RUN_ID="kx-f5stall1" \
  HARNESS_CREATE_TIMEOUT=15 \
  HARNESS_SETTLE_TIMEOUT=2 \
  HARNESS_CHILD_CLEANUP_TIMEOUT=12 \
  PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop >"$out_file" 2>&1 &
  local rpid=$!

  local reached=0
  if wait_for_file "$inflight" "$rpid" 60; then
    reached=1
  fi
  expect_code "f5_stalled_create: entered stalled docker run" 1 "$reached" "$(cat "$out_file")"

  t0=$SECONDS
  kill -TERM "$rpid"
  local rc=0
  wait "$rpid" || rc=$?
  t1=$SECONDS
  elapsed=$((t1 - t0))

  local out
  out="$(cat "$out_file")"
  expect_code "f5_stalled_create: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_code "f5_stalled_create: finished well before 60s hang" 1 "$((elapsed < 20 ? 1 : 0))" "elapsed=${elapsed}s"
  expect_contains "f5_stalled_create: prints run ID" "$out" "kx-f5stall1"
  expect_contains "f5_stalled_create: reports unresolved ownership" "$out" "ownership unresolved"
  expect_eq "f5_stalled_create: no identifiable container left" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
}

# F13 (round 2): Two concurrent invocations (B pauses after its build until A finishes
# and cleans up) both get unique labeled images, both pass, and B's image survives until
# B's own cleanup.
test_f13_concurrent_invocations_preserve_each_others_image() {
  local shim_b="$TEST_DAEMON_DIR/tmp/shim-f13-b"
  local b_built="$TEST_DAEMON_DIR/tmp/f13-b-built"
  local b_iid_file="$TEST_DAEMON_DIR/tmp/f13-b.iid"
  local release_b="$TEST_DAEMON_DIR/tmp/f13-release-b"
  mkdir -p "$shim_b"
  rm -f "$b_built" "$b_iid_file" "$release_b"

  cat > "$shim_b/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "build" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  for ((i=1; i<=\$#; i++)); do
    if [[ "\${!i}" == "--iidfile" ]]; then
      next=\$((i+1))
      [[ -s "\${!next}" ]] && cp "\${!next}" "$b_iid_file"
    fi
  done
  touch "$b_built"
  for _ in \$(seq 1 300); do
    [[ -f "$release_b" ]] && break
    sleep 0.1
  done
  exit \$rc
fi
if [[ "\${1:-}" == "import" ]]; then
  out="\$("$REAL_DOCKER" "\$@")"
  rc=\$?
  printf '%s\n' "\$out"
  printf '%s\n' "\$out" > "$b_iid_file"
  touch "$b_built"
  for _ in \$(seq 1 300); do
    [[ -f "$release_b" ]] && break
    sleep 0.1
  done
  exit \$rc
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_b/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim_b:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop >"$TEST_DAEMON_DIR/tmp/f13-b.out" 2>&1 &
  local pb=$!

  local built=0
  if wait_for_file "$b_built" "$pb" 60; then
    built=1
  fi
  expect_code "f13_concurrent: run B finished build and paused" 1 "$built" "$(cat "$TEST_DAEMON_DIR/tmp/f13-b.out")"
  local b_iid=""
  [[ -s "$b_iid_file" ]] && b_iid="$(cat "$b_iid_file")"

  # Run A completely while B is paused after build
  local out_a rc_a=0
  out_a="$(TMPDIR="$TEST_DAEMON_DIR/tmp" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc_a=$?
  expect_code "f13_concurrent: run A exits 0" 0 "$rc_a" "$out_a"

  # B's image must still exist after A cleaned up
  local b_alive=0
  [[ -n "$b_iid" ]] && docker image inspect "$b_iid" >/dev/null 2>&1 && b_alive=1
  expect_code "f13_concurrent: B image survives A cleanup" 1 "$b_alive" "b_iid=$b_iid"

  touch "$release_b"
  local rc_b=0
  wait "$pb" || rc_b=$?
  expect_code "f13_concurrent: run B exits 0" 0 "$rc_b" "$(cat "$TEST_DAEMON_DIR/tmp/f13-b.out")"

  # After B finishes, B's image is gone
  local b_gone=0
  [[ -n "$b_iid" ]] && ! docker image inspect "$b_iid" >/dev/null 2>&1 && b_gone=1
  expect_code "f13_concurrent: B image removed by B cleanup" 1 "$b_gone" "b_iid=$b_iid"
}

# F12 (round 2): Existing tagged image and existing untagged parent layer image survive
# (--no-prune); two consecutive runs leave docker images -a identical.
test_f12_existing_images_and_two_runs_images_a() {
  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  # Part 1: Two consecutive runs leave docker images -a identical.
  local before_all
  before_all="$(complete_listing docker images -aq --no-trunc | sort)"
  local out1 rc1=0 out2 rc2=0
  out1="$(TMPDIR="$TEST_DAEMON_DIR/tmp" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc1=$?
  out2="$(TMPDIR="$TEST_DAEMON_DIR/tmp" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc2=$?
  expect_code "f12_two_runs: run 1 exits 0" 0 "$rc1" "$out1"
  expect_code "f12_two_runs: run 2 exits 0" 0 "$rc2" "$out2"
  local after_all
  after_all="$(complete_listing docker images -aq --no-trunc | sort)"
  expect_eq "f12_two_runs: docker images -a identical after two runs" "$before_all" "$after_all"

  # Part 2: An existing tagged image AND an existing untagged image survive.
  local tagged_id untagged_id
  tagged_id="$(import_tiny_image "h1test-keep-tagged:1" "keep-tagged")"
  untagged_id="$(docker import "$BUNDLE_DIR/runner/rootfs.tar")"

  local out3 rc3=0
  out3="$(TMPDIR="$TEST_DAEMON_DIR/tmp" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc3=$?
  expect_code "f12_survive: run exits 0" 0 "$rc3" "$out3"
  expect_code "f12_survive: existing tagged image survives" 0 "$(docker image inspect "$tagged_id" >/dev/null 2>&1 && echo 0 || echo 1)" "$tagged_id"
  expect_code "f12_survive: existing untagged image survives (--no-prune)" 0 "$(docker image inspect "$untagged_id" >/dev/null 2>&1 && echo 0 || echo 1)" "$untagged_id"

  docker rmi h1test-keep-tagged:1 "$untagged_id" >/dev/null 2>&1 || true
}

# F12 (round 2): Inspect or rmi failure during runner image cleanup makes run.sh exit non-zero.
test_f12_image_inspect_or_rmi_failure_fails_run() {
  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  # Case A: docker image inspect fails
  local shim_insp="$TEST_DAEMON_DIR/tmp/shim-f12-insp"
  local built_a="$TEST_DAEMON_DIR/tmp/f12-insp.iid"
  mkdir -p "$shim_insp"
  rm -f "$built_a"
  cat > "$shim_insp/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "build" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  for ((i=1; i<=\$#; i++)); do
    if [[ "\${!i}" == "--iidfile" ]]; then
      next=\$((i+1))
      [[ -s "\${!next}" ]] && cp "\${!next}" "$built_a"
    fi
  done
  exit \$rc
fi
if [[ "\${1:-}" == "import" ]]; then
  out="\$("$REAL_DOCKER" "\$@")"
  rc=\$?
  printf '%s\n' "\$out"
  printf '%s\n' "\$out" > "$built_a"
  exit \$rc
fi
if [[ "\${1:-}" == "image" && "\${2:-}" == "inspect" ]]; then
  echo "injected image inspect error" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_insp/docker"
  local out_a rc_a=0
  out_a="$(TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim_insp:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc_a=$?
  expect_code "f12_inspect_fail: exits non-zero" 1 "$((rc_a != 0 ? 1 : 0))" "$out_a"
  expect_contains "f12_inspect_fail: reports inspect failure" "$out_a" "failed to inspect runner image"
  [[ -s "$built_a" ]] && docker rmi --no-prune "$(cat "$built_a")" >/dev/null 2>&1 || true

  # Case B: docker rmi fails
  local shim_rmi="$TEST_DAEMON_DIR/tmp/shim-f12-rmi"
  local built_b="$TEST_DAEMON_DIR/tmp/f12-rmi.iid"
  mkdir -p "$shim_rmi"
  rm -f "$built_b"
  cat > "$shim_rmi/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "build" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  for ((i=1; i<=\$#; i++)); do
    if [[ "\${!i}" == "--iidfile" ]]; then
      next=\$((i+1))
      [[ -s "\${!next}" ]] && cp "\${!next}" "$built_b"
    fi
  done
  exit \$rc
fi
if [[ "\${1:-}" == "import" ]]; then
  out="\$("$REAL_DOCKER" "\$@")"
  rc=\$?
  printf '%s\n' "\$out"
  printf '%s\n' "\$out" > "$built_b"
  exit \$rc
fi
if [[ "\${1:-}" == "rmi" ]]; then
  echo "injected rmi error" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_rmi/docker"
  local out_b rc_b=0
  out_b="$(TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim_rmi:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc_b=$?
  expect_code "f12_rmi_fail: exits non-zero" 1 "$((rc_b != 0 ? 1 : 0))" "$out_b"
  expect_contains "f12_rmi_fail: reports rmi failure" "$out_b" "failed to remove runner image"
  [[ -s "$built_b" ]] && docker rmi --no-prune "$(cat "$built_b")" >/dev/null 2>&1 || true
}

# F14: test_daemon_stop restores caller INT/TERM handlers and readiness timeout cleans up.
test_f14_daemon_stop_traps_and_readiness_timeout() {
  local trap_out
  trap_out="$(
    bash -eu -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      source "$1/tests/daemon.sh"
      trap "echo SENTINEL_INT" INT
      trap "echo SENTINEL_TERM" TERM
      test_daemon_stop || true
      printf "INT=%s\nTERM=%s\n" "$(trap -p INT)" "$(trap -p TERM)"
    ' -- "$HARNESS_DIR"
  )"
  expect_contains "f14_traps: INT handler restored" "$trap_out" "SENTINEL_INT"
  expect_contains "f14_traps: TERM handler restored" "$trap_out" "SENTINEL_TERM"

  local before_ps before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  local out rc=0
  out="$(
    DOCKER_HOST="$DOCKER_HOST" \
    HARNESS_TEST_ROOTFS="$BUNDLE_DIR/runner/rootfs.tar" \
    TEST_DAEMON_CMD="/bin/cat" \
    TEST_DAEMON_READY_TIMEOUT=2 \
    bash -eu -c '
      HARNESS_DIR="$1"
      source "$1/lib.sh"
      source "$1/outer.sh"
      source "$2"
      test_daemon_start --offline
    ' -- "$HARNESS_DIR" "$TESTS_DIR/daemon.sh" 2>&1
  )" || rc=$?

  expect_code "f14_ready_timeout: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "f14_ready_timeout: diagnostics branch ran" "$out" "timed out waiting for disposable daemon socket"
  expect_eq "f14_ready_timeout: container cleaned up" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "f14_ready_timeout: volume cleaned up" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
}

test_cold_start_builds_runner_on_empty_disposable_daemon() {
  local before_imgs
  before_imgs="$(complete_listing docker images -aq)"
  expect_eq "cold_start: disposable daemon starts empty" "" "$before_imgs"

  local -a extra=()
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
    extra=(--images "$BUNDLE_DIR")
  fi
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?
  expect_code "cold_start: run.sh noop exits 0" 0 "$rc" "$out"
  expect_eq "cold_start: no container left" "" "$(complete_listing docker ps -aq)"
}

test_runner_rootfs_export_writes_verified_tar_and_cleans_up() {
  local exp_dir="$TEST_DAEMON_DIR/tmp/exported-rootfs"
  local before_ps after_ps iid
  before_ps="$(complete_listing docker ps -aq)"
  iid="$(
    outer_env "$TEST_DAEMON_DIR/tmp/exp-env"
    if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
      runner_image "$BUNDLE_DIR"
    else
      runner_image
    fi
  )"
  (
    outer_env "$TEST_DAEMON_DIR/tmp/exp-env2"
    runner_rootfs_export "$iid" "$exp_dir"
  )
  after_ps="$(complete_listing docker ps -aq)"
  expect_eq "runner_rootfs_export: no container left" "$before_ps" "$after_ps"
  local chk_out rc=0
  chk_out="$(cd "$exp_dir/runner" && sha256sum -c rootfs.sha256 2>&1)" || rc=$?
  expect_code "runner_rootfs_export: checksum verifies" 0 "$rc" "$chk_out"
  docker rmi "$iid" >/dev/null 2>&1 || true
}

test_refuses_an_existing_container_name() {
  local img cid
  img="$(import_tiny_image "h1test-taken:1" "taken")"
  cid="$(docker create --name kx-taken000 "$img" /bin/true)"
  local before_ps before_vol before_net
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  before_net="$(complete_listing docker network ls -q | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_RUN_ID=kx-taken000 bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "refuses_existing: non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "refuses_existing: names container" "$out" "kx-taken000"
  expect_eq "refuses_existing: container still exists with same ID" "$cid" "$(docker ps -aq --no-trunc --filter 'name=^/kx-taken000$')"
  expect_eq "refuses_existing: containers unchanged" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "refuses_existing: volumes unchanged" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
  expect_eq "refuses_existing: networks unchanged" "$before_net" "$(complete_listing docker network ls -q | sort)"

  docker rm --force --volumes "$cid" >/dev/null
  docker rmi "$img" >/dev/null 2>&1 || true
}

test_simultaneous_claims_have_one_winner() {
  local tmp_base="${TMPDIR:-/tmp}"
  local log_base="${HARNESS_FAILED_LOGS_DIR:-$tmp_base}"
  local before_tmp_failed before_log_failed
  before_tmp_failed="$(find "$tmp_base" -maxdepth 1 -name 'kx-failed-*' 2>/dev/null | sort)"
  before_log_failed="$(find "$log_base" -maxdepth 1 -name 'kx-failed-*' 2>/dev/null | sort)"

  # F22: Isolate losing-claim logs in a known private directory under TEST_ROOT
  # and remove only that known directory (never derive rm -rf from output).
  local race_logs="$TEST_ROOT/race-failed-logs"
  mkdir -p "$race_logs"

  local img_id
  img_id="$(
    outer_env "$TEST_DAEMON_DIR/tmp/race-env"
    if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
      runner_image "$BUNDLE_DIR"
    else
      runner_image
    fi
  )"

  local fifo="$TEST_DAEMON_DIR/tmp/race.fifo"
  rm -f "$fifo"
  mkfifo "$fifo"
  exec 3<>"$fifo"

  local r1="$TEST_DAEMON_DIR/tmp/r1" r2="$TEST_DAEMON_DIR/tmp/r2"
  mkdir -p "$r1/logs" "$r2/logs"
  local tok1="11111111111111111111111111111111"
  local tok2="22222222222222222222222222222222"

  # shellcheck disable=SC2030 # intentional subshell-local run state
  (
    exec 3>&-
    read -r _ < "$fifo"
    RUN_ID="kx-collide00"
    TOKEN="$tok1"
    RUN_DIR="$r1"
    HARNESS_KEEP=1
    HARNESS_FAILED_LOGS_DIR="$race_logs"
    outer_env "$r1"
    run_claim "$img_id"
  ) >"$r1/out" 2>&1 &
  local p1=$!
  # shellcheck disable=SC2030,SC2031 # intentional subshell-local run state
  (
    exec 3>&-
    read -r _ < "$fifo"
    RUN_ID="kx-collide00"
    TOKEN="$tok2"
    RUN_DIR="$r2"
    HARNESS_KEEP=1
    HARNESS_FAILED_LOGS_DIR="$race_logs"
    outer_env "$r2"
    run_claim "$img_id"
  ) >"$r2/out" 2>&1 &
  local p2=$!

  printf 'go\ngo\n' >&3
  local rc1=0 rc2=0
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  exec 3>&-

  local wins=0 winner_tok="" winner_cid=""
  if [[ "$rc1" -eq 0 ]]; then
    wins=$((wins + 1))
    winner_tok="$tok1"
    winner_cid="$(cat "$r1/cid")"
  fi
  if [[ "$rc2" -eq 0 ]]; then
    wins=$((wins + 1))
    winner_tok="$tok2"
    winner_cid="$(cat "$r2/cid")"
  fi

  expect_eq "simultaneous_claims: exactly one winner" "1" "$wins"
  local live_ids live_tok live_running
  live_ids="$(complete_listing docker ps -aq --no-trunc --filter 'name=^/kx-collide00$')"
  expect_eq "simultaneous_claims: one container matches winner ID" "$winner_cid" "$live_ids"
  live_tok="$(docker inspect --format '{{index .Config.Labels "kedgr-examples.harness.token"}}' "$winner_cid")"
  live_running="$(docker inspect --format '{{.State.Running}}' "$winner_cid")"
  expect_eq "simultaneous_claims: carries winner token" "$winner_tok" "$live_tok"
  expect_eq "simultaneous_claims: container is running" "true" "$live_running"

  rm -rf -- "$race_logs"

  local after_tmp_failed after_log_failed
  after_tmp_failed="$(find "$tmp_base" -maxdepth 1 -name 'kx-failed-*' 2>/dev/null | sort)"
  after_log_failed="$(find "$log_base" -maxdepth 1 -name 'kx-failed-*' 2>/dev/null | sort)"
  expect_eq "simultaneous_claims: no kx-failed-* folder left in TMPDIR" "$before_tmp_failed" "$after_tmp_failed"
  expect_eq "simultaneous_claims: no kx-failed-* folder left in HARNESS_FAILED_LOGS_DIR" "$before_log_failed" "$after_log_failed"

  docker rm --force --volumes "$winner_cid" >/dev/null
  docker rmi "$img_id" >/dev/null 2>&1 || true
}

# F9: First call right after create fails (sole failure); verify full CID, container, and volumes gone.
test_a_failure_right_after_the_create_still_cleans_up() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-after-create"
  local state="$TEST_DAEMON_DIR/tmp/after-create.state"
  local cid_copy="$TEST_DAEMON_DIR/tmp/after-create.cid"
  local vols_copy="$TEST_DAEMON_DIR/tmp/after-create.vols"
  mkdir -p "$shim"
  rm -f "$state" "$cid_copy" "$vols_copy"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "run" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  for ((i=1; i<=\$#; i++)); do
    arg="\${!i}"
    if [[ "\$arg" == "--cidfile" ]]; then
      next=\$((i+1))
      cf="\${!next}"
      if [[ -s "\$cf" ]]; then
        cp "\$cf" "$cid_copy"
        "$REAL_DOCKER" inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "\$(cat "\$cf")" > "$vols_copy" 2>/dev/null || true
      fi
    fi
  done
  echo "1" > "$state"
  exit \$rc
fi
if [[ -f "$state" ]] && [[ "\$(cat "$state")" == "1" ]]; then
  echo "2" > "$state"
  echo "injected failure right after create" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_DOCKERD_TIMEOUT=1 PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "failure_after_create: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  local cid=""
  [[ -s "$cid_copy" ]] && cid="$(cat "$cid_copy")"
  expect_code "failure_after_create: full 64-hex cid recorded" 1 "$(is_full_cid "$cid" && echo 1 || echo 0)" "$cid"
  local insp_rc=0
  docker inspect "$cid" >/dev/null 2>&1 || insp_rc=$?
  expect_code "failure_after_create: container cleaned up" 1 "$((insp_rc != 0 ? 1 : 0))" "cid=$cid"

  local vol_all v leftover=""
  vol_all="$(complete_listing docker volume ls -q)"
  while IFS= read -r v; do
    [[ -z "$v" ]] && continue
    grep -Fxq -- "$v" <<< "$vol_all" && leftover="$leftover $v"
  done < "$vols_copy"
  expect_eq "failure_after_create: recorded volumes removed" "" "$leftover"
}

# F9: Successful scenario followed by failed cleanup listings (sole failure); container + volumes still removed.
test_a_failed_listing_during_cleanup_still_cleans_up_and_fails() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-fail-list"
  local state="$TEST_DAEMON_DIR/tmp/fail-list.state"
  local cid_copy="$TEST_DAEMON_DIR/tmp/fail-list.cid"
  local vols_copy="$TEST_DAEMON_DIR/tmp/fail-list.vols"
  mkdir -p "$shim"
  rm -f "$state" "$cid_copy" "$vols_copy"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "run" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  for ((i=1; i<=\$#; i++)); do
    arg="\${!i}"
    if [[ "\$arg" == "--cidfile" ]]; then
      next=\$((i+1))
      cf="\${!next}"
      if [[ -s "\$cf" ]]; then
        cp "\$cf" "$cid_copy"
        "$REAL_DOCKER" inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "\$(cat "\$cf")" > "$vols_copy" 2>/dev/null || true
      fi
    fi
  done
  echo "fail" > "$state"
  exit \$rc
fi
if [[ -f "$state" ]]; then
  case "\${1:-}" in
    ps|inspect|volume)
      echo "injected cleanup listing failure" >&2
      exit 1
      ;;
  esac
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "failed_cleanup_listing: exits non-zero despite passing noop" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "failed_cleanup_listing: failure came from listing" "$out" "injected cleanup listing failure"
  local cid=""
  [[ -s "$cid_copy" ]] && cid="$(cat "$cid_copy")"
  expect_code "failed_cleanup_listing: full 64-hex cid recorded" 1 "$(is_full_cid "$cid" && echo 1 || echo 0)" "$cid"
  local insp_rc=0
  docker inspect "$cid" >/dev/null 2>&1 || insp_rc=$?
  expect_code "failed_cleanup_listing: container gone" 1 "$((insp_rc != 0 ? 1 : 0))" "cid=$cid"

  local vol_all v leftover=""
  vol_all="$(complete_listing docker volume ls -q)"
  while IFS= read -r v; do
    [[ -z "$v" ]] && continue
    grep -Fxq -- "$v" <<< "$vol_all" && leftover="$leftover $v"
  done < "$vols_copy"
  expect_eq "failed_cleanup_listing: recorded volumes gone" "" "$leftover"
}

test_cleanup_removes_only_this_run_and_adds_one_container() {
  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  local before_ps before_net before_tags before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_net="$(complete_listing docker network ls --format '{{.ID}} {{.Name}}' | sort)"
  before_tags="$(complete_listing docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' | grep -v '^<none>:<none> ' | sort || true)"
  before_vol="$(complete_listing docker volume ls -q | sort)"

  # Start run B with --keep
  local out_b rc_b=0
  out_b="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_RUN_ID=kx-keep0001 bash "$HARNESS_DIR/run.sh" --keep "${extra[@]}" noop 2>&1)" || rc_b=$?
  expect_code "keep_run_B: exits 0" 0 "$rc_b" "$out_b"

  local cid_b vols_b
  cid_b="$(complete_listing docker ps -aq --no-trunc --filter 'name=^/kx-keep0001$')"
  expect_code "keep_run_B: full 64-hex container exists" 1 "$(is_full_cid "$cid_b" && echo 1 || echo 0)" "$out_b"
  vols_b="$(complete_listing docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$cid_b" | grep -v '^$' | sort)"

  local during_ps during_net during_tags during_vol
  during_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  during_net="$(complete_listing docker network ls --format '{{.ID}} {{.Name}}' | sort)"
  during_tags="$(complete_listing docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' | grep -v '^<none>:<none> ' | sort || true)"
  during_vol="$(complete_listing docker volume ls -q | sort)"

  local added_ps added_vol
  added_ps="$(comm -13 <(printf '%s\n' "$before_ps" | grep -v '^$') <(printf '%s\n' "$during_ps" | grep -v '^$'))"
  added_vol="$(comm -13 <(printf '%s\n' "$before_vol" | grep -v '^$') <(printf '%s\n' "$during_vol" | grep -v '^$'))"

  expect_eq "a_run_adds_one_container: exactly one container added" "$cid_b" "$added_ps"
  expect_eq "a_run_adds_one_container: networks unchanged" "$before_net" "$during_net"
  expect_eq "a_run_adds_one_container: image tags unchanged" "$before_tags" "$during_tags"
  expect_eq "a_run_adds_one_container: volumes only from Mounts" "$vols_b" "$added_vol"

  local out_a rc_a=0
  out_a="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_RUN_ID=kx-runa0001 bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc_a=$?
  expect_code "cleanup_only_this_run: run A exits 0" 0 "$rc_a" "$out_a"

  expect_eq "cleanup_only_this_run: A is gone" "" "$(complete_listing docker ps -aq --no-trunc --filter 'name=^/kx-runa0001$')"
  expect_eq "cleanup_only_this_run: B survives by ID" "$cid_b" "$(complete_listing docker ps -aq --no-trunc --filter "id=$cid_b")"
  local after_vol
  after_vol="$(complete_listing docker volume ls -q | sort)"
  expect_eq "cleanup_only_this_run: B volumes survive and A volumes gone" "$during_vol" "$after_vol"

  local img_b
  img_b="$(docker inspect --format '{{.Image}}' "$cid_b")"
  docker rm --force --volumes "$cid_b" >/dev/null
  docker rmi "$img_b" >/dev/null 2>&1 || true
}

test_a_lost_cid_file_is_covered_by_name_and_token() {
  local img_id other_img other_cid
  img_id="$(
    outer_env "$TEST_DAEMON_DIR/tmp/lost-env"
    if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
      runner_image "$BUNDLE_DIR"
    else
      runner_image
    fi
  )"
  other_img="$(import_tiny_image "h1test-other:1" "other")"
  other_cid="$(docker create --name kx-lost0002 --label "kedgr-examples.harness.token=ffffffffffffffffffffffffffffffff" "$other_img" /bin/true)"

  local rdir="$TEST_DAEMON_DIR/tmp/lost-run"
  mkdir -p "$rdir/logs"
  local rc=0
  # shellcheck disable=SC2030,SC2031 # intentional subshell-local run state
  (
    export RUN_ID="kx-lost0001"
    export TOKEN="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    export RUN_DIR="$rdir"
    export HARNESS_KEEP=0
    outer_env "$rdir"
    run_claim "$img_id"
    rm -f "$rdir/cid"
  ) || rc=$?

  expect_code "lost_cid_file: exits 0" 0 "$rc" ""
  expect_eq "lost_cid_file: own container removed" "" "$(complete_listing docker ps -aq --no-trunc --filter 'name=^/kx-lost0001$')"
  expect_eq "lost_cid_file: foreign container survives" "$other_cid" "$(complete_listing docker ps -aq --no-trunc --filter 'name=^/kx-lost0002$')"

  docker rm --force --volumes "$other_cid" >/dev/null
  docker rmi "$other_img" "$img_id" >/dev/null 2>&1 || true
}

# F9: Require non-empty 64-hex CID before asserting it appears in failed cleanup output.
test_a_failed_cleanup_fails_the_run() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-fail-rm"
  local cid_copy="$TEST_DAEMON_DIR/tmp/fail-rm.cid"
  mkdir -p "$shim"
  rm -f "$cid_copy"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "run" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  for ((i=1; i<=\$#; i++)); do
    arg="\${!i}"
    if [[ "\$arg" == "--cidfile" ]]; then
      next=\$((i+1))
      cf="\${!next}"
      [[ -s "\$cf" ]] && cp "\$cf" "$cid_copy"
    fi
  done
  exit \$rc
fi
if [[ "\${1:-}" == "rm" ]]; then
  echo "injected rm failure" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  local cid=""
  [[ -s "$cid_copy" ]] && cid="$(cat "$cid_copy")"
  expect_code "failed_cleanup: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_code "failed_cleanup: captured full 64-hex container ID" 1 "$(is_full_cid "$cid" && echo 1 || echo 0)" "$cid"
  expect_contains "failed_cleanup: prints container ID" "$out" "$cid"

  if [[ -n "$cid" ]]; then
    local img_c
    img_c="$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null || true)"
    docker rm --force --volumes "$cid" >/dev/null 2>&1 || true
    [[ -n "$img_c" ]] && docker rmi "$img_c" >/dev/null 2>&1 || true
  fi
}

test_two_scenarios_get_two_daemons() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/leaves-a-container.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
d network create fixed-net >/dev/null
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-two-scen"
  local log="$TEST_DAEMON_DIR/tmp/two-scen.log"
  mkdir -p "$shim"
  : > "$log"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" leaves-a-container leaves-a-container 2>&1)" || rc=$?

  expect_code "two_scenarios: exits 0" 0 "$rc" "$out"
  local runs_and_rms
  runs_and_rms="$(grep -E '^(run |rm )' "$log")"
  local run_names
  run_names="$(grep '^run ' "$log" | sed -n 's/.*--name \([^ ]*\).*/\1/p')"
  local n1 n2 distinct=0
  n1="$(printf '%s\n' "$run_names" | sed -n '1p')"
  n2="$(printf '%s\n' "$run_names" | sed -n '2p')"
  if [[ -n "$n1" && -n "$n2" && "$n1" != "$n2" ]]; then
    distinct=1
  fi
  expect_code "two_scenarios: two distinct run names" 1 "$distinct" "$run_names"

  local order
  order="$(printf '%s\n' "$runs_and_rms" | awk '{print $1}' | tr '\n' ',')"
  expect_eq "two_scenarios: first rm before second run" "run,rm,run,rm," "$order"
  expect_eq "two_scenarios: no containers left" "" "$(complete_listing docker ps -aq)"
}

test_a_failed_scenario_is_cleaned_up_and_the_next_still_runs() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/fails.sh" <<'EOF'
#!/usr/bin/env bash
echo "deliberate failure" >&2
exit 1
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-fail-next"
  local log="$TEST_DAEMON_DIR/tmp/fail-next.log"
  mkdir -p "$shim"
  : > "$log"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" fails noop 2>&1)" || rc=$?

  expect_code "failed_scenario_next_runs: exits 1" 1 "$rc" "$out"
  expect_contains "failed_scenario_next_runs: prints failed line" "$out" "FAIL fails"
  expect_contains "failed_scenario_next_runs: prints passed line" "$out" "PASS noop"
  local order
  order="$(grep -E '^(run |rm )' "$log" | awk '{print $1}' | tr '\n' ',')"
  expect_eq "failed_scenario_next_runs: rm before second run" "run,rm,run,rm," "$order"
  expect_eq "failed_scenario_next_runs: no containers left" "" "$(complete_listing docker ps -aq)"
}

# F9: Validate caller DOCKER_HOST and private DOCKER_CONFIG on EVERY logged call.
test_the_outer_docker_calls_use_a_private_config() {
  local sent_home="$TEST_DAEMON_DIR/tmp/sentinel-home"
  local marker="$TEST_DAEMON_DIR/tmp/sentinel-cred-called"
  local shim="$TEST_DAEMON_DIR/tmp/shim-priv-cfg"
  local log="$TEST_DAEMON_DIR/tmp/priv-cfg.log"
  mkdir -p "$sent_home/.docker" "$shim"
  rm -f "$marker"
  : > "$log"

  cat > "$sent_home/.docker/config.json" <<'EOF'
{
  "credsStore": "sentinel",
  "currentContext": "nowhere"
}
EOF
  local sha_before
  sha_before="$(sha256sum "$sent_home/.docker/config.json" | awk '{print $1}')"

  cat > "$shim/docker-credential-sentinel" <<EOF
#!/bin/sh
echo called > "$marker"
exit 1
EOF
  chmod +x "$shim/docker-credential-sentinel"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s|%s|%s|%s|%s|%s\n' "\${DOCKER_HOST:-}" "\${DOCKER_CONFIG:-}" "\${DOCKER_CONTEXT:-}" "\${BUILDX_CONFIG:-}" "\${BUILDX_BUILDER:-}" "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HOME="$sent_home" DOCKER_CONTEXT="nowhere" \
    BUILDX_CONFIG="$sent_home/buildx-sentinel" BUILDX_BUILDER="remote-sentinel-builder" \
    PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "private_config: exits 0" 0 "$rc" "$out"
  expect_code "private_config: sentinel cred helper not called" 0 "$([[ -f "$marker" ]] && echo 1 || echo 0)" "$out"
  local sha_after
  sha_after="$(sha256sum "$sent_home/.docker/config.json" | awk '{print $1}')"
  expect_eq "private_config: sentinel config.json untouched" "$sha_before" "$sha_after"

  local total=0 bad_lines=""
  local l_host l_cfg l_ctx l_bxcfg l_bxbld l_cmd
  while IFS='|' read -r l_host l_cfg l_ctx l_bxcfg l_bxbld l_cmd; do
    total=$((total + 1))
    if [[ "$l_host" != "$DOCKER_HOST" || -n "$l_ctx" || -n "$l_bxcfg" || -n "$l_bxbld" || "$l_cfg" != "$TEST_DAEMON_DIR/tmp/"*"/docker-config" ]]; then
      bad_lines="${bad_lines}[host=$l_host cfg=$l_cfg ctx=$l_ctx bxcfg=$l_bxcfg bxbld=$l_bxbld cmd=$l_cmd] "
    fi
  done < "$log"
  expect_code "private_config: logged at least one docker call" 1 "$((total > 0 ? 1 : 0))" "total=$total"
  expect_eq "private_config: every call uses caller host, private config, and unset context/buildx" "" "$bad_lines"
}

test_internet_build_refuses_missing_buildx_and_names_images_flag() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-nobuildx"
  local log="$TEST_DAEMON_DIR/tmp/nobuildx.log"
  mkdir -p "$shim"
  : > "$log"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
if [[ "\${1:-}" == "buildx" ]]; then
  echo "docker: unknown command: docker buildx" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_imgs
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" DOCKER_BUILDKIT=1 PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" noop 2>&1)" || rc=$?

  expect_code "missing_buildx: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "missing_buildx: tells user to pass --images" "$out" "--images"
  expect_eq "missing_buildx: docker build never called" "" "$(grep '^build ' "$log" || true)"
  expect_eq "missing_buildx: docker images -a unchanged" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

test_a_tagged_archive_in_place_of_the_rootfs_moves_no_tag() {
  local id_b id_a
  id_b="$(import_tiny_image "victim:1" "image-B")"
  local bad_bundle="$TEST_DAEMON_DIR/tmp/bad-bundle"
  mkdir -p "$bad_bundle/runner"
  docker save -o "$bad_bundle/runner/rootfs.tar" "victim:1"
  (cd "$bad_bundle/runner" && sha256sum rootfs.tar | sed 's/ \*/  /' > rootfs.sha256)

  id_a="$(import_tiny_image "victim:1" "image-A")"
  local before_tags
  before_tags="$(complete_listing docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' | grep -v '^<none>:<none> ' | sort)"

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    bash "$HARNESS_DIR/run.sh" --images "$bad_bundle" noop 2>&1)" || rc=$?

  expect_code "tagged_archive_in_rootfs: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_eq "tagged_archive_in_rootfs: victim:1 still points to A" "$id_a" "$(docker image inspect --format '{{.Id}}' victim:1)"
  local after_tags
  after_tags="$(complete_listing docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' | grep -v '^<none>:<none> ' | sort)"
  expect_eq "tagged_archive_in_rootfs: tag listing unchanged" "$before_tags" "$after_tags"

  docker rmi victim:1 "$id_b" >/dev/null 2>&1 || true
}

test_the_callers_daemon_sees_no_load_pull_tag_or_tagged_build() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-no-mut"
  local log="$TEST_DAEMON_DIR/tmp/no-mut.log"
  mkdir -p "$shim"
  : > "$log"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" --images "$BUNDLE_DIR" noop 2>&1)" || rc=$?
  expect_code "no_load_pull_tag (bundle): exits 0" 0 "$rc" "$out"

  if [[ -z "${HARNESS_TEST_ROOTFS:-}" ]]; then
    out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim:$PATH" \
      bash "$HARNESS_DIR/run.sh" noop 2>&1)" || rc=$?
    expect_code "no_load_pull_tag (online): exits 0" 0 "$rc" "$out"
  fi

  local bad_sub
  bad_sub="$(grep -E '^(load|pull|tag) |^build .* (-t|--tag)(=| )|^import .*rootfs\.tar [^ ]' "$log" || true)"
  expect_eq "no_load_pull_tag: no forbidden command, tagged build, or tagged import" "" "$bad_sub"
}

# Council-r1 Item 1: TERM delivered in the run.sh handoff window (widened via
# mkdir shim) must still cancel the child, remove container/volume, print run ID
# and token, and exit non-zero.
test_c1_term_in_handoff_window_cleans_up() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/c1-handoff-slow.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/handoff-started
sleep 30
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-c1-handoff"
  local hit="$TEST_DAEMON_DIR/tmp/c1-handoff-hit"
  local rel="$TEST_DAEMON_DIR/tmp/c1-handoff-rel"
  mkdir -p "$shim"
  rm -f "$hit" "$rel"

  cat > "$shim/mkdir" <<EOF
#!/usr/bin/env bash
"$REAL_MKDIR" "\$@"
rc=\$?
for arg in "\$@"; do
  if [[ "\$arg" == *"/kx-run."*"/logs" && ! -f "$hit" ]]; then
    touch "$hit"
    for _ in \$(seq 1 100); do
      [[ -f "$rel" ]] && break
      sleep 0.1
    done
    break
  fi
done
exit \$rc
EOF
  chmod +x "$shim/mkdir"

  local before_ps before_vol before_imgs
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out_file="$TEST_DAEMON_DIR/tmp/c1-handoff.out"
  TMPDIR="$TEST_DAEMON_DIR/tmp" \
  HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
  HARNESS_RUN_ID="kx-c1hand1" \
  HARNESS_CHILD_CLEANUP_TIMEOUT=5 \
  HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
  PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" c1-handoff-slow >"$out_file" 2>&1 &
  local rpid=$!

  local reached=0
  if wait_for_file "$hit" "$rpid" 60; then
    reached=1
  fi
  expect_code "c1_handoff_term: entered handoff window" 1 "$reached" "$(cat "$out_file")"

  kill -TERM "$rpid"
  sleep 0.2
  touch "$rel"

  local rc=0
  wait "$rpid" || rc=$?
  local out
  out="$(cat "$out_file")"
  expect_code "c1_handoff_term: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "c1_handoff_term: prints run ID" "$out" "kx-c1hand1"
  expect_contains "c1_handoff_term: prints token" "$out" "token "
  expect_eq "c1_handoff_term: no containers left" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "c1_handoff_term: no volumes left" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
  expect_eq "c1_handoff_term: docker images -a unchanged" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

# Council-r1 Item 1: TERM arriving during the final readiness probe (readiness-
# to-exec window) must prevent starting the scenario, remove container/volume/
# image, print run ID and token, and exit non-zero.
test_c1_term_in_readiness_to_exec_window_cleans_up() {
  mkdir -p "$SCENARIOS_TMP"
  local scen_marker="$TEST_DAEMON_DIR/tmp/c1-readiness-started"
  rm -f "$scen_marker"
  cat > "$SCENARIOS_TMP/c1-readiness-slow.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/scenario-started
sleep 30
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-c1-readiness"
  local probe_hit="$TEST_DAEMON_DIR/tmp/c1-probe-hit"
  local probe_rel="$TEST_DAEMON_DIR/tmp/c1-probe-rel"
  mkdir -p "$shim"
  rm -f "$probe_hit" "$probe_rel"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "exec" && "\${3:-}" == "docker" && "\${4:-}" == "info" ]]; then
  "$REAL_DOCKER" "\$@"
  rc=\$?
  if [[ "\$rc" -eq 0 && ! -f "$probe_hit" ]]; then
    touch "$probe_hit"
    for _ in \$(seq 1 100); do
      [[ -f "$probe_rel" ]] && break
      sleep 0.1
    done
  fi
  exit \$rc
fi
if [[ "\${1:-}" == "exec" ]]; then
  for arg in "\$@"; do
    [[ "\$arg" == *"/inner.sh" ]] && touch "$scen_marker"
  done
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_ps before_vol before_imgs
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out_file="$TEST_DAEMON_DIR/tmp/c1-readiness.out"
  TMPDIR="$TEST_DAEMON_DIR/tmp" \
  HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
  HARNESS_RUN_ID="kx-c1read1" \
  HARNESS_CHILD_CLEANUP_TIMEOUT=5 \
  HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
  PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" c1-readiness-slow >"$out_file" 2>&1 &
  local rpid=$!

  local reached=0
  if wait_for_file "$probe_hit" "$rpid" 60; then
    reached=1
  fi
  expect_code "c1_readiness_term: entered readiness-to-exec window" 1 "$reached" "$(cat "$out_file")"

  kill -TERM "$rpid"
  sleep 0.3
  touch "$probe_rel"

  local rc=0
  wait "$rpid" || rc=$?
  local out
  out="$(cat "$out_file")"
  expect_code "c1_readiness_term: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_code "c1_readiness_term: scenario inner.sh never started" 0 "$([[ -f "$scen_marker" ]] && echo 1 || echo 0)" "$out"
  expect_contains "c1_readiness_term: prints run ID" "$out" "kx-c1read1"
  expect_contains "c1_readiness_term: prints token" "$out" "token "
  expect_eq "c1_readiness_term: no containers left" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "c1_readiness_term: no volumes left" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
  expect_eq "c1_readiness_term: docker images -a unchanged" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

# Council-r1 Item 1: When the child is SIGKILLed mid-cleanup after hitting
# HARNESS_CHILD_CLEANUP_TIMEOUT, the parent itself reconciles container, volume,
# and runner image cleanup, prints run ID and token, and exits non-zero.
test_c1_sigkilled_child_mid_cleanup_reconciled_by_parent() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/c1-kill-slow.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/ready
sleep 30
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-c1-kill"
  local stalled_once="$TEST_DAEMON_DIR/tmp/c1-logs-stalled"
  mkdir -p "$shim"
  rm -f "$stalled_once"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "logs" && ! -f "$stalled_once" ]]; then
  touch "$stalled_once"
  sleep 10
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_ps before_vol before_imgs
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out_file="$TEST_DAEMON_DIR/tmp/c1-kill.out"
  TMPDIR="$TEST_DAEMON_DIR/tmp" \
  HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
  HARNESS_RUN_ID="kx-c1kill1" \
  HARNESS_CHILD_CLEANUP_TIMEOUT=2 \
  HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
  PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" c1-kill-slow >"$out_file" 2>&1 &
  local rpid=$!

  local ready=0 cid="" i
  for i in $(seq 1 120); do
    cid="$(docker ps -q --no-trunc --filter 'name=^/kx-c1kill1$' | head -n1)"
    if [[ -n "$cid" ]] && docker exec "$cid" test -f /logs/ready >/dev/null 2>&1; then
      ready=1
      break
    fi
    if ! kill -0 "$rpid" 2>/dev/null; then
      break
    fi
    sleep 0.5
  done
  expect_code "c1_sigkill_reconcile: reached ready" 1 "$ready" "$(cat "$out_file")"

  kill -TERM "$rpid"
  local rc=0
  wait "$rpid" || rc=$?
  local out
  out="$(cat "$out_file")"
  expect_code "c1_sigkill_reconcile: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "c1_sigkill_reconcile: parent terminated stalled child" "$out" "reconciling in parent"
  expect_contains "c1_sigkill_reconcile: prints run ID" "$out" "kx-c1kill1"
  expect_contains "c1_sigkill_reconcile: prints token" "$out" "token "
  expect_eq "c1_sigkill_reconcile: container removed by parent" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "c1_sigkill_reconcile: volume removed by parent" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
  expect_eq "c1_sigkill_reconcile: runner image removed cleanly" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

# Council-r1 Item 1 (council-b F2): One total diagnostic budget bounds
# cumulative log copies so slow copies cannot starve container/volume removal.
test_c1_diagnostic_budget_bounds_cumulative_log_copies() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/c1-many-logs.sh" <<'EOF'
#!/usr/bin/env bash
for n in 1 2 3 4 5 6; do
  echo "payload-$n" > "/logs/diag-${n}.txt"
done
exit 1
EOF

  local shim="$TEST_DAEMON_DIR/tmp/shim-c1-diag"
  local cp_started="$TEST_DAEMON_DIR/tmp/c1-cp-started"
  mkdir -p "$shim"
  rm -f "$cp_started"

  cat > "$shim/cp" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\$arg" == *"/diag-"*".txt" ]]; then
    touch "$cp_started"
    sleep 2
    break
  fi
done
exec "$REAL_CP" "\$@"
EOF
  chmod +x "$shim/cp"

  local before_ps before_vol
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(
    TMPDIR="$TEST_DAEMON_DIR/tmp" \
    HARNESS_DIAG_TIMEOUT=3 \
    HARNESS_FAILED_LOGS_DIR="$TEST_DAEMON_DIR/tmp/c1-diag-logs" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    PATH="$shim:$PATH" \
      bash "$HARNESS_DIR/run.sh" "${extra[@]}" c1-many-logs 2>&1
  )" || rc=$?

  expect_code "c1_diag_budget: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_code "c1_diag_budget: slow cp shim engaged" 1 "$([[ -f "$cp_started" ]] && echo 1 || echo 0)" "$out"
  expect_contains "c1_diag_budget: reports budget exhausted" "$out" "diagnostic budget"
  expect_eq "c1_diag_budget: container still removed" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "c1_diag_budget: volume still removed" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
}

# Council-b round 2 F5 / F18: Lose the cid file and fail only the child's
# fallback name+token listing. Parent reconciliation always runs after the
# child ends and removes the container, volume, and labeled runner image.
test_c2r2_failed_child_fallback_listing_reconciled_by_parent() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-c2r2-f5"
  local cidpath_file="$TEST_DAEMON_DIR/tmp/c2r2-f5.cidpath"
  local failed_once="$TEST_DAEMON_DIR/tmp/c2r2-f5-failed-once"
  mkdir -p "$shim"
  rm -f "$cidpath_file" "$failed_once"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "run" ]]; then
  for ((i=1; i<=\$#; i++)); do
    if [[ "\${!i}" == "--cidfile" ]]; then
      next=\$((i+1))
      printf '%s\n' "\${!next}" > "$cidpath_file"
    fi
  done
  exec "$REAL_DOCKER" "\$@"
fi
if [[ "\${1:-}" == "exec" ]]; then
  for arg in "\$@"; do
    if [[ "\$arg" == *"/inner.sh" && -s "$cidpath_file" ]]; then
      rm -f -- "\$(cat "$cidpath_file")"
    fi
  done
  exec "$REAL_DOCKER" "\$@"
fi
if [[ "\${1:-}" == "ps" && ! -f "$failed_once" ]]; then
  for arg in "\$@"; do
    if [[ "\$arg" == label=kedgr-examples.harness.token=* ]]; then
      touch "$failed_once"
      echo "injected transient child fallback listing failure" >&2
      exit 1
    fi
  done
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_ps before_vol before_imgs
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "c2r2_f5_fallback: child fallback failure injected" 1 "$([[ -f "$failed_once" ]] && echo 1 || echo 0)" "$out"
  expect_code "c2r2_f5_fallback: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "c2r2_f5_fallback: reports child fallback listing failure" "$out" "failed to list containers for"
  expect_eq "c2r2_f5_fallback: container removed by parent" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "c2r2_f5_fallback: volume removed by parent" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
  expect_eq "c2r2_f5_fallback: labeled runner image removed" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

# F17 (review round 4): Membership checks against captured listings use
# here-strings (grep -Fxq -- "$id" <<< "$listing") so a large listing (12,000
# IDs with the owned ID first) never fails with SIGPIPE under pipefail.
test_f17_large_listing_finds_owned_container_without_sigpipe() {
  local tiny_dir="$TEST_DAEMON_DIR/tmp/f17-tiny"
  mkdir -p "$tiny_dir"
  echo "f17" > "$tiny_dir/f.txt"
  tar -C "$tiny_dir" -cf "$tiny_dir/tiny.tar" f.txt

  local tiny_img owned_cid
  tiny_img="$(docker import "$tiny_dir/tiny.tar")"
  owned_cid="$(docker create --name kx-f17big01 --label "kedgr-examples.harness.token=aaaa1111bbbb2222cccc3333dddd4444" "$tiny_img" /bin/true)"

  local rdir="$TEST_DAEMON_DIR/tmp/f17-rdir"
  mkdir -p "$rdir/logs"
  printf '%s\n' "$owned_cid" > "$rdir/cid"

  local pad_file="$TEST_DAEMON_DIR/tmp/f17-pad-12000.txt"
  awk 'BEGIN { for (i=1; i<=12000; i++) printf "%064x\n", i }' > "$pad_file"

  local shim="$TEST_DAEMON_DIR/tmp/shim-f17"
  mkdir -p "$shim"
  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "ps" && "\${2:-}" == "-aq" && "\${3:-}" == "--no-trunc" && \$# -eq 3 ]]; then
  "$REAL_DOCKER" "\$@"
  cat "$pad_file"
  exit 0
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local out rc=0
  out="$(
    PATH="$shim:$PATH" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      run_cleanup_run "kx-f17big01" "aaaa1111bbbb2222cccc3333dddd4444" "$2" 0 0 1
    ' -- "$HARNESS_DIR" "$rdir" 2>&1
  )" || rc=$?

  expect_code "f17_large_listing: cleanup exits 0" 0 "$rc" "$out"
  expect_eq "f17_large_listing: owned container found and removed" "" "$(complete_listing docker ps -aq --no-trunc --filter "id=$owned_cid")"

  docker rm --force --volumes "$owned_cid" >/dev/null 2>&1 || true
  docker rmi --no-prune "$tiny_img" >/dev/null 2>&1 || true
}

# F19 (review round 4): Preserve the first signal's exit status (143 TERM,
# 130 INT) through final EXIT cleanup wherever the signal arrived (including
# during build/import and when parent cleanup fails; cleanup errors are
# reported on stderr without replacing the signal status).
test_f19_term_during_build_and_term_with_failing_cleanup_exit_143() {
  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  # Case A: TERM during runner image build/import -> exit 143 and nothing left.
  local shim_b="$TEST_DAEMON_DIR/tmp/shim-f19-build"
  local b_hit="$TEST_DAEMON_DIR/tmp/f19-b-hit"
  local b_rel="$TEST_DAEMON_DIR/tmp/f19-b-rel"
  mkdir -p "$shim_b"
  rm -f "$b_hit" "$b_rel"

  cat > "$shim_b/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "import" || "\${1:-}" == "build" ]]; then
  trap '' TERM
  out="\$("$REAL_DOCKER" "\$@")"
  rc=\$?
  touch "$b_hit"
  for _ in \$(seq 1 100); do
    [[ -f "$b_rel" ]] && break
    sleep 0.1
  done
  printf '%s\n' "\$out"
  exit \$rc
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_b/docker"

  local before_ps before_vol before_imgs
  before_ps="$(complete_listing docker ps -aq --no-trunc | sort)"
  before_vol="$(complete_listing docker volume ls -q | sort)"
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"

  local out_a_file="$TEST_DAEMON_DIR/tmp/f19a.out"
  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    PATH="$shim_b:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop >"$out_a_file" 2>&1 &
  local rpid_a=$!

  local reached_a=0
  if wait_for_file "$b_hit" "$rpid_a" 60; then
    reached_a=1
  fi
  expect_code "f19_term_build: entered build/import window" 1 "$reached_a" "$(cat "$out_a_file")"

  kill -TERM "$rpid_a"
  sleep 0.2
  touch "$b_rel"
  local rc_a=0
  wait "$rpid_a" || rc_a=$?

  expect_code "f19_term_build: exits 143" 143 "$rc_a" "$(cat "$out_a_file")"
  expect_eq "f19_term_build: no containers left" "$before_ps" "$(complete_listing docker ps -aq --no-trunc | sort)"
  expect_eq "f19_term_build: no volumes left" "$before_vol" "$(complete_listing docker volume ls -q | sort)"
  expect_eq "f19_term_build: no images left" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"

  # Case B: TERM mid-scenario with a failing parent cleanup (docker rm fails)
  # -> still exits 143 and reports the cleanup failure on stderr.
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/f19-slow.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/ready
sleep 30
EOF

  local shim_rm="$TEST_DAEMON_DIR/tmp/shim-f19-rm"
  mkdir -p "$shim_rm"
  cat > "$shim_rm/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "rm" ]]; then
  echo "injected parent cleanup rm failure" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_rm/docker"

  local out_b_file="$TEST_DAEMON_DIR/tmp/f19b.out"
  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_RUN_ID="kx-f19rm01" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    PATH="$shim_rm:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" f19-slow >"$out_b_file" 2>&1 &
  local rpid_b=$!

  local ready_b=0 cid_b="" i
  for i in $(seq 1 120); do
    cid_b="$(docker ps -q --no-trunc --filter 'name=^/kx-f19rm01$' | head -n1)"
    if [[ -n "$cid_b" ]] && docker exec "$cid_b" test -f /logs/ready >/dev/null 2>&1; then
      ready_b=1
      break
    fi
    if ! kill -0 "$rpid_b" 2>/dev/null; then
      break
    fi
    sleep 0.5
  done
  expect_code "f19_term_fail_cleanup: reached ready" 1 "$ready_b" "$(cat "$out_b_file")"

  kill -TERM "$rpid_b"
  local rc_b=0
  wait "$rpid_b" || rc_b=$?
  local out_b
  out_b="$(cat "$out_b_file")"

  expect_code "f19_term_fail_cleanup: exits 143 despite failing cleanup" 143 "$rc_b" "$out_b"
  expect_contains "f19_term_fail_cleanup: reports cleanup failure" "$out_b" "failed to remove container"

  # Clean up the intentionally-unremoved container and its runner image.
  if [[ -n "$cid_b" ]]; then
    local img_b
    img_b="$(docker inspect --format '{{.Image}}' "$cid_b" 2>/dev/null || true)"
    docker rm --force --volumes "$cid_b" >/dev/null 2>&1 || true
    [[ -n "$img_b" ]] && docker rmi --no-prune "$img_b" >/dev/null 2>&1 || true
  fi
}

# Council-r1 Item 2 (council-b F3): A build/import that commits the labeled
# image and then exits non-zero still cleans up that image by label in run.sh
# and runner_build_and_export.
test_c2_failed_build_after_image_creation_cleans_up_by_label() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-c2-postfail"
  mkdir -p "$shim"
  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "build" || "\${1:-}" == "import" ]]; then
  "$REAL_DOCKER" "\$@" >/dev/null
  echo "injected failure after image commit" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local before_imgs
  before_imgs="$(complete_listing docker images -aq --no-trunc | sort)"
  local -a extra=()
  local bundle_arg=""
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
    extra=(--images "$BUNDLE_DIR")
    bundle_arg="$BUNDLE_DIR"
  fi

  local out_run rc_run=0
  out_run="$(TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc_run=$?
  expect_code "c2_postfail_run: exits non-zero" 1 "$((rc_run != 0 ? 1 : 0))" "$out_run"
  expect_contains "c2_postfail_run: reports injected error" "$out_run" "injected failure after image commit"
  expect_eq "c2_postfail_run: labeled image cleaned up (docker images -a identical)" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"

  local out_exp rc_exp=0
  out_exp="$(
    PATH="$shim:$PATH" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      outer_env "$2/c2-exp-env"
      runner_build_and_export "$2/c2-exp-out" "$3"
    ' -- "$HARNESS_DIR" "$TEST_DAEMON_DIR/tmp" "$bundle_arg" 2>&1
  )" || rc_exp=$?
  expect_code "c2_postfail_export: exits non-zero" 1 "$((rc_exp != 0 ? 1 : 0))" "$out_exp"
  expect_eq "c2_postfail_export: labeled image cleaned up (docker images -a identical)" "$before_imgs" "$(complete_listing docker images -aq --no-trunc | sort)"
}

# Council-r1 Item 2 (council-b F4): Foreign images with a mismatching build
# label or with no label survive runner_image_cleanup, and the inspect guard
# refuses them even if returned by docker images.
test_c2_image_cleanup_guards_foreign_mismatch_and_unlabeled_images() {
  local my_tok="11112222333344445555666677778888"
  local other_tok="9999aaaabbbbccccddddeeeeffff0000"

  local tiny_dir="$TEST_DAEMON_DIR/tmp/c2-tiny"
  mkdir -p "$tiny_dir"
  echo "tiny" > "$tiny_dir/f.txt"
  tar -C "$tiny_dir" -cf "$tiny_dir/tiny.tar" f.txt

  local own_id diff_id nolabel_id
  own_id="$(docker import --change "LABEL kedgr-examples.harness.build=$my_tok" "$tiny_dir/tiny.tar")"
  diff_id="$(docker import --change "LABEL kedgr-examples.harness.build=$other_tok" "$tiny_dir/tiny.tar" "h1test-c2-diff:1")"
  nolabel_id="$(docker import "$tiny_dir/tiny.tar" "h1test-c2-nolabel:1")"

  # Part 1: Normal cleanup removes own_id and preserves diff_id + nolabel_id.
  local rc_ok=0 out_ok
  out_ok="$(
    bash -eu -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      runner_image_cleanup "$2"
    ' -- "$HARNESS_DIR" "$my_tok" 2>&1
  )" || rc_ok=$?
  expect_code "c2_guard_normal: exits 0" 0 "$rc_ok" "$out_ok"
  expect_code "c2_guard_normal: own image removed" 1 "$(docker image inspect "$own_id" >/dev/null 2>&1 && echo 0 || echo 1)" "$own_id"
  expect_code "c2_guard_normal: mismatch-label image survives" 0 "$(docker image inspect "$diff_id" >/dev/null 2>&1 && echo 0 || echo 1)" "$diff_id"
  expect_code "c2_guard_normal: unlabeled image survives" 0 "$(docker image inspect "$nolabel_id" >/dev/null 2>&1 && echo 0 || echo 1)" "$nolabel_id"

  # Part 2: Force docker images to return both foreign IDs to directly test the
  # inspect token-comparison guard inside runner_image_cleanup.
  local shim_guard="$TEST_DAEMON_DIR/tmp/shim-c2-guard"
  mkdir -p "$shim_guard"
  cat > "$shim_guard/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "images" ]]; then
  printf '%s\n%s\n' "$diff_id" "$nolabel_id"
  exit 0
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim_guard/docker"

  local rc_refuse=0 out_refuse
  out_refuse="$(
    PATH="$shim_guard:$PATH" bash -eu -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      runner_image_cleanup "$2"
    ' -- "$HARNESS_DIR" "$my_tok" 2>&1
  )" || rc_refuse=$?
  expect_code "c2_guard_inspect: refuses foreign images with non-zero exit" 1 "$((rc_refuse != 0 ? 1 : 0))" "$out_refuse"
  expect_contains "c2_guard_inspect: refuses mismatch-label image" "$out_refuse" "refusing to remove image $diff_id"
  expect_contains "c2_guard_inspect: refuses unlabeled image" "$out_refuse" "refusing to remove image $nolabel_id"
  expect_eq "c2_guard_inspect: mismatch tag still points to diff_id" "$diff_id" "$(docker image inspect --format '{{.Id}}' h1test-c2-diff:1)"
  expect_eq "c2_guard_inspect: unlabeled tag still points to nolabel_id" "$nolabel_id" "$(docker image inspect --format '{{.Id}}' h1test-c2-nolabel:1)"

  docker rmi h1test-c2-diff:1 h1test-c2-nolabel:1 >/dev/null 2>&1 || true
}

# F9: Record explicit ready=1, full 64-hex CID, and verify volume removal after SIGTERM.
test_term_to_run_sh_cleans_up_before_exit() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/slow-term.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/ready
sleep 30
EOF
  cat > "$SCENARIOS_TMP/mark-second.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/second-ran
EOF

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" slow-term mark-second >"$TEST_DAEMON_DIR/tmp/term.out" 2>&1 &
  local rpid=$!

  local found_cid="" ready=0 vols="" i
  for i in $(seq 1 60); do
    found_cid="$(docker ps -q --no-trunc --filter 'label=kedgr-examples.harness.token' | head -n1)"
    if [[ -n "$found_cid" ]] && docker exec "$found_cid" test -f /logs/ready >/dev/null 2>&1; then
      ready=1
      vols="$(complete_listing docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$found_cid")"
      break
    fi
    sleep 0.5
  done
  expect_code "term_to_run_sh: explicit readiness reached" 1 "$ready" "$(cat "$TEST_DAEMON_DIR/tmp/term.out")"
  expect_code "term_to_run_sh: full 64-hex cid captured" 1 "$(is_full_cid "$found_cid" && echo 1 || echo 0)" "$found_cid"

  kill -TERM "$rpid"
  local rc=0
  wait "$rpid" || rc=$?

  local remaining vol_all v leftover=""
  remaining="$(complete_listing docker ps -aq --no-trunc --filter "id=$found_cid")"
  vol_all="$(complete_listing docker volume ls -q)"
  while IFS= read -r v; do
    [[ -z "$v" ]] && continue
    grep -Fxq -- "$v" <<< "$vol_all" && leftover="$leftover $v"
  done <<< "$vols"

  expect_code "term_to_run_sh: exits 143" 143 "$rc" "rc=$rc"
  expect_eq "term_to_run_sh: container cleaned up before exit" "" "$remaining"
  expect_eq "term_to_run_sh: volumes cleaned up before exit" "" "$leftover"
  expect_eq "term_to_run_sh: no second scenario ran" "" "$(complete_listing docker ps -aq)"
  expect_not_contains "term_to_run_sh: no PASS mark-second" "$(cat "$TEST_DAEMON_DIR/tmp/term.out")" "mark-second"
}

# F9: Record explicit ready=1, full 64-hex CID, and verify volume removal after SIGINT.
test_int_stops_the_scenario_loop() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/slow-int.sh" <<'EOF'
#!/usr/bin/env bash
touch /logs/ready
sleep 30
EOF
  cat > "$SCENARIOS_TMP/should-not-run.sh" <<'EOF'
#!/usr/bin/env bash
echo "SHOULD_NOT_RUN"
EOF

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")

  set -m
  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_FAILED_LOGS_DIR="$EXPECTED_FAIL_LOGS_DIR" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" slow-int should-not-run >"$TEST_DAEMON_DIR/tmp/int.out" 2>&1 &
  local rpid=$!
  set +m

  local found_cid="" ready=0 vols="" i
  for i in $(seq 1 60); do
    found_cid="$(docker ps -q --no-trunc --filter 'label=kedgr-examples.harness.token' | head -n1)"
    if [[ -n "$found_cid" ]] && docker exec "$found_cid" test -f /logs/ready >/dev/null 2>&1; then
      ready=1
      vols="$(complete_listing docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$found_cid")"
      break
    fi
    sleep 0.5
  done
  expect_code "int_stops_loop: explicit readiness reached" 1 "$ready" "$(cat "$TEST_DAEMON_DIR/tmp/int.out")"
  expect_code "int_stops_loop: full 64-hex cid captured" 1 "$(is_full_cid "$found_cid" && echo 1 || echo 0)" "$found_cid"

  kill -INT "$rpid"
  local rc=0
  wait "$rpid" || rc=$?

  local remaining vol_all v leftover=""
  remaining="$(complete_listing docker ps -aq --no-trunc --filter "id=$found_cid")"
  vol_all="$(complete_listing docker volume ls -q)"
  while IFS= read -r v; do
    [[ -z "$v" ]] && continue
    grep -Fxq -- "$v" <<< "$vol_all" && leftover="$leftover $v"
  done <<< "$vols"

  expect_code "int_stops_loop: exits 130" 130 "$rc" "rc=$rc"
  expect_eq "int_stops_loop: container cleaned up before exit" "" "$remaining"
  expect_eq "int_stops_loop: volumes cleaned up before exit" "" "$leftover"
  expect_not_contains "int_stops_loop: second scenario never started" "$(cat "$TEST_DAEMON_DIR/tmp/int.out")" "should-not-run"
}

# ============================================================================
# Group 3: Three-level nesting, two-server connectivity, L3 container, and
#          complete disjoint subnet listings across L0, L1, and L2 (F7, F10)
# ============================================================================

cidrs_overlap() {
  local a="$1" b="$2"
  awk -v a="$a" -v b="$b" '
    function to_int(ip,    p) {
      split(ip, p, ".")
      return (((p[1]*256 + p[2])*256 + p[3])*256 + p[4])
    }
    function range(cidr, out,    s, ip, bits, host, start) {
      split(cidr, s, "/")
      ip = to_int(s[1])
      bits = s[2] + 0
      host = 2 ^ (32 - bits)
      start = int(ip / host) * host
      out[1] = start
      out[2] = start + host - 1
    }
    BEGIN {
      range(a, ra); range(b, rb)
      if (ra[1] <= rb[2] && rb[1] <= ra[2]) exit 0
      exit 1
    }
  '
}

test_levels_use_disjoint_subnets() {
  # F10: require complete listing for L0 bridge networks.
  local l0_ids l0_nets="" nid line
  l0_ids="$(complete_listing env DOCKER_HOST="$CALLER_HOST" docker network ls -q --filter driver=bridge)"
  while IFS= read -r nid; do
    [[ -z "$nid" ]] && continue
    line="$(complete_listing env DOCKER_HOST="$CALLER_HOST" docker network inspect "$nid" \
      --format 'L0 {{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}')"
    l0_nets="${l0_nets}${line}"$'\n'
  done <<< "$l0_ids"

  mkdir -p "$SCENARIOS_TMP"
  local srv_bundle="$TEST_ROOT/srv-bundle"
  mkdir -p "$srv_bundle/runner"
  cp -- "$BUNDLE_DIR/runner/rootfs.tar" "$srv_bundle/runner/rootfs.tar"
  cp -- "$BUNDLE_DIR/runner/rootfs.sha256" "$srv_bundle/runner/rootfs.sha256"
  if [[ -n "${HARNESS_TEST_SERVER_TAR:-}" ]]; then
    cp -- "$HARNESS_TEST_SERVER_TAR" "$srv_bundle/server.tar"
  fi
  if [[ -n "${HARNESS_TEST_APP_TAR:-}" ]]; then
    cp -- "$HARNESS_TEST_APP_TAR" "$srv_bundle/app.tar"
  fi

  cat > "$SCENARIOS_TMP/check-subnets.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ -f /bundle/server.tar ]]; then
  loaded="$(d load -i /bundle/server.tar)"
  img="$(printf '%s\n' "$loaded" | sed -n 's/^Loaded image: //p' | tail -n1)"
  export HARNESS_SERVER_IMAGE="$img"
fi

# F7: Two fixture servers + two-server reachability + L3 app container
servers_up sub1 sub2

ip1="$(server_ip sub1)"
ip2="$(server_ip sub2)"
[[ -n "$ip1" && -n "$ip2" ]] || die "missing server IPs"

b12="$(server_root sub1 bash -c "exec 3<>/dev/tcp/$ip2/22 && head -c 20 <&3")"
b21="$(server_root sub2 bash -c "exec 3<>/dev/tcp/$ip1/22 && head -c 20 <&3")"
printf 'TCP_1_TO_2=%s\n' "$b12"
printf 'TCP_2_TO_1=%s\n' "$b21"

# F7: Start a Level-3 app container inside sub1 and assert its output
if [[ -f /bundle/app.tar ]]; then
  d exec -i sub1 docker load < /bundle/app.tar >/dev/null
  app_img="alpine:3.20"
else
  app_img="alpine:3.20"
fi
l3_out="$(server_root sub1 docker run --rm "$app_img" echo "L3-APP-OK")"
printf 'L3_OUTPUT=%s\n' "$l3_out"

# F10: Probe both L1 and L2 default address pools with complete listings
d network create l1-pool-probe >/dev/null
server_root sub1 docker network create l2-pool-probe >/dev/null

l1_ids="$(complete_listing d network ls -q --filter driver=bridge)"
while IFS= read -r nid; do
  [[ -z "$nid" ]] && continue
  complete_listing d network inspect "$nid" --format 'L1 {{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'
  printf '\n'
done <<< "$l1_ids"

l2_ids="$(complete_listing server_root sub1 docker network ls -q --filter driver=bridge)"
while IFS= read -r nid; do
  [[ -z "$nid" ]] && continue
  complete_listing server_root sub1 docker network inspect "$nid" --format 'L2 {{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'
  printf '\n'
done <<< "$l2_ids"

who1="$(server_ssh sub1 id -un)"
who2="$(server_ssh sub2 id -un)"
printf 'SSH_USER_1=%s\n' "$who1"
printf 'SSH_USER_2=%s\n' "$who2"

server_destroy sub1
server_destroy sub2
EOF

  local -a extra=()
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" || -n "${HARNESS_TEST_SERVER_TAR:-}" || -n "${HARNESS_TEST_APP_TAR:-}" ]]; then
    extra=(--images "$srv_bundle")
  fi

  local out rc=0
  out="$(
    DOCKER_HOST="$CALLER_HOST" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" check-subnets 2>&1
  )" || rc=$?

  expect_code "levels_use_disjoint_subnets: scenario exits 0" 0 "$rc" "$out"
  expect_contains "levels_use_disjoint_subnets: SSH reaches sub1 as ops" "$out" "SSH_USER_1=ops"
  expect_contains "levels_use_disjoint_subnets: SSH reaches sub2 as ops" "$out" "SSH_USER_2=ops"
  expect_contains "levels_use_disjoint_subnets: sub1 reaches sub2 over TCP" "$out" "TCP_1_TO_2=SSH-2.0-"
  expect_contains "levels_use_disjoint_subnets: sub2 reaches sub1 over TCP" "$out" "TCP_2_TO_1=SSH-2.0-"
  expect_contains "levels_use_disjoint_subnets: L3 app container ran inside sub1" "$out" "L3_OUTPUT=L3-APP-OK"

  local all_lines
  all_lines="$(
    {
      printf '%s\n' "$l0_nets"
      printf '%s\n' "$out" | grep -E '^L[12] ' || true
    } | awk 'NF >= 3 { for (i=3; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) print $1, $2, $i }'
  )"

  local has_l0 has_l1 has_l2
  has_l0="$(printf '%s\n' "$all_lines" | grep -c '^L0 ' || true)"
  has_l1="$(printf '%s\n' "$all_lines" | grep -c '^L1 ' || true)"
  has_l2="$(printf '%s\n' "$all_lines" | grep -c '^L2 ' || true)"
  expect_code "levels_use_disjoint_subnets: observed L0 bridge subnet" 1 "$((has_l0 >= 1 ? 1 : 0))" "$all_lines"
  expect_code "levels_use_disjoint_subnets: observed L1 bridge + servers + pool probe" 1 "$((has_l1 >= 3 ? 1 : 0))" "$all_lines"
  expect_code "levels_use_disjoint_subnets: observed L2 bridge + pool probe" 1 "$((has_l2 >= 2 ? 1 : 0))" "$all_lines"
  expect_contains "levels_use_disjoint_subnets: L1 pool probe observed" "$all_lines" "L1 l1-pool-probe "
  expect_contains "levels_use_disjoint_subnets: L2 pool probe observed" "$all_lines" "L2 l2-pool-probe "

  local overlap=""
  local -a lines=()
  mapfile -t lines <<< "$all_lines"
  local i j lvl_i name_i cidr_i lvl_j name_j cidr_j
  for ((i=0; i<${#lines[@]}; i++)); do
    read -r lvl_i name_i cidr_i <<< "${lines[$i]}"
    for ((j=i+1; j<${#lines[@]}; j++)); do
      read -r lvl_j name_j cidr_j <<< "${lines[$j]}"
      [[ "$lvl_i" == "$lvl_j" ]] && continue
      if cidrs_overlap "$cidr_i" "$cidr_j"; then
        overlap="${overlap}${lvl_i}:${name_i}(${cidr_i}) overlaps ${lvl_j}:${name_j}(${cidr_j}); "
      fi
    done
  done
  expect_eq "levels_use_disjoint_subnets: zero cross-level overlaps" "" "$overlap"
}

# ============================================================================
# Run suite
# ============================================================================

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-testroot.XXXXXX")"
SCENARIOS_TMP="$TEST_ROOT/scenarios"
# F23: Keep expected-failure logs under TEST_ROOT without overwriting any
# caller-configured HARNESS_FAILED_LOGS_DIR (such as CI's artifact directory).
EXPECTED_FAIL_LOGS_DIR="$TEST_ROOT/expected-failed-logs"
mkdir -p "$EXPECTED_FAIL_LOGS_DIR"
# shellcheck disable=SC2031 # subshell overrides in individual tests are intentional
expect_eq "f23_suite_init: caller HARNESS_FAILED_LOGS_DIR preserved" "$CALLER_FAILED_LOGS_DIR" "${HARNESS_FAILED_LOGS_DIR:-}"

test_run_sh_refuses_an_empty_docker_host
test_a_forced_run_id_with_two_scenarios_is_refused
test_ssh_wrapper_uses_only_the_run_config
test_f15_server_readiness_probe_timeout_bounds_stalled_probe

if ! test_daemon_supported; then
  echo "SKIP: disposable-daemon tests require Linux (Docker Desktop does not support bind-mounted Unix sockets across the VM boundary)"
  finish
  exit $?
fi

[[ -n "$CALLER_HOST" ]] || die "DOCKER_HOST must be set to run ownership tests"

# F2: Establish private Docker client environment in the test process before first Docker call.
if declare -F test_env_init >/dev/null 2>&1; then
  test_env_init "$TEST_ROOT/test-client"
fi

BUNDLE_DIR="$TEST_ROOT/bundle"
prepare_rootfs_bundle "$BUNDLE_DIR"

if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
  test_daemon_start --offline >/dev/null
else
  test_daemon_start >/dev/null
fi
disp_host="$TEST_DAEMON_HOST"

mkdir -p "$TEST_DAEMON_DIR/tmp/bundle" "$TEST_DAEMON_DIR/tmp/scenarios"
cp -r "$BUNDLE_DIR/." "$TEST_DAEMON_DIR/tmp/bundle/"
BUNDLE_DIR="$TEST_DAEMON_DIR/tmp/bundle"
SCENARIOS_TMP="$TEST_DAEMON_DIR/tmp/scenarios"

export DOCKER_HOST="$disp_host"

# F2: Verify the test process is talking to the disposable daemon before creating any fixtures.
if [[ -n "${TEST_DAEMON_ID:-}" ]]; then
  actual_id="$(docker info --format '{{.ID}}')"
  expect_eq "f2_disposable_identity: test process talks to disposable daemon" "$TEST_DAEMON_ID" "$actual_id"
  [[ "$actual_id" == "$TEST_DAEMON_ID" ]] || die "refusing to create fixtures: daemon ID mismatch ($actual_id != $TEST_DAEMON_ID)"
fi

test_cold_start_builds_runner_on_empty_disposable_daemon
test_f12_existing_images_and_two_runs_images_a
test_f12_image_inspect_or_rmi_failure_fails_run
test_f13_concurrent_invocations_preserve_each_others_image
test_rejects_unsafe_harness_run_id
test_f2_private_test_env_ignores_context
test_f3_disposable_daemon_cleans_up_when_start_fails
test_f4_cleanup_never_deletes_inherited_run_base_dir
test_f5_term_during_inflight_create_cleans_up
test_f5_repeated_signals_during_cleanup_finish_cleanup
test_f5_stalled_create_bounds_wait_and_reconciles
test_c1_term_in_handoff_window_cleans_up
test_c1_term_in_readiness_to_exec_window_cleans_up
test_c1_sigkilled_child_mid_cleanup_reconciled_by_parent
test_c1_diagnostic_budget_bounds_cumulative_log_copies
test_c2r2_failed_child_fallback_listing_reconciled_by_parent
test_f17_large_listing_finds_owned_container_without_sigpipe
test_f19_term_during_build_and_term_with_failing_cleanup_exit_143
test_c2_failed_build_after_image_creation_cleans_up_by_label
test_c2_image_cleanup_guards_foreign_mismatch_and_unlabeled_images
test_f6_scenario_exiting_137_runs_next_scenario
test_f8_failed_run_preserves_logs_and_prints_path
test_f8_unusable_failed_logs_dir_still_removes_container_and_volume
test_f8_fifo_and_symlink_in_logs_do_not_hang_or_clobber
test_f16_export_cleans_up_runner_image_on_success_and_failure
test_f14_daemon_stop_traps_and_readiness_timeout
test_runner_rootfs_export_writes_verified_tar_and_cleans_up
test_refuses_an_existing_container_name
test_simultaneous_claims_have_one_winner
test_a_failure_right_after_the_create_still_cleans_up
test_a_failed_listing_during_cleanup_still_cleans_up_and_fails
test_cleanup_removes_only_this_run_and_adds_one_container
test_a_lost_cid_file_is_covered_by_name_and_token
test_a_failed_cleanup_fails_the_run
test_two_scenarios_get_two_daemons
test_a_failed_scenario_is_cleaned_up_and_the_next_still_runs
test_the_outer_docker_calls_use_a_private_config
test_internet_build_refuses_missing_buildx_and_names_images_flag
test_a_tagged_archive_in_place_of_the_rootfs_moves_no_tag
test_the_callers_daemon_sees_no_load_pull_tag_or_tagged_build
test_term_to_run_sh_cleans_up_before_exit
test_int_stops_the_scenario_loop

# Stop disposable daemon before the 3-level test so at most one nested run is active.
BUNDLE_SAVE="$TEST_ROOT/bundle-keep"
mkdir -p "$BUNDLE_SAVE"
cp -r "$BUNDLE_DIR/." "$BUNDLE_SAVE/"
BUNDLE_DIR="$BUNDLE_SAVE"
SCENARIOS_TMP="$TEST_ROOT/scenarios-subnets"
test_daemon_stop
export DOCKER_HOST="$CALLER_HOST"

test_levels_use_disjoint_subnets

finish
