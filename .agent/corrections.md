# Enforced corrections

## 2026-12-16: TS2 recovery boundaries

- Rule: Recovery checks must fail explicitly without exposing setup reports, trusting failed listings, accepting public state permissions or mistaking a database fallback for a cache hit.
- Level: 2, enforced by `harness/tests/todo-recovery.test.sh` and the scenario's checked captures, private setup validation, ownership/mode assertions and first-GET header check.
- TS2-1: Sentinel-token fixtures cover a false `.ok` and a failed setup exit; the failure message is fixed and the sentinel never appears in captured output.
- TS2-2: Each listing failure is injected at its capture, with cleanup, loss and completion gates checked; misleading empty reports and descriptions are also refused.
- TS2-3: The test extracts the README root script, supplies credentials in a private `/dev/shm` file with empty privileged stdin, forces restore failure and checks credential/key removal.
- TS2-4: Wrong-mode fixtures exercise moved state, the transient key, restored state and state after setup.
- TS2-5: A cache-miss fixture must fail on the first post-warm GET and cannot complete or retry the data GET.
- Proven: Tests against the old scenario and README reported 56 passed, 32 failed; the corrected files report 88 passed, 0 failed.
- Existing violations: Five accepted review findings fixed; no baselines or disabled checks added.
- Follow-up: Concurrent operations and unusual monitor timing remain outside this slice.
