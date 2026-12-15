#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "$TESTS_DIR/.." && pwd)"

for req in lib.sh manifest.sh kedgr.sh; do
  if [[ ! -f "$HARNESS_DIR/$req" ]]; then
    echo "FAIL: missing required file $HARNESS_DIR/$req" >&2
    exit 1
  fi
done

# shellcheck source=../lib.sh
source "$HARNESS_DIR/lib.sh"
# shellcheck source=../kedgr.sh
source "$HARNESS_DIR/kedgr.sh"
# shellcheck source=../manifest.sh
source "$HARNESS_DIR/manifest.sh"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kx-manifest-test.XXXXXX")"
cleanup() {
  local st=$?
  if [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" ]]; then
    rm -rf -- "$TEST_ROOT" || true
  fi
  exit "$st"
}
trap cleanup EXIT

# Fake kedgr binary that records config validate calls and succeeds.
FAKE_KEDGR="$TEST_ROOT/fake-kedgr"
FAKE_LOG="$TEST_ROOT/fake-kedgr.log"
cat > "$FAKE_KEDGR" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FAKE_LOG"
exit 0
EOF
chmod +x "$FAKE_KEDGR"
export KEDGR="$FAKE_KEDGR"

make_fixture_src() {
  local dir="$1"
  rm -rf -- "$dir"
  mkdir -p "$dir/deploy"
  cat > "$dir/kedgr.yml" <<'EOF'
project: demo
apps:
  api:
    kind: image
    image: ghcr.io/org/app.*v1
EOF
  cat > "$dir/kedgr.dev.yml" <<'EOF'
servers:
  s1:
    ssh: ubuntu@10.0.0.1
    address: 10.0.0.1
EOF
  cat > "$dir/deploy/db.yml" <<'EOF'
services:
  db:
    image: postgres:17.2-alpine
    note: dup-token and dup-token
EOF
}

test_stage_manifest_fails_when_a_rule_matches_nothing() {
  local src="$TEST_ROOT/src-nomatch" dst="$TEST_ROOT/dst-nomatch"
  make_fixture_src "$src"
  : > "$FAKE_LOG"
  local out rc=0
  out="$(stage_manifest "$src" "$dst" dev "1|does-not-exist|replacement" 2>&1)" || rc=$?
  expect_code "stage_manifest_nomatch: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "stage_manifest_nomatch: reports 0 found" "$out" "0"
  expect_eq "stage_manifest_nomatch: config validate not called" "" "$(cat "$FAKE_LOG")"
}

test_stage_manifest_fails_when_the_count_differs() {
  local src="$TEST_ROOT/src-count" dst="$TEST_ROOT/dst-count"
  make_fixture_src "$src"
  : > "$FAKE_LOG"
  local out rc=0
  out="$(stage_manifest "$src" "$dst" dev "1|dup-token|new-token" 2>&1)" || rc=$?
  expect_code "stage_manifest_count: exits non-zero" 1 "$((rc != 0 ? 1 : 0))" "$out"
  expect_contains "stage_manifest_count: prints rule" "$out" "1|dup-token|new-token"
  expect_contains "stage_manifest_count: prints real count 2" "$out" "2"
  expect_eq "stage_manifest_count: config validate not called" "" "$(cat "$FAKE_LOG")"
}

test_stage_manifest_replaces_literally() {
  local src="$TEST_ROOT/src-lit" dst="$TEST_ROOT/dst-lit"
  make_fixture_src "$src"
  # Add a line that a regex `app.*v1` would match, but literal `app.*v1` must NOT match.
  printf '  other: ghcr.io/org/appXYZv1\n' >> "$src/kedgr.yml"
  : > "$FAKE_LOG"

  local out rc=0
  out="$(stage_manifest "$src" "$dst" dev "1|ghcr.io/org/app.*v1|127.0.0.1:5000/org/app" 2>&1)" || rc=$?
  expect_code "stage_manifest_literal: exits 0" 0 "$rc" "$out"
  expect_contains "stage_manifest_literal: literal match replaced" "$(cat "$dst/kedgr.yml")" "image: 127.0.0.1:5000/org/app"
  expect_contains "stage_manifest_literal: regex-like sibling untouched" "$(cat "$dst/kedgr.yml")" "other: ghcr.io/org/appXYZv1"
  expect_contains "stage_manifest_literal: ran config validate" "$(cat "$FAKE_LOG")" "config validate -e dev --manifest-dir $dst"
}

test_stage_manifest_leaves_the_source_untouched() {
  local src="$TEST_ROOT/src-untouched" dst="$TEST_ROOT/dst-untouched"
  make_fixture_src "$src"
  local before_sha after_sha
  before_sha="$(cd "$src" && find . -type f | sort | xargs sha256sum)"

  local out rc=0
  out="$(stage_manifest "$src" "$dst" dev \
    "1|ssh: ubuntu@10.0.0.1|ssh: ops@172.26.0.2" \
    "1|address: 10.0.0.1|address: 172.26.0.2" 2>&1)" || rc=$?
  expect_code "stage_manifest_untouched: exits 0" 0 "$rc" "$out"

  after_sha="$(cd "$src" && find . -type f | sort | xargs sha256sum)"
  expect_eq "stage_manifest_untouched: source checksums identical" "$before_sha" "$after_sha"
  expect_contains "stage_manifest_untouched: dest updated" "$(cat "$dst/kedgr.dev.yml")" "ssh: ops@172.26.0.2"
}

test_stage_manifest_fails_when_a_rule_matches_nothing
test_stage_manifest_fails_when_the_count_differs
test_stage_manifest_replaces_literally
test_stage_manifest_leaves_the_source_untouched

finish
