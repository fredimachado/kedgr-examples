#!/usr/bin/env bash
# S3 fixture, backup object contracts, and throwaway CA helpers.

s3_start() {
  fixture_image versity/versitygw:v1.12.0
  export S3_ENDPOINT=http://127.0.0.1:9000
  export S3_REGION="${S3_REGION:-eu-central-1}"
  export S3_ACCESS_KEY=harness
  export S3_SECRET_KEY
  S3_SECRET_KEY="$(openssl rand -hex 24)" || die 's3_start: cannot generate credentials'
  # F32: the POSIX backend must exist before Versity starts.
  d run -d --name s3 -p 127.0.0.1:9000:9000 -v s3-data:/data \
    -e "ROOT_ACCESS_KEY=$S3_ACCESS_KEY" -e "ROOT_SECRET_KEY=$S3_SECRET_KEY" \
    versity/versitygw:v1.12.0 --port :9000 --region "$S3_REGION" --health /health posix /data >/dev/null
  wait_until 30 'fixture S3' curl -fsS --max-time 5 "$S3_ENDPOINT/health" >/dev/null
}

_s3_request() (
  local want="$1" expected_range="$2" body="" headers="" code
  shift 2
  trap 'rm -f -- "$body" "$headers"' EXIT
  body="$(mktemp "$HOME/s3-response.XXXXXX")" || die 'S3: cannot create response file'
  headers="$(mktemp "$HOME/s3-headers.XXXXXX")" || die 'S3: cannot create headers file'
  local -a tls=()
  [[ -n "${S3_CACERT:-}" ]] && tls=(--cacert "$S3_CACERT")
  if ! code="$(curl -sS --max-time 30 --aws-sigv4 "aws:amz:${S3_REGION:-us-east-1}:s3" \
    --user "${S3_ACCESS_KEY:?S3_ACCESS_KEY is not set}:${S3_SECRET_KEY:?S3_SECRET_KEY is not set}" \
    "${tls[@]}" -o "$body" -D "$headers" -w '%{http_code}' "$@")"; then
    die 'S3: request failed'
  fi
  if [[ " $want " != *" $code "* ]]; then
    die "S3: unexpected HTTP status $code (expected $want)"
  fi
  if [[ -n "$expected_range" ]]; then
    local content_range total first="${expected_range%-*}" last="${expected_range#*-}"
    content_range="$(awk '
      /^HTTP\// { count=0; value="" }
      tolower($0) ~ /^content-range[[:space:]]*:/ {
        count++; value=$0; sub(/^[^:]*:[[:space:]]*/, "", value); sub(/[[:space:]]*$/, "", value)
      }
      END { if (count != 1) exit 1; print value }
    ' "$headers")" || die 's3_get: missing or duplicate Content-Range'
    [[ "$content_range" =~ ^bytes\ $first-$last/([0-9]+)$ ]] || die 's3_get: mismatched Content-Range'
    total="${BASH_REMATCH[1]}"
    if [[ "${#total}" -gt 18 ]] || (( 10#$total <= last )); then
      die 's3_get: invalid Content-Range total'
    fi
    [[ "$(wc -c < "$body")" -eq $((last - first + 1)) ]] || die 's3_get: wrong range byte count'
  fi
  # Status, headers and length are checked before exposing any object bytes.
  cat -- "$body"
)

s3_make_bucket() {
  local endpoint="$1" name="$2" region="${S3_REGION:-us-east-1}"
  [[ "$name" =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] || die 'S3: invalid bucket name'
  local -a data=()
  # F32: regions outside us-east-1 reject a bodyless CreateBucket PUT.
  if [[ "$region" != us-east-1 ]]; then
    [[ "$region" =~ ^[a-z0-9-]+$ ]] || die 'S3: invalid region'
    data=(--data-binary "<CreateBucketConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><LocationConstraint>$region</LocationConstraint></CreateBucketConfiguration>")
  fi
  _s3_request 200 '' -X PUT "${data[@]}" "$endpoint/$name" >/dev/null
}

_s3_parse_keys() {
  # Check nesting and one plain-text Key per complete Contents record. Buffer
  # every key until the whole listing validates, so malformed XML emits nothing.
  awk '
    BEGIN { RS="<" }
    function invalid() { bad=1; exit 1 }
    {
      end=index($0, ">");
      if (!end) { if ($0 !~ /^[[:space:]]*$/) invalid(); next }
      tag=substr($0, 1, end-1); value=substr($0, end+1)
      if (tag ~ /^\?xml[[:space:]]/ && !root && !depth) next
      if (depth && stack[depth] == "Key" && tag != "/Key") invalid()
      if (tag ~ /^\//) {
        name=substr(tag, 2)
        if (!depth || stack[depth] != name) invalid()
        if (name == "Contents") {
          if (key_count != 1) invalid()
          keys[++records]=key
        }
        if (name == "ListBucketResult") closed=1
        delete stack[depth]; depth--
      } else {
        name=tag; sub(/[[:space:]\/].*$/, "", name)
        if (name !~ /^[[:alpha:]_][[:alnum:]_.:-]*$/) invalid()
        single=(tag ~ /\/$/)
        if (!depth) {
          if (root || name != "ListBucketResult" || single) invalid()
          root=1
        }
        stack[++depth]=name
        if (name == "Contents") {
          if (depth != 2 || single || tag != name) invalid()
          key_count=0; key=""
        }
        if (name == "Key") {
          if (depth != 3 || stack[2] != "Contents" || single || tag != name || key_count++) invalid()
          if (value == "" || value ~ /[&[:cntrl:]]/) invalid()
          key=value
        }
        if (name == "KeyCount") {
          if (depth != 2 || declared_seen++ || value !~ /^[0-9]+$/) invalid()
          declared=value+0
        }
        if (name == "IsTruncated") {
          if (depth != 2 || truncated_seen++ || value != "false") invalid()
        }
        if (single) { delete stack[depth]; depth-- }
      }
      if ((!depth || stack[depth] == "Contents" || stack[depth] == "ListBucketResult") && value !~ /^[[:space:]]*$/) invalid()
    }
    END {
      if (bad || depth || !closed || declared_seen != 1 || truncated_seen != 1 || records != declared) exit 1
      for (i=1; i<=records; i++) print keys[i]
    }
  ' || die 's3_keys: unreadable or truncated listing'
}

s3_keys() {
  local xml
  # F32: signed GETs must include the empty-payload hash, also on older curl.
  xml="$(_s3_request 200 '' -H 'x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
    --get --data-urlencode list-type=2 --data-urlencode "prefix=$3" "$1/$2")" || return 1
  _s3_parse_keys <<< "$xml"
}

s3_get() {
  local endpoint="$1" bucket="$2" key="$3" encoded want=200 expected_range="" first last
  local -a range=()
  if [[ -n "${4:-}" ]]; then
    [[ "$4" =~ ^([0-9]+)-([0-9]+)$ ]] || die 's3_get: invalid range'
    first="${BASH_REMATCH[1]}" last="${BASH_REMATCH[2]}"
    [[ "${#first}" -le 18 && "${#last}" -le 18 ]] || die 's3_get: range exceeds integer bounds'
    first=$((10#$first)); last=$((10#$last))
    (( last >= first )) || die 's3_get: reversed range'
    expected_range="$first-$last"
    want=206
    range=(-H "Range: bytes=$expected_range")
  fi
  encoded="$(jq -rn --arg key "$key" '$key | split("/") | map(@uri) | join("/")')" || die 's3_get: invalid key'
  _s3_request "$want" "$expected_range" -H 'x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
    "${range[@]}" "$endpoint/$bucket/$encoded"
}

_backup_sidecar() {
  local key="$1"
  # State snapshots end in .db; only application archives can carry .enc.
  case "$key" in
    *.db) printf '%s.json\n' "${key%.db}"; return ;;
    *.tar.gz.enc|*.gz.enc) key="${key%.enc}" ;;
    *.tar.gz|*.gz) ;;
    *) die 'backup_added: unsupported payload suffix' ;;
  esac
  case "$key" in
    *.tar.gz) printf '%s.json\n' "${key%.tar.gz}" ;;
    *.gz) printf '%s.json\n' "${key%.gz}" ;;
  esac
}

_backup_new_keys() {
  comm -13 <(printf '%s\n' "$1" | sed '/^$/d' | LC_ALL=C sort -u) \
    <(printf '%s\n' "$2" | sed '/^$/d' | LC_ALL=C sort -u)
}

backup_added() {
  local before="$1" after="$2" payload="$3" sidecar added expected
  sidecar="$(_backup_sidecar "$payload")" || return 1
  added="$(_backup_new_keys "$before" "$after")"
  expected="$(printf '%s\n%s\n' "$payload" "$sidecar" | LC_ALL=C sort)"
  [[ "$added" == "$expected" ]] || die 'backup_added: expected exactly a new payload and its sidecar'
  printf '%s\n' "$sidecar"
}

backup_new_pair() {
  local added payload sidecar
  added="$(_backup_new_keys "$1" "$2")"
  payload="$(sed '/\.json$/d' <<< "$added")"
  [[ -n "$payload" && "$payload" != *$'\n'* ]] || die 'backup_new_pair: expected one new payload'
  sidecar="$(backup_added "$1" "$2" "$payload")" || return 1
  printf '%s\t%s\n' "$payload" "$sidecar"
}

sidecar_check() {
  local kind="$1" run="$2" sidecar="$3" project="$4" env="$5"
  [[ "$kind" == backup || "$kind" == state ]] || die "sidecar_check: unknown kind $kind"
  jq -er --arg kind "$kind" --argjson run "$run" --argjson side "$sidecar" \
    --arg project "$project" --arg env "$env" -n '
    def required($obj; $field):
      if ($obj | type) != "object" or ($obj[$field] == null) then
        error("sidecar_check: missing field " + $field)
      else $obj[$field] end;
    def equal($field):
      if required($side; $field) != required($run; $field) then
        error("sidecar_check: wrong " + $field) else true end;
    (equal("size") and equal("sha256")) |
    if required($side; "project") != $project then error("sidecar_check: wrong project")
    elif required($side; "environment") != $env then error("sidecar_check: wrong environment")
    elif $kind == "backup" and required($side; "run_id") != required($run; "id") then error("sidecar_check: wrong run_id")
    else
      (if $kind == "state" then true else required($run; "key") | endswith(".enc") end) as $sealed |
      if $sealed then
        required($side; "key_id") as $id |
        if ($id | type) != "string" or ($id | test("^[0-9a-f]{16}$") | not) then error("sidecar_check: invalid key_id")
        elif $kind == "state" then $id else true end
      elif ($side | has("key_id")) then error("sidecar_check: unexpected key_id")
      else true end
    end
  ' >/dev/null || die 'sidecar_check: validation failed'
  if [[ "$kind" == state ]]; then jq -r '.key_id' <<< "$sidecar"; fi
}

_ca_private_dir() {
  local dir home
  dir="$(realpath -m -- "$1")"
  home="$(realpath -- "$HOME")"
  [[ "$dir" == "$home/"* ]] || die 'CA directory must be under HOME'
  mkdir -p -- "$dir"
  chmod 700 "$dir"
}

ca_make() (
  umask 077
  _ca_private_dir "$1"
  # OpenSSL 1.1.1 appends -addext to host v3_ca defaults, producing duplicate extensions.
  printf '[req]\ndistinguished_name=dn\n[dn]\n' > "$1/ca.cnf"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=harness-CA -config "$1/ca.cnf" \
    -addext subjectKeyIdentifier=hash \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout "$1/ca.key" -out "$1/ca.crt" >/dev/null 2>&1
)

ca_issue() (
  umask 077
  local dir="$1" name="$2" ip="$3"
  _ca_private_dir "$dir"
  [[ "$name" =~ ^[A-Za-z0-9._-]+$ && "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || die 'ca_issue: invalid name or IP'
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$name" \
    -keyout "$dir/server.key" -out "$dir/server.csr" >/dev/null 2>&1
  printf 'subjectAltName=IP:%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "$ip" > "$dir/server.ext"
  openssl x509 -req -days 2 -in "$dir/server.csr" -CA "$dir/ca.crt" -CAkey "$dir/ca.key" \
    -CAcreateserial -extfile "$dir/server.ext" -out "$dir/server.crt" >/dev/null 2>&1
)

server_trust_ca() {
  local name="$1" crt="$2" ip
  d cp "$crt" "$name:/usr/local/share/ca-certificates/harness-ca.crt"
  server_root "$name" update-ca-certificates
  # A fresh fixture has no unit yet; installing trust must not try to restart it.
  if server_root "$name" systemctl is-active --quiet kedgr; then
    server_root "$name" systemctl restart kedgr
    ip="$(server_ip "$name")"
    wait_until 30 "agent on $name after CA installation" \
      server_root "$name" curl -fsS --max-time 5 "http://$ip:7710/healthz" >/dev/null
  fi
}
