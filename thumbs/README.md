# The thumbs cluster

A small thumbnail service deployed across a two-server
[Kedgr](https://github.com/fredimachado/kedgr) cluster. It shows a multi-role
image app (`web`, `worker`, `files`), node labels and placement, a rolling
release while one server is drained, volume backups to S3-compatible storage,
and an optional Cloudflare Tunnel ingress across every server.

This walkthrough uses [Kedgr v3.0.0](https://github.com/fredimachado/kedgr/releases/tag/v3.0.0).

```text
thumbs/
  app/                Go module: web, worker, files, healthcheck, tests, Dockerfile
  .kedgr/             Kedgr base manifest, prod overlay, and deploy/redis.yml
  compose.dev.yml     run everything on your machine with Docker Compose
```

## What runs where

One image (`ghcr.io/fredimachado/thumbs`) holds one binary (`/app/bin/thumbs`)
with linked commands for each role (`worker`, `files`, `healthcheck`).

| Kedgr app / role | Kind | Placement in `prod` | What it does |
| --- | --- | --- | --- |
| `media` / `web` | `image` | `every_server: true`, `per_server: 2` (2 on `web1`, 2 on `web2`) | Accepts PNG/JPEG uploads (up to 10 MiB), writes originals to `files`, queues jobs in Redis, and serves status and thumbnails on port 8080 (`media-web:8080`). |
| `media` / `worker` | `image` | `replicas: 2`, `labels: {tier: worker}` | Pops jobs from Redis, scales images to a 256-pixel long edge, and writes PNG thumbnails to `files`. Health uses `uptime: 15s`. |
| `media` / `files` | `image` | `server: web1`, volume `files:/data` | Stores `<id>.original` and `<id>.thumb` on the named Docker volume `thumbs-prod_files` and serves `/objects/{id}/{kind}` on `media-files:8080`. |
| `redis` | `compose` | `server: web1` | Redis 7 (`redis:7.4-alpine`, no persistence), reachable as `thumbs-redis:6379`. Holds the job queue and job status entries. |

Why the servers look like this:

- **`web1` holds the agent and the stateful roles.** `files` and `redis` hold
  state, so each names its server (`server: web1`), which is also the agent's
  server (`agent: true`). That leaves `web2` stateless and free to drain.
- **Both servers carry `tier: worker`.** `kedgr server drain` refuses any role
  whose placement has no other ready, active server. If only `web2` had
  `tier: worker`, draining `web2` would fail with:

  ```text
  app thumbs/prod/media role worker: no other ready, active server matches its placement
  ```

  Putting `tier: worker` on both servers lets workers move onto `web1` during a
  drain. Adding a third server without `tier: worker` keeps workers off it.
- **`deploy.order` is left unset on `media`.** `deploy.order` is app-level, not
  per-role. With it unset, Kedgr sets `stop-first` on `files` (so two versions
  never write the `files` volume at once) and `start-first` on `web` and
  `worker`.
- **`manager: true` stays commented on `web2`.** Two Swarm managers tolerate
  zero manager failures and have no quorum advantage over one. Add a third
  server before uncommenting `manager: true`.
- **Graceful worker shutdown.** On `SIGTERM`, a worker stops taking new jobs
  and finishes the job in hand within `deploy.drain_timeout` (30s). A worker
  that is killed mid-job loses at most that job, whose status stays `queued`.

### HTTP endpoints (`web`)

| Request | Response |
| --- | --- |
| `POST /images` | `202` with `{"id":"<32 hex>","state":"queued"}` (body PNG or JPEG, max 10 MiB). Stores the original in `files` before enqueueing. |
| `GET /images/{id}` | `200` with status (`queued`, `done` with `worker`, `width`, `height`, or `failed` with a fixed error), or `404`. |
| `GET /images/{id}/thumb` | `200 image/png` once `done`, or `404`. |
| `GET /health` | `200 {"status":"ok","replica":"<hostname>","version":"<v>"}`, or `503` if Redis or `files` fails. |

## Run it on your machine

You need Docker with Compose, curl, and jq. From the repository root:

```bash
docker compose -f thumbs/compose.dev.yml up --build
```

This builds `thumbs/app` and starts `redis`, `files`, `worker`, and `web` on
<http://localhost:8080>. Upload a PNG, poll its status, and download the
thumbnail:

```bash
curl -s http://localhost:8080/health
id=$(curl -fsS -X POST -H 'Content-Type: image/png' \
  --data-binary @harness/scenarios/thumbs-sample.png \
  http://localhost:8080/images | jq -r '.id')
(
  deadline=$((SECONDS + 60))
  while true; do
    status=$(curl -fsS "http://localhost:8080/images/$id") || exit 1
    state=$(jq -er '.state' <<<"$status") || exit 1
    case "$state" in
      done) break ;;
      failed) printf '%s\n' "$status" >&2; exit 1 ;;
    esac
    if (( SECONDS >= deadline )); then
      echo "thumbnail job timed out" >&2
      exit 1
    fi
    sleep 1
  done
  curl -fsS "http://localhost:8080/images/$id/thumb" -o /tmp/thumb.png
)
```

Stop the stack and remove its volume with
`docker compose -f thumbs/compose.dev.yml down -v`.

Run the Go tests from `thumbs/app`:

```bash
go test -race ./...  # unit tests, no Redis needed

# Also run the end-to-end worker test against its own disposable Redis.
(
  set -e
  redis=$(docker run -d --rm -p 127.0.0.1::6379 redis:7.4-alpine)
  trap 'docker rm -f "$redis" >/dev/null' EXIT
  addr=$(docker port "$redis" 6379/tcp) || exit 1
  [[ -n "$addr" ]] || exit 1
  TEST_REDIS_ADDR="$addr" go test -race ./...
)
```

## Set up two servers

You need two Linux servers (`web1` and `web2`) with systemd, fixed private
addresses (this example uses placeholders `10.0.0.5` and `10.0.0.6`), SSH key
login and passwordless `sudo` for the SSH user, and the `kedgr` v3.0.0 CLI on
your machine. Before setup, connect once with `ssh` to each server to check
and accept its host key.

`kedgr setup` does not touch the firewall. See
[`cluster-firewall.md`](../cluster-firewall.md) for the required Swarm and
Kedgr ports and for setting `kedgr_address` when the Kedgr API runs over a
tailnet (this example leaves `kedgr_address` out so the overlay stays small).

1. **Edit the placeholders in `thumbs/.kedgr/kedgr.prod.yml`.** Replace the
   `ssh:` and `address:` values on `web1` and `web2`, and replace
   `destinations.offsite.endpoint`, `region`, and `bucket` with your
   S3-compatible storage.

2. **Check the manifests locally**, with no server needed:

   ```bash
   cd thumbs
   kedgr config validate -e prod
   ```

   It prints `manifest valid` with no warnings.

3. **Set up `web1` (the agent server) first, then join `web2`:**

   ```bash
   kedgr setup -e prod --server web1
   kedgr setup -e prod --server web2
   kedgr server list -e prod
   ```

   `kedgr server list -e prod` shows both `web1` and `web2` as `ready` and
   `active`, each carrying `tier=worker`. Save the environment key copy under
   `~/.kedgr/keys` as setup instructs.

4. **Store secrets.** Create a classic GitHub personal access token with
   `read:packages` scope for `GHCR_TOKEN`, plus your S3 credentials. Set them
   and generate `REDIS_PASSWORD`:

   ```bash
   kedgr secret set GHCR_TOKEN -e prod --registry ghcr.io
   kedgr secret set S3_ACCESS_KEY -e prod
   kedgr secret set S3_SECRET_KEY -e prod
   kedgr secret generate -e prod
   kedgr secret list -e prod
   ```

## Deploy

Pick two published image versions from the
[releases](https://github.com/fredimachado/kedgr-examples/releases) page.
A GitHub release named `thumbs-v1.0.N` publishes image tag `v1.0.N`.
Use the image tags for `--version`. Set the first version for the initial
deploy and a newer one for the drain walkthrough:

```bash
read -r -p 'Initial published image version (v1.0.N): ' first_version
read -r -p 'Newer published image version (v1.0.N): ' next_version
```

Deploy Redis first, then `media`:

```bash
kedgr deploy redis -e prod
kedgr deploy media -e prod --version "$first_version"
kedgr ps -e prod --json
```

`kedgr ps -e prod --json` reports placement for each replica:

- `web`: 4 healthy replicas (2 on `web1`, 2 on `web2`)
- `worker`: 2 running replicas
- `files`: 1 healthy replica on `web1`
- `redis`: 1 healthy replica on `web1`

Kedgr checks the worker's 15s uptime during deployment. The worker has no
Docker health check, so its reported `health` is `none`.

To send a test upload before enabling public ingress, open a temporary SSH
tunnel with `alpine/socat` on `web1`:

```bash
ssh -L 8080:127.0.0.1:8080 ops@10.0.0.5
# on web1:
sudo docker run -d --name thumbs-peek --network thumbs-prod -p 127.0.0.1:8080:8080 \
  alpine/socat TCP-LISTEN:8080,fork,reuseaddr TCP:media-web:8080
# on your machine, POST a PNG to http://localhost:8080/images and read back
# /images/<id> and /images/<id>/thumb; when done, on web1:
sudo docker rm -f thumbs-peek
exit
```

The next commands run in your original local `thumbs` shell.

## Drain and activate during a release

Draining `web1` is refused because it runs the agent (and holds pinned data):

```bash
kedgr server drain web1 -e prod
# exits 1: web1 is the agent's server
```

To maintain `web2` and ship a new release while it is drained:

```bash
kedgr server drain web2 -e prod
# drained web2; every moved task is ready elsewhere

kedgr deploy media -e prod --version "$next_version"
kedgr server activate web2 -e prod
# activated web2
```

Because `web` uses `every_server: true` (`per_server: 2`), Swarm automatically
starts two `web` replicas running the new release on `web2` as soon as it is
activated, with no second deploy needed. Replicated `worker` tasks stay on
`web1` until the next deploy or rebalance. Previously uploaded thumbnails stay
on `web1` and continue to serve byte-identically.

## Back up and restore

Run a manual backup of the `files` volume and list stored archives:

```bash
kedgr backup run files -e prod
kedgr backup list --backup files -e prod
```

Each backup writes an archive (`.tar.gz`) and a matching `.json` description
file to S3. Restore an archive into a **new** volume on `web1` using the
archive key from `backup run` or `backup list`:

```bash
kedgr restore <archive-key> -e prod --into thumbs-restore
```

Kedgr never overwrites an existing volume: restoring directly into the live
`thumbs-prod_files` volume is refused with
`target volume already exists; choose an unused name`, leaving the live volume
untouched.

## Turn on the Cloudflare ingress

To publish `web` on a public hostname through a Cloudflare Tunnel:

1. In `thumbs/.kedgr/kedgr.prod.yml`, uncomment `hostnames: [thumbs.example.com]`
   under `apps.media.roles.web` and replace it with your hostname.
2. Uncomment the `ingress:` block at the bottom of `thumbs/.kedgr/kedgr.prod.yml`,
   fill in your Cloudflare `account_id`, and pin the `cloudflare/cloudflared`
   image tag you want to run. `placement.every_server: true` runs a tunnel
   connector on both `web1` and `web2`.
3. Validate, store the Cloudflare API token, and apply:

   ```bash
   kedgr config validate -e prod
   kedgr secret set CLOUDFLARE_API_TOKEN -e prod
   kedgr ingress apply -e prod
   kedgr ingress status -e prod
   ```

   `ingress apply` creates or repairs the tunnel, deploys connectors, and publishes routes and DNS records.
   `ingress status` reports Cloudflare tunnel health, connectors, hostname targets, and DNS records.

## What was verified and what was not

Verified automatically by `harness/scenarios/thumbs.sh` against real Kedgr
v3.0.0 on two fixture servers (`web1`, `web2`) and a fixture S3 server, both
online and offline from a saved bundle:

- Base and prod manifest validation (`manifest valid`, no warnings) and a
  staged variant with `manager: true`, `hostnames`, and `ingress.cloudflare`
  uncommented.
- Two-server `kedgr setup`, secret generation and `GHCR_TOKEN` registry binding,
  and deploying `redis` plus `media` `v1`.
- Replica placement and local node health checks for `web` (2 on `web1`, 2 on
  `web2`), `worker` (2 replicas, 15s uptime), `files` (1 on `web1`), and
  `redis` (1 on `web1`), plus `thumbs-prod_files` existing on `web1` only.
- End-to-end PNG upload, worker processing, and 256-pixel long-edge thumbnail
  output through `media-web:8080`.
- Per-service update order (`stop-first` on `files`, `start-first` on `web`,
  `web-2`, and `worker`).
- `web1` drain refusal, `web2` drain, `v2` deploy while drained, `web2`
  activation with automatic `v2` `web` task return and full pinned image match,
  and byte-identical thumbnail persistence across the drain and release.
- S3 volume backup (archive + sidecar), restore into `thumbs-restore` with
  matching original SHA-256, and refused overwrite of live `thumbs-prod_files`
  with unchanged `CreatedAt`.

Not verified against external services:

- Live Cloudflare `ingress apply` and `ingress status`, including tunnel
  creation and DNS routing (`ingress.cloudflare` is validated by
  `kedgr config validate` only).
- Pulling `ghcr.io/fredimachado/thumbs` from GHCR with a real GitHub token (the
  harness uses a private run registry).
- Running the `linux/arm64` image (built in CI, not executed on arm64 hardware).
- A real firewall or VPN between servers (see
  [`cluster-firewall.md`](../cluster-firewall.md)).
- Scheduled backups firing automatically on the `0 2 * * *` cron schedule (the
  scenario invokes `kedgr backup run files` directly).
