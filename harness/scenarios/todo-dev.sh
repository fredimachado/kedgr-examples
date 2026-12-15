#!/usr/bin/env bash
# Proving scenario for H2: deploy the real todo dev stack with the released Kedgr CLI.
set -euo pipefail

images_ready todo-dev
kedgr_fetch
servers_up dev1

ip=$(server_ip dev1) || die "no address for dev1"
[[ -n "$ip" ]] || die "empty address for dev1"

DIR=/harness/home/staged/todo
# shellcheck disable=SC2154 # REG is defined by harness/images.sh sourced by inner.sh
stage_manifest /src/todo/.kedgr "$DIR" dev \
  "1|ssh: ubuntu@192.168.50.5|ssh: ops@$ip" \
  "1|address: 192.168.50.5|address: $ip" \
  "1|image: ghcr.io/fredimachado/todo-api|image: $REG/fredimachado/todo-api"

cluster_setup todo dev "$DIR" dev1

setup_json="$HOME/setup-todo-dev.json"
[[ -f "$setup_json" ]] || die "missing setup report: $setup_json"
setup_summary=$(jq -c '{ok, project, environment, server, key_copy, steps: [.steps[] | {step, status}]}' < "$setup_json") \
  || die "failed to parse setup report: $setup_json"
printf 'setup: %s\n' "$setup_summary"
setup_ok=$(jq -r '.ok // empty' < "$setup_json") || die "failed to read .ok from setup report"
expect_eq "setup: .ok is true" "true" "$setup_ok"
key_copy=$(jq -r '.key_copy // empty' < "$setup_json") || die "failed to read .key_copy from setup report"
expect_code "setup: .key_copy recorded and exists" 1 "$([[ -n "$key_copy" && -f "$key_copy" ]] && echo 1 || echo 0)" "$key_copy"

printf '%s\n' not-a-real-token | secret_put todo dev "$DIR" GHCR_TOKEN --registry ghcr.io
k_man todo dev "$DIR" secret generate
secret_list=$(k_man todo dev "$DIR" secret list --json) || die "secret list failed"
jq -e '
  (.missing | length == 0) and
  ([.secrets[] | select(.name=="GHCR_TOKEN")] | length==1 and .[0].registry=="ghcr.io")' \
  <<<"$secret_list" >/dev/null || die "F25 secret binding check failed: $secret_list"
expect_code "secret list: no missing secrets and GHCR_TOKEN bound to ghcr.io" 0 0 ""

redis_dep=$(deploy_compose todo dev "$DIR" redis) || die "deploy redis failed"
expect_eq "deploy redis: succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$redis_dep")"

pg_dep=$(deploy_compose todo dev "$DIR" postgres) || die "deploy postgres failed"
expect_eq "deploy postgres: succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$pg_dep")"

api_dep=$(deploy_image todo dev "$DIR" api v1) || die "deploy api v1 failed"
expect_eq "deploy api v1: succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$api_dep")"

_todo_api_healthy() {
  local ps_json
  # shellcheck disable=SC2154 # KEDGR is exported by kedgr_fetch
  ps_json=$(timeout -k 2 "${HARNESS_PROBE_TIMEOUT:-10}" "$KEDGR" ps -e dev --project todo --json </dev/null 2>/dev/null) || return 1
  jq -e '
    [.[] | select((.app_key // .ref.name) == "api")] | length == 1 and
    (.[0].roles[] | select(.name == "web") |
      .running >= 1 and
      ([.replicas[] | select(.state == "running" and .health == "healthy")] | length >= 1))
  ' <<<"$ps_json" >/dev/null
}
wait_until 60 "api healthy in kedgr ps" _todo_api_healthy
expect_code "ps: api web replica running and healthy" 0 0 ""

history_json=$(k_env todo dev history api --json) || die "history api failed"
printf 'history api: %s\n' "$(jq -c '.' <<<"$history_json")"
api_digest=$(jq -r '.[0].digest // empty' <<<"$history_json") || die "failed to read api history .digest"
[[ -n "$api_digest" ]] || die "empty history .digest for api"
api_pin=$(pinned_digest "$api_digest" "$REG/fredimachado/todo-api") || die "invalid pinned digest in history: $api_digest"
if registry_has fredimachado/todo-api "$api_pin"; then
  expect_code "history api: registry has deployed digest" 0 0 ""
else
  expect_code "history api: registry has deployed digest" 0 1 "$api_digest"
fi

peek=$(peek_start dev1 todo-dev api-web:8080) || die "todo forward failed"

suffix=$(openssl rand -hex 6) || { peek_stop dev1 "$peek"; die "failed to generate random suffix"; }
[[ -n "$suffix" ]] || { peek_stop dev1 "$peek"; die "empty random suffix"; }
title="verify-todo-${suffix}"
payload=$(jq -cn --arg t "$title" '{title: $t}') || { peek_stop dev1 "$peek"; die "failed to encode todo payload"; }

post_resp=$(printf '%s' "$payload" | server_ssh dev1 \
  "curl -fsS -X POST -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8080/api/todos") \
  || { peek_stop dev1 "$peek"; die "POST /api/todos failed"; }
printf 'POST /api/todos: %s\n' "$post_resp"

todo_id=$(jq -er 'if type == "object" and (.id | type == "number") then (.id | tostring) else empty end' <<<"$post_resp") \
  || { peek_stop dev1 "$peek"; die "POST /api/todos did not return an object with numeric .id: $post_resp"; }
[[ "$todo_id" =~ ^[0-9]+$ ]] || { peek_stop dev1 "$peek"; die "expected numeric todo id, got: $todo_id"; }
expect_eq "POST /api/todos: echoed title matches" "$title" "$(jq -r '.title // empty' <<<"$post_resp")"

get_resp=$(server_ssh dev1 "curl -fsS http://127.0.0.1:8080/api/todos") \
  || { peek_stop dev1 "$peek"; die "GET /api/todos failed"; }
printf 'GET /api/todos: %s\n' "$get_resp"

match_count=$(jq -er --argjson id "$todo_id" '[.[] | select(.id == $id)] | length' <<<"$get_resp") \
  || { peek_stop dev1 "$peek"; die "GET /api/todos returned unexpected JSON: $get_resp"; }
expect_eq "GET /api/todos: exactly one element with created id" "1" "$match_count"
got_title=$(jq -r --argjson id "$todo_id" '[.[] | select(.id == $id)][0].title // empty' <<<"$get_resp") \
  || { peek_stop dev1 "$peek"; die "failed to read title from GET /api/todos"; }
expect_eq "GET /api/todos: title matches sent title" "$title" "$got_title"

peek_stop dev1 "$peek"
finish
