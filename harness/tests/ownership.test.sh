#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
export REPO_ROOT
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

# Fail immediately if core H1 files do not exist yet (tests-first red check).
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
REAL_DOCKER="$(command -v docker)"

# Helpers for disposable-daemon fixtures and assertions.
TEST_ROOT=""
BUNDLE_DIR=""
SCENARIOS_TMP=""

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
    local id
    id="$(
      DOCKER_HOST="$CALLER_HOST" outer_env "$TEST_ROOT/export-env"
      DOCKER_HOST="$CALLER_HOST" runner_image
    )"
    (
      DOCKER_HOST="$CALLER_HOST" outer_env "$TEST_ROOT/export-env"
      runner_rootfs_export "$id" "$out"
    )
  fi
}

run_args_for_mode() {
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
    printf '%s\n' "--images" "$BUNDLE_DIR"
  fi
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

# ============================================================================
# Group 2: Tests on the disposable daemon (Linux only; skipped on Docker Desktop)
# ============================================================================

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
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_RUN_ID=kx-taken000 bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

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

  docker rm --force --volumes "$winner_cid" >/dev/null
}

test_a_failure_right_after_the_create_still_cleans_up() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-after-create"
  local state="$TEST_DAEMON_DIR/tmp/after-create.state"
  local cid_copy="$TEST_DAEMON_DIR/tmp/after-create.cid"
  mkdir -p "$shim"
  rm -f "$state" "$cid_copy"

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
  echo "1" > "$state"
  exit \$rc
fi
if [[ -f "$state" && "\${1:-}" == "exec" ]]; then
  echo "injected failure right after create" >&2
  exit 1
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_DOCKERD_TIMEOUT=2 PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "failure_after_create: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  local cid=""
  [[ -s "$cid_copy" ]] && cid="$(cat "$cid_copy")"
  expect_code "failure_after_create: cid was recorded" 1 "$(( ${#cid} > 0 ? 1 : 0 ))" "$cid"
  local insp_rc=0
  docker inspect "$cid" >/dev/null 2>&1 || insp_rc=$?
  expect_code "failure_after_create: container cleaned up" 1 "$((insp_rc != 0 ? 1 : 0))" "cid=$cid"
}

test_a_failed_listing_right_after_the_create_still_cleans_up() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-fail-list"
  local state="$TEST_DAEMON_DIR/tmp/fail-list.state"
  local cid_copy="$TEST_DAEMON_DIR/tmp/fail-list.cid"
  mkdir -p "$shim"
  rm -f "$state" "$cid_copy"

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
  echo "fail" > "$state"
  exit \$rc
fi
if [[ "\${1:-}" == "rm" ]]; then
  rm -f "$state"
  exec "$REAL_DOCKER" "\$@"
fi
if [[ -f "$state" ]]; then
  case "\${1:-}" in
    ps|inspect|volume|exec)
      echo "injected listing failure" >&2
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
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_DOCKERD_TIMEOUT=2 PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "failed_listing_after_create: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  local cid=""
  [[ -s "$cid_copy" ]] && cid="$(cat "$cid_copy")"
  expect_code "failed_listing_after_create: cid was recorded" 1 "$(( ${#cid} > 0 ? 1 : 0 ))" "$cid"
  local insp_rc=0
  docker inspect "$cid" >/dev/null 2>&1 || insp_rc=$?
  expect_code "failed_listing_after_create: container gone" 1 "$((insp_rc != 0 ? 1 : 0))" "cid=$cid"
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
  expect_code "keep_run_B: container exists" 1 "$(( ${#cid_b} > 0 ? 1 : 0 ))" "$out_b"
  vols_b="$(complete_listing docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$cid_b" | grep -v '^$' | sort)"

  # Check a_run_adds_one_container_and_nothing_named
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

  # Run A to completion; B must survive by exact ID and volume names, A must be gone
  local out_a rc_a=0
  out_a="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_RUN_ID=kx-runa0001 bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc_a=$?
  expect_code "cleanup_only_this_run: run A exits 0" 0 "$rc_a" "$out_a"

  expect_eq "cleanup_only_this_run: A is gone" "" "$(complete_listing docker ps -aq --no-trunc --filter 'name=^/kx-runa0001$')"
  expect_eq "cleanup_only_this_run: B survives by ID" "$cid_b" "$(complete_listing docker ps -aq --no-trunc --filter "id=$cid_b")"
  local after_vol
  after_vol="$(complete_listing docker volume ls -q | sort)"
  expect_eq "cleanup_only_this_run: B volumes survive and A volumes gone" "$during_vol" "$after_vol"

  # Clean up kept run B
  docker rm --force --volumes "$cid_b" >/dev/null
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
  docker rmi "$other_img" >/dev/null 2>&1 || true
}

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
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" PATH="$shim:$PATH" bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  local cid=""
  [[ -s "$cid_copy" ]] && cid="$(cat "$cid_copy")"
  expect_code "failed_cleanup: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "failed_cleanup: prints container ID" "$out" "$cid"

  [[ -n "$cid" ]] && docker rm --force --volumes "$cid" >/dev/null 2>&1 || true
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
  local n1 n2
  n1="$(printf '%s\n' "$run_names" | sed -n '1p')"
  n2="$(printf '%s\n' "$run_names" | sed -n '2p')"
  local distinct=0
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
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" fails noop 2>&1)" || rc=$?

  expect_code "failed_scenario_next_runs: exits 1" 1 "$rc" "$out"
  expect_contains "failed_scenario_next_runs: prints failed line" "$out" "FAIL fails"
  expect_contains "failed_scenario_next_runs: prints passed line" "$out" "PASS noop"
  local order
  order="$(grep -E '^(run |rm )' "$log" | awk '{print $1}' | tr '\n' ',')"
  expect_eq "failed_scenario_next_runs: rm before second run" "run,rm,run,rm," "$order"
  expect_eq "failed_scenario_next_runs: no containers left" "" "$(complete_listing docker ps -aq)"
}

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
printf 'HOST=%s CFG=%s CMD=%s\n' "\${DOCKER_HOST:-}" "\${DOCKER_CONFIG:-}" "\$*" >> "$log"
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HOME="$sent_home" PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "private_config: exits 0" 0 "$rc" "$out"
  expect_code "private_config: sentinel cred helper not called" 0 "$([[ -f "$marker" ]] && echo 1 || echo 0)" "$out"
  local sha_after
  sha_after="$(sha256sum "$sent_home/.docker/config.json" | awk '{print $1}')"
  expect_eq "private_config: sentinel config.json untouched" "$sha_before" "$sha_after"
  expect_not_contains "private_config: never uses sentinel HOME/.docker" "$(cat "$log")" "$sent_home/.docker"
  expect_contains "private_config: keeps caller DOCKER_HOST" "$(cat "$log")" "HOST=$DOCKER_HOST "
}

test_builder_falls_back_when_buildkit_exported_without_buildx() {
  local shim="$TEST_DAEMON_DIR/tmp/shim-nobuildx"
  local log="$TEST_DAEMON_DIR/tmp/nobuildx.log"
  mkdir -p "$shim"
  : > "$log"

  cat > "$shim/docker" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "buildx" ]]; then
  echo "docker: unknown command: docker buildx" >&2
  exit 1
fi
if [[ "\${1:-}" == "build" ]]; then
  printf 'BUILDKIT=%s\n' "\${DOCKER_BUILDKIT:-<unset>}" >> "$log"
  if [[ "\${DOCKER_BUILDKIT:-}" == "1" ]]; then
    echo "ERROR: BuildKit is enabled but the buildx component is missing or broken." >&2
    exit 1
  fi
fi
exec "$REAL_DOCKER" "\$@"
EOF
  chmod +x "$shim/docker"

  local -a extra=()
  [[ -n "${HARNESS_TEST_ROOTFS:-}" ]] && extra=(--images "$BUNDLE_DIR")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" DOCKER_BUILDKIT=1 PATH="$shim:$PATH" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" noop 2>&1)" || rc=$?

  expect_code "builder_fallback: exits 0 with DOCKER_BUILDKIT=1 exported" 0 "$rc" "$out"
  expect_contains "builder_fallback: fell back to DOCKER_BUILDKIT=0" "$(cat "$log")" "BUILDKIT=0"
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
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" bash "$HARNESS_DIR/run.sh" --images "$bad_bundle" noop 2>&1)" || rc=$?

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

  local calls
  calls="$(cat "$log")"
  expect_not_contains "no_load_pull_tag: no load" "$calls" $'\nload '
  expect_not_contains "no_load_pull_tag: no import" "$calls" $'\nimport '
  expect_not_contains "no_load_pull_tag: no pull" "$calls" $'\npull '
  expect_not_contains "no_load_pull_tag: no tag" "$calls" $'\ntag '
  local bad_sub
  bad_sub="$(grep -E '^(load|import|pull|tag) |^build .* (-t|--tag)(=| )' "$log" || true)"
  expect_eq "no_load_pull_tag: no forbidden command or tagged build" "" "$bad_sub"
}

test_term_to_run_sh_cleans_up_before_exit() {
  mkdir -p "$SCENARIOS_TMP"
  local ready_file="$TEST_DAEMON_DIR/tmp/term-ready"
  local second_file="$TEST_DAEMON_DIR/tmp/term-second"
  rm -f "$ready_file" "$second_file"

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

  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" slow-term mark-second >"$TEST_DAEMON_DIR/tmp/term.out" 2>&1 &
  local rpid=$!

  local found_cid=""
  local i
  for i in $(seq 1 60); do
    found_cid="$(docker ps -q --filter 'label=kedgr-examples.harness.token' | head -n1)"
    if [[ -n "$found_cid" ]] && docker exec "$found_cid" test -f /logs/ready >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done
  expect_code "term_to_run_sh: container reached ready" 1 "$(( ${#found_cid} > 0 ? 1 : 0 ))" "$(cat "$TEST_DAEMON_DIR/tmp/term.out")"

  kill -TERM "$rpid"
  local rc=0
  wait "$rpid" || rc=$?

  # Immediately after wait returns, container must ALREADY be gone!
  local remaining
  remaining="$(complete_listing docker ps -aq --no-trunc --filter "id=$found_cid")"
  expect_code "term_to_run_sh: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "rc=$rc"
  expect_eq "term_to_run_sh: container cleaned up before exit" "" "$remaining"
  expect_eq "term_to_run_sh: no second scenario ran" "" "$(complete_listing docker ps -aq)"
  expect_not_contains "term_to_run_sh: no PASS mark-second" "$(cat "$TEST_DAEMON_DIR/tmp/term.out")" "mark-second"
}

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

  # Enable job control briefly so the backgrounded run.sh inherits SIG_DFL for SIGINT
  # (non-interactive bash otherwise sets SIGINT to SIG_IGN on `&` jobs, which POSIX
  # forbids a non-interactive child from trapping).
  set -m
  TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" slow-int should-not-run >"$TEST_DAEMON_DIR/tmp/int.out" 2>&1 &
  local rpid=$!
  set +m

  local found_cid=""
  local i
  for i in $(seq 1 60); do
    found_cid="$(docker ps -q --filter 'label=kedgr-examples.harness.token' | head -n1)"
    if [[ -n "$found_cid" ]] && docker exec "$found_cid" test -f /logs/ready >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done
  expect_code "int_stops_loop: container reached ready" 1 "$(( ${#found_cid} > 0 ? 1 : 0 ))" "$(cat "$TEST_DAEMON_DIR/tmp/int.out")"

  kill -INT "$rpid"
  local rc=0
  wait "$rpid" || rc=$?

  local remaining
  remaining="$(complete_listing docker ps -aq --no-trunc --filter "id=$found_cid")"
  expect_code "int_stops_loop: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "rc=$rc"
  expect_eq "int_stops_loop: container cleaned up before exit" "" "$remaining"
  expect_not_contains "int_stops_loop: second scenario never started" "$(cat "$TEST_DAEMON_DIR/tmp/int.out")" "should-not-run"
}

# ============================================================================
# Group 3: Three-level disjoint subnets check (runs alone on caller's daemon)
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
  # Collect L0 subnets on caller's daemon
  local l0_nets
  l0_nets="$(
    for nid in $(DOCKER_HOST="$CALLER_HOST" docker network ls -q --filter driver=bridge); do
      DOCKER_HOST="$CALLER_HOST" docker network inspect "$nid" \
        --format 'L0 {{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'
    done
  )"

  mkdir -p "$SCENARIOS_TMP"
  local subnet_out="$TEST_ROOT/subnets.out"
  rm -f "$subnet_out"

  local srv_bundle="$TEST_ROOT/srv-bundle"
  mkdir -p "$srv_bundle/runner"
  cp -- "$BUNDLE_DIR/runner/rootfs.tar" "$srv_bundle/runner/rootfs.tar"
  cp -- "$BUNDLE_DIR/runner/rootfs.sha256" "$srv_bundle/runner/rootfs.sha256"
  if [[ -n "${HARNESS_TEST_SERVER_TAR:-}" ]]; then
    cp -- "$HARNESS_TEST_SERVER_TAR" "$srv_bundle/server.tar"
  fi

  cat > "$SCENARIOS_TMP/check-subnets.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ -f /bundle/server.tar ]]; then
  loaded="$(d load -i /bundle/server.tar)"
  img="$(printf '%s\n' "$loaded" | sed -n 's/^Loaded image: //p' | tail -n1)"
  export HARNESS_SERVER_IMAGE="$img"
fi

server_start sub1

# Trigger L2 default-address-pools by creating a bridge network inside sub1
server_root sub1 docker network create l2-pool-probe >/dev/null

# Print L1 networks
for nid in $(d network ls -q --filter driver=bridge); do
  d network inspect "$nid" --format 'L1 {{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'
done

# Print L2 networks inside sub1
for nid in $(server_root sub1 docker network ls -q --filter driver=bridge); do
  server_root sub1 docker network inspect "$nid" --format 'L2 {{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'
done

# Verify SSH wrapper works against sub1
who="$(server_ssh sub1 id -un)"
printf 'SSH_USER=%s\n' "$who"

server_destroy sub1
EOF

  local -a extra=()
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" || -n "${HARNESS_TEST_SERVER_TAR:-}" ]]; then
    extra=(--images "$srv_bundle")
  fi

  local out rc=0
  out="$(
    DOCKER_HOST="$CALLER_HOST" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${extra[@]}" check-subnets 2>&1
  )" || rc=$?

  expect_code "levels_use_disjoint_subnets: scenario exits 0" 0 "$rc" "$out"
  expect_contains "levels_use_disjoint_subnets: SSH reaches sub1 as ops" "$out" "SSH_USER=ops"

  local all_lines
  all_lines="$(
    {
      printf '%s\n' "$l0_nets"
      printf '%s\n' "$out" | grep -E '^L[12] ' || true
    } | awk 'NF >= 3 { for (i=3; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) print $1, $2, $i }'
  )"

  local has_l1 has_l2
  has_l1="$(printf '%s\n' "$all_lines" | grep -c '^L1 ' || true)"
  has_l2="$(printf '%s\n' "$all_lines" | grep -c '^L2 ' || true)"
  expect_code "levels_use_disjoint_subnets: observed L1 subnets" 1 "$((has_l1 >= 2 ? 1 : 0))" "$all_lines"
  expect_code "levels_use_disjoint_subnets: observed L2 subnets" 1 "$((has_l2 >= 2 ? 1 : 0))" "$all_lines"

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

test_run_sh_refuses_an_empty_docker_host
test_a_forced_run_id_with_two_scenarios_is_refused
test_ssh_wrapper_uses_only_the_run_config

if ! test_daemon_supported; then
  echo "SKIP: disposable-daemon tests require Linux (Docker Desktop does not support bind-mounted Unix sockets across the VM boundary)"
  finish
  exit $?
fi

[[ -n "$CALLER_HOST" ]] || die "DOCKER_HOST must be set to run ownership tests"

BUNDLE_DIR="$TEST_ROOT/bundle"
prepare_rootfs_bundle "$BUNDLE_DIR"

# Start disposable daemon directly (not in a subshell) so TEST_DAEMON_* stay in this shell for cleanup.
if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
  test_daemon_start --offline >/dev/null
else
  test_daemon_start >/dev/null
fi
disp_host="$TEST_DAEMON_HOST"

# Put test bundle and scenarios under TEST_DAEMON_DIR so bind mounts resolve inside disposable daemon
mkdir -p "$TEST_DAEMON_DIR/tmp/bundle" "$TEST_DAEMON_DIR/tmp/scenarios"
cp -r "$BUNDLE_DIR/." "$TEST_DAEMON_DIR/tmp/bundle/"
BUNDLE_DIR="$TEST_DAEMON_DIR/tmp/bundle"
SCENARIOS_TMP="$TEST_DAEMON_DIR/tmp/scenarios"

export DOCKER_HOST="$disp_host"

test_cold_start_builds_runner_on_empty_disposable_daemon
test_runner_rootfs_export_writes_verified_tar_and_cleans_up
test_refuses_an_existing_container_name
test_simultaneous_claims_have_one_winner
test_a_failure_right_after_the_create_still_cleans_up
test_a_failed_listing_right_after_the_create_still_cleans_up
test_cleanup_removes_only_this_run_and_adds_one_container
test_a_lost_cid_file_is_covered_by_name_and_token
test_a_failed_cleanup_fails_the_run
test_two_scenarios_get_two_daemons
test_a_failed_scenario_is_cleaned_up_and_the_next_still_runs
test_the_outer_docker_calls_use_a_private_config
test_builder_falls_back_when_buildkit_exported_without_buildx
test_a_tagged_archive_in_place_of_the_rootfs_moves_no_tag
test_the_callers_daemon_sees_no_load_pull_tag_or_tagged_build
test_term_to_run_sh_cleans_up_before_exit
test_int_stops_the_scenario_loop

# Stop disposable daemon before the 3-level subnet test so at most one nested run is active.
BUNDLE_SAVE="$TEST_ROOT/bundle-keep"
mkdir -p "$BUNDLE_SAVE"
cp -r "$BUNDLE_DIR/." "$BUNDLE_SAVE/"
BUNDLE_DIR="$BUNDLE_SAVE"
SCENARIOS_TMP="$TEST_ROOT/scenarios-subnets"
test_daemon_stop
export DOCKER_HOST="$CALLER_HOST"

test_levels_use_disjoint_subnets

finish
