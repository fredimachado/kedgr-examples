#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
export REPO_ROOT
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

for req in lib.sh outer.sh inner.sh run.sh servers.sh images.sh; do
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
TEST_ROOT=""
SCENARIOS_TMP=""
TEST_BUNDLE=""

test_cleanup() {
  local st=$?
  test_daemon_stop || true
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap test_cleanup EXIT

test_peek_start_returns_only_after_health_answers() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/peek-health.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
EOF
  cat > "$SCENARIOS_TMP/peek-health.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
images_ready peek-health

servers_up p1
server_root p1 docker network create peek-net >/dev/null

# Start a tiny HTTP server on peek-net that answers /health only after a 2s delay.
server_root p1 docker run -d --name api-web --network peek-net --entrypoint sh alpine/socat \
  -c 'printf "#!/bin/sh\nprintf \"HTTP/1.1 200 OK\\r\\nContent-Length: 2\\r\\nConnection: close\\r\\n\\r\\nok\"\n" > /reply.sh; chmod +x /reply.sh; sleep 2; exec socat TCP-LISTEN:8080,fork,reuseaddr EXEC:/reply.sh' >/dev/null

peek_id="$(peek_start p1 peek-net api-web:8080)"
expect_code "peek_start: returned non-empty ID" 1 "$([[ -n "$peek_id" ]] && echo 1 || echo 0)" "$peek_id"
health="$(server_ssh p1 curl -fsS http://127.0.0.1:8080/health)"
expect_eq "peek_start: /health answers ok immediately after return" "ok" "$health"
peek_stop p1 "$peek_id"

server_destroy p1
finish
EOF

  local -a img_args=()
  [[ -n "${TEST_BUNDLE:-}" ]] && img_args=(--images "$TEST_BUNDLE")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${img_args[@]}" peek-health 2>&1)" || rc=$?
  expect_code "peek_start_returns_only_after_health_answers: scenario exits 0" 0 "$rc" "$out"
}

test_peek_start_dies_when_the_forward_exits() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/peek-bad-opt.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
EOF
  cat > "$SCENARIOS_TMP/peek-bad-opt.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
images_ready peek-bad-opt

servers_up p1
server_root p1 docker network create peek-net >/dev/null

# Bad socat option makes container exit -> peek_start must die (not return success).
bad_out="" bad_rc=0
bad_out="$(PEEK_SOCAT_LISTEN="TCP-LISTEN:8080,no-such-option" peek_start p1 peek-net api-web:8080 2>&1)" || bad_rc=$?
expect_code "peek_start bad option: dies non-zero" 1 "$((bad_rc != 0 ? 1 : 0))" "$bad_out"

server_destroy p1
finish
EOF

  local -a img_args=()
  [[ -n "${TEST_BUNDLE:-}" ]] && img_args=(--images "$TEST_BUNDLE")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${img_args[@]}" peek-bad-opt 2>&1)" || rc=$?
  expect_code "peek_start_dies_when_the_forward_exits: scenario exits 0" 0 "$rc" "$out"
}

if ! test_daemon_supported; then
  echo "SKIP: peek.test.sh requires Linux disposable daemon (skipped on Docker Desktop)"
  finish
  exit $?
fi

[[ -n "$CALLER_HOST" ]] || die "DOCKER_HOST must be set to run peek tests"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-peek-test.XXXXXX")"
test_env_init "$TEST_ROOT/test-client"
test_daemon_start >/dev/null
SCENARIOS_TMP="$TEST_DAEMON_DIR/tmp/scenarios"
if [[ -n "${HARNESS_TEST_BUNDLE:-}" && -d "$HARNESS_TEST_BUNDLE" ]]; then
  TEST_BUNDLE="$TEST_DAEMON_DIR/tmp/peek-bundle"
  cp -R -- "$HARNESS_TEST_BUNDLE" "$TEST_BUNDLE"
fi
export DOCKER_HOST="$TEST_DAEMON_HOST"

test_peek_start_returns_only_after_health_answers
test_peek_start_dies_when_the_forward_exits

finish
