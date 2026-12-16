# The todo app

A small todo list you can run on your machine and deploy with
[Kedgr](https://github.com/fredimachado/kedgr). It is the app the Kedgr
[user guide](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md)
describes: one project with three Kedgr apps. Dev and prod can share one
agent; each environment has its own overlay network (`todo-dev`, `todo-prod`).

This walkthrough uses [Kedgr v3.0.0](https://github.com/fredimachado/kedgr/releases/tag/v3.0.0).
Kedgr was called Berthy up to v1.0.1. To move a machine or a server that
uses Berthy, follow the notes of that release.

| Kedgr app | Kind | What it is |
| --- | --- | --- |
| `api` | `image` | The Go API and web page, from the private image `ghcr.io/fredimachado/todo-api`. Swarm service `todo-<environment>-api-web`, network alias `api-web`. |
| `postgres` | `compose`, `stateful` | PostgreSQL 17, reachable as `todo-db` on the environment network. |
| `redis` | `compose` | Redis 7, reachable as `todo-redis`. It caches the todo list. |

```
todo/
  api/                Go module: the API, its migrations, tests and Dockerfile
  .kedgr/             kedgr.yml, kedgr.dev.yml, kedgr.prod.yml, kedgr.stage.yml, deploy/*.yml
  compose.dev.yml     run everything on your machine with Docker Compose
```

## The API

One Go binary (standard library, `pgx` and `go-redis`), no framework. It reads
its settings from the environment, which is how the Kedgr manifest passes them:

| Variable | Meaning | Default |
| --- | --- | --- |
| `DB_HOST`, `DB_NAME`, `DB_USER`, `POSTGRES_PASSWORD` | Postgres | required |
| `DB_PORT` | Postgres port | `5432` |
| `REDIS_HOST`, `REDIS_PASSWORD` | Redis | required |
| `REDIS_PORT` | Redis port | `6379` |
| `PORT` | The API's port | `8080` |
| `LOG_LEVEL` | `debug`, `info`, `warn` or `error` | `info` |

A missing variable stops the process at start with a message that names it. A
password never appears in a message or a log.

| Request | What it does |
| --- | --- |
| `GET /` | A small web page to add, tick and delete todos. It shows the version, whether the list came from the cache or from the database, and which replica answered. |
| `GET /health` | `200 {"status":"ok"}` when Postgres and Redis both answer within 2 seconds, else `503` with the name of the one that failed. |
| `GET /version` | The build version, the commit and the replica (the container that answered). |
| `GET /api/todos` | The list. It is served from Redis (key `todo:list`, 60 seconds) and filled from Postgres on a miss. The `X-Cache` header says `hit` or `miss`. |
| `POST /api/todos` | `{"title": "..."}` creates a todo. The title has 1 to 200 characters. |
| `PATCH /api/todos/{id}` | `{"title": "...", "done": true}`, either field, changes a todo. |
| `DELETE /api/todos/{id}` | Deletes a todo. |

Every write drops the cached list. Errors are JSON: `{"error": "..."}`.

The image holds one binary, `/app/bin/todo-api`, and four more names linked to
it. These are the commands the Kedgr manifest runs:

| Command | Used for |
| --- | --- |
| `/app/bin/todo-api` | The server. This is the image's default command. |
| `/app/bin/migrate version`, `up`, `down-to <n>` | The Kedgr `migrations` step. `version` prints the number of the last applied migration. The SQL files are in `api/internal/migrate/migrations`. |
| `/app/bin/warm-cache` | The `post_deploy` hook: fills the Redis cache. |
| `/app/bin/cleanup --done-older-than 30d` | The scheduled `cleanup` job: deletes done todos not changed for 30 days. |
| `/app/bin/healthcheck` | The container health check. The image has no `curl`. |
| `/app/bin/todo-api version` | Prints the build version and commit. |

## Run it on your machine

You need Docker with Compose. From the root of this repository:

```bash
docker compose -f todo/compose.dev.yml up --build
```

This builds the image, starts Postgres and Redis, runs the migrations in a
one-off `migrate` service, then starts the API on <http://localhost:8080>. Open
it in a browser, or:

```bash
curl -s localhost:8080/health
curl -s -X POST localhost:8080/api/todos -d '{"title":"buy milk"}'
curl -si localhost:8080/api/todos        # X-Cache: miss, then hit
curl -s -X PATCH localhost:8080/api/todos/1 -d '{"done":true}'
curl -s -X DELETE localhost:8080/api/todos/1
```

Stop it and delete its data with `docker compose -f todo/compose.dev.yml down -v`.
Set `API_PORT` to use another port than 8080. The passwords in
`compose.dev.yml` are for your laptop only.

Run the tests from `todo/api`:

```bash
go test -race ./...                       # unit tests, no services needed
TEST_POSTGRES_URL='postgres://postgres:pw@localhost:5432/postgres?sslmode=disable' \
TEST_REDIS_ADDR=localhost:6379 \
  go test -race -tags integration ./...   # also the tests that use real Postgres and Redis
```

The integration tests drop and recreate the todo tables: use a throwaway database.

## Versions and releases

Every push to `main` that changes `todo/**` or the release/CI workflows (and
is not only Markdown) runs the tests and, when they pass, publishes a release
named **`v1.0.N`**, where `N` is the number of that run of the Release workflow
(`v1.0.1`, `v1.0.2`, ...). Nobody tags by hand. The workflow:

- builds the image for `linux/amd64` and `linux/arm64` and pushes
  `ghcr.io/fredimachado/todo-api` with the tags `v1.0.N`, `latest` and
  `sha-<short commit>`;
- stamps `v1.0.N` and the commit into the binary, so `/version` and
  `todo-api version` report it;
- creates the git tag `v1.0.N` on the commit it built and a GitHub release
  with the same name. The release notes carry the **image digest** and the two
  deploy commands for that version.

One release is published at a time, in push order. The run number counts every
run of the workflow, so a run that failed leaves a gap in the versions.
The image is private. The package is linked to this repository, so it belongs
to it in GitHub's package list.

## Deploy it with Kedgr

The [Kedgr user guide](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md)
explains every step. This is the short path for the `dev` environment.
`KEDGR_ENV` sets the default for the commands below. Pass `-e prod` to
target prod for one command.

**You need** a Linux server with systemd, a private address on it that stays
the same (a static address or a DHCP reservation; this README uses `10.0.0.5`;
if the address changes, the agent stops with `this server does not have that
address`), an account that is root or has `sudo` without a password, and
the `kedgr` CLI on your machine.

1. **Make a token that can pull the image.** In GitHub, make a personal access
   token (classic) with only the `read:packages` scope. A fine-grained token
   cannot read packages. Kedgr uses it to pull the private image. Keep it out
   of your shell history.

2. **Set up the server.** First edit `servers.web1` in `kedgr.dev.yml` and
   `kedgr.prod.yml` to your server (both environments share one server in this
   walkthrough). Then run setup from the `todo` folder. Kedgr reads
   `.kedgr/kedgr.yml` there, so it finds the project and can ask for secrets.

   ```bash
   cd todo
   export KEDGR_ENV=dev
   kedgr setup
   ```

   Add `--dry-run` to preview the setup. Kedgr writes the CLI configuration and
   saves the admin token in your local credential store. If setup cannot confirm
   the save, keep the printed token privately and set `KEDGR_TODO_DEV_TOKEN` in
   your shell.

   To add prod on the same server, run `kedgr setup -e prod`. It creates the
   `todo-prod` environment. The fallback token variable is
   `KEDGR_TODO_PROD_TOKEN`. `--host USER@SERVER --listen ADDRESS:7710` still
   works without a `servers` entry.

   After each setup run, check `cli_key` for the saved file under `~/.kedgr/keys`.
   Setup names it `kedgr.todo.dev.<key-id>.key` or `kedgr.todo.prod.<key-id>.key`.
   If `cli_key` says `not saved`, follow the first instruction under `next steps`.
   See the [key backup instructions](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md#save-three-things).

3. **Finish setting the secrets.** On a fresh environment, setup generates the
   Postgres and Redis passwords and asks for the GitHub token from step 1 at a
   hidden prompt. To finish later, run `kedgr secret set` in a terminal.
   `kedgr secret generate` generates only the declared passwords. Kedgr keeps
   stored passwords and generates a missing one only before an app that uses it
   has been deployed. For an existing database or cache, enter its current password.

4. **Check the manifests**, with no server needed:

   ```bash
   kedgr config validate -e dev
   kedgr config validate -e prod
   ```

   Both print `manifest valid`.

5. **Deploy the apps.** One command is enough; `depends_on` in `kedgr.yml`
   makes Kedgr deploy postgres, then redis, then the api:

   ```bash
   kedgr deploy --version v1.0.1
   ```

   Or one at a time:

   ```bash
   kedgr deploy redis
   kedgr deploy postgres
   kedgr deploy api --version v1.0.1
   ```

   Use the newest version from the [releases](https://github.com/fredimachado/kedgr-examples/releases)
   page instead of `v1.0.1`. Add `--dry-run` to any deploy to see its plan.
   The API deploy pulls the image, runs `migrate version` and `migrate up`,
   starts the new containers beside the old ones, waits for the health check,
   and then runs the `warm-cache` hook.

   **Prod is protected.** The agent admits only a digest. At a terminal with a
   human admin token and a clean committed checkout, list the tags, preview,
   then confirm (default no):

   ```bash
   kedgr versions api -e prod
   kedgr deploy api -e prod --version v1.0.1 --dry-run
   kedgr deploy api -e prod --version v1.0.1
   ```

   The CLI resolves the tag once, shows the full digest and plan, and asks
   before admission. Commit any local changes to the manifests first; a dirty
   checkout is refused.

   In CI and scripts, give the digest yourself. Copy it from the release notes
   (still from `todo`):

   ```bash
   kedgr deploy api -e prod --version sha256:<digest from the release notes>
   ```

   When prod should run what already works in `dev`:

   ```bash
   kedgr promote api --from dev -e prod
   ```

6. **Look at it.**

   ```bash
   kedgr ps
   kedgr logs api --follow
   kedgr exec api -- /app/bin/migrate version
   kedgr ui
   ```

   `kedgr ui` is the full-screen live view. The `cleanup` job shows in
   `kedgr jobs`, and `kedgr job run dump-db` dumps the database.

7. **Open the app.** The API has no public address. On the `todo-dev` network
   it answers as `api-web:8080` (Swarm service `todo-dev-api-web`). To use it
   from a browser, either publish it with Kedgr's managed ingress (a
   Cloudflare Tunnel: uncomment `ingress` and `hostnames` in
   `.kedgr/kedgr.prod.yml` and follow step 7 of the guide), or look at it
   through an SSH tunnel with a throwaway container on the server. When the
   selected manifest enables managed ingress, setup also asks for the
   Cloudflare API token.

   To use the SSH tunnel:

   ```bash
   ssh -L 8080:127.0.0.1:8080 ops@10.0.0.5
   # on the server:
   docker run -d --name todo-peek --network todo-dev -p 127.0.0.1:8080:8080 \
     alpine/socat TCP-LISTEN:8080,fork,reuseaddr TCP:api-web:8080
   # then open http://localhost:8080 on your machine; when done:
   docker rm -f todo-peek
   ```

8. **Destroy.** Confirm with the hosted environment name. Stateful apps need
   `--allow-recreate`:

   ```bash
   kedgr destroy --project todo -e prod --confirm todo/prod --allow-recreate --dry-run
   ```

The prod overlay leaves out what needs services of your own: backups to
S3-compatible storage, Cloudflare ingress, probes, Telegram alerts and
telemetry. `.kedgr/kedgr.prod.yml` says which blocks and where to find them.
The guide's steps 7 to 10 add them.

## A stage environment with backups, alerts and telemetry

The [stage overlay](.kedgr/kedgr.stage.yml) puts todo on `stage1` at
`10.0.0.7` and uses the separate [ops example](../ops/README.md) on `ops1`
at `10.0.0.8`. It adds encrypted Postgres command backups, an unencrypted
dump-volume backup, SQLite agent state snapshots with sealed secret values,
probes, webhook alerts,
peer monitoring and OTLP export. The API's pre-deploy backup runs before its
migrations; the base post-deploy warm-cache hook stays in place.

Setup saves an admin token; restores require it. Start at the repository root
with Kedgr v3.0.0, `jq`, SSH access to both servers, and the shared `S3_KEY`,
`S3_SECRET` and `HOOK_TOKEN` values from the ops walkthrough available in your
shell. Load saved values from your password manager rather than typing them
into shell history. The commands below use shell builtins and stdin to pass
secrets; curl reads its credentials from stdin too.

1. **Deploy ops first and trust its CA.** Complete the ops walkthrough before
   setting up todo stage. Replace the two private addresses throughout
   `.kedgr/kedgr.stage.yml` with your real addresses. Leave ops' peer line
   commented until the last step below. Install only the CA certificate on
   stage1 before setup starts its agent:

   ```bash
   scp ops-ca/ca.crt ops@10.0.0.7:/tmp/ops-ca.crt
   ssh ops@10.0.0.7 '
     sudo install -m 644 /tmp/ops-ca.crt /usr/local/share/ca-certificates/ops-ca.crt
     rm -f /tmp/ops-ca.crt
     sudo update-ca-certificates
   '
   ```

   If the agent already runs there, restart `kedgr.service` after installing
   trust, as described in the ops walkthrough.

2. **Create the backup bucket before the first API deploy.** This destination
   uses `us-east-1`, so CreateBucket takes an empty body:

   ```bash
   curl --config - -fsS --cacert ops-ca/ca.crt \
     --aws-sigv4 aws:amz:us-east-1:s3 -X PUT \
     -H 'x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
     https://10.0.0.8:9000/todo-backups <<EOF
   user = "${S3_KEY}:${S3_SECRET}"
   EOF
   ```

3. **Set up stage and keep its encryption key.** Run the remaining todo
   commands from `todo`. Disable credential-store persistence for this setup
   command so its JSON report includes the token read below. Create the report
   with private permissions:

   ```bash
   cd todo
   kedgr config validate -e stage
   kedgr config show -e stage --origin
   kedgr config validate -e dev
   kedgr config validate -e prod
   SETUP_REPORT=$(mktemp)
   chmod 600 "$SETUP_REPORT"
   KEDGR_TOKEN_STORE=none kedgr setup --project todo -e stage --server stage1 --json > "$SETUP_REPORT"
   KEDGR_TODO_STAGE_TOKEN=$(jq -er '.token' "$SETUP_REPORT")
   export KEDGR_TODO_STAGE_TOKEN
   KEY_FILE=$(jq -er '.key_copy' "$SETUP_REPORT")
   test -f "$KEY_FILE" && test "$(stat -c %a "$KEY_FILE")" = 600
   KEY_ID=$(kedgr doctor --project todo -e stage --json | jq -er '.key_id')
   test "$(basename "$KEY_FILE")" = "kedgr.todo.stage.${KEY_ID}.key"
   ```

   Validation prints `manifest valid`. Check that `config show --origin`
   includes both the `main-db` pre-deploy backup and the warm-cache post-deploy
   hook. Keep another copy of the 32-byte key in your password manager or
   vault. The key ID identifies the key; it cannot replace the key when
   recovering a state snapshot.

4. **Store stage's secrets and deploy.** The S3 values are the same ones ops
   stores as `S3_ROOT_ACCESS_KEY` and `S3_ROOT_SECRET_KEY`. Stage stores them
   under its own names. The encoded space in the webhook header is required:

   ```bash
   printf '%s\n' "$S3_KEY" | kedgr secret set S3_ACCESS_KEY --project todo -e stage
   printf '%s\n' "$S3_SECRET" | kedgr secret set S3_SECRET_KEY --project todo -e stage
   printf '%s\n' 'http://10.0.0.8:8090/hook' | kedgr secret set ALERT_WEBHOOK_URL --project todo -e stage
   printf '%s\n' "Authorization=Bearer%20${HOOK_TOKEN}" | kedgr secret set ALERT_WEBHOOK_HEADERS --project todo -e stage
   kedgr secret set GHCR_TOKEN --project todo -e stage --registry ghcr.io
   kedgr secret generate --project todo -e stage --manifest-dir .kedgr
   kedgr secret list --project todo -e stage --manifest-dir .kedgr
   kedgr secret list --project ops -e prod --manifest-dir ../ops/.kedgr
   kedgr deploy redis --project todo -e stage --json
   kedgr deploy postgres --project todo -e stage --json
   read -r -p 'Todo API release tag: ' TODO_VERSION
   kedgr deploy api --project todo -e stage --version "$TODO_VERSION" --json
   ```

   Enter the GitHub package token at the hidden prompt. Choose a published
   todo API tag from this repository's releases. The verification scenario
   builds its own `v1` and `v2` fixture tags in a private registry; those names
   are not release tags to copy into this walkthrough.

5. **Back up a row and restore it into a scratch database.** Open a stage peek
   from your machine, then start the temporary forward on stage1:

   ```bash
   ssh -L 8080:127.0.0.1:8080 ops@10.0.0.7
   # On stage1:
   sudo docker run -d --name todo-stage-peek --network todo-stage -p 127.0.0.1:8080:8080 \
     alpine/socat TCP-LISTEN:8080,fork,reuseaddr TCP:api-web:8080
   ```

   Leave the SSH session open. In another terminal on your machine, in
   `todo`, create a row through the peek and capture its numeric ID from
   the POST response:

   ```bash
   TODO_ROW=$(curl -fsS -X POST -H 'Content-Type: application/json' \
     --data-binary '{"title":"stage backup check"}' http://127.0.0.1:8080/api/todos) || exit 1
   TODO_ID=$(jq -er '.id | select(type == "number")' <<<"$TODO_ROW") || exit 1
   printf 'Saved todo numeric ID: %s\n' "$TODO_ID"
   ```

   In the SSH session on stage1, remove the temporary forward:

   ```bash
   sudo docker rm -f todo-stage-peek
   ```

   Back in the same terminal on your machine where you captured `TODO_ID`,
   take the backup and restore the row:

   ```bash
   MAIN_DB_RUN=$(kedgr backup run main-db --project todo -e stage --json)
   MAIN_DB_KEY=$(jq -er '.key' <<<"$MAIN_DB_RUN")
   kedgr backup list --backup main-db --project todo -e stage --json
   kedgr exec postgres --service postgres --project todo -e stage -- createdb -U todo todo_check
   kedgr restore "$MAIN_DB_KEY" --exec postgres --service postgres --project todo -e stage -- \
     pg_restore -U todo -d todo_check --no-owner --exit-on-error
   [[ "$TODO_ID" =~ ^[0-9]+$ ]] && \
     kedgr exec postgres --service postgres --project todo -e stage -- \
       psql -U todo -d todo_check -Atc "select id,title from todos where id=$TODO_ID"
   ```

   The scenario checks the exact saved ID and title. An encrypted `main-db`
   payload starts with `BERTHYE1`; its next eight bytes encode the key ID,
   which must match the description file, `backup list` and the saved key's
   filename. Each backup writes a payload and a separate JSON description.
   Always pass the payload's `.key` to restore.

6. **Restore a volume and save agent state.** The `db-dumps` backup runs the
   `dump-db` job first and archives its `latest.dump` file. It is gzip-compressed
   and unencrypted. Use a new scratch volume name:

   ```bash
   DUMPS_RUN=$(kedgr backup run db-dumps --project todo -e stage --json)
   DUMPS_KEY=$(jq -er '.key' <<<"$DUMPS_RUN")
   kedgr restore "$DUMPS_KEY" --into todo-restore --project todo -e stage
   ssh ops@10.0.0.7 'sudo docker volume inspect todo-restore'
   kedgr state-backup --project todo -e stage --json
   ```

   The volume restore creates a nonempty `latest.dump`. Restoring into an
   existing volume is refused with `target volume already exists; choose an
   unused name`. The scenario verifies that the live volume's creation time
   stays unchanged. State snapshots add a SQLite `.db` copy and a JSON
   description under `todo/stage/berthy-state/`. Secret values are sealed, but
   operation actors, secret names and other metadata remain readable without
   the key. Restrict access to the backup bucket, and keep the key from setup
   to recover the sealed secret values.

   Every later API deploy also takes `main-db` first. With an upload failure,
   the measured reason is `pre-deploy backup main-db failed: upload failed`.
   The old healthy container and image stay running. With working storage,
   the scenario verifies one new backup pair and a new healthy API container.

7. **Check delivery and enable the reverse peer.** Send a test alert and read
   the receiver. The configured probes check API health, S3 TCP connectivity
   and the receiver's HTTP health; `peer:ops` checks the ops agent:

   ```bash
   kedgr alerts test --project todo -e stage
   curl -fsS http://10.0.0.8:8090/alerts.json
   curl -fsS http://10.0.0.8:8090/
   kedgr checks --project todo -e stage --json
   ```

   `alerts test` reports `webhook: ok`. The receiver records todo/stage test
   and deploy alerts. In the collector's detailed log, match a successful
   API deploy's `.id` to `kedgr.operation.id` in the same record as project
   `todo`, environment `stage` and app `api`. The scenario also verifies all
   three probes and `peer:ops` reach `ok`.

   Now follow [Watch another environment](../ops/README.md#watch-another-environment)
   in the ops README: uncomment its todo peer line and run `kedgr apply -e prod`
   from `ops`, now that todo's agent answers from `ops1`.

## Move stage to another server

Continue in the same Bash terminal in `todo`, with the stage token, `KEY_FILE`,
`KEY_ID`, `TODO_ROW`, `TODO_ID` and `MAIN_DB_KEY` from above. These commands use
a Linux or WSL operator shell. Keep ops at `10.0.0.8` and the original stage
server at `10.0.0.7`; this example moves stage to `10.0.0.9`. Replace these
placeholder addresses with yours.

Provision the destination yourself: Linux with systemd, passwordless sudo for
`ops`, Docker already running, and private connectivity to ops. Its root Docker
client must be able to pull the saved API reference. The harness supplied a
private registry through an SSH forward; it did not test your registry login.
Set `KEDGR` to the absolute path of the checksum-verified v3.0.0 **Linux** binary
for the destination, not a macOS or Windows CLI binary.

1. Add a separate destination entry to your operator's `~/.ssh/config`, keeping
   the old server reachable for the move and its later cleanup:

   ```sshconfig
   Host stage2
     HostName 10.0.0.9
     User ops
   ```

   Keep the todo manifest's existing `stage1` SSH/address entries at
   `10.0.0.7` until the move succeeds. In your `todo` terminal:

   ```bash
   set -euo pipefail
   umask 077
   TODO_DIR="$PWD/.kedgr"
   CLI_CONFIG=${KEDGR_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/kedgr/config.json}
   read -r -p 'Absolute path to the released Linux kedgr binary: ' KEDGR
   test -x "$KEDGR" || exit 1
   RECOVERY_DIR=$(mktemp -d "$HOME/todo-stage-recovery.XXXXXX")
   TODO_TITLE=$(jq -er '.title' <<<"$TODO_ROW")
   RELEASE=$(kedgr history api --project todo -e stage --json |
     jq -ce '[.[] | select(.id != null)][0] | {id,digest,tag,operation_id}')
   API_REPO=ghcr.io/fredimachado/todo-api
   API_REF=$(jq -er '.digest' <<<"$RELEASE")
   API_DIGEST=${API_REF##*@}
   [[ "$API_DIGEST" =~ ^sha256:[0-9a-f]{64}$ && "$API_REF" == "$API_REPO@$API_DIGEST" ]] || exit 1
   scp ../ops-ca/ca.crt ops@10.0.0.9:/tmp/ops-ca.crt
   ssh ops@10.0.0.9 '
     set -eu
     sudo install -m 644 /tmp/ops-ca.crt /usr/local/share/ca-certificates/ops-ca.crt
     rm -f /tmp/ops-ca.crt
     sudo update-ca-certificates
   '
   S3_STATUS=$(ssh ops@10.0.0.9 'curl -sS --max-time 10 -o /dev/null -w "%{http_code}" https://10.0.0.8:9000/')
   test "$S3_STATUS" = 403 || exit 1
   ssh ops@10.0.0.9 sudo docker pull "$API_REF"
   ```

   Certificate verification must succeed. The fixture's unsigned S3 request
   returned `403`; that denial is separate from TLS verification. Pull the
   complete `repository@sha256:…` reference, retaining the bare `API_DIGEST`
   separately for the later deploy. Stop on any failed prerequisite.

2. Preview, then move. Use the explicit destination and listen address even
   though the manifest still names the old server:

   ```bash
   kedgr migrate --project todo -e stage --manifest-dir "$TODO_DIR" \
     --host ops@10.0.0.9 --listen 10.0.0.9:7710 \
     --binary "$KEDGR" --no-install-docker --json --dry-run > "$RECOVERY_DIR/move-dry.json"
   jq -e '.ok == true' "$RECOVERY_DIR/move-dry.json" || exit 1
   kedgr migrate --project todo -e stage --manifest-dir "$TODO_DIR" \
     --host ops@10.0.0.9 --listen 10.0.0.9:7710 \
     --binary "$KEDGR" --no-install-docker --json > "$RECOVERY_DIR/move.json"
   jq -e '.ok == true' "$RECOVERY_DIR/move.json" || exit 1
   jq -e '.projects.todo.environments.stage.url == "http://10.0.0.9:7710"' "$CLI_CONFIG" || exit 1
   kedgr doctor --project todo -e stage --json
   ```

   The original stage token continues to work. The measured move copied both
   Postgres volumes, with step detail `copied 2 volumes`. Migration handles the
   handoff, but keeps the old stopped copy until cleanup.

3. Now update the operator's address records and the existing `stage1` entry
   in `todo/.kedgr/kedgr.stage.yml`. Keep this a single-server overlay; replace
   its two old values rather than adding another server:

   ```yaml
   servers:
     stage1:
       ssh: ops@10.0.0.9
       address: 10.0.0.9
   ```

   Next edit the already enabled peer in `ops/.kedgr/kedgr.prod.yml`:

   ```yaml
   peers: {todo: "http://10.0.0.9:7710"}
   ```

   Apply **from the ops project**, test the new URL **from ops**, then check
   peers before removing anything. This subshell returns you to `todo`:

   ```bash
   (
     cd ../ops || exit 1
     kedgr apply --project ops -e prod --manifest-dir .kedgr --json || exit 1
     kedgr apply --project ops -e prod --manifest-dir .kedgr --dry-run --json || exit 1
     ssh ops@10.0.0.8 'curl -fsS --max-time 5 http://10.0.0.9:7710/healthz' || exit 1
     kedgr checks --project ops -e prod --json |
       jq -e 'any(.[]; .name == "peer:todo" and .state == "ok")'
   ) || exit 1
   kedgr checks --project todo -e stage --json |
     jq -e 'any(.[]; .name == "peer:ops" and .state == "ok")' || exit 1
   ```

   Both measured peer edits reported `"peers: ~ todo"`; the subsequent dry run
   reported `"changes": []`. Require those results and a successful fresh
   health request, even if a cached peer row is already green. If the peer has
   not reached `ok`, wait and check again before cleanup.

4. Verify the original row through a temporary peek on the destination. These
   commands start and remove the forward over SSH without changing your local
   directory:

   ```bash
   PEEK=$(ssh ops@10.0.0.9 'sudo docker run -d --network todo-stage -p 127.0.0.1:8080:8080 alpine/socat TCP-LISTEN:8080,fork,reuseaddr TCP:api-web:8080')
   if ! ssh ops@10.0.0.9 'curl -fsS --max-time 5 http://127.0.0.1:8080/health'; then
     ssh ops@10.0.0.9 sudo docker rm -f "$PEEK"
     printf '%s\n' 'Peek not ready; stop and retry this check before cleanup.' >&2
     exit 1
   fi
   MOVED_ROWS=$(ssh ops@10.0.0.9 'curl -fsS --max-time 10 http://127.0.0.1:8080/api/todos')
   ssh ops@10.0.0.9 sudo docker rm -f "$PEEK"
   jq -e --argjson id "$TODO_ID" --arg title "$TODO_TITLE" \
     '[.[] | select(.id == $id and .title == $title)] | length == 1' <<<"$MOVED_ROWS" || exit 1
   ssh ops@10.0.0.7 'sudo docker ps'
   ```

   The harness polls peek readiness; the commands above stop if it is not
   ready yet. Check the complete old server listing for no
   running todo-stage workloads. Only after the row and peer checks pass:

   ```bash
   kedgr migrate --project todo -e stage --manifest-dir "$TODO_DIR" \
     --cleanup --host ops@10.0.0.7 --json --dry-run
   kedgr migrate --project todo -e stage --manifest-dir "$TODO_DIR" \
     --cleanup --host ops@10.0.0.7 --json
   kedgr doctor --project todo -e stage --json
   ssh ops@10.0.0.8 'curl -fsS --max-time 5 http://10.0.0.9:7710/healthz'
   ```

   Require successful exits and `.ok: true` in both cleanup reports. Do not
   pass installation flags to `--cleanup`. Keep the old address available
   until cleanup finishes; the CLI must still name the new address afterward.

## Rebuild the server from the ops backups

This continues after the move, replacing `10.0.0.9` with `10.0.0.10`, while ops
stays at `10.0.0.8`. It follows the v3.0.0 guide's
[server rebuild](https://github.com/fredimachado/kedgr/blob/v3.0.0/docs/user-guide.md#step-15-rebuild-a-server)
procedure. The saved key file contains the key bytes; its filename or key ID
alone cannot recover the secrets.

1. While the current server is healthy, keep a recovery checkpoint outside it.
   Run from the same `todo` terminal. Keep the original application dump key
   separately from the new agent-state snapshot key:

   ```bash
   test -r "$KEY_FILE" && test "$(stat -c %a "$KEY_FILE")" = 600 || exit 1
   ssh ops@10.0.0.9 'sudo cat /etc/kedgr/agent.json' |
     jq -er '.environments[] | select(.project == "todo" and .environment == "stage") | .state_dir'
   kedgr history api --project todo -e stage --json |
     jq -ce '[.[] | select(.id != null)][0] | {id,digest,tag,operation_id}' > "$RECOVERY_DIR/release.json"
   test "$(jq -er '.digest' "$RECOVERY_DIR/release.json")" = "$API_REF" || exit 1
   kedgr secret list --project todo -e stage --manifest-dir "$TODO_DIR" --json |
     jq -c '[.secrets[].name] | sort' > "$RECOVERY_DIR/secret-names.json"
   kedgr state-backup --project todo -e stage --json > "$RECOVERY_DIR/state.json"
   jq -e '.status == "succeeded"' "$RECOVERY_DIR/state.json" || exit 1
   SNAPSHOT_KEY=$(jq -er '.key' "$RECOVERY_DIR/state.json")
   printf '%s\n' "$MAIN_DB_KEY" > "$RECOVERY_DIR/main-db-key"
   printf '%s\n' "$TODO_ROW" > "$RECOVERY_DIR/todo-row.json"
   printf '%s\n' "$KEY_ID" > "$RECOVERY_DIR/key-id"
   ```

   The measured state directory was
   `/var/lib/kedgr/environments/todo/stage/state`, owned by `kedgr:kedgr`, mode
   `700`. Confirm that directory, a new `.db` object and its matching `.json`
   description in `todo/stage/berthy-state/`, and the saved `KEY_ID` before
   simulating loss. The harness compared the sidecar's key ID, size and SHA-256
   with the upload; `state-restore` checks the pair again when downloading.

   If the server is **already lost**, skip the live checkpoint commands and
   the move section. Start in `todo`, reload both projects' operator tokens
   and `S3_KEY`/`S3_SECRET` privately as in the stage section, and use your
   off-server checkpoint. This reads paths and metadata, never key bytes:

   ```bash
   set -euo pipefail
   umask 077
   TODO_DIR="$PWD/.kedgr"
   CLI_CONFIG=${KEDGR_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/kedgr/config.json}
   read -r -p 'Saved checkpoint directory: ' RECOVERY_DIR
   read -r -p 'Path to the saved 0600 encryption-key file: ' KEY_FILE
   read -r -p 'Absolute path to the released Linux kedgr binary: ' KEDGR
   KEY_ID=$(cat "$RECOVERY_DIR/key-id")
   SNAPSHOT_KEY=$(jq -er '.key' "$RECOVERY_DIR/state.json")
   MAIN_DB_KEY=$(cat "$RECOVERY_DIR/main-db-key")
   TODO_ROW=$(cat "$RECOVERY_DIR/todo-row.json")
   TODO_ID=$(jq -er '.id | select(type == "number")' <<<"$TODO_ROW")
   [[ "$TODO_ID" =~ ^[0-9]+$ ]] || exit 1
   TODO_TITLE=$(jq -er '.title' <<<"$TODO_ROW")
   API_REPO=ghcr.io/fredimachado/todo-api
   API_REF=$(jq -er '.digest' "$RECOVERY_DIR/release.json")
   API_DIGEST=${API_REF##*@}
   [[ "$API_DIGEST" =~ ^sha256:[0-9a-f]{64}$ && "$API_REF" == "$API_REPO@$API_DIGEST" ]] || exit 1
   test -r "$KEY_FILE" && test "$(stat -c %a "$KEY_FILE")" = 600 || exit 1
   ```

   Only the replacement can answer. Never try a move, a new backup or a
   health request against the lost server, and do not read its files or
   volumes for recovery. The checkpoint must predate the loss; you cannot
   create it afterward.

2. Provision the replacement with the same prerequisites as the move. Update
   your operator's SSH/address records with a separate destination:

   ```sshconfig
   Host stage3
     HostName 10.0.0.10
     User ops
   ```

   Keep the stopped or unreachable predecessor reserved until recovery passes.
   For a planned drill, take `10.0.0.9` offline before starting the replacement
   agent. The harness stopped its stage2 fixture; this is not a command to
   destroy a real server or disk. Install CA trust and pre-pull the saved pin:

   ```bash
   scp ../ops-ca/ca.crt ops@10.0.0.10:/tmp/ops-ca.crt
   ssh ops@10.0.0.10 '
     set -eu
     sudo install -m 644 /tmp/ops-ca.crt /usr/local/share/ca-certificates/ops-ca.crt
     rm -f /tmp/ops-ca.crt
     sudo update-ca-certificates
   '
   S3_STATUS=$(ssh ops@10.0.0.10 'curl -sS --max-time 10 -o /dev/null -w "%{http_code}" https://10.0.0.8:9000/')
   test "$S3_STATUS" = 403 || exit 1
   ssh ops@10.0.0.10 sudo docker pull "$API_REF"
   ```

3. Restore state **before** setup. The script below contains no credential or
   key values. Files are staged privately; the restore key is installed
   root-owned, mode `600`. `S3_KEY` and `S3_SECRET` are still shell variables
   loaded privately as in the stage section. The login user receives them
   over SSH stdin into a private file in memory-backed `/dev/shm`.
   This keeps secrets out of sudo's stdin, which `log_input` can record.

   ```bash
   (
   set -euo pipefail
   umask 077
   REMOTE_STAGE='' REMOTE_CREDS_DIR='' REMOTE_CREDS=''
   cleanup_transfer() {
     status=$?
     trap - EXIT HUP INT TERM
     if [[ -n "$REMOTE_CREDS" ]]; then
       ssh ops@10.0.0.10 rm -f "$REMOTE_CREDS" </dev/null || status=1
     fi
     if [[ -n "$REMOTE_CREDS_DIR" ]]; then
       ssh ops@10.0.0.10 rmdir "$REMOTE_CREDS_DIR" </dev/null || status=1
     fi
     if [[ -n "$REMOTE_STAGE" ]]; then
       ssh ops@10.0.0.10 sudo -n rm -f /var/lib/kedgr/recovery.key \
         "$REMOTE_STAGE/kedgr" "$REMOTE_STAGE/restore.key" "$REMOTE_STAGE/restore-state.sh" </dev/null || status=1
       ssh ops@10.0.0.10 rmdir "$REMOTE_STAGE" </dev/null || status=1
     fi
     exit "$status"
   }
   trap cleanup_transfer EXIT
   trap 'exit 1' HUP INT TERM
   cat > "$RECOVERY_DIR/restore-state.sh" <<'RESTORE'
   #!/bin/sh
   set -eu
   umask 077
   key_file=$3 credentials=$4 stage=$5
   cleanup() { rm -f -- "$credentials" "$key_file" "$stage/restore.key"; }
   trap cleanup EXIT
   trap 'exit 1' HUP INT TERM
   {
     IFS= read -r KEDGR_S3_ACCESS_KEY
     IFS= read -r KEDGR_S3_SECRET_KEY
   } < "$credentials"
   rm -f -- "$credentials"
   export KEDGR_S3_ACCESS_KEY KEDGR_S3_SECRET_KEY
   kedgr state-restore --project todo --endpoint "https://$1:9000" \
     --bucket todo-backups --region us-east-1 --object "$2" \
     --out /var/lib/kedgr/environments/todo/stage/state --key-file "$key_file"
   RESTORE
   REMOTE_STAGE=$(ssh ops@10.0.0.10 'umask 077; mktemp -d /home/ops/recovery.XXXXXX')
   scp "$KEDGR" "ops@10.0.0.10:$REMOTE_STAGE/kedgr"
   scp "$KEY_FILE" "ops@10.0.0.10:$REMOTE_STAGE/restore.key"
   scp "$RECOVERY_DIR/restore-state.sh" "ops@10.0.0.10:$REMOTE_STAGE/restore-state.sh"
   ssh ops@10.0.0.10 sudo install -m 755 "$REMOTE_STAGE/kedgr" /usr/local/bin/kedgr
   ssh ops@10.0.0.10 'sudo install -d -m 700 /var/lib/kedgr'
   ssh ops@10.0.0.10 sudo install -o root -g root -m 600 "$REMOTE_STAGE/restore.key" /var/lib/kedgr/recovery.key
   REMOTE_CREDS_DIR=$(ssh ops@10.0.0.10 'umask 077; mktemp -d /dev/shm/kedgr-s3.XXXXXX')
   REMOTE_CREDS="$REMOTE_CREDS_DIR/credentials"
   ssh ops@10.0.0.10 "umask 077; cat /dev/null > '$REMOTE_CREDS'"
   printf '%s\n%s\n' "$S3_KEY" "$S3_SECRET" |
     ssh ops@10.0.0.10 "umask 077; cat > '$REMOTE_CREDS'"
   ssh ops@10.0.0.10 sudo -n sh "$REMOTE_STAGE/restore-state.sh" \
     10.0.0.8 "$SNAPSHOT_KEY" /var/lib/kedgr/recovery.key "$REMOTE_CREDS" "$REMOTE_STAGE" \
     </dev/null
   )
   ```

   Stop on a restore failure. It must report the restored
   `/var/lib/kedgr/environments/todo/stage/state/state.db`, the environment,
   schema and secret names.
   Cleanup is armed before the first key copy. The outer trap also removes
   both key copies and the credential file if creation or upload fails before
   the root script starts. The root script cleans up on restore success or
   failure too. The key is copied as a private file, never through sudo's
   input. No secret values are printed. Do not start a fresh empty environment to
   work around a failed restore.

4. Set up the restored state with the saved key. Keep the token report private
   and do not display it:

   ```bash
   OLD_STAGE_TOKEN=$KEDGR_TODO_STAGE_TOKEN
   REBUILD_REPORT=$(mktemp "$RECOVERY_DIR/setup.XXXXXX")
   chmod 600 "$REBUILD_REPORT"
   kedgr setup --project todo -e stage --manifest-dir "$TODO_DIR" \
     --host ops@10.0.0.10 --listen 10.0.0.10:7710 --key-file "$KEY_FILE" \
     --binary "$KEDGR" --no-install-docker --show-token --json > "$REBUILD_REPORT"
   jq -e '.ok == true' "$REBUILD_REPORT" || exit 1
   jq -e '.projects.todo.environments.stage.url == "http://10.0.0.10:7710"' "$CLI_CONFIG" || exit 1
   if OLD_REFUSAL=$(kedgr doctor --project todo -e stage --json 2>&1); then
     printf '%s\n' 'The old admin token unexpectedly worked; stop.' >&2
     exit 1
   fi
   [[ "$OLD_REFUSAL" == *'HTTP 401: unauthorized'* ]] || exit 1
   ```

   The old token must fail authentication before you export the new token.
   The measured refusal was `agent returned HTTP 401: unauthorized`. Then:

   ```bash
   KEDGR_TODO_STAGE_TOKEN=$(jq -er '.token' "$REBUILD_REPORT")
   export KEDGR_TODO_STAGE_TOKEN
   test "$KEDGR_TODO_STAGE_TOKEN" != "$OLD_STAGE_TOKEN" || exit 1
   REBUILT_DOCTOR=$(kedgr doctor --project todo -e stage --json)
   test "$(jq -er '.key_id' <<<"$REBUILT_DOCTOR")" = "$KEY_ID" || exit 1
   ```

   Setup gives the restored state to the `kedgr` user. In the fixture it was
   `kedgr:kedgr 700` afterward, with the same key ID as before loss.

5. Update the existing todo server entry's SSH and address values to
   `ops@10.0.0.10` and `10.0.0.10`. Then edit the ops peer again:

   ```yaml
   peers: {todo: "http://10.0.0.10:7710"}
   ```

   Apply from ops, test the **replacement's** health URL from ops, and check
   `peer:todo`. These checks need no reply from the lost server:

   ```bash
   (
     cd ../ops || exit 1
     kedgr apply --project ops -e prod --manifest-dir .kedgr --json || exit 1
     kedgr apply --project ops -e prod --manifest-dir .kedgr --dry-run --json || exit 1
     ssh ops@10.0.0.8 'curl -fsS --max-time 5 http://10.0.0.10:7710/healthz' || exit 1
     kedgr checks --project ops -e prod --json |
       jq -e 'any(.[]; .name == "peer:todo" and .state == "ok")'
   ) || exit 1
   ```

   Require the changed peer and empty subsequent diff again. Before deploying,
   compare all four saved release fields, including the **full** `.digest`,
   and the sorted secret names with the checkpoint. Check that `GHCR_TOKEN`
   is still bound to `ghcr.io` in `secret list --json`:

   ```bash
   RESTORED_RELEASE=$(kedgr history api --project todo -e stage --json |
     jq -ce '[.[] | select(.id != null)][0] | {id,digest,tag,operation_id}')
   test "$(jq -cS . <<<"$RESTORED_RELEASE")" = "$(jq -cS . "$RECOVERY_DIR/release.json")" || exit 1
   RESTORED_SECRETS=$(kedgr secret list --project todo -e stage --manifest-dir "$TODO_DIR" --json)
   test "$(jq -c '[.secrets[].name] | sort' <<<"$RESTORED_SECRETS")" = "$(cat "$RECOVERY_DIR/secret-names.json")" || exit 1
   jq -e 'any(.secrets[]; .name == "GHCR_TOKEN" and .registry == "ghcr.io")' <<<"$RESTORED_SECRETS" || exit 1
   ```

6. Redeploy, restore the original application dump, and check Postgres **before**
   warming Redis. Use only the validated bare digest for `--version`:

   ```bash
   kedgr deploy redis --project todo -e stage --manifest-dir "$TODO_DIR" --json
   kedgr deploy postgres --project todo -e stage --manifest-dir "$TODO_DIR" --json
   kedgr deploy api --project todo -e stage --manifest-dir "$TODO_DIR" --version "$API_DIGEST" --json
   kedgr restore "$MAIN_DB_KEY" --project todo -e stage --exec postgres --service postgres -- \
     pg_restore -U todo -d todo --clean --if-exists --no-owner --exit-on-error
   SQL_JSON=$(kedgr exec postgres --service postgres --project todo -e stage --json -- \
     psql -U todo -d todo -Atc "select id,title from todos where id=$TODO_ID")
   jq -e --arg row "$TODO_ID|$TODO_TITLE" \
     '.kind == "exec" and .state == "succeeded" and .exit_code == 0 and .output == ($row + "\n")' <<<"$SQL_JSON" || exit 1
   kedgr warm --project todo -e stage --manifest-dir "$TODO_DIR"
   ```

   `exec --json` separates command output from operation events and metadata.
   In the Desktop run, `.output` was exactly
   `"1|stageWd0V2fiYxtcJRFcM\n"`, with `exit_code` zero; warm then printed
   `cache warmed with 1 todos`. Compare your own saved row, not that fixture
   title.

7. Verify the saved row over HTTP on the replacement and both peers before
   disposing of anything:

   ```bash
   PEEK=$(ssh ops@10.0.0.10 'sudo docker run -d --network todo-stage -p 127.0.0.1:8080:8080 alpine/socat TCP-LISTEN:8080,fork,reuseaddr TCP:api-web:8080')
   if ! ssh ops@10.0.0.10 'curl -fsS --max-time 5 http://127.0.0.1:8080/health'; then
     ssh ops@10.0.0.10 sudo docker rm -f "$PEEK"
     printf '%s\n' 'Peek not ready; stop and retry this check before disposal.' >&2
     exit 1
   fi
   REBUILT_RESPONSE=$(ssh ops@10.0.0.10 'curl -fsS --max-time 10 -D - http://127.0.0.1:8080/api/todos')
   ssh ops@10.0.0.10 sudo docker rm -f "$PEEK"
   REBUILT_RESPONSE=${REBUILT_RESPONSE//$'\r'/}
   [[ "$REBUILT_RESPONSE" == *$'\n\n'* ]] || exit 1
   REBUILT_HEADERS=${REBUILT_RESPONSE%%$'\n\n'*}
   REBUILT_ROWS=${REBUILT_RESPONSE#*$'\n\n'}
   test "$(awk 'tolower($1) == "x-cache:" {print tolower($2)}' <<<"$REBUILT_HEADERS")" = hit || exit 1
   jq -e --argjson id "$TODO_ID" --arg title "$TODO_TITLE" \
     '[.[] | select(.id == $id and .title == $title)] | length == 1' <<<"$REBUILT_ROWS" || exit 1
   kedgr checks --project todo -e stage --json |
     jq -e 'any(.[]; .name == "peer:ops" and .state == "ok")' || exit 1
   (cd ../ops && kedgr checks --project ops -e prod --json) |
     jq -e 'any(.[]; .name == "peer:todo" and .state == "ok")' || exit 1
   ```

   Require `X-Cache: hit` on that first GET after warm, the saved row and both
   healthy peers. A cache miss fails this check; do not retry GET until it
   looks like a hit. Only then
   retire the stopped predecessor using your server provider's procedure and
   confirm it and its disks are absent from that provider's complete listing.
   Do not run `kedgr migrate --cleanup` against an already lost host. The
   harness removed its own stopped fixture and verified complete container
   and volume listings; it did not delete a real server or a real lost disk.

The [recovery scenario](../harness/scenarios/todo-recovery.sh) passed
`Summary: 82 passed, 0 failed` on Docker Desktop and on a disconnected WSL
daemon replaying its saved v1-only bundle. Both measured runs include
`HTTP stage3 X-Cache: hit` on the first GET after warm. They proved the move, both applied
ops peer changes, key/token handling, state and application restore, the SQL
and cached HTTP row, and cleanup gates **on fixture servers only**. It did
not prove provisioning, SSH/firewall configuration, registry authentication,
or recovery of an actual lost disk on your infrastructure. Practise this
with disposable real servers before relying on it.

## Upgrade notes

`postgres` is `stateful: true`. A change that recreates its container, such as
the json-file `logging` options on `deploy/postgres.yml`, needs
`kedgr deploy postgres --allow-recreate` with an admin token. Redis is not
stateful; its logging change deploys without that flag.

## See which replica answered

When the API runs more than one replica, each response says which container
served it. The page's footer shows it as **served by** and updates it on every
request. Every response also carries the name in the `X-Served-By` header, and
`/version` reports it as `replica`. The name is the container's short id.

To see the spread, scale the API to three replicas and ask for `/version` ten
times. Set `KEDGR_ENV=dev` as in the deploy steps and replace
`https://todo.example.com` with your app's public address.

```bash
kedgr scale api --replicas 3 --role web
for i in $(seq 10); do curl -s https://todo.example.com/version; echo; done
```

`scale` changes the running replicas only. The manifest stays the source of
truth, and a deploy applies its `replicas`, so change the manifest too.

Through the Cloudflare tunnel, the connector reuses connections to the service,
and Swarm balances per connection. One browser tab may keep landing on the same
replica. Separate `curl` runs, each a new connection, or several clients show
the spread.
