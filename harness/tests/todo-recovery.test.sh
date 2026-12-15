#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../images.sh
source "$HARNESS_DIR/images.sh"
SCENARIO="$HARNESS_DIR/scenarios/todo-recovery.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT
repo="$REG/fredimachado/todo-api"
pin="sha256:$(printf '%064d' 0)"
old_pin="sha256:$(printf '%064d' 1)"
newest=$(jq -cn --arg ref "$repo@$pin" '{id:2,digest:$ref,tag:"v1",operation_id:"newest"}')
HISTORY_JSON=$(jq -cn --argjson newest "$newest" --arg old "$repo@$old_pin" \
  '[{state:"failed",operation_id:"failed"},$newest,{id:9,digest:$old,tag:"v1",operation_id:"older"}]')

# shellcheck disable=SC2030 # Each invalid history fixture stays in its subshell.
test_history_latest_release_takes_the_newest_row_with_an_id() {
  if [[ ! -f "$SCENARIO" ]]; then
    expect_code 'test_history_latest_release_takes_the_newest_row_with_an_id: helper exists' 0 1 'history_latest_release missing'
    return
  fi
  local out rc bad
  # Load only the function; the scenario's opening deployment must not run in this unit test.
  # shellcheck disable=SC1090
  source <(sed -n '/^history_latest_release() {/,/^}/p' "$SCENARIO")
  k_env() { printf '%s\n' "$HISTORY_JSON"; }
  out=$(history_latest_release api)
  expect_eq 'newest row with an ID preserves all four fields and the full pin' "$(jq -cS . <<<"$newest")" "$(jq -cS . <<<"$out")"
  for bad in '' '[]' '[{"state":"failed"}]' '[{"id":1}]' \
    "$(jq -cn --argjson r "$newest" '[$r | .operation_id=""]')" \
    "$(jq -cn --argjson r "$newest" '[$r | .tag="v2"]')"; do
    rc=0
    (HISTORY_JSON=$bad; history_latest_release api) > "$TEST_ROOT/history-error" 2>&1 || rc=$?
    expect_code 'empty or incomplete history is refused' 1 "$((rc != 0))" "$(cat "$TEST_ROOT/history-error")"
  done
  # shellcheck disable=SC1090
  source <(sed -n '/^sql_row_check() {/,/^}/p' "$SCENARIO")
  sql_row_check '{"kind":"exec","state":"succeeded","exit_code":0,"output":"1|saved\n"}' '1|saved'
  for bad in \
    '{"kind":"exec","state":"succeeded","exit_code":0,"output":"accepted\n1|saved\n"}' \
    '{"kind":"exec","state":"succeeded","exit_code":0,"output":"1|saved\n2|extra\n"}' \
    '{"kind":"exec","state":"succeeded","exit_code":1,"output":"1|saved\n"}'; do
    rc=0
    (sql_row_check "$bad" '1|saved') > "$TEST_ROOT/sql-error" 2>&1 || rc=$?
    expect_code 'SQL compares only successful exact command output' 1 "$((rc != 0))" "$(cat "$TEST_ROOT/sql-error")"
  done
}

# Run the actual scenario with boundary doubles. Every destructive call is recorded.
# shellcheck disable=SC2317,SC2034,SC2031
# The sourced scenario uses these doubles; invalid-history subshells preserve the parent fixture.
scenario_fixture() (
  export HOME="$TEST_ROOT/home"
  mkdir -p "$HOME" "$HOME/logs"
  # The two /src libraries are supplied by the boundary doubles below.
  source() { :; }
  images_ready() { :; }
  kedgr_fetch() { KEDGR="$HOME/kedgr"; }
  servers_up() { :; }
  ops_stage() { OPS_ADDR=172.26.0.2; OPS_DIR="$HOME/ops"; CA_CRT="$HOME/ca.crt"; }
  ops_deploy() { S3_ACCESS_KEY=access; S3_SECRET_KEY=secret; }
  todo_stage_stage() { TODO_DIR="$HOME/todo"; STAGE1_ADDR=172.26.0.3; }
  todo_stage_ready() {
    TODO_ID=1 TODO_TITLE=saved MAIN_DB_KEY=original.dump KEY_ID=0123456789abcdef
    KEY_FILE="$HOME/key"; printf '%032d' 0 > "$KEY_FILE"; chmod 600 "$KEY_FILE"
    KEDGR_CONFIG="$HOME/cli.json"; export KEDGR_TODO_STAGE_TOKEN=original
    fixture_url "$STAGE1_ADDR"
  }
  fixture_url() { jq -cn --arg u "http://$1:7710" '{projects:{todo:{environments:{stage:{url:$u,token_env:"KEDGR_TODO_STAGE_TOKEN"}}}}}' > "$KEDGR_CONFIG"; }
  ops_watch_todo() {
    printf 'peer %s\n' "$1" >> "$CALLS"
    [[ "$1" != "${REJECT_PEER:-}" ]] || die "new peer URL refused: $1"
  }
  server_start() { printf 'start %s\n' "$1" >> "$CALLS"; }
  server_ip() { if [[ "$1" == stage2 ]]; then printf 172.26.0.4; else printf 172.26.0.5; fi; }
  server_trust_ca() { printf 'trust %s\n' "$1" >> "$CALLS"; }
  server_ssh() {
    case "$*" in
      *9000*) printf 403 ;;
      *mktemp*) printf '%s/remote' "$HOME" ;;
      *) printf '[{"id":1,"title":"saved"}]' ;;
    esac
  }
  server_root() {
    case "$*" in
      *'docker pull '*) printf 'pull %s\n' "${!#}" >> "$CALLS" ;;
      *'image inspect'*) jq -cn --arg ref "$repo@$pin" '[$ref]' ;;
      *agent.json*) printf '{"environments":[{"project":"todo","environment":"stage","state_dir":"/var/lib/kedgr/environments/todo/stage/state"}]}' ;;
    esac
  }
  registry_has() { printf 'registry %s\n' "$*" >> "$CALLS"; }
  _todo_stage_equal() { [[ "$2" == "$3" ]] || die "$1 differs"; }
  _todo_stage_json() { jq -e "$2" <<<"$3" >/dev/null || die "$1 invalid"; }
  _todo_stage_peer_health() { :; }
  _todo_stage_peer_ok() { :; }
  secret_binding_check() { :; }
  k() {
    if [[ "$*" == *--cleanup* ]]; then printf 'cleanup %s\n' "$*" >> "$CALLS"
    elif [[ "$1" == migrate ]]; then fixture_url 172.26.0.4
    elif [[ "$1" == setup ]]; then fixture_url 172.26.0.5
    fi
    printf '{"ok":true}'
  }
  k_env() {
    case "$3" in
      history) printf '%s' "$HISTORY_JSON" ;;
      doctor)
        if [[ $(jq -r '.projects.todo.environments.stage.url' "$KEDGR_CONFIG") == *172.26.0.5* && "$KEDGR_TODO_STAGE_TOKEN" == original ]]; then printf 'agent returned HTTP 401: unauthorized' >&2; return 1; fi
        printf '{"key_id":"0123456789abcdef"}' ;;
      state-backup) printf '{"status":"succeeded","key":"todo/stage/berthy-state/snapshot.db"}' ;;
      checks) printf '[{"name":"peer:ops","state":"ok"},{"name":"peer:todo","state":"ok"}]' ;;
      exec) printf '%s' '{"kind":"exec","state":"succeeded","exit_code":0,"output":"1|saved\n"}' ;;
    esac
  }
  k_man() { if [[ "$4" == secret ]]; then printf '{"secrets":[{"name":"saved"}]}'; fi; }
  setup_token_export() { export KEDGR_TODO_STAGE_TOKEN=replacement; }
  s3_keys() { :; }
  backup_added() { printf snapshot.json; }
  s3_get() { printf '{}'; }
  sidecar_check() { printf 0123456789abcdef; }
  scp() { :; }
  grep() { if [[ "$*" == */logs* ]]; then return 1; else command grep "$@"; fi; }
  d() { if [[ "$1" == inspect ]]; then printf false; fi; }
  peek_start() { printf peek; }
  peek_stop() { :; }
  deploy_compose() { printf '{"state":"succeeded"}'; }
  deploy_image() { printf '{"state":"succeeded"}'; }
  wait_until() { :; }
  server_destroy() { printf 'destroy %s\n' "$1" >> "$CALLS"; }
  # shellcheck disable=SC1090
  builtin source "$SCENARIO"
)

test_recovery_requires_a_new_peer_before_cleanup() {
  if [[ ! -f "$SCENARIO" ]]; then
    expect_code 'test_recovery_requires_a_new_peer_before_cleanup: scenario exists' 0 1 'todo-recovery missing'
    return
  fi
  local addr rc out bad
  export CALLS="$TEST_ROOT/calls"
  for addr in 172.26.0.4 172.26.0.5; do
    : > "$CALLS"; rc=0
    REJECT_PEER=$addr scenario_fixture > "$TEST_ROOT/scenario-output" 2>&1 || rc=$?
    out=$(cat "$TEST_ROOT/scenario-output")
    expect_code "new peer refusal at $addr stops the scenario" 1 "$((rc != 0))" "$out"
    expect_contains "failure reaches new peer gate $addr" "$out" "new peer URL refused: $addr"
    if [[ "$addr" == 172.26.0.4 ]]; then
      expect_eq 'first cutover blocks migration cleanup' '' "$(sed -n '/^cleanup /p' "$CALLS")"
    else
      expect_eq 'both targets pull exactly the reconstructed full reference' "$(printf 'pull %s\npull %s' "$repo@$pin" "$repo@$pin")" "$(sed -n '/^pull /p' "$CALLS")"
    fi
    expect_eq "cutover $addr blocks final destruction" '' "$(sed -n '/^destroy /p' "$CALLS")"
  done
  for bad in "$pin" "$repo@sha256:bad" "$repo@$repo@$pin"; do
    : > "$CALLS"; rc=0
    (HISTORY_JSON=$(jq -cn --arg ref "$bad" --argjson r "$newest" '[$r | .digest=$ref]'); scenario_fixture) > "$TEST_ROOT/scenario-output" 2>&1 || rc=$?
    expect_code "caller refuses bad history pin $bad" 1 "$((rc != 0))" "$(cat "$TEST_ROOT/scenario-output")"
    expect_eq 'bad history fails before registry access or target pull' '' "$(sed -n '/^registry /p; /^pull /p' "$CALLS")"
  done
  : > "$CALLS"; rc=0
  REJECT_PEER='' scenario_fixture > "$TEST_ROOT/scenario-output" 2>&1 || rc=$?
  expect_code 'healthy replacement reaches final disposal' 0 "$rc" "$(cat "$TEST_ROOT/scenario-output")"
  expect_eq 'healthy replacement disposes only stage2' 'destroy stage2' "$(sed -n '/^destroy /p' "$CALLS")"
}

test_history_latest_release_takes_the_newest_row_with_an_id
test_recovery_requires_a_new_peer_before_cleanup
finish
