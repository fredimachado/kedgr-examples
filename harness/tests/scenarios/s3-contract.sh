#!/usr/bin/env bash
set -euo pipefail
export S3_REGION=eu-central-1
s3_start
s3_make_bucket "$S3_ENDPOINT" contract
printf '0123456789abcdefghijklmnopqrstuv' > "$HOME/payload"
curl -fsS --aws-sigv4 aws:amz:eu-central-1:s3 --user "$S3_ACCESS_KEY:$S3_SECRET_KEY" \
  -T "$HOME/payload" "$S3_ENDPOINT/contract/x.bin"
curl -fsS --aws-sigv4 aws:amz:eu-central-1:s3 --user "$S3_ACCESS_KEY:$S3_SECRET_KEY" \
  -X PUT --data-binary second "$S3_ENDPOINT/contract/y.txt"
expect_eq 'exact S3 keys' $'x.bin\ny.txt' "$(s3_keys "$S3_ENDPOINT" contract '')"
expect_eq 'S3 range' 0123456789abcdef "$(s3_get "$S3_ENDPOINT" contract x.bin 0-15)"
s3_get "$S3_ENDPOINT" contract x.bin > "$HOME/get"
cmp "$HOME/payload" "$HOME/get"
# F32: Docker rejects the one-character container name a.
servers_up a1
server_forward a1 9000
# F32: Debian curl 7.88 requires the explicit empty-payload hash on signed GETs.
listing="$(server_ssh a1 "curl -fsS --aws-sigv4 aws:amz:eu-central-1:s3 --user '$S3_ACCESS_KEY:$S3_SECRET_KEY' -H x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 http://127.0.0.1:9000/")"
expect_contains 'signed S3 forward' "$listing" '<Name>contract</Name>'
finish
