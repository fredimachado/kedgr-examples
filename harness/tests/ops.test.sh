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
# shellcheck source=../scenarios/ops.lib.sh
source "$HARNESS_DIR/scenarios/ops.lib.sh"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-ops-test.XXXXXX")"
cleanup() {
  local st=$?
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap cleanup EXIT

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

  local cli_bin=""
  if [[ -n "${HARNESS_TEST_KEDGR:-}" && -f "$HARNESS_TEST_KEDGR" ]]; then
    local want_sha got_sha
    want_sha="$(awk 'NF>=3 && $1 !~ /^#/ {print $3; exit}' "$HARNESS_DIR/kedgr-versions.txt")"
    cp -- "$HARNESS_TEST_KEDGR" "$home_dir/kedgr"
    got_sha="$(sha256sum "$home_dir/kedgr" | awk '{print $1}')"
    expect_eq "ops_standalone_no_peer: HARNESS_TEST_KEDGR matches pinned sha256" "$want_sha" "$got_sha"
    chmod +x "$home_dir/kedgr"
    cli_bin="$home_dir/kedgr"
  else
    HOME="$home_dir" HARNESS_HOME="$home_dir" kedgr_fetch
    cli_bin="$KEDGR"
  fi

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

  local fixture_s3 ops_s3
  fixture_s3="$(parse_images_file "$HARNESS_DIR/fixture.images" | awk -F'\t' '$1 == "pull" && $2 ~ /^versity\/versitygw[:@]/ {print}')"
  if [[ -z "$fixture_s3" || "$fixture_s3" == *$'\n'* ]]; then
    expect_code "ops_images: exactly one nonempty H3 S3 fixture record" 0 1 "$fixture_s3"
  else
    ops_s3="$(awk -F'\t' -v record="$fixture_s3" '$0 == record {print}' <<<"$parsed")"
    expect_eq "ops_images: repeats exact H3 S3 pull record from fixture.images" "$fixture_s3" "$ops_s3"
  fi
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
    local target
    target="$(awk -F'\t' -v ref="$mapped" '$3 == ref {print $3}' <<<"$parsed")"
    expect_eq "ops_images: $f image ($mapped) is a target in ops.images" "$mapped" "$target"
  done
}

_test_ops_assert() (
  local fault="$1"
  OPS_ADDR=127.0.0.1 OPS_DIR=/unused CA_CRT=/unused
  S3_ACCESS_KEY=throwaway S3_SECRET_KEY=throwaway HOOK_TOKEN=throwaway
  PASS_COUNT=0 FAIL_COUNT=0
  _ops_rand_hex() { printf abcd; }
  s3_make_bucket() { :; }
  s3_keys() { [[ -f "$TEST_ROOT/put" ]] && printf persist.txt; return 0; }
  s3_get() {
    printf ops-persist-abcd
    [[ "$fault" != newline ]] || printf '\n'
    [[ "$fault" != get-failed ]]
  }
  deploy_compose() { printf '{"state":"succeeded","id":"op-test"}'; }
  wait_until() { :; }
  server_root() {
    case "$*" in
      *'docker ps'*) printf cid ;;
      *'docker volume inspect'*)
        case "$fault" in
          missing-time) printf 'data|' ;;
          missing-name) printf '|2026-12-16T00:00:00Z' ;;
          multiple-meta) printf 'data|time\nother|time' ;;
          *) printf 'data|2026-12-16T00:00:00Z' ;;
        esac ;;
      *) printf data ;;
    esac
    [[ "$fault" != inspect-failed ]]
  }
  # Exercise both captures even when errexit is suppressed by the caller.
  if [[ "$fault" == before-failed || "$fault" == after-failed ]]; then
    _ops_s3_data_volume_meta() {
      printf 'data|2026-12-16T00:00:00Z'
      if [[ -f "$TEST_ROOT/meta" ]]; then
        [[ "$fault" != after-failed ]] || return 1
      else
        touch "$TEST_ROOT/meta"
        [[ "$fault" != before-failed ]] || return 1
      fi
    }
  fi
  curl() {
    case "$*" in
      *--data-binary*) cat >/dev/null; touch "$TEST_ROOT/put"; printf 200 ;;
      */hook) [[ "$*" == *Authorization:* ]] && printf 204 || printf 401 ;;
      */alerts.json) printf '[{"kind":"test","project":"ops","environment":"prod","received":"now"}]' ;;
      *)
        local project=ops environment=prod kind=test text='test alert from kedgr'
        case "$fault" in
          html-project) project=wrong ;;
          html-environment) environment=wrong ;;
          html-kind) kind=wrong ;;
          html-text) text=wrong ;;
        esac
        printf '<table><tr><td>now</td><td>ops</td><td>prod</td><td></td><td>probe</td><td>test</td><td></td><td>test alert from kedgr</td><td></td><td>unrelated</td></tr>'
        printf '<tr><td>now</td><td>%s</td><td>%s</td><td></td><td>%s</td><td>test</td><td>ok</td><td></td><td></td><td>%s</td></tr></table>' "$project" "$environment" "$kind" "$text"
        ;;
    esac
  }
  k_env() { [[ "$*" == *'alerts test'* ]] && printf 'webhook: ok' || printf '[]'; }
  k_local() { printf '{"peers":null}'; }
  server_ssh() {
    if [[ "$*" == *'docker ps'* ]]; then printf cid; else
      printf 'LogRecord #0\nkedgr.operation.id: Str(op-test)\nkedgr.project: Str(ops)\nkedgr.app: Str(alerts)\nkedgr.operation.kind: Str(deploy)\n'
    fi
  }
  rm -f "$TEST_ROOT/put" "$TEST_ROOT/meta"
  ops_assert
  finish
)

test_ops_assert_rejects_bad_evidence() {
  local fault out rc
  for fault in none before-failed after-failed inspect-failed missing-time missing-name multiple-meta newline get-failed html-project html-environment html-kind html-text; do
    rc=0
    out="$(_test_ops_assert "$fault" 2>&1)" || rc=$?
    if [[ "$fault" == none ]]; then
      expect_code "ops_assert evidence: valid fixture passes" 0 "$rc" "$out"
    else
      expect_code "ops_assert evidence: rejects $fault" 1 "$((rc != 0))" "$out"
    fi
  done
}

test_ops_image_checks_reject_bad_evidence() {
  local fault out rc fixture="$TEST_ROOT/image-evidence"
  mkdir -p "$fixture/scenarios" "$fixture/repo/ops/.kedgr/deploy"
  for fault in missing-fixture newer-fixture duplicate-fixture wrong-target; do
    cp "$HARNESS_DIR/fixture.images" "$fixture/fixture.images"
    cp "$HARNESS_DIR/scenarios/ops.images" "$fixture/scenarios/ops.images"
    cp "$REPO_ROOT"/ops/.kedgr/deploy/{s3,otel}.yml "$fixture/repo/ops/.kedgr/deploy/"
    case "$fault" in
      missing-fixture) sed -i '/versity\/versitygw/d' "$fixture/fixture.images" ;;
      newer-fixture) sed -i 's/versitygw:v1.12.0/versitygw:v9.9.9/g' "$fixture/fixture.images" ;;
      duplicate-fixture)
        sed -n '/versity\/versitygw/s/versitygw:v1.12.0$/versitygw:v9.9.9/p' "$fixture/fixture.images" >> "$fixture/fixture.images.copy"
        cat "$fixture/fixture.images.copy" >> "$fixture/fixture.images"
        ;;
      wrong-target)
        sed -i 's/versity\/versitygw:v1.12.0$/versity\/other:v1.12.0/' "$fixture/fixture.images" "$fixture/scenarios/ops.images"
        ;;
    esac
    rc=0
    out="$(
      HARNESS_DIR="$fixture" REPO_ROOT="$fixture/repo"
      PASS_COUNT=0 FAIL_COUNT=0
      test_ops_images_and_compose_use_docker_hub_paths 2>&1
      finish
    )" || rc=$?
    expect_code "ops_images evidence: rejects $fault" 1 "$((rc != 0))" "$out"
  done
}

test_ops_image_checks_reject_bad_evidence
test_ops_assert_rejects_bad_evidence
test_ops_standalone_has_no_peer
test_ops_alerts_tag_mismatch_fails_before_deploy
test_ops_images_and_compose_use_docker_hub_paths

finish
