# Alert receiver

The inbox holds the newest 100 alerts in memory. A restart empties the list.
The table and JSON list are readable without a token. Bind the receiver to a
private network when alerts should not be public.

From this directory, build with `go build -o bin/ops-alerts ./cmd/ops-alerts`.
Run the binary with `HOOK_TOKEN` set to at least 16 characters and optional
`PORT`, which defaults to `8090`. The default command is `serve`.

```sh
export HOOK_TOKEN=local-example-token-change-me
./bin/ops-alerts
```

In another terminal:

```sh
export HOOK_TOKEN=local-example-token-change-me
curl -i http://localhost:8090/hook \
  -H "Authorization: Bearer $HOOK_TOKEN" \
  -H 'Content-Type: application/json' \
  --data '{"project":"ops","environment":"prod","kind":"test","text":"hello"}'
curl http://localhost:8090/
curl http://localhost:8090/alerts.json
```

`POST /hook` accepts exactly one JSON object up to 64 KiB and returns `204`.
A missing or wrong bearer token returns `401`. Invalid payloads return `400`,
and oversized bodies return `413`. Unknown fields remain in each alert's `raw`.
Each accepted alert writes one JSON log line to stdout.

`GET /health` returns `200`. `ops-alerts healthcheck` checks that endpoint on the
configured port. `ops-alerts version` prints the build version and commit.

For local Compose, set `HOOK_TOKEN` and run
`docker compose -f ../compose.dev.yml up --build`. Stop with
`docker compose -f ../compose.dev.yml down`.
