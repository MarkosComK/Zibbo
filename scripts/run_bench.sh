#!/usr/bin/env bash
# Builds the Zig orderbook in ReleaseFast, runs the benchmark, and writes
# results_zig.json. Extra arguments go to the benchmark, e.g.:
#   scripts/run_bench.sh --quick
#   scripts/run_bench.sh --symbols 20 --churn 1000000
#
# The Java/dxFeed side will be added here once we decide how to drive the
# real QD orderbook (see BENCHMARK.md).
set -euo pipefail
cd "$(dirname "$0")/.."

echo "Building Zig (ReleaseFast)..." >&2
zig build -Doptimize=ReleaseFast

echo "Running Zig benchmark..." >&2
./zig-out/bin/orderbook-bench "$@" > results_zig.json
echo "Wrote results_zig.json" >&2
