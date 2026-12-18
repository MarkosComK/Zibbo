# Zibbo: `rust` branch

Rust vs Java (dxFeed) comparison of a complete order book chain:
publisher → event/record conversion → QD-style hub (storage, subscriptions,
delivery) → price-time order book model. Goal: evidence for whether moving
a core component from Java to Rust would save cost (CPU and memory on AWS).

- `main`: the step-by-step Zig learning track (teach-first rules live there).
- `bench`: the finished Zig book and the Zig vs dxFeed benchmarks (frozen).
- `rust` (this branch): the Rust chain vs the dxFeed chain. No teach-first
  rule here; build directly.

## Layout

- `src/` Rust library: `event`, `record`, `hub`, `model`, `feed`, `replay`,
  `slab` (chunked storage), `table` (compact id hash table), `alloc`
  (live-heap counter, RSS, CPU).
- `src/bin/orderbook-bench.rs` batch benchmark, plus `--dump-feed` to write
  the shared event files.
- `src/bin/orderbook-stress.rs` live stress runner with Prometheus metrics.
- `java/` the dxFeed side (`DxFeedBench`, `DxFeedStress`), run against the
  local dxFeed jars (`DXFEED_LIB`, default `~/Documents/lib`; only
  dxfeed-api, qds and dxlib on the classpath).
- `scripts/run_bench.sh`, `scripts/compare.py`, `scripts/stress.sh`;
  `stress/` holds the compose stack, the Rust Dockerfile and Grafana.
- `BENCHMARK.md` holds the method, fairness rules, results and caveats.
  Keep it current when numbers change.

## Rules

- No external crates unless there is a strong reason (offline builds, zero
  dependency surface).
- Fairness first: both sides must do the same work on the same events, and
  every run must pass the exact book checks. State any deliberate
  difference in BENCHMARK.md.
- Commits: never include Claude attribution. No "Co-Authored-By: Claude"
  lines. All commits must appear fully authored by Markos Santos.
