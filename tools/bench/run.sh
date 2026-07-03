#!/usr/bin/env bash
# Benchmark harness: builds everything in ReleaseFast, runs the bench server,
# and drives it with the loadgen. Used to A/B the facil.io C backend against
# the native Zig backend. Results are appended to stdout; copy stable numbers
# into BASELINE.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

CONNS="${CONNS:-16}"
DURATION="${DURATION:-10}"

zig build -Doptimize=ReleaseFast bench-server loadgen

./zig-out/bin/bench_server &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
sleep 1

echo "--- plaintext / ---"
./zig-out/bin/loadgen --port 3097 --path / --connections "$CONNS" --duration-s "$DURATION"

echo "--- static /small.html ---"
./zig-out/bin/loadgen --port 3097 --path /small.html --connections "$CONNS" --duration-s "$DURATION"

echo "--- RSS ---"
grep VmRSS "/proc/$SERVER_PID/status" || true
