# Adopting an existing deployment

This example shows how to take over a running deployment with
[Kedgr](https://github.com/fredimachado/kedgr) without recreating its
containers, Swarm service or volumes:

- a Docker Swarm stack (`tasks`, service `tasks_api`) running
  `ghcr.io/fredimachado/todo-api`, and
- a Docker Compose project (`tasksdata`) running PostgreSQL 17 and Redis 7 on
  the shared attachable overlay network `tasks_net`.

This walkthrough uses
[Kedgr v3.0.0](https://github.com/fredimachado/kedgr/releases/tag/v3.0.0).
Adoption is about the deployment, not the application, so this example reuses
the `todo-api` image from [`todo/`](../todo/README.md).

```
adopt/
  before/
    stack.yml           the existing Swarm stack deployed with docker stack deploy
  .kedgr/
    kedgr.yml           project tasks, network tasks_net, apps api (tasks_api) and data (tasksdata)
    kedgr.prod.yml      the existing server tasks1
    deploy/
      data.yml          Postgres and Redis Compose file, shared by before and after
```

## One set of names

The API reads these variables (see [`todo/`](../todo/README.md#the-api)).
Every file and command in this example uses the same concrete names so the
adopted service and Compose project match what is already running:

| Variable | Value | `before/stack.yml` | Migration command | `.kedgr/kedgr.yml` (`apps.api.env`) | `.kedgr/deploy/data.yml` |
| --- | --- | --- | --- | --- | --- |
| `DB_HOST` | `tasks-db` | yes | yes | `plain` | alias of `postgres` |
| `DB_PORT` | `"5432"` | yes | yes | `plain` | |
| `DB_NAME` | `tasks` | yes | yes | `plain` | `POSTGRES_DB` |
| `DB_USER` | `tasks` | yes | yes | `plain` | `POSTGRES_USER` |
| `REDIS_HOST` | `tasks-redis` | yes | no | `plain` | alias of `redis` |
| `LOG_LEVEL` | `info` | yes | no | `plain` | |
| `POSTGRES_PASSWORD` | existing password | yes | yes | `secret` | `POSTGRES_PASSWORD` |
| `REDIS_PASSWORD` | existing password | yes | no | `secret` | `REDIS_PASSWORD` |

## Compatibility and recovery at each step

| Step | What changes on the server | How to go back |
| --- | --- | --- |
| 1. `kedgr setup` on the running server | The agent is installed. Setup keeps the existing Swarm manager and the existing network, which must be an attachable overlay. Otherwise setup refuses with `network tasks_net exists but is not an attachable overlay` | There is no uninstall command for this case; see [Going back after step 1](#going-back-after-step-1). The stack and the Compose project never stopped, and the original tools still own them. Stop the agent with `sudo systemctl disable --now kedgr.service` |
| 2. Store the secrets | Kedgr's state only | Nothing to undo |
| 3. Remove the published port from `tasks_api` | Swarm restarts the task. Traffic that came in on the port must already have another way in. This is the one step with user-visible risk | `docker service update --publish-add` |
| 4. `deploy --adopt --dry-run` for `api` and `data` | Nothing. The plan lists what the first deploy will drop | Nothing to undo |
| 5. `deploy --adopt` for both | Kedgr records a release for each. No container, service or volume is touched | The old tools still work, because the objects are unchanged. Stop using one of the two |
| 6. First `kedgr deploy api --version NEW` | A rolling update of the same service. The stack labels go, so `docker stack rm tasks` no longer removes it | `kedgr rollback api` |
| 7. First change to `data` | Compose recreates the changed container. A stateful app needs `--allow-recreate`. The volume `tasksdata_pgdata` stays, because the project name is the same | Deploy the previous file |

## Start the "before" deployment

If you are trying this walkthrough on a test server, start the pre-existing
stack and Compose project on the server first. Copy `before/stack.yml` and
`.kedgr/deploy/data.yml` to the server, sign in to `ghcr.io` with Docker if
the image is private, and run these commands on the server (with `10.0.0.9`
replaced by the server's static private address):

```bash
# 1. Swarm manager and attachable overlay network
docker swarm init --advertise-addr 10.0.0.9
docker network create --driver overlay --attachable tasks_net

# 2. Existing passwords and tagless image digest (keep passwords out of shell history)
export POSTGRES_PASSWORD='...'
export REDIS_PASSWORD='...'
# Resolve the release tag to its tagless digest before deploying the stack
# (or read the Digest line from `docker buildx imagetools inspect ghcr.io/fredimachado/todo-api:v1.0.1`):
docker pull ghcr.io/fredimachado/todo-api:v1.0.1
export TODO_API_IMAGE=$(docker image inspect ghcr.io/fredimachado/todo-api:v1.0.1 --format '{{index .RepoDigests 0}}')
# TODO_API_IMAGE is now ghcr.io/fredimachado/todo-api@sha256:<digest>

# 3. Start Postgres and Redis with the same Compose file Kedgr will use later
docker compose -p tasksdata -f .kedgr/deploy/data.yml up -d
```

Wait until both `postgres` and `redis` report healthy in
`docker compose -p tasksdata ps`. Using one Compose file both before and after
keeps the rendered Compose configuration hash identical at adoption time.

Run the schema migration on `tasks_net` (passing `POSTGRES_PASSWORD` from the
shell's environment, not on the command line), then deploy the Swarm stack:

```bash
docker run --rm --network tasks_net \
  -e DB_HOST=tasks-db -e DB_PORT=5432 -e DB_NAME=tasks -e DB_USER=tasks \
  -e POSTGRES_PASSWORD \
  "$TODO_API_IMAGE" /app/bin/migrate up

docker stack deploy -c before/stack.yml tasks
```

Confirm the Swarm service `tasks_api` stored the **tagless** digest
(`ghcr.io/fredimachado/todo-api@sha256:...`, with no `:v1.0.1` before `@`),
check that the API is healthy, write a todo row, and record the Postgres and
Redis container IDs before Kedgr touches the server:

```bash
docker service inspect tasks_api --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'
curl -fsS http://127.0.0.1:8080/health
curl -fsS -X POST http://127.0.0.1:8080/api/todos -d '{"title":"created before adoption"}'
curl -fsS http://127.0.0.1:8080/api/todos
docker ps --filter label=com.docker.compose.project=tasksdata \
  --format '{{.Label "com.docker.compose.service"}} {{.ID}}'
```

> **Note (Kedgr v3.0.0):** A stack deployed from a tagged reference
> (`image:tag`) cannot be adopted yet under v3.0.0: Docker retains the tag when
> pinning the digest (`repo:tag@sha256:...`), and Kedgr refuses `--version`
> for it ([kedgr#603](https://github.com/fredimachado/kedgr/issues/603)).
> Deploying the stack from the tagless `repo@sha256:...` reference avoids that
> mismatch.

## Take over with Kedgr

**You need** the `kedgr` v3.0.0 CLI on your machine, SSH access to the server
as root or a user with passwordless `sudo`, and a GitHub personal access token
(classic) with the `read:packages` scope to pull `ghcr.io/fredimachado/todo-api`.

Run the commands below from the `adopt` directory on your machine. Set
`KEDGR_ENV=prod` or pass `-e prod` on each command:

```bash
cd adopt
export KEDGR_ENV=prod
```

First edit `servers.tasks1` in `.kedgr/kedgr.prod.yml` to your server's SSH
destination and static private address, and check the manifests locally:

```bash
kedgr config validate -e prod
```

It prints `manifest valid`.

### Step 1. Install the agent on the running server

Preview setup first, then install the agent:

```bash
kedgr setup -e prod --dry-run
kedgr setup -e prod
```

Setup keeps the existing Docker installation, Swarm manager and `tasks_net`
network as they are. The network must already be an attachable Swarm overlay;
otherwise setup stops with
`network tasks_net exists but is not an attachable overlay`.

Save the encryption key copy reported under `cli_key` (see the
[key backup instructions](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md#save-three-things))
and confirm the agent answers:

```bash
kedgr doctor -e prod
```

#### Going back after step 1

`kedgr setup --remove` is not the answer here. Because `tasks/prod` is the
only hosted environment on this server, `kedgr setup --remove -e prod --dry-run`
refuses with:

```
tasks/prod is the last hosted environment and cannot be removed
```

`kedgr destroy` is not a way back either: it destroys the workloads Kedgr
manages, and after step 5 those are your adopted apps.

- Until step 5, Kedgr manages nothing on the server. The `tasks` stack and the
  `tasksdata` Compose project keep running under `docker stack` and
  `docker compose`. Going back means not continuing.
- To stop the agent on the server:

  ```bash
  sudo systemctl disable --now kedgr.service
  ```

  The stack service, Compose containers, volumes and `tasks_net` keep running.
  (To bring the agent back later, run
  `sudo systemctl enable --now kedgr.service` on the server and confirm with
  `kedgr doctor -e prod`.)
- What stays installed on the server (the items created by `kedgr setup`'s
  `user`, `binary`, `label`, `key`, `token`, `config` and `service` steps):
  - `/usr/local/bin/kedgr` (the binary),
  - `/etc/systemd/system/kedgr.service` (the systemd unit),
  - the `kedgr` system user,
  - `/var/lib/kedgr` (the environment's state and encryption key),
  - `/etc/kedgr/agent.json` (the agent's configuration), and
  - the `kedgr.server=tasks1` label on the Swarm node.
- Kedgr v3.0.0 has no command that removes these from a server whose only
  hosted environment this is.

### Step 2. Store the existing secrets

`POSTGRES_PASSWORD` and `REDIS_PASSWORD` are not declared under `secrets:` in
`.kedgr/kedgr.yml`, because a declared secret must use `generate:` and these
passwords already exist. Interactive `kedgr setup` prompts for missing secrets
at the end of step 1; to store or finish them separately, set the exact
passwords the running database and cache use, plus the GitHub token for
`ghcr.io`:

```bash
kedgr secret set POSTGRES_PASSWORD -e prod
kedgr secret set REDIS_PASSWORD -e prod
kedgr secret set GHCR_TOKEN -e prod --registry ghcr.io
kedgr secret list -e prod
```

Each `secret set` reads the value at a hidden prompt (or from standard input).

### Step 3. Remove the published port from `tasks_api`

Verify the running service image on the server is a tagless pinned digest
(`ghcr.io/fredimachado/todo-api@sha256:...`):

```bash
docker service inspect tasks_api --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'
```

Take the `sha256:...` digest from that output and pass it to `--version` below.
Kedgr v3.0.0 requires the running service to use a tagless pinned digest from
`ghcr.io/fredimachado/todo-api` so `--version sha256:...` matches it.

While `tasks_api` still publishes port `8080`, previewing adoption is refused
without changing anything:

```bash
kedgr deploy api -e prod --version sha256:<running-digest> --adopt --dry-run
```

In Kedgr v3.0.0, a refused adoption dry run prints only
`agent returned HTTP 400: operation unavailable or invalid`
([kedgr#607](https://github.com/fredimachado/kedgr/issues/607)). A real
`--adopt` while the port is still published also refuses without changing
anything and points to `kedgr diagnostics <id>`, which reports
`preflight adoption service specification`.

Removing the published port makes Swarm restart the task. This is the one step
with user-visible risk, so make sure external traffic already has another way
in (such as a reverse proxy on `tasks_net` or Kedgr managed ingress) before
running this on the server:

```bash
docker service update --publish-rm 8080 tasks_api
```

To undo this step, add the port back with
`docker service update --publish-add 8080:8080 tasks_api`.

To reach `tasks_api` on `tasks_net` without a published port, forward it over
SSH with a throwaway container on the server:

```bash
ssh -L 8080:127.0.0.1:8080 ops@10.0.0.9
# on the server:
docker run -d --name tasks-peek --network tasks_net -p 127.0.0.1:8080:8080 \
  alpine/socat TCP-LISTEN:8080,fork,reuseaddr TCP:tasks_api:8080
# check http://127.0.0.1:8080/api/todos on your machine; when done:
docker rm -f tasks-peek
```

### Step 4. Preview adoption for both apps

Now repeat the dry run for `data` and `api`:

```bash
kedgr deploy data -e prod --adopt --dry-run
kedgr deploy api -e prod --version sha256:<running-digest> --adopt --dry-run
```

Neither command changes any container, service or volume.

- For `data`, Kedgr compares `docker compose config --hash` against the
  running containers in project `tasksdata`. When the file and secret values
  match, the plan shows no differences.
- For `api`, the plan lists every live setting the manifest does not produce
  and will drop on the first real deploy — including the `com.docker.stack.*`
  labels that `docker stack deploy` added.

`--adopt` cannot be combined with `--diff` or `--detailed-exitcode`.

### Step 5. Adopt both apps

Adopt `data` first (since `api` declares `depends_on: [data]`), then `api`:

```bash
kedgr deploy data -e prod --adopt
kedgr deploy api -e prod --version sha256:<running-digest> --adopt
kedgr ps -e prod
```

Kedgr records a release for each app without touching any running container,
service or volume. Confirm on the server that the Postgres and Redis container
IDs match the ones you recorded before adoption:

```bash
docker ps --filter label=com.docker.compose.project=tasksdata \
  --format '{{.Label "com.docker.compose.service"}} {{.ID}}'
```

From here on, follow the one-writer rule: stop deploying these apps with
`docker stack` and `docker compose`.

### Step 6. Run the first real deploy of `api`

Deploy a newer version of `todo-api` (use a newer tag from the
[releases](https://github.com/fredimachado/kedgr-examples/releases) page):

```bash
kedgr deploy api -e prod --version v1.0.2
```

Swarm performs a rolling update of the same `tasks_api` service (its service
ID stays the same). The `com.docker.stack.*` labels are dropped, so
`docker stack rm tasks` no longer removes the service. If anything looks wrong,
roll back with:

```bash
kedgr rollback api -e prod
```

Confirm on the server that the Postgres and Redis container IDs still match the
ones recorded before adoption (neither Compose container was recreated):

```bash
docker ps --filter label=com.docker.compose.project=tasksdata \
  --format '{{.Label "com.docker.compose.service"}} {{.ID}}'
```

Separately, confirm the todo row written before adoption is still in Postgres:

```bash
kedgr exec data -e prod --service postgres -- psql -U tasks -d tasks -c "select count(*) from todos"
```

### Step 7. Make the first change to `data`

Because `data` has `stateful: true`, a change to `.kedgr/deploy/data.yml` that
recreates a container needs `--allow-recreate` (and an admin token):

```bash
kedgr deploy data -e prod --allow-recreate
```

Compose recreates only the changed container. The volume `tasksdata_pgdata`
stays intact because `project_name: tasksdata` matches the existing Compose
project. To undo the change, restore the previous `.kedgr/deploy/data.yml` and
run the same command.

## Rules and pitfalls to watch for

- **Unadoptable service settings.** Kedgr refuses an image service if it has a
  published port, a host mount, a Swarm secret or config, added capabilities,
  privileges, custom DNS, hosts or sysctls, a non-default isolation mode or a
  non-replicated mode. In Kedgr v3.0.0, `--adopt --dry-run` prints
  `agent returned HTTP 400: operation unavailable or invalid`
  ([kedgr#607](https://github.com/fredimachado/kedgr/issues/607)), and
  `kedgr diagnostics` on a failed `--adopt` reports
  `preflight adoption service specification`.
- **Health check declared on the role.** Kedgr v3.0.0 adopts a service only
  when the manifest role (or the live Swarm service spec) declares its health
  check; a `HEALTHCHECK` baked into the Docker image alone does not count. That
  is why `.kedgr/kedgr.yml` sets `apps.api.roles.web.health`.
- **Single shared network.** The service's only attached network must be the
  shared attachable overlay (`tasks_net`).
- **Pinned image digest.** In Kedgr v3.0.0, the live Swarm service must run a
  tagless pinned digest from the manifest's configured repository
  (`ghcr.io/fredimachado/todo-api@sha256:...`), and `--adopt` takes that
  `sha256:...` digest in `--version`. A stack deployed from `image:tag` retains
  `:tag@sha256:...` and cannot be adopted yet under v3.0.0
  ([kedgr#603](https://github.com/fredimachado/kedgr/issues/603)).
- **Keep `project_name` exact.** Without `project_name: tasksdata`, Kedgr
  would derive `tasks-prod-data` and create a new, empty
  `tasks-prod-data_pgdata` volume beside the existing one — the mistake that
  looks like data loss. Check existing names with `docker compose ls` first.
- **Compose mismatches are refused, not fixed.** If `.kedgr/deploy/data.yml`
  or the stored secrets differ from what is running (for example, a different
  Postgres tag), `kedgr deploy data --adopt` exits non-zero with
  `adoption would change ...; align the manifest first` and leaves the running
  containers alone.
- **Volumes on image roles (other setups).** This example keeps its data in a
  Compose app, where volume names follow `project_name`. If you adopt an image
  role that mounts a named volume, the existing volume must already be named
  `<project>-<environment>_<volume>`; otherwise Kedgr refuses with
  `adoption would change volume <name>; align the manifest first`.
- **Flags on `--adopt`.** `--adopt` requires an admin token and cannot be
  combined with `--diff` or `--detailed-exitcode`.
