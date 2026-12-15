# The todo-dotnet app

A .NET todo list beside the Go [`todo/`](../todo/README.md) example. Run it
locally with [Aspire](https://aspire.dev): Postgres 17, Redis 7, an ASP.NET Core
API, and a React page through Vite. Publish one directory that contains the API
and the built static site. This example is Aspire-first: unlike the Go `todo/`
app, it has no hand-written Kedgr manifest. The AppHost generates one with
[Kedgr.Aspire.Hosting](https://www.nuget.org/packages/Kedgr.Aspire.Hosting) and
deploys it (see [Deploy with Kedgr](#deploy-with-kedgr)).

This example uses Kedgr.Aspire.Hosting 0.3.0 and
[Kedgr v2.0.0](https://github.com/fredimachado/kedgr/releases/tag/v2.0.0).
Kedgr was called Berthy up to v1.0.1, and the package
`Berthy.Aspire.Hosting` up to 0.1.2. To move a machine or a server that
uses Berthy, follow the notes of that release. If you published this
example before, move any overlay you wrote from
`AppHost/.berthy/berthy.<env>.yml` to `AppHost/.kedgr/kedgr.<env>.yml`.
Then delete the old `AppHost/.berthy` folder: nothing reads it now.

```
todo-dotnet/
  Api/                 ASP.NET Core 11 API, EF Core migrations, published wwwroot
  AppHost/             Scoped C# Aspire AppHost (Postgres, Redis, migrate, api, web)
    .kedgr/            kedgr.dev.yml overlay; aspire publish/deploy generates the rest (git-ignored)
  Tests/               xUnit contract and integration tests
  web/                 React + Vite SPA and Playwright suite
  scripts/             smoke.ps1 and verify.ps1 drivers
```

## Prerequisites

- .NET SDK 11
- Aspire CLI 17 (`aspire --version`)
- Node.js 24+ and npm (for the SPA and Playwright)
- Docker (Postgres and Redis containers)
- PowerShell 7 (`pwsh`)

## The API

The API reads Aspire-injected connection strings and optional build identity:

| Setting | Meaning | Default |
| --- | --- | --- |
| `ConnectionStrings:tododb` | Postgres (Npgsql) | required for list/CRUD and migrate |
| `ConnectionStrings:redis` | Redis | required for caching; CRUD still works if Redis is down |
| `BuildVersion` | Reported by `/version` | `dev` |
| `BuildCommit` | Reported by `/version` | `unknown` |
| `HOSTNAME` | Replica identity (`replica` field and `X-Served-By`) | machine hostname; empty omits both |

`migrate`, `migrate version` and `migrate down-to` name a missing
`ConnectionStrings:tododb` in their failure message (the value is never logged).
The running API reports missing or unhealthy dependencies via `GET /health`.

| Request | What it does |
| --- | --- |
| `GET /` | The React page (Vite in Aspire; Kestrel `wwwroot` after publish). On the published Kestrel endpoint, a configured replica adds `X-Served-By` (Aspire's Vite server does not). |
| `GET /health` | `200 {"status":"ok"}` when Postgres and Redis both answer within 2 seconds; `200 {"status":"degraded","failed":["redis"]}` when only Redis fails (cache is optional); `503 {"status":"unavailable","failed":[...]}` when Postgres fails. |
| `GET /version` | Build version, commit, and optional replica. |
| `GET /api/todos` | The list from Redis key `todo:list` (60s TTL) or Postgres on a miss. `X-Cache` is `hit` or `miss`. |
| `POST /api/todos` | `{"title":"..."}` creates a todo. Title length is 1–200 Unicode scalars after trim. |
| `PATCH /api/todos/{id}` | Partial update of `title` and/or `done`. |
| `DELETE /api/todos/{id}` | Deletes one todo. |

Every committed write attempts to delete `todo:list`. If that `DEL` fails while
the old key survives, the write still succeeds and a stale `X-Cache: hit` is
allowed until the key's original TTL expires. Unknown routes return
`404 {"error":"not found"}` with `Content-Type: application/json` (no HTML SPA
fallback). The published executable also accepts `migrate` to apply EF
migrations, `migrate version` to print the last applied migration id (or
`none`), and `migrate down-to <target>` to revert to an applied migration id or
`none` and exit. `migrate down-to none` drops the `todos` table and all of its
rows.

## Run it with Aspire

From the repository root:

```powershell
aspire start --apphost todo-dotnet/AppHost/apphost.cs --isolated --non-interactive
aspire wait api --status healthy --apphost todo-dotnet/AppHost/apphost.cs
aspire wait web --status healthy --apphost todo-dotnet/AppHost/apphost.cs
aspire describe web --format Json --apphost todo-dotnet/AppHost/apphost.cs
```

Open the `web` HTTP URL from `aspire describe`. Stop only the AppHost you
started (`aspire stop --pid <appHostPid> --apphost todo-dotnet/AppHost/apphost.cs`).
Aspire data for an isolated run is transient to that process; stopping the host
tears down its containers.

HTTP smoke against the API endpoint:

```powershell
pwsh -NoProfile -File todo-dotnet/scripts/verify.ps1 -Target Api
```

## Browser checks

Install the locked frontend toolchain and Chromium once per machine:

```powershell
npm --prefix todo-dotnet/web ci
Push-Location todo-dotnet/web
npx --no-install playwright install --with-deps chromium
Pop-Location
```

Against the Aspire Vite origin (AppHost must be stopped afterward by the driver):

```powershell
pwsh -NoProfile -File todo-dotnet/scripts/verify.ps1 -Target AspireWeb
```

Publish the API with the Vite assets in `wwwroot`, then run the same Playwright
suite against Kestrel (Vite is not running):

```powershell
$todoPublishDir = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
dotnet publish todo-dotnet/Api/Todo.Api.csproj --configuration Release --output $todoPublishDir
pwsh -NoProfile -File todo-dotnet/scripts/verify.ps1 -Target PublishedWeb -PublishDir $todoPublishDir
```

`PublishedWeb` starts its own Postgres and Redis containers, runs
`dotnet Todo.Api.dll migrate`, starts the published API on `http://127.0.0.1:0`,
sets `TODO_BASE_URL` for Playwright, checks the published `/` headers and assets,
and releases only the processes and containers it owns.

## Tests

Node-free .NET tests (Testcontainers for Postgres and Redis):

```powershell
dotnet test todo-dotnet/Tests/Todo.Tests.csproj --configuration Release
```

Ordinary `dotnet build` / `dotnet test` do not require Node or browsers. The
frontend install and Vite build run at `dotnet publish` time (or via the npm
commands above).

## Deploy with Kedgr

The AppHost references `Kedgr.Aspire.Hosting`, which turns the app model into
a Kedgr manifest for the project `todo-dotnet`:

- `api` becomes an image app, `ghcr.io/fredimachado/todo-dotnet-api`, with
  `/health` as its readiness check. It serves the built React page from
  `wwwroot`, so `web` (the Vite dev server) is not deployed.
- `postgres` and `redis` become Compose apps. Postgres keeps its data in the
  `todo-pgdata` volume, so it is `stateful`.
- The AppHost declares the api's `migrations` commands for version, apply and
  revert. Kedgr runs them in one-off api containers and records the schema state.
  The local `migrate` resource is not deployed, and the hand-written
  `AppHost/.kedgr/kedgr.dev.yml` contains aliases with no migration hook.

`aspire publish` writes `kedgr.yml` and `compose/` into `AppHost/.kedgr`.
`aspire deploy` publishes again, builds and pushes the api image, and runs
`kedgr deploy` with the pushed digest. The generated files are git-ignored,
because every deploy writes them fresh; only the overlay is committed.

Once per environment, set up the server, generate the database passwords, and
store a GitHub token (classic, `read:packages`) the agent pulls the image with.
The secret needs the image to exist on GHCR, so push once first:

```powershell
cd todo-dotnet/AppHost
aspire publish -o .kedgr
kedgr setup -e dev --host <user>@<server>
kedgr secret generate -e dev
aspire do push -o .kedgr      # needs docker login ghcr.io with write:packages
kedgr secret set GHCR_TOKEN --registry ghcr.io --project todo-dotnet -e dev
```

Then each deploy is:

```powershell
cd todo-dotnet/AppHost
aspire deploy -o .kedgr
```

To revert the api's latest recorded migration:

```powershell
kedgr rollback api -e dev --revert-schema
```

Schema rollback requires an `admin` token and can delete data. Before running
it, use `kedgr history api -e dev` to inspect the latest recorded migration's
`schema_before`. Kedgr uses that value as the target and runs
`migrate down-to <target>` from that migration's image. It rolls back the service
image first when needed. If the previous image is already serving after a failed
rollout, Kedgr reverts the schema without another image rollback. A target of
`none` drops the `todos` table and every row.

Deploy an image built from this commit or later with this manifest. Images
built before `migrate version` existed start their web server when given that
command, so the deploy waits until the 2-minute migration timeout. `aspire deploy`
builds the image from the current checkout.

To tear the environment down:

```powershell
cd todo-dotnet/AppHost
aspire destroy
```

It runs `kedgr destroy` for `todo-dotnet/dev`: it logs the plan from a dry run
first, asks before it removes anything (`--yes` skips the question), then
removes every app, stateful postgres included. It keeps the `todo-pgdata`
volume, the secrets and the history, so a later `aspire deploy` brings the same
data back. To delete the volume with the rest, add `.WithDestroyVolumes()` to
`AddKedgrProject` in the AppHost.

## Releases

Every push to `main` that changes `todo-dotnet` (other than Markdown) runs the
[todo-dotnet release workflow](../.github/workflows/todo-dotnet-release.yml).
It runs the [todo-dotnet checks](../.github/workflows/todo-dotnet.yml) on that
commit and, when they pass, publishes version `v1.0.N`, where `N` is the run
number of that workflow:

- `ghcr.io/fredimachado/todo-dotnet-api` for `linux/amd64` and `linux/arm64`,
  built by the .NET SDK as `aspire deploy` builds it, with the tags `v1.0.N`,
  `latest` and `sha-<short commit>`;
- the git tag and GitHub release `todo-dotnet-v1.0.N`, whose notes carry the
  image digest. The prefix keeps them apart from the Go `todo-api` releases.

`aspire deploy` still builds and pushes its own image and deploys it by digest.
To deploy a released version instead, publish the manifest and pass the digest:

```powershell
cd todo-dotnet/AppHost
aspire publish -o .kedgr
kedgr deploy api -e dev --version sha256:<digest>
```

The Go [release workflow](../.github/workflows/release.yml) only runs when
`todo/**` or its release/CI workflows change (Markdown alone does not), so a
.NET-only change does not publish a Go image.
