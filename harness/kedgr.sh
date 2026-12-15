#!/usr/bin/env bash
# Released Kedgr CLI download, wrappers, setup, secret, and deploy helpers.

_KEDGR_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _kedgr_read_version: emit "VERSION FILENAME SHA256" from kedgr-versions.txt.
_kedgr_read_version() {
  local vf="${KEDGR_VERSIONS_FILE:-$_KEDGR_LIB_DIR/kedgr-versions.txt}"
  [[ -f "$vf" ]] || die "kedgr_fetch: missing versions file: $vf"
  local line ver fname sha extra
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    read -r ver fname sha extra <<< "$line"
    if [[ -z "$ver" || -z "$fname" || -z "$sha" || -n "${extra:-}" || ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
      die "kedgr_fetch: malformed versions entry in $vf: $line"
    fi
    printf '%s %s %s\n' "$ver" "$fname" "$sha"
    return 0
  done < "$vf"
  die "kedgr_fetch: no version entry found in $vf"
}

# kedgr_fetch: install the checksum-verified released CLI at $HARNESS_HOME/kedgr
# and export KEDGR on success. Uses ${HARNESS_BUNDLE_ROOT:-/bundle} when present
# without downloading anything; otherwise downloads from the public release.
kedgr_fetch() {
  local home_dir="${HARNESS_HOME:-/harness/home}"
  local dest="$home_dir/kedgr"
  local bundle_root="${HARNESS_BUNDLE_ROOT:-/bundle}"
  local entry ver fname want_sha
  entry="$(_kedgr_read_version)"
  read -r ver fname want_sha <<< "$entry"

  mkdir -p -- "$home_dir" || die "kedgr_fetch: failed to create directory $home_dir"

  if [[ -d "$bundle_root" ]]; then
    local src="$bundle_root/kedgr/$fname"
    [[ -f "$src" ]] || die "kedgr_fetch: missing CLI binary in bundle: $src"
    if ! cp -- "$src" "$dest"; then
      rm -f -- "$dest"
      die "kedgr_fetch: failed to copy $src to $dest"
    fi
  else
    local url="${HARNESS_KEDGR_URL:-https://github.com/fredimachado/kedgr/releases/download/${ver}/${fname}}"
    if ! curl -fsSL "$url" > "$dest"; then
      rm -f -- "$dest"
      die "kedgr_fetch: failed to download $fname from $url"
    fi
  fi
  if [[ ! -f "$dest" ]]; then
    die "kedgr_fetch: binary missing at $dest"
  fi

  local got_sha
  if ! got_sha="$(sha256sum "$dest" | awk '{print $1}')"; then
    rm -f -- "$dest"
    die "kedgr_fetch: failed to hash $dest"
  fi
  if [[ "$got_sha" != "$want_sha" ]]; then
    rm -f -- "$dest"
    die "SHA-256 mismatch for $fname (got $got_sha, want $want_sha)"
  fi

  chmod +x "$dest" || die "kedgr_fetch: failed to set executable bit on $dest"
  export KEDGR="$dest"
}

# _k_insert_flags NUM_FLAGS FLAGS... ARGS...
# Insert FLAGS before the first bare "--" in ARGS, or at the end when none is present.
_k_insert_flags() {
  local nflags="$1"
  shift
  local -a flags=()
  local i
  for (( i = 0; i < nflags; i++ )); do
    flags+=("$1")
    shift
  done

  local -a out=()
  local inserted=0 arg
  for arg in "$@"; do
    if (( inserted == 0 )) && [[ "$arg" == "--" ]]; then
      out+=("${flags[@]}")
      inserted=1
    fi
    out+=("$arg")
  done
  if (( inserted == 0 )); then
    out+=("${flags[@]}")
  fi

  "${KEDGR:?KEDGR is not set}" "${out[@]}" </dev/null
}

k() {
  "${KEDGR:?KEDGR is not set}" "$@" </dev/null
}

k_local() {
  local dir="$1" env="$2"
  shift 2
  _k_insert_flags 4 -e "$env" --manifest-dir "$dir" "$@"
}

k_env() {
  local project="$1" env="$2"
  shift 2
  _k_insert_flags 4 -e "$env" --project "$project" "$@"
}

k_man() {
  local project="$1" env="$2" dir="$3"
  shift 3
  _k_insert_flags 6 -e "$env" --project "$project" --manifest-dir "$dir" "$@"
}

# secret_put PROJECT ENV DIR NAME [--registry HOST]
# Reads one non-empty line from stdin and pipes it to `kedgr secret set`.
secret_put() {
  local project="${1:?usage: secret_put PROJECT ENV DIR NAME [--registry HOST]}"
  local env="${2:?usage: secret_put PROJECT ENV DIR NAME [--registry HOST]}"
  local dir="${3:?usage: secret_put PROJECT ENV DIR NAME [--registry HOST]}"
  local name="${4:?usage: secret_put PROJECT ENV DIR NAME [--registry HOST]}"
  shift 4

  local value=""
  if ! IFS= read -r value && [[ -z "$value" ]]; then
    die "secret_put: empty stdin for secret $name"
  fi
  [[ -n "$value" ]] || die "secret_put: empty secret value for $name"

  printf '%s\n' "$value" | "${KEDGR:?KEDGR is not set}" secret set "$name" \
    -e "$env" --project "$project" --manifest-dir "$dir" "$@"
}

# secret_binding_check PROJECT ENV DIR NAME REGISTRY
# Verifies F25: `k_man ... secret list --json` reports no missing secrets and
# exactly one secret named NAME bound to REGISTRY.
secret_binding_check() {
  local project="${1:?usage: secret_binding_check PROJECT ENV DIR NAME REGISTRY}"
  local env="${2:?usage: secret_binding_check PROJECT ENV DIR NAME REGISTRY}"
  local dir="${3:?usage: secret_binding_check PROJECT ENV DIR NAME REGISTRY}"
  local name="${4:?usage: secret_binding_check PROJECT ENV DIR NAME REGISTRY}"
  local registry="${5:?usage: secret_binding_check PROJECT ENV DIR NAME REGISTRY}"

  local secret_list
  secret_list="$(k_man "$project" "$env" "$dir" secret list --json)" \
    || die "secret_binding_check: secret list failed for $project/$env"

  if ! jq -e --arg name "$name" --arg reg "$registry" '
    ((.missing // []) | length == 0) and
    ([(.secrets // [])[] | select(.name == $name)] | length == 1 and .[0].registry == $reg)
  ' <<<"$secret_list" >/dev/null 2>&1; then
    die "secret_binding_check: expected no missing secrets and $name bound to $registry; got: $secret_list"
  fi
}

# setup_token_export JSON_FILE PROJECT ENV
setup_token_export() {
  local json_file="${1:?usage: setup_token_export JSON_FILE PROJECT ENV}"
  local project="${2:?usage: setup_token_export JSON_FILE PROJECT ENV}"
  local env="${3:?usage: setup_token_export JSON_FILE PROJECT ENV}"

  [[ -f "$json_file" ]] || die "setup_token_export: missing setup JSON: $json_file"
  [[ -n "${KEDGR_CONFIG:-}" && -f "$KEDGR_CONFIG" ]] || die "setup_token_export: missing KEDGR_CONFIG: ${KEDGR_CONFIG:-<unset>}"

  local tok var
  tok="$(jq -er '.token // empty' < "$json_file" 2>/dev/null)" || die "setup_token_export: missing or empty .token in $json_file"
  tok="${tok%$'\r'}"
  [[ -n "$tok" ]] || die "setup_token_export: empty .token in $json_file"

  var="$(jq -er --arg p "$project" --arg e "$env" \
    '.projects[$p].environments[$e].token_env // empty' < "$KEDGR_CONFIG" 2>/dev/null)" \
    || die "setup_token_export: missing token_env for $project/$env in $KEDGR_CONFIG"
  var="${var%$'\r'}"
  [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "setup_token_export: invalid token_env name: $var"

  printf -v "$var" '%s' "$tok"
  # shellcheck disable=SC2163 # export the variable named by $var
  export "$var"
}

# cluster_setup PROJECT ENV DIR AGENT_SERVER [SERVER...]
cluster_setup() {
  local project="${1:?usage: cluster_setup PROJECT ENV DIR AGENT_SERVER [SERVER...]}"
  local env="${2:?usage: cluster_setup PROJECT ENV DIR AGENT_SERVER [SERVER...]}"
  local dir="${3:?usage: cluster_setup PROJECT ENV DIR AGENT_SERVER [SERVER...]}"
  shift 3
  (( $# >= 1 )) || die "cluster_setup: at least one server is required"

  local home_dir="${HOME:-${HARNESS_HOME:-/harness/home}}"
  local i=0 srv out_file
  for srv in "$@"; do
    if (( i == 0 )); then
      out_file="$home_dir/setup-${project}-${env}.json"
    else
      out_file="$home_dir/setup-${project}-${env}-${srv}.json"
    fi

    ( umask 077; : > "$out_file" )
    chmod 600 "$out_file"

    if ! k setup -e "$env" --project "$project" --manifest-dir "$dir" \
      --server "$srv" --binary "${KEDGR:?KEDGR is not set}" --no-install-docker --json > "$out_file"; then
      die "cluster_setup: kedgr setup failed on $srv (see $out_file)"
    fi

    if ! jq -e '(.ok == true) and ((.steps // []) | all(.status == "ok" or .status == "changed" or .status == "skipped"))' \
      < "$out_file" >/dev/null 2>&1; then
      die "cluster_setup: setup reported failure on $srv (see $out_file)"
    fi

    if (( i == 0 )); then
      setup_token_export "$out_file" "$project" "$env"
    fi
    i=$((i + 1))
  done
}

# deploy_image PROJECT ENV DIR APP VERSION [FLAG...]
deploy_image() {
  local project="${1:?usage: deploy_image PROJECT ENV DIR APP VERSION [FLAG...]}"
  local env="${2:?usage: deploy_image PROJECT ENV DIR APP VERSION [FLAG...]}"
  local dir="${3:?usage: deploy_image PROJECT ENV DIR APP VERSION [FLAG...]}"
  local app="${4:?usage: deploy_image PROJECT ENV DIR APP VERSION [FLAG...]}"
  local version="${5:?usage: deploy_image PROJECT ENV DIR APP VERSION [FLAG...]}"
  shift 5

  # Validate VERSION before any registry lookup: tag or bare sha256 digest only.
  if [[ "$version" == */* || "$version" == *@* ]]; then
    die "deploy_image: VERSION must be a tag or bare sha256 digest, not a full reference: $version"
  fi
  if [[ "$version" == sha256:* ]]; then
    [[ "$version" =~ ^sha256:[0-9a-f]{64}$ ]] || die "deploy_image: malformed sha256 digest: $version"
  else
    [[ "$version" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] || die "deploy_image: invalid tag: $version"
  fi

  local cfg
  cfg="$(k_local "$dir" "$env" config show --json)" || die "deploy_image: config show failed for $dir ($env)"

  local got_project kind img
  got_project="$(jq -r '.project // empty' <<<"$cfg")"
  got_project="${got_project%$'\r'}"
  [[ "$got_project" == "$project" ]] || die "deploy_image: manifest project '$got_project' != requested '$project'"

  kind="$(jq -r --arg a "$app" '.apps[$a].kind // empty' <<<"$cfg")"
  kind="${kind%$'\r'}"
  [[ "$kind" == "image" ]] || die "deploy_image: app '$app' kind is '${kind:-missing}', expected 'image'"

  img="$(jq -r --arg a "$app" '.apps[$a].image // empty' <<<"$cfg")"
  img="${img%$'\r'}"
  [[ "$img" == "$REG/"* ]] || die "deploy_image: app '$app' image '$img' is not under $REG/"

  local name="${img#"$REG/"}"
  [[ -n "$name" && "$name" != *:* && "$name" != *@* ]] || die "deploy_image: invalid repository '$name' for app '$app'"

  if ! registry_has "$name" "$version"; then
    if [[ "$version" == sha256:* ]]; then
      die "deploy_image: missing manifest in registry: ${name}@${version}"
    else
      die "deploy_image: missing image in registry: ${name}:${version}"
    fi
  fi

  local rc=0
  k_man "$project" "$env" "$dir" deploy "$app" --version "$version" --json "$@" || rc=$?
  return "$rc"
}

# deploy_compose PROJECT ENV DIR APP [FLAG...]
deploy_compose() {
  local project="${1:?usage: deploy_compose PROJECT ENV DIR APP [FLAG...]}"
  local env="${2:?usage: deploy_compose PROJECT ENV DIR APP [FLAG...]}"
  local dir="${3:?usage: deploy_compose PROJECT ENV DIR APP [FLAG...]}"
  local app="${4:?usage: deploy_compose PROJECT ENV DIR APP [FLAG...]}"
  shift 4

  local cfg
  cfg="$(k_local "$dir" "$env" config show --json)" || die "deploy_compose: config show failed for $dir ($env)"

  local got_project kind file net
  got_project="$(jq -r '.project // empty' <<<"$cfg")"
  got_project="${got_project%$'\r'}"
  [[ "$got_project" == "$project" ]] || die "deploy_compose: manifest project '$got_project' != requested '$project'"

  kind="$(jq -r --arg a "$app" '.apps[$a].kind // empty' <<<"$cfg")"
  kind="${kind%$'\r'}"
  [[ "$kind" == "compose" ]] || die "deploy_compose: app '$app' kind is '${kind:-missing}', expected 'compose'"

  file="$(jq -r --arg a "$app" '.apps[$a].file // empty' <<<"$cfg")"
  file="${file%$'\r'}"
  [[ -n "$file" && -f "$dir/$file" ]] || die "deploy_compose: missing compose file '$dir/$file' for app '$app'"

  net="$(jq -r '.network // empty' <<<"$cfg")"
  net="${net%$'\r'}"
  if [[ -z "$net" ]]; then
    net="${project}-${env}"
  fi

  local -a compose_env=(
    "PATH=$PATH"
    "HOME=${HOME:-/harness/home}"
    "KEDGR_PROJECT=$project"
    "KEDGR_ENVIRONMENT=$env"
    "KEDGR_APP=$app"
    "KEDGR_NETWORK=$net"
  )
  if [[ -n "${DOCKER_CONFIG:-}" ]]; then
    compose_env+=("DOCKER_CONFIG=$DOCKER_CONFIG")
  fi

  local key val
  while IFS= read -r -d '' key && IFS= read -r -d '' val; do
    compose_env+=("${key}=${val}")
  done < <(jq -j --arg a "$app" '(.apps[$a].env.plain // {}) | to_entries[] | "\(.key)\u0000\(.value)\u0000"' <<<"$cfg")

  local sec
  while IFS= read -r sec; do
    sec="${sec%$'\r'}"
    [[ -n "$sec" ]] || continue
    compose_env+=("${sec}=harness-secret-placeholder")
  done < <(jq -r --arg a "$app" '(.apps[$a].env.secret // [])[] | if type == "object" then keys[0] else . end' <<<"$cfg")

  local err_file images_out err_text rc=0
  err_file="$(mktemp "${TMPDIR:-/tmp}/kx-compose-err.XXXXXX")"
  images_out="$(env -i "${compose_env[@]}" docker compose -f "$dir/$file" config --images 2>"$err_file")" || rc=$?
  err_text="$(cat -- "$err_file" 2>/dev/null || true)"
  rm -f -- "$err_file"

  if (( rc != 0 )); then
    die "deploy_compose: docker compose config --images failed for $app: $err_text"
  fi
  if [[ -n "$err_text" ]]; then
    die "deploy_compose: compose warnings or unset variables for $app: $err_text"
  fi

  local count=0 raw_ref reg_ref img_name img_tag
  while IFS= read -r raw_ref; do
    raw_ref="${raw_ref%$'\r'}"
    [[ -z "$raw_ref" ]] && continue
    count=$((count + 1))
    if [[ "$raw_ref" == *'$'* || "$raw_ref" == *: ]]; then
      die "deploy_compose: unresolved image reference for $app: $raw_ref"
    fi
    reg_ref="$(registry_name "$raw_ref")"
    img_name="${reg_ref%:*}"
    img_tag="${reg_ref##*:}"
    if ! registry_has "$img_name" "$img_tag"; then
      die "deploy_compose: missing image in registry: $reg_ref (from $raw_ref)"
    fi
  done <<< "$images_out"

  if (( count == 0 )); then
    die "deploy_compose: no images resolved from $dir/$file for $app"
  fi

  local deploy_rc=0
  k_man "$project" "$env" "$dir" deploy "$app" --json "$@" || deploy_rc=$?
  return "$deploy_rc"
}
