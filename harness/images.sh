#!/usr/bin/env bash
# Private daemon image registry, image-list parsing, and reference helpers.

REG=127.0.0.1:5000
_IMAGES_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_IMAGES_SRC_ROOT="${HARNESS_SRC_ROOT:-$(cd "$_IMAGES_LIB_DIR/.." && pwd)}"

# parse_images_file FILE: validate an .images file and emit tab-separated rows:
#   verb<TAB>source<TAB>target[<TAB>KEY=VALUE...]
parse_images_file() {
  local file="${1:?usage: parse_images_file FILE}"
  [[ -f "$file" ]] || die "parse_images_file: missing file: $file"

  local -A seen_recipes=()
  local lineno=0 line verb src target canonical arg
  local -a words=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    line="${line%$'\r'}"
    # Skip blank lines and comment lines.
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue

    read -r -a words <<< "$line"
    verb="${words[0]}"
    case "$verb" in
      pull)
        if (( ${#words[@]} != 3 )); then
          die "parse_images_file: $file:$lineno: pull requires exactly 2 arguments: $line"
        fi
        src="${words[1]}"
        target="${words[2]}"
        local digest="${src##*@}"
        local prefix="${src%@*}"
        if [[ "$src" != *@* || -z "$prefix" || "$prefix" == *@* || ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
          die "parse_images_file: $file:$lineno: unpinned pull reference: $src"
        fi
        if [[ -z "$target" || "$target" == *@* || "$target" != *:* || "$target" == *: ]]; then
          die "parse_images_file: $file:$lineno: invalid target reference: $target"
        fi
        canonical="pull"$'\t'"$src"$'\t'"$target"
        ;;
      build)
        if (( ${#words[@]} < 3 )); then
          die "parse_images_file: $file:$lineno: build requires context and target: $line"
        fi
        src="${words[1]}"
        target="${words[2]}"
        if [[ -z "$src" || "$src" == /* || "$src" == ".." || "$src" == ../* || "$src" == */.. || "$src" == */../* ]]; then
          die "parse_images_file: $file:$lineno: invalid build context path: $src"
        fi
        if [[ -z "$target" || "$target" == *@* || "$target" != *:* || "$target" == *: ]]; then
          die "parse_images_file: $file:$lineno: invalid target reference: $target"
        fi
        canonical="build"$'\t'"$src"$'\t'"$target"
        local i
        for (( i = 3; i < ${#words[@]}; i++ )); do
          arg="${words[$i]}"
          if [[ ! "$arg" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
            die "parse_images_file: $file:$lineno: invalid build argument: $arg"
          fi
          canonical+=$'\t'"$arg"
        done
        ;;
      *)
        die "parse_images_file: $file:$lineno: unknown verb '$verb'"
        ;;
    esac

    if [[ -n "${seen_recipes[$target]:-}" ]]; then
      if [[ "${seen_recipes[$target]}" != "$canonical" ]]; then
        die "parse_images_file: $file:$lineno: conflicting recipe for target '$target'"
      fi
      continue
    fi
    seen_recipes["$target"]="$canonical"
    printf '%s\n' "$canonical"
  done < "$file"
}

# registry_name REF: map an image reference to the name:tag served by $REG.
# Dies on any other registry host and on digest references (@sha256:).
registry_name() {
  local ref="${1:-}"
  [[ -n "$ref" ]] || die "registry_name: empty reference"
  if [[ "$ref" == *@* ]]; then
    die "registry_name: digest reference not allowed: $ref"
  fi

  local path
  if [[ "$ref" == "$REG/"* ]]; then
    path="${ref#"$REG/"}"
    [[ -n "$path" && "$path" != /* ]] || die "registry_name: invalid reference: $ref"
  elif [[ "$ref" == */* ]]; then
    local first="${ref%%/*}"
    if [[ "$first" == *.* || "$first" == *:* || "$first" == "localhost" ]]; then
      die "registry_name: unsupported registry host in reference: $ref"
    fi
    path="$ref"
  else
    path="library/$ref"
  fi

  local last="${path##*/}"
  if [[ "$last" == *: ]]; then
    die "registry_name: empty tag in reference: $ref"
  fi
  if [[ "$last" != *:* ]]; then
    path="${path}:latest"
  fi
  printf '%s\n' "$path"
}

# pinned_digest REF EXPECTED_PREFIX: print only sha256:<64 hex> after validating the full pin.
pinned_digest() {
  local ref="${1:-}" expected="${2:-}" digest
  [[ -n "$ref" && -n "$expected" ]] || die "pinned_digest: usage: pinned_digest REF EXPECTED_PREFIX"
  digest="${ref##*@}"
  if [[ "$ref" != "$expected@$digest" || ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    die "invalid pinned image for $expected: $ref"
  fi
  printf '%s\n' "$digest"
}

# registry_has NAME SELECTOR: return 0 for HTTP 200, 1 for 404, die otherwise.
registry_has() {
  local name="${1:?usage: registry_has NAME SELECTOR}"
  local selector="${2:?usage: registry_has NAME SELECTOR}"
  local timeout_s="${HARNESS_PROBE_TIMEOUT:-10}"
  local code
  if ! code="$(curl -sS --max-time "$timeout_s" -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.index.v1+json' \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
    "http://${REG}/v2/${name}/manifests/${selector}")"; then
    die "registry_has: request failed for ${name} (${selector})"
  fi
  case "$code" in
    200) return 0 ;;
    404) return 1 ;;
    *) die "registry_has: unexpected HTTP $code for ${name} (${selector})" ;;
  esac
}

# _images_execute_recipe VERB SRC TAG [BUILD_ARG...]
_images_execute_recipe() {
  local verb="$1" src="$2" tag="$3"
  shift 3
  case "$verb" in
    pull)
      d pull "$src" >&2
      d tag "$src" "$tag"
      ;;
    build)
      local ctx="$_IMAGES_SRC_ROOT/$src"
      [[ -d "$ctx" ]] || die "images: missing build context directory: $ctx"
      local -a bargs=()
      local a
      for a in "$@"; do
        bargs+=(--build-arg "$a")
      done
      d build "${bargs[@]}" -t "$tag" "$ctx" >&2
      ;;
    *)
      die "images: unsupported verb: $verb"
      ;;
  esac
}

# fixture_image REF: ensure REF exists in the private daemon (online path).
fixture_image() {
  local ref="${1:?usage: fixture_image REF}"
  if d image inspect "$ref" >/dev/null 2>&1; then
    return 0
  fi

  local fixture_file="$_IMAGES_LIB_DIR/fixture.images"
  local parsed
  parsed="$(parse_images_file "$fixture_file")"

  local found=0 line verb src target
  local -a fields=()
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    IFS=$'\t' read -r -a fields <<< "$line"
    verb="${fields[0]}"
    src="${fields[1]}"
    target="${fields[2]}"
    if [[ "$target" == "$ref" ]]; then
      found=1
      _images_execute_recipe "$verb" "$src" "$ref" "${fields[@]:3}"
      break
    fi
  done <<< "$parsed"

  if (( found == 0 )); then
    die "fixture_image: no entry in $fixture_file for $ref"
  fi
  d image inspect "$ref" >/dev/null 2>&1 || die "fixture_image: image not present after loading $ref"
}

_registry_ping() {
  local code
  code="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "http://${REG}/v2/" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

# registry_start: start the run registry at $REG and wait until /v2/ answers 200.
registry_start() {
  local running
  running="$(d inspect --format '{{.State.Running}}' registry 2>/dev/null || true)"
  if [[ "$running" == "true" ]] && _registry_ping; then
    return 0
  fi

  fixture_image registry:2
  if [[ -n "$running" ]]; then
    d rm --force registry >/dev/null 2>&1 || true
  fi
  d run -d --name registry -p "${REG}:5000" registry:2 >/dev/null
  wait_until 30 "run registry at $REG" _registry_ping
}

# _resolve_images_file SCENARIO: locate sibling .images using H1's override order.
_resolve_images_file() {
  local scenario="$1"
  if [[ -n "${HARNESS_SCENARIOS_DIR:-}" && -f "$HARNESS_SCENARIOS_DIR/$scenario.sh" ]]; then
    if [[ -f "$HARNESS_SCENARIOS_DIR/$scenario.images" ]]; then
      printf '%s\n' "$HARNESS_SCENARIOS_DIR/$scenario.images"
      return 0
    fi
    die "images_ready: missing images file: $HARNESS_SCENARIOS_DIR/$scenario.images"
  fi
  if [[ -f "$_IMAGES_LIB_DIR/scenarios/$scenario.images" ]]; then
    printf '%s\n' "$_IMAGES_LIB_DIR/scenarios/$scenario.images"
    return 0
  fi
  die "images_ready: missing images file for scenario '$scenario'"
}

# images_ready SCENARIO: prepare the run registry and push every image listed for SCENARIO.
images_ready() {
  local scenario="${1:?usage: images_ready SCENARIO}"
  local images_file parsed
  images_file="$(_resolve_images_file "$scenario")"
  parsed="$(parse_images_file "$images_file")"

  registry_start

  local line verb src target name tag
  local -a fields=()
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    IFS=$'\t' read -r -a fields <<< "$line"
    verb="${fields[0]}"
    src="${fields[1]}"
    target="${fields[2]}"

    _images_execute_recipe "$verb" "$src" "$REG/$target" "${fields[@]:3}"
    d push "$REG/$target" >&2

    name="${target%:*}"
    tag="${target##*:}"
    registry_has "$name" "$tag" || die "images_ready: registry missing $target after push"
  done <<< "$parsed"
}
