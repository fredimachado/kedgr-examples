#!/usr/bin/env bash
# Host-side lifecycle: private Docker client config, untagged runner build,
# atomic container claim, signal-safe cancellation, and verified single-ID cleanup.

OUTER_HARNESS_DIR="${HARNESS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
OUTER_REPO_ROOT="${REPO_ROOT:-$(cd "$OUTER_HARNESS_DIR/.." && pwd)}"

# Clear inherited lifecycle state so an unrelated environment variable can never
# be acted on by cleanup (F4).
RUN_OWNED_DIR=""
RUN_CID=""
RUN_CREATE_PID=""
RUN_ACTIVE_PID=""
CHILD_CANCELLED=0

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

validate_run_id() {
  local id="${1:-}"
  if [[ ! "$id" =~ ^kx-[a-z0-9][a-z0-9-]{0,60}$ ]]; then
    printf 'harness: invalid HARNESS_RUN_ID: %q (must match ^kx-[a-z0-9][a-z0-9-]{0,60}$)\n' "$id" >&2
    return 2
  fi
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

runner_image_record_before() {
  local out_file="$1"
  local ids
  ids="$(complete_listing d images -aq --no-trunc)" || die "failed to list existing images before runner build"
  printf '%s\n' "$ids" | grep -v '^$' | sort -u > "$out_file" || : > "$out_file"
}

runner_image_cleanup() {
  local image_id="${1:-}" before_file="${2:-}"
  [[ -n "$image_id" && -n "$before_file" && -f "$before_file" ]] || return 0
  if grep -Fxq "$image_id" "$before_file"; then
    return 0
  fi
  local err=""
  if ! err="$(d rmi "$image_id" 2>&1)"; then
    printf 'harness: kept runner image %s: %s\n' "$image_id" "$err" >&2
  fi
  return 0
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
      trap '' INT TERM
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

# shellcheck disable=SC2329 # invoked by INT/TERM traps inside scenario child
_on_child_signal() {
  CHILD_CANCELLED=1
  # Never kill an in-flight docker create/run: let its outcome settle so cleanup
  # sees the exact container ID or settled absence. Kill active post-create work.
  if [[ -n "${RUN_ACTIVE_PID:-}" ]]; then
    kill -TERM "$RUN_ACTIVE_PID" 2>/dev/null || true
  fi
}

run_claim() {
  local image_id="$1"
  [[ -n "${RUN_ID:-}" ]] || die "run_claim: RUN_ID is unset"
  validate_run_id "$RUN_ID" || exit 2
  [[ -n "${TOKEN:-}" ]] || die "run_claim: TOKEN is unset"
  [[ -n "${RUN_DIR:-}" ]] || die "run_claim: RUN_DIR is unset"

  mkdir -p "$RUN_DIR/logs"
  CHILD_CANCELLED=0
  RUN_CREATE_PID=""
  RUN_ACTIVE_PID=""
  trap '_on_child_signal' INT TERM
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
      --default-address-pool base=172.25.0.0/16,size=24 >/dev/null &
  RUN_CREATE_PID=$!

  local create_rc=0
  while true; do
    set +e
    wait "$RUN_CREATE_PID"
    create_rc=$?
    set -e
    if ! kill -0 "$RUN_CREATE_PID" 2>/dev/null; then
      break
    fi
  done
  RUN_CREATE_PID=""

  if [[ "$create_rc" -ne 0 ]]; then
    exit "$create_rc"
  fi
  if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
    exit 143
  fi

  RUN_CID="$(cat "$RUN_DIR/cid")"
}

_preserve_failed_logs() {
  local cid="${1:-}"
  [[ -n "${RUN_DIR:-}" && -d "$RUN_DIR/logs" ]] || return 0
  if [[ -n "$cid" ]]; then
    d logs "$cid" > "$RUN_DIR/logs/runner-dockerd.log" 2>&1 || true
  fi
  local base="${HARNESS_FAILED_LOGS_DIR:-${TMPDIR:-/tmp}}"
  mkdir -p "$base"
  local saved
  saved="$(mktemp -d "$base/kx-failed-${RUN_ID:-run}.XXXXXX")" || return 0
  chmod 700 "$saved"
  cp -r "$RUN_DIR/logs/." "$saved/" 2>/dev/null || true
  printf 'Failed run logs saved: %s\n' "$saved" >&2
}

run_cleanup() {
  local rc="${1:-$?}"
  # Protect cleanup from repeated signals so container and volume removal finish.
  trap '' INT TERM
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

  if [[ "$rc" -ne 0 ]]; then
    _preserve_failed_logs "$cid"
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

  # Remove only a directory explicitly created and owned by this invocation (F4).
  if [[ -n "${RUN_OWNED_DIR:-}" && -d "$RUN_OWNED_DIR" ]]; then
    rm -rf -- "$RUN_OWNED_DIR"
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

_wait_for_private_dockerd() {
  local limit="${HARNESS_DOCKERD_TIMEOUT:-60}" i last_err=""
  for ((i = 0; i < limit; i++)); do
    if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
      exit 143
    fi
    if last_err="$(run_exec docker info 2>&1 >/dev/null)"; then
      return 0
    fi
    sleep 1
  done
  printf 'harness: timed out waiting for private dockerd (%ss): %s\n' "$limit" "$last_err" >&2
  d logs "$RUN_CID" 2>&1 | tail -n 30 >&2 || true
  exit 1
}

run_one() {
  local image_id="$1" scenario="$2"
  RUN_OWNED_DIR=""
  RUN_CID=""
  RUN_CREATE_PID=""
  RUN_ACTIVE_PID=""
  CHILD_CANCELLED=0

  if [[ -n "${HARNESS_RUN_ID:-}" ]]; then
    validate_run_id "$HARNESS_RUN_ID" || exit 2
    RUN_ID="$HARNESS_RUN_ID"
  else
    RUN_ID="kx-$(rand_hex 4)"
  fi
  TOKEN="$(rand_hex 16)"

  # Keep ownership files directly inside a freshly created private directory (F1, F4).
  RUN_OWNED_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kx-run.XXXXXX")"
  chmod 700 "$RUN_OWNED_DIR"
  RUN_DIR="$RUN_OWNED_DIR"
  mkdir -p "$RUN_DIR/logs"

  outer_env "$RUN_DIR"
  run_claim "$image_id"
  _wait_for_private_dockerd

  run_exec bash /src/harness/inner.sh "$scenario" &
  RUN_ACTIVE_PID=$!
  local exec_rc=0
  while true; do
    set +e
    wait "$RUN_ACTIVE_PID"
    exec_rc=$?
    set -e
    if ! kill -0 "$RUN_ACTIVE_PID" 2>/dev/null; then
      break
    fi
  done
  RUN_ACTIVE_PID=""

  if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
    exit 143
  fi
  return "$exec_rc"
}
