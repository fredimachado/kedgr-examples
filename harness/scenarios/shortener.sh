#!/usr/bin/env bash
# Deploy the shortener with the released Kedgr CLI and check both telemetry senders.
set -euo pipefail

images_ready shortener
kedgr_fetch
servers_up web1

ip=$(server_ip web1) || die "no address for web1"
[[ -n "$ip" ]] || die "empty address for web1"

DIR=/harness/home/staged/shortener
# shellcheck disable=SC2154 # REG is defined by harness/images.sh sourced by inner.sh
stage_manifest /src/shortener/.kedgr "$DIR" dev \
  "1|ssh: ops@10.0.0.5|ssh: ops@$ip" \
  "1|address: 10.0.0.5|address: $ip" \
  "1|OPENOBSERVE_ADDRESS: 10.0.0.5|OPENOBSERVE_ADDRESS: $ip" \
  "1|otlp_endpoint: http://10.0.0.5:5080/api/default|otlp_endpoint: http://$ip:5080/api/default" \
  "1|image: ghcr.io/fredimachado/shortener-api|image: $REG/fredimachado/shortener-api" \
  "1|image: public.ecr.aws/zinclabs/openobserve:|image: $REG/zinclabs/openobserve:"

cluster_setup shortener dev "$DIR" web1
printf '%s\n' not-a-real-token | secret_put shortener dev "$DIR" GHCR_TOKEN --registry ghcr.io
k_man shortener dev "$DIR" secret generate
printf '%s\n' 'Harness-Passw0rd!' | secret_put shortener dev "$DIR" ZO_ROOT_USER_PASSWORD
printf 'Authorization=Basic %s\n' "$(printf 'root@example.com:Harness-Passw0rd!' | base64 -w0)" \
  | secret_put shortener dev "$DIR" OTEL_EXPORTER_OTLP_HEADERS

telemetry_start=$(date +%s)000000
# The agent reads the telemetry header secret at deploy time. Start its receiver first.
for app in openobserve postgres redis; do
  dep=$(deploy_compose shortener dev "$DIR" "$app") || die "deploy $app failed"
  expect_eq "deploy $app: succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$dep")"
done
api_dep=$(deploy_image shortener dev "$DIR" api v1) || die "deploy api v1 failed"
expect_eq "deploy api: succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$api_dep")"

_shortener_api_healthy() {
  local ps_json
  # shellcheck disable=SC2154 # KEDGR is exported by kedgr_fetch
  ps_json=$(timeout -k 2 "${HARNESS_PROBE_TIMEOUT:-10}" "$KEDGR" ps -e dev --project shortener --json </dev/null) || return 1
  jq -e '
    [.[] | select((.app_key // .ref.name) == "api")] | length == 1 and
    (.[0].roles[] | select(.name == "web") |
      .running >= 1 and
      ([.replicas[] | select(.state == "running" and .health == "healthy")] | length >= 1))
  ' <<<"$ps_json" >/dev/null
}
wait_until 60 "api healthy in kedgr ps" _shortener_api_healthy
expect_code "ps: api web replica running and healthy" 0 0 ""

peek=$(peek_start web1 shortener-dev api-web:8080) || die "shortener forward failed"
# shellcheck disable=SC2329 # invoked by EXIT trap
_shortener_cleanup() { peek_stop web1 "$peek"; }
trap _shortener_cleanup EXIT

url='https://example.com/shortener-harness?from=kedgr&test=redirect'
payload=$(jq -cn --arg url "$url" '{url: $url}') || die "encode link payload failed"
post_resp=$(printf '%s' "$payload" | server_ssh web1 \
  "curl -fsS --max-time 10 -w '\n%{http_code}' -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8080/api/links") \
  || die "POST /api/links failed"
expect_eq "POST /api/links: 201" "201" "${post_resp##*$'\n'}"
post_body=${post_resp%$'\n'*}
printf 'POST /api/links: %s\n' "$post_body"
code=$(jq -er '.code | select(type == "string")' <<<"$post_body") || die "missing link code: $post_body"
[[ "$code" =~ ^[A-Za-z0-9]{6}$ ]] || die "invalid link code: $code"
expect_eq "POST /api/links: echoed URL" "$url" "$(jq -r '.url // empty' <<<"$post_body")"
expect_eq "POST /api/links: short URL" "/$code" "$(jq -r '.short_url // empty' <<<"$post_body")"

for cache in miss hit; do
  headers=$(server_ssh web1 "curl -sS --max-time 10 -D - -o /dev/null http://127.0.0.1:8080/$code") \
    || die "GET /$code failed"
  headers=${headers//$'\r'/}
  printf 'GET /%s (%s):\n%s\n' "$code" "$cache" "$headers"
  expect_eq "GET /$code: 302 ($cache)" "302" "$(awk 'NR == 1 {print $2}' <<<"$headers")"
  expect_eq "GET /$code: X-Cache $cache" "$cache" \
    "$(awk 'tolower($1) == "x-cache:" {print $2}' <<<"$headers")"
  expect_eq "GET /$code: Location ($cache)" "$url" \
    "$(awk 'tolower($1) == "location:" {print $2}' <<<"$headers")"
done

links=$(server_ssh web1 "curl -fsS --max-time 10 http://127.0.0.1:8080/api/links") || die "GET /api/links failed"
expect_eq "GET /api/links: created link has two hits" "2" \
  "$(jq -er --arg code "$code" '.[] | select(.code == $code) | .hits' <<<"$links")"

# Keep the last response on timeout and print a complete matching record as evidence.
oo_response=''
oo_record=''
_shortener_record() {
  local type="$1" sql="$2" query
  query=$(jq -cn --arg sql "$sql" --argjson start "$telemetry_start" --argjson end "$(date +%s)000000" \
    '{query: {sql: $sql, start_time: $start, end_time: $end, from: 0, size: 1}}') || return 1
  oo_response=$(printf '%s' "$query" | curl -sS --fail-with-body --max-time 10 \
    -u 'root@example.com:Harness-Passw0rd!' -H 'Content-Type: application/json' --data-binary @- \
    "http://$ip:5080/api/default/_search?type=$type") || return 1
  oo_record=$(jq -ce '.hits[0] | select(type == "object")' <<<"$oo_response")
}

wait_until_ok 90 _shortener_record traces \
  "SELECT * FROM default WHERE service_name = 'shortener-api' ORDER BY _timestamp DESC" \
  || die "no shortener-api span in OpenObserve: $oo_response"
expect_code "OpenObserve: app span received" 0 0 ""
printf 'OpenObserve app span: %s\n' "$oo_record"

wait_until_ok 90 _shortener_record logs \
  "SELECT * FROM default WHERE service_name = 'kedgr-agent' AND body = 'deploy succeeded' AND kedgr_project = 'shortener' AND kedgr_environment = 'dev' AND kedgr_app = 'api' AND kedgr_operation_kind = 'deploy' AND kedgr_operation_state = 'succeeded' ORDER BY _timestamp DESC" \
  || die "no kedgr-agent api deploy succeeded log in OpenObserve: $oo_response"
expect_code "OpenObserve: kedgr-agent api deploy succeeded log received" 0 0 ""
printf 'OpenObserve kedgr-agent log: %s\n' "$oo_record"

peek_stop web1 "$peek"
trap - EXIT
finish
