#!/usr/bin/env bash
# Rust vs dxFeed on identical events: builds the Rust chain, dumps the feed,
# runs both benchmarks and prints a side-by-side comparison.
#
#   scripts/run_bench.sh                 # full run (10 books x 10k orders, 200k churn each)
#   scripts/run_bench.sh --quick         # small feed (args go to the feed generator)
#   BATCH=1 scripts/run_bench.sh         # publish batch size on both sides (default 100)
#   DXFEED_LIB=/path/to/lib scripts/run_bench.sh
#
# DXFEED_LIB must hold dxfeed-api.jar, qds.jar and dxlib.jar. Only those go
# on the classpath: with the monitoring jars present, every endpoint starts
# MARS monitoring (multicast traffic, extra overhead).
set -euo pipefail
cd "$(dirname "$0")/.."

DXFEED_LIB="${DXFEED_LIB:-$HOME/Documents/lib}"
BATCH="${BATCH:-100}"
FEED_DIR=out/feed
CP="$DXFEED_LIB/dxfeed-api.jar:$DXFEED_LIB/qds.jar:$DXFEED_LIB/dxlib.jar"

echo "Building Rust (release)..." >&2
cargo build --release --quiet

echo "Generating the feed..." >&2
rm -rf "$FEED_DIR"
./target/release/orderbook-bench --dump-feed "$FEED_DIR" "$@"

echo "Running the Rust chain..." >&2
./target/release/orderbook-bench --feed "$FEED_DIR" --batch "$BATCH" --out results_rust.json

for jar in dxfeed-api.jar qds.jar dxlib.jar; do
    [ -f "$DXFEED_LIB/$jar" ] || { echo "No $jar in $DXFEED_LIB - skipping dxFeed (set DXFEED_LIB)." >&2; exit 0; }
done
echo "Running the dxFeed chain..." >&2
mkdir -p out/java
javac -d out/java -cp "$CP" java/DxFeedBench.java java/DxFeedStress.java
java -Xms2g -Xmx2g -cp "out/java:$CP" DxFeedBench --feed "$FEED_DIR" --batch "$BATCH" --out results_java.json 2>&1 \
    | grep -vE "QDFactory|QDEndpoint" >&2 || true

echo >&2
python3 scripts/compare.py results_rust.json results_java.json
