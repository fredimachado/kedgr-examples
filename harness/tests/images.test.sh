#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
export REPO_ROOT
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

for req in lib.sh outer.sh inner.sh run.sh servers.sh images.sh manifest.sh kedgr.sh; do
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

test_cleanup() {
  local st=$?
  test_daemon_stop || true
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap test_cleanup EXIT

test_deploy_image_names_a_missing_version() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/img-missing-ver.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
registry_start

# Push a tiny image as fredimachado/todo-api:v1 only.
tdir="/harness/home/tiny-v1"
mkdir -p "$tdir"
echo v1 > "$tdir/f"
tar -C "$tdir" -cf "$tdir/t.tar" f
id="$(d import "$tdir/t.tar")"
d tag "$id" "$REG/fredimachado/todo-api:v1"
d push "$REG/fredimachado/todo-api:v1" >/dev/null

cfg="/harness/home/fake-cfg.json"
log="/harness/home/fake-kedgr.log"
: > "$log"
cat > "$cfg" <<'JSON'
{
  "project": "todo",
  "network": "",
  "apps": {
    "api": {
      "kind": "image",
      "image": "127.0.0.1:5000/fredimachado/todo-api"
    }
  }
}
JSON
fake="/harness/home/fake-kedgr"
cat > "$fake" <<SH
#!/usr/bin/env bash
if [[ "\${1:-}" == "config" && "\${2:-}" == "show" ]]; then
  cat "$cfg"
  exit 0
fi
printf '%s\n' "\$*" >> "$log"
printf '{"state":"succeeded"}\n'
SH
chmod +x "$fake"
export KEDGR="$fake"

out1="$(deploy_image todo dev /harness/home api v1)"
expect_contains "deploy_image v1 reaches fake" "$out1" "succeeded"
expect_contains "deploy_image v1 logged deploy" "$(cat "$log")" "deploy api --version v1"

: > "$log"
out2="" rc2=0
out2="$(deploy_image todo dev /harness/home api v2 2>&1)" || rc2=$?
expect_code "deploy_image v2 fails" 1 "$((rc2 != 0 ? 1 : 0))" "$out2"
expect_contains "deploy_image v2 names missing ref" "$out2" "fredimachado/todo-api:v2"
expect_not_contains "deploy_image v2 never calls deploy" "$(cat "$log")" "deploy"
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" img-missing-ver 2>&1)" || rc=$?
  expect_code "deploy_image_names_a_missing_version: scenario exits 0" 0 "$rc" "$out"
}

test_deploy_compose_names_a_missing_reference() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/compose-missing-ref.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
registry_start

tdir="/harness/home/tiny-pg"
mkdir -p "$tdir"
echo pg > "$tdir/f"
tar -C "$tdir" -cf "$tdir/t.tar" f
id="$(d import "$tdir/t.tar")"
d tag "$id" "$REG/library/postgres:17-alpine"
d push "$REG/library/postgres:17-alpine" >/dev/null

mdir="/harness/home/cdir"
mkdir -p "$mdir/deploy"
cat > "$mdir/deploy/postgres.yml" <<'YML'
services:
  postgres:
    image: postgres:17.2-alpine
    environment:
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
YML

cfg="/harness/home/fake-cfg.json"
log="/harness/home/fake-kedgr.log"
: > "$log"
cat > "$cfg" <<'JSON'
{
  "project": "todo",
  "network": "",
  "apps": {
    "postgres": {
      "kind": "compose",
      "file": "deploy/postgres.yml",
      "env": {
        "plain": {"POSTGRES_DB": "todo"},
        "secret": ["POSTGRES_PASSWORD"]
      }
    }
  }
}
JSON
fake="/harness/home/fake-kedgr"
cat > "$fake" <<SH
#!/usr/bin/env bash
if [[ "\${1:-}" == "config" && "\${2:-}" == "show" ]]; then
  cat "$cfg"
  exit 0
fi
printf '%s\n' "\$*" >> "$log"
printf '{"state":"succeeded"}\n'
SH
chmod +x "$fake"
export KEDGR="$fake"

out="" rc=0
out="$(deploy_compose todo dev "$mdir" postgres 2>&1)" || rc=$?
expect_code "deploy_compose missing ref fails" 1 "$((rc != 0 ? 1 : 0))" "$out"
expect_contains "deploy_compose missing ref names library/postgres:17.2-alpine" "$out" "library/postgres:17.2-alpine"
expect_eq "deploy_compose missing ref never calls deploy" "" "$(cat "$log")"
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" compose-missing-ref 2>&1)" || rc=$?
  expect_code "deploy_compose_names_a_missing_reference: scenario exits 0" 0 "$rc" "$out"
}

test_deploy_compose_resolves_a_variable_from_env_plain() {
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/compose-env-plain.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
registry_start

bdir="/harness/home/local-y"
mkdir -p "$bdir"
printf 'FROM scratch\nCOPY f /f\n' > "$bdir/Dockerfile"
echo y > "$bdir/f"
d build -q -t "$REG/x/y:v8" "$bdir" >/dev/null
d push "$REG/x/y:v8" >/dev/null

mdir="/harness/home/ydir"
mkdir -p "$mdir/deploy"
cat > "$mdir/deploy/recv.yml" <<'YML'
services:
  recv:
    image: 127.0.0.1:5000/x/y:${Y_VERSION}
YML

cfg="/harness/home/fake-cfg.json"
log="/harness/home/fake-kedgr.log"
: > "$log"
fake="/harness/home/fake-kedgr"
cat > "$fake" <<SH
#!/usr/bin/env bash
if [[ "\${1:-}" == "config" && "\${2:-}" == "show" ]]; then
  cat "$cfg"
  exit 0
fi
printf '%s\n' "\$*" >> "$log"
printf '{"state":"succeeded"}\n'
SH
chmod +x "$fake"
export KEDGR="$fake"

# 1. Y_VERSION=v9 in env.plain, only v8 in registry -> dies naming x/y:v9
cat > "$cfg" <<'JSON'
{
  "project": "ops",
  "network": "ops-net",
  "apps": {
    "recv": {
      "kind": "compose",
      "file": "deploy/recv.yml",
      "env": {
        "plain": {"Y_VERSION": "v9"}
      }
    }
  }
}
JSON
out1="" rc1=0
out1="$(deploy_compose ops prod "$mdir" recv 2>&1)" || rc1=$?
expect_code "compose_env_plain v9 missing: fails" 1 "$((rc1 != 0 ? 1 : 0))" "$out1"
expect_contains "compose_env_plain v9 missing: names x/y:v9" "$out1" "x/y:v9"
expect_eq "compose_env_plain v9 missing: no deploy" "" "$(cat "$log")"

# 2. Push v9 -> passes
d tag "$REG/x/y:v8" "$REG/x/y:v9"
d push "$REG/x/y:v9" >/dev/null
out2="$(deploy_compose ops prod "$mdir" recv)"
expect_contains "compose_env_plain v9 present: reaches deploy" "$out2" "succeeded"
expect_contains "compose_env_plain v9 present: logged deploy" "$(cat "$log")" "deploy recv"

# 3. Unset Y_VERSION -> dies naming unresolved reference
: > "$log"
cat > "$cfg" <<'JSON'
{
  "project": "ops",
  "network": "ops-net",
  "apps": {
    "recv": {
      "kind": "compose",
      "file": "deploy/recv.yml",
      "env": {}
    }
  }
}
JSON
out3="" rc3=0
out3="$(deploy_compose ops prod "$mdir" recv 2>&1)" || rc3=$?
expect_code "compose_env_plain unset var: fails" 1 "$((rc3 != 0 ? 1 : 0))" "$out3"
expect_contains "compose_env_plain unset var: names Y_VERSION or unresolved ref" "$out3" "Y_VERSION"
expect_eq "compose_env_plain unset var: no deploy" "" "$(cat "$log")"
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" compose-env-plain 2>&1)" || rc=$?
  expect_code "deploy_compose_resolves_a_variable_from_env_plain: scenario exits 0" 0 "$rc" "$out"
}

if ! test_daemon_supported; then
  echo "SKIP: images.test.sh requires Linux disposable daemon (skipped on Docker Desktop)"
  finish
  exit $?
fi

[[ -n "$CALLER_HOST" ]] || die "DOCKER_HOST must be set to run images tests"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-images-test.XXXXXX")"
test_env_init "$TEST_ROOT/test-client"
test_daemon_start >/dev/null
SCENARIOS_TMP="$TEST_DAEMON_DIR/tmp/scenarios"
export DOCKER_HOST="$TEST_DAEMON_HOST"

test_deploy_image_names_a_missing_version
test_deploy_compose_names_a_missing_reference
test_deploy_compose_resolves_a_variable_from_env_plain

finish
