#!/usr/bin/env bash
# Fixture server lifecycle inside the run's private Docker daemon.

SERVERS_NETWORK="${SERVERS_NETWORK:-servers}"
SERVERS_SUBNET="${SERVERS_SUBNET:-172.26.0.0/24}"
HARNESS_HOME="${HARNESS_HOME:-/harness/home}"
HARNESS_SERVER_IMAGE="${HARNESS_SERVER_IMAGE:-kx-server:local}"
SERVERS_PROBE_TIMEOUT="${SERVERS_PROBE_TIMEOUT:-${HARNESS_PROBE_TIMEOUT:-10}}"

_server_timeout() {
  local secs="$1"
  shift
  timeout -k 2 "$secs" "$@"
}

ssh_home_init() {
  mkdir -p "$HARNESS_HOME/.ssh" "$HARNESS_HOME/bin"
  chmod 700 "$HARNESS_HOME/.ssh"
  if [[ ! -f "$HARNESS_HOME/.ssh/id_ed25519" ]]; then
    ssh-keygen -q -t ed25519 -N '' -C harness -f "$HARNESS_HOME/.ssh/id_ed25519"
  fi
  touch "$HARNESS_HOME/.ssh/config" "$HARNESS_HOME/.ssh/known_hosts"
  chmod 600 "$HARNESS_HOME/.ssh/config"

  local tool
  for tool in ssh scp; do
    printf '#!/bin/sh\nexec /usr/bin/%s -F "%s/.ssh/config" "$@"\n' "$tool" "$HARNESS_HOME" \
      > "$HARNESS_HOME/bin/$tool"
    chmod 755 "$HARNESS_HOME/bin/$tool"
  done

  local docker_dir=""
  if command -v docker >/dev/null 2>&1; then
    docker_dir="$(dirname "$(command -v docker)")"
  fi
  if [[ -n "$docker_dir" ]]; then
    export PATH="$HARNESS_HOME/bin:$docker_dir:/usr/bin:/bin"
  else
    export PATH="$HARNESS_HOME/bin:/usr/bin:/bin"
  fi
}

ssh_config_add() {
  local name="$1" ip="$2" cfg="$HARNESS_HOME/.ssh/config"
  cat >> "$cfg" <<EOF
Host $name $ip
  HostName $ip
  User ops
  IdentityFile $HARNESS_HOME/.ssh/id_ed25519
  IdentitiesOnly yes
  UserKnownHostsFile $HARNESS_HOME/.ssh/known_hosts
  StrictHostKeyChecking accept-new
EOF
}

_servers_ensure_network() {
  if ! d network inspect "$SERVERS_NETWORK" >/dev/null 2>&1; then
    d network create --driver bridge --subnet "$SERVERS_SUBNET" "$SERVERS_NETWORK" >/dev/null
  fi
}

_servers_ensure_image() {
  if declare -F fixture_image >/dev/null 2>&1; then
    fixture_image "$HARNESS_SERVER_IMAGE"
  elif ! d image inspect "$HARNESS_SERVER_IMAGE" >/dev/null 2>&1; then
    d build -t "$HARNESS_SERVER_IMAGE" /src/harness/server >&2
  fi
}

_server_systemd_ready() {
  local name="$1" st
  local lim="${_SERVER_PROBE_LIMIT:-$SERVERS_PROBE_TIMEOUT}"
  st="$(_server_timeout "$lim" docker exec "$name" systemctl is-system-running 2>/dev/null || true)"
  [[ "$st" == "running" || "$st" == "degraded" ]]
}

_server_capture_diag() {
  local name="$1" reason="$2"
  local diag_file="/logs/server-${name}-diag.log"
  local lim="$SERVERS_PROBE_TIMEOUT"
  {
    printf '=== server %s readiness timeout: %s ===\n' "$name" "$reason"
    printf '--- systemctl is-system-running ---\n'
    _server_timeout "$lim" docker exec "$name" systemctl is-system-running 2>&1 || true
    printf '--- systemctl --failed ---\n'
    _server_timeout "$lim" docker exec "$name" systemctl --failed --no-legend --plain 2>&1 || true
    printf '--- journalctl -u docker ---\n'
    _server_timeout "$lim" docker exec "$name" journalctl -u docker --no-pager -n 40 2>&1 || true
    printf '--- journalctl -u ssh ---\n'
    _server_timeout "$lim" docker exec "$name" journalctl -u ssh --no-pager -n 40 2>&1 || true
  } > "$diag_file" 2>&1 || true
  cat "$diag_file" >&2 || true
}

_server_wait() {
  local name="$1" limit="$2" what="$3"
  shift 3
  if [[ "${1:-}" == "d" ]]; then
    shift
    set -- docker "$@"
  fi
  local deadline=$((SECONDS + limit))
  local rem probe_t
  while true; do
    rem=$((deadline - SECONDS))
    if (( rem <= 0 )); then
      break
    fi
    probe_t="$SERVERS_PROBE_TIMEOUT"
    if (( rem < probe_t )); then
      probe_t="$rem"
    fi
    if declare -F "$1" >/dev/null 2>&1; then
      if _SERVER_PROBE_LIMIT="$probe_t" "$@" >/dev/null 2>&1; then
        return 0
      fi
    else
      if _server_timeout "$probe_t" "$@" >/dev/null 2>&1; then
        return 0
      fi
    fi
    if (( SECONDS >= deadline )); then
      break
    fi
    sleep 1
  done
  _server_capture_diag "$name" "$what"
  die "timed out waiting for $what"
}

server_start() {
  local name="$1"
  _servers_ensure_network
  ssh_home_init
  _servers_ensure_image

  d volume create "${name}-docker" >/dev/null
  d volume create "${name}-containerd" >/dev/null

  d run -d \
    --name "$name" \
    --hostname "$name" \
    --privileged \
    --cgroupns=private \
    --tmpfs /run \
    --tmpfs /run/lock \
    --shm-size=256m \
    --network "$SERVERS_NETWORK" \
    -v "${name}-docker:/var/lib/docker" \
    -v "${name}-containerd:/var/lib/containerd" \
    "$HARNESS_SERVER_IMAGE" >/dev/null

  _server_wait "$name" 90 "systemd on $name" _server_systemd_ready "$name"
  _server_wait "$name" 60 "dockerd on $name" docker exec "$name" docker info

  local pub
  pub="$(cat "$HARNESS_HOME/.ssh/id_ed25519.pub")"
  d exec "$name" sh -eu -c "
    install -d -m 700 -o ops -g ops /home/ops/.ssh
    install -d -m 700 /root/.ssh
    printf '%s\n' \"\$1\" > /home/ops/.ssh/authorized_keys
    chown ops:ops /home/ops/.ssh/authorized_keys
    chmod 600 /home/ops/.ssh/authorized_keys
    printf '%s\n' \"\$1\" > /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
  " -- "$pub"

  local ip
  ip="$(server_ip "$name")"
  [[ -n "$ip" ]] || die "server_start: no IP address for $name"
  ssh_config_add "$name" "$ip"

  _server_wait "$name" 30 "sshd on $name" ssh -o BatchMode=yes -o ConnectTimeout=3 "$name" true
  server_forward "$name" 5000
}

server_forward() {
  local name="$1" port="$2"
  local err_file err_text
  err_file="$(mktemp "${TMPDIR:-/tmp}/kx-fwd-err.XXXXXX")"
  if ! ssh -fNT -o BatchMode=yes -o ExitOnForwardFailure=yes -R "${port}:127.0.0.1:${port}" "$name" \
    </dev/null >/dev/null 2>"$err_file"; then
    err_text="$(cat -- "$err_file" 2>/dev/null || true)"
    rm -f -- "$err_file"
    die "server_forward: reverse forward of $port to $name failed: $err_text"
  fi
  rm -f -- "$err_file"
}

peek_start() {
  local server="$1" network="$2" upstream="$3"
  local listen="${PEEK_SOCAT_LISTEN:-TCP-LISTEN:8080,fork,reuseaddr}"
  local limit="${PEEK_READY_TIMEOUT:-30}"
  local id
  id="$(server_root "$server" docker run -d --network "$network" -p 127.0.0.1:8080:8080 alpine/socat \
    "$listen" "TCP:$upstream")" || die "peek_start: failed to start socat container on $server"
  [[ -n "$id" ]] || die "peek_start: empty container ID on $server"

  local deadline=$((SECONDS + limit))
  local state status logs probe_t rem
  while true; do
    rem=$((deadline - SECONDS))
    if (( rem <= 0 )); then
      break
    fi
    probe_t="$SERVERS_PROBE_TIMEOUT"
    if (( rem < probe_t )); then
      probe_t="$rem"
    fi

    state="$(_server_timeout "$probe_t" docker exec "$server" docker inspect \
      --format '{{.State.Running}} {{.State.Status}} {{.State.ExitCode}}' "$id" 2>/dev/null || true)"
    if [[ "$state" == false* ]]; then
      logs="$(_server_timeout "$SERVERS_PROBE_TIMEOUT" docker exec "$server" docker logs "$id" 2>&1 || true)"
      peek_stop "$server" "$id"
      die "peek_start: forward container exited on $server (state: $state): $logs"
    fi

    if [[ "$state" == true* ]]; then
      status="$(_server_timeout "$probe_t" ssh -o BatchMode=yes -o ConnectTimeout=3 "$server" \
        curl -sS -o /dev/null -w '%{http_code}' --max-time "$probe_t" http://127.0.0.1:8080/health 2>/dev/null || true)"
      if [[ "$status" == "200" ]]; then
        state="$(_server_timeout "$SERVERS_PROBE_TIMEOUT" docker exec "$server" docker inspect \
          --format '{{.State.Running}}' "$id" 2>/dev/null || true)"
        if [[ "$state" == "true" ]]; then
          printf '%s\n' "$id"
          return 0
        fi
      fi
    fi

    if (( SECONDS >= deadline )); then
      break
    fi
    sleep 1
  done

  state="$(_server_timeout "$SERVERS_PROBE_TIMEOUT" docker exec "$server" docker inspect \
    --format '{{.State.Status}} running={{.State.Running}} exit={{.State.ExitCode}}' "$id" 2>&1 || true)"
  logs="$(_server_timeout "$SERVERS_PROBE_TIMEOUT" docker exec "$server" docker logs "$id" 2>&1 || true)"
  peek_stop "$server" "$id"
  die "peek_start: timed out waiting for /health on $server ($upstream); state: $state; logs: $logs"
}

peek_stop() {
  local server="$1" id="$2"
  server_root "$server" docker rm -f "$id" >/dev/null 2>&1 || true
}

servers_up() {
  local name
  for name in "$@"; do
    server_start "$name"
  done
}

server_ip() {
  local name="$1"
  d inspect --format "{{(index .NetworkSettings.Networks \"$SERVERS_NETWORK\").IPAddress}}" "$name"
}

server_ssh() {
  local name="$1"
  shift
  # shellcheck disable=SC2029 # caller intends client-side expansion of its own arguments
  ssh "$name" "$@"
}

server_root() {
  local name="$1"
  shift
  d exec "$name" "$@"
}

server_destroy() {
  local name="$1"
  d rm --force "$name" >/dev/null 2>&1 || true
  d volume rm --force "${name}-docker" "${name}-containerd" >/dev/null 2>&1 || true
}
