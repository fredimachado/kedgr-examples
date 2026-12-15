#!/usr/bin/env bash
# Disposable Docker daemon for harness tests (Linux only: WSL and GitHub runners).
# Starts one privileged container on the caller's daemon with a bind-mounted Unix
# socket owned by the caller's group and a temp root under /var/tmp (never /tmp,
# because /usr/local/bin/dind mounts a tmpfs over /tmp when /tmp is not a mountpoint).

TEST_DAEMON_DIR=""
TEST_DAEMON_CID=""
TEST_DAEMON_CIDFILE=""
TEST_DAEMON_NAME=""
TEST_DAEMON_TOKEN=""
TEST_DAEMON_HOST=""
TEST_DAEMON_ID=""
TEST_DAEMON_CALLER_HOST=""
TEST_DAEMON_CALLER_CFG=""
TEST_DAEMON_CALLER_ID=""
TEST_DAEMON_IMG_ID=""
TEST_DAEMON_BUILD_TOKEN=""

test_daemon_supported() {
  [[ "$(uname -s)" == "Linux" ]] || return 1
  case "${DOCKER_HOST:-}" in
    npipe://*) return 1 ;;
  esac
  return 0
}

# Establish a private Docker client environment in the current test process
# before its first Docker call (F2).
test_env_init() {
  local folder="$1"
  outer_env "$folder"
}

test_daemon_stop() {
  local rc=0
  local prev_int prev_term
  prev_int="$(trap -p INT)"
  prev_term="$(trap -p TERM)"
  trap '' INT TERM

  local cid=""
  if [[ -n "${TEST_DAEMON_CIDFILE:-}" && -s "$TEST_DAEMON_CIDFILE" ]]; then
    cid="$(cat "$TEST_DAEMON_CIDFILE")"
  elif [[ -n "${TEST_DAEMON_CID:-}" ]]; then
    cid="$TEST_DAEMON_CID"
  elif [[ -n "${TEST_DAEMON_NAME:-}" && -n "${TEST_DAEMON_TOKEN:-}" && -n "${TEST_DAEMON_CALLER_HOST:-}" ]]; then
    local found=""
    if found="$(complete_listing env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker ps -aq --no-trunc \
      --filter "name=^/${TEST_DAEMON_NAME}\$" --filter "label=kedgr-examples.harness.testd.token=${TEST_DAEMON_TOKEN}")"; then
      cid="$found"
    else
      echo "test_daemon_stop: failed to list containers for $TEST_DAEMON_NAME" >&2
      rc=1
    fi
  fi

  if [[ -n "$cid" && -n "${TEST_DAEMON_CALLER_HOST:-}" ]]; then
    local vols=""
    if ! vols="$(complete_listing env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker inspect \
      --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$cid")"; then
      echo "test_daemon_stop: failed to inspect mounts for $cid" >&2
      rc=1
      vols=""
    fi

    if ! env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_RM_TIMEOUT" docker rm --force --volumes "$cid" >/dev/null; then
      echo "test_daemon_stop: failed to remove container $cid" >&2
      rc=1
    fi

    local ps_all=""
    if ! ps_all="$(complete_listing env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker ps -aq --no-trunc)"; then
      echo "test_daemon_stop: failed to verify container removal for $cid" >&2
      rc=1
    elif printf '%s\n' "$ps_all" | grep -Fxq "$cid"; then
      echo "test_daemon_stop: container still exists: $cid" >&2
      rc=1
    fi

    if [[ -n "$vols" ]]; then
      local vol_all=""
      if ! vol_all="$(complete_listing env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
        timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker volume ls -q)"; then
        echo "test_daemon_stop: failed to verify volume removal for $cid" >&2
        rc=1
      else
        local v
        while IFS= read -r v; do
          [[ -z "$v" ]] && continue
          if printf '%s\n' "$vol_all" | grep -Fxq "$v"; then
            echo "test_daemon_stop: volume still exists: $v" >&2
            rc=1
          fi
        done <<< "$vols"
      fi
    fi
  fi

  # Remove disposable daemon's labeled runner image (verified by build token, --no-prune).
  if [[ -n "${TEST_DAEMON_IMG_ID:-}" && -n "${TEST_DAEMON_BUILD_TOKEN:-}" && -n "${TEST_DAEMON_CALLER_HOST:-}" ]]; then
    if ! DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" \
      DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      DOCKER_CONTEXT="" \
      BUILDX_CONFIG="" \
      BUILDX_BUILDER="" \
      runner_image_cleanup "$TEST_DAEMON_IMG_ID" "$TEST_DAEMON_BUILD_TOKEN"; then
      rc=1
    fi
  fi

  if [[ -n "${TEST_DAEMON_DIR:-}" && -d "$TEST_DAEMON_DIR" ]]; then
    rm -rf -- "$TEST_DAEMON_DIR" || rc=1
  fi

  TEST_DAEMON_DIR=""
  TEST_DAEMON_CID=""
  TEST_DAEMON_CIDFILE=""
  TEST_DAEMON_NAME=""
  TEST_DAEMON_TOKEN=""
  TEST_DAEMON_HOST=""
  TEST_DAEMON_ID=""
  TEST_DAEMON_IMG_ID=""
  TEST_DAEMON_BUILD_TOKEN=""

  # Restore caller's INT/TERM handlers (F14).
  if [[ -n "$prev_int" ]]; then
    eval "$prev_int"
  else
    trap - INT
  fi
  if [[ -n "$prev_term" ]]; then
    eval "$prev_term"
  else
    trap - TERM
  fi
  return "$rc"
}

test_daemon_start() {
  local offline=0
  if [[ "${1:-}" == "--offline" ]]; then
    offline=1
  fi

  test_daemon_supported || return 2
  [[ -n "${DOCKER_HOST:-}" ]] || die "test_daemon_start: DOCKER_HOST must be set"

  TEST_DAEMON_CID=""
  TEST_DAEMON_CIDFILE=""
  TEST_DAEMON_NAME=""
  TEST_DAEMON_TOKEN=""
  TEST_DAEMON_HOST=""
  TEST_DAEMON_ID=""
  TEST_DAEMON_IMG_ID=""
  TEST_DAEMON_BUILD_TOKEN=""

  TEST_DAEMON_CALLER_HOST="$DOCKER_HOST"
  TEST_DAEMON_DIR="$(mktemp -d /var/tmp/kx-testd.XXXXXX)"
  chmod 700 "$TEST_DAEMON_DIR"
  mkdir -p "$TEST_DAEMON_DIR/sock" "$TEST_DAEMON_DIR/tmp" "$TEST_DAEMON_DIR/caller"
  TEST_DAEMON_CALLER_CFG="$TEST_DAEMON_DIR/caller/docker-config"
  mkdir -p "$TEST_DAEMON_CALLER_CFG" "$TEST_DAEMON_DIR/caller/home"

  TEST_DAEMON_CALLER_ID="$(
    DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker info --format '{{.ID}}'
  )" || { test_daemon_stop || true; die "test_daemon_start: failed to query caller daemon ID"; }

  TEST_DAEMON_BUILD_TOKEN="$(rand_hex 16)"
  local img_id
  img_id="$(
    set -euo pipefail
    outer_env "$TEST_DAEMON_DIR/caller"
    if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
      local rfs_parent
      rfs_parent="$(cd "$(dirname "$HARNESS_TEST_ROOTFS")" && pwd)"
      if [[ "$(basename "$rfs_parent")" == "runner" && "$(basename "$HARNESS_TEST_ROOTFS")" == "rootfs.tar" && -f "$rfs_parent/rootfs.sha256" ]]; then
        runner_image "$(cd "$rfs_parent/.." && pwd)" "$TEST_DAEMON_BUILD_TOKEN"
      else
        mkdir -p "$TEST_DAEMON_DIR/rootfs-bundle/runner"
        cp -- "$HARNESS_TEST_ROOTFS" "$TEST_DAEMON_DIR/rootfs-bundle/runner/rootfs.tar"
        (cd "$TEST_DAEMON_DIR/rootfs-bundle/runner" && sha256sum rootfs.tar | sed 's/ \*/  /' > rootfs.sha256)
        runner_image "$TEST_DAEMON_DIR/rootfs-bundle" "$TEST_DAEMON_BUILD_TOKEN"
      fi
    else
      runner_image "" "$TEST_DAEMON_BUILD_TOKEN"
    fi
  )" || { test_daemon_stop || true; die "test_daemon_start: failed to build runner image on caller daemon"; }
  TEST_DAEMON_IMG_ID="$img_id"

  local hex
  hex="$(rand_hex 4)"
  TEST_DAEMON_NAME="kx-testd-${hex}"
  TEST_DAEMON_TOKEN="$(rand_hex 16)"
  TEST_DAEMON_CIDFILE="$TEST_DAEMON_DIR/cid"

  local -a extra_args=()
  if [[ "$offline" -eq 1 ]]; then
    extra_args+=(--network none)
  fi
  if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
    local rdir
    rdir="$(cd "$(dirname "$HARNESS_TEST_ROOTFS")" && pwd)"
    extra_args+=(-v "$rdir:$rdir:ro")
  fi
  if [[ -n "${HARNESS_TEST_SERVER_TAR:-}" ]]; then
    local sdir
    sdir="$(cd "$(dirname "$HARNESS_TEST_SERVER_TAR")" && pwd)"
    extra_args+=(-v "$sdir:$sdir:ro")
  fi
  if [[ -n "${HARNESS_TEST_APP_TAR:-}" ]]; then
    local adir
    adir="$(cd "$(dirname "$HARNESS_TEST_APP_TAR")" && pwd)"
    extra_args+=(-v "$adir:$adir:ro")
  fi

  local repo_root
  repo_root="$(cd "$HARNESS_DIR/.." && pwd)"

  local -a ep_args=(--entrypoint /usr/local/bin/dockerd-entrypoint.sh)
  local -a cmd_args=(
    dockerd
      --host=unix:///var/run/dind/docker.sock
      "--group=$(id -g)"
      --bip=172.22.0.1/24
      --default-address-pool "base=172.23.0.0/16,size=24"
  )
  if [[ -n "${TEST_DAEMON_CMD:-}" ]]; then
    ep_args=(--entrypoint "")
    cmd_args=("$TEST_DAEMON_CMD")
  fi

  # Cleanup state (TEST_DAEMON_CIDFILE, TEST_DAEMON_NAME, TEST_DAEMON_TOKEN) is armed
  # before docker run so a failure after container creation still cleans up (F3).
  if ! env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
    timeout -k 2 "$HARNESS_CREATE_TIMEOUT" docker run -d \
      --name "$TEST_DAEMON_NAME" \
      --cidfile "$TEST_DAEMON_CIDFILE" \
      --label "kedgr-examples.harness.testd.token=$TEST_DAEMON_TOKEN" \
      --privileged \
      "${ep_args[@]}" \
      -e PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
      -e DOCKER_TLS_CERTDIR="" \
      -v /var/lib/docker \
      -v "$TEST_DAEMON_DIR/sock:/var/run/dind" \
      -v "$TEST_DAEMON_DIR:$TEST_DAEMON_DIR" \
      -v "$repo_root:$repo_root:ro" \
      "${extra_args[@]}" \
      "$img_id" \
      "${cmd_args[@]}" >/dev/null; then
    test_daemon_stop || true
    die "test_daemon_start: failed to start disposable daemon"
  fi

  TEST_DAEMON_CID="$(cat "$TEST_DAEMON_CIDFILE")"
  local sock="$TEST_DAEMON_DIR/sock/docker.sock"
  TEST_DAEMON_HOST="unix://$sock"

  # Use wait_until_ok (returns failure instead of calling die) so diagnostics and
  # cleanup actually run on readiness timeout (F14), with per-probe timeout capped
  # to the readiness budget (F15).
  local ready_limit="${TEST_DAEMON_READY_TIMEOUT:-60}"
  local ready_probe="$HARNESS_PROBE_TIMEOUT"
  if (( ready_limit < ready_probe )); then
    ready_probe="$ready_limit"
  fi
  if ! wait_until_ok "$ready_limit" \
    env DOCKER_HOST="$TEST_DAEMON_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$ready_probe" docker info >/dev/null 2>&1; then
    printf 'test_daemon_start: timed out waiting for disposable daemon socket (%ss)\n' \
      "${TEST_DAEMON_READY_TIMEOUT:-60}" >&2
    env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker logs "$TEST_DAEMON_CID" 2>&1 | tail -n 30 >&2 || true
    test_daemon_stop || true
    die "test_daemon_start: disposable daemon did not become ready"
  fi

  # Verify the socket actually answers as a distinct daemon from the caller (F2).
  local inner_id
  TEST_DAEMON_ID="$(
    env DOCKER_HOST="$TEST_DAEMON_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker info --format '{{.ID}}'
  )"
  inner_id="$(
    env DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      timeout -k 2 "$HARNESS_PROBE_TIMEOUT" docker exec "$TEST_DAEMON_CID" \
        docker -H unix:///var/run/dind/docker.sock info --format '{{.ID}}'
  )"
  if [[ -z "$TEST_DAEMON_ID" || "$TEST_DAEMON_ID" == "$TEST_DAEMON_CALLER_ID" || "$TEST_DAEMON_ID" != "$inner_id" ]]; then
    test_daemon_stop || true
    die "test_daemon_start: disposable daemon identity check failed (got=$TEST_DAEMON_ID inner=$inner_id caller=$TEST_DAEMON_CALLER_ID)"
  fi

  printf '%s\n' "$TEST_DAEMON_HOST"
}
