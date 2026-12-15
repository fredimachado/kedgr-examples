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
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-images-test.XXXXXX")"
SCENARIOS_TMP=""
TEST_BUNDLE=""

to_file_url() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    printf 'file:///%s\n' "$(cygpath -m "$p")"
  else
    printf 'file://%s\n' "$p"
  fi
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

test_save_flag_validation() {
  local nonempty="$TEST_ROOT/nonempty-save"
  local empty_dir="$TEST_ROOT/empty-save"
  mkdir -p "$nonempty" "$empty_dir"
  printf 'x\n' > "$nonempty/existing"

  local out rc=0
  out="$(DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" --save "$empty_dir" --images "$empty_dir" noop 2>&1)" || rc=$?
  expect_code "save_flags: --save and --images mutually exclusive (exit 2)" 2 "$rc" "$out"
  expect_contains "save_flags: --save and --images message" "$out" "mutually exclusive"

  rc=0
  out="$(DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" --save "$empty_dir" --keep noop 2>&1)" || rc=$?
  expect_code "save_flags: --save and --keep mutually exclusive (exit 2)" 2 "$rc" "$out"
  expect_contains "save_flags: --save and --keep message" "$out" "mutually exclusive"

  rc=0
  out="$(DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" --save "$empty_dir" 2>&1)" || rc=$?
  expect_code "save_flags: --save requires at least one scenario (exit 2)" 2 "$rc" "$out"
  expect_contains "save_flags: usage mentions --save" "$out" "--save"

  rc=0
  out="$(DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" --save "$nonempty" noop 2>&1)" || rc=$?
  expect_code "save_flags: --save rejects non-empty directory" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "save_flags: non-empty diagnostic mentions empty" "$out" "empty"

  rc=0
  out="$(DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" --save "$empty_dir" no-such-scenario 2>&1)" || rc=$?
  expect_code "save_flags: --save rejects unknown scenario" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "save_flags: unknown scenario message" "$out" "unknown scenario"

  rc=0
  out="$(DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" bash "$HARNESS_DIR/run.sh" --save "$empty_dir" helper.lib 2>&1)" || rc=$?
  expect_code "save_flags: --save rejects library file name" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "save_flags: library file message" "$out" "library"

  # H2-7 (council-b F1): unreadable non-empty directory (mode 0300) must be refused
  # before any docker call or overwrite.
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "SKIP: save_flags unreadable 0300 dir check requires Linux POSIX directory modes"
  elif [[ "$(id -u)" -eq 0 ]]; then
    echo "SKIP: save_flags unreadable 0300 dir check requires non-root user"
  else
    local unreadable="$TEST_ROOT/unreadable-save"
    local dshim="$TEST_ROOT/dshim-unreadable" dlog="$TEST_ROOT/dshim-unreadable.log"
    mkdir -p "$unreadable" "$dshim"
    printf 'sentinel-content\n' > "$unreadable/sentinel.txt"
    cat > "$dshim/docker" <<EOF
#!/usr/bin/env bash
printf 'DOCKER_CALLED: %s\n' "\$*" >> "$dlog"
exit 99
EOF
    chmod +x "$dshim/docker"
    : > "$dlog"
    chmod 0300 "$unreadable"

    rc=0
    out="$(PATH="$dshim:$PATH" DOCKER_HOST="${CALLER_HOST:-unix:///nonexistent}" \
      bash "$HARNESS_DIR/run.sh" --save "$unreadable" noop 2>&1)" || rc=$?
    chmod 0700 "$unreadable"

    expect_code "save_flags_0300: unreadable non-empty dir refused" 1 "$((rc != 0 ? 1 : 0))" "$out"
    expect_eq "save_flags_0300: no docker calls made" "" "$(cat "$dlog")"
    expect_eq "save_flags_0300: existing file untouched" "sentinel-content" "$(cat "$unreadable/sentinel.txt")"
    expect_code "save_flags_0300: no runner dir created" 0 "$([[ -e "$unreadable/runner" ]] && echo 1 || echo 0)" ""
  fi
}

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

  local -a img_args=()
  [[ -n "${TEST_BUNDLE:-}" ]] && img_args=(--images "$TEST_BUNDLE")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${img_args[@]}" img-missing-ver 2>&1)" || rc=$?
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

  local -a img_args=()
  [[ -n "${TEST_BUNDLE:-}" ]] && img_args=(--images "$TEST_BUNDLE")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${img_args[@]}" compose-missing-ref 2>&1)" || rc=$?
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

  local -a img_args=()
  [[ -n "${TEST_BUNDLE:-}" ]] && img_args=(--images "$TEST_BUNDLE")
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" "${img_args[@]}" compose-env-plain 2>&1)" || rc=$?
  expect_code "deploy_compose_resolves_a_variable_from_env_plain: scenario exits 0" 0 "$rc" "$out"
}

test_save_writes_every_part_of_the_bundle() {
  if [[ -n "${HARNESS_TEST_BUNDLE:-}" && -d "$HARNESS_TEST_BUNDLE" ]]; then
    echo "SKIP: test_save_writes_every_part_of_the_bundle requires internet (using HARNESS_TEST_BUNDLE)"
    rm -rf -- "$TEST_DAEMON_DIR/tmp/saved-bundle"
    cp -R -- "$HARNESS_TEST_BUNDLE" "$TEST_DAEMON_DIR/tmp/saved-bundle"
    TEST_BUNDLE="$TEST_DAEMON_DIR/tmp/saved-bundle"
    return 0
  fi

  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/save-tiny.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
images_ready save-tiny
finish
EOF
  cat > "$SCENARIOS_TMP/save-tiny.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
EOF

  local out_dir="$TEST_DAEMON_DIR/tmp/saved-bundle"
  rm -rf -- "$out_dir"
  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" --save "$out_dir" save-tiny 2>&1)" || rc=$?
  expect_code "save_writes_bundle: run.sh --save exits 0" 0 "$rc" "$out"

  expect_code "save_writes_bundle: runner/rootfs.tar exists" 1 "$([[ -f "$out_dir/runner/rootfs.tar" ]] && echo 1 || echo 0)" ""
  expect_code "save_writes_bundle: runner/rootfs.sha256 exists" 1 "$([[ -f "$out_dir/runner/rootfs.sha256" ]] && echo 1 || echo 0)" ""
  local rfs_rc=0
  ( cd "$out_dir/runner" && sha256sum -c rootfs.sha256 >/dev/null 2>&1 ) || rfs_rc=$?
  expect_code "save_writes_bundle: runner/rootfs.sha256 verifies" 0 "$rfs_rc" ""

  local want_fname want_sha got_sha=""
  read -r _ want_fname want_sha < <(awk 'NF>=3 && $1 !~ /^#/ {print $1, $2, $3; exit}' "$HARNESS_DIR/kedgr-versions.txt")
  expect_code "save_writes_bundle: kedgr/$want_fname exists" 1 "$([[ -f "$out_dir/kedgr/$want_fname" ]] && echo 1 || echo 0)" ""
  [[ -f "$out_dir/kedgr/$want_fname" ]] && got_sha="$(sha256sum "$out_dir/kedgr/$want_fname" | awk '{print $1}')"
  expect_eq "save_writes_bundle: kedgr binary sha256 matches pinned value" "$want_sha" "$got_sha"

  expect_code "save_writes_bundle: index.tsv exists and non-empty" 1 "$([[ -s "$out_dir/index.tsv" ]] && echo 1 || echo 0)" ""
  local idx_ok=1 rows=0 f ref sha actual
  while IFS=$'\t' read -r f ref sha; do
    [[ -z "$f" ]] && continue
    rows=$((rows + 1))
    if [[ -z "$ref" || ! -f "$out_dir/$f" || ! -r "$out_dir/$f" ]]; then
      idx_ok=0
      break
    fi
    actual="$(sha256sum "$out_dir/$f" | awk '{print $1}')"
    if [[ "$actual" != "$sha" ]]; then
      idx_ok=0
      break
    fi
  done < "$out_dir/index.tsv"
  expect_code "save_writes_bundle: all index.tsv files exist with matching sha256" 1 "$((rows >= 3 && idx_ok == 1 ? 1 : 0))" "rows=$rows idx_ok=$idx_ok"
  TEST_BUNDLE="$out_dir"
}

test_save_output_is_removable_by_caller() {
  # Success-path chown of --save output is proven only by a native-Linux run with
  # internet (CI's harness job), where test_save_writes_every_part_of_the_bundle
  # runs run.sh --save. Disconnected runs skip it via HARNESS_TEST_BUNDLE.
  if [[ -n "${HARNESS_TEST_BUNDLE:-}" && -d "$HARNESS_TEST_BUNDLE" ]]; then
    echo "SKIP: test_save_output_is_removable_by_caller requires online --save (HARNESS_TEST_BUNDLE provided)"
    return 0
  fi

  [[ -n "${TEST_BUNDLE:-}" && -d "$TEST_BUNDLE" ]] || die "missing TEST_BUNDLE"
  local rm_rc=0
  rm -rf -- "$TEST_BUNDLE" 2>&1 || rm_rc=$?
  expect_code "save_owner: caller can rm -rf saved bundle" 0 "$rm_rc" ""
  expect_code "save_owner: saved bundle directory is gone" 0 "$([[ -e "$TEST_BUNDLE" ]] && echo 1 || echo 0)" ""
  TEST_BUNDLE=""
}

test_bundle_save_chown_on_failure() {
  # Proves failure-path chown on both online and offline Linux daemons: entries
  # written inside /save by bundle_save are chowned to /save's own uid:gid as
  # seen by the container, never changing /save itself, so the non-root caller
  # can rm -rf the directory afterward. Success-path chown is proven only by a
  # native-Linux run with internet (CI's harness job).
  [[ -n "${TEST_BUNDLE:-}" && -d "$TEST_BUNDLE" ]] || die "missing TEST_BUNDLE"
  local probe_dir="$TEST_DAEMON_DIR/tmp/chown-fail-probe"
  rm -rf -- "$probe_dir"
  mkdir -p "$probe_dir"
  local pre_owner
  pre_owner="$(stat -c '%u:%g' "$probe_dir")"

  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/chown-fail-scen.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export HARNESS_BUNDLE_ROOT=/bundle

# Verify a failing bundle_save on /save chowns created entries on failure.
out="/save"
rc=0
(
  mkdir -p /harness/home/bad-scen
  cat > /harness/home/bad-scen/bad.sh <<'S'
#!/usr/bin/env bash
exit 0
S
  cat > /harness/home/bad-scen/bad.images <<'I'
build nonexistent/dir/path bad/img:v1
I
  HARNESS_SCENARIOS_DIR=/harness/home/bad-scen bundle_save "$out" bad
) >/dev/null 2>&1 || rc=$?
expect_code "bundle_save_fail_chown: bundle_save failed as expected" 1 "$((rc != 0 ? 1 : 0))" ""
expect_code "bundle_save_fail_chown: kedgr dir was created before failure" 1 "$([[ -d "$out/kedgr" ]] && echo 1 || echo 0)" ""
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" \
    HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    HARNESS_SAVE_DIR="$probe_dir" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/outer.sh"
      btok="$(rand_hex 16)"
      trap "runner_image_cleanup \"$btok\" || true" EXIT
      img="$(runner_image "$2" "$btok")"
      HARNESS_BUNDLE_DIR="$2" run_one "$img" chown-fail-scen
    ' -- "$HARNESS_DIR" "$TEST_BUNDLE" 2>&1)" || rc=$?
  expect_code "bundle_save_fail_chown: probe scenario exits 0" 0 "$rc" "$out"

  local post_owner
  post_owner="$(stat -c '%u:%g' "$probe_dir")"
  expect_eq "bundle_save_fail_chown: host save folder owner unchanged" "$pre_owner" "$post_owner"

  local rm_out rm_rc=0
  rm_out="$(rm -rf -- "$probe_dir" 2>&1)" || rm_rc=$?
  expect_code "bundle_save_fail_chown: caller can rm -rf failed save dir" 0 "$rm_rc" "$rm_out"
  expect_code "bundle_save_fail_chown: failed save dir is gone" 0 "$([[ -e "$probe_dir" ]] && echo 1 || echo 0)" ""
}

test_with_a_bundle_nothing_is_pulled_built_or_downloaded() {
  [[ -n "${TEST_BUNDLE:-}" && -d "$TEST_BUNDLE" ]] || die "missing TEST_BUNDLE"
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/replay-shimmed.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
EOF
  cat > "$SCENARIOS_TMP/replay-shimmed.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
real_docker="$(command -v docker)"
real_curl="$(command -v curl)"
shim="/harness/home/offline-shims"
mkdir -p "$shim"

cat > "$shim/docker" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  pull|build)
    echo "FORBIDDEN docker \$1 called during bundle replay" >&2
    exit 99
    ;;
esac
exec "$real_docker" "\$@"
SH
chmod +x "$shim/docker"

cat > "$shim/curl" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    http://127.0.0.1*|http://localhost*) ;;
    http://*|https://*)
      echo "FORBIDDEN non-loopback curl URL: \$arg" >&2
      exit 98
      ;;
  esac
done
exec "$real_curl" "\$@"
SH
chmod +x "$shim/curl"

export PATH="$shim:$PATH"
images_ready replay-shimmed
kedgr_fetch
ver="$("$KEDGR" version --json </dev/null)"
expect_contains "bundle_replay: released CLI reports v3.0.0" "$ver" '"v3.0.0"'
if registry_has alpine/socat latest; then
  expect_code "bundle_replay: registry serves alpine/socat:latest" 0 0 ""
else
  expect_code "bundle_replay: registry serves alpine/socat:latest" 0 1 ""
fi
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" --images "$TEST_BUNDLE" replay-shimmed 2>&1)" || rc=$?
  expect_code "with_a_bundle_nothing_is_pulled_built_or_downloaded: exits 0" 0 "$rc" "$out"
}

test_a_bundle_without_a_line_of_the_scenario_fails_before_any_load() {
  [[ -n "${TEST_BUNDLE:-}" && -d "$TEST_BUNDLE" ]] || die "missing TEST_BUNDLE"
  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/replay-missing.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed extra/not-in-bundle:v99
EOF
  cat > "$SCENARIOS_TMP/replay-missing.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out="" rc=0
out="$(images_ready replay-missing 2>&1)" || rc=$?
expect_code "bundle_missing_line: images_ready fails" 1 "$((rc != 0 ? 1 : 0))" "$out"
expect_contains "bundle_missing_line: diagnostic names missing reference" "$out" "extra/not-in-bundle:v99"
imgs="$(complete_listing d images -aq)"
expect_eq "bundle_missing_line: no image loaded into private daemon" "" "$imgs"
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" --images "$TEST_BUNDLE" replay-missing 2>&1)" || rc=$?
  expect_code "bundle_without_a_line_fails_before_any_load: scenario exits 0" 0 "$rc" "$out"
}

test_a_tar_that_differs_from_the_index_is_refused() {
  [[ -n "${TEST_BUNDLE:-}" && -d "$TEST_BUNDLE" ]] || die "missing TEST_BUNDLE"
  local bad_bundle="$TEST_DAEMON_DIR/tmp/corrupt-bundle"
  rm -rf -- "$bad_bundle"
  cp -R -- "$TEST_BUNDLE" "$bad_bundle"

  local tar_name
  tar_name="$(awk -F'\t' '$2 == "alpine/socat:latest" {print $1; exit}' "$bad_bundle/index.tsv")"
  [[ -n "$tar_name" && -f "$bad_bundle/$tar_name" ]] || die "corrupt test: alpine/socat:latest not found in index.tsv"
  printf 'X' >> "$bad_bundle/$tar_name"

  mkdir -p "$SCENARIOS_TMP"
  cat > "$SCENARIOS_TMP/replay-corrupt.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
EOF
  cat > "$SCENARIOS_TMP/replay-corrupt.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
real_docker="$(command -v docker)"
shim="/harness/home/corrupt-shims"
load_log="/harness/home/load.log"
mkdir -p "$shim"
: > "$load_log"
cat > "$shim/docker" <<SH
#!/usr/bin/env bash
if [[ "\${1:-}" == "load" ]]; then
  printf 'LOAD_CALLED: %s\n' "\$*" >> "$load_log"
fi
exec "$real_docker" "\$@"
SH
chmod +x "$shim/docker"
export PATH="$shim:$PATH"

out="" rc=0
out="$(images_ready replay-corrupt 2>&1)" || rc=$?
expect_code "bundle_corrupt_tar: images_ready fails" 1 "$((rc != 0 ? 1 : 0))" "$out"
expect_contains "bundle_corrupt_tar: diagnostic names corrupted reference" "$out" "alpine/socat:latest"
expect_eq "bundle_corrupt_tar: docker load never called" "" "$(cat "$load_log")"
imgs="$(complete_listing d images -aq)"
expect_eq "bundle_corrupt_tar: no image loaded into private daemon" "" "$imgs"
finish
EOF

  local out rc=0
  out="$(TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
    bash "$HARNESS_DIR/run.sh" --images "$bad_bundle" replay-corrupt 2>&1)" || rc=$?
  expect_code "tar_that_differs_from_the_index_is_refused: scenario exits 0" 0 "$rc" "$out"
}

_setup_fake_bundle_save_case() {
  local case_dir="$1" chown_mode="$2" fail_on_save="${3:-0}" stat_fail="${4:-0}"
  rm -rf -- "$case_dir"
  mkdir -p "$case_dir/out/runner" "$case_dir/shims" "$case_dir/scens" "$case_dir/home"

  # Host-created runner/ files present before bundle_save runs.
  printf 'fake-rootfs\n' > "$case_dir/out/runner/rootfs.tar"
  printf '0000  rootfs.tar\n' > "$case_dir/out/runner/rootfs.sha256"

  # Fake kedgr binary + versions file served via file:// URL.
  printf '#!/bin/sh\necho fake-kedgr\n' > "$case_dir/fake-kedgr-bin"
  local ksha
  ksha="$(sha256sum "$case_dir/fake-kedgr-bin" | awk '{print $1}')"
  printf 'v3.0.0 kedgr-linux-amd64 %s\n' "$ksha" > "$case_dir/kedgr-versions.txt"

  # Minimal scenario with one pinned pull (fixture.images contributes 1.tar and 2.tar).
  cat > "$case_dir/scens/fake-save.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$case_dir/scens/fake-save.images" <<'EOF'
pull alpine/socat:latest@sha256:2443f596b9f49110a2c7de7d55cf64f5398caa1943b9552ff11469afab3137ed alpine/socat:latest
EOF

  # Fake docker shim (no daemon needed).
  cat > "$case_dir/shims/docker" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  pull|tag|build) exit 0 ;;
  save)
    # docker save -o <out> <ref>
    if [[ "$fail_on_save" == "1" && "\${4:-}" == "alpine/socat:latest" ]]; then
      echo "simulated docker save failure" >&2
      exit 42
    fi
    printf 'fake-tar:%s\n' "\${4:-}" > "\$3"
    exit 0
    ;;
esac
exit 99
EOF
  chmod +x "$case_dir/shims/docker"

  # Fake stat shim so owner lookup is deterministic on both Linux and Windows Git Bash.
  cat > "$case_dir/shims/stat" <<EOF
#!/usr/bin/env bash
if [[ "$stat_fail" == "1" ]]; then
  echo "stat: simulated failure" >&2
  exit 1
fi
printf '1234:5678\n'
EOF
  chmod +x "$case_dir/shims/stat"

  # Fake chown shim (records every call or refuses with exit 1).
  : > "$case_dir/chown.log"
  if [[ "$chown_mode" == "fail" ]]; then
    cat > "$case_dir/shims/chown" <<'EOF'
#!/usr/bin/env bash
echo "chown: Operation not permitted" >&2
exit 1
EOF
  else
    cat > "$case_dir/shims/chown" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  printf '%s\n' "\$a" >> "$case_dir/chown.log"
done
printf '%s\n' "---" >> "$case_dir/chown.log"
exit 0
EOF
  fi
  chmod +x "$case_dir/shims/chown"
}

test_bundle_save_chowns_only_written_paths() {
  local cdir="$TEST_ROOT/bsave-exact"
  _setup_fake_bundle_save_case "$cdir" record 0 0

  local out rc=0
  out="$(
    PATH="$cdir/shims:$PATH" \
    HARNESS_HOME="$cdir/home" \
    HARNESS_BUNDLE_ROOT="$cdir/no-bundle" \
    HARNESS_SCENARIOS_DIR="$cdir/scens" \
    KEDGR_VERSIONS_FILE="$cdir/kedgr-versions.txt" \
    HARNESS_KEDGR_URL="$(to_file_url "$cdir/fake-kedgr-bin")" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      bundle_save "$2" fake-save
    ' -- "$HARNESS_DIR" "$cdir/out" 2>&1
  )" || rc=$?
  expect_code "bsave_written_paths: bundle_save exits 0" 0 "$rc" "$out"

  local got_args want_args
  got_args="$(cat "$cdir/chown.log")"
  want_args="$(printf '%s\n' \
    "-h" \
    "--" \
    "1234:5678" \
    "$cdir/out/kedgr" \
    "$cdir/out/kedgr/kedgr-linux-amd64" \
    "$cdir/out/1.tar" \
    "$cdir/out/2.tar" \
    "$cdir/out/3.tar" \
    "$cdir/out/4.tar" \
    "$cdir/out/index.tsv" \
    "---")"
  expect_eq "bsave_written_paths: chown receives exact written paths only" "$want_args" "$got_args"
  expect_not_contains "bsave_written_paths: runner/ never passed to chown" "$got_args" "$cdir/out/runner"
  local saw_out=0 line
  while IFS= read -r line; do
    [[ "$line" == "$cdir/out" ]] && saw_out=1
  done <<< "$got_args"
  expect_code "bsave_written_paths: save folder itself never passed to chown" 0 "$saw_out" "$got_args"
}

test_bundle_save_chown_failure_is_best_effort() {
  # Refusing chown shim: save still exits 0 and warns on stderr naming the save folder.
  local cdir="$TEST_ROOT/bsave-chown-fail"
  _setup_fake_bundle_save_case "$cdir" fail 0 0

  local out rc=0
  out="$(
    PATH="$cdir/shims:$PATH" \
    HARNESS_HOME="$cdir/home" \
    HARNESS_BUNDLE_ROOT="$cdir/no-bundle" \
    HARNESS_SCENARIOS_DIR="$cdir/scens" \
    KEDGR_VERSIONS_FILE="$cdir/kedgr-versions.txt" \
    HARNESS_KEDGR_URL="$(to_file_url "$cdir/fake-kedgr-bin")" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      bundle_save "$2" fake-save
    ' -- "$HARNESS_DIR" "$cdir/out" 2>&1
  )" || rc=$?
  expect_code "bsave_chown_fail: save still exits 0 when chown fails" 0 "$rc" "$out"
  expect_contains "bsave_chown_fail: stderr warns naming save folder" "$out" "$cdir/out"

  # Failing stat shim: save still exits 0 and warns on stderr naming the save folder.
  local sdir="$TEST_ROOT/bsave-stat-fail"
  _setup_fake_bundle_save_case "$sdir" record 0 1

  local sout src=0
  sout="$(
    PATH="$sdir/shims:$PATH" \
    HARNESS_HOME="$sdir/home" \
    HARNESS_BUNDLE_ROOT="$sdir/no-bundle" \
    HARNESS_SCENARIOS_DIR="$sdir/scens" \
    KEDGR_VERSIONS_FILE="$sdir/kedgr-versions.txt" \
    HARNESS_KEDGR_URL="$(to_file_url "$sdir/fake-kedgr-bin")" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      bundle_save "$2" fake-save
    ' -- "$HARNESS_DIR" "$sdir/out" 2>&1
  )" || src=$?
  expect_code "bsave_stat_fail: save still exits 0 when stat fails" 0 "$src" "$sout"
  expect_contains "bsave_stat_fail: stderr warns naming save folder" "$sout" "$sdir/out"
}

test_bundle_save_failure_chowns_partial_writes_and_keeps_status() {
  local cdir="$TEST_ROOT/bsave-partial-fail"
  _setup_fake_bundle_save_case "$cdir" record 1 0

  local out rc=0
  out="$(
    PATH="$cdir/shims:$PATH" \
    HARNESS_HOME="$cdir/home" \
    HARNESS_BUNDLE_ROOT="$cdir/no-bundle" \
    HARNESS_SCENARIOS_DIR="$cdir/scens" \
    KEDGR_VERSIONS_FILE="$cdir/kedgr-versions.txt" \
    HARNESS_KEDGR_URL="$(to_file_url "$cdir/fake-kedgr-bin")" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      bundle_save "$2" fake-save
    ' -- "$HARNESS_DIR" "$cdir/out" 2>&1
  )" || rc=$?
  expect_code "bsave_partial_fail: keeps save non-zero exit status (42)" 42 "$rc" "$out"

  local got_args want_args
  got_args="$(cat "$cdir/chown.log")"
  want_args="$(printf '%s\n' \
    "-h" \
    "--" \
    "1234:5678" \
    "$cdir/out/kedgr" \
    "$cdir/out/kedgr/kedgr-linux-amd64" \
    "$cdir/out/.index.tsv.tmp" \
    "$cdir/out/1.tar" \
    "$cdir/out/2.tar" \
    "$cdir/out/3.tar" \
    "---")"
  expect_eq "bsave_partial_fail: chowns only paths written before failure" "$want_args" "$got_args"
  expect_not_contains "bsave_partial_fail: runner/ never passed to chown" "$got_args" "$cdir/out/runner"
}

test_save_flag_validation
test_bundle_save_chowns_only_written_paths
test_bundle_save_chown_failure_is_best_effort
test_bundle_save_failure_chowns_partial_writes_and_keeps_status

if ! test_daemon_supported; then
  echo "SKIP: images.test.sh Docker tests require Linux disposable daemon (skipped on Docker Desktop)"
  finish
  exit $?
fi

[[ -n "$CALLER_HOST" ]] || die "DOCKER_HOST must be set to run images tests"
test_env_init "$TEST_ROOT/test-client"
test_daemon_start >/dev/null
SCENARIOS_TMP="$TEST_DAEMON_DIR/tmp/scenarios"
export DOCKER_HOST="$TEST_DAEMON_HOST"

test_save_writes_every_part_of_the_bundle
test_with_a_bundle_nothing_is_pulled_built_or_downloaded
test_a_bundle_without_a_line_of_the_scenario_fails_before_any_load
test_a_tar_that_differs_from_the_index_is_refused
test_bundle_save_chown_on_failure
test_deploy_image_names_a_missing_version
test_deploy_compose_names_a_missing_reference
test_deploy_compose_resolves_a_variable_from_env_plain
test_save_output_is_removable_by_caller

saved_test_daemon_dir="$TEST_DAEMON_DIR"
test_daemon_stop
expect_code "images_test: test_daemon_dir removed cleanly" 0 "$([[ -e "$saved_test_daemon_dir" ]] && echo 1 || echo 0)" "$saved_test_daemon_dir"

finish
