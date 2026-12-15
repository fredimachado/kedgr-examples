#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../images.sh
source "$HARNESS_DIR/images.sh"
# shellcheck source=../scenarios/ops.lib.sh
source "$HARNESS_DIR/scenarios/ops.lib.sh"
if [[ -f "$HARNESS_DIR/scenarios/todo-stage.lib.sh" ]]; then
  # shellcheck source=../scenarios/todo-stage.lib.sh
  source "$HARNESS_DIR/scenarios/todo-stage.lib.sh"
fi
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT

peer_fixture() {
  unset _TODO_STAGE_OPS_PEER_URL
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
    [[ "${FAULT:-}" != add-as-move ]] || change='peers: ~ todo'
    [[ "${FAULT:-}" != move-as-add ]] || change='peers: + todo'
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
    if [[ "$*" == *'%{http_code}'* ]]; then
      local status=200
      [[ "${FAULT:-}" != http202 ]] || status=202
      if [[ "${FAULT:-}" == after202 ]] && grep -q '^apply ' "$TEST_ROOT/calls"; then status=202; fi
      printf '\n%s\n' "$status"
    fi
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
    peer_fixture 172.26.0.3 || exit 1
    ops_watch_todo 172.26.0.3 || exit 1
    printf '{"projects":{"todo":{"environments":{"stage":{"url":"http://172.26.0.4:7710"}}}}}' > "$KEDGR_CONFIG" || exit 1
    ops_watch_todo 172.26.0.4 || exit 1
    [[ $(cat "$TEST_ROOT/stored") == http://172.26.0.4:7710 ]] || exit 1
    [[ $(cat "$OPS_DIR/peer") == http://172.26.0.4:7710 ]] || exit 1
    grep -Fx 'validate http://172.26.0.4:7710' "$TEST_ROOT/calls" || exit 1
    grep -Fx 'apply http://172.26.0.4:7710' "$TEST_ROOT/calls" || exit 1
    grep -F 'http://172.26.0.4:7710/healthz' "$TEST_ROOT/calls" || exit 1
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
      _TODO_STAGE_OPS_PEER_URL=http://172.26.0.9:7710
      FAULT=$fault
      ops_watch_todo stage1
    ) || rc=$?
    expect_code "test_ops_watch_todo_rejects_stale_ok: rejects $fault despite cached ok" 1 "$((rc != 0))" "$out"
  done
}

test_second_address_assertions_reject_omitted_apply() {
  local out rc=0
  out=$({
    PASS_COUNT=0 FAIL_COUNT=0
    # shellcheck disable=SC2317 # Called indirectly by the second-address test.
    ops_watch_todo() {
      local addr=$1
      stage_manifest /unused "$OPS_DIR" prod "1|placeholder|peers: {todo: \"http://$addr:7710\"}" || return 1
      if [[ "$addr" == 172.26.0.3 ]]; then
        k_man ops prod "$OPS_DIR" apply --json >/dev/null || return 1
      fi
      server_ssh ops1 "curl -fsS http://$addr:7710/healthz" >/dev/null
    }
    test_ops_watch_todo_changes_address
    [[ "$FAIL_COUNT" -eq 1 ]] || exit 1
  } 2>&1) || rc=$?
  expect_code 'TS1-2: second-address test rejects omitted apply with successful health' 0 "$rc" "$out"
}

test_peer_requires_exact_status_and_change() {
  local fault out rc
  for fault in http202 after202 add-as-move move-as-add; do
    rc=0
    out=$({
      peer_fixture 172.26.0.3
      if [[ "$fault" == move-as-add ]]; then ops_watch_todo 172.26.0.3 || exit 1; fi
      FAULT=$fault
      if [[ "$fault" == move-as-add ]]; then ops_watch_todo stage1; else ops_watch_todo 172.26.0.3; fi
    } 2>&1) || rc=$?
    expect_code "TS1-6: rejects $fault" 1 "$((rc != 0))" "$out"
  done
}

test_digest_evidence() {
  if ! declare -F _todo_stage_image >/dev/null; then
    expect_code 'TS1-4: digest evidence validator exists' 0 1 'validator missing'
    return
  fi
  local valid bad out rc pair
  valid="$REG/fredimachado/todo-api@sha256:$(printf '%064d' 0)"
  _todo_stage_image 'valid full digest' "$valid" "$valid"
  for bad in '' null "$REG/fredimachado/todo-api:v1" "$REG/fredimachado/todo-api@sha256:abc"; do
    for pair in release replica both; do
      rc=0
      if [[ "$pair" == release ]]; then
        out=$(_todo_stage_image 'bad release' "$bad" "$valid" 2>&1) || rc=$?
      elif [[ "$pair" == replica ]]; then
        out=$(_todo_stage_image 'bad replica' "$valid" "$bad" 2>&1) || rc=$?
      else
        out=$(_todo_stage_image 'matching bad references' "$bad" "$bad" 2>&1) || rc=$?
      fi
      expect_code "TS1-4: rejects malformed $pair reference '$bad'" 1 "$((rc != 0))" "$out"
    done
  done
}

test_volume_metadata_evidence() {
  if ! declare -F _todo_stage_volume_meta >/dev/null; then
    expect_code 'TS1-5: volume metadata validator exists' 0 1 'validator missing'
    return
  fi
  local valid='todo-stage-postgres_db-dumps|2026-12-15T21:00:00Z' bad out rc
  expect_eq 'TS1-5: accepts complete volume metadata' "$valid" "$(_todo_stage_volume_meta 'valid volume' "$valid")"
  for bad in '' 'volume|' '|2026-12-15T21:00:00Z' volume $'volume|time\nother|time' 'volume|two words'; do
    rc=0
    out=$(_todo_stage_volume_meta 'bad volume' "$bad" 2>&1) || rc=$?
    expect_code "TS1-5: rejects incomplete or malformed metadata '$bad'" 1 "$((rc != 0))" "$out"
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
test_second_address_assertions_reject_omitted_apply
test_peer_requires_exact_status_and_change
test_digest_evidence
test_volume_metadata_evidence
test_telemetry_requires_one_complete_record
finish
