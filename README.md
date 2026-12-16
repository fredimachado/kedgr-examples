# kedgr-examples

Small, real apps to try [Kedgr](https://github.com/fredimachado/kedgr) with:
the code, the Kedgr manifests, CI and a release pipeline that publishes the
Docker image.

| Example | What it is |
| --- | --- |
| [`todo/`](todo/README.md) | A todo list: a Go API with Postgres and Redis. It is the app the Kedgr [user guide](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md) deploys. Run it locally with Docker Compose, deploy it with Kedgr, ship new versions from GitHub Actions. |
| [`todo-dotnet/`](todo-dotnet/README.md) | The same todo list as an Aspire-first ASP.NET Core API with Postgres, Redis, and a React SPA. Run it locally with Aspire; publish one directory that serves the API and static site. Deploy it with Kedgr through `aspire deploy`. |
| [`thumbs/`](thumbs/README.md) | A thumbnail service on a two-server cluster: one Go image with `web`, `worker`, and `files` roles plus Redis. Covers node labels and placement, draining a server during a release, S3 volume backups and restores, and optional Cloudflare ingress. |
| [`adopt/`](adopt/README.md) | Taking over an existing deployment: a `docker stack` service running `todo-api` and a Docker Compose project running Postgres and Redis, adopted into Kedgr without recreating containers, services or volumes. |
| [`ops/`](ops/README.md) | Supporting services on a dedicated server: a self-hosted S3 store over TLS (`versitygw`), an in-memory Go alert receiver, and an OpenTelemetry Collector with detailed debug logging. |
| [`shortener/`](shortener/README.md) | A URL shortener: a Go API with Postgres, Redis and OpenObserve. Shows app OpenTelemetry and the Kedgr agent's own telemetry in one place. |

## Servers and firewall

`kedgr setup` leaves the firewall to you.
[`cluster-firewall.md`](cluster-firewall.md) shows the settings a cluster of
two servers needs, written as an inventory for
[harden-linux](https://github.com/fredimachado/harden-linux).

## How the repository is built and released

- `thumbs.yml` verifies thumbs and `thumbs-release.yml` publishes `ghcr.io/fredimachado/thumbs:v1.0.N` with a `thumbs-v1.0.N` release; workers finish the job in hand on SIGTERM, while a killed worker can leave that job queued.
- `shortener.yml` verifies shortener and `shortener-release.yml` publishes `ghcr.io/fredimachado/shortener-api:v1.0.N` with a `shortener-v1.0.N` release.
- `.github/workflows/ci.yml` runs on every push and pull request: `gofmt`,
  `go vet`, the tests (with Postgres 17 and Redis 7 as services), a Docker
  build for `linux/amd64` and `linux/arm64`, and a check of the Compose files.
- `.github/workflows/manifests.yml` downloads the released Kedgr CLI and
  validates every example overlay with `scripts/validate-manifests.sh`.
- `.github/workflows/release.yml` runs on every push to `main` that changes
  the todo app or its release workflows (Markdown alone does not). It calls
  the CI workflow first. When that passes, it publishes
  `ghcr.io/fredimachado/todo-api` as `v1.0.N` (`N` is the workflow run number),
  `latest` and `sha-<commit>`, tags the commit `v1.0.N` and creates a GitHub
  release with the image digest and the `kedgr deploy` commands.

To validate every example manifest locally, install the
[Kedgr CLI](https://github.com/fredimachado/kedgr/releases) and run
`scripts/validate-manifests.sh "$(command -v kedgr)"`.

For the user guide, see the
[Kedgr repository](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md).

## Verification

[`harness/`](harness/README.md) runs isolated verification scenarios in
disposable fixture clusters, each inside its own private Docker daemon.

## License

MIT. See [LICENSE](LICENSE).
