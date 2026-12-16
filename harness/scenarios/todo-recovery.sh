#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
# shellcheck source=./ops.lib.sh
source /src/harness/scenarios/ops.lib.sh
# shellcheck source=./todo-stage.lib.sh
source /src/harness/scenarios/todo-stage.lib.sh
images_ready todo-recovery
kedgr_fetch
servers_up ops1 stage1
ops_stage
ops_deploy
todo_stage_stage
todo_stage_ready
ops_watch_todo "$STAGE1_ADDR"

umask 077
check() { printf '\nCHECK %s\n' "$*"; }
eq() { _todo_stage_equal "$@"; printf 'EVIDENCE %s: %s\n' "$1" "$3"; }
json() { _todo_stage_json "$@"; }
url() { jq -er '.projects.todo.environments.stage.url' "$KEDGR_CONFIG"; }
history_latest_release() {
  local history
  history=$(k_env todo stage history "$1" --json) || die 'release history request failed'
  [[ -n "$history" ]] || die 'release history is empty'
  jq -ce --arg repo "$REG/fredimachado/todo-api" '
    [.[] | select(.id != null)][0] |
    select((.id | type == "number" and . > 0 and floor == .) and .tag == "v1" and
      (.operation_id | type == "string" and length > 0) and
      (.digest | type == "string" and startswith($repo + "@") and
        (ltrimstr($repo + "@") | test("^sha256:[0-9a-f]{64}$")))) |
    {id,digest,tag,operation_id}' <<<"$history" || die 'release history needs a complete v1 release with a full pinned reference'
}
target_prepare() {
  local name=$1 pin=$2 code repo="$REG/fredimachado/todo-api" pull_ref
  [[ "$pin" =~ ^sha256:[0-9a-f]{64}$ ]] || die 'bad target pin'
  pull_ref="$repo@$pin"
  pinned_digest "$pull_ref" "$repo" >/dev/null || die 'bad target pull reference'
  server_start "$name"
  TARGET_ADDR=$(server_ip "$name")
  [[ "$TARGET_ADDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$TARGET_ADDR" != "$STAGE1_ADDR" && "$TARGET_ADDR" != "${STAGE2_ADDR:-}" && "$TARGET_ADDR" != "$OPS_ADDR" ]] || die 'target address is empty, invalid or reused'
  server_trust_ca "$name" "$CA_CRT"
  code=$(server_ssh "$name" "curl -sS --max-time 10 -o /dev/null -w '%{http_code}' https://$OPS_ADDR:9000/")
  eq "$name unsigned S3 TLS status" 403 "$code"
  printf 'TARGET %s addr=%s pull=%s@%s\n' "$name" "$TARGET_ADDR" "$repo" "$pin"
  server_root "$name" docker pull "$pull_ref"
  server_root "$name" docker image inspect --format '{{json .RepoDigests}}' "$pull_ref"
}
row_http() {
  local srv=$1 require_cache=${2:-} peek response headers got cache
  peek=$(peek_start "$srv" todo-stage api-web:8080) || die 'cannot start todo peek'
  response=$(server_ssh "$srv" 'curl -fsS --max-time 10 -D - http://127.0.0.1:8080/api/todos') \
    || { peek_stop "$srv" "$peek"; die "$srv todo HTTP request failed"; }
  peek_stop "$srv" "$peek"
  response=${response//$'\r'/}
  [[ "$response" == *$'\n\n'* ]] || die 'todo HTTP response lacks headers'
  headers=${response%%$'\n\n'*}
  got=${response#*$'\n\n'}
  [[ -n "$got" ]] || die 'todo HTTP response has no row data'
  if [[ -n "$require_cache" ]]; then
    cache=$(awk 'tolower($1) == "x-cache:" {print tolower($2)}' <<<"$headers") || die 'cannot read todo cache header'
    [[ "$cache" == hit ]] || die "$srv first GET after warm needs X-Cache: hit"
    printf 'HTTP %s X-Cache: %s\n' "$srv" "$cache"
  fi
  json "$srv saved HTTP row" "[.[] | select(.id == $TODO_ID and .title == \"$TODO_TITLE\")] | length == 1" "$got"
  printf 'HTTP %s: %s\n' "$srv" "$got"
}
remote_mode() {
  local metadata
  metadata=$(server_root "$1" stat -c '%U:%G %a' "$2") || die 'cannot read remote ownership and mode'
  eq "$1 ownership and mode for $2" "$3" "$metadata"
}
sql_row_check() {
  jq -e --arg row "$2" '
    .kind == "exec" and .state == "succeeded" and .exit_code == 0 and
    .output == ($row + "\n")' <<<"$1" >/dev/null || die 'SQL command output differs from saved row'
}
todo_peer_ops_ok() {
  local checks
  checks=$(timeout -k 2 10 "$KEDGR" checks -e stage --project todo --json) || return 1
  jq -e 'any(.[]; .name == "peer:ops" and .state == "ok")' <<<"$checks" >/dev/null
}

check '1 source URL, saved key, full history pin and stage2 preparation'
eq 'source CLI URL' "http://$STAGE1_ADDR:7710" "$(url)"
eq 'saved key mode' 600 "$(stat -c %a "$KEY_FILE")"
eq 'saved key bytes' 32 "$(wc -c < "$KEY_FILE" | tr -d ' ')"
printf 'KEY_FILE=%s KEY_ID=%s\n' "$KEY_FILE" "$KEY_ID"
token_env=$(jq -er '.projects.todo.environments.stage.token_env' "$KEDGR_CONFIG")
original_token=${!token_env}
repo=$REG/fredimachado/todo-api
release=$(history_latest_release api) || die 'cannot capture source release'
ref=$(jq -er .digest <<<"$release") || die 'source release has no digest'
digest=$(pinned_digest "$ref" "$repo") || die 'bad history pin before registry access'
registry_has fredimachado/todo-api "$digest" || die 'history pin absent in registry'
printf 'SOURCE_RELEASE=%s\n' "$release"
target_prepare stage2 "$digest"
STAGE2_ADDR=$TARGET_ADDR

check '2 noninteractive migrate dry run, then move with original token'
for mode in dry real; do
  args=(); [[ "$mode" != dry ]] || args=(--dry-run)
  report="$HOME/migrate-$mode.json"
  k migrate --project todo -e stage --manifest-dir "$TODO_DIR" \
    --host "ops@$STAGE2_ADDR" --listen "$STAGE2_ADDR:7710" \
    --binary "$KEDGR" --no-install-docker --json "${args[@]}" > "$report"
  cat "$report"
  json "migrate $mode report" '.ok == true' "$(cat "$report")"
done
eq 'target CLI URL' "http://$STAGE2_ADDR:7710" "$(url)"
[[ "${!token_env}" == "$original_token" ]] || die 'migration replaced original token'
doctor=$(k_env todo stage doctor --json)
eq 'original token retains environment key' "$KEY_ID" "$(jq -er .key_id <<<"$doctor")"
printf 'MOVED_DOCTOR=%s\n' "$doctor"

check '3 F26 first cutover, row and stopped old workloads'
ops_watch_todo "$STAGE2_ADDR"
row_http stage2
listing=$(complete_listing server_root stage1 docker ps --format '{{.ID}} {{.Names}} {{.Labels}}') || die 'cannot list source workloads'
printf 'SOURCE_RUNNING_COMPLETE=%s\n' "$listing"
[[ "$listing" != *todo-stage* && "$listing" != *kedgr.project=todo* ]] || die 'source still runs todo'

check '4 old-copy cleanup dry run and real after peer gate'
for mode in dry real; do
  args=(); [[ "$mode" != dry ]] || args=(--dry-run)
  k migrate --project todo -e stage --manifest-dir "$TODO_DIR" --cleanup \
    --host "ops@$STAGE1_ADDR" --json "${args[@]}" > "$HOME/cleanup-$mode.json"
  cat "$HOME/cleanup-$mode.json"
  json "cleanup $mode report" '.ok == true' "$(cat "$HOME/cleanup-$mode.json")"
done
eq 'cleanup preserves target URL' "http://$STAGE2_ADDR:7710" "$(url)"
k_env todo stage doctor --json
_todo_stage_peer_health "$STAGE2_ADDR" 'after cleanup'

check '5 actual agent state path and post-move state snapshot on ops'
state_dir=$(server_root stage2 cat /etc/kedgr/agent.json | jq -er '.environments[] | select(.project == "todo" and .environment == "stage") | .state_dir') || die 'cannot read stage state directory'
eq 'actual stage state path' /var/lib/kedgr/environments/todo/stage/state "$state_dir"
remote_mode stage2 "$state_dir" 'kedgr:kedgr 700'
eq 'saved key remains private' 600 "$(stat -c %a "$KEY_FILE")"
[[ -r "$KEY_FILE" ]] || die 'saved key unreadable'
release=$(history_latest_release api) || die 'cannot capture migrated release'
eq 'migrated history full digest' "$ref" "$(jq -r .digest <<<"$release")"
secrets=$(k_man todo stage "$TODO_DIR" secret list --json | jq -ce '[.secrets[].name] | sort | select(length > 0)') || die 'cannot capture secret inventory'
[[ -n "$secrets" ]] || die 'secret inventory is empty'
printf 'SNAPSHOT_RELEASE=%s\nSNAPSHOT_SECRETS=%s\n' "$release" "$secrets"
before=$(s3_keys "https://$OPS_ADDR:9000" todo-backups todo/stage/berthy-state/) || die 'cannot list state snapshots before backup'
run=$(k_env todo stage state-backup --json) || die 'cannot capture state backup'
[[ -n "$run" ]] || die 'state backup report is empty'
json 'post-move state upload succeeded' '.status == "succeeded"' "$run"
snapshot_key=$(jq -er .key <<<"$run") || die 'state backup has no payload key'
[[ "$snapshot_key" == todo/stage/berthy-state/*.db ]] || die 'wrong snapshot key'
after=$(s3_keys "https://$OPS_ADDR:9000" todo-backups todo/stage/berthy-state/) || die 'cannot list state snapshots after backup'
[[ -n "$after" ]] || die 'state snapshot listing is empty after backup'
side_key=$(backup_added "$before" "$after" "$snapshot_key") || die 'cannot identify state backup pair'
[[ -n "$side_key" ]] || die 'state backup description key is empty'
side=$(s3_get "https://$OPS_ADDR:9000" todo-backups "$side_key") || die 'cannot fetch state backup description'
[[ -n "$side" ]] || die 'state backup description is empty'
snapshot_key_id=$(sidecar_check state "$run" "$side" todo stage) || die 'cannot validate state backup description'
eq 'state snapshot key ID' "$KEY_ID" "$snapshot_key_id"
printf 'STATE_RUN=%s\nSTATE_SIDECAR=%s\nMAIN_DB_KEY=%s\n' "$run" "$side" "$MAIN_DB_KEY"

check '6 replacement preparation and noninteractive root state-restore'
target_prepare stage3 "$digest"
STAGE3_ADDR=$TARGET_ADDR
d stop stage2
eq 'lost server is stopped' false "$(d inspect --format '{{.State.Running}}' stage2)"
remote_stage=$(server_ssh stage3 'umask 077; mktemp -d /home/ops/recovery.XXXXXX')
scp "$KEDGR" "$KEY_FILE" "stage3:$remote_stage/"
remote_key=/var/lib/kedgr/recovery.key
server_root stage3 install -m 755 "$remote_stage/kedgr" /usr/local/bin/kedgr
server_root stage3 install -d -m 700 /var/lib/kedgr
server_root stage3 install -o root -g root -m 600 "$remote_stage/$(basename "$KEY_FILE")" "$remote_key"
remote_mode stage3 "$remote_key" 'root:root 600'
# shellcheck disable=SC2016 # The remote root shell expands these arguments and credentials.
printf '%s\n%s\n' "$S3_ACCESS_KEY" "$S3_SECRET_KEY" | d exec -i stage3 sh -ec '
  umask 077
  IFS= read -r KEDGR_S3_ACCESS_KEY
  IFS= read -r KEDGR_S3_SECRET_KEY
  export KEDGR_S3_ACCESS_KEY KEDGR_S3_SECRET_KEY
  kedgr state-restore --project todo --endpoint "https://$1:9000" \
    --bucket todo-backups --region us-east-1 --object "$2" \
    --out "$3" --key-file "$4"
' sh "$OPS_ADDR" "$snapshot_key" "$state_dir" "$remote_key"
remote_mode stage3 "$state_dir" 'root:root 700'
server_root stage3 rm -f "$remote_key" "$remote_stage/kedgr" "$remote_stage/$(basename "$KEY_FILE")"
server_root stage3 rmdir "$remote_stage"

check '7 setup with saved key, old-token refusal and new token export'
report=$HOME/rebuilt-setup.json
: > "$report"; chmod 600 "$report"
k setup --project todo -e stage --manifest-dir "$TODO_DIR" --host "ops@$STAGE3_ADDR" \
  --listen "$STAGE3_ADDR:7710" --key-file "$KEY_FILE" --binary "$KEDGR" \
  --no-install-docker --show-token --json > "$report" || die 'rebuilt setup failed'
jq -e '.ok == true' "$report" >/dev/null 2>&1 || die 'rebuilt setup failed'
eq 'rebuilt CLI URL' "http://$STAGE3_ADDR:7710" "$(url)"
if old_out=$(k_env todo stage doctor --json 2>&1); then die 'old token works on rebuilt agent'; fi
[[ "$old_out" == *'HTTP 401: unauthorized'* ]] || die "unexpected old-token refusal: $old_out"
printf 'OLD_TOKEN_REFUSED=%s\n' "$old_out"
setup_token_export "$report" todo stage
[[ "${!token_env}" != "$original_token" ]] || die 'setup did not replace admin token'
doctor=$(k_env todo stage doctor --json)
eq 'rebuilt doctor key ID' "$KEY_ID" "$(jq -er .key_id <<<"$doctor")"
printf 'REBUILT_DOCTOR=%s\n' "$doctor"
remote_mode stage3 "$state_dir" 'kedgr:kedgr 700'

check '8 F26 second cutover, restored history and secret inventory before redeploy'
ops_watch_todo "$STAGE3_ADDR"
restored_release=$(history_latest_release api) || die 'cannot capture restored release'
eq 'restored release four fields' "$(jq -cS . <<<"$release")" "$(jq -cS . <<<"$restored_release")"
restored_secrets=$(k_man todo stage "$TODO_DIR" secret list --json | jq -ce '[.secrets[].name] | sort | select(length > 0)') || die 'cannot capture restored secret inventory'
[[ -n "$restored_secrets" ]] || die 'restored secret inventory is empty'
eq 'restored secret names' "$secrets" "$restored_secrets"
secret_binding_check todo stage "$TODO_DIR" GHCR_TOKEN ghcr.io
for value in "$S3_ACCESS_KEY" "$S3_SECRET_KEY" "$original_token" "${!token_env}"; do
  scan_code=0
  grep -rFq -f <(printf '%s\n' "$value") /logs || scan_code=$?
  [[ "$scan_code" == 1 ]] || die 'credential log scan failed or found a secret'
done
printf 'PASS no S3 credentials or admin tokens in /logs\n'

check '9 bare suffix redeploy, original PostgreSQL dump restore, SQL then cache warm'
for app in redis postgres; do
  dep=$(deploy_compose todo stage "$TODO_DIR" "$app")
  json "rebuilt $app deployed" '.state == "succeeded"' "$dep"
done
dep=$(deploy_image todo stage "$TODO_DIR" api "$digest")
json 'rebuilt API digest deployment' '.state == "succeeded"' "$dep"
printf 'API_REDEPLOY=%s\n' "$dep"
k_env todo stage restore "$MAIN_DB_KEY" --exec postgres --service postgres -- \
  pg_restore -U todo -d todo --clean --if-exists --no-owner --exit-on-error
sql_json=$(k_env todo stage exec postgres --service postgres --json -- psql -U todo -d todo -Atc "select id,title from todos where id=$TODO_ID")
printf 'SQL_JSON=%s\n' "$sql_json"
sql_row_check "$sql_json" "$TODO_ID|$TODO_TITLE"
printf 'PASS SQL saved row exactly, including final newline: %s\n' "$(jq -c .output <<<"$sql_json")"
k_man todo stage "$TODO_DIR" warm
row_http stage3 hit
wait_until 180 'todo peer ops healthy after rebuild' todo_peer_ops_ok
wait_until 180 'ops peer todo healthy after rebuild' _todo_stage_peer_ok
todo_checks=$(k_env todo stage checks --json) || die 'cannot capture todo checks'
ops_checks=$(k_env ops prod checks --json) || die 'cannot capture ops checks'
[[ -n "$todo_checks" && -n "$ops_checks" ]] || die 'peer check output is empty'
json 'final peer ops healthy' 'any(.[]; .name == "peer:ops" and .state == "ok")' "$todo_checks"
json 'final peer todo healthy' 'any(.[]; .name == "peer:todo" and .state == "ok")' "$ops_checks"
printf 'FINAL_TODO_PEER=%s\n' "$(jq -c '[.[] | select(.name == "peer:ops")]' <<<"$todo_checks")"
printf 'FINAL_OPS_PEER=%s\n' "$(jq -c '[.[] | select(.name == "peer:todo")]' <<<"$ops_checks")"

check '10 dispose lost server only after replacement passes'
eq 'lost server still stopped at disposal gate' false "$(d inspect --format '{{.State.Running}}' stage2)"
server_destroy stage2
containers=$(complete_listing d ps -a --format '{{.Names}}') || die 'cannot list final containers'
[[ -n "$containers" ]] || die 'final container listing is empty'
volumes=$(complete_listing d volume ls --format '{{.Name}}') || die 'cannot list final volumes'
[[ -n "$volumes" ]] || die 'final volume listing is empty'
printf 'FINAL_CONTAINERS=%s\nFINAL_VOLUMES=%s\n' "$containers" "$volumes"
[[ "$containers" != *stage2* && "$volumes" != *stage2* ]] || die 'lost server still exists'
finish
