#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

for req in lib.sh images.sh manifest.sh kedgr.sh kedgr-versions.txt fixture.images; do
  if [[ ! -f "$HARNESS_DIR/$req" ]]; then
    echo "FAIL: missing required file $HARNESS_DIR/$req" >&2
    exit 1
  fi
done

# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../images.sh
source "$HARNESS_DIR/images.sh"
# shellcheck source=../manifest.sh
source "$HARNESS_DIR/manifest.sh"
# shellcheck source=../kedgr.sh
source "$HARNESS_DIR/kedgr.sh"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-ops-test.XXXXXX")"
cleanup() {
  local st=$?
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap cleanup EXIT

_ops_test_kedgr_bin() {
  local home_dir="$1"
  if [[ -n "${HARNESS_TEST_KEDGR:-}" && -f "$HARNESS_TEST_KEDGR" ]]; then
    local want_sha got_sha
    want_sha="$(awk 'NF>=3 && $1 !~ /^#/ {print $3; exit}' "$HARNESS_DIR/kedgr-versions.txt")"
    cp -- "$HARNESS_TEST_KEDGR" "$home_dir/kedgr"
    got_sha="$(sha256sum "$home_dir/kedgr" | awk '{print $1}')"
    expect_eq "ops_test: HARNESS_TEST_KEDGR matches pinned sha256" "$want_sha" "$got_sha"
    chmod +x "$home_dir/kedgr"
    printf '%s\n' "$home_dir/kedgr"
    return 0
  fi
  HOME="$home_dir" HARNESS_HOME="$home_dir" kedgr_fetch >&2
  printf '%s\n' "$home_dir/kedgr"
}

test_ops_standalone_has_no_peer() {
  if [[ ! -f "$REPO_ROOT/ops/.kedgr/kedgr.yml" || ! -f "$REPO_ROOT/ops/.kedgr/kedgr.prod.yml" ]]; then
    expect_code "ops_standalone_no_peer: ops/.kedgr manifests exist" 0 1 "missing ops/.kedgr/kedgr.yml or kedgr.prod.yml"
    return 0
  fi

  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "SKIP: test_ops_standalone_has_no_peer requires Linux to execute kedgr-linux-amd64"
    return 0
  fi

  local home_dir="$TEST_ROOT/ops-home"
  local cfg="$TEST_ROOT/ops-cli.json"
  local staged="$TEST_ROOT/ops-staged"
  local rev3="$TEST_ROOT/ops-rev3"
  mkdir -p "$home_dir"

  local cli_bin
  cli_bin="$(_ops_test_kedgr_bin "$home_dir")"

  # Real local config validate and config show on the standalone ops manifest.
  local val_out val_rc=0
  val_out="$(HOME="$home_dir" KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    k_local "$REPO_ROOT/ops/.kedgr" prod config validate 2>&1)" || val_rc=$?
  expect_code "ops_standalone_no_peer: config validate exits 0" 0 "$val_rc" "$val_out"
  expect_contains "ops_standalone_no_peer: config validate prints manifest valid" "$val_out" "manifest valid"
  expect_not_contains "ops_standalone_no_peer: config validate has no warnings" "$val_out" "warning:"

  local show_out show_rc=0
  show_out="$(HOME="$home_dir" KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    k_local "$REPO_ROOT/ops/.kedgr" prod config show --json 2>&1)" || show_rc=$?
  expect_code "ops_standalone_no_peer: config show --json exits 0" 0 "$show_rc" "$show_out"
  expect_eq "ops_standalone_no_peer: project is ops" "ops" "$(jq -r '.project // empty' <<<"$show_out")"
  expect_eq "ops_standalone_no_peer: .peers is null" "null" "$(jq -r '.peers | tojson' <<<"$show_out")"
  expect_eq "ops_standalone_no_peer: alerts app is compose (F30)" "compose" "$(jq -r '.apps.alerts.kind // empty' <<<"$show_out")"
  expect_eq "ops_standalone_no_peer: ALERTS_VERSION is v1.0.1" "v1.0.1" "$(jq -r '.apps.alerts.env.plain.ALERTS_VERSION // empty' <<<"$show_out")"
  expect_eq "ops_standalone_no_peer: telemetry endpoint points to ops" "http://10.0.0.8:4318" "$(jq -r '.telemetry.otlp_endpoint // empty' <<<"$show_out")"

  # A Revision 3 overlay with the peer uncommented exposes the placeholder and fails the standalone check.
  local peer_comment='# peers: {todo: "http://10.0.0.7:7710"}'
  local peer_live='peers: {todo: "http://10.0.0.7:7710"}'
  HOME="$home_dir" KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    stage_manifest "$REPO_ROOT/ops/.kedgr" "$rev3" prod "1|$peer_comment|$peer_live" >/dev/null
  local rev3_show
  rev3_show="$(HOME="$home_dir" KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    k_local "$rev3" prod config show --json)"
  expect_eq "ops_standalone_no_peer: uncommented Rev3 overlay exposes placeholder peer" \
    "http://10.0.0.7:7710" "$(jq -r '.peers.todo // empty' <<<"$rev3_show")"

  # Staging ops with the binding counted rules validates, keeps .peers null, and leaves the peer comment intact.
  local stage_out stage_rc=0
  stage_out="$(HOME="$home_dir" KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    stage_manifest "$REPO_ROOT/ops/.kedgr" "$staged" prod \
      "6|10.0.0.8|172.26.0.2" \
      "1|ghcr.io/fredimachado/ops-alerts|$REG/fredimachado/ops-alerts" 2>&1)" || stage_rc=$?
  expect_code "ops_standalone_no_peer: counted staging validates" 0 "$stage_rc" "$stage_out"
  local staged_show
  staged_show="$(HOME="$home_dir" KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    k_local "$staged" prod config show --json)"
  expect_eq "ops_standalone_no_peer: staged .peers stays null" "null" "$(jq -r '.peers | tojson' <<<"$staged_show")"
  expect_contains "ops_standalone_no_peer: staged overlay preserves binding peer comment" \
    "$(cat "$staged/kedgr.prod.yml")" "$peer_comment"
}

test_ops_alerts_tag_mismatch_fails_before_deploy() {
  if [[ ! -f "$REPO_ROOT/ops/.kedgr/deploy/alerts.yml" ]]; then
    expect_code "ops_alerts_tag: ops/.kedgr/deploy/alerts.yml exists" 0 1 "missing ops/.kedgr/deploy/alerts.yml"
    return 0
  fi

  if ! docker compose version >/dev/null 2>&1; then
    echo "SKIP: test_ops_alerts_tag_mismatch_fails_before_deploy requires docker compose"
    return 0
  fi

  local staged="$TEST_ROOT/alerts-staged"
  local k_log="$TEST_ROOT/alerts-kedgr.log"
  local fake_k="$TEST_ROOT/fake-kedgr-alerts"
  mkdir -p "$staged/deploy"
  sed "s|ghcr.io/fredimachado/ops-alerts|$REG/fredimachado/ops-alerts|g" \
    "$REPO_ROOT/ops/.kedgr/deploy/alerts.yml" > "$staged/deploy/alerts.yml"

  cat > "$fake_k" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "config" && "\${2:-}" == "show" ]]; then
  cat <<JSON
{
  "project": "ops",
  "network": "",
  "apps": {
    "alerts": {
      "kind": "compose",
      "file": "deploy/alerts.yml",
      "env": {
        "plain": {"ALERTS_VERSION": "\${TEST_ALERTS_VERSION}", "OPS_ADDRESS": "172.26.0.2"},
        "secret": ["HOOK_TOKEN"]
      }
    }
  }
}
JSON
  exit 0
fi
printf 'DEPLOY: %s\n' "\$*" >> "$k_log"
printf '{"state":"succeeded","id":"op-test"}\n'
EOF
  chmod +x "$fake_k"

  # Matching v1.0.1 tag passes expanded Compose check and reaches kedgr deploy.
  : > "$k_log"
  local ok_out ok_rc=0
  ok_out="$(
    KEDGR="$fake_k" TEST_ALERTS_VERSION="v1.0.1" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      registry_has() { [[ "$1" == "fredimachado/ops-alerts" && "$2" == "v1.0.1" ]]; }
      deploy_compose ops prod "$2" alerts
    ' -- "$HARNESS_DIR" "$staged" 2>&1
  )" || ok_rc=$?
  expect_code "ops_alerts_tag: matching v1.0.1 passes deploy_compose" 0 "$ok_rc" "$ok_out"
  expect_contains "ops_alerts_tag: matching v1.0.1 invoked kedgr deploy alerts" "$(cat "$k_log")" "DEPLOY: deploy alerts --json"

  # A different receiver tag fails in deploy_compose before Kedgr deploys alerts and names the reference.
  : > "$k_log"
  local bad_out bad_rc=0
  bad_out="$(
    KEDGR="$fake_k" TEST_ALERTS_VERSION="v9.9.9" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      registry_has() { [[ "$1" == "fredimachado/ops-alerts" && "$2" == "v1.0.1" ]]; }
      deploy_compose ops prod "$2" alerts
    ' -- "$HARNESS_DIR" "$staged" 2>&1
  )" || bad_rc=$?
  expect_code "ops_alerts_tag: mismatched v9.9.9 fails deploy_compose" 1 "$((bad_rc != 0 ? 1 : 0))" "$bad_out"
  expect_contains "ops_alerts_tag: mismatch error names fredimachado/ops-alerts:v9.9.9" "$bad_out" "fredimachado/ops-alerts:v9.9.9"
  expect_eq "ops_alerts_tag: mismatch stops before kedgr deploy" "" "$(cat "$k_log")"
}

test_ops_images_and_compose_use_docker_hub_paths() {
  local img_file="$HARNESS_DIR/scenarios/ops.images"
  if [[ ! -f "$img_file" ]]; then
    expect_code "ops_images: harness/scenarios/ops.images exists" 0 1 "missing $img_file"
    return 0
  fi

  local parsed rc=0
  parsed="$(parse_images_file "$img_file" 2>&1)" || rc=$?
  expect_code "ops_images: parse_images_file succeeds" 0 "$rc" "$parsed"
  expect_contains "ops_images: builds ops/alerts as fredimachado/ops-alerts:v1.0.1 with VERSION=v1.0.1" \
    "$parsed" $'build\tops/alerts\tfredimachado/ops-alerts:v1.0.1\tVERSION=v1.0.1'

  local fixture_s3
  fixture_s3="$(parse_images_file "$HARNESS_DIR/fixture.images" | awk -F'\t' '$3 == "versity/versitygw:v1.12.0" {print; exit}')"
  expect_contains "ops_images: repeats exact H3 S3 pull line from fixture.images" "$parsed" "$fixture_s3"
  expect_contains "ops_images: pulls pinned otel/opentelemetry-collector" "$parsed" $'pull\totel/opentelemetry-collector:'

  local f img mapped
  for f in s3.yml otel.yml; do
    if [[ ! -f "$REPO_ROOT/ops/.kedgr/deploy/$f" ]]; then
      expect_code "ops_images: ops/.kedgr/deploy/$f exists" 0 1 "missing $f"
      continue
    fi
    img="$(awk '/^[[:space:]]*image:[[:space:]]*/ {sub(/^[[:space:]]*image:[[:space:]]*/, ""); gsub(/["'\''[:space:]]/, ""); print; exit}' \
      "$REPO_ROOT/ops/.kedgr/deploy/$f")"
    local map_rc=0
    mapped="$(registry_name "$img" 2>&1)" || map_rc=$?
    expect_code "ops_images: $f image ($img) is an unqualified Docker Hub path" 0 "$map_rc" "$mapped"
    expect_contains "ops_images: $f image ($mapped) is listed in ops.images" "$parsed" $'\t'"$mapped"
  done
}

test_ops_standalone_has_no_peer
test_ops_alerts_tag_mismatch_fails_before_deploy
test_ops_images_and_compose_use_docker_hub_paths

finish
