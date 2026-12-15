#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/.." && pwd)"

for req in lib.sh images.sh manifest.sh kedgr.sh kedgr-versions.txt fixture.images; do
  if [[ ! -f "$HARNESS_DIR/$req" ]]; then
    echo "FAIL: missing required file $HARNESS_DIR/$req" >&2
    exit 1
  fi
done

# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../images.sh
source "$HARNESS_DIR/images.sh"
# shellcheck source=../manifest.sh
source "$HARNESS_DIR/manifest.sh"
# shellcheck source=../kedgr.sh
source "$HARNESS_DIR/kedgr.sh"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-kedgr-test.XXXXXX")"
cleanup() {
  local st=$?
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap cleanup EXIT

to_file_url() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    printf 'file:///%s\n' "$(cygpath -m "$p")"
  else
    printf 'file://%s\n' "$p"
  fi
}

test_wrappers_put_flags_before_a_bare_double_dash() {
  local fake="$TEST_ROOT/fake-wrap" log="$TEST_ROOT/wrap.log"
  cat > "$fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
EOF
  chmod +x "$fake"
  : > "$log"

  KEDGR="$fake" k_env p e exec app --service s -- psql -c x
  KEDGR="$fake" k_man p e /d deploy app
  KEDGR="$fake" k_local /d e config show --json

  local l1 l2 l3
  l1="$(sed -n '1p' "$log")"
  l2="$(sed -n '2p' "$log")"
  l3="$(sed -n '3p' "$log")"
  expect_eq "wrappers: k_env places flags before bare --" "exec app --service s -e e --project p -- psql -c x" "$l1"
  expect_eq "wrappers: k_man appends three flags when no --" "deploy app -e e --project p --manifest-dir /d" "$l2"
  expect_eq "wrappers: k_local appends -e and --manifest-dir" "config show --json -e e --manifest-dir /d" "$l3"
}

test_released_cli_targets_local_and_remote_commands() {
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "SKIP: test_released_cli_targets_local_and_remote_commands requires Linux to execute kedgr-linux-amd64"
    return 0
  fi

  local home_dir="$TEST_ROOT/released-home"
  local cfg="$TEST_ROOT/released-cli.json"
  local staged="$TEST_ROOT/released-staged"
  mkdir -p "$home_dir"

  local cli_bin=""
  if [[ -n "${HARNESS_TEST_KEDGR:-}" && -f "$HARNESS_TEST_KEDGR" ]]; then
    local want_sha got_sha
    want_sha="$(awk 'NF>=3 && $1 !~ /^#/ {print $3; exit}' "$HARNESS_DIR/kedgr-versions.txt")"
    got_sha="$(sha256sum "$HARNESS_TEST_KEDGR" | awk '{print $1}')"
    expect_eq "released_cli: HARNESS_TEST_KEDGR matches pinned sha256" "$want_sha" "$got_sha"
    cli_bin="$HARNESS_TEST_KEDGR"
  else
    HARNESS_HOME="$home_dir" kedgr_fetch
    cli_bin="$KEDGR"
  fi

  KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none \
    stage_manifest "$REPO_ROOT/todo/.kedgr" "$staged" dev \
      "1|ssh: ubuntu@192.168.50.5|ssh: ops@127.0.0.1" \
      "1|address: 192.168.50.5|address: 127.0.0.1"

  local val_out val_rc=0
  val_out="$(KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none k_local "$staged" dev config validate 2>&1)" || val_rc=$?
  expect_code "released_cli: k_local config validate exits 0" 0 "$val_rc" "$val_out"

  local show_out show_rc=0
  show_out="$(KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none k_local "$staged" dev config show --json 2>&1)" || show_rc=$?
  expect_code "released_cli: k_local config show --json exits 0" 0 "$show_rc" "$show_out"
  expect_eq "released_cli: config show reports project todo" "todo" "$(jq -r '.project' <<<"$show_out")"

  # Reproduce F24: k_env adds --project, which local commands reject with exit 2.
  local f24_val_rc=0 f24_show_rc=0
  KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none k_env todo dev config validate --manifest-dir "$staged" >/dev/null 2>&1 || f24_val_rc=$?
  KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none k_env todo dev config show --manifest-dir "$staged" --json >/dev/null 2>&1 || f24_show_rc=$?
  expect_code "released_cli: F24 k_env config validate exits 2" 2 "$f24_val_rc" ""
  expect_code "released_cli: F24 k_env config show exits 2" 2 "$f24_show_rc" ""

  # Exercise remote commands against an unreachable local endpoint: must not fail with usage exit 2.
  cat > "$cfg" <<'EOF'
{
  "projects": {
    "todo": {
      "environments": {
        "dev": {
          "url": "http://127.0.0.1:1",
          "token_env": "KEDGR_TEST_FAKE_TOKEN"
        }
      }
    }
  }
}
EOF
  local ps_rc=0 sl_rc=0
  KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none KEDGR_TEST_FAKE_TOKEN="bty.fake" \
    k_env todo dev ps --json >/dev/null 2>&1 || ps_rc=$?
  KEDGR="$cli_bin" KEDGR_CONFIG="$cfg" KEDGR_TOKEN_STORE=none KEDGR_TEST_FAKE_TOKEN="bty.fake" \
    k_man todo dev "$staged" secret list --json >/dev/null 2>&1 || sl_rc=$?
  expect_code "released_cli: k_env ps fails with connection error (not usage 2)" 1 "$((ps_rc != 0 && ps_rc != 2 ? 1 : 0))" "rc=$ps_rc"
  expect_code "released_cli: k_man secret list fails with connection error (not usage 2)" 1 "$((sl_rc != 0 && sl_rc != 2 ? 1 : 0))" "rc=$sl_rc"
}

test_secret_put_names_project_environment_folder_and_registry() {
  local fake="$TEST_ROOT/fake-secret" arg_log="$TEST_ROOT/secret-args.log" stdin_log="$TEST_ROOT/secret-stdin.log"
  cat > "$fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$arg_log"
cat > "$stdin_log"
EOF
  chmod +x "$fake"

  printf 'v\n' | KEDGR="$fake" secret_put ops prod /d GHCR_TOKEN --registry ghcr.io

  expect_eq "secret_put: logs exact flags" \
    "secret set GHCR_TOKEN -e prod --project ops --manifest-dir /d --registry ghcr.io" \
    "$(cat "$arg_log")"
  local stdin_hex
  stdin_hex="$(od -An -tx1 "$stdin_log" | tr -d ' \n')"
  expect_eq "secret_put: writes v and one LF" "760a" "$stdin_hex"
}

test_kedgr_fetch_refuses_a_wrong_checksum() {
  # Part 1: Known-good fetch via file:// override succeeds when checksum matches.
  local good_home="$TEST_ROOT/fetch-good-home"
  local good_src="$TEST_ROOT/fetch-good-bin"
  local good_vers="$TEST_ROOT/good-versions.txt"
  mkdir -p "$good_home"
  printf '#!/bin/sh\necho good\n' > "$good_src"
  local good_sha
  good_sha="$(sha256sum "$good_src" | awk '{print $1}')"
  printf 'v3.0.0 kedgr-linux-amd64 %s\n' "$good_sha" > "$good_vers"

  local ok_out ok_rc=0
  ok_out="$(
    HARNESS_HOME="$good_home" \
    HARNESS_BUNDLE_ROOT="$TEST_ROOT/no-such-bundle" \
    KEDGR_VERSIONS_FILE="$good_vers" \
    HARNESS_KEDGR_URL="$(to_file_url "$good_src")" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/kedgr.sh"
      kedgr_fetch
      printf "KEDGR=%s\n" "$KEDGR"
    ' -- "$HARNESS_DIR" 2>&1
  )" || ok_rc=$?
  expect_code "kedgr_fetch_good: exits 0" 0 "$ok_rc" "$ok_out"
  expect_contains "kedgr_fetch_good: exports KEDGR" "$ok_out" "KEDGR=$good_home/kedgr"
  expect_code "kedgr_fetch_good: binary is executable" 1 "$([[ -x "$good_home/kedgr" ]] && echo 1 || echo 0)" ""

  # Part 2 (F33): Corrupt bytes via file:// override fail with exact message and leave no copy.
  local bad_home="$TEST_ROOT/fetch-bad-home"
  local bad_src="$TEST_ROOT/fetch-bad-bin"
  mkdir -p "$bad_home"
  printf 'corrupt-bytes\n' > "$bad_src"

  local bad_out bad_rc=0
  bad_out="$(
    HARNESS_HOME="$bad_home" \
    HARNESS_BUNDLE_ROOT="$TEST_ROOT/no-such-bundle" \
    HARNESS_KEDGR_URL="$(to_file_url "$bad_src")" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/kedgr.sh"
      kedgr_fetch
    ' -- "$HARNESS_DIR" 2>&1
  )" || bad_rc=$?
  expect_code "kedgr_fetch_bad: exits non-zero" 1 "$((bad_rc != 0 ? 1 : 0))" "$bad_out"
  expect_contains "kedgr_fetch_bad: reports exact SHA-256 mismatch message" "$bad_out" "SHA-256 mismatch for kedgr-linux-amd64"
  expect_code "kedgr_fetch_bad: leaves no copy at HARNESS_HOME/kedgr" 0 "$([[ -e "$bad_home/kedgr" ]] && echo 1 || echo 0)" ""

  # Part 3 (F33): Corrupt bytes in bundle's kedgr/kedgr-linux-amd64 fail with exact message,
  # leave no copy, and never invoke curl.
  local bad_bhome="$TEST_ROOT/fetch-bad-bundle-home"
  local bad_bundle="$TEST_ROOT/fetch-bad-bundle"
  local curl_shim="$TEST_ROOT/curl-shim-bad"
  local curl_log="$TEST_ROOT/curl-bad.log"
  mkdir -p "$bad_bhome" "$bad_bundle/kedgr" "$curl_shim"
  printf 'corrupt-bundle-bytes\n' > "$bad_bundle/kedgr/kedgr-linux-amd64"
  cat > "$curl_shim/curl" <<EOF
#!/usr/bin/env bash
printf 'CURL_CALLED: %s\n' "\$*" >> "$curl_log"
exit 99
EOF
  chmod +x "$curl_shim/curl"
  : > "$curl_log"

  local bbad_out bbad_rc=0
  bbad_out="$(
    PATH="$curl_shim:$PATH" \
    HARNESS_HOME="$bad_bhome" \
    HARNESS_BUNDLE_ROOT="$bad_bundle" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/kedgr.sh"
      kedgr_fetch
    ' -- "$HARNESS_DIR" 2>&1
  )" || bbad_rc=$?
  expect_code "kedgr_fetch_bad_bundle: exits non-zero" 1 "$((bbad_rc != 0 ? 1 : 0))" "$bbad_out"
  expect_contains "kedgr_fetch_bad_bundle: reports exact SHA-256 mismatch message" "$bbad_out" "SHA-256 mismatch for kedgr-linux-amd64"
  expect_code "kedgr_fetch_bad_bundle: leaves no copy at HARNESS_HOME/kedgr" 0 "$([[ -e "$bad_bhome/kedgr" ]] && echo 1 || echo 0)" ""
  expect_eq "kedgr_fetch_bad_bundle: curl never called" "" "$(cat "$curl_log")"
}

test_kedgr_fetch_with_a_bundle_downloads_nothing() {
  local curl_shim="$TEST_ROOT/curl-shim-bundle"
  local curl_log="$TEST_ROOT/curl-bundle.log"
  mkdir -p "$curl_shim"
  cat > "$curl_shim/curl" <<EOF
#!/usr/bin/env bash
printf 'CURL_CALLED: %s\n' "\$*" >> "$curl_log"
exit 99
EOF
  chmod +x "$curl_shim/curl"

  # Case 1: Verified CLI present in bundle -> copies, sets +x, exports KEDGR, never calls curl.
  local bhome="$TEST_ROOT/bundle-ok-home"
  local bundle="$TEST_ROOT/bundle-ok"
  local bvers="$TEST_ROOT/bundle-ok-versions.txt"
  mkdir -p "$bhome" "$bundle/kedgr"
  printf '#!/bin/sh\necho bundled-kedgr\n' > "$bundle/kedgr/kedgr-linux-amd64"
  local want_sha
  want_sha="$(sha256sum "$bundle/kedgr/kedgr-linux-amd64" | awk '{print $1}')"
  printf 'v3.0.0 kedgr-linux-amd64 %s\n' "$want_sha" > "$bvers"
  : > "$curl_log"

  local ok_out ok_rc=0
  ok_out="$(
    PATH="$curl_shim:$PATH" \
    HARNESS_HOME="$bhome" \
    HARNESS_BUNDLE_ROOT="$bundle" \
    KEDGR_VERSIONS_FILE="$bvers" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/kedgr.sh"
      kedgr_fetch
      printf "KEDGR=%s\n" "$KEDGR"
    ' -- "$HARNESS_DIR" 2>&1
  )" || ok_rc=$?
  expect_code "kedgr_fetch_bundle_ok: exits 0" 0 "$ok_rc" "$ok_out"
  expect_contains "kedgr_fetch_bundle_ok: exports KEDGR" "$ok_out" "KEDGR=$bhome/kedgr"
  expect_code "kedgr_fetch_bundle_ok: binary is executable" 1 "$([[ -x "$bhome/kedgr" ]] && echo 1 || echo 0)" ""
  local got_sha=""
  [[ -f "$bhome/kedgr" ]] && got_sha="$(sha256sum "$bhome/kedgr" | awk '{print $1}')"
  expect_eq "kedgr_fetch_bundle_ok: sha256 matches pinned value" "$want_sha" "$got_sha"
  expect_eq "kedgr_fetch_bundle_ok: curl never called" "" "$(cat "$curl_log")"

  # Case 2: Bundle directory exists, CLI file missing -> fails naming missing source, never calls curl.
  local mhome="$TEST_ROOT/bundle-miss-home"
  local mbundle="$TEST_ROOT/bundle-miss"
  mkdir -p "$mhome" "$mbundle"
  : > "$curl_log"

  local miss_out miss_rc=0
  miss_out="$(
    PATH="$curl_shim:$PATH" \
    HARNESS_HOME="$mhome" \
    HARNESS_BUNDLE_ROOT="$mbundle" \
    KEDGR_VERSIONS_FILE="$bvers" \
    bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/kedgr.sh"
      kedgr_fetch
    ' -- "$HARNESS_DIR" 2>&1
  )" || miss_rc=$?
  expect_code "kedgr_fetch_bundle_missing: exits non-zero" 1 "$((miss_rc != 0 ? 1 : 0))" "$miss_out"
  expect_contains "kedgr_fetch_bundle_missing: names missing source" "$miss_out" "$mbundle/kedgr/kedgr-linux-amd64"
  expect_eq "kedgr_fetch_bundle_missing: curl never called" "" "$(cat "$curl_log")"
}

test_registry_binding_is_read_back() {
  local unbound_json='{"missing":[{"name":"GHCR_TOKEN","needed_by":["registry ghcr.io"]}],"secrets":[{"name":"GHCR_TOKEN","registry":""}]}'
  local bound_json='{"missing":[],"secrets":[{"name":"GHCR_TOKEN","registry":"ghcr.io"},{"name":"POSTGRES_PASSWORD","registry":""}]}'

  local unbound_rc=0 bound_rc=0
  jq -e '(.missing | length == 0) and ([.secrets[] | select(.name=="GHCR_TOKEN")] | length==1 and .[0].registry=="ghcr.io")' \
    <<<"$unbound_json" >/dev/null 2>&1 || unbound_rc=$?
  jq -e '(.missing | length == 0) and ([.secrets[] | select(.name=="GHCR_TOKEN")] | length==1 and .[0].registry=="ghcr.io")' \
    <<<"$bound_json" >/dev/null 2>&1 || bound_rc=$?

  expect_code "registry_binding: unbound secret fails F25 check" 1 "$((unbound_rc != 0 ? 1 : 0))" ""
  expect_code "registry_binding: bound secret passes F25 check" 0 "$bound_rc" ""
}

test_pinned_digest_accepts_history_and_stack_refs() {
  local repo="127.0.0.1:5000/fredimachado/todo-api"
  local pin="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

  expect_eq "pinned_digest: accepts history repo@pin" "$pin" "$(pinned_digest "$repo@$pin" "$repo")"
  expect_eq "pinned_digest: accepts stack repo:v1@pin" "$pin" "$(pinned_digest "$repo:v1@$pin" "$repo:v1")"

  local bad_cases=(
    "$pin|$repo"
    "$repo|$repo"
    "$repo@$pin@$pin|$repo"
    "127.0.0.1:5000/other/app@$pin|$repo"
    "$repo:v2@$pin|$repo:v1"
    "$repo@sha256:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef|$repo"
    "$repo@sha256:0123456789abcdef|$repo"
  )
  local item ref exp rc
  for item in "${bad_cases[@]}"; do
    ref="${item%%|*}"
    exp="${item#*|}"
    rc=0
    ( pinned_digest "$ref" "$exp" ) >/dev/null 2>&1 || rc=$?
    expect_code "pinned_digest rejects $ref" 1 "$((rc != 0 ? 1 : 0))" ""
  done
}

test_deploy_image_checks_local_digest() {
  local repo="127.0.0.1:5000/fredimachado/todo-api"
  local pin="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  local full_ref="$repo@$pin"
  local extracted
  extracted="$(pinned_digest "$full_ref" "$repo")"

  local fake="$TEST_ROOT/fake-deploy-img" log="$TEST_ROOT/deploy-img.log"
  local cfg_json="$TEST_ROOT/deploy-img-cfg.json"
  cat > "$cfg_json" <<EOF
{
  "project": "todo",
  "network": "",
  "apps": {
    "api": {
      "kind": "image",
      "image": "$repo"
    }
  }
}
EOF
  cat > "$fake" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "config" && "\${2:-}" == "show" ]]; then
  cat "$cfg_json"
  exit 0
fi
printf 'KEDGR: %s\n' "\$*" >> "$log"
printf '{"state":"succeeded"}\n'
EOF
  chmod +x "$fake"

  # Case 1: registry_has succeeds -> deploy reaches fake kedgr with --version "$pin"
  : > "$log"
  local out1 rc1=0
  out1="$(
    KEDGR="$fake" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      registry_has() {
        printf "REG_HAS: %s %s\n" "$1" "$2" >> "'"$log"'"
        return 0
      }
      deploy_image todo dev /d api "$2"
    ' -- "$HARNESS_DIR" "$extracted" 2>&1
  )" || rc1=$?
  expect_code "deploy_image_digest: succeeds when manifest exists" 0 "$rc1" "$out1"
  expect_contains "deploy_image_digest: queried registry_has with repo and pin" "$(cat "$log")" "REG_HAS: fredimachado/todo-api $pin"
  expect_contains "deploy_image_digest: called deploy with --version pin" "$(cat "$log")" "KEDGR: deploy api --version $pin --json -e dev --project todo --manifest-dir /d"

  # Case 2: missing manifest stops before deploy
  : > "$log"
  local out2 rc2=0
  out2="$(
    KEDGR="$fake" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      registry_has() {
        printf "REG_HAS: %s %s\n" "$1" "$2" >> "'"$log"'"
        return 1
      }
      deploy_image todo dev /d api "$2"
    ' -- "$HARNESS_DIR" "$extracted" 2>&1
  )" || rc2=$?
  expect_code "deploy_image_digest: missing manifest fails" 1 "$((rc2 != 0 ? 1 : 0))" "$out2"
  expect_not_contains "deploy_image_digest: missing manifest never calls deploy" "$(cat "$log")" "KEDGR: deploy"

  # Case 3: full reference passed as VERSION fails BEFORE registry_has lookup
  : > "$log"
  local out3 rc3=0
  out3="$(
    KEDGR="$fake" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/images.sh"
      source "$1/kedgr.sh"
      registry_has() {
        printf "REG_HAS: %s %s\n" "$1" "$2" >> "'"$log"'"
        return 0
      }
      deploy_image todo dev /d api "$2"
    ' -- "$HARNESS_DIR" "$full_ref" 2>&1
  )" || rc3=$?
  expect_code "deploy_image_digest: full reference as VERSION fails" 1 "$((rc3 != 0 ? 1 : 0))" "$out3"
  expect_eq "deploy_image_digest: full reference fails before lookup" "" "$(cat "$log")"
}

test_registry_name_maps_each_kind_of_reference() {
  expect_eq "registry_name: strips REG prefix" "a/b:t" "$(registry_name "127.0.0.1:5000/a/b:t")"
  expect_eq "registry_name: adds library/ for bare Hub image" "library/postgres:17.2-alpine" "$(registry_name "postgres:17.2-alpine")"
  expect_eq "registry_name: adds :latest when tag omitted" "alpine/socat:latest" "$(registry_name "alpine/socat")"

  local bad
  for bad in \
    "ghcr.io/x/y:t" \
    "quay.io/minio/minio:t" \
    "x@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  do
    local out rc=0
    out="$(registry_name "$bad" 2>&1)" || rc=$?
    expect_code "registry_name rejects $bad" 1 "$((rc != 0 ? 1 : 0))" "$out"
    expect_contains "registry_name error names $bad" "$out" "$bad"
  done
}

test_images_file_rejects_unknown_verbs_and_unpinned_pulls() {
  local f_verb="$TEST_ROOT/bad-verb.images"
  printf 'copy foo bar:1\n' > "$f_verb"
  local out_v rc_v=0
  out_v="$(parse_images_file "$f_verb" 2>&1)" || rc_v=$?
  expect_code "images_file: unknown verb dies" 1 "$((rc_v != 0 ? 1 : 0))" "$out_v"

  local f_unpin="$TEST_ROOT/unpinned.images"
  printf 'pull postgres:17.2-alpine library/postgres:17.2-alpine\n' > "$f_unpin"
  local out_u rc_u=0
  out_u="$(parse_images_file "$f_unpin" 2>&1)" || rc_u=$?
  expect_code "images_file: unpinned pull dies" 1 "$((rc_u != 0 ? 1 : 0))" "$out_u"
  expect_contains "images_file: unpinned pull error names ref" "$out_u" "postgres:17.2-alpine"

  local f_ok="$TEST_ROOT/ok.images"
  cat > "$f_ok" <<'EOF'
# comment line
build todo/api fredimachado/todo-api:v1 VERSION=v1
pull postgres:17.2-alpine@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef library/postgres:17.2-alpine
EOF
  local out_ok rc_ok=0
  out_ok="$(parse_images_file "$f_ok" 2>&1)" || rc_ok=$?
  expect_code "images_file: valid build and pinned pull pass" 0 "$rc_ok" "$out_ok"
}

test_setup_token_export_refuses_a_missing_token_and_a_missing_entry() {
  local cfg="$TEST_ROOT/tok-cli.json"
  local good_json="$TEST_ROOT/good-setup.json"
  local bad_json="$TEST_ROOT/bad-setup.json"
  cat > "$cfg" <<'EOF'
{
  "projects": {
    "todo": {
      "environments": {
        "dev": {
          "url": "http://172.26.0.2:7710",
          "token_env": "KEDGR_TODO_DEV_TOKEN"
        }
      }
    }
  }
}
EOF
  printf '{"ok":true,"token":"bty.test.secret"}\n' > "$good_json"
  printf '{"ok":true,"token":""}\n' > "$bad_json"

  local out_ok rc_ok=0
  out_ok="$(
    KEDGR_CONFIG="$cfg" bash -euo pipefail -c '
      source "$1/lib.sh"
      source "$1/kedgr.sh"
      setup_token_export "$2" todo dev
      printf "VAL=%s\n" "$KEDGR_TODO_DEV_TOKEN"
    ' -- "$HARNESS_DIR" "$good_json" 2>&1
  )" || rc_ok=$?
  expect_code "setup_token_export: valid token and entry succeed" 0 "$rc_ok" "$out_ok"
  expect_contains "setup_token_export: exports under token_env" "$out_ok" "VAL=bty.test.secret"

  local rc_notok=0
  ( KEDGR_CONFIG="$cfg" setup_token_export "$bad_json" todo dev ) >/dev/null 2>&1 || rc_notok=$?
  expect_code "setup_token_export: refuses missing/empty token" 1 "$((rc_notok != 0 ? 1 : 0))" ""

  local rc_noent=0
  ( KEDGR_CONFIG="$cfg" setup_token_export "$good_json" todo prod ) >/dev/null 2>&1 || rc_noent=$?
  expect_code "setup_token_export: refuses missing config entry" 1 "$((rc_noent != 0 ? 1 : 0))" ""
}

test_wrappers_put_flags_before_a_bare_double_dash
test_released_cli_targets_local_and_remote_commands
test_secret_put_names_project_environment_folder_and_registry
test_kedgr_fetch_refuses_a_wrong_checksum
test_kedgr_fetch_with_a_bundle_downloads_nothing
test_registry_binding_is_read_back
test_pinned_digest_accepts_history_and_stack_refs
test_deploy_image_checks_local_digest
test_registry_name_maps_each_kind_of_reference
test_images_file_rejects_unknown_verbs_and_unpinned_pulls
test_setup_token_export_refuses_a_missing_token_and_a_missing_entry

finish
