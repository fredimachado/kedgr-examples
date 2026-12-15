#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
export REPO_ROOT
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"
# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../outer.sh
source "$HARNESS_DIR/outer.sh"
# shellcheck source=./daemon.sh
source "$TESTS_DIR/daemon.sh"
if [[ -f "$HARNESS_DIR/s3.sh" ]]; then
  # shellcheck source=../s3.sh
  source "$HARNESS_DIR/s3.sh"
fi
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-s3-test.XXXXXX")"
cleanup() {
  local rc=$?
  test_daemon_stop || rc=1
  rm -rf -- "$TEST_ROOT"
  exit "$rc"
}
trap cleanup EXIT

need() { declare -F "$1" >/dev/null || { echo "missing helper: $1" >&2; return 1; }; }
reject() {
  need "$1"
  local out
  if out="$("$@" 2>&1)"; then
    echo "unexpected success: $*" >&2
    return 1
  fi
  [[ "$out" != *'command not found'* ]]
}

test_backup_added_accepts_a_payload_and_its_sidecar() {
  need backup_added
  local key
  for key in x.tar.gz x.tar.gz.enc x.gz x.gz.enc x.db; do
    [[ "$(backup_added old $'old\nx.json\n'"$key" "$key")" == x.json ]]
  done
}
test_backup_added_refuses_a_payload_without_its_sidecar() { reject backup_added old $'old\nx.gz' x.gz; }
test_backup_added_refuses_an_extra_new_key() { reject backup_added old $'old\nx.gz\nx.json\nextra' x.gz; }
test_backup_added_refuses_a_payload_that_was_already_listed() { reject backup_added x.gz $'x.gz\nx.json' x.gz; }
test_backup_new_pair_finds_one_payload_and_its_sidecar() {
  need backup_new_pair
  [[ "$(backup_new_pair old $'x.json\nold\nx.gz.enc')" == $'x.gz.enc\tx.json' ]]
}
test_backup_new_pair_refuses_two_new_payloads() { reject backup_new_pair '' $'x.gz\nx.json\ny.db\ny.json'; }
test_backup_new_pair_refuses_a_lone_sidecar() { reject backup_new_pair '' x.json; }
test_backup_added_refuses_an_encrypted_state_suffix() { reject backup_added '' $'x.db.enc\nx.json' x.db.enc; }
test_backup_new_pair_refuses_an_encrypted_state_suffix() { reject backup_new_pair '' $'x.db.enc\nx.json'; }

fake_s3_response() {
  FAKE_HTTP_CODE="$1" FAKE_BODY="$2" FAKE_CONTENT_RANGE="$3"
  export S3_ACCESS_KEY=test S3_SECRET_KEY=test
  # shellcheck disable=SC2329 # _s3_request invokes this fake transport.
  curl() {
    local output="" headers=""
    while (( $# )); do
      case "$1" in
        -o) output="$2"; shift 2 ;;
        -D|--dump-header) headers="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s' "$FAKE_BODY" > "$output"
    if [[ -n "$headers" ]]; then
      printf 'HTTP/1.1 %s response\r\n' "$FAKE_HTTP_CODE" > "$headers"
      if [[ -n "$FAKE_CONTENT_RANGE" ]]; then printf 'Content-Range: %s\r\n' "$FAKE_CONTENT_RANGE" >> "$headers"; fi
      printf '\r\n' >> "$headers"
    fi
    printf '%s' "$FAKE_HTTP_CODE"
  }
}
reject_get_without_output() {
  if (s3_get http://127.0.0.1:9000 bucket key "$@") > "$TEST_ROOT/rejected-body" 2> "$TEST_ROOT/get-error"; then
    echo 'unexpected GET success' >&2
    return 1
  fi
  [[ ! -s "$TEST_ROOT/rejected-body" ]]
}
test_get_refuses_206_for_a_full_object() {
  fake_s3_response 206 0123456789abcdef 'bytes 0-15/32'
  reject_get_without_output
}
test_get_refuses_200_for_a_range() {
  fake_s3_response 200 0123456789abcdef ''
  reject_get_without_output 0-15
}
test_get_refuses_a_short_range_without_printing_it() {
  fake_s3_response 206 012 'bytes 0-15/32'
  reject_get_without_output 0-15
}
test_get_refuses_a_mismatched_content_range() {
  fake_s3_response 206 0123456789abcdef 'bytes 16-31/32'
  reject_get_without_output 0-15
}
test_get_refuses_a_missing_content_range() {
  fake_s3_response 206 0123456789abcdef ''
  reject_get_without_output 0-15
}
test_get_accepts_a_complete_matching_range() {
  fake_s3_response 206 0123456789abcdef 'bytes 0-15/32'
  [[ "$(s3_get http://127.0.0.1:9000 bucket key 0-15)" == 0123456789abcdef ]]
}

RUN='{"id":7,"size":32,"sha256":"abc","key":"x.tar.gz"}'
BACKUP='{"format":"berthy-volume-tar-gzip-1","project":"p","environment":"e","backup":"daily","app":"api","volume":"data","docker_volume":"p-e-data","size":32,"sha256":"abc","started":"2026-12-15T00:00:00Z","finished":"2026-12-15T00:00:01Z","run_id":7,"changed_files":1}'
STATE='{"format":"berthy-state-sqlite-2","project":"p","environment":"e","schema_version":1,"key_id":"0123456789abcdef","size":32,"sha256":"abc","created":"2026-12-15T00:00:00Z"}'
test_sidecar_check_accepts_an_application_backup() {
  need sidecar_check
  sidecar_check backup "$RUN" "$BACKUP" p e
  local sealed
  sealed="$(jq '. + {format:"berthy-volume-tar-gzip-sealed-1",key_id:"0123456789abcdef"}' <<< "$BACKUP")"
  sidecar_check backup "$(jq '.key="x.tar.gz.enc"' <<< "$RUN")" "$sealed" p e
}
test_sidecar_check_accepts_a_state_snapshot_without_run_id() {
  need sidecar_check
  [[ "$(sidecar_check state "$RUN" "$STATE" p e)" == 0123456789abcdef ]]
}
test_sidecar_check_refuses_a_wrong_run_id_for_a_backup() {
  reject sidecar_check backup "$RUN" "$(jq '.run_id=8' <<< "$BACKUP")" p e
}
test_sidecar_check_refuses_a_state_snapshot_without_key_id() {
  reject sidecar_check state "$RUN" "$(jq 'del(.key_id)' <<< "$STATE")" p e
  local out
  out="$(sidecar_check state "$RUN" "$(jq 'del(.key_id)' <<< "$STATE")" p e 2>&1)" || true
  [[ "$out" == *key_id* ]]
}
test_sidecar_check_refuses_a_wrong_sha256() {
  reject sidecar_check backup "$RUN" "$(jq '.sha256="wrong"' <<< "$BACKUP")" p e
  reject sidecar_check state "$RUN" "$(jq '.sha256="wrong"' <<< "$STATE")" p e
}
test_keys_fails_on_a_truncated_listing() {
  need s3_keys
  printf '%s' '<ListBucketResult><KeyCount>1</KeyCount><IsTruncated>true</IsTruncated><Contents><Key>x</Key></Contents></ListBucketResult>' > "$TEST_ROOT/truncated.xml"
  # shellcheck disable=SC2329 # s3_keys invokes this replacement request helper.
  _s3_request() { cat "$TEST_ROOT/truncated.xml"; }
  reject s3_keys http://127.0.0.1:9000 bucket ''
}
test_keys_refuses_an_unclosed_contents_record() {
  # shellcheck disable=SC2329 # s3_keys invokes this replacement request helper.
  _s3_request() { printf '%s' '<ListBucketResult><KeyCount>1</KeyCount><IsTruncated>false</IsTruncated><Contents><Key>x</Key></ListBucketResult>'; }
  reject s3_keys http://127.0.0.1:9000 bucket ''
}
test_keys_refuses_records_with_duplicate_or_missing_keys() {
  # shellcheck disable=SC2329 # s3_keys invokes this replacement request helper.
  _s3_request() { printf '%s' '<ListBucketResult><KeyCount>2</KeyCount><IsTruncated>false</IsTruncated><Contents><Key>x</Key><Key>y</Key></Contents><Contents></Contents></ListBucketResult>'; }
  reject s3_keys http://127.0.0.1:9000 bucket ''
}
test_keys_accepts_complete_records_and_an_empty_listing() {
  local xml='<ListBucketResult><KeyCount>2</KeyCount><IsTruncated>false</IsTruncated><Contents><Key>x</Key></Contents><Contents><Key>y</Key></Contents></ListBucketResult>'
  [[ "$(_s3_parse_keys <<< "$xml")" == $'x\ny' ]]
  xml='<ListBucketResult><KeyCount>0</KeyCount><IsTruncated>false</IsTruncated></ListBucketResult>'
  [[ -z "$(_s3_parse_keys <<< "$xml")" ]]
}

test_issued_certificate_check_refuses_a_wrong_ip() {
  # Inject a wrong SAN into the real test to prove its assertion rejects it.
  eval "$(declare -f ca_issue | sed '1s/ca_issue/_real_ca_issue/')"
  # shellcheck disable=SC2329 # The certificate test calls this injected issuer.
  ca_issue() { _real_ca_issue "$1" "$2" 127.0.0.2; }
  local output
  if output="$(test_issued_certificate_verifies_against_the_ca_for_its_ip 2>&1)"; then
    printf 'wrong-IP certificate was accepted:\n%s\n' "$output" >&2
    return 1
  fi
  [[ "$output" == *'IP address mismatch'* ]]
}
test_issued_certificate_verifies_against_the_ca_for_its_ip() {
  need ca_make
  need ca_issue
  # Git Bash otherwise rewrites OpenSSL's /CN= subject as a Windows path.
  export MSYS2_ARG_CONV_EXCL='/CN='
  HOME="$TEST_ROOT/home"
  mkdir -p "$HOME"
  ca_make "$HOME/ca"
  printf 'CA file: %s\nIssuing leaf with ca_issue %s fixture 127.0.0.1\n' "$HOME/ca/ca.crt" "$HOME/ca"
  ca_issue "$HOME/ca" fixture 127.0.0.1
  openssl x509 -in "$HOME/ca/ca.crt" -noout -subject -issuer
  openssl x509 -in "$HOME/ca/server.crt" -noout -subject -issuer
  if ! openssl verify -CAfile "$HOME/ca/ca.crt" -verify_ip 127.0.0.1 "$HOME/ca/server.crt"; then
    openssl x509 -in "$HOME/ca/ca.crt" -noout -text
    openssl x509 -in "$HOME/ca/server.crt" -noout -text
    return 1
  fi
  # OpenSSL 1.1.1 can append -addext to the host's v3_ca defaults, duplicating it.
  [[ "$(openssl x509 -in "$HOME/ca/ca.crt" -noout -text | grep -c 'X509v3 Basic Constraints:')" == 1 ]]
  if openssl verify -CAfile "$HOME/ca/ca.crt" -verify_ip 127.0.0.2 "$HOME/ca/server.crt" > "$HOME/ca/wrong-ip.log" 2>&1; then
    echo 'certificate verification accepted the wrong IP' >&2
    return 1
  fi
  grep -q 'IP address mismatch' "$HOME/ca/wrong-ip.log"
  if [[ "$(uname -s)" == Linux ]]; then
    [[ "$(stat -c %a "$HOME/ca/ca.key")" == 600 ]]
  fi
}
trust_fake() {
  local active="$1"
  export TRUST_LOG="$TEST_ROOT/trust.log" TRUST_ACTIVE="$active"
  : > "$TRUST_LOG"
  d() { printf '%s\n' "$*" >> "$TRUST_LOG"; }
  server_ip() { printf '127.0.0.1\n'; }
  server_root() {
    printf '%s\n' "$*" >> "$TRUST_LOG"
    if [[ "$*" == *'systemctl is-active --quiet kedgr' ]]; then return "$TRUST_ACTIVE"; fi
    if [[ "$*" == *'curl '* ]]; then printf 'ok'; fi
  }
  server_trust_ca a1 /tmp/ca.crt
}
test_trust_ca_on_a_fresh_server_restarts_nothing() {
  need server_trust_ca
  trust_fake 3
  grep -q 'update-ca-certificates' "$TRUST_LOG"
  ! grep -q restart "$TRUST_LOG"
}
test_trust_ca_restarts_a_running_agent() {
  need server_trust_ca
  trust_fake 0
  [[ "$(grep -c 'systemctl restart kedgr$' "$TRUST_LOG")" == 1 ]]
  local update restart
  update="$(grep -n 'update-ca-certificates' "$TRUST_LOG" | cut -d: -f1)"
  restart="$(grep -n 'systemctl restart kedgr$' "$TRUST_LOG" | cut -d: -f1)"
  (( update < restart ))
  grep -q 'curl ' "$TRUST_LOG"
}

docker_result() {
  need s3_start
  local marker="$1"
  if ! test_daemon_supported; then echo 'SKIP: S3 Docker tests require Linux disposable daemon'; return; fi
  if [[ ! -f "$TEST_ROOT/docker.log" ]]; then
    local -a args=()
    [[ -n "${TEST_BUNDLE:-}" ]] && args=(--images "$TEST_BUNDLE")
    TMPDIR="$TEST_DAEMON_DIR/tmp" HARNESS_SCENARIOS_DIR="$SCENARIOS_TMP" \
      bash "$HARNESS_DIR/run.sh" "${args[@]}" s3-contract > "$TEST_ROOT/docker.log" 2>&1
  fi
  grep -q "PASS $marker" "$TEST_ROOT/docker.log"
}
test_keys_lists_exactly_what_was_put() { docker_result 'exact S3 keys'; }
test_get_returns_the_requested_byte_range() { docker_result 'S3 range'; }
test_a_server_reaches_the_fixture_s3_through_the_forward() { docker_result 'signed S3 forward'; }

# Pure tests run on both hosts. Docker tests use one disposable daemon and scenario.
if test_daemon_supported && declare -F s3_start >/dev/null; then
  test_env_init "$TEST_ROOT/client"
  test_daemon_start >/dev/null
  SCENARIOS_TMP="$TEST_DAEMON_DIR/tmp/scenarios"
  mkdir -p "$SCENARIOS_TMP"
  cp "$TESTS_DIR/scenarios/s3-contract.sh" "$SCENARIOS_TMP/"
  TEST_BUNDLE=""
  if [[ -n "${HARNESS_TEST_BUNDLE:-}" ]]; then
    TEST_BUNDLE="$TEST_DAEMON_DIR/tmp/bundle"
    cp -R "$HARNESS_TEST_BUNDLE" "$TEST_BUNDLE"
  fi
  export DOCKER_HOST="$TEST_DAEMON_HOST"
fi
while IFS= read -r test; do
  set +e
  ( set -e; "$test" )
  rc=$?
  set -e
  expect_code "$test" 0 "$rc" "$(cat "$TEST_ROOT/docker.log" 2>/dev/null || true)" || true
done < <(declare -F | awk '$3 ~ /^test_/ && $3 !~ /^test_(daemon_|env_)/ {print $3}')
finish
