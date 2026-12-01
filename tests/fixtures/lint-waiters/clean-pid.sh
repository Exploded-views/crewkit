#!/usr/bin/env bash
# A wait on a recorded pid, bounded by a timeout.
set -u
sleep 30 &
pid=$!
for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
kill "$pid" 2>/dev/null || true
