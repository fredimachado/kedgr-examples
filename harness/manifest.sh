#!/usr/bin/env bash
# Manifest staging with literal, count-checked replacements.

# stage_manifest SRC_DIR DEST_DIR ENV 'COUNT|FROM|TO'...
stage_manifest() {
  local src_dir="${1:?usage: stage_manifest SRC_DIR DEST_DIR ENV [COUNT|FROM|TO...]}"
  local dest_dir="${2:?usage: stage_manifest SRC_DIR DEST_DIR ENV [COUNT|FROM|TO...]}"
  local env="${3:?usage: stage_manifest SRC_DIR DEST_DIR ENV [COUNT|FROM|TO...]}"
  shift 3

  [[ -d "$src_dir" ]] || die "stage_manifest: source directory does not exist: $src_dir"
  [[ -n "$dest_dir" && "$dest_dir" != "/" ]] || die "stage_manifest: unsafe destination directory: $dest_dir"

  rm -rf -- "$dest_dir"
  mkdir -p -- "$(dirname "$dest_dir")"
  cp -R -- "$src_dir" "$dest_dir"

  local -a files=()
  local f
  while IFS= read -r -d '' f; do
    files+=("$f")
  done < <(find "$dest_dir" -type f -print0 | sort -z)

  local rule count rest from to total file_count tmp
  local -a matched_files=()
  for rule in "$@"; do
    [[ "$rule" == *"|"*"|"* ]] || die "stage_manifest: malformed rule (expected COUNT|FROM|TO): $rule"
    count="${rule%%|*}"
    rest="${rule#*|}"
    from="${rest%%|*}"
    to="${rest#*|}"

    [[ "$count" =~ ^[0-9]+$ ]] || die "stage_manifest: non-numeric count in rule: $rule"
    [[ -n "$from" ]] || die "stage_manifest: empty FROM in rule: $rule"

    total=0
    matched_files=()
    for f in "${files[@]}"; do
      file_count="$(STAGE_FROM="$from" awk '
        BEGIN { from = ENVIRON["STAGE_FROM"]; flen = length(from); n = 0 }
        {
          s = $0
          while ((idx = index(s, from)) > 0) {
            n++
            s = substr(s, idx + flen)
          }
        }
        END { print n }
      ' "$f")"
      if (( file_count > 0 )); then
        total=$((total + file_count))
        matched_files+=("$f")
      fi
    done

    if (( total != count )); then
      die "stage_manifest: rule '$rule' matched $total times (expected $count)"
    fi

    for f in "${matched_files[@]}"; do
      tmp="$(mktemp "$(dirname "$f")/.kx-stage.XXXXXX")"
      if ! STAGE_FROM="$from" STAGE_TO="$to" awk '
        BEGIN { from = ENVIRON["STAGE_FROM"]; to = ENVIRON["STAGE_TO"]; flen = length(from) }
        {
          s = $0
          out = ""
          while ((idx = index(s, from)) > 0) {
            out = out substr(s, 1, idx - 1) to
            s = substr(s, idx + flen)
          }
          print out s
        }
      ' "$f" > "$tmp"; then
        rm -f -- "$tmp"
        die "stage_manifest: failed replacing '$from' in $f"
      fi
      mv -f -- "$tmp" "$f"
    done
  done

  k_local "$dest_dir" "$env" config validate
}
