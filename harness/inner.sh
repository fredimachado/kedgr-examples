#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

(( $# >= 1 )) || { echo "usage: inner.sh SCENARIO..." >&2; exit 2; }

unset DOCKER_HOST DOCKER_CONTEXT
export HOME=/harness/home
export DOCKER_CONFIG=/harness/home/docker-config
export KEDGR_CONFIG=/harness/home/cli.json
export KEDGR_TOKEN_STORE=none
mkdir -p "$HOME" "$DOCKER_CONFIG"

# shellcheck source=./lib.sh
source /src/harness/lib.sh
# shellcheck source=./servers.sh
source /src/harness/servers.sh
# shellcheck source=./images.sh
source /src/harness/images.sh
# shellcheck source=./manifest.sh
source /src/harness/manifest.sh
# shellcheck source=./kedgr.sh
source /src/harness/kedgr.sh
# shellcheck source=./s3.sh
source /src/harness/s3.sh

if [[ "${HARNESS_SAVE:-0}" -eq 1 ]]; then
  bundle_save /save "$@"
  exit 0
fi

SCENARIO="$1"
scenario_file=""
if [[ -n "${HARNESS_SCENARIOS_DIR:-}" && -f "$HARNESS_SCENARIOS_DIR/$SCENARIO.sh" ]]; then
  scenario_file="$HARNESS_SCENARIOS_DIR/$SCENARIO.sh"
elif [[ -f "/src/harness/scenarios/$SCENARIO.sh" ]]; then
  scenario_file="/src/harness/scenarios/$SCENARIO.sh"
else
  die "unknown scenario: $SCENARIO"
fi

# shellcheck source=/dev/null
source "$scenario_file"
