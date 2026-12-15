#!/usr/bin/env bash
# Disposable Docker daemon for harness tests (Linux only: WSL and GitHub runners).
# Starts one privileged container on the caller's daemon with a bind-mounted Unix
# socket owned by the caller's group and a temp root under /var/tmp (never /tmp,
# because /usr/local/bin/dind mounts a tmpfs over /tmp when /tmp is not a mountpoint).

TEST_DAEMON_DIR=""
TEST_DAEMON_CID=""
TEST_DAEMON_HOST=""
TEST_DAEMON_CALLER_HOST=""
TEST_DAEMON_CALLER_CFG=""

test_daemon_supported() {
  [[ "$(uname -s)" == "Linux" ]] || return 1
  case "${DOCKER_HOST:-}" in
    npipe://*) return 1 ;;
  esac
  return 0
}

test_daemon_stop() {
  local rc=0
  if [[ -n "${TEST_DAEMON_CID:-}" && -n "${TEST_DAEMON_CALLER_HOST:-}" ]]; then
    DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" \
    DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      docker rm --force --volumes "$TEST_DAEMON_CID" >/dev/null 2>&1 || rc=1
  fi
  if [[ -n "${TEST_DAEMON_DIR:-}" && -d "$TEST_DAEMON_DIR" ]]; then
    rm -rf -- "$TEST_DAEMON_DIR" || rc=1
  fi
  TEST_DAEMON_CID=""
  TEST_DAEMON_DIR=""
  TEST_DAEMON_HOST=""
  return "$rc"
}

test_daemon_start() {
  local offline=0
  if [[ "${1:-}" == "--offline" ]]; then
    offline=1
  fi

  test_daemon_supported || return 2
  [[ -n "${DOCKER_HOST:-}" ]] || die "test_daemon_start: DOCKER_HOST must be set"

  TEST_DAEMON_CALLER_HOST="$DOCKER_HOST"
  TEST_DAEMON_DIR="$(mktemp -d /var/tmp/kx-testd.XXXXXX)"
  mkdir -p "$TEST_DAEMON_DIR/sock" "$TEST_DAEMON_DIR/tmp" "$TEST_DAEMON_DIR/caller"

  local img_id
  img_id="$(
    outer_env "$TEST_DAEMON_DIR/caller"
    if [[ -n "${HARNESS_TEST_ROOTFS:-}" ]]; then
      mkdir -p "$TEST_DAEMON_DIR/rootfs-bundle/runner"
      cp -- "$HARNESS_TEST_ROOTFS" "$TEST_DAEMON_DIR/rootfs-bundle/runner/rootfs.tar"
      (cd "$TEST_DAEMON_DIR/rootfs-bundle/runner" && sha256sum rootfs.tar | sed 's/ \*/  /' > rootfs.sha256)
      runner_image "$TEST_DAEMON_DIR/rootfs-bundle"
    else
      runner_image
    fi
  )" || die "test_daemon_start: failed to build runner image on caller daemon"

  TEST_DAEMON_CALLER_CFG="$TEST_DAEMON_DIR/caller/docker-config"
  local hex name cidfile
  hex="$(od -An -tx1 -N4 /dev/urandom | tr -d ' \n')"
  name="kx-testd-${hex}"
  cidfile="$TEST_DAEMON_DIR/cid"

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

  local repo_root
  repo_root="$(cd "$HARNESS_DIR/.." && pwd)"

  DOCKER_HOST="$TEST_DAEMON_CALLER_HOST" \
  DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
    docker run -d \
      --name "$name" \
      --cidfile "$cidfile" \
      --privileged \
      --entrypoint /usr/local/bin/dockerd-entrypoint.sh \
      -e PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
      -e DOCKER_TLS_CERTDIR="" \
      -v /var/lib/docker \
      -v "$TEST_DAEMON_DIR/sock:/var/run/dind" \
      -v "$TEST_DAEMON_DIR:$TEST_DAEMON_DIR" \
      -v "$repo_root:$repo_root:ro" \
      "${extra_args[@]}" \
      "$img_id" \
      dockerd \
        --host=unix:///var/run/dind/docker.sock \
        --group="$(id -g)" \
        --bip=172.22.0.1/24 \
        --default-address-pool base=172.23.0.0/16,size=24 >/dev/null \
    || die "test_daemon_start: failed to start disposable daemon"

  TEST_DAEMON_CID="$(cat "$cidfile")"
  local sock="$TEST_DAEMON_DIR/sock/docker.sock"
  TEST_DAEMON_HOST="unix://$sock"

  wait_until 60 "disposable daemon socket" \
    env DOCKER_HOST="$TEST_DAEMON_HOST" DOCKER_CONFIG="$TEST_DAEMON_CALLER_CFG" \
      docker info >/dev/null 2>&1

  printf '%s\n' "$TEST_DAEMON_HOST"
}
