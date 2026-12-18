#!/usr/bin/env bash
# Live stress test: the Rust chain vs the dxFeed chain (publisher -> hub ->
# OrderBookModel), side by side in Grafana, each in its own container with
# the same CPU/memory limits.
#
#   scripts/stress.sh                    # ~5 minute rising-load run
#   SCHEDULE=200000:30,2000000:30 scripts/stress.sh
#   scripts/stress.sh down               # stop Grafana/Prometheus afterwards
#   NO_OPEN=1 scripts/stress.sh          # do not open the browser
#
# Needs: cargo, javac, docker + colima, and DXFEED_LIB with dxfeed-api.jar,
# qds.jar and dxlib.jar. Runs in a dedicated colima profile ("zibbo",
# 6 vCPUs / 8 GB) so it doesn't touch other Docker setups.
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE=zibbo
export DOCKER_CONTEXT="colima-$PROFILE"
export DXFEED_LIB="${DXFEED_LIB:-$HOME/Documents/lib}"
export SCHEDULE="${SCHEDULE:-100000:25,200000:25,300000:25,500000:25,750000:25,1000000:25,2000000:25,3000000:25,5000000:25,7500000:25,10000000:25,15000000:25}"
# Standalone docker-compose: the "docker compose" v5 plugin here exits mid-run.
COMPOSE=(docker-compose -f stress/docker-compose.yml)

if [ "${1:-}" = "down" ]; then
    "${COMPOSE[@]}" down
    echo "Stopped. The VM is still running; stop it with: colima stop $PROFILE"
    exit 0
fi

for jar in dxfeed-api.jar qds.jar dxlib.jar; do
    [ -f "$DXFEED_LIB/$jar" ] || { echo "No $jar in $DXFEED_LIB (set DXFEED_LIB)" >&2; exit 1; }
done

if ! colima status -p "$PROFILE" >/dev/null 2>&1; then
    echo "Starting colima profile '$PROFILE'..." >&2
    # Read/restore the global context without our DOCKER_CONTEXT override.
    prev_ctx="$(env -u DOCKER_CONTEXT docker context show 2>/dev/null || true)"
    colima start "$PROFILE" --cpu 6 --memory 8 --disk 30 --vm-type vz --mount-type virtiofs
    # colima switches the global docker context; put the user's back
    [ -n "$prev_ctx" ] && env -u DOCKER_CONTEXT docker context use "$prev_ctx" >/dev/null
fi

echo "Building..." >&2
cargo build --release --quiet
# Classic builder: the Docker Desktop buildx plugin in ~/.docker/cli-plugins
# exits 255 without a message against colima.
DOCKER_BUILDKIT=0 docker build -q -f stress/rust.Dockerfile -t zibbo-rust-stress:latest . >/dev/null 2>&1 \
    || { echo "Rust image build failed; run: DOCKER_BUILDKIT=0 docker build -f stress/rust.Dockerfile ." >&2; exit 1; }
mkdir -p out/java
javac -d out/java -cp "$DXFEED_LIB/dxfeed-api.jar:$DXFEED_LIB/qds.jar:$DXFEED_LIB/dxlib.jar" \
    java/DxFeedBench.java java/DxFeedStress.java
if [ ! -f out/feed/SYM0.bin ]; then
    ./target/release/orderbook-bench --dump-feed out/feed
fi

total_s=$(python3 -c "import sys; print(int(sum(float(p.split(':')[1]) for p in sys.argv[1].split(','))))" "$SCHEDULE")
# Pull images one by one: compose's parallel pull has failed silently here.
for img in $("${COMPOSE[@]}" config --images 2>/dev/null | grep -v zibbo-rust-stress); do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img"
done
# Compose sometimes exits non-zero with no message even when everything
# started, so check the containers instead of trusting its exit code.
up() {
    "${COMPOSE[@]}" up -d "$@" || true
    for svc in "$@"; do
        [ -n "$("${COMPOSE[@]}" ps -q --status running "$svc")" ] || { echo "$svc failed to start" >&2; exit 1; }
    done
}

echo "Starting Prometheus + Grafana (fresh Prometheus = clean charts)..." >&2
"${COMPOSE[@]}" rm -fsv rust java prometheus >/dev/null 2>&1 || true
up prometheus grafana

# Both books load their streams, then start on the same wall-clock instant.
export START_AT=$(( $(date +%s) * 1000 + 30000 ))
up rust java
url="http://localhost:3000/d/zibbo-stress?refresh=1s&from=now-6m&to=now"
echo "Grafana: $url" >&2
echo "Full screen, for recording: $url&kiosk" >&2
echo "Load starts in ~30 s and runs ${total_s} s." >&2
[ -z "${NO_OPEN:-}" ] && command -v open >/dev/null && open "$url" || true

# (docker compose wait returns immediately with this compose version)
docker wait $("${COMPOSE[@]}" ps -q rust java) >/dev/null || true
echo >&2
echo "Results (stdout of each book):" >&2
for s in rust java; do "${COMPOSE[@]}" logs --no-log-prefix "$s" 2>/dev/null | grep '^{"impl"' || true; done
echo >&2
echo "Grafana and Prometheus are still up for a look at the run. Stop them with: scripts/stress.sh down" >&2
