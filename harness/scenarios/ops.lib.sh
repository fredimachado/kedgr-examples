#!/usr/bin/env bash
# Shared ops lifecycle helpers for O2 (ops.sh), TS1 (todo-stage.sh) and TS2 (todo-recovery.sh).
# Expects harness/inner.sh helpers (d, die, expect_*, wait_until, server_*, stage_manifest,
# cluster_setup, secret_put, secret_binding_check, deploy_compose, k_local, k_env, k_man,
# ca_make, ca_issue, s3_make_bucket, s3_keys, s3_get, REG) to be loaded.

_ops_single_line() {
  local label="$1" val="$2"
  val="${val%$'\r'}"
  if [[ -z "$val" || "$val" == *$'\n'* ]]; then
    die "ops: expected single non-empty value for $label; got: $val"
  fi
  printf '%s\n' "$val"
}

_ops_rand_alnum() {
  local want="$1" out="" chunk
  while (( ${#out} < want )); do
    chunk="$(dd if=/dev/urandom bs=64 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
    out+="$chunk"
  done
  printf '%s\n' "${out:0:want}"
}

_ops_rand_hex() {
  local bytes="$1" hex
  hex="$(od -An -tx1 -N"$bytes" /dev/urandom | tr -d ' \n')"
  [[ "${#hex}" -eq $((bytes * 2)) ]] || die "ops: failed to read $bytes random bytes"
  printf '%s\n' "$hex"
}

_ops_otel_listening() {
  (exec 3<>"/dev/tcp/${OPS_ADDR}/4318") 2>/dev/null
}

_ops_s3_list_buckets() {
  curl -fsS --max-time 15 --cacert "$CA_CRT" \
    --aws-sigv4 "aws:amz:${S3_REGION:-us-east-1}:s3" \
    --user "${S3_ACCESS_KEY}:${S3_SECRET_KEY}" \
    -H 'x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
    "https://${OPS_ADDR}:9000/"
}

_ops_s3_tls_ready() {
  local xml
  xml="$(_ops_s3_list_buckets 2>/dev/null)" || return 1
  [[ "$xml" == *"<ListAllMyBucketsResult"* ]]
}

_ops_alerts_healthy() {
  local code
  code="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "http://${OPS_ADDR}:8090/health" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

_ops_s3_data_volume_meta() {
  local cid vol meta
  cid="$(server_root ops1 docker ps -q \
    --filter label=com.docker.compose.project=ops-prod-s3 \
    --filter label=com.docker.compose.service=s3)" || die "ops: failed to find s3 container"
  cid="$(_ops_single_line "s3 container ID" "$cid")"
  vol="$(server_root ops1 docker inspect \
    --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$cid")" \
    || die "ops: failed to inspect s3 /data mount"
  vol="$(_ops_single_line "s3 /data volume name" "$vol")"
  meta="$(server_root ops1 docker volume inspect --format '{{.Name}}|{{.CreatedAt}}' "$vol")" \
    || die "ops: failed to inspect s3 volume $vol"
  meta="$(_ops_single_line "s3 volume metadata" "$meta")" || die "ops: invalid s3 volume metadata"
  [[ "$meta" =~ ^[^\|[:space:]]+\|[^\|[:space:]]+$ ]] \
    || die "ops: expected s3 volume Name|CreatedAt; got: $meta"
  printf '%s\n' "$meta"
}

_ops_otel_record_for_deploy() {
  local logs="$1" op_id="$2"
  awk -v id="$op_id" '
    function check_record(rec) {
      if (index(rec, "kedgr.operation.id: Str(" id ")") > 0 &&
          index(rec, "kedgr.project: Str(ops)") > 0 &&
          index(rec, "kedgr.app: Str(alerts)") > 0 &&
          index(rec, "kedgr.operation.kind: Str(deploy)") > 0) {
        printf "%s", rec
        found = 1
      }
    }
    /^LogRecord #[0-9]+/ {
      if (in_rec) check_record(rec)
      in_rec = 1
      rec = $0 "\n"
      next
    }
    /^(ResourceLog|ScopeLogs|ResourceMetrics|ScopeMetrics)/ {
      if (in_rec) check_record(rec)
      in_rec = 0
      rec = ""
      next
    }
    in_rec { rec = rec $0 "\n" }
    END {
      if (in_rec) check_record(rec)
      exit(found ? 0 : 1)
    }
  ' <<<"$logs"
}

_ops_otel_has_deploy_record() {
  local otel_cid="$1" op_id="$2" logs
  logs="$(server_ssh ops1 "docker logs '$otel_cid' 2>&1" 2>/dev/null || true)"
  _ops_otel_record_for_deploy "$logs" "$op_id" >/dev/null
}

ops_stage() {
  OPS_ADDR="$(server_ip ops1)" || die "ops_stage: failed to read ops1 address"
  OPS_ADDR="$(_ops_single_line "ops1 IP address" "$OPS_ADDR")"
  OPS_DIR="$HOME/staged/ops"
  CA_CRT="$HOME/ca/ca.crt"

  ca_make "$HOME/ca"
  ca_issue "$HOME/ca" ops1 "$OPS_ADDR"

  # Install only the serving certificate and private key on ops1 (never ca.key).
  server_root ops1 install -d -m 755 /etc/ops-s3/certs
  d cp "$HOME/ca/server.crt" ops1:/etc/ops-s3/certs/server.crt
  d cp "$HOME/ca/server.key" ops1:/etc/ops-s3/certs/server.key
  server_root ops1 chown root:root /etc/ops-s3/certs/server.crt /etc/ops-s3/certs/server.key
  server_root ops1 chmod 644 /etc/ops-s3/certs/server.crt
  server_root ops1 chmod 600 /etc/ops-s3/certs/server.key

  # shellcheck disable=SC2154 # REG is defined by harness/images.sh sourced by inner.sh
  OPS_RULES=(
    "6|10.0.0.8|$OPS_ADDR"
    "1|ghcr.io/fredimachado/ops-alerts|$REG/fredimachado/ops-alerts"
  )
  stage_manifest /src/ops/.kedgr "$OPS_DIR" prod "${OPS_RULES[@]}"
  expect_code "ops_stage: staged ops manifest validates" 0 0 ""
}

ops_deploy() {
  [[ -n "${OPS_ADDR:-}" && -n "${OPS_DIR:-}" && -n "${CA_CRT:-}" ]] \
    || die "ops_deploy: call ops_stage first"

  cluster_setup ops prod "$OPS_DIR" ops1

  # Generate shared credentials locally; keep values in memory and never log them.
  S3_ACCESS_KEY="$(_ops_rand_alnum 20)"
  S3_SECRET_KEY="$(_ops_rand_hex 32)"
  HOOK_TOKEN="$(_ops_rand_hex 32)"
  export S3_ACCESS_KEY S3_SECRET_KEY HOOK_TOKEN

  printf '%s\n' "$S3_ACCESS_KEY" | secret_put ops prod "$OPS_DIR" S3_ROOT_ACCESS_KEY
  printf '%s\n' "$S3_SECRET_KEY" | secret_put ops prod "$OPS_DIR" S3_ROOT_SECRET_KEY
  printf '%s\n' "$HOOK_TOKEN" | secret_put ops prod "$OPS_DIR" HOOK_TOKEN
  printf '%s\n' "http://${OPS_ADDR}:8090/hook" | secret_put ops prod "$OPS_DIR" ALERT_WEBHOOK_URL
  printf '%s\n' "Authorization=Bearer%20${HOOK_TOKEN}" | secret_put ops prod "$OPS_DIR" ALERT_WEBHOOK_HEADERS
  printf '%s\n' "not-a-real-token" | secret_put ops prod "$OPS_DIR" GHCR_TOKEN --registry ghcr.io

  # Verify F25 binding and all required secret names.
  secret_binding_check ops prod "$OPS_DIR" GHCR_TOKEN ghcr.io
  local sec_list
  sec_list="$(k_man ops prod "$OPS_DIR" secret list --json)" \
    || die "ops_deploy: secret list failed"
  if jq -e '
    ((.missing // []) | length == 0) and
    ([.secrets[].name] |
      index("S3_ROOT_ACCESS_KEY") != null and
      index("S3_ROOT_SECRET_KEY") != null and
      index("HOOK_TOKEN") != null and
      index("ALERT_WEBHOOK_URL") != null and
      index("ALERT_WEBHOOK_HEADERS") != null and
      index("GHCR_TOKEN") != null)
  ' <<<"$sec_list" >/dev/null; then
    expect_code "ops_deploy: all secrets stored and GHCR_TOKEN bound to ghcr.io" 0 0 ""
  else
    expect_code "ops_deploy: all secrets stored and GHCR_TOKEN bound to ghcr.io" 0 1 "$sec_list"
  fi

  # Deploy otel first so telemetry is listening before later operations run.
  local otel_dep
  otel_dep="$(deploy_compose ops prod "$OPS_DIR" otel)" || die "ops_deploy: deploy otel failed"
  expect_eq "ops_deploy: deploy otel succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$otel_dep")"
  wait_until 60 "otel port 4318 on $OPS_ADDR" _ops_otel_listening
  expect_code "ops_deploy: otel listens on $OPS_ADDR:4318" 0 0 ""

  # Deploy s3 and wait for signed TLS ListBuckets.
  local s3_dep
  s3_dep="$(deploy_compose ops prod "$OPS_DIR" s3)" || die "ops_deploy: deploy s3 failed"
  expect_eq "ops_deploy: deploy s3 succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$s3_dep")"
  S3_REGION=us-east-1 wait_until 60 "s3 TLS on https://$OPS_ADDR:9000" _ops_s3_tls_ready
  expect_code "ops_deploy: s3 answers signed ListBuckets over TLS" 0 0 ""

  # Assert the F30 resolved receiver reference in expanded Compose output before deploying alerts.
  local alerts_img
  alerts_img="$(env -i \
    "PATH=$PATH" \
    "HOME=$HOME" \
    "KEDGR_NETWORK=ops-prod" \
    "OPS_ADDRESS=$OPS_ADDR" \
    "ALERTS_VERSION=v1.0.1" \
    "HOOK_TOKEN=harness-secret-placeholder" \
    docker compose -f "$OPS_DIR/deploy/alerts.yml" config --images)" \
    || die "ops_deploy: failed to expand alerts Compose image"
  expect_eq "ops_deploy: alerts Compose resolves to F30 registry tag" \
    "$REG/fredimachado/ops-alerts:v1.0.1" "$alerts_img"

  local alerts_dep
  alerts_dep="$(deploy_compose ops prod "$OPS_DIR" alerts)" || die "ops_deploy: deploy alerts failed"
  expect_eq "ops_deploy: deploy alerts succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$alerts_dep")"
  wait_until 60 "alerts /health on http://$OPS_ADDR:8090" _ops_alerts_healthy
  expect_code "ops_deploy: alerts /health returns 200" 0 0 ""
}

ops_assert() {
  [[ -n "${OPS_ADDR:-}" && -n "${OPS_DIR:-}" && -n "${CA_CRT:-}" ]] \
    || die "ops_assert: call ops_stage and ops_deploy first"
  [[ -n "${S3_ACCESS_KEY:-}" && -n "${S3_SECRET_KEY:-}" && -n "${HOOK_TOKEN:-}" ]] \
    || die "ops_assert: missing credentials from ops_deploy"

  export S3_CACERT="$CA_CRT"
  export S3_REGION="us-east-1"

  # S3 bucket creation, listing, and redeploy persistence invariant.
  local bucket="ops-verify"
  s3_make_bucket "https://${OPS_ADDR}:9000" "$bucket"
  local initial_keys
  initial_keys="$(s3_keys "https://${OPS_ADDR}:9000" "$bucket" "")" \
    || die "ops_assert: s3_keys failed on empty bucket $bucket"
  expect_eq "ops_assert: new bucket $bucket starts empty" "" "$initial_keys"

  local test_body test_sha put_code
  test_body="ops-persist-$(_ops_rand_hex 8)"
  test_sha="$(printf '%s' "$test_body" | sha256sum | awk '{print $1}')"
  put_code="$(printf '%s' "$test_body" | curl -sS --max-time 30 --cacert "$CA_CRT" \
    --aws-sigv4 "aws:amz:${S3_REGION}:s3" \
    --user "${S3_ACCESS_KEY}:${S3_SECRET_KEY}" \
    -H "x-amz-content-sha256:${test_sha}" \
    -X PUT --data-binary @- \
    -o /dev/null -w '%{http_code}' \
    "https://${OPS_ADDR}:9000/${bucket}/persist.txt")" || die "ops_assert: signed PUT failed"
  expect_eq "ops_assert: signed PUT to private bucket returns 200" "200" "$put_code"

  local vol_before vol_after s3_redep keys_after got_sha
  vol_before="$(_ops_s3_data_volume_meta)" || die "ops_assert: s3 volume metadata before redeploy failed"
  s3_redep="$(deploy_compose ops prod "$OPS_DIR" s3)" || die "ops_assert: s3 redeploy failed"
  expect_eq "ops_assert: s3 redeploy succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$s3_redep")"
  wait_until 60 "s3 TLS after redeploy" _ops_s3_tls_ready

  keys_after="$(s3_keys "https://${OPS_ADDR}:9000" "$bucket" "")" \
    || die "ops_assert: s3_keys after redeploy failed"
  expect_eq "ops_assert: s3_keys keeps persist.txt after redeploy" "persist.txt" "$keys_after"
  got_sha="$(set -o pipefail; s3_get "https://${OPS_ADDR}:9000" "$bucket" persist.txt | sha256sum | awk '{print $1}')" \
    || die "ops_assert: s3_get after redeploy failed"
  expect_eq "ops_assert: s3_get SHA-256 matches after redeploy" "$test_sha" "$got_sha"
  vol_after="$(_ops_s3_data_volume_meta)" || die "ops_assert: s3 volume metadata after redeploy failed"
  expect_eq "ops_assert: s3 data volume Name|CreatedAt unchanged" "$vol_before" "$vol_after"

  # Alert receiver auth checks and kedgr alerts test delivery.
  local code_noauth code_okauth
  code_noauth="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
    -X POST -H 'Content-Type: application/json' \
    --data '{"kind":"probe","text":"noauth"}' \
    "http://${OPS_ADDR}:8090/hook")" || die "ops_assert: unauthenticated POST /hook failed"
  expect_eq "ops_assert: POST /hook without token returns 401" "401" "$code_noauth"

  code_okauth="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
    -X POST -H 'Content-Type: application/json' \
    -H "Authorization: Bearer ${HOOK_TOKEN}" \
    --data '{"kind":"probe","text":"okauth"}' \
    "http://${OPS_ADDR}:8090/hook")" || die "ops_assert: authenticated POST /hook failed"
  expect_eq "ops_assert: POST /hook with Bearer token returns 204" "204" "$code_okauth"

  local alerts_test_out
  alerts_test_out="$(k_env ops prod alerts test 2>&1)" \
    || die "ops_assert: kedgr alerts test failed: $alerts_test_out"
  expect_contains "ops_assert: kedgr alerts test reports webhook: ok" "$alerts_test_out" "webhook: ok"

  local alerts_json alerts_html
  alerts_json="$(curl -fsS --max-time 10 "http://${OPS_ADDR}:8090/alerts.json")" \
    || die "ops_assert: GET /alerts.json failed"
  if jq -e '
    [.[] | select(.kind == "test" and .project == "ops" and .environment == "prod" and ((.received // "") != ""))] | length >= 1
  ' <<<"$alerts_json" >/dev/null; then
    expect_code "ops_assert: /alerts.json has kind=test for ops/prod" 0 0 ""
  else
    expect_code "ops_assert: /alerts.json has kind=test for ops/prod" 0 1 "$alerts_json"
  fi

  alerts_html="$(curl -fsS --max-time 10 "http://${OPS_ADDR}:8090/")" \
    || die "ops_assert: GET / failed"
  # The receiver emits ten cells per row; do not borrow fields from other alerts.
  if awk 'BEGIN { RS="</tr>" }
    {
      n=split($0, cell, /<td>|<\/td>/)
      if (n == 21 && cell[4] == "ops" && cell[6] == "prod" &&
          cell[10] == "test" && index(cell[20], "test alert from kedgr")) found=1
    }
    END { exit(found ? 0 : 1) }
  ' <<<"$alerts_html"; then
    expect_code "ops_assert: / HTML test row has ops/prod, test kind and alert text" 0 0 ""
  else
    expect_code "ops_assert: / HTML test row has ops/prod, test kind and alert text" 0 1 "$alerts_html"
  fi

  # Telemetry: run another alerts deploy with otel already answering and match the exact op ID.
  local out op_id otel_cid otel_logs matched
  out="$(deploy_compose ops prod "$OPS_DIR" alerts)" || die "ops_assert: telemetry alerts deploy failed"
  expect_eq "ops_assert: telemetry alerts deploy succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$out")"
  op_id="$(_ops_single_line "alerts deploy operation ID" "$(jq -r '.id // empty' <<<"$out")")"

  otel_cid="$(server_ssh ops1 "docker ps -q --filter label=com.docker.compose.project=ops-prod-otel --filter label=com.docker.compose.service=otel")" \
    || die "ops_assert: failed to locate otel container"
  otel_cid="$(_ops_single_line "otel container ID" "$otel_cid")"

  wait_until 60 "otel collector log record for operation $op_id" _ops_otel_has_deploy_record "$otel_cid" "$op_id"
  otel_logs="$(server_ssh ops1 "docker logs '$otel_cid' 2>&1")" || die "ops_assert: failed to read otel logs"
  if matched="$(_ops_otel_record_for_deploy "$otel_logs" "$op_id")"; then
    expect_code "ops_assert: collector log record matches op $op_id (ops/alerts/deploy)" 0 0 ""
  else
    expect_code "ops_assert: collector log record matches op $op_id (ops/alerts/deploy)" 0 1 "$matched"
  fi

  # Standalone ops has no configured or reported peer.
  local cfg_json checks_json
  cfg_json="$(k_local "$OPS_DIR" prod config show --json)" || die "ops_assert: config show failed"
  expect_eq "ops_assert: standalone config show .peers is null" "null" "$(jq -r '.peers | tojson' <<<"$cfg_json")"

  checks_json="$(k_env ops prod checks --json)" || die "ops_assert: checks --json failed"
  if jq -e 'type == "array" and ([.[] | select((.name // "") | startswith("peer:"))] | length == 0)' \
    <<<"$checks_json" >/dev/null; then
    expect_code "ops_assert: checks --json has no peer: entry" 0 0 ""
  else
    expect_code "ops_assert: checks --json has no peer: entry" 0 1 "$checks_json"
  fi
}
