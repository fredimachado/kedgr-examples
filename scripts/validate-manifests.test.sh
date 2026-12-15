#!/usr/bin/env bash
# Contract tests for scripts/validate-manifests.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/validate-manifests.sh"
PASS=0
FAIL=0

run_case() {
  local name=$1
  shift
  if "$@"; then
    echo "ok  $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL  $name"
    FAIL=$((FAIL + 1))
  fi
}

# Fake kedgr: reads -e ENV and exits 1 for env "bad", prints a warning for
# env "warn", otherwise prints "manifest valid".
make_fake_kedgr() {
  local dest=$1
  cat >"$dest" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
env=""
while [ $# -gt 0 ]; do
  case "$1" in
    -e) env=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$env" in
  bad)
    echo "manifest invalid" >&2
    exit 1
    ;;
  warn)
    echo "warning: something looks off"
    echo "manifest valid"
    exit 0
    ;;
  *)
    echo "manifest valid"
    exit 0
    ;;
esac
EOF
  chmod +x "$dest"
}

fails_when_one_manifest_is_invalid() {
  local tmp kedgr out
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root/good/.kedgr" "$tmp/root/bad/.kedgr"
  : >"$tmp/root/good/.kedgr/kedgr.yml"
  : >"$tmp/root/good/.kedgr/kedgr.dev.yml"
  : >"$tmp/root/bad/.kedgr/kedgr.yml"
  : >"$tmp/root/bad/.kedgr/kedgr.bad.yml"

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [ "$status" -ne 0 ] || return 1
  grep -q 'good/.kedgr dev' <<<"$out" || return 1
  grep -qi 'valid' <<<"$out" || return 1
  grep -q 'bad/.kedgr bad' <<<"$out" || return 1
}

fails_when_no_manifest_is_found() {
  local tmp kedgr
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root"

  set +e
  "$SCRIPT" "$kedgr" "$tmp/root" >/dev/null 2>&1
  status=$?
  set -e
  rm -rf "$tmp"

  [ "$status" -ne 0 ]
}

fails_on_a_warning() {
  local tmp kedgr out
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root/ex/.kedgr"
  : >"$tmp/root/ex/.kedgr/kedgr.yml"
  : >"$tmp/root/ex/.kedgr/kedgr.warn.yml"

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [ "$status" -ne 0 ] || return 1
  grep -qi 'warn' <<<"$out" || return 1
}

skips_only_the_known_generated_base_folder() {
  local tmp kedgr out
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root/todo/.kedgr" "$tmp/root/todo-dotnet/AppHost/.kedgr"
  : >"$tmp/root/todo/.kedgr/kedgr.yml"
  : >"$tmp/root/todo/.kedgr/kedgr.dev.yml"
  : >"$tmp/root/todo-dotnet/AppHost/.kedgr/kedgr.dev.yml"

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [ "$status" -eq 0 ] || return 1
  grep -q 'skipped' <<<"$out" || return 1
  grep -q 'todo-dotnet/AppHost/.kedgr' <<<"$out" || return 1
  grep -q 'todo/.kedgr dev' <<<"$out" || return 1
}

fails_on_an_unexpected_orphan_overlay() {
  local tmp kedgr out
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root/todo/.kedgr" "$tmp/root/thumbs/.kedgr"
  : >"$tmp/root/todo/.kedgr/kedgr.yml"
  : >"$tmp/root/todo/.kedgr/kedgr.dev.yml"
  : >"$tmp/root/thumbs/.kedgr/kedgr.prod.yml"

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [ "$status" -ne 0 ] || return 1
  grep -q 'thumbs/.kedgr' <<<"$out" || return 1
  grep -q 'todo/.kedgr dev' <<<"$out" || return 1
  grep -qi 'valid' <<<"$out" || return 1
}

validates_the_exempt_folder_once_it_has_a_base_file() {
  local tmp kedgr out log
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  log="$tmp/calls.log"
  cat >"$kedgr" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >>"$log"
echo "manifest valid"
exit 0
EOF
  chmod +x "$kedgr"
  mkdir -p "$tmp/root/todo-dotnet/AppHost/.kedgr"
  : >"$tmp/root/todo-dotnet/AppHost/.kedgr/kedgr.yml"
  : >"$tmp/root/todo-dotnet/AppHost/.kedgr/kedgr.dev.yml"

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e

  [ "$status" -eq 0 ] || { rm -rf "$tmp"; return 1; }
  grep -q 'config validate' "$log" || { rm -rf "$tmp"; return 1; }
  grep -q -- '-e dev' "$log" || { rm -rf "$tmp"; return 1; }
  grep -q 'todo-dotnet/AppHost/.kedgr' "$log" || { rm -rf "$tmp"; return 1; }
  grep -qv 'skipped' <<<"$out" || true
  # Must not say skipped when the base file exists.
  if grep -q 'skipped' <<<"$out"; then
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
  return 0
}

fails_when_only_the_exempt_overlay_is_present() {
  local tmp kedgr out
  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root/todo-dotnet/AppHost/.kedgr"
  : >"$tmp/root/todo-dotnet/AppHost/.kedgr/kedgr.dev.yml"

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [ "$status" -ne 0 ] || return 1
  grep -q 'skipped' <<<"$out" || return 1
}

fails_when_discovery_cannot_read_a_subtree() {
  local tmp kedgr out
  if [ "$(id -u)" -eq 0 ]; then
    echo "# skip fails_when_discovery_cannot_read_a_subtree: running as root"
    return 0
  fi

  tmp=$(mktemp -d)
  kedgr="$tmp/kedgr"
  make_fake_kedgr "$kedgr"
  mkdir -p "$tmp/root/ok/.kedgr" "$tmp/root/secret/.kedgr"
  : >"$tmp/root/ok/.kedgr/kedgr.yml"
  : >"$tmp/root/ok/.kedgr/kedgr.dev.yml"
  : >"$tmp/root/secret/.kedgr/kedgr.yml"
  : >"$tmp/root/secret/.kedgr/kedgr.dev.yml"
  chmod 000 "$tmp/root/secret"
  if find "$tmp/root/secret" -type f >/dev/null 2>&1; then
    chmod 755 "$tmp/root/secret" || true
    rm -rf "$tmp"
    echo "# skip fails_when_discovery_cannot_read_a_subtree: directory permissions are not enforced"
    return 0
  fi

  set +e
  out=$("$SCRIPT" "$kedgr" "$tmp/root" 2>&1)
  status=$?
  set -e
  chmod 755 "$tmp/root/secret" || true
  rm -rf "$tmp"

  [ "$status" -ne 0 ]
}

echo "1..8"
if [ ! -x "$SCRIPT" ] && [ ! -f "$SCRIPT" ]; then
  echo "FAIL  script missing: $SCRIPT"
  echo "# red: validate-manifests.sh does not exist yet"
  exit 1
fi

run_case fails_when_one_manifest_is_invalid fails_when_one_manifest_is_invalid
run_case fails_when_no_manifest_is_found fails_when_no_manifest_is_found
run_case fails_on_a_warning fails_on_a_warning
run_case skips_only_the_known_generated_base_folder skips_only_the_known_generated_base_folder
run_case fails_on_an_unexpected_orphan_overlay fails_on_an_unexpected_orphan_overlay
run_case validates_the_exempt_folder_once_it_has_a_base_file validates_the_exempt_folder_once_it_has_a_base_file
run_case fails_when_only_the_exempt_overlay_is_present fails_when_only_the_exempt_overlay_is_present
run_case fails_when_discovery_cannot_read_a_subtree fails_when_discovery_cannot_read_a_subtree

echo "# $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
