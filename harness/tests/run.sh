#!/usr/bin/env bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

status=0
for t in "$TESTS_DIR"/*.test.sh; do
  echo "=== Running $(basename "$t") ==="
  if ! bash "$t"; then
    status=1
  fi
done
exit "$status"
