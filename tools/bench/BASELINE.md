# Backend benchmark baseline — facil.io C backend

Acceptance gate for the native Zig backend (see the native-backend migration
plan): the native backend must reach **≥ 85% of the plaintext and static
req/s below**, with no p99 blowup and flat RSS under sustained load.

## Environment

- Date: 2026-07-02
- Machine: 32-core Linux (kernel 7.0.0-27-generic)
- Zig: 0.17.0-dev.1158+1d1193aa7 (master via zvm)
- Build: `zig build -Doptimize=ReleaseFast bench-server loadgen`
- Server: `tools/bench/bench_server.zig` — facil.io backend, 4 threads,
  1 worker (single process), logging off, port 3097
- Load: `tools/bench/loadgen.zig` — 16 keep-alive connections, 10 s,
  blocking request/response per connection
- Command: `tools/bench/run.sh`

## Results (2 runs)

| scenario | run | req/s | p50 | p90 | p99 | RSS |
|---|---|---|---|---|---|---|
| plaintext `/` | 1 | 143,746 | 64us | 128us | 512us | 27.7 MB |
| plaintext `/` | 2 | 117,825 | 64us | 128us | 512us | 27.7 MB |
| static `/small.html` (1 KiB) | 1 | 96,393 | 64us | 128us | 512us | — |
| static `/small.html` (1 KiB) | 2 | 89,970 | 128us | 128us | 512us | — |

Gate values (85% of the lower run):

- plaintext: **≥ 100,000 req/s**
- static: **≥ 76,000 req/s**
- p99 ≤ 1ms, RSS stable ≤ ~35 MB under this load

Notes:

- The latency histogram is log2-bucketed, so percentiles are upper bounds of
  their bucket (64us means "≤ 64us").
- Run-to-run variance ~±10-20% on this shared desktop; re-run both backends
  back-to-back on the same machine when gating.
