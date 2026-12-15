#!/usr/bin/env bash
# Validate every Kedgr overlay under ROOT with the given kedgr binary.
# Usage: validate-manifests.sh KEDGR_BINARY [ROOT]
set -euo pipefail

# Overlays here may lack kedgr.yml until aspire deploy writes it.
GENERATED_BASE_DIRS=(todo-dotnet/AppHost/.kedgr)

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "usage: $0 KEDGR_BINARY [ROOT]" >&2
  exit 2
fi

KEDGR_BINARY=$1
ROOT=${2:-.}

if [ ! -x "$KEDGR_BINARY" ] && [ ! -f "$KEDGR_BINARY" ]; then
  echo "kedgr binary not found: $KEDGR_BINARY" >&2
  exit 1
fi

# Resolve ROOT to an absolute path so relative prints stay stable.
ROOT=$(cd "$ROOT" && pwd)

is_generated_base_dir() {
  local rel=$1
  local d
  for d in "${GENERATED_BASE_DIRS[@]}"; do
    if [ "$rel" = "$d" ]; then
      return 0
    fi
  done
  return 1
}

failed=0
validated=0

discovery=$(mktemp)
cleanup() { rm -f "$discovery"; }
trap cleanup EXIT

# Discover overlays from the files themselves, not from base manifests.
# A failing find must fail the script (pipefail); do not hide it in
# process substitution.
find "$ROOT" -type f -name 'kedgr.*.yml' ! -name 'kedgr.yml' -print0 \
  | sort -z >"$discovery"

while IFS= read -r -d '' overlay; do
  dir=$(dirname "$overlay")
  base=$(basename "$overlay")
  # kedgr.<env>.yml → env is the middle part.
  env=${base#kedgr.}
  env=${env%.yml}
  rel=${dir#"$ROOT"/}

  if [ ! -f "$dir/kedgr.yml" ]; then
    if is_generated_base_dir "$rel"; then
      echo "$rel $env: skipped"
      continue
    fi
    echo "$rel $env: orphan overlay (missing kedgr.yml)"
    failed=1
    continue
  fi

  validated=$((validated + 1))

  set +e
  out=$("$KEDGR_BINARY" config validate -e "$env" --manifest-dir "$dir" 2>&1)
  status=$?
  set -e

  if [ "$status" -ne 0 ]; then
    echo "$rel $env: invalid"
    printf '%s\n' "$out" | sed 's/^/  /'
    failed=1
    continue
  fi

  if grep -qi '^warning:' <<<"$out"; then
    echo "$rel $env: warning"
    printf '%s\n' "$out" | sed 's/^/  /'
    failed=1
    continue
  fi

  echo "$rel $env: valid"
done <"$discovery"

if [ "$validated" -eq 0 ]; then
  echo "no overlays validated under $ROOT" >&2
  exit 1
fi

exit "$failed"
