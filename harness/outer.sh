#!/usr/bin/env bash
# Host-side lifecycle: private Docker client config, untagged runner build,
# atomic container claim, and verified single-ID cleanup.

OUTER_HARNESS_DIR="${HARNESS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
OUTER_REPO_ROOT="${REPO_ROOT:-$(cd "$OUTER_HARNESS_DIR/.." && pwd)}"

host_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$1"
  else
    printf '%s\n' "$1"
  fi
}

rand_hex() {
  local bytes="$1"
  od -An -tx1 -N"$bytes" /dev/urandom | tr -d ' \n'
}

outer_env() {
  local folder="$1"
  [[ -n "${DOCKER_HOST:-}" ]] || die "DOCKER_HOST must be set (docker contexts from user config are not read)"
  unset DOCKER_CONTEXT
  mkdir -p "$folder/docker-config" "$folder/home"
  export DOCKER_CONFIG
  DOCKER_CONFIG="$(host_path "$folder/docker-config")"
  export HOME="$folder/home"
  export MSYS_NO_PATHCONV=1
}

runner_image() {
  local bundle_dir="${1:-}"
  local bk=0
  if d buildx version >/dev/null 2>&1; then
    bk=1
  fi

  local iidfile iidfile_host
  iidfile="$(mktemp "${TMPDIR:-/tmp}/kx-iid.XXXXXX")"
  iidfile_host="$(host_path "$iidfile")"
  local rc=0
  if [[ -n "$bundle_dir" ]]; then
    local rdir="$bundle_dir/runner"
    [[ -f "$rdir/rootfs.tar" ]] || { rm -f -- "$iidfile"; die "missing $rdir/rootfs.tar"; }
    [[ -f "$rdir/rootfs.sha256" ]] || { rm -f -- "$iidfile"; die "missing $rdir/rootfs.sha256"; }
    (cd "$rdir" && sha256sum -c rootfs.sha256 >&2) || { rm -f -- "$iidfile"; die "checksum failed for $rdir/rootfs.tar"; }
    DOCKER_BUILDKIT="$bk" d build --network=none \
      -f "$(host_path "$OUTER_HARNESS_DIR/runner/Dockerfile.rootfs")" \
      --iidfile "$iidfile_host" \
      "$(host_path "$rdir")" >&2 || rc=$?
  else
    DOCKER_BUILDKIT="$bk" d build \
      --iidfile "$iidfile_host" \
      "$(host_path "$OUTER_HARNESS_DIR/runner")" >&2 || rc=$?
  fi

  if [[ "$rc" -ne 0 ]] || [[ ! -s "$iidfile" ]]; then
    rm -f -- "$iidfile"
    die "failed to build runner image"
  fi

  local id
  id="$(cat "$iidfile")"
  rm -f -- "$iidfile"
  printf '%s\n' "$id"
}

runner_rootfs_export() {
  local image_id="$1" dir="$2"
  mkdir -p "$dir/runner"
  (
    local exp_tmp cidfile hex cid=""
    exp_tmp="$(mktemp -d "${TMPDIR:-/tmp}/kx-export.XXXXXX")"
    cidfile="$exp_tmp/cid"
    # shellcheck disable=SC2329 # invoked by EXIT trap
    export_cleanup() {
      local st=$?
      trap - EXIT
      if [[ -s "$cidfile" ]]; then
        d rm --force --volumes "$(cat "$cidfile")" >/dev/null 2>&1 || st=1
      fi
      rm -rf -- "$exp_tmp"
      exit "$st"
    }
    trap export_cleanup EXIT

    hex="$(rand_hex 4)"
    d create --name "kx-export-${hex}" --cidfile "$(host_path "$cidfile")" "$image_id" /bin/true >/dev/null
    cid="$(cat "$cidfile")"
    d export -o "$(host_path "$dir/runner/rootfs.tar")" "$cid"
    d rm --force --volumes "$cid" >/dev/null
    : > "$cidfile"
    (cd "$dir/runner" && sha256sum rootfs.tar | sed 's/ \*/  /' > rootfs.sha256)
  )
}

run_claim() {
  local image_id="$1"
  [[ -n "${RUN_ID:-}" ]] || die "run_claim: RUN_ID is unset"
  [[ -n "${TOKEN:-}" ]] || die "run_claim: TOKEN is unset"
  [[ -n "${RUN_DIR:-}" ]] || die "run_claim: RUN_DIR is unset"

  mkdir -p "$RUN_DIR/logs"
  trap 'run_cleanup $?' EXIT

  local -a mount_args=(
    -v /var/lib/docker
    -v "$(host_path "$OUTER_REPO_ROOT"):/src:ro"
    -v "$(host_path "$RUN_DIR/logs"):/logs"
  )
  if [[ -n "${HARNESS_BUNDLE_DIR:-}" ]]; then
    mount_args+=(-v "$(host_path "$HARNESS_BUNDLE_DIR"):/bundle:ro")
  fi
  if [[ -n "${HARNESS_SCENARIOS_DIR:-}" ]]; then
    mount_args+=(-v "$(host_path "$HARNESS_SCENARIOS_DIR"):/scenarios-extra:ro")
  fi

  d run -d \
    --name "$RUN_ID" \
    --cidfile "$(host_path "$RUN_DIR/cid")" \
    --privileged \
    --label "kedgr-examples.harness.token=$TOKEN" \
    --entrypoint /usr/local/bin/dockerd-entrypoint.sh \
    -e PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -e DOCKER_TLS_CERTDIR="" \
    "${mount_args[@]}" \
    "$image_id" \
    dockerd \
      --bip=172.24.0.1/24 \
      --default-address-pool base=172.25.0.0/16,size=24 >/dev/null

  RUN_CID="$(cat "$RUN_DIR/cid")"
}

run_cleanup() {
  local rc="${1:-$?}"
  trap - EXIT

  local cid=""
  if [[ -n "${RUN_DIR:-}" && -s "$RUN_DIR/cid" ]]; then
    cid="$(cat "$RUN_DIR/cid")"
  elif [[ -n "${RUN_ID:-}" && -n "${TOKEN:-}" ]]; then
    local found
    if found="$(complete_listing d ps -aq --no-trunc --filter "name=^/${RUN_ID}\$" --filter "label=kedgr-examples.harness.token=${TOKEN}")"; then
      cid="$found"
    else
      echo "cleanup: failed to list containers for $RUN_ID" >&2
      rc=1
    fi
  fi

  if [[ "${HARNESS_KEEP:-0}" -eq 1 && -n "$cid" ]]; then
    printf 'Kept run container: %s\n' "$cid"
    printf '  enter:  docker exec -it %s bash\n' "$cid"
    printf '  remove: docker rm --force --volumes %s\n' "$cid"
    exit "$rc"
  fi

  if [[ -n "$cid" ]]; then
    local vols=""
    if ! vols="$(complete_listing d inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$cid")"; then
      echo "cleanup: failed to read mounts for $cid" >&2
      rc=1
      vols=""
    fi

    if ! d rm --force --volumes "$cid" >/dev/null; then
      echo "cleanup: failed to remove container $cid" >&2
      rc=1
    fi

    if d inspect "$cid" >/dev/null 2>&1; then
      echo "cleanup: container still exists after removal: $cid" >&2
      rc=1
    fi

    local ps_all=""
    if ! ps_all="$(complete_listing d ps -aq --no-trunc)"; then
      echo "cleanup: failed to verify container removal for $cid" >&2
      rc=1
    elif printf '%s\n' "$ps_all" | grep -Fxq "$cid"; then
      echo "cleanup: container still listed after removal: $cid" >&2
      rc=1
    fi

    if [[ -n "$vols" ]]; then
      local vol_all=""
      if ! vol_all="$(complete_listing d volume ls -q)"; then
        echo "cleanup: failed to verify volume removal for $cid" >&2
        rc=1
      else
        local v
        while IFS= read -r v; do
          [[ -z "$v" ]] && continue
          if printf '%s\n' "$vol_all" | grep -Fxq "$v"; then
            echo "cleanup: volume still exists after removal: $v" >&2
            rc=1
          fi
        done <<< "$vols"
      fi
    fi
  fi

  if [[ -n "${RUN_BASE_DIR:-}" && -d "$RUN_BASE_DIR" ]]; then
    rm -rf -- "$RUN_BASE_DIR"
  fi

  exit "$rc"
}

run_exec() {
  [[ -n "${RUN_CID:-}" ]] || die "run_exec: RUN_CID is unset"
  local -a env_args=()
  if [[ -n "${HARNESS_SCENARIOS_DIR:-}" ]]; then
    env_args+=(-e HARNESS_SCENARIOS_DIR=/scenarios-extra)
  fi
  d exec "${env_args[@]}" "$RUN_CID" "$@"
}

run_one() {
  local image_id="$1" scenario="$2"
  RUN_ID="${HARNESS_RUN_ID:-kx-$(rand_hex 4)}"
  TOKEN="$(rand_hex 16)"
  RUN_BASE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kx-run.XXXXXX")"
  RUN_DIR="$RUN_BASE_DIR/$RUN_ID"
  mkdir -p "$RUN_DIR/logs"

  outer_env "$RUN_DIR"
  run_claim "$image_id"
  wait_until "${HARNESS_DOCKERD_TIMEOUT:-60}" "private dockerd" run_exec docker info >/dev/null 2>&1
  run_exec bash /src/harness/inner.sh "$scenario"
}
