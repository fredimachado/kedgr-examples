# The shortener app

A small URL shortener you can run on your machine and deploy with
[Kedgr](https://github.com/fredimachado/kedgr). It shows Postgres, Redis and
[OpenObserve](https://openobserve.ai/) receiving both the app's OpenTelemetry
data and the Kedgr agent's own metrics and operation logs.

This walkthrough uses [Kedgr v3.0.0](https://github.com/fredimachado/kedgr/releases/tag/v3.0.0).

| Kedgr app | Kind | What it is |
| --- | --- | --- |
| `api` | `image` | The Go API and web page, from `ghcr.io/fredimachado/shortener-api`. Swarm service `shortener-<environment>-api-web`, network alias `api-web`. |
| `postgres` | `compose`, `stateful` | PostgreSQL 17, reachable as `shortener-db` on the environment network. |
| `redis` | `compose` | Redis 7, reachable as `shortener-redis`. It caches shortened URLs. |
| `openobserve` | `compose`, `stateful` | OpenObserve on port 5080, reachable as `shortener-openobserve`. Holds traces, logs and metrics. |

```text
shortener/
  api/                Go module: the API, tests and Dockerfile
  .kedgr/             kedgr.yml, kedgr.dev.yml, deploy/*.yml
  compose.dev.yml     run everything on your machine with Docker Compose
```

## The API

| Request | What it does |
| --- | --- |
| `GET /` | A small page to shorten a URL and list recent links with hit counts. |
| `GET /health` | `200 {"status":"ok"}` when Postgres and Redis answer, else `503`. |
| `POST /api/links` | `{"url":"https://..."}` → `201 {"code":"<6 base62>","url":"...","short_url":"/<code>"}`. Only http/https URLs. |
| `GET /api/links` | Newest 50 links as JSON: `{code,url,hits,created_at}`. |
| `GET /{code}` | `302` to the URL with `X-Cache: hit` or `miss`. Unknown code → `404`. |

## Run it on your machine

You need Docker with Compose. From the repository root:

```bash
docker compose -f shortener/compose.dev.yml up --build
```

The API is on <http://localhost:8080>. OpenObserve is on
<http://localhost:5080> (login `root@example.com` / `Dev-only-Passw0rd!`).

```bash
curl -s localhost:8080/health
curl -s -X POST localhost:8080/api/links -d '{"url":"https://example.com"}'
curl -si localhost:8080/<code>   # X-Cache: miss, then hit
```

Stop it and delete its data with
`docker compose -f shortener/compose.dev.yml down -v`.

## Dashboard

The `Shortener` dashboard shows redirects per minute by cache hit/miss, requests
per minute and p95 latency, recent app logs, Kedgr deploy logs, and host CPU load
(the agent panels may be empty locally). It is created on each deploy if missing
and never overwritten, so edits in the UI stay. Compose runs the same importer
as a one-shot `dashboard` service. You can also import
[`shortener-dashboard.json`](api/internal/dashboard/shortener-dashboard.json)
by hand: **Dashboards → Import → Custom**.

## Deploy it with Kedgr

You need a Linux server with a fixed private address (this README uses
`10.0.0.5`), SSH and passwordless `sudo`, and the `kedgr` v3.0.0 CLI. The
placeholder `10.0.0.5` appears four times in `.kedgr/kedgr.dev.yml` (`ssh`,
`address`, `OPENOBSERVE_ADDRESS`, and `telemetry.otlp_endpoint`); replace every
one with your server's private address, for example
`sed -i 's/10.0.0.5/YOUR.IP.HERE/g' .kedgr/kedgr.dev.yml`. From the
`shortener` folder:

```bash
cd shortener
export KEDGR_ENV=dev
kedgr setup
```

Setup generates `POSTGRES_PASSWORD` and `REDIS_PASSWORD` and asks for a GitHub
token with `read:packages` for `GHCR_TOKEN`. Then set the two user secrets —
OpenObserve needs a root password with lower, upper, digit and symbol (8+
characters), and the OTLP header carries Basic auth for that same account:

```bash
kedgr secret set ZO_ROOT_USER_PASSWORD     # 8+ chars with lower, upper, digit and symbol
printf 'Authorization=Basic %s' "$(printf '%s:%s' root@example.com 'YOUR-PASSWORD' | base64)" \
  | kedgr secret set OTEL_EXPORTER_OTLP_HEADERS
```

Deploy a published image version (`shortener-v1.0.N` releases publish tag
`v1.0.N`):

```bash
kedgr deploy --version v1.0.N
```

Open the OpenObserve UI at <http://10.0.0.5:5080>. Look for traces, logs and
metrics of service `shortener-api`, and for the Kedgr agent's metrics plus its
`deploy started` / `deploy succeeded` log records (`service.name = kedgr-agent`).

The API reaches OpenObserve by the Docker network alias `shortener-openobserve`
because it runs on the environment network. The Kedgr agent runs on the host,
where that alias does not resolve, so it sends telemetry to the published
private address `10.0.0.5:5080` instead. Keep port 5080 reachable only from
your network (firewall it from the public internet).

On a Raspberry Pi 4 (Cortex-A72), OpenObserve v1.2.0's linux/arm64 image
exits with code 132 (illegal instruction); the API, Postgres and Redis run fine
there. In a cluster of several servers, run OpenObserve on an x86_64 host and
pin it with `placement.server`. Put that host's private address in
`OPENOBSERVE_ADDRESS` and `telemetry.otlp_endpoint` so the Kedgr agent and your
browser reach OTLP and the UI. Stateful apps must name their server that way in
a multi-server cluster:

```yaml
apps:
  openobserve:
    placement:
      server: web2
```
