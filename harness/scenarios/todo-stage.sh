#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
# shellcheck source=./ops.lib.sh
source /src/harness/scenarios/ops.lib.sh
# shellcheck source=./todo-stage.lib.sh
source /src/harness/scenarios/todo-stage.lib.sh
images_ready todo-stage
kedgr_fetch
servers_up ops1 stage1
ops_stage
ops_deploy
todo_stage_stage
todo_stage_ready
ops_watch_todo "$STAGE1_ADDR"

test_backups_off_host() {
  local containers
  containers=$(complete_listing server_root stage1 docker ps -a --format '{{.Image}}') \
    || die 'cannot list stage1 images'
  [[ "$containers" != *versitygw* && "$containers" != *minio* ]] || die 'S3 container runs on stage1'
  expect_code 'backups land on ops1, not the data server' 0 0 ''
}

test_encrypted_main_db() {
  local header="$HOME/main-db-header" id listing
  s3_get "https://$OPS_ADDR:9000" todo-backups "$MAIN_DB_KEY" 0-15 > "$header"
  _todo_stage_equal 'sealed header length' 16 "$(wc -c < "$header" | tr -d ' ')"
  _todo_stage_equal 'sealed header magic' BERTHYE1 "$(head -c 8 "$header")"
  id=$(od -An -tx1 -j8 -N8 "$header" | tr -d ' \n')
  _todo_stage_equal 'sealed header uses environment key' "$KEY_ID" "$id"
  _todo_stage_equal 'sealed description uses environment key' "$KEY_ID" "$(jq -r .key_id <<<"$MAIN_DB_SIDE")"
  listing=$(k_env todo stage backup list --backup main-db --json) || die 'backup list failed'
  _todo_stage_json 'backup list key ID matches sealed header' \
    "[.[] | select(.key == \"$MAIN_DB_KEY\" and .key_id == \"$KEY_ID\")] | length == 1" "$listing"
}

test_command_restore_row() {
  k_env todo stage exec postgres --service postgres -- createdb -U todo todo_check
  k_env todo stage restore "$MAIN_DB_KEY" --exec postgres --service postgres -- \
    pg_restore -U todo -d todo_check --no-owner --exit-on-error
  # Compare the complete psql result inside the container; exec also prints operation events.
  k_env todo stage exec postgres --service postgres -- sh -ec \
    "row=\$(psql -U todo -d todo_check -Atc 'select id,title from todos where id=$TODO_ID'); test \"\$row\" = '$TODO_ID|$TODO_TITLE'; printf '%s\\n' \"\$row\"" \
    || die 'restored database does not contain exactly the saved row'
  expect_code 'command restore brings the saved todo row back' 0 0 ''
}

test_volume_restore_safety() {
  local header="$HOME/db-dumps-header" cid live before after mount out
  _todo_stage_backup db-dumps
  DUMPS_KEY=$BACKUP_KEY
  s3_get "https://$OPS_ADDR:9000" todo-backups "$DUMPS_KEY" 0-1 > "$header"
  _todo_stage_equal 'unencrypted volume backup gzip magic' 1f8b "$(od -An -tx1 "$header" | tr -d ' \n')"
  _todo_stage_json 'unencrypted description has no key ID' 'has("key_id") | not' "$BACKUP_SIDE"
  k_env todo stage restore "$DUMPS_KEY" --into todo-restore
  mount=$(server_root stage1 docker volume inspect --format '{{.Mountpoint}}' todo-restore) || die 'restore volume inspect failed'
  mount=$(_ops_single_line 'restore volume mountpoint' "$mount")
  server_root stage1 test -s "$mount/latest.dump" || die 'restore volume has no nonempty latest.dump'
  cid=$(server_root stage1 docker ps -q --filter label=com.docker.compose.project=todo-stage-postgres \
    --filter label=com.docker.compose.service=postgres) || die 'postgres container lookup failed'
  cid=$(_ops_single_line 'postgres container' "$cid")
  live=$(server_root stage1 docker inspect --format '{{range .Mounts}}{{if eq .Destination "/backups"}}{{.Name}}{{end}}{{end}}' "$cid") \
    || die 'live backups volume lookup failed'
  live=$(_ops_single_line 'live backups volume' "$live")
  before=$(server_root stage1 docker volume inspect --format '{{.Name}}|{{.CreatedAt}}' "$live") || die 'live volume inspect failed'
  before=$(_todo_stage_volume_meta 'live volume before restore' "$before") || die 'invalid live volume metadata before restore'
  if out=$(k_env todo stage restore "$DUMPS_KEY" --into "$live" 2>&1); then
    die 'restore into live volume unexpectedly succeeded'
  fi
  [[ "$out" == *'target volume already exists; choose an unused name'* ]] || die "unexpected live-volume refusal: $out"
  printf 'live volume restore refused: %s\n' "$out"
  after=$(server_root stage1 docker volume inspect --format '{{.Name}}|{{.CreatedAt}}' "$live") || die 'live volume inspect after refusal failed'
  after=$(_todo_stage_volume_meta 'live volume after restore' "$after") || die 'invalid live volume metadata after restore'
  _todo_stage_equal 'restore never recreates the live volume' "$before" "$after"
}

_todo_stage_release() {
  local history
  history=$(k_env todo stage history api --json) || die 'API history failed'
  jq -ce '[.[] | select(.id != null)] | max_by(.id)' <<<"$history" || die 'API history has no release'
}

_todo_stage_replica() {
  local ps
  ps=$(k_env todo stage ps --json) || die 'API ps failed'
  jq -ce '[.[] | select(.app_key == "api") | .roles[] | select(.name == "web") | .replicas[] |
    select(.state == "running" and .health == "healthy" and (.container_id | length > 0))] |
    if length == 1 then .[0] | {image,container_id} else error("expected exactly one healthy API replica") end' <<<"$ps"
}

test_predeploy_order() {
  local release old current before after out pair key side_key side file="$HOME/hook-payload"
  release=$(_todo_stage_release)
  _todo_stage_equal 'pre-deploy release is v1' v1 "$(jq -r .tag <<<"$release")"
  old=$(_todo_stage_replica)
  _todo_stage_image 'running API matches v1 full digest' "$(jq -r .digest <<<"$release")" "$(jq -r .image <<<"$old")"
  before=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'pre-deploy listing failed'
  printf '%s\n' deliberately-wrong-secret | secret_put todo stage "$TODO_DIR" S3_SECRET_KEY
  if out=$(deploy_image todo stage "$TODO_DIR" api v2 2>&1); then
    die 'v2 deploy ignored failed pre-deploy backup'
  fi
  [[ "$out" == *'pre-deploy backup main-db failed: upload failed'* ]] || die "unexpected deploy failure: $out"
  printf 'failed deploy: %s\n' "$out"
  current=$(_todo_stage_replica)
  _todo_stage_equal 'failed backup leaves old healthy container and image' "$old" "$current"
  after=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'failed-deploy listing failed'
  _todo_stage_equal 'failed backup leaves bucket unchanged' "$before" "$after"
  printf '%s\n' "$S3_SECRET_KEY" | secret_put todo stage "$TODO_DIR" S3_SECRET_KEY
  before=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'successful-deploy before listing failed'
  out=$(deploy_image todo stage "$TODO_DIR" api v2) || die 'v2 deploy failed with correct backup credentials'
  _todo_stage_json 'v2 deploy succeeds after backup' '.state == "succeeded"' "$out"
  V2_OP_ID=$(jq -er '.id | select(length > 0)' <<<"$out") || die 'v2 deploy missing operation ID'
  after=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'successful-deploy after listing failed'
  pair=$(backup_new_pair "$before" "$after") || die 'v2 hook did not add exactly one complete backup'
  printf 'v2 hook added exactly one pair: %s\n' "$pair"
  IFS=$'\t' read -r key side_key <<<"$pair"
  [[ "$key" == todo/stage/postgres/command/main-db/* ]] || die 'v2 hook backed up the wrong target'
  side=$(s3_get "https://$OPS_ADDR:9000" todo-backups "$side_key") || die 'hook description GET failed'
  s3_get "https://$OPS_ADDR:9000" todo-backups "$key" > "$file"
  _todo_stage_json 'v2 hook description names encrypted main-db' ".backup == \"main-db\" and .key_id == \"$KEY_ID\"" "$side"
  _todo_stage_equal 'v2 hook payload size' "$(wc -c < "$file" | tr -d ' ')" "$(jq -r .size <<<"$side")"
  _todo_stage_equal 'v2 hook payload checksum' "$(sha256sum "$file" | awk '{print $1}')" "$(jq -r .sha256 <<<"$side")"
  release=$(_todo_stage_release)
  _todo_stage_equal 'new release is v2' v2 "$(jq -r .tag <<<"$release")"
  current=$(_todo_stage_replica)
  _todo_stage_image 'healthy API matches v2 full digest' "$(jq -r .digest <<<"$release")" "$(jq -r .image <<<"$current")"
  [[ $(jq -r .container_id <<<"$old") != "$(jq -r .container_id <<<"$current")" ]] || die 'successful v2 deploy kept old container'
  expect_code 'pre-deploy backup runs before any container changes' 0 0 ''
}

test_state_snapshot() {
  local before after run key side_key side id
  before=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'state before listing failed'
  run=$(k_env todo stage state-backup --json) || die 'state backup failed'
  _todo_stage_json 'state backup succeeded' '.status == "succeeded"' "$run"
  key=$(jq -er .key <<<"$run")
  [[ "$key" == todo/stage/berthy-state/*.db ]] || die 'state snapshot has the wrong prefix or suffix'
  after=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'state after listing failed'
  side_key=$(backup_added "$before" "$after" "$key") || die 'state backup did not add exactly one pair'
  side=$(s3_get "https://$OPS_ADDR:9000" todo-backups "$side_key") || die 'state description GET failed'
  id=$(sidecar_check state "$run" "$side" todo stage) || die 'state description invalid'
  _todo_stage_equal 'state snapshot uses saved environment key' "$KEY_ID" "$id"
  printf 'state backup: %s\n' "$run"
}

test_peer_move() {
  local health omitted
  server_ssh ops1 getent hosts stage1
  health=$(server_ssh ops1 'curl -fsS --max-time 5 http://stage1:7710/healthz') || die 'hostname spelling cannot reach stage1'
  _todo_stage_json 'second peer spelling reaches agent' '. == {ok:true}' "$health"
  # Only ops_watch_todo stages the peer. Omit its apply once to expose stale settings.
  if omitted=$({
    # shellcheck disable=SC2317 # ops_watch_todo calls this command double indirectly.
    k_man() {
      if [[ "${4:-}" == apply && "$*" != *--dry-run* ]]; then
        printf '{"changes":["peers: ~ todo"]}'
      else
        local project=$1 env=$2 dir=$3
        shift 3
        _k_insert_flags 6 -e "$env" --project "$project" --manifest-dir "$dir" "$@"
      fi
    }
    ops_watch_todo stage1
  } 2>&1); then die 'omitted peer apply was accepted'; fi
  [[ "$omitted" == *'peer stored settings match new URL'* && "$omitted" == *'peers: ~ todo'* ]] || die "unexpected omitted-apply failure: $omitted"
  printf 'omitted peer apply detected: %s\n' "$omitted"
  ops_watch_todo stage1
}

_todo_stage_checks_ok() {
  local checks
  checks=$(timeout -k 2 10 "$KEDGR" checks -e stage --project todo --json </dev/null) || return 1
  jq -e '["probe:api-health","probe:ops-s3","probe:ops-alerts","peer:ops"] - [.[] | select(.state == "ok") | .name] | length == 0' <<<"$checks" >/dev/null
}

_todo_stage_alerts_ready() {
  local alerts
  alerts=$(curl -fsS --max-time 5 "http://$OPS_ADDR:8090/alerts.json") || return 1
  jq -e '[.[] | select(.project == "todo" and .environment == "stage")] |
    any(.kind == "test" and .state == "ok") and any(.kind == "deploy" and .name == "api" and .state == "succeeded" and .detail == "v2")' <<<"$alerts" >/dev/null
}

_todo_stage_telemetry_ready() {
  local cid=$1 logs
  logs=$(server_ssh ops1 "docker logs '$cid' 2>&1") || return 1
  _todo_stage_telemetry_record "$logs" "$V2_OP_ID" > "$HOME/todo-v2-otel.log"
}

test_observability() {
  local html cid health
  k_env todo stage alerts test
  wait_until 60 'todo/stage test and successful v2 deploy alerts' _todo_stage_alerts_ready
  html=$(curl -fsS --max-time 5 "http://$OPS_ADDR:8090/") || die 'receiver page failed'
  awk 'BEGIN {RS="</tr>"} {
    n=split($0,cell,/<td>|<\/td>/)
    if(n==21 && cell[4]=="todo" && cell[6]=="stage" && cell[10]=="test" && index(cell[20],"test alert from kedgr")) found=1
  } END {exit !found}' <<<"$html" || die 'receiver page missing todo/stage test row'
  wait_until 180 'todo probes and peer:ops ok' _todo_stage_checks_ok
  wait_until 180 'ops peer:todo still ok' _todo_stage_peer_ok
  health=$(server_ssh ops1 "curl -fsS --max-time 5 http://$STAGE1_ADDR:7710/healthz") || die 'unauthenticated agent health failed'
  _todo_stage_json 'agent health needs no token' '. == {ok:true}' "$health"
  cid=$(server_ssh ops1 'docker ps -q --filter label=com.docker.compose.project=ops-prod-otel --filter label=com.docker.compose.service=otel') || die 'collector lookup failed'
  cid=$(_ops_single_line 'collector container' "$cid")
  wait_until 60 'collector record for successful v2 operation' _todo_stage_telemetry_ready "$cid"
  cat "$HOME/todo-v2-otel.log"
  expect_code 'alerts, receiver page, probes, peers and v2 telemetry agree' 0 0 ''
}

test_backups_off_host
test_encrypted_main_db
test_command_restore_row
test_volume_restore_safety
test_predeploy_order
test_state_snapshot
test_peer_move
test_observability
finish
