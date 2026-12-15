#!/usr/bin/env bash
# Scenario for O2: self-hosted S3, alert receiver and OpenTelemetry collector on ops1.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

# shellcheck source=./ops.lib.sh
source /src/harness/scenarios/ops.lib.sh
images_ready ops
kedgr_fetch
servers_up ops1
ops_stage
ops_deploy
ops_assert
finish
