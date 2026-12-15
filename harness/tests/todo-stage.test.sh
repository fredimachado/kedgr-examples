#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
if [[ -f "$HARNESS_DIR/scenarios/todo-stage.lib.sh" ]]; then
  # shellcheck source=../scenarios/todo-stage.lib.sh
  source "$HARNESS_DIR/scenarios/todo-stage.lib.sh"
fi
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT

peer_fixture() {
  OPS_DIR="$TEST_ROOT/staged"
  KEDGR_CONFIG="$TEST_ROOT/cli.json"
  OPS_RULES=('6|10.0.0.8|172.26.0.2')
  mkdir -p "$OPS_DIR"
  printf '{"projects":{"todo":{"environments":{"stage":{"url":"http://%s:7710"}}}}}' "$1" > "$KEDGR_CONFIG"
  : > "$TEST_ROOT/calls"
  : > "$TEST_ROOT/stored"
  KEDGR="$TEST_ROOT/kedgr"
  printf '#!/bin/sh\nprintf '\''[{"name":"peer:todo","state":"ok"}]'\''\n' > "$KEDGR"
  chmod +x "$KEDGR"
}

# Stateful command doubles keep stored settings separate from the staged file.
stage_manifest() {
  local rule="${!#}" url
  url=$(sed -n 's/.*todo: "\(http:[^"]*\)".*/\1/p' <<<"$rule")
  [[ -n "$url" ]] || return 1
  printf '%s' "$url" > "$OPS_DIR/peer"
  printf 'validate %s\n' "$url" >> "$TEST_ROOT/calls"
}
k_local() {
  [[ "$1" == "$OPS_DIR" && "$2" == prod ]] || return 1
  jq -cn --arg url "$(cat "$OPS_DIR/peer")" '{peers:{todo:$url}}'
}
k_man() {
  [[ "$1" == ops && "$2" == prod && "$3" == "$OPS_DIR" ]] || return 1
  local wanted stored change
  wanted=$(cat "$OPS_DIR/peer") stored=$(cat "$TEST_ROOT/stored")
  change='peers: ~ todo'
  [[ -n "$stored" ]] || change='peers: + todo'
  if [[ "$*" == *--dry-run* ]]; then
    if [[ "$wanted" == "$stored" ]]; then printf '{"changes":[]}'; else jq -cn --arg c "$change" '{changes:[$c]}'; fi
  else
    printf 'apply %s\n' "$wanted" >> "$TEST_ROOT/calls"
    [[ "${FAULT:-}" == stale ]] || printf '%s' "$wanted" > "$TEST_ROOT/stored"
    jq -cn --arg c "$change" '{changes:[$c]}'
  fi
}
server_ssh() {
  printf 'ssh %s\n' "$*" >> "$TEST_ROOT/calls"
  if [[ "$*" == *getent* ]]; then
    [[ "${FAULT:-}" != dns || "$*" != *stage1* ]] || { printf '172.26.0.99 STREAM wrong\n'; return; }
    printf '%s STREAM fixture\n' "$(jq -r '.projects.todo.environments.stage.url | capture("http://(?<h>[^:]+):").h' "$KEDGR_CONFIG")"
  else
    [[ "${FAULT:-}" != health ]] || return 7
    [[ "${FAULT:-}" != after-health ]] || ! grep -q '^apply ' "$TEST_ROOT/calls" || return 7
    printf '{"ok":true}'
  fi
}

test_ops_watch_todo_changes_address() {
  if ! declare -F ops_watch_todo >/dev/null; then
    expect_code 'test_ops_watch_todo_changes_address: helper exists' 0 1 'ops_watch_todo missing'
    return
  fi
  local out rc=0
  out=$(
    set -e
    peer_fixture 172.26.0.3
    ops_watch_todo 172.26.0.3
    printf '{"projects":{"todo":{"environments":{"stage":{"url":"http://172.26.0.4:7710"}}}}}' > "$KEDGR_CONFIG"
    ops_watch_todo 172.26.0.4
    [[ $(cat "$TEST_ROOT/stored") == http://172.26.0.4:7710 ]]
    [[ $(cat "$OPS_DIR/peer") == http://172.26.0.4:7710 ]]
    grep -Fx 'validate http://172.26.0.4:7710' "$TEST_ROOT/calls"
    grep -Fx 'apply http://172.26.0.4:7710' "$TEST_ROOT/calls"
    grep -F 'http://172.26.0.4:7710/healthz' "$TEST_ROOT/calls"
  ) || rc=$?
  expect_code 'test_ops_watch_todo_changes_address: second manifest, apply and health use new address' 0 "$rc" "$out"
}

test_ops_watch_todo_rejects_stale_ok() {
  if ! declare -F ops_watch_todo >/dev/null; then
    expect_code 'test_ops_watch_todo_rejects_stale_ok: helper exists' 0 1 'ops_watch_todo missing'
    return
  fi
  local fault out rc
  for fault in stale health after-health dns; do
    rc=0
    out=$(
      set -e
      peer_fixture 172.26.0.3
      printf http://172.26.0.9:7710 > "$TEST_ROOT/stored"
      FAULT=$fault
      ops_watch_todo stage1
    ) || rc=$?
    expect_code "test_ops_watch_todo_rejects_stale_ok: rejects $fault despite cached ok" 1 "$((rc != 0))" "$out"
  done
}

test_telemetry_requires_one_complete_record() {
  if ! declare -F _todo_stage_telemetry_record >/dev/null; then
    expect_code 'telemetry: record matcher exists' 0 1 'record matcher missing'
    return
  fi
  local valid fault logs rc
  valid=$'LogRecord #0\nkedgr.operation.id: Str(op-v2)\nkedgr.project: Str(todo)\nkedgr.environment: Str(stage)\nkedgr.app: Str(api)\nkedgr.operation.kind: Str(deploy)\nkedgr.operation.state: Str(succeeded)\n'
  for fault in none split metrics timestamped-metrics wrong-state; do
    logs=$valid
    case "$fault" in
      split) logs=${valid/kedgr.project:/$'LogRecord #1\nkedgr.project:'} ;;
      metrics) logs=${valid/kedgr.project:/$'ResourceMetrics #0\nkedgr.project:'} ;;
      timestamped-metrics) logs=${valid/kedgr.project:/$'2026-12-15T17:14:25.547Z\tinfo\tResourceMetrics #0\nkedgr.project:'} ;;
      wrong-state) logs=${valid/succeeded/failed} ;;
    esac
    rc=0
    _todo_stage_telemetry_record "$logs" op-v2 >/dev/null || rc=$?
    if [[ "$fault" == none ]]; then
      expect_code 'telemetry: complete v2 record matches' 0 "$rc" ''
    else
      expect_code "telemetry: rejects $fault evidence" 1 "$((rc != 0))" ''
    fi
  done
}

test_ops_watch_todo_changes_address
test_ops_watch_todo_rejects_stale_ok
test_telemetry_requires_one_complete_record
finish
