#!/usr/bin/env bash
# Minimal scenario used by H1 tests: succeeds when the private daemon answers docker info.
d info >/dev/null || die "noop: private dockerd did not answer docker info"
