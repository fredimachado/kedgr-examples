#!/usr/bin/env bash
# Host-side lifecycle: private Docker client config, per-invocation labeled
# untagged runner build, atomic container claim, bounded waits/cancellation,
# best-effort diagnostics, and verified single-ID cleanup.

OUTER_HARNESS_DIR="${HARNESS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
OUTER_REPO_ROOT="${REPO_ROOT:-$(cd "$OUTER_HARNESS_DIR/.." && pwd)}"

# Bounded wait defaults (seconds), one variable per operation kind (F5).
HARNESS_CREATE_TIMEOUT="${HARNESS_CREATE_TIMEOUT:-120}"
HARNESS_SETTLE_TIMEOUT="${HARNESS_SETTLE_TIMEOUT:-30}"
HARNESS_PROBE_TIMEOUT="${HARNESS_PROBE_TIMEOUT:-10}"
HARNESS_RM_TIMEOUT="${HARNESS_RM_TIMEOUT:-60}"
HARNESS_DOCKERD_TIMEOUT="${HARNESS_DOCKERD_TIMEOUT:-60}"
HARNESS_DIAG_TIMEOUT="${HARNESS_DIAG_TIMEOUT:-30}"
HARNESS_CHILD_CLEANUP_TIMEOUT="${HARNESS_CHILD_CLEANUP_TIMEOUT:-90}"

# Clear inherited lifecycle state so an unrelated environment variable can never
# be acted on by cleanup (F4).
RUN_OWNED_DIR=""
RUN_CID=""
RUN_CREATE_PID=""
RUN_CREATE_UNSETTLED=0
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

_d_timeout() {
  local secs="$1"
  shift
  timeout -k 2 "$secs" docker "$@"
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
  unset DOCKER_CONTEXT BUILDX_CONFIG BUILDX_BUILDER
  mkdir -p "$folder/docker-config" "$folder/home"
  export DOCKER_CONFIG
  DOCKER_CONFIG="$(host_path "$folder/docker-config")"
  export HOME="$folder/home"
  export MSYS_NO_PATHCONV=1
}

# Build (BuildKit-only) or import (--images bundle) the untagged runner image
# with a unique per-invocation build label so no two invocations share an image
# ID and no unlabelled parent images are created (F12, F13, council-b F3).
runner_image() {
  local bundle_dir="${1:-}"
  local build_token="${2:-}"
  if [[ -z "$build_token" ]]; then
    build_token="$(rand_hex 16)"
  fi

  local rc=0 id=""
  if [[ -n "$bundle_dir" ]]; then
    local rdir="$bundle_dir/runner"
    [[ -f "$rdir/rootfs.tar" ]] || die "missing $rdir/rootfs.tar"
    [[ -f "$rdir/rootfs.sha256" ]] || die "missing $rdir/rootfs.sha256"
    (cd "$rdir" && sha256sum -c rootfs.sha256 >&2) || die "checksum failed for $rdir/rootfs.tar"
    id="$(d import \
      --change "LABEL kedgr-examples.harness.build=$build_token" \
      --change 'ENTRYPOINT ["/usr/local/bin/dockerd-entrypoint.sh"]' \
      "$(host_path "$rdir/rootfs.tar")")" || rc=$?
    if [[ "$rc" -ne 0 ]] || [[ -z "$id" ]]; then
      die "failed to import runner image from $rdir/rootfs.tar"
    fi
    printf '%s\n' "$id"
    return 0
  fi

  if ! _d_timeout "$HARNESS_PROBE_TIMEOUT" buildx version >/dev/null 2>&1; then
    die "docker buildx is unavailable (classic builder leaves unlabelled parent images); install buildx or pass --images DIR with an exported runner bundle"
  fi

  local iidfile iidfile_host
  iidfile="$(mktemp "${TMPDIR:-/tmp}/kx-iid.XXXXXX")"
  iidfile_host="$(host_path "$iidfile")"
  DOCKER_BUILDKIT=1 d build \
    --label "kedgr-examples.harness.build=$build_token" \
    --iidfile "$iidfile_host" \
    "$(host_path "$OUTER_HARNESS_DIR/runner")" >&2 || rc=$?

  if [[ "$rc" -ne 0 ]] || [[ ! -s "$iidfile" ]]; then
    rm -f -- "$iidfile"
    die "failed to build runner image"
  fi

  id="$(cat "$iidfile")"
  rm -f -- "$iidfile"
  printf '%s\n' "$id"
}

# Find all images carrying kedgr-examples.harness.build=<BUILD_TOKEN> via a
# complete listing, verify each image's exact build label via docker image
# inspect, and remove each with rmi --no-prune (never --force). Any listing,
# inspect, mismatch, or rmi failure is reported and returns non-zero (F12, F13,
# council-b F3, F4).
runner_image_cleanup() {
  local build_token="${1:-}"
  if [[ -z "$build_token" ]]; then
    echo "harness: runner_image_cleanup requires build token" >&2
    return 1
  fi

  local ids=""
  if ! ids="$(complete_listing _d_timeout "$HARNESS_PROBE_TIMEOUT" images -a -q --no-trunc \
    --filter "label=kedgr-examples.harness.build=${build_token}")"; then
    printf 'harness: failed to list runner images for token %s\n' "$build_token" >&2
    return 1
  fi

  local rc=0 id got_tok err seen=""
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    case "$seen" in
      *"|$id|"*) continue ;;
    esac
    seen="${seen}|${id}|"

    if ! got_tok="$(_d_timeout "$HARNESS_PROBE_TIMEOUT" image inspect \
      --format '{{index .Config.Labels "kedgr-examples.harness.build"}}' "$id" 2>&1)"; then
      printf 'harness: failed to inspect runner image %s: %s\n' "$id" "$got_tok" >&2
      rc=1
      continue
    fi
    if [[ "$got_tok" != "$build_token" ]]; then
      printf 'harness: refusing to remove image %s: build label %q does not match token %q\n' \
        "$id" "$got_tok" "$build_token" >&2
      rc=1
      continue
    fi

    if ! err="$(_d_timeout "$HARNESS_RM_TIMEOUT" rmi --no-prune "$id" 2>&1)"; then
      printf 'harness: failed to remove runner image %s: %s\n' "$id" "$err" >&2
      rc=1
    fi
  done <<< "$ids"
  return "$rc"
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
      set +e
      trap '' INT TERM
      trap - EXIT
      if [[ -s "$cidfile" ]]; then
        _d_timeout "$HARNESS_RM_TIMEOUT" rm --force --volumes "$(cat "$cidfile")" >/dev/null 2>&1 || st=1
      fi
      rm -rf -- "$exp_tmp"
      exit "$st"
    }
    trap export_cleanup EXIT

    hex="$(rand_hex 4)"
    _d_timeout "$HARNESS_CREATE_TIMEOUT" create --name "kx-export-${hex}" --cidfile "$(host_path "$cidfile")" "$image_id" /bin/true >/dev/null
    cid="$(cat "$cidfile")"
    d export -o "$(host_path "$dir/runner/rootfs.tar")" "$cid"
    _d_timeout "$HARNESS_RM_TIMEOUT" rm --force --volumes "$cid" >/dev/null
    : > "$cidfile"
    (cd "$dir/runner" && sha256sum rootfs.tar | sed 's/ \*/  /' > rootfs.sha256)
  )
}

# Build a uniquely labeled runner image, export its rootfs into DIR, and remove
# any image carrying that build token afterward (on both success and failure)
# via runner_image_cleanup (F16, council-b F3).
runner_build_and_export() {
  local dir="$1" bundle_dir="${2:-}"
  (
    set -euo pipefail
    local build_tok="" export_img_id=""
    build_tok="$(rand_hex 16)"
    # shellcheck disable=SC2329 # invoked by EXIT trap
    _build_export_cleanup() {
      local st=$?
      set +e
      trap '' INT TERM
      trap - EXIT
      if [[ -n "$build_tok" ]]; then
        runner_image_cleanup "$build_tok" || st=1
      fi
      exit "$st"
    }
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap _build_export_cleanup EXIT

    export_img_id="$(runner_image "$bundle_dir" "$build_tok")"
    runner_rootfs_export "$export_img_id" "$dir"
  )
}

# shellcheck disable=SC2329 # invoked by INT/TERM traps inside scenario child
_on_child_signal() {
  CHILD_CANCELLED=1
  # Do not immediately kill an in-flight create: wait up to HARNESS_SETTLE_TIMEOUT
  # in run_claim so ownership can settle before cleanup. Kill post-create work.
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
  RUN_CREATE_UNSETTLED=0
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
  if [[ -n "${HARNESS_SAVE_DIR:-}" ]]; then
    mount_args+=(-v "$(host_path "$HARNESS_SAVE_DIR"):/save")
  fi
  if [[ -n "${HARNESS_SCENARIOS_DIR:-}" ]]; then
    mount_args+=(-v "$(host_path "$HARNESS_SCENARIOS_DIR"):/scenarios-extra:ro")
  fi

  _d_timeout "$HARNESS_CREATE_TIMEOUT" run -d \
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

  local create_rc=0 settle_deadline=0
  while true; do
    if [[ "$CHILD_CANCELLED" -eq 0 ]]; then
      set +e
      wait "$RUN_CREATE_PID"
      create_rc=$?
      set -e
      if ! kill -0 "$RUN_CREATE_PID" 2>/dev/null; then
        break
      fi
      # Signal interrupted wait; bound settlement to HARNESS_SETTLE_TIMEOUT (F5).
      settle_deadline=$((SECONDS + HARNESS_SETTLE_TIMEOUT))
    else
      if [[ "$settle_deadline" -eq 0 ]]; then
        settle_deadline=$((SECONDS + HARNESS_SETTLE_TIMEOUT))
      fi
      if ! kill -0 "$RUN_CREATE_PID" 2>/dev/null; then
        set +e
        wait "$RUN_CREATE_PID"
        create_rc=$?
        set -e
        break
      fi
      if (( SECONDS >= settle_deadline )); then
        RUN_CREATE_UNSETTLED=1
        printf 'harness: create for %s (token %s) did not settle within %ss; terminating client\n' \
          "$RUN_ID" "$TOKEN" "$HARNESS_SETTLE_TIMEOUT" >&2
        kill -TERM "$RUN_CREATE_PID" 2>/dev/null || true
        sleep 1
        kill -KILL "$RUN_CREATE_PID" 2>/dev/null || true
        set +e
        wait "$RUN_CREATE_PID" 2>/dev/null
        create_rc=124
        set -e
        break
      fi
      sleep 0.2
    fi
  done
  RUN_CREATE_PID=""

  if [[ "$create_rc" -eq 124 || "$create_rc" -eq 137 ]]; then
    if [[ "$RUN_CREATE_UNSETTLED" -eq 0 ]]; then
      RUN_CREATE_UNSETTLED=1
      printf 'harness: create for %s (token %s) timed out after %ss\n' \
        "$RUN_ID" "$TOKEN" "$HARNESS_CREATE_TIMEOUT" >&2
    fi
  fi

  if [[ "$create_rc" -ne 0 ]]; then
    exit "$create_rc"
  fi
  if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
    exit 143
  fi

  RUN_CID="$(cat "$RUN_DIR/cid")"
}

# Best-effort diagnostic preservation under set +e with a single total elapsed
# budget (HARNESS_DIAG_TIMEOUT): never aborts cleanup, captures host-side daemon
# logs directly into a fresh host-private (0700) directory outside the
# scenario-writable /logs mount, copies only regular non-symlink files from
# /logs, reports every step failure, and prints the saved path only if the copy
# succeeded (F8, council-a F2, council-b F2).
_preserve_failed_logs() {
  local cid="${1:-}"
  local orig_opts="$-" had_err=0 copy_err=0
  set +e

  local diag_limit="${HARNESS_DIAG_TIMEOUT:-30}"
  local diag_deadline=$((SECONDS + diag_limit))

  local base="${HARNESS_FAILED_LOGS_DIR:-${TMPDIR:-/tmp}}"
  if ! mkdir -p "$base"; then
    printf 'harness: failed to save logs: cannot create directory %s\n' "$base" >&2
    [[ "$orig_opts" == *e* ]] && set -e
    return 1
  fi

  local saved=""
  if ! saved="$(mktemp -d "$base/kx-failed-${RUN_ID:-run}.XXXXXX")"; then
    printf 'harness: failed to save logs: cannot create private log folder under %s\n' "$base" >&2
    [[ "$orig_opts" == *e* ]] && set -e
    return 1
  fi

  if ! chmod 700 "$saved"; then
    printf 'harness: failed to save logs: chmod 700 failed on %s\n' "$saved" >&2
    had_err=1
  fi

  local rem step_t
  if [[ -n "$cid" ]]; then
    rem=$((diag_deadline - SECONDS))
    if (( rem <= 0 )); then
      printf 'harness: failed to capture runner docker logs for %s: diagnostic budget (%ss) exhausted\n' "$cid" "$diag_limit" >&2
      had_err=1
    else
      step_t="$HARNESS_PROBE_TIMEOUT"
      if (( rem < step_t )); then
        step_t="$rem"
      fi
      if ! _d_timeout "$step_t" logs "$cid" > "$saved/runner-dockerd.log" 2>&1; then
        printf 'harness: failed to capture runner docker logs for %s\n' "$cid" >&2
        had_err=1
      fi
    fi
  fi

  if [[ -n "${RUN_DIR:-}" && -d "$RUN_DIR/logs" && ! -L "$RUN_DIR/logs" ]]; then
    local src rel dst
    while IFS= read -r -d '' src; do
      [[ -L "$src" || ! -f "$src" ]] && continue
      rel="${src#"$RUN_DIR/logs/"}"
      [[ "$rel" == "runner-dockerd.log" ]] && continue
      rem=$((diag_deadline - SECONDS))
      if (( rem <= 0 )); then
        printf 'harness: failed to save logs: diagnostic budget (%ss) exhausted before copying %s\n' "$diag_limit" "$rel" >&2
        copy_err=1
        had_err=1
        break
      fi
      step_t="$HARNESS_PROBE_TIMEOUT"
      if (( rem < step_t )); then
        step_t="$rem"
      fi
      dst="$saved/$rel"
      if ! mkdir -p "$(dirname "$dst")" || ! timeout -k 2 "$step_t" cp -P -- "$src" "$dst"; then
        printf 'harness: failed to save logs: copy of %s failed\n' "$rel" >&2
        copy_err=1
        had_err=1
      fi
    done < <(find -P "$RUN_DIR/logs" -type f -print0 2>/dev/null)
  fi

  if [[ "$copy_err" -eq 0 ]]; then
    printf 'Failed run logs saved: %s\n' "$saved" >&2
  fi
  [[ "$orig_opts" == *e* ]] && set -e
  return "$had_err"
}

# Idempotent container, volume, and log cleanup for a single scenario run.
# Invoked by the child's EXIT trap (run_cleanup) and reconciled by the parent
# run.sh after the child ends for any reason (exit, signal, or SIGKILL) so
# cleanup can never be lost to a KILL (council-a F1/F2, council-b F1/F2).
# Returns 0 when cleanup (and requested log capture) succeeded, 1 otherwise.
run_cleanup_run() {
  local run_id="${1:-}" token="${2:-}" run_dir="${3:-}" need_logs="${4:-0}" unsettled="${5:-0}" is_parent="${6:-0}"
  local orig_opts="$-"
  set +e

  local cid="" cleanup_err=0 diag_err=0
  if [[ -n "$run_dir" && -s "$run_dir/cid" ]]; then
    cid="$(cat "$run_dir/cid" 2>/dev/null || true)"
    if [[ ! "$cid" =~ ^[0-9a-f]{64}$ ]]; then
      cid=""
    fi
  fi
  if [[ -z "$cid" ]]; then
    if [[ -n "$run_id" && -n "$token" ]]; then
      local found=""
      if found="$(complete_listing _d_timeout "$HARNESS_PROBE_TIMEOUT" ps -aq --no-trunc \
        --filter "name=^/${run_id}\$" --filter "label=kedgr-examples.harness.token=${token}")"; then
        cid="$found"
      else
        printf 'cleanup: failed to list containers for %s (token %s)\n' "$run_id" "$token" >&2
        cleanup_err=1
      fi
    else
      cleanup_err=1
    fi
  fi

  if [[ -z "$cid" && "$unsettled" -ne 0 ]]; then
    printf 'cleanup: ownership unresolved for %s (token %s) after unsettled create; refusing to remove by name alone\n' \
      "${run_id:-unknown}" "${token:-unknown}" >&2
    cleanup_err=1
  fi

  if [[ "${HARNESS_KEEP:-0}" -eq 1 && -n "$cid" ]]; then
    if [[ "$is_parent" -eq 0 ]]; then
      printf 'Kept run container: %s\n' "$cid"
      printf '  enter:  docker exec -it %s bash\n' "$cid"
      printf '  remove: docker rm --force --volumes %s\n' "$cid"
    fi
    [[ "$orig_opts" == *e* ]] && set -e
    return 0
  fi

  local cid_exists=0
  if [[ -n "$cid" ]]; then
    local ps_pre=""
    if ps_pre="$(complete_listing _d_timeout "$HARNESS_PROBE_TIMEOUT" ps -aq --no-trunc)"; then
      if grep -Fxq -- "$cid" <<< "$ps_pre"; then
        cid_exists=1
      fi
    else
      printf 'cleanup: failed to list containers before removal for %s (token %s)\n' \
        "${run_id:-unknown}" "${token:-unknown}" >&2
      cid_exists=1
      cleanup_err=1
    fi
  fi

  if [[ "$need_logs" -ne 0 && ( -z "$run_dir" || ! -f "$run_dir/logs-preserved" ) ]]; then
    if [[ "$cid_exists" -eq 1 || ( -n "$run_dir" && -d "$run_dir/logs" && "$is_parent" -eq 0 ) ]]; then
      RUN_ID="$run_id" RUN_DIR="$run_dir" _preserve_failed_logs "$cid" || diag_err=1
      if [[ -n "$run_dir" && -d "$run_dir" ]]; then
        : > "$run_dir/logs-preserved" 2>/dev/null || true
      fi
    fi
  fi

  if [[ -n "$cid" && "$cid_exists" -eq 1 ]]; then
    local vols=""
    if ! vols="$(complete_listing _d_timeout "$HARNESS_PROBE_TIMEOUT" inspect \
      --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$cid")"; then
      echo "cleanup: failed to read mounts for $cid" >&2
      cleanup_err=1
      vols=""
    fi

    if ! _d_timeout "$HARNESS_RM_TIMEOUT" rm --force --volumes "$cid" >/dev/null; then
      echo "cleanup: failed to remove container $cid" >&2
      cleanup_err=1
    fi

    if _d_timeout "$HARNESS_PROBE_TIMEOUT" inspect "$cid" >/dev/null 2>&1; then
      echo "cleanup: container still exists after removal: $cid" >&2
      cleanup_err=1
    fi

    local ps_all=""
    if ! ps_all="$(complete_listing _d_timeout "$HARNESS_PROBE_TIMEOUT" ps -aq --no-trunc)"; then
      echo "cleanup: failed to verify container removal for $cid" >&2
      cleanup_err=1
    elif grep -Fxq -- "$cid" <<< "$ps_all"; then
      echo "cleanup: container still listed after removal: $cid" >&2
      cleanup_err=1
    fi

    if [[ -n "$vols" ]]; then
      local vol_all=""
      if ! vol_all="$(complete_listing _d_timeout "$HARNESS_PROBE_TIMEOUT" volume ls -q)"; then
        echo "cleanup: failed to verify volume removal for $cid" >&2
        cleanup_err=1
      else
        local v
        while IFS= read -r v; do
          [[ -z "$v" ]] && continue
          if grep -Fxq -- "$v" <<< "$vol_all"; then
            echo "cleanup: volume still exists after removal: $v" >&2
            cleanup_err=1
          fi
        done <<< "$vols"
      fi
    fi
  fi

  local ret=0
  if [[ "$cleanup_err" -ne 0 || "$diag_err" -ne 0 ]]; then
    ret=1
  fi
  [[ "$orig_opts" == *e* ]] && set -e
  return "$ret"
}

run_cleanup() {
  local rc="${1:-$?}"
  # Cleanup runs under set +e and ignores repeated signals so container and
  # volume removal always execute regardless of diagnostic errors (F5, F8).
  set +e
  trap '' INT TERM
  trap - EXIT

  local need_logs=0
  [[ "$rc" -ne 0 ]] && need_logs=1
  if ! run_cleanup_run "${RUN_ID:-}" "${TOKEN:-}" "${RUN_DIR:-}" "$need_logs" "${RUN_CREATE_UNSETTLED:-0}" 0; then
    [[ "$rc" -eq 0 ]] && rc=1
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
  if [[ "${HARNESS_SAVE:-0}" -eq 1 ]]; then
    env_args+=(-e HARNESS_SAVE=1)
  fi
  if [[ -n "${HARNESS_SAVE_OWNER:-}" ]]; then
    env_args+=(-e "HARNESS_SAVE_OWNER=$HARNESS_SAVE_OWNER")
  fi
  d exec "${env_args[@]}" "$RUN_CID" "$@"
}

# Bounded by elapsed wall-clock time; each probe is individually bounded (F5).
_wait_for_private_dockerd() {
  local limit="${HARNESS_DOCKERD_TIMEOUT:-60}"
  local deadline=$((SECONDS + limit))
  local rem probe_t last_err=""

  while true; do
    if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
      exit 143
    fi
    rem=$((deadline - SECONDS))
    if (( rem <= 0 )); then
      break
    fi
    probe_t="$HARNESS_PROBE_TIMEOUT"
    if (( rem < probe_t )); then
      probe_t="$rem"
    fi
    if last_err="$(_d_timeout "$probe_t" exec "$RUN_CID" docker info 2>&1 >/dev/null)"; then
      if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
        exit 143
      fi
      return 0
    fi
    if (( SECONDS >= deadline )); then
      break
    fi
    sleep 1
  done

  printf 'harness: timed out waiting for private dockerd (%ss): %s\n' "$limit" "$last_err" >&2
  _d_timeout "$HARNESS_PROBE_TIMEOUT" logs "$RUN_CID" 2>&1 | tail -n 30 >&2 || true
  exit 1
}

run_one() {
  local image_id="$1" scenario="$2"
  local pre_run_id="${3:-}" pre_token="${4:-}" pre_run_dir="${5:-}"
  local -a extra_scenarios=()
  if (( $# > 5 )); then
    shift 5
    extra_scenarios=("$@")
  fi
  RUN_OWNED_DIR=""
  RUN_CID=""
  RUN_CREATE_PID=""
  RUN_CREATE_UNSETTLED=0
  RUN_ACTIVE_PID=""
  CHILD_CANCELLED=0

  if [[ -n "$pre_run_id" && -n "$pre_token" && -n "$pre_run_dir" ]]; then
    validate_run_id "$pre_run_id" || exit 2
    RUN_ID="$pre_run_id"
    TOKEN="$pre_token"
    RUN_DIR="$pre_run_dir"
    # Parent run.sh owns $RUN_DIR and removes it after its own post-child cleanup.
    RUN_OWNED_DIR=""
  else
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
  fi
  mkdir -p "$RUN_DIR/logs"

  outer_env "$RUN_DIR"
  run_claim "$image_id"
  _wait_for_private_dockerd
  if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
    exit 143
  fi

  run_exec bash /src/harness/inner.sh "$scenario" "${extra_scenarios[@]}" &
  RUN_ACTIVE_PID=$!
  if [[ "$CHILD_CANCELLED" -ne 0 ]]; then
    kill -TERM "$RUN_ACTIVE_PID" 2>/dev/null || true
  fi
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
