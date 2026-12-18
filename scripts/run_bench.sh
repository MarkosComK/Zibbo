#!/usr/bin/env bash
# Runs the Zig benchmark, then replays the identical event streams through
# the real dxFeed path (OrderBookModel on an in-process LOCAL_HUB endpoint),
# and prints a side-by-side comparison.
#
#   scripts/run_bench.sh                 # full run
#   scripts/run_bench.sh --quick         # small run (args go to the Zig bench)
#   BATCH=1 scripts/run_bench.sh         # dxFeed publish batch size (default 100)
#   DXFEED_LIB=/path/to/lib scripts/run_bench.sh
#
# DXFEED_LIB must hold dxfeed-api.jar, qds.jar and dxlib.jar from a dxFeed
# distribution. Only those three go on the classpath: with the monitoring
# jars (mars.jar, qds-monitoring.jar) present, every endpoint starts MARS
# monitoring, which sends multicast traffic and adds overhead.
set -euo pipefail
cd "$(dirname "$0")/.."

DXFEED_LIB="${DXFEED_LIB:-$HOME/Documents/lib}"
BATCH="${BATCH:-100}"
FEED_DIR=zig-out/feed

echo "Building Zig (ReleaseFast)..." >&2
zig build -Doptimize=ReleaseFast

echo "Running Zig benchmark..." >&2
./zig-out/bin/orderbook-bench "$@" > results_zig.json
echo "Wrote results_zig.json" >&2

CP="$DXFEED_LIB/dxfeed-api.jar:$DXFEED_LIB/qds.jar:$DXFEED_LIB/dxlib.jar"
for jar in dxfeed-api.jar qds.jar dxlib.jar; do
    if [ ! -f "$DXFEED_LIB/$jar" ]; then
        echo "No $jar in $DXFEED_LIB - skipping the dxFeed side (set DXFEED_LIB)." >&2
        exit 0
    fi
done

echo "Dumping event streams to $FEED_DIR..." >&2
rm -rf "$FEED_DIR"
./zig-out/bin/orderbook-bench "$@" --dump-feed "$FEED_DIR"

echo "Building and running the dxFeed replay..." >&2
mkdir -p zig-out/java
javac -d zig-out/java -cp "$CP" java/DxFeedBench.java
java -Xms2g -Xmx2g -cp "zig-out/java:$CP" DxFeedBench \
    --feed "$FEED_DIR" --batch "$BATCH" --out results_java.json 2>&1 \
    | grep -vE "QDFactory|QDEndpoint" >&2 || true

echo >&2
python3 scripts/compare.py results_zig.json results_java.json
