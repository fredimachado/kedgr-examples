# Verification harness

`harness/` runs isolated verification scenarios in disposable fixture clusters.
Each scenario gets its own private Docker daemon inside one privileged runner
container on the caller's daemon, so scenarios never collide with each other or
with existing containers, volumes, networks or image tags on the caller's
machine.

## Design

- **One container per scenario, parent-owned cleanup.** `harness/run.sh A B`
  generates each scenario's `RUN_ID` (`kx-<8 hex>`), ownership `TOKEN`, and run
  directory before starting the child shell. After the child ends for any reason
  (normal exit, signal, or parent `SIGKILL` after timeout), `run.sh` itself runs
  idempotent container and volume reconciliation (by CID file, else exact name
  plus token) before starting the next scenario or exiting.
- **Signals.** `run.sh` traps `INT` and `TERM`, forwards `TERM` to the active
  scenario child (including interruptions recorded in the handoff window right
  before child PID assignment), waits up to `HARNESS_CHILD_CLEANUP_TIMEOUT` for
  child cleanup, reconciles in the parent if needed, and starts no further
  scenario.
- **No tags, no loads, no parent images on the caller's daemon.** On machines
  with internet and `docker buildx`, the runner image is built with BuildKit
  (`DOCKER_BUILDKIT=1 docker build --iidfile --label kedgr-examples.harness.build=<token>`,
  no `-t`, base pinned by digest); if `docker buildx version` fails, `run.sh`
  refuses to fall back to the classic builder (which leaves unlabelled parent
  images) and directs the caller to pass `--images DIR`. On offline machines (or
  whenever `--images DIR` is passed), `runner_image` imports `runner/rootfs.tar`
  after checking `rootfs.sha256` with `docker import --change 'LABEL ...' --change 'ENTRYPOINT ...'`
  (one untagged image, zero parent images, no tag). After the run (also on build
  failure or signal, unless `--keep` is set), cleanup finds this invocation's
  images by `label=kedgr-examples.harness.build=<token>` (complete listing),
  verifies each image's exact label with `docker image inspect`, and removes it
  with `docker rmi --no-prune` (never `--force`), failing non-zero on any error.
- **Bounded waits.** Host-side create, settle, probe, diagnostics, cleanup, and
  readiness calls plus fixture server readiness probes and diagnostics are
  bounded by elapsed time (`HARNESS_CREATE_TIMEOUT=120`,
  `HARNESS_SETTLE_TIMEOUT=30`, `HARNESS_PROBE_TIMEOUT=10`,
  `HARNESS_DIAG_TIMEOUT=30`, `HARNESS_RM_TIMEOUT=60`,
  `HARNESS_DOCKERD_TIMEOUT=60`, `HARNESS_CHILD_CLEANUP_TIMEOUT=90`,
  `SERVERS_PROBE_TIMEOUT=10`). Image builds/imports, rootfs export, and scenario
  execution stay unbounded and are covered by the CI job `timeout-minutes`.
- **Failed-run diagnostics.** When a run fails (without `--keep`), cleanup
  creates a fresh host-private (`0700`) directory under `HARNESS_FAILED_LOGS_DIR`
  (default `${TMPDIR:-/tmp}`), captures the runner's `docker logs` directly into
  that host-private directory outside the scenario-writable `/logs` mount, and
  copies only regular non-symlink files from `/logs`, all within one total
  budget (`HARNESS_DIAG_TIMEOUT=30`). It prints `Failed run logs saved: <path>`
  only if the copy succeeded. Diagnostic failures or budget exhaustion are
  reported and never block container or volume removal. Passing runs leave no
  log directory behind.
- **Private Docker client config.** `outer_env` requires `DOCKER_HOST` to be
  set, unsets `DOCKER_CONTEXT`, `BUILDX_CONFIG`, and `BUILDX_BUILDER`, and
  points `DOCKER_CONFIG` and `HOME` at empty per-run directories.
- **Disjoint subnets across all nesting levels.**
  - Disposable test daemon (`harness/tests/daemon.sh`): `172.22.0.0/24` (`docker0`), `172.23.0.0/16` (pool)
  - Level 1 run daemon (`harness/outer.sh`): `172.24.0.0/24` (`docker0`), `172.25.0.0/16` (pool)
  - Level 1 `servers` bridge (`harness/servers.sh`): `172.26.0.0/24`
  - Level 2 fixture servers (`harness/server/daemon.json`): `172.27.0.0/24` (`docker0`), `172.28.0.0/16` (pool)

## Usage

Always select the target daemon with `DOCKER_HOST` (contexts are not read):

```bash
DOCKER_HOST=unix:///var/run/docker.sock bash harness/run.sh noop
```

Run the `todo-dev` proving scenario online (builds `todo/api`, pulls pinned
Postgres, Redis, and `alpine/socat` images into the run's private registry,
downloads the checksum-verified Kedgr v3.0.0 CLI from `harness/kedgr-versions.txt`,
deploys `todo` dev to a fixture server, and verifies HTTP `POST`/`GET /api/todos`):

```bash
DOCKER_HOST=npipe:////./pipe/dockerDesktopLinuxEngine bash harness/run.sh todo-dev
```

Keep the run container for inspection:

```bash
DOCKER_HOST=unix:///var/run/docker.sock bash harness/run.sh --keep todo-dev
```

## Offline bundles (`--save` and `--images`)

Produce a self-contained bundle on a machine with internet (`DIR` must be new or
empty; `--save` is mutually exclusive with `--images` and `--keep`):

```bash
DOCKER_HOST=npipe:////./pipe/dockerDesktopLinuxEngine \
  bash harness/run.sh --save /path/to/bundle todo-dev
```

A bundle directory holds:

- `runner/rootfs.tar` and `runner/rootfs.sha256` — exported on the host from a
  created, never-started runner container (`runner_build_and_export`)
- `kedgr/<file>` — the released Kedgr CLI pinned in `harness/kedgr-versions.txt`
- `index.tsv` — `FILE<TAB>REFERENCE<TAB>SHA256` for every fixture and scenario image
- `<n>.tar` — one `docker save` archive per distinct image, loaded only inside the
  run's private daemon (never on the caller's daemon)

Replay a scenario completely offline from a saved bundle (no pulls, builds, or
downloads; every archive checksum is verified before any `docker load`):

```bash
DOCKER_HOST=unix:///var/tmp/berthy-phase2/docker.sock \
  bash harness/run.sh --images /path/to/bundle todo-dev
```

Verify cold offline replay on an initially empty disposable daemon with external
networking disabled (Linux only):

```bash
DOCKER_HOST=unix:///var/tmp/berthy-phase2/docker.sock \
  bash harness/tests/cold-replay.sh /path/to/bundle
```

## Exporting only `rootfs.tar` (H1 bootstrap)

A rootfs-only directory (without `index.tsv` and image archives) is the H1
bootstrap only (for `noop` and H1 ownership tests). Any offline run that starts
fixture servers or uses `images_ready` (including `todo-dev`, `images.test.sh`,
and `peek.test.sh` via `HARNESS_TEST_BUNDLE`) requires a full bundle with
`index.tsv` produced by `harness/run.sh --save`.

When only the runner rootfs is needed:

```bash
DOCKER_HOST=npipe:////./pipe/dockerDesktopLinuxEngine bash -eu -c '
  source harness/lib.sh
  source harness/outer.sh
  tmp=$(mktemp -d)
  trap "rm -rf -- \"$tmp\"" EXIT
  outer_env "$tmp"
  runner_build_and_export /path/to/bundle
'
```

## Running the tests

On Linux with internet (GitHub Actions or local Linux host):

```bash
DOCKER_HOST=unix:///var/run/docker.sock bash harness/tests/run.sh
```

On an offline Linux daemon (such as the isolated WSL daemon), pass a full saved
bundle from the same revision (`HARNESS_TEST_BUNDLE`, which includes `index.tsv`
and the saved images) together with `HARNESS_TEST_ROOTFS` (and optionally
`HARNESS_TEST_SERVER_TAR` / `HARNESS_TEST_APP_TAR` for H1's 3-level
disjoint-subnet test):

```bash
DOCKER_HOST=unix:///var/tmp/berthy-phase2/docker.sock \
HARNESS_TEST_ROOTFS=/path/to/bundle/runner/rootfs.tar \
HARNESS_TEST_BUNDLE=/path/to/bundle \
HARNESS_TEST_SERVER_TAR=/path/to/server.tar \
HARNESS_TEST_APP_TAR=/path/to/alpine.tar \
  bash harness/tests/run.sh
```

The disposable-daemon tests run on Linux only (`harness/tests/daemon.sh` mounts
a Unix socket owned by the caller's group and keeps its temp root under
`/var/tmp` so `/usr/local/bin/dind` does not shadow bind mounts with a `/tmp`
tmpfs). On Docker Desktop, those tests are skipped with a message while the
host-side tests (`manifest.test.sh`, `kedgr.test.sh`, `--save` flag validation,
and H1 host checks) and `harness/run.sh` itself still run.
