# Ops: self-hosted S3, alert receiver and telemetry collector

This example deploys three supporting services as their own
[Kedgr](https://github.com/fredimachado/kedgr) project (`ops`) on a dedicated
server (`ops1`):

- **`s3`** — a self-hosted S3-compatible object store
  (`versity/versitygw:v1.12.0`) serving HTTPS on port `9000` with a named
  volume (`data`) and a read-only certificate mount (`/etc/ops-s3/certs`).
- **`alerts`** — a small Go HTTP alert receiver
  (`ghcr.io/fredimachado/ops-alerts`, source in [`alerts/`](alerts/README.md))
  listening on port `8090`. It holds the newest 100 alerts in memory; a restart
  empties the list.
- **`otel`** — an OpenTelemetry Collector
  (`otel/opentelemetry-collector:0.167.0`) receiving OTLP over HTTP on port
  `4318` and printing detailed telemetry records with the `debug` exporter.

This walkthrough uses
[Kedgr v3.0.0](https://github.com/fredimachado/kedgr/releases/tag/v3.0.0).

```text
ops/
  alerts/               Go alert receiver source, Dockerfile and tests
  compose.dev.yml       run the alert receiver locally with Docker Compose
  .kedgr/
    kedgr.yml           project ops, registry ghcr.io, apps s3, alerts and otel
    kedgr.prod.yml      server ops1, webhook alerts, OTLP export, commented todo peer
    deploy/
      s3.yml            Versity S3 gateway over TLS on ${OPS_ADDRESS}:9000
      alerts.yml        ops-alerts receiver on ${OPS_ADDRESS}:8090
      otel.yml          OTel collector on ${OPS_ADDRESS}:4318 with inline configs.content
```

## Why a separate project and server

Putting these services on their own server (`ops1`) solves three things:

- `peers` monitoring requires a second Kedgr agent on another server.
- Application backups and state snapshots only help during a server rebuild
  when they live on a different host.
- `kedgr migrate` moves single-server environments, so keeping `ops` on `ops1`
  leaves application environments (such as `todo` `stage`) as single-server
  clusters.

## Private addresses and host bind mounts

Each Compose file joins the environment's external network
(`name: ${KEDGR_NETWORK}`) and publishes its port on `${OPS_ADDRESS}` only
(never on all interfaces, which Kedgr refuses). The Kedgr agent runs on the
host, where Docker service names do not resolve, so the agent reaches the S3
server, alert receiver and collector over the server's private address. Because
`/` and `/alerts.json` on the alert receiver are readable without a token,
keeping port `8090` bound to the private address ensures alerts are not exposed
publicly.

`deploy/s3.yml` mounts `/etc/ops-s3/certs:/certs:ro` from the host. A host bind
mount in a Compose app requires an **`admin` token** (see the Kedgr
[user guide](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md#compose-apps)).

## Create the private CA and S3 certificate

The S3 endpoint is reached over HTTPS from other servers
(`https://10.0.0.8:9000`). On your own machine, create a private CA and a
serving certificate with the ops server's private IP as an IP Subject
Alternative Name. Start in the repository root; the subshell returns you there
when certificate creation finishes:

```bash
(
umask 077
mkdir -p ops-ca && chmod 700 ops-ca
cd ops-ca || exit 1
printf '[req]\ndistinguished_name=dn\n[dn]\n' > ca.cnf

# 1. Private CA (keep ca.key on your machine — never copy it to ops1)
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -subj "/CN=ops-CA" -config ca.cnf \
  -addext "subjectKeyIdentifier=hash" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout ca.key -out ca.crt

# 2. Serving key and certificate for 10.0.0.8 (replace with your ops1 IP)
openssl req -new -newkey rsa:2048 -nodes -subj "/CN=ops1" -config ca.cnf \
  -keyout server.key -out server.csr
cat > server.ext <<'EOF'
subjectAltName=IP:10.0.0.8
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
openssl x509 -req -days 365 -in server.csr \
  -CA ca.crt -CAkey ca.key -CAcreateserial \
  -extfile server.ext -out server.crt
)
```

Copy **only** `server.crt` and `server.key` to `/etc/ops-s3/certs` on `ops1`:

```bash
ssh ops@10.0.0.8 'sudo install -d -m 755 /etc/ops-s3/certs'
scp ops-ca/server.crt ops-ca/server.key ops@10.0.0.8:/tmp/
ssh ops@10.0.0.8 '
  sudo install -m 644 -o root -g root /tmp/server.crt /etc/ops-s3/certs/server.crt
  sudo install -m 600 -o root -g root /tmp/server.key /etc/ops-s3/certs/server.key
  rm -f /tmp/server.crt /tmp/server.key
'
```

### Trusting the CA on other servers

On any other server whose Kedgr agent will upload backups to `ops1` (for
example `stage1` for `todo`), install `ca.crt` into the system trust store
**before** running `kedgr setup` there, so the agent starts with the CA already
trusted:

```bash
scp ops-ca/ca.crt ops@10.0.0.7:/tmp/ops-ca.crt
ssh ops@10.0.0.7 '
  sudo install -m 644 /tmp/ops-ca.crt /usr/local/share/ca-certificates/ops-ca.crt
  rm -f /tmp/ops-ca.crt
  sudo update-ca-certificates
'
```

On a server where the agent already runs, restart `kedgr.service`
(`sudo systemctl restart kedgr.service`) after installing the CA.

## Deploy `ops`

**You need** the `kedgr` v3.0.0 CLI on your machine, SSH access to `ops1` as
root or a user with passwordless `sudo`, and a GitHub personal access token
(classic) with the `read:packages` scope to pull
`ghcr.io/fredimachado/ops-alerts`.

Run the commands below from the `ops` directory:

```bash
cd ops
export KEDGR_ENV=prod
```

### Step 1. Configure `ops1` and validate

Edit `.kedgr/kedgr.prod.yml` to replace `10.0.0.8` with `ops1`'s static private
address. Leave the `# peers:` line commented out for now — standalone `ops`
deploys with no peer configured.

Validate the manifest locally:

```bash
kedgr config validate -e prod
```

It prints `manifest valid`.

### Step 2. Set up the agent on `ops1`

Preview setup, then install the agent:

```bash
kedgr setup -e prod --dry-run
kedgr setup -e prod
```

Save the encryption key copy reported under `cli_key`, and confirm the agent
answers:

```bash
kedgr doctor -e prod
```

### Step 3. Generate and store the secrets

`.kedgr/kedgr.yml` has no `secrets:` / `generate:` block on purpose. A value
created with `kedgr secret generate` never leaves the server and cannot be read
back, yet another environment (such as `todo` `stage`) needs the same S3 key
pair (under `S3_ACCESS_KEY` and `S3_SECRET_KEY`), and both projects need the
same `HOOK_TOKEN` inside `ALERT_WEBHOOK_HEADERS`.

Generate the three values on your own machine and keep them in your password
manager so you can reuse them when configuring `todo` `stage`:

```bash
# 20-character alphanumeric S3 access key, 64-hex S3 secret, 32-byte hex hook token
S3_KEY=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20)
S3_SECRET=$(openssl rand -hex 32)
HOOK_TOKEN=$(openssl rand -hex 32)
```

Store each secret in `ops` `prod`. `ALERT_WEBHOOK_HEADERS` uses
`name=value,name=value` syntax and allows percent-encoding inside header
values, so the space after `Bearer` is written `%20`:

```bash
printf '%s\n' "$S3_KEY" | kedgr secret set S3_ROOT_ACCESS_KEY -e prod
printf '%s\n' "$S3_SECRET" | kedgr secret set S3_ROOT_SECRET_KEY -e prod
printf '%s\n' "$HOOK_TOKEN" | kedgr secret set HOOK_TOKEN -e prod
printf '%s\n' "http://10.0.0.8:8090/hook" | kedgr secret set ALERT_WEBHOOK_URL -e prod
printf '%s\n' "Authorization=Bearer%20${HOOK_TOKEN}" | kedgr secret set ALERT_WEBHOOK_HEADERS -e prod
kedgr secret set GHCR_TOKEN -e prod --registry ghcr.io
kedgr secret list -e prod --manifest-dir .kedgr
```

Use the explicit `--manifest-dir .kedgr` to check completeness against the
manifest. A complete set ends with `every secret the manifest needs is stored`.
The listing also shows `name: GHCR_TOKEN` with `registry: ghcr.io`.

### Step 4. Deploy `otel`, `s3` and `alerts`

Running a collector does not turn telemetry export on by itself — only
`telemetry.otlp_endpoint` in an environment's manifest does. The agent queues
operation log records and drops them when the collector does not answer, and
the deploy that first turns telemetry on sends its end record only. Deploy
`otel` first so it is listening before the remaining services deploy:

```bash
kedgr deploy otel -e prod
```

Wait until port `4318` on `10.0.0.8` accepts connections, then deploy `s3`
(requires an `admin` token because of the `/etc/ops-s3/certs` bind mount) and
`alerts`:

```bash
kedgr deploy s3 -e prod
kedgr deploy alerts -e prod
kedgr ps -e prod
```

Because `s3` is marked `stateful: true`, any later change that would recreate
the container requires `--allow-recreate` and an `admin` token.

### Step 5. Verify S3, alerts, telemetry and checks

Check S3 over TLS using the private CA certificate:

```bash
curl --config - -fsS --cacert ../ops-ca/ca.crt \
  --aws-sigv4 "aws:amz:us-east-1:s3" \
  -H 'x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
  https://10.0.0.8:9000/ <<EOF
user = "${S3_KEY}:${S3_SECRET}"
EOF
```

The configuration on stdin keeps the S3 keys off curl's command line. The
generated keys contain only alphanumeric or hex characters.

Verify webhook authentication (`401` without a token, `204` with it), send a
test alert through Kedgr, and read the inbox:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' --data '{"kind":"probe","text":"noauth"}' \
  http://10.0.0.8:8090/hook
curl --config - -s -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' --data '{"kind":"probe","text":"ok"}' \
  http://10.0.0.8:8090/hook <<EOF
header = "Authorization: Bearer ${HOOK_TOKEN}"
EOF

kedgr alerts test -e prod
curl -fsS http://10.0.0.8:8090/alerts.json
curl -fsS http://10.0.0.8:8090/
```

`/alerts.json` and `/` both show the `kind: "test"` entry for `ops`/`prod`.

Confirm the collector received operation log records from the `ops` agent (look
for `kedgr.operation.id`, `kedgr.project`, `kedgr.app` and
`kedgr.operation.kind` in the detailed debug output):

```bash
ssh ops@10.0.0.8 'sudo docker logs "$(sudo docker ps -q --filter label=com.docker.compose.project=ops-prod-otel)"'
```

Confirm standalone `ops` has no peer checks configured or reported:

```bash
kedgr checks -e prod
```

No `peer:` entry appears in the output.

## Watch another environment

Standalone `ops` ships and deploys with its `peers:` entry commented out so the
agent never polls an address that does not exist yet. Once another environment
(such as `todo` `stage`) is set up:

1. Confirm the other environment's agent answers from `ops1` (replace
   `10.0.0.7` with its real private address):

   ```bash
   ssh ops@10.0.0.8 'curl -fsS http://10.0.0.7:7710/healthz'
   ```

2. Uncomment the `peers:` line in `.kedgr/kedgr.prod.yml` and put the real
   private address in it:

   ```yaml
   peers: {todo: "http://10.0.0.7:7710"}
   ```

3. Apply the updated environment settings and verify that a second dry run
   reports no remaining differences:

   ```bash
   kedgr apply -e prod
   kedgr apply -e prod --dry-run
   ```

4. Confirm `peer:todo` reports `ok`:

   ```bash
   kedgr checks -e prod
   ```

Whenever the watched environment moves to a new address (for example after a
server rebuild or `kedgr migrate`), repeat steps 1–4 with the new address
before retiring the old endpoint.
