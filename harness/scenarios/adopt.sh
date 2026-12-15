#!/usr/bin/env bash
# Scenario for A1: take over an existing Swarm stack and Compose project with Kedgr v3.0.0.
set -euo pipefail

images_ready adopt
kedgr_fetch
servers_up tasks1

addr=$(server_ip tasks1) || die "tasks1 address"
[[ -n "$addr" ]] || die "empty tasks1 address"

DIR="$HOME/staged/tasks"
# shellcheck disable=SC2154 # REG is defined by harness/images.sh sourced by inner.sh
stage_manifest /src/adopt/.kedgr "$DIR" prod \
  "2|10.0.0.9|$addr" \
  "1|image: ghcr.io/fredimachado/todo-api|image: $REG/fredimachado/todo-api"
expect_code "A-a: staged adopt manifest validates" 0 0 ""

# 1. Verify merged config names tasks, tasks_net, tasks_api and tasksdata.
cfg_json=$(k_local "$DIR" prod config show --json) || die "config show failed"
if jq -e '
  .project == "tasks" and
  .network == "tasks_net" and
  .apps.api.roles.web.service == "tasks_api" and
  .apps.data.project_name == "tasksdata"
' <<<"$cfg_json" >/dev/null; then
  expect_code "config show: names tasks, tasks_net, tasks_api, tasksdata" 0 0 ""
else
  expect_code "config show: names tasks, tasks_net, tasks_api, tasksdata" 0 1 "$cfg_json"
fi

# Copy before/stack.yml and staged deploy/data.yml via wrapped scp.
scp /src/adopt/before/stack.yml "$DIR/deploy/data.yml" "tasks1:/home/ops/" >/dev/null

# Generate passwords once under $HOME and transfer via stdin to a mode-0600 remote file.
pg_pass=$(openssl rand -hex 16) || die "failed to generate POSTGRES_PASSWORD"
redis_pass=$(openssl rand -hex 16) || die "failed to generate REDIS_PASSWORD"
[[ -n "$pg_pass" && -n "$redis_pass" ]] || die "empty generated password"
printf 'export POSTGRES_PASSWORD=%q\nexport REDIS_PASSWORD=%q\n' "$pg_pass" "$redis_pass" \
  | server_ssh tasks1 'umask 077; cat > /home/ops/.tasks-env'

_adopt_single_line() {
  local label="$1" val="$2"
  val="${val%$'\r'}"
  if [[ -z "$val" || "$val" == *$'\n'* ]]; then
    die "expected single non-empty value for $label; got: $val"
  fi
  printf '%s\n' "$val"
}

_adopt_api_cid() {
  local cid
  cid=$(server_ssh tasks1 "docker ps -q --filter label=com.docker.swarm.service.name=tasks_api") \
    || die "inspect running tasks_api container ID"
  _adopt_single_line "running tasks_api container ID" "$cid"
}

_adopt_compose_cid() {
  local svc="$1" cid
  cid=$(server_ssh tasks1 "docker ps -aq --filter label=com.docker.compose.project=tasksdata --filter label=com.docker.compose.service=$svc") \
    || die "inspect $svc container ID"
  _adopt_single_line "$svc container ID" "$cid"
}

_adopt_identities() {
  local svc_id svc_img api_cid pg_id redis_id vol_info db_cnt
  svc_id=$(server_ssh tasks1 "docker service inspect --format '{{.ID}}' tasks_api") || die "inspect tasks_api ID"
  svc_id=$(_adopt_single_line "tasks_api service ID" "$svc_id")
  svc_img=$(server_ssh tasks1 "docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' tasks_api") || die "inspect tasks_api image"
  svc_img=$(_adopt_single_line "tasks_api image" "$svc_img")
  api_cid=$(_adopt_api_cid)
  pg_id=$(_adopt_compose_cid postgres)
  redis_id=$(_adopt_compose_cid redis)
  vol_info=$(server_ssh tasks1 "docker volume inspect --format '{{.Name}}|{{.CreatedAt}}' tasksdata_pgdata") || die "inspect tasksdata_pgdata volume"
  vol_info=$(_adopt_single_line "tasksdata_pgdata volume" "$vol_info")
  db_cnt=$(server_ssh tasks1 "docker exec '$pg_id' psql -U tasks -d tasks -Atc 'select count(*) from todos'") || die "query todos count"
  db_cnt=$(_adopt_single_line "todos count" "$db_cnt")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$svc_id" "$svc_img" "$api_cid" "$pg_id" "$redis_id" "$vol_info" "$db_cnt"
}

_adopt_data_healthy() {
  local pg_id redis_id pg_st redis_st
  pg_id=$(server_ssh tasks1 "docker ps -q --filter label=com.docker.compose.project=tasksdata --filter label=com.docker.compose.service=postgres" 2>/dev/null || true)
  redis_id=$(server_ssh tasks1 "docker ps -q --filter label=com.docker.compose.project=tasksdata --filter label=com.docker.compose.service=redis" 2>/dev/null || true)
  [[ -n "$pg_id" && "$pg_id" != *$'\n'* && -n "$redis_id" && "$redis_id" != *$'\n'* ]] || return 1
  pg_st=$(server_ssh tasks1 "docker inspect --format '{{.State.Running}}:{{.State.Health.Status}}' '$pg_id'" 2>/dev/null || true)
  redis_st=$(server_ssh tasks1 "docker inspect --format '{{.State.Running}}:{{.State.Health.Status}}' '$redis_id'" 2>/dev/null || true)
  [[ "$pg_st" == "true:healthy" && "$redis_st" == "true:healthy" ]]
}

_adopt_api_healthy() {
  local cid st
  cid=$(server_ssh tasks1 "docker ps -q --filter label=com.docker.swarm.service.name=tasks_api" 2>/dev/null || true)
  [[ -n "$cid" && "$cid" != *$'\n'* ]] || return 1
  st=$(server_ssh tasks1 "docker inspect --format '{{.State.Running}}:{{.State.Health.Status}}' '$cid'" 2>/dev/null || true)
  [[ "$st" == "true:healthy" ]]
}

_adopt_http_8080_ok() {
  local code
  code=$(server_ssh tasks1 "curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/health" 2>/dev/null || true)
  [[ "$code" == "200" ]]
}

_adopt_assert_psql() {
  local label="$1" sql="$2" want="$3" out got
  out=$(k_env tasks prod exec data --service postgres --json -- psql -U tasks -d tasks -Atc "$sql") \
    || die "kedgr exec psql failed: $sql"
  expect_eq "$label (state)" "succeeded" "$(jq -r '.state // empty' <<<"$out")"
  expect_eq "$label (exit_code)" "0" "$(jq -r '.exit_code // empty' <<<"$out")"
  got=$(jq -r '.output // empty' <<<"$out" | tr -d '\r' | sed 's/[[:space:]]*$//')
  expect_eq "$label" "$want" "$got"
}

# 2. Create the "before" deployment: Swarm manager, tasks_net, tasksdata Compose, migrate, stack deploy.
server_ssh tasks1 "docker swarm init --advertise-addr '$addr'" >/dev/null || die "swarm init failed"
server_ssh tasks1 "docker network create --driver overlay --attachable tasks_net" >/dev/null || die "network create failed"

swarm_id_before=$(server_ssh tasks1 "docker info --format '{{.Swarm.Cluster.ID}}'") || die "swarm ID before"
swarm_id_before=$(_adopt_single_line "swarm cluster ID" "$swarm_id_before")
net_id_before=$(server_ssh tasks1 "docker network inspect --format '{{.Id}}' tasks_net") || die "tasks_net ID before"
net_id_before=$(_adopt_single_line "tasks_net ID" "$net_id_before")

server_ssh tasks1 'bash -euo pipefail -c "source /home/ops/.tasks-env; docker compose -p tasksdata -f /home/ops/data.yml up -d"' \
  || die "before Compose up failed"
wait_until 90 "tasksdata postgres and redis healthy" _adopt_data_healthy

# Pull v1 once on tasks1 and resolve its tagless digest before stack deploy (kedgr#603).
server_ssh tasks1 "docker pull '$REG/fredimachado/todo-api:v1'" >&2 || die "pull todo-api:v1 failed"
repo_digest=$(server_ssh tasks1 "docker image inspect --format '{{index .RepoDigests 0}}' '$REG/fredimachado/todo-api:v1'") \
  || die "inspect todo-api:v1 RepoDigests failed"
repo_digest=$(_adopt_single_line "v1 RepoDigest" "$repo_digest")
digest=$(pinned_digest "$repo_digest" "$REG/fredimachado/todo-api") || die "invalid v1 repo digest: $repo_digest"

server_ssh tasks1 "bash -euo pipefail -c 'source /home/ops/.tasks-env; docker run --rm --network tasks_net -e DB_HOST=tasks-db -e DB_PORT=5432 -e DB_NAME=tasks -e DB_USER=tasks -e POSTGRES_PASSWORD \"$REG/fredimachado/todo-api@$digest\" /app/bin/migrate up'" \
  || die "before migration failed"

server_ssh tasks1 "bash -euo pipefail -c 'source /home/ops/.tasks-env; export TODO_API_IMAGE=\"$REG/fredimachado/todo-api@$digest\"; docker stack deploy -c /home/ops/stack.yml tasks'" \
  || die "before stack deploy failed"
wait_until 90 "before tasks_api healthy" _adopt_api_healthy
wait_until 60 "before http://127.0.0.1:8080/health 200" _adopt_http_8080_ok
expect_code "before: tasks_api healthy over published port 8080" 0 0 ""

# POST a todo with a random suffix, require 201, and GET the same numeric ID and title.
suffix=$(openssl rand -hex 6) || die "random suffix"
todo_title="adopt-todo-${suffix}"
payload=$(jq -cn --arg t "$todo_title" '{title: $t}') || die "encode todo payload"
post_out=$(printf '%s' "$payload" | server_ssh tasks1 \
  "curl -sS -w '\n%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8080/api/todos") \
  || die "before POST /api/todos failed"
post_code=$(tail -n 1 <<<"$post_out")
post_body=$(sed '$d' <<<"$post_out")
expect_eq "before: POST /api/todos returns 201" "201" "$post_code"
todo_id=$(jq -er 'if type == "object" and (.id | type == "number") then (.id | tostring) else empty end' <<<"$post_body") \
  || die "before POST /api/todos missing numeric .id: $post_body"
[[ "$todo_id" =~ ^[0-9]+$ ]] || die "expected numeric todo_id, got: $todo_id"
expect_eq "before: POST /api/todos title matches" "$todo_title" "$(jq -r '.title // empty' <<<"$post_body")"

get_before=$(server_ssh tasks1 "curl -fsS http://127.0.0.1:8080/api/todos") || die "before GET /api/todos failed"
expect_eq "before: GET /api/todos returns created row" "$todo_title" \
  "$(jq -r --argjson id "$todo_id" '[.[] | select(.id == $id)][0].title // empty' <<<"$get_before")"

# Save pre-setup object identities and database count.
snap0=$(_adopt_identities)
IFS=$'\t' read -r svc_id_0 ref api_cid_0 pg_id_0 redis_id_0 vol_0 db_cnt_0 <<<"$snap0"
ref_digest=$(pinned_digest "$ref" "$REG/fredimachado/todo-api") || die "expected tagless pinned ref on tasks_api, got: $ref"
expect_eq "before: tasks_api service digest matches v1" "$digest" "$ref_digest"
expect_eq "before: database has 1 todo" "1" "$db_cnt_0"

# 3. Install agent with kedgr setup; verify unchanged Swarm & network; verify remove refusal & disable/enable recovery.
cluster_setup tasks prod "$DIR" tasks1

swarm_id_after=$(server_ssh tasks1 "docker info --format '{{.Swarm.Cluster.ID}}'") || die "swarm ID after setup"
net_id_after=$(server_ssh tasks1 "docker network inspect --format '{{.Id}}' tasks_net") || die "tasks_net ID after setup"
expect_eq "step 1: Swarm cluster ID unchanged by setup" "$swarm_id_before" "$swarm_id_after"
expect_eq "step 1: tasks_net ID unchanged by setup" "$net_id_before" "$net_id_after"
expect_eq "step 1: identities unchanged by setup" "$snap0" "$(_adopt_identities)"

rem_rc=0
rem_out=$(k setup --remove --project tasks -e prod --manifest-dir "$DIR" --server tasks1 --dry-run 2>&1) || rem_rc=$?
expect_code "step 1 recovery: setup --remove --dry-run exits 1" 1 "$rem_rc" "$rem_out"
expect_contains "step 1 recovery: last hosted environment refusal" "$rem_out" \
  "tasks/prod is the last hosted environment and cannot be removed"

server_root tasks1 systemctl disable --now kedgr.service || die "disable kedgr.service failed"
expect_eq "step 1 recovery: identities unchanged while agent disabled" "$snap0" "$(_adopt_identities)"
get_off=$(server_ssh tasks1 "curl -fsS http://127.0.0.1:8080/api/todos") || die "GET /api/todos while agent stopped"
expect_eq "step 1 recovery: todo still served over port 8080 while agent stopped" "$todo_title" \
  "$(jq -r --argjson id "$todo_id" '[.[] | select(.id == $id)][0].title // empty' <<<"$get_off")"

server_root tasks1 systemctl enable --now kedgr.service || die "enable kedgr.service failed"
wait_until 90 "tasks agent" k_env tasks prod doctor
expect_code "step 1 recovery: agent doctor passes after re-enable" 0 0 ""

# Store the existing passwords and registry credential; verify F25 binding.
printf '%s\n' "$pg_pass" | secret_put tasks prod "$DIR" POSTGRES_PASSWORD
printf '%s\n' "$redis_pass" | secret_put tasks prod "$DIR" REDIS_PASSWORD
printf '%s\n' not-a-real-token | secret_put tasks prod "$DIR" GHCR_TOKEN --registry ghcr.io
secret_binding_check tasks prod "$DIR" GHCR_TOKEN ghcr.io
expect_code "step 2: secrets stored and GHCR_TOKEN bound to ghcr.io" 0 0 ""
expect_eq "step 2: identities unchanged by secret set" "$snap0" "$(_adopt_identities)"

# 4. Refusal on published port FIRST (A-b), then remove ONLY the port and repeat the identical dry run (A-c, A-d).
port_dry_out=""
if port_dry_out=$(deploy_image tasks prod "$DIR" api "$digest" --adopt --dry-run 2>&1); then
  expect_code "A-b: published-port dry-run refused" 1 0 "$port_dry_out"
else
  expect_code "A-b: published-port dry-run refused" 1 1 ""
  # kedgr#607: v3.0.0 returns the generic HTTP 400 message on refused adoption dry-runs.
  expect_contains "A-b: published-port dry-run refusal text (#607)" "$port_dry_out" \
    "agent returned HTTP 400: operation unavailable or invalid"
fi
expect_eq "A-d: identities unchanged after published-port dry-run refusal" "$snap0" "$(_adopt_identities)"

# Also prove the exact preflight check name via a real failed --adopt + diagnostics (changes nothing).
port_real_out=""
if port_real_out=$(deploy_image tasks prod "$DIR" api "$digest" --adopt 2>&1); then
  expect_code "A-b: published-port real adopt refused" 1 0 "$port_real_out"
else
  expect_code "A-b: published-port real adopt refused" 1 1 ""
  port_op_id=$(sed -n '/^{/,/^}/p' <<<"$port_real_out" | jq -r '.id // empty' 2>/dev/null || true)
  [[ -n "$port_op_id" ]] || die "failed to read operation ID from refused adopt output: $port_real_out"
  port_diag=$(k_env tasks prod diagnostics "$port_op_id" 2>&1) || die "diagnostics $port_op_id failed"
  expect_contains "A-b: diagnostics names preflight adoption service specification" "$port_diag" \
    "preflight adoption service specification"
fi
expect_eq "A-d: identities unchanged after failed real adopt" "$snap0" "$(_adopt_identities)"

# Remove ONLY the published port on tasks_api.
server_ssh tasks1 docker service update --publish-rm 8080 tasks_api >/dev/null || die "publish-rm 8080 failed"
wait_until 90 "tasks_api healthy after --publish-rm 8080" _adopt_api_healthy
ports_after_rm=$(server_ssh tasks1 "docker service inspect --format '{{json .Endpoint.Ports}}' tasks_api") || die "inspect ports"
if [[ "$ports_after_rm" == "null" || "$ports_after_rm" == "[]" ]]; then
  expect_code "step 3: tasks_api has no published ports" 0 0 ""
else
  expect_code "step 3: tasks_api has no published ports" 0 1 "$ports_after_rm"
fi

peek=$(peek_start tasks1 tasks_net tasks_api:8080) || die "peek_start failed"
_adopt_cleanup_peek() {
  if [[ -n "${peek:-}" ]]; then
    peek_stop tasks1 "$peek"
    peek=""
  fi
  server_ssh tasks1 "rm -f /home/ops/.tasks-env" >/dev/null 2>&1 || true
}
trap _adopt_cleanup_peek EXIT

peek_get=$(server_ssh tasks1 "curl -fsS http://127.0.0.1:8080/api/todos") || die "GET /api/todos via peek failed"
expect_eq "step 3: pre-adoption todo readable via tasks_api:8080 forward" "$todo_title" \
  "$(jq -r --argjson id "$todo_id" '[.[] | select(.id == $id)][0].title // empty' <<<"$peek_get")"

snap_adopt=$(_adopt_identities)
IFS=$'\t' read -r svc_id_post_rm ref_after_rm api_cid_post_rm pg_id_post_rm redis_id_post_rm vol_post_rm db_cnt_post_rm <<<"$snap_adopt"
expect_eq "step 3: tasks_api service ID unchanged after port removal" "$svc_id_0" "$svc_id_post_rm"
expect_eq "step 3: tasks_api image ref still equals before ref" "$ref" "$ref_after_rm"
if [[ "$api_cid_post_rm" != "$api_cid_0" ]]; then
  expect_code "step 3: Swarm restarted tasks_api task on --publish-rm 8080" 0 0 ""
else
  expect_code "step 3: Swarm restarted tasks_api task on --publish-rm 8080" 0 1 "$api_cid_post_rm"
fi
expect_eq "step 3: Postgres container ID unchanged after port removal" "$pg_id_0" "$pg_id_post_rm"
expect_eq "step 3: Redis container ID unchanged after port removal" "$redis_id_0" "$redis_id_post_rm"
expect_eq "step 3: volume unchanged after port removal" "$vol_0" "$vol_post_rm"
expect_eq "step 3: todos count unchanged after port removal" "$db_cnt_0" "$db_cnt_post_rm"

# Repeat the identical dry run after removing only the port.
api_dry=$(deploy_image tasks prod "$DIR" api "$digest" --adopt --dry-run) || die "api --adopt --dry-run failed after port removal"
expect_contains "A-c: api adoption plan lists dropped stack namespace label" "$api_dry" "com.docker.stack.namespace"
expect_contains "A-c: api adoption plan lists dropped stack image label" "$api_dry" "com.docker.stack.image"
expect_eq "A-d: identities unchanged after api --adopt --dry-run" "$snap_adopt" "$(_adopt_identities)"

# Preview Compose adoption.
data_dry=$(deploy_compose tasks prod "$DIR" data --adopt --dry-run) || die "data --adopt --dry-run failed"
if jq -e '
  .compose.project == "tasksdata" and
  ([.compose.services[] | select(.name == "postgres" and .action == "keep")] | length == 1) and
  ([.compose.services[] | select(.name == "redis" and .action == "keep")] | length == 1) and
  ([.compose.volumes[] | select(.name == "tasksdata_pgdata" and .action == "keep")] | length == 1)
' <<<"$data_dry" >/dev/null; then
  expect_code "A-c: data --adopt --dry-run keeps postgres, redis and tasksdata_pgdata" 0 0 ""
else
  expect_code "A-c: data --adopt --dry-run keeps postgres, redis and tasksdata_pgdata" 0 1 "$data_dry"
fi
expect_eq "A-d: identities unchanged after data --adopt --dry-run" "$snap_adopt" "$(_adopt_identities)"

# 5. Staged negative variants: missing project_name (dry-run only) and mismatched Postgres tag (A-e).
var_noproj="$HOME/staged/tasks-noproj"
stage_manifest /src/adopt/.kedgr "$var_noproj" prod \
  "2|10.0.0.9|$addr" \
  "1|image: ghcr.io/fredimachado/todo-api|image: $REG/fredimachado/todo-api" \
  "1|    project_name: tasksdata         # the Compose project that already runs|"

noproj_dry=$(deploy_compose tasks prod "$var_noproj" data --adopt --dry-run) || die "noproj dry-run failed"
expect_eq "wrong project_name: dry-run derives tasks-prod-data" "tasks-prod-data" \
  "$(jq -r '.compose.project // empty' <<<"$noproj_dry")"

vols_after_noproj=$(complete_listing server_root tasks1 docker volume ls --format '{{.Name}}') \
  || die "complete_listing docker volume ls failed"
if grep -Fxq -- "tasks-prod-data_pgdata" <<<"$vols_after_noproj"; then
  expect_code "wrong project_name: no tasks-prod-data_pgdata volume created" 0 1 "$vols_after_noproj"
else
  expect_code "wrong project_name: no tasks-prod-data_pgdata volume created" 0 0 ""
fi

ps_after_noproj=$(complete_listing server_root tasks1 docker ps -a --format '{{.Label "com.docker.compose.project"}}') \
  || die "complete_listing docker ps -a failed"
if grep -Fxq -- "tasks-prod-data" <<<"$ps_after_noproj"; then
  expect_code "wrong project_name: no tasks-prod-data container created" 0 1 "$ps_after_noproj"
else
  expect_code "wrong project_name: no tasks-prod-data container created" 0 0 ""
fi
expect_eq "A-d: identities unchanged after wrong project_name dry-run" "$snap_adopt" "$(_adopt_identities)"

var_pgtag="$HOME/staged/tasks-pgtag"
stage_manifest /src/adopt/.kedgr "$var_pgtag" prod \
  "2|10.0.0.9|$addr" \
  "1|image: ghcr.io/fredimachado/todo-api|image: $REG/fredimachado/todo-api" \
  "1|image: postgres:17.2-alpine|image: postgres:17.4-alpine"

pgtag_dry=$(deploy_compose tasks prod "$var_pgtag" data --adopt --dry-run) || die "pgtag dry-run failed"
if jq -e '[.compose.services[] | select(.name == "postgres" and .action == "recreate")] | length == 1' <<<"$pgtag_dry" >/dev/null; then
  expect_code "A-e: mismatched Postgres tag dry-run identifies postgres recreate" 0 0 ""
else
  expect_code "A-e: mismatched Postgres tag dry-run identifies postgres recreate" 0 1 "$pgtag_dry"
fi
expect_eq "A-d: identities unchanged after mismatched Postgres tag dry-run" "$snap_adopt" "$(_adopt_identities)"

pgtag_adopt_out=""
if pgtag_adopt_out=$(deploy_compose tasks prod "$var_pgtag" data --adopt 2>&1); then
  expect_code "A-e: mismatched Postgres tag refused on --adopt" 1 0 "$pgtag_adopt_out"
else
  expect_code "A-e: mismatched Postgres tag refused on --adopt" 1 1 ""
  expect_contains "A-e: refusal message says adoption would change" "$pgtag_adopt_out" "adoption would change"
fi
expect_eq "A-e: identities and data unchanged after mismatch refusal" "$snap_adopt" "$(_adopt_identities)"

# 6. Real adoption of data and api, first deploy of api to v2 (A-f), then allowed data recreate.
data_adopt=$(deploy_compose tasks prod "$DIR" data --adopt) || die "real data --adopt failed"
expect_eq "step 5: data --adopt succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$data_adopt")"

api_adopt=$(deploy_image tasks prod "$DIR" api "$digest" --adopt) || die "real api --adopt failed"
expect_eq "step 5: api --adopt succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$api_adopt")"
expect_eq "A-d: all identities (including API container ID) and ref identical after real adoption" "$snap_adopt" "$(_adopt_identities)"

api_v2=$(deploy_image tasks prod "$DIR" api v2) || die "deploy api v2 failed"
expect_eq "step 6: deploy api v2 succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$api_v2")"

snap_v2=$(_adopt_identities)
IFS=$'\t' read -r svc_id_v2 ref_v2 api_cid_v2 pg_id_v2 redis_id_v2 vol_v2 db_cnt_v2 <<<"$snap_v2"
expect_eq "step 6: tasks_api service ID unchanged (updated, not replaced)" "$svc_id_0" "$svc_id_v2"
if [[ "$api_cid_v2" != "$api_cid_post_rm" ]]; then
  expect_code "step 6: tasks_api task container replaced by rolling update" 0 0 ""
else
  expect_code "step 6: tasks_api task container replaced by rolling update" 0 1 "$api_cid_v2"
fi
expect_eq "A-f: Postgres container ID unchanged after api v2 deploy" "$pg_id_0" "$pg_id_v2"
expect_eq "A-f: Redis container ID unchanged after api v2 deploy" "$redis_id_0" "$redis_id_v2"
expect_eq "A-f: tasksdata_pgdata volume unchanged after api v2 deploy" "$vol_0" "$vol_v2"
expect_eq "A-f: todos count unchanged after api v2 deploy" "$db_cnt_0" "$db_cnt_v2"
if [[ "$ref_v2" != "$ref" ]]; then
  expect_code "step 6: tasks_api image ref updated to v2" 0 0 ""
else
  expect_code "step 6: tasks_api image ref updated to v2" 0 1 "$ref_v2"
fi

stack_label_v2=$(server_ssh tasks1 "docker service inspect --format '{{index .Spec.Labels \"com.docker.stack.namespace\"}}' tasks_api") \
  || die "inspect stack label after v2 deploy"
expect_eq "step 6: com.docker.stack.namespace label dropped on first deploy" "" "$stack_label_v2"

_adopt_assert_psql "A-f: kedgr exec psql todos count matches before" "select count(*) from todos" "$db_cnt_0"
_adopt_assert_psql "A-f: kedgr exec psql exact saved row" "select id,title from todos where id=$todo_id" "${todo_id}|${todo_title}"

ver_v2=$(server_ssh tasks1 "curl -fsS http://127.0.0.1:8080/version") || die "GET /version after v2 deploy"
expect_eq "step 6: /version reports v2" "v2" "$(jq -r '.version // empty' <<<"$ver_v2")"
get_v2=$(server_ssh tasks1 "curl -fsS http://127.0.0.1:8080/api/todos") || die "GET /api/todos after v2 deploy"
expect_eq "A-f: saved row readable over HTTP after v2 deploy" "$todo_title" \
  "$(jq -r --argjson id "$todo_id" '[.[] | select(.id == $id)][0].title // empty' <<<"$get_v2")"

# Only after A-f: demonstrate first deliberate data change with --allow-recreate, then return to original file.
var_label="$HOME/staged/tasks-label"
stage_manifest /src/adopt/.kedgr "$var_label" prod \
  "2|10.0.0.9|$addr" \
  "1|image: ghcr.io/fredimachado/todo-api|image: $REG/fredimachado/todo-api" \
  $'1|    image: redis:7.4-alpine|    image: redis:7.4-alpine\n    labels:\n      adopt.check: "1"'

data_recreate=$(deploy_compose tasks prod "$var_label" data --allow-recreate) || die "data --allow-recreate failed"
expect_eq "step 7: data --allow-recreate succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$data_recreate")"
pg_id_rec=$(_adopt_compose_cid postgres)
redis_id_rec=$(_adopt_compose_cid redis)
expect_eq "step 7: Postgres container ID unchanged after Redis label change" "$pg_id_0" "$pg_id_rec"
if [[ "$redis_id_rec" != "$redis_id_0" ]]; then
  expect_code "step 7: Redis container recreated with new ID" 0 0 ""
else
  expect_code "step 7: Redis container recreated with new ID" 0 1 "$redis_id_rec"
fi
redis_label_rec=$(server_ssh tasks1 "docker inspect --format '{{index .Config.Labels \"adopt.check\"}}' '$redis_id_rec'") \
  || die "inspect adopt.check label on Redis after recreate"
expect_eq "step 7: adopt.check label present on recreated Redis" "1" "$redis_label_rec"
vol_rec=$(server_ssh tasks1 "docker volume inspect --format '{{.Name}}|{{.CreatedAt}}' tasksdata_pgdata") \
  || die "inspect volume after recreate"
expect_eq "step 7: tasksdata_pgdata volume unchanged after recreate" "$vol_0" "$vol_rec"
_adopt_assert_psql "step 7: saved row intact after recreate" "select id,title from todos where id=$todo_id" "${todo_id}|${todo_title}"

data_restore=$(deploy_compose tasks prod "$DIR" data --allow-recreate) || die "data return --allow-recreate failed"
expect_eq "step 7: data return to original file succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$data_restore")"
pg_id_rest=$(_adopt_compose_cid postgres)
redis_id_rest=$(_adopt_compose_cid redis)
expect_eq "step 7: Postgres container ID unchanged after restore" "$pg_id_0" "$pg_id_rest"
if [[ "$redis_id_rest" != "$redis_id_rec" ]]; then
  expect_code "step 7: Redis container recreated with new ID on restore" 0 0 ""
else
  expect_code "step 7: Redis container recreated with new ID on restore" 0 1 "$redis_id_rest"
fi
redis_label_rest=$(server_ssh tasks1 "docker inspect --format '{{index .Config.Labels \"adopt.check\"}}' '$redis_id_rest'") \
  || die "inspect adopt.check label on Redis after restore"
expect_eq "step 7: adopt.check label removed from restored Redis" "" "$redis_label_rest"
vol_rest=$(server_ssh tasks1 "docker volume inspect --format '{{.Name}}|{{.CreatedAt}}' tasksdata_pgdata") \
  || die "inspect volume after return"
expect_eq "step 7: tasksdata_pgdata volume unchanged after return" "$vol_0" "$vol_rest"
_adopt_assert_psql "step 7: saved row intact after return" "select id,title from todos where id=$todo_id" "${todo_id}|${todo_title}"

_adopt_cleanup_peek
trap - EXIT
finish
