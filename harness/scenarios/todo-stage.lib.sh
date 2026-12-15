#!/usr/bin/env bash
# Shared starting point for todo-stage and todo-recovery. Requires inner.sh and ops.lib.sh.

_todo_stage_equal() {
  [[ "$2" == "$3" ]] || die "$1: expected '$2', got '$3'"
  expect_eq "$1" "$2" "$3"
}

_todo_stage_json() {
  jq -e "$2" <<<"$3" >/dev/null || die "$1: invalid evidence: $3"
  expect_code "$1" 0 0 ''
}

_todo_stage_image() {
  pinned_digest "$2" "$REG/fredimachado/todo-api" >/dev/null || die "$1: invalid release digest"
  pinned_digest "$3" "$REG/fredimachado/todo-api" >/dev/null || die "$1: invalid replica digest"
  _todo_stage_equal "$1" "$2" "$3"
}

_todo_stage_volume_meta() {
  local meta
  meta=$(_ops_single_line "$1" "$2") || die "$1: invalid volume metadata"
  [[ "$meta" =~ ^[^\|[:space:]]+\|[^\|[:space:]]+$ ]] || die "$1: expected one nonempty Name|CreatedAt"
  printf '%s\n' "$meta"
}

todo_stage_stage() {
  TODO_DIR="$HOME/staged/todo"
  STAGE1_ADDR=$(server_ip stage1) || die 'todo stage: no stage1 address'
  STAGE1_ADDR=$(_ops_single_line 'stage1 address' "$STAGE1_ADDR")
  stage_manifest /src/todo/.kedgr "$TODO_DIR" stage \
    "2|10.0.0.7|$STAGE1_ADDR" "5|10.0.0.8|$OPS_ADDR" \
    "1|image: ghcr.io/fredimachado/todo-api|image: $REG/fredimachado/todo-api"
  k_local "$TODO_DIR" stage config show --origin
  k_local "$TODO_DIR" dev config validate
  k_local "$TODO_DIR" prod config validate
}

_todo_stage_backup() {
  local name=$1 before after side_key
  before=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'backup: before listing failed'
  BACKUP_RUN=$(k_env todo stage backup run "$name" --json) || die "backup $name failed"
  _todo_stage_json "backup $name succeeded" '.status == "succeeded"' "$BACKUP_RUN"
  BACKUP_KEY=$(jq -er .key <<<"$BACKUP_RUN") || die 'backup: missing payload key'
  after=$(s3_keys "https://$OPS_ADDR:9000" todo-backups '') || die 'backup: after listing failed'
  side_key=$(backup_added "$before" "$after" "$BACKUP_KEY") || die 'backup: expected exactly one pair'
  BACKUP_SIDE=$(s3_get "https://$OPS_ADDR:9000" todo-backups "$side_key") || die 'backup: description download failed'
  sidecar_check backup "$BACKUP_RUN" "$BACKUP_SIDE" todo stage
  printf 'backup %s: %s\n' "$name" "$BACKUP_RUN"
}

todo_stage_ready() {
  server_trust_ca stage1 "$CA_CRT"
  export S3_CACERT="$CA_CRT" S3_REGION=us-east-1
  s3_make_bucket "https://$OPS_ADDR:9000" todo-backups
  cluster_setup todo stage "$TODO_DIR" stage1

  local cfg sec dep peek payload post get name
  k_local "$OPS_DIR" prod config validate
  cfg=$(k_local "$OPS_DIR" prod config show --json) || die 'ops config show failed'
  _todo_stage_json 'ops config remains standalone' \
    '.project == "ops" and .peers == null and .apps.s3.kind == "compose" and .apps.alerts.kind == "compose" and .apps.otel.kind == "compose"' "$cfg"
  k_local "$TODO_DIR" stage config validate
  cfg=$(k_local "$TODO_DIR" stage config show --json) || die 'todo config show failed'
  _todo_stage_json 'todo stage resolved config and preserved hooks' \
    ".project == \"todo\" and .peers == {ops:\"http://$OPS_ADDR:7710\"} and .apps.api.image == \"$REG/fredimachado/todo-api\" and .apps.postgres.kind == \"compose\" and .apps.redis.kind == \"compose\" and ([.apps.api.hooks.pre_deploy[] | select(.backup == \"main-db\")] | length == 1) and ([.apps.api.hooks.post_deploy[] | select(.run == [\"/app/bin/warm-cache\"])] | length == 1)" "$cfg"
  for name in S3_ACCESS_KEY S3_SECRET_KEY; do
    printf '%s\n' "${!name}" | secret_put todo stage "$TODO_DIR" "$name"
  done
  printf '%s\n' "http://$OPS_ADDR:8090/hook" | secret_put todo stage "$TODO_DIR" ALERT_WEBHOOK_URL
  printf '%s\n' "Authorization=Bearer%20$HOOK_TOKEN" | secret_put todo stage "$TODO_DIR" ALERT_WEBHOOK_HEADERS
  printf '%s\n' not-a-real-token | secret_put todo stage "$TODO_DIR" GHCR_TOKEN --registry ghcr.io
  k_man todo stage "$TODO_DIR" secret generate
  secret_binding_check todo stage "$TODO_DIR" GHCR_TOKEN ghcr.io
  secret_binding_check ops prod "$OPS_DIR" GHCR_TOKEN ghcr.io
  sec=$(k_man todo stage "$TODO_DIR" secret list --json) || die 'todo secret list failed'
  _todo_stage_json 'todo secret isolation' \
    '(.missing | length == 0) and ([.secrets[].name] | index("S3_ACCESS_KEY") != null and index("S3_SECRET_KEY") != null and index("ALERT_WEBHOOK_URL") != null and index("ALERT_WEBHOOK_HEADERS") != null and index("POSTGRES_PASSWORD") != null and index("REDIS_PASSWORD") != null and index("S3_ROOT_ACCESS_KEY") == null)' "$sec"
  sec=$(k_man ops prod "$OPS_DIR" secret list --json) || die 'ops secret list failed'
  _todo_stage_json 'ops secret isolation' \
    '(.missing | length == 0) and ([.secrets[].name] | index("S3_ROOT_ACCESS_KEY") != null and index("S3_ROOT_SECRET_KEY") != null and index("HOOK_TOKEN") != null and index("S3_ACCESS_KEY") == null)' "$sec"
  for name in redis postgres; do
    dep=$(deploy_compose todo stage "$TODO_DIR" "$name") || die "deploy $name failed"
    _todo_stage_json "deploy $name" '.state == "succeeded"' "$dep"
  done
  dep=$(deploy_image todo stage "$TODO_DIR" api v1) || die 'deploy api v1 failed'
  _todo_stage_json 'deploy api v1' '.state == "succeeded"' "$dep"
  peek=$(peek_start stage1 todo-stage api-web:8080) || die 'todo peek failed'
  TODO_TITLE="stage$(_ops_rand_alnum 16)"
  payload=$(jq -cn --arg t "$TODO_TITLE" '{title:$t}')
  post=$(printf '%s' "$payload" | server_ssh stage1 \
    'curl -fsS -X POST -H "Content-Type: application/json" --data-binary @- http://127.0.0.1:8080/api/todos') \
    || { peek_stop stage1 "$peek"; die 'todo POST failed'; }
  TODO_ID=$(jq -er '.id | select(type == "number")' <<<"$post") || die 'todo missing numeric ID'
  [[ "$TODO_ID" =~ ^[0-9]+$ ]] || die 'todo invalid numeric ID'
  get=$(server_ssh stage1 'curl -fsS http://127.0.0.1:8080/api/todos') \
    || { peek_stop stage1 "$peek"; die 'todo GET failed'; }
  peek_stop stage1 "$peek"
  _todo_stage_json 'todo row created through HTTP' \
    "[.[] | select(.id == $TODO_ID and .title == \"$TODO_TITLE\")] | length == 1" "$get"
  _todo_stage_backup main-db
  export MAIN_DB_KEY=$BACKUP_KEY
  MAIN_DB_SIDE=$BACKUP_SIDE
  KEY_FILE=$(jq -er '.key_copy // empty' "$HOME/setup-todo-stage.json") || die 'setup saved no usable key'
  [[ -f "$KEY_FILE" && ! -L "$KEY_FILE" && "$(realpath "$KEY_FILE")" == "$HOME/"* ]] || die 'key copy is not a regular file under run home'
  _todo_stage_equal 'key copy mode' 600 "$(stat -c %a "$KEY_FILE")"
  _todo_stage_equal 'key copy bytes' 32 "$(wc -c < "$KEY_FILE" | tr -d ' ')"
  KEY_ID=$(jq -er .key_id <<<"$MAIN_DB_SIDE") || die 'main-db description missing key ID'
  _todo_stage_equal 'key copy filename' "kedgr.todo.stage.$KEY_ID.key" "$(basename "$KEY_FILE")"
  cfg=$(k_env todo stage doctor --json) || die 'todo doctor failed'
  _todo_stage_equal 'doctor key ID' "$KEY_ID" "$(jq -r .key_id <<<"$cfg")"
}

_todo_stage_peer_ok() {
  local checks
  checks=$(timeout -k 2 10 "$KEDGR" checks -e prod --project ops --json </dev/null) || return 1
  jq -e '[.[] | select(.name == "peer:todo")] | length == 1 and .[0].state == "ok"' <<<"$checks" >/dev/null
}

_todo_stage_telemetry_record() {
  local logs=$1 op_id=$2
  awk -v id="$op_id" '
    function check_record() {
      if (index(rec,"kedgr.operation.id: Str(" id ")") && index(rec,"kedgr.project: Str(todo)") &&
          index(rec,"kedgr.environment: Str(stage)") && index(rec,"kedgr.app: Str(api)") &&
          index(rec,"kedgr.operation.kind: Str(deploy)") && index(rec,"kedgr.operation.state: Str(succeeded)")) {
        printf "%s",rec; found=1
      }
    }
    /^LogRecord #[0-9]+/ {if(active) check_record(); active=1; rec=$0 "\n"; next}
    /(^|[[:space:]]info[[:space:]]+)(ResourceLog|ScopeLogs|ResourceMetrics|ScopeMetrics) #[0-9]+/ {
      if(active) check_record(); active=0; rec=""; next
    }
    active {rec=rec $0 "\n"}
    END {if(active) check_record(); exit !found}
  ' <<<"$logs"
}

_todo_stage_peer_health() {
  local addr=$1 phase=$2 response status body
  response=$(server_ssh ops1 "curl -fsS --max-time 5 -w '\n%{http_code}' http://$addr:7710/healthz") || die "peer health request $phase failed"
  status=$(tail -n 1 <<<"$response")
  body=$(sed '$d' <<<"$response")
  _todo_stage_equal "peer health $phase HTTP status" 200 "$status"
  _todo_stage_json "new peer answers $phase" '.ok == true' "$body"
}

ops_watch_todo() {
  local addr=$1 entry canonical resolved expected cfg applied clean marker
  marker='peers: + todo'
  [[ -z "${_TODO_STAGE_OPS_PEER_URL:-}" ]] || marker='peers: ~ todo'
  entry=$(jq -er '.projects.todo.environments.stage.url' "$KEDGR_CONFIG") || die 'missing todo CLI URL'
  canonical=$(jq -ern --arg url "$entry" '$url | capture("^http://(?<host>[^:/]+):7710/?$").host') || die 'todo CLI URL must use port 7710'
  [[ "$addr" =~ ^[A-Za-z0-9.-]+$ ]] || die 'invalid fixture host'
  resolved=$(server_ssh ops1 "getent ahostsv4 '$addr'" | awk '{print $1}' | LC_ALL=C sort -u) || die 'fixture host resolution failed'
  expected=$(server_ssh ops1 "getent ahostsv4 '$canonical'" | awk '{print $1}' | LC_ALL=C sort -u) || die 'CLI host resolution failed'
  [[ -n "$resolved" && "$resolved" == "$expected" ]] || die 'fixture host differs from canonical CLI address'
  _todo_stage_peer_health "$addr" 'before apply'
  stage_manifest /src/ops/.kedgr "$OPS_DIR" prod "${OPS_RULES[@]}" \
    "1|# peers: {todo: \"http://10.0.0.7:7710\"}|peers: {todo: \"http://$addr:7710\"}" || die 'peer staging failed'
  cfg=$(k_local "$OPS_DIR" prod config show --json) || die 'peer config show failed'
  _todo_stage_json 'exact staged peer URL' ".peers == {todo:\"http://$addr:7710\"}" "$cfg"
  applied=$(k_man ops prod "$OPS_DIR" apply --json) || die 'peer apply failed'
  _todo_stage_json "peer apply reports $marker" ".changes | index(\"$marker\") != null" "$applied"
  clean=$(k_man ops prod "$OPS_DIR" apply --dry-run --json) || die 'peer dry run failed'
  _todo_stage_json 'peer stored settings match new URL' '.changes == []' "$clean"
  printf 'peer apply: %s\npeer dry run: %s\n' "$applied" "$clean"
  _todo_stage_peer_health "$addr" 'after apply'
  wait_until 180 'ops peer:todo ok' _todo_stage_peer_ok
  # Advance only after all evidence passes; the omitted-apply probe runs in a subshell.
  _TODO_STAGE_OPS_PEER_URL="http://$addr:7710"
  expect_code "ops peer:todo healthy at http://$addr:7710" 0 0 ''
}
