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

# _bundle_parse_index BUNDLE_DIR: validate index.tsv and emit "FILE<TAB>REF<TAB>SHA256".
_bundle_parse_index() {
  local bdir="${1:?usage: _bundle_parse_index BUNDLE_DIR}"
  local idx="$bdir/index.tsv"
  [[ -f "$idx" ]] || die "bundle: missing index file: $idx"

  local -A seen_refs=()
  local lineno=0 line file ref sha extra
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    line="${line%$'\r'}"
    [[ -z "$line" ]] && continue
    IFS=$'\t' read -r file ref sha extra <<< "$line"
    if [[ -n "${extra:-}" || -z "$file" || -z "$ref" || -z "$sha" ]]; then
      die "bundle: malformed row in $idx:$lineno: $line"
    fi
    if [[ ! "$file" =~ ^[A-Za-z0-9._-]+\.tar$ || "$file" == "." || "$file" == ".." ]]; then
      die "bundle: invalid archive file name in $idx:$lineno: $file"
    fi
    if [[ "$ref" == *[[:space:]]* || "$ref" != *:* || "$ref" == *: || "$ref" == *@* ]]; then
      die "bundle: invalid reference in $idx:$lineno: $ref"
    fi
    if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
      die "bundle: invalid sha256 in $idx:$lineno: $sha"
    fi
    if [[ -n "${seen_refs[$ref]:-}" ]]; then
      if [[ "${seen_refs[$ref]}" != "${file}"$'\t'"${sha}" ]]; then
        die "bundle: conflicting index rows for '$ref' in $idx:$lineno"
      fi
      continue
    fi
    seen_refs["$ref"]="${file}"$'\t'"${sha}"
    printf '%s\t%s\t%s\n' "$file" "$ref" "$sha"
  done < "$idx"
}

# _bundle_verify_ref BUNDLE_DIR REF: verify archive exists and matches index.tsv sha256.
# Prints the verified tar path. Dies naming REF on missing entry, missing file, or hash mismatch.
_bundle_verify_ref() {
  local bdir="$1" ref="$2"
  local parsed
  parsed="$(_bundle_parse_index "$bdir")"

  local found=0 file entry_ref sha
  while IFS=$'\t' read -r file entry_ref sha; do
    [[ -z "$file" ]] && continue
    if [[ "$entry_ref" == "$ref" ]]; then
      found=1
      break
    fi
  done <<< "$parsed"

  if (( found == 0 )); then
    die "bundle: missing image in $bdir/index.tsv: $ref"
  fi
  local tar_path="$bdir/$file"
  [[ -f "$tar_path" ]] || die "bundle: missing archive $file for $ref"

  local got_sha
  got_sha="$(sha256sum "$tar_path" | awk '{print $1}')"
  if [[ "$got_sha" != "$sha" ]]; then
    die "bundle: SHA-256 mismatch for $ref ($file: got $got_sha, want $sha)"
  fi
  printf '%s\n' "$tar_path"
}

# _bundle_load_ref BUNDLE_DIR REF: verify tar sha256, docker load, require REF tag present.
_bundle_load_ref() {
  local bdir="$1" ref="$2"
  local tar_path
  tar_path="$(_bundle_verify_ref "$bdir" "$ref")"
  d load -i "$tar_path" >&2
  d image inspect "$ref" >/dev/null 2>&1 || die "bundle: expected local tag '$ref' not present after loading $tar_path"
}

# fixture_image REF: ensure REF exists in the private daemon.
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
      break
    fi
  done <<< "$parsed"

  if (( found == 0 )); then
    die "fixture_image: no entry in $fixture_file for $ref"
  fi

  local bundle_root="${HARNESS_BUNDLE_ROOT:-/bundle}"
  if [[ -d "$bundle_root" ]]; then
    _bundle_load_ref "$bundle_root" "$ref"
    return 0
  fi

  _images_execute_recipe "$verb" "$src" "$ref" "${fields[@]:3}"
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

# _resolve_scenario_file SCENARIO: locate SCENARIO.sh using H1's override order.
_resolve_scenario_file() {
  local scenario="$1"
  if [[ "$scenario" == *.lib || "$scenario" == *.lib.sh || "$scenario" == */* || "$scenario" == *".."* ]]; then
    die "invalid scenario name: $scenario"
  fi
  if [[ -n "${HARNESS_SCENARIOS_DIR:-}" && -f "$HARNESS_SCENARIOS_DIR/$scenario.sh" ]]; then
    printf '%s\n' "$HARNESS_SCENARIOS_DIR/$scenario.sh"
    return 0
  fi
  if [[ -f "$_IMAGES_LIB_DIR/scenarios/$scenario.sh" ]]; then
    printf '%s\n' "$_IMAGES_LIB_DIR/scenarios/$scenario.sh"
    return 0
  fi
  die "unknown scenario: $scenario"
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
# With /bundle mounted, validates the whole selection (required fixtures + scenario images)
# including every tar checksum before any docker load.
images_ready() {
  local scenario="${1:?usage: images_ready SCENARIO}"
  local images_file parsed
  images_file="$(_resolve_images_file "$scenario")"
  parsed="$(parse_images_file "$images_file")"

  local bundle_root="${HARNESS_BUNDLE_ROOT:-/bundle}"
  local line verb src target name tag
  local -a fields=()

  if [[ -d "$bundle_root" ]]; then
    # Pre-validate index.tsv, required fixture images, and all scenario images
    # (including tar sha256) before any load or registry start.
    _bundle_parse_index "$bundle_root" >/dev/null
    local fixtures_parsed
    fixtures_parsed="$(parse_images_file "$_IMAGES_LIB_DIR/fixture.images")"
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      IFS=$'\t' read -r -a fields <<< "$line"
      _bundle_verify_ref "$bundle_root" "${fields[2]}" >/dev/null
    done <<< "$fixtures_parsed"
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      IFS=$'\t' read -r -a fields <<< "$line"
      _bundle_verify_ref "$bundle_root" "${fields[2]}" >/dev/null
    done <<< "$parsed"

    registry_start

    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      IFS=$'\t' read -r -a fields <<< "$line"
      target="${fields[2]}"

      _bundle_load_ref "$bundle_root" "$target"
      d tag "$target" "$REG/$target"
      d push "$REG/$target" >&2

      name="${target%:*}"
      tag="${target##*:}"
      registry_has "$name" "$tag" || die "images_ready: registry missing $target after push"
    done <<< "$parsed"
    return 0
  fi

  registry_start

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

# _bundle_chown_written OWNER PATH...: chown only the paths bundle_save created
# (never $out itself, never runner/, no directory traversal).
_bundle_chown_written() {
  local owner="${1:?usage: _bundle_chown_written OWNER PATH...}"
  shift
  (( $# >= 1 )) || return 0
  chown -h -- "$owner" "$@"
}

# bundle_save OUT SCENARIO...: save mode only (inside the runner's private daemon).
# Fetches the verified CLI to OUT/kedgr, builds/pulls fixture.images + union of
# each scenario's .images, docker-saves one tar per distinct target, writes index.tsv last.
# Restores ownership of only the paths it creates (best effort; never changes exit status).
bundle_save() {
  local out="${1:?usage: bundle_save OUT SCENARIO...}"
  shift
  (( $# >= 1 )) || die "bundle_save: at least one scenario is required"
  [[ -d "$out" ]] || die "bundle_save: output directory does not exist: $out"

  (
    set -euo pipefail
    local -a written=()
    # shellcheck disable=SC2329 # invoked by EXIT trap
    _bundle_save_exit() {
      local st=$?
      set +e
      trap - EXIT
      if (( ${#written[@]} > 0 )); then
        local -a existing=()
        local p
        for p in "${written[@]}"; do
          if [[ -e "$p" || -L "$p" ]]; then
            existing+=("$p")
          fi
        done
        if (( ${#existing[@]} > 0 )); then
          local owner=""
          if ! owner="$(stat -c '%u:%g' "$out" 2>/dev/null)" || [[ -z "$owner" ]]; then
            printf 'harness: warning: failed to read owner of save folder %s\n' "$out" >&2
          elif ! _bundle_chown_written "$owner" "${existing[@]}" 2>/dev/null; then
            printf 'harness: warning: failed to restore ownership in save folder %s\n' "$out" >&2
          fi
        fi
      fi
      exit "$st"
    }
    trap _bundle_save_exit EXIT

    local -a images_files=("$_IMAGES_LIB_DIR/fixture.images")
    local scen scen_path scen_dir sibling
    for scen in "$@"; do
      scen_path="$(_resolve_scenario_file "$scen")"
      scen_dir="$(dirname "$scen_path")"
      sibling="$scen_dir/$scen.images"
      if [[ -f "$sibling" ]]; then
        images_files+=("$sibling")
      elif [[ "$scen_dir" == "$_IMAGES_LIB_DIR/scenarios" && "$scen" != "noop" ]]; then
        die "bundle_save: missing images file for example scenario '$scen': $sibling"
      fi
    done

    local -A all_recipes=()
    local -a all_targets=()
    local img_file parsed line target
    local -a fields=()
    for img_file in "${images_files[@]}"; do
      parsed="$(parse_images_file "$img_file")"
      while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        IFS=$'\t' read -r -a fields <<< "$line"
        target="${fields[2]}"
        if [[ -n "${all_recipes[$target]:-}" ]]; then
          if [[ "${all_recipes[$target]}" != "$line" ]]; then
            die "bundle_save: conflicting recipes for target '$target'"
          fi
          continue
        fi
        all_recipes["$target"]="$line"
        all_targets+=("$target")
      done <<< "$parsed"
    done

    # Fetch verified CLI and copy to OUT/kedgr/<filename>.
    kedgr_fetch
    local entry fname want_sha got_sha
    entry="$(_kedgr_read_version)"
    read -r _ fname want_sha <<< "$entry"
    mkdir -p "$out/kedgr"
    written+=("$out/kedgr")
    chmod 755 "$out/kedgr"
    written+=("$out/kedgr/$fname")
    cp -- "$KEDGR" "$out/kedgr/$fname"
    chmod 755 "$out/kedgr/$fname"
    got_sha="$(sha256sum "$out/kedgr/$fname" | awk '{print $1}')"
    [[ "$got_sha" == "$want_sha" ]] || die "bundle_save: copied CLI checksum mismatch for $fname"

    local tmp_idx="$out/.index.tsv.tmp"
    written+=("$tmp_idx")
    : > "$tmp_idx"
    local idx=0 verb src tar_file tar_sha
    for target in "${all_targets[@]}"; do
      idx=$((idx + 1))
      IFS=$'\t' read -r -a fields <<< "${all_recipes[$target]}"
      verb="${fields[0]}"
      src="${fields[1]}"
      _images_execute_recipe "$verb" "$src" "$target" "${fields[@]:3}"
      tar_file="${idx}.tar"
      written+=("$out/$tar_file")
      d save -o "$out/$tar_file" "$target"
      chmod 644 "$out/$tar_file"
      tar_sha="$(sha256sum "$out/$tar_file" | awk '{print $1}')"
      printf '%s\t%s\t%s\n' "$tar_file" "$target" "$tar_sha" >> "$tmp_idx"
    done

    chmod 644 "$tmp_idx"
    written+=("$out/index.tsv")
    mv -f -- "$tmp_idx" "$out/index.tsv"
  )
}
