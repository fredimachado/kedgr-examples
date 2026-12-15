#!/usr/bin/env bash
# Scenario for T3: two-server thumbs cluster, drain/activate release, and S3 backup/restore.
set -euo pipefail

images_ready thumbs
kedgr_fetch
servers_up web1 web2
s3_start
server_forward web1 9000
server_forward web2 9000
s3_make_bucket "$S3_ENDPOINT" acme-thumbs-backups

ip1=$(server_ip web1) || die "no address for web1"
ip2=$(server_ip web2) || die "no address for web2"
[[ -n "$ip1" && -n "$ip2" ]] || die "empty server IP (web1='$ip1' web2='$ip2')"

_thumbs_single_line() {
  local label="$1" val="$2"
  val="${val%$'\r'}"
  if [[ -z "$val" || "$val" == *$'\n'* ]]; then
    die "expected single non-empty value for $label; got: $val"
  fi
  printf '%s\n' "$val"
}

_thumbs_count_exact() {
  local needle="$1" haystack="$2"
  awk -v target="$needle" 'BEGIN { n = 0 } $0 == target { n++ } END { print n }' <<<"$haystack"
}

_thumbs_assert_volume_locality() {
  local phase="$1" vols1 vols2 cnt1 cnt2
  vols1=$(complete_listing server_root web1 docker volume ls --format '{{.Name}}') \
    || die "$phase: complete_listing docker volume ls on web1 failed"
  vols2=$(complete_listing server_root web2 docker volume ls --format '{{.Name}}') \
    || die "$phase: complete_listing docker volume ls on web2 failed"
  cnt1=$(_thumbs_count_exact "thumbs-prod_files" "$vols1")
  cnt2=$(_thumbs_count_exact "thumbs-prod_files" "$vols2")
  expect_eq "$phase: thumbs-prod_files exists once on web1" "1" "$cnt1"
  expect_eq "$phase: thumbs-prod_files is absent on web2" "0" "$cnt2"
}

_thumbs_check_local_health() {
  local label="$1" srv="$2" cid="$3" st
  [[ -n "$srv" && -n "$cid" ]] || die "$label: missing server or container ID"
  st=$(server_root "$srv" docker inspect --format '{{.State.Running}}:{{.State.Health.Status}}' "$cid") \
    || die "$label: docker inspect failed on $srv for $cid"
  st=$(_thumbs_single_line "$label health" "$st") || die "$label: invalid health value"
  expect_eq "$label ($srv:${cid:0:12})" "true:healthy" "$st"
}

_thumbs_worker_uptime_ok() {
  local srv="$1" cid="$2" info running started_at start_epoch now_epoch elapsed
  info=$(server_root "$srv" docker inspect --format '{{.State.Running}} {{.State.StartedAt}}' "$cid" 2>/dev/null) || return 1
  read -r running started_at <<<"$info"
  [[ "$running" == "true" && -n "$started_at" ]] || return 1
  start_epoch=$(date -u -d "$started_at" +%s 2>/dev/null) || return 1
  now_epoch=$(date -u +%s)
  elapsed=$((now_epoch - start_epoch))
  (( elapsed >= 15 ))
}

_thumbs_png_dims() {
  local file="$1" hex magic w_hex h_hex w h
  hex=$(od -An -tx1 -N24 "$file" | tr -d ' \n') || return 1
  [[ "${#hex}" -eq 48 ]] || return 1
  magic="${hex:0:16}"
  [[ "$magic" == "89504e470d0a1a0a" ]] || return 1
  w_hex="${hex:32:8}"
  h_hex="${hex:40:8}"
  w=$((16#$w_hex))
  h=$((16#$h_hex))
  printf '%d %d\n' "$w" "$h"
}

# T-a: Validate the repository's prod manifest directly (no warning).
val_out=$(k_local /src/thumbs/.kedgr prod config validate 2>&1) || die "T-a: config validate failed: $val_out"
expect_contains "T-a: repository manifest prints manifest valid" "$val_out" "manifest valid"
expect_not_contains "T-a: repository manifest has no warning" "$val_out" "warning:"

# Step 2: Stage the deployable prod manifest and a second ingress+manager variant (T-h).
DIR="$HOME/staged/thumbs"
# shellcheck disable=SC2154 # REG is defined by harness/images.sh sourced by inner.sh
stage_manifest /src/thumbs/.kedgr "$DIR" prod \
  "1|ssh: ops@10.0.0.5|ssh: ops@$ip1" \
  "1|address: 10.0.0.5|address: $ip1" \
  "1|ssh: ops@10.0.0.6|ssh: ops@$ip2" \
  "1|address: 10.0.0.6|address: $ip2" \
  "1|image: ghcr.io/fredimachado/thumbs|image: $REG/fredimachado/thumbs" \
  "1|https://s3.example.com|$S3_ENDPOINT"

DIR_INGRESS="$HOME/staged/thumbs-ingress"
stage_manifest /src/thumbs/.kedgr "$DIR_INGRESS" prod \
  "1|ssh: ops@10.0.0.5|ssh: ops@$ip1" \
  "1|address: 10.0.0.5|address: $ip1" \
  "1|ssh: ops@10.0.0.6|ssh: ops@$ip2" \
  "1|address: 10.0.0.6|address: $ip2" \
  "1|image: ghcr.io/fredimachado/thumbs|image: $REG/fredimachado/thumbs" \
  "1|https://s3.example.com|$S3_ENDPOINT" \
  "1|    # manager: true|    manager: true" \
  "1|        # hostnames: [thumbs.example.com]|        hostnames: [thumbs.example.com]" \
  "1|# ingress:|ingress:" \
  "1|#   cloudflare:|  cloudflare:" \
  "1|#     account_id: <your Cloudflare account id>|    account_id: <your Cloudflare account id>" \
  "1|#     api_token_secret: CLOUDFLARE_API_TOKEN|    api_token_secret: CLOUDFLARE_API_TOKEN" \
  "1|#     image: cloudflare/cloudflared:2024.12.2|    image: cloudflare/cloudflared:2024.12.2" \
  "1|#     tunnel: thumbs-prod|    tunnel: thumbs-prod" \
  "1|#     placement:|    placement:" \
  "1|#       every_server: true|      every_server: true"

ingress_cfg=$(k_local "$DIR_INGRESS" prod config show --json) || die "T-h: config show on ingress variant failed"
if jq -e '
  .servers.web2.manager == true and
  .apps.media.roles.web.hostnames == ["thumbs.example.com"] and
  .ingress.cloudflare.placement.every_server == true
' <<<"$ingress_cfg" >/dev/null; then
  expect_code "T-h: staged ingress+manager variant validates and activates all fields" 0 0 ""
else
  expect_code "T-h: staged ingress+manager variant validates and activates all fields" 0 1 "$ingress_cfg"
fi

# Step 3: Set up both servers and confirm both are ready and active.
cluster_setup thumbs prod "$DIR" web1 web2

srv_list=$(k_env thumbs prod server list --json) || die "server list failed after setup"
if jq -e '
  length == 2 and
  ([.[] | select(.name == "web1" and .state == "ready" and .availability == "active" and .labels.tier == "worker")] | length == 1) and
  ([.[] | select(.name == "web2" and .state == "ready" and .availability == "active" and .labels.tier == "worker")] | length == 1)
' <<<"$srv_list" >/dev/null; then
  expect_code "step 3: web1 and web2 are ready, active, and labelled tier=worker" 0 0 ""
else
  expect_code "step 3: web1 and web2 are ready, active, and labelled tier=worker" 0 1 "$srv_list"
fi

# Step 4: Store secrets, check F25 binding, deploy redis and media v1.
printf '%s\n' not-a-real-token | secret_put thumbs prod "$DIR" GHCR_TOKEN --registry ghcr.io
printf '%s\n' "$S3_ACCESS_KEY" | secret_put thumbs prod "$DIR" S3_ACCESS_KEY
printf '%s\n' "$S3_SECRET_KEY" | secret_put thumbs prod "$DIR" S3_SECRET_KEY
k_man thumbs prod "$DIR" secret generate
secret_binding_check thumbs prod "$DIR" GHCR_TOKEN ghcr.io
expect_code "step 4: secrets stored and GHCR_TOKEN bound to ghcr.io" 0 0 ""

redis_dep=$(deploy_compose thumbs prod "$DIR" redis) || die "deploy redis failed"
expect_eq "step 4: deploy redis succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$redis_dep")"

media_v1=$(deploy_image thumbs prod "$DIR" media v1) || die "deploy media v1 failed"
expect_eq "step 4: deploy media v1 succeeded" "succeeded" "$(jq -r '.state // empty' <<<"$media_v1")"

_thumbs_assert_constraint() {
  local svc="$1" want="$2" constraints
  constraints=$(server_root web1 docker service inspect --format '{{json .Spec.TaskTemplate.Placement.Constraints}}' "$svc") \
    || die "T-b: constraint inspection failed for $svc"
  [[ -n "$constraints" ]] || die "T-b: empty constraint inspection for $svc"
  jq -e 'type == "array" and length > 0' <<<"$constraints" >/dev/null \
    || die "T-b: no placement constraints for $svc: $constraints"
  expect_eq "T-b: $svc requires $want" "true" \
    "$(jq --arg want "$want" 'index($want) != null' <<<"$constraints")"
}

# Step 5: T-b placement, replica counts by role/server, local health, worker uptime, volume locality.
_thumbs_assert_constraint thumbs-prod-media-worker node.labels.tier==worker
_thumbs_assert_constraint thumbs-prod-media-files node.labels.kedgr.server==web1
ps_v1=$(k_env thumbs prod ps --json) || die "ps --json failed after v1 deploy"

expect_eq "T-b: web has 2 running replicas on web1" "2" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running" and .server == "web1")] | length' <<<"$ps_v1")"
expect_eq "T-b: web has 2 running replicas on web2" "2" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running" and .server == "web2")] | length' <<<"$ps_v1")"
expect_eq "T-b: worker has 2 running replicas across cluster" "2" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "worker") | .replicas[] | select(.state == "running" and (.server == "web1" or .server == "web2"))] | length' <<<"$ps_v1")"
expect_eq "T-b: files has 1 running replica on web1" "1" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "files") | .replicas[] | select(.state == "running" and .server == "web1")] | length' <<<"$ps_v1")"
expect_eq "T-b: files has 0 running replicas on web2" "0" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "files") | .replicas[] | select(.state == "running" and .server == "web2")] | length' <<<"$ps_v1")"
expect_eq "T-b: redis has 1 running replica on web1" "1" \
  "$(jq '[.[] | select(.app_key == "redis") | .roles[].replicas[] | select(.state == "running" and .server == "web1")] | length' <<<"$ps_v1")"

checked_web_v1=0
while IFS=$'\t' read -r srv cid; do
  [[ -n "$srv" ]] || continue
  _thumbs_check_local_health "T-b: web local health" "$srv" "$cid"
  checked_web_v1=$((checked_web_v1 + 1))
done < <(jq -r '.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running") | "\(.server)\t\(.container_id)"' <<<"$ps_v1")
expect_eq "T-b: checked local health of all 4 web replicas" "4" "$checked_web_v1"

files_cid=$(jq -r '.[] | select(.app_key == "media") | .roles[] | select(.name == "files") | .replicas[] | select(.state == "running") | .container_id' <<<"$ps_v1")
files_cid=$(_thumbs_single_line "files container ID" "$files_cid") || die "invalid files container ID"
_thumbs_check_local_health "T-b: files local health" web1 "$files_cid"

redis_cid=$(jq -r '.[] | select(.app_key == "redis") | .roles[].replicas[] | select(.state == "running") | .container_id' <<<"$ps_v1")
redis_cid=$(_thumbs_single_line "redis container ID" "$redis_cid") || die "invalid redis container ID"
_thumbs_check_local_health "T-b: redis local health" web1 "$redis_cid"

checked_worker_v1=0
while IFS=$'\t' read -r srv cid; do
  [[ -n "$srv" ]] || continue
  wait_until 30 "worker $srv:${cid:0:12} uptime >= 15s" _thumbs_worker_uptime_ok "$srv" "$cid"
  expect_code "T-b: worker uptime >= 15s ($srv:${cid:0:12})" 0 0 ""
  checked_worker_v1=$((checked_worker_v1 + 1))
done < <(jq -r '.[] | select(.app_key == "media") | .roles[] | select(.name == "worker") | .replicas[] | select(.state == "running") | "\(.server)\t\(.container_id)"' <<<"$ps_v1")
expect_eq "T-b: checked uptime of both worker replicas" "2" "$checked_worker_v1"

_thumbs_assert_volume_locality "T-b"

# Step 6: T-c upload sample PNG through peek_start, wait for worker, verify thumbnail dimensions and sha256.
peek=$(peek_start web1 thumbs-prod media-web:8080) || die "peek_start failed"
_thumbs_cleanup() {
  if [[ -n "${peek:-}" ]]; then
    peek_stop web1 "$peek"
    peek=""
  fi
  server_ssh web1 "rm -f /home/ops/thumbs-sample.png" >/dev/null 2>&1 || true
}
trap _thumbs_cleanup EXIT

v1_health=$(server_ssh web1 "curl -fsS http://127.0.0.1:8080/health") || die "GET /health v1 failed"
expect_eq "step 6: v1 /health reports version v1" "v1" "$(jq -r '.version // empty' <<<"$v1_health")"

sample_file=/src/harness/scenarios/thumbs-sample.png
[[ -f "$sample_file" ]] || die "missing sample image: $sample_file"
sample_sha=$(sha256sum "$sample_file" | awk '{print $1}') || die "failed to hash sample image"
[[ "$sample_sha" =~ ^[0-9a-f]{64}$ ]] || die "invalid sample sha256: $sample_sha"
read -r sample_w sample_h < <(_thumbs_png_dims "$sample_file") || die "failed to parse sample PNG dimensions"
sample_long=$(( sample_w > sample_h ? sample_w : sample_h ))
expect_code "T-c: sample PNG long edge >= 512 (${sample_w}x${sample_h})" 1 "$(( sample_long >= 512 ? 1 : 0 ))" ""

scp "$sample_file" "web1:/home/ops/thumbs-sample.png" >/dev/null
post_out=$(server_ssh web1 \
  "curl -sS -w '\n%{http_code}' -X POST -H 'Content-Type: image/png' --data-binary @/home/ops/thumbs-sample.png http://127.0.0.1:8080/images") \
  || die "POST /images failed"
post_code=$(tail -n 1 <<<"$post_out")
post_body=$(sed '$d' <<<"$post_out")
expect_eq "T-c: POST /images returns 202" "202" "$post_code"
upload_id=$(jq -r '.id // empty' <<<"$post_body") || die "failed to parse upload id: $post_body"
if [[ "$upload_id" =~ ^[0-9a-f]{32}$ ]]; then
  expect_code "T-c: POST /images returned a valid 32-hex id" 0 0 ""
else
  expect_code "T-c: POST /images returned a valid 32-hex id" 0 1 "$post_body"
  die "invalid upload_id: $upload_id"
fi
expect_eq "T-c: initial job state is queued" "queued" "$(jq -r '.state // empty' <<<"$post_body")"

_thumbs_job_done() {
  local st
  st=$(server_ssh web1 "curl -fsS http://127.0.0.1:8080/images/$upload_id" 2>/dev/null || true)
  jq -e '.state == "done" and ((.worker // "") != "")' <<<"$st" >/dev/null 2>&1
}
wait_until 60 "thumbnail job $upload_id done" _thumbs_job_done

job_status=$(server_ssh web1 "curl -fsS http://127.0.0.1:8080/images/$upload_id") || die "GET /images/$upload_id failed"
job_worker=$(jq -r '.worker // empty' <<<"$job_status")
expect_eq "T-c: job reached done" "done" "$(jq -r '.state // empty' <<<"$job_status")"
expect_code "T-c: job status names a worker replica" 1 "$([[ -n "$job_worker" ]] && echo 1 || echo 0)" "$job_status"

thumb_before="$HOME/thumb-before.png"
server_ssh web1 "curl -fsS http://127.0.0.1:8080/images/$upload_id/thumb" > "$thumb_before" \
  || die "GET /images/$upload_id/thumb failed"
thumb_sha_before=$(sha256sum "$thumb_before" | awk '{print $1}') || die "failed to hash thumbnail"
[[ "$thumb_sha_before" =~ ^[0-9a-f]{64}$ ]] || die "invalid thumb sha256: $thumb_sha_before"

read -r thumb_w thumb_h < <(_thumbs_png_dims "$thumb_before") || die "failed to decode PNG header bytes 16..23"
thumb_long=$(( thumb_w > thumb_h ? thumb_w : thumb_h ))
expect_eq "T-c: thumbnail PNG long edge equals 256 (${thumb_w}x${thumb_h})" "256" "$thumb_long"

# Step 7: T-d update order per Swarm service.
_thumbs_assert_order() {
  local svc="$1" want="$2" got
  got=$(server_ssh web1 "docker service inspect --format '{{.Spec.UpdateConfig.Order}}' '$svc'") \
    || die "docker service inspect failed for $svc"
  got=$(_thumbs_single_line "$svc update order" "$got") || die "invalid update order for $svc"
  expect_eq "T-d: $svc update order is $want" "$want" "$got"
}
_thumbs_assert_order thumbs-prod-media-files stop-first
_thumbs_assert_order thumbs-prod-media-web start-first
_thumbs_assert_order thumbs-prod-media-web-2 start-first
_thumbs_assert_order thumbs-prod-media-worker start-first

# Step 8: T-e drain refusal on web1, drain success on web2.
drain1_rc=0
drain1_out=""
if drain1_out=$(k_man thumbs prod "$DIR" server drain web1 2>&1); then
  drain1_rc=0
else
  drain1_rc=$?
fi
expect_code "T-e: drain web1 exits 1" 1 "$drain1_rc" "$drain1_out"
expect_contains "T-e: drain web1 prints agent server refusal" "$drain1_out" "web1 is the agent's server"

drain2_rc=0
drain2_out=""
if drain2_out=$(k_man thumbs prod "$DIR" server drain web2 2>&1); then
  drain2_rc=0
else
  drain2_rc=$?
fi
expect_code "T-e: drain web2 exits 0" 0 "$drain2_rc" "$drain2_out"
expect_contains "T-e: drain web2 prints moved-tasks-ready text" "$drain2_out" \
  "drained web2; every moved task is ready elsewhere"

ps_drained=$(complete_listing k_env thumbs prod ps --json) || die "complete ps --json after drain failed"
expect_eq "T-e: no running replica remains on web2 after drain" "0" \
  "$(jq '[.[].roles[].replicas[] | select(.state == "running" and .server == "web2")] | length' <<<"$ps_drained")"
for role in web worker files; do
  want=2
  [[ "$role" != files ]] || want=1
  expect_eq "T-e: $role has $want running replicas on web1 after drain" "$want" \
    "$(jq --arg role "$role" '[.[] | select(.app_key == "media") | .roles[] | select(.name == $role) | .replicas[] | select(.state == "running" and .server == "web1")] | length' <<<"$ps_drained")"
done
expect_eq "T-e: redis has 1 running replica on web1 after drain" "1" \
  "$(jq '[.[] | select(.app_key == "redis") | .roles[].replicas[] | select(.state == "running" and .server == "web1")] | length' <<<"$ps_drained")"

srv_drained=$(k_env thumbs prod server list --json) || die "server list after drain failed"
expect_eq "T-e: server list reports web2 availability drain" "drain" \
  "$(jq -r '.[] | select(.name == "web2") | .availability // empty' <<<"$srv_drained")"

# Step 9: Deploy media v2 while web2 is drained; capture pinned v2 release from history.
media_v2=$(deploy_image thumbs prod "$DIR" media v2) || die "deploy media v2 while drained failed"
expect_eq "T-e: deploy media v2 succeeded while web2 drained" "succeeded" "$(jq -r '.state // empty' <<<"$media_v2")"

v2_health=$(server_ssh web1 "curl -fsS http://127.0.0.1:8080/health") || die "GET /health v2 failed"
expect_eq "T-e: web1 /health reports version v2" "v2" "$(jq -r '.version // empty' <<<"$v2_health")"

hist_json=$(k_env thumbs prod history media --json) || die "history media failed"
v2_row=$(jq -c '[.[] | select(.id != null)][0] // empty' <<<"$hist_json") || die "failed to parse history media"
[[ -n "$v2_row" ]] || die "no release row with id in history: $hist_json"
expect_eq "T-e: newest release row tag is v2" "v2" "$(jq -r '.tag // empty' <<<"$v2_row")"
v2_ref=$(jq -r '.digest // empty' <<<"$v2_row")
[[ -n "$v2_ref" ]] || die "empty .digest on v2 release row: $v2_row"
v2_pin=$(pinned_digest "$v2_ref" "$REG/fredimachado/thumbs") || die "invalid pinned v2 reference: $v2_ref"
expect_code "T-e: v2 pinned digest belongs to staged thumbs repository ($v2_pin)" 0 0 ""

# Step 10: Activate web2; wait for 2 running healthy web replicas per server; compare full .image to v2_ref.
act_rc=0
act_out=""
if act_out=$(k_man thumbs prod "$DIR" server activate web2 2>&1); then
  act_rc=0
else
  act_rc=$?
fi
expect_code "T-e: activate web2 exits 0" 0 "$act_rc" "$act_out"
expect_contains "T-e: activate web2 prints activated web2" "$act_out" "activated web2"

_thumbs_web_restored() {
  local p
  p=$(k_env thumbs prod ps --json 2>/dev/null) || return 1
  jq -e '
    [.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running" and .health == "healthy")] as $w |
    ([$w[] | select(.server == "web1")] | length == 2) and
    ([$w[] | select(.server == "web2")] | length == 2)
  ' <<<"$p" >/dev/null 2>&1
}
wait_until 60 "2 healthy web replicas on web1 and 2 on web2 after activate" _thumbs_web_restored

ps_after=$(k_env thumbs prod ps --json) || die "ps --json after activate failed"
expect_eq "T-e: web has 2 running replicas on web1 after activate" "2" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running" and .server == "web1")] | length' <<<"$ps_after")"
expect_eq "T-e: web has 2 running replicas on web2 after activate" "2" \
  "$(jq '[.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running" and .server == "web2")] | length' <<<"$ps_after")"

checked_imgs=0
while IFS=$'\t' read -r role srv cid img; do
  [[ -n "$role" ]] || continue
  expect_eq "T-e: $role replica ($srv:${cid:0:12}) runs pinned v2 ref" "$v2_ref" "$img"
  checked_imgs=$((checked_imgs + 1))
done < <(jq -r '.[] | select(.app_key == "media") | .roles[] | .name as $r | .replicas[] | select(.state == "running") | "\($r)\t\(.server)\t\(.container_id)\t\(.image)"' <<<"$ps_after")
expect_eq "T-e: verified full image reference on all 7 running media replicas" "7" "$checked_imgs"

checked_web_v2=0
while IFS=$'\t' read -r srv cid; do
  [[ -n "$srv" ]] || continue
  _thumbs_check_local_health "T-e: post-activate web local health" "$srv" "$cid"
  checked_web_v2=$((checked_web_v2 + 1))
done < <(jq -r '.[] | select(.app_key == "media") | .roles[] | select(.name == "web") | .replicas[] | select(.state == "running") | "\(.server)\t\(.container_id)"' <<<"$ps_after")
expect_eq "T-e: checked local health on all 4 post-activate web replicas" "4" "$checked_web_v2"

files_cid_v2=$(jq -r '.[] | select(.app_key == "media") | .roles[] | select(.name == "files") | .replicas[] | select(.state == "running") | .container_id' <<<"$ps_after")
files_cid_v2=$(_thumbs_single_line "post-activate files container ID" "$files_cid_v2")
_thumbs_check_local_health "T-e: post-activate files local health" web1 "$files_cid_v2"

_thumbs_assert_volume_locality "T-e"

# Step 11: T-f thumbnail is byte-identical after drain and v2 deploy, then stop peek forward.
thumb_after="$HOME/thumb-after.png"
server_ssh web1 "curl -fsS http://127.0.0.1:8080/images/$upload_id/thumb" > "$thumb_after" \
  || die "GET /images/$upload_id/thumb after v2 deploy failed"
thumb_sha_after=$(sha256sum "$thumb_after" | awk '{print $1}') || die "failed to hash post-v2 thumbnail"
expect_eq "T-f: thumbnail sha256 identical before and after drain + v2 deploy" "$thumb_sha_before" "$thumb_sha_after"

peek_stop web1 "$peek"
peek=""

# Step 12: T-g backup, sidecar check, restore to new volume, and refused overwrite of live volume.
keys_before=$(s3_keys "$S3_ENDPOINT" acme-thumbs-backups "") || die "s3_keys before backup failed"

backup_run=$(k_env thumbs prod backup run files --json) || die "backup run files failed"
expect_eq "T-g: backup run files status is succeeded" "succeeded" "$(jq -r '.status // empty' <<<"$backup_run")"
archive_key=$(jq -r '.key // empty' <<<"$backup_run")
[[ -n "$archive_key" ]] || die "empty .key in backup run JSON: $backup_run"

keys_after=$(s3_keys "$S3_ENDPOINT" acme-thumbs-backups "") || die "s3_keys after backup failed"
sidecar_key=$(backup_added "$keys_before" "$keys_after" "$archive_key") || die "backup_added failed"
expect_code "T-g: backup added exactly archive and sidecar ($sidecar_key)" 0 0 ""

sidecar_json=$(s3_get "$S3_ENDPOINT" acme-thumbs-backups "$sidecar_key") || die "s3_get sidecar failed"
sidecar_check backup "$backup_run" "$sidecar_json" thumbs prod || die "sidecar_check failed"
expect_code "T-g: sidecar matches backup run, project, and environment" 0 0 ""

restore_out=$(k_env thumbs prod restore "$archive_key" --into thumbs-restore 2>&1) \
  || die "restore into thumbs-restore failed: $restore_out"
expect_code "T-g: kedgr restore into thumbs-restore succeeded" 0 0 ""

restore_mp=$(server_root web1 docker volume inspect --format '{{.Mountpoint}}' thumbs-restore) \
  || die "inspect thumbs-restore mountpoint failed"
restore_mp=$(_thumbs_single_line "thumbs-restore mountpoint" "$restore_mp") || die "invalid restore mountpoint"
restored_sha=$(server_root web1 sha256sum "$restore_mp/${upload_id}.original" | awk '{print $1}') \
  || die "sha256sum of restored original failed"
expect_eq "T-g: restored original matches uploaded sha256" "$sample_sha" "$restored_sha"

vol_created_before=$(server_root web1 docker volume inspect --format '{{.CreatedAt}}' thumbs-prod_files) \
  || die "inspect thumbs-prod_files CreatedAt before refused restore failed"
vol_created_before=$(_thumbs_single_line "thumbs-prod_files CreatedAt before" "$vol_created_before") || die "invalid CreatedAt before refused restore"

live_rc=0
live_out=""
if live_out=$(k_env thumbs prod restore "$archive_key" --into thumbs-prod_files 2>&1); then
  live_rc=0
else
  live_rc=$?
fi
expect_code "restore refusal: overwrite of live thumbs-prod_files exits non-zero" 1 "$(( live_rc != 0 ? 1 : 0 ))" "$live_out"
expect_contains "restore refusal: error names existing volume" "$live_out" \
  "target volume already exists; choose an unused name"

vol_created_after=$(server_root web1 docker volume inspect --format '{{.CreatedAt}}' thumbs-prod_files) \
  || die "inspect thumbs-prod_files CreatedAt after refused restore failed"
vol_created_after=$(_thumbs_single_line "thumbs-prod_files CreatedAt after" "$vol_created_after") || die "invalid CreatedAt after refused restore"
expect_eq "restore refusal: thumbs-prod_files CreatedAt unchanged" "$vol_created_before" "$vol_created_after"

_thumbs_cleanup
trap - EXIT
finish
