# Benchmark

This branch (`bench`) finishes the orderbook and the Zig benchmark without
the step-by-step teaching flow that `main` follows. `main` is still the
learning track. The end of this file compares it against the real dxFeed
`OrderBookModel`.

## Run it

```bash
zig build test --summary all          # 30 tests
scripts/run_bench.sh                  # Zig + dxFeed replay + comparison table
scripts/run_bench.sh --quick          # 2 books, 2k orders, 20k churn
./zig-out/bin/orderbook-bench --help  # all options
```

JSON goes to stdout and a readable summary goes to stderr.

## What it measures

Every book gets a seeded event stream (`src/feed.zig`), generated before any
timing starts:

1. **load**: N resting orders are added (default 10k per book).
2. **churn**: mixed events while the book stays near N (default 200k per
   book). Of the events that aren't adds: 30% cancel, 40% execute (75% of
   those fill the whole order), 10% partial, 5% replace, the rest modify.
   Prices cluster near the top of the book across 200 levels.
3. **drain**: every remaining order is cancelled or executed.

The harness runs in this order:

- **Scaling**: one book loaded with 1k, 10k and 100k orders. It records
  logical bytes per order and the RSS increase, on a fresh process, before
  anything else has touched the heap.
- **Warmup**: every stream once, results discarded.
- **Throughput pass**: no timer inside the loop, so it gives the
  nanoseconds per op and ops per second for each phase. Per-book memory
  stats are taken after load.
- **Latency pass**: every operation is timed on its own, giving
  p50/p90/p99/p99.9/max for each operation type.
- **RSS checkpoints**: start, after each scaling load, after feed
  generation (the baseline), after load, churn, drain, compact and deinit.

## Results: Apple M1 (MacBook Air, 16 GB), Zig 0.16.0, ReleaseFast

Defaults: 10 books × 10k orders, 200k churn events per book, 2.2M events in
total.

| Phase | ns/op | M ops/s |
|---|---:|---:|
| load  | 75–85 | 11.7–13.3 |
| churn | 74–81 | 12.4–13.5 |
| drain | 142–152 | 6.6–7.0 |
| all   | 78–84 | 11.9–12.9 |

| Op | p50 | p90 | p99 | p99.9 |
|---|---:|---:|---:|---:|
| add     | 42 | 84 | 125 | 208 |
| modify  | 42 | 84 | 125 | 292 |
| replace | 83 | 125 | 167 | 333 |
| execute | 42 | 84 | 125 | 334 |
| partial | 42 | 84 | 125 | 292 |
| cancel  | 42 | 84 | 125 | 375 |

| Orders in one book | Logical B/order | RSS B/order |
|---:|---:|---:|
| 1,000   | 103 | 328 |
| 10,000  | 127 | 134 |
| 100,000 | 101 | 109 |

Breakdown at 100k orders: slab 8 MB (64 B/slot, 76% full after doubling),
id_map 1.6 MB (about 17 B/order), price levels 10 KB, occupancy bitset 16 KB.

### How to read these

- **The M1 timer only ticks every 41.67 ns** (24 MHz). Per-op latency
  therefore comes in steps of 42 ns, and p50 = 42 just means "one tick".
  For an accurate mean, use the throughput ns/op. Run on Linux x86 for
  nanosecond-level percentiles.
- **Max latency (about 180–230 µs) shows up only on execute and cancel**,
  the operations that can trigger compaction. Pre-sizing the books
  (`--initial-capacity 16384`) removes growth from load (48 ns/op) but not
  these spikes, so they come from compaction or OS preemption, not slab
  growth. Not investigated further yet.
- **Drain is about 2× the cost of churn** because the book shrinks there:
  compaction and the slab/id_map shrink both run.
- **Logical B/order at 10k (127) is a doubling artifact.** 10k orders sit
  in a 16,384-slot slab (61% full). RSS is lower than logical in places,
  because slab pages that are allocated but never touched are not resident.
- **The RSS increase for 1k orders (328 B/order) is noise**: allocator and
  page granularity on a 100 KB book. Trust the 10k and 100k rows.
- The absolute RSS checkpoints include about 100 MB of pre-generated feed.
  Compare against the "feed generated" baseline. RSS doesn't drop after
  deinit because the allocator keeps freed pages for reuse.

## Changes from the original plan (CLAUDE.md)

| Plan | Here | Why |
|---|---|---|
| `slot_index: u16` | `u32` | u16 caps a book at 65,535 orders, below the 100k checkpoint |
| `free_list: []u16` | intrusive free list | a freed slot stores the next free index in its own bytes: 0 B overhead |
| `[1024]PriceLevel` fixed | growable list, tracks order `count` | no level cap, memory scales with the levels in use, per-level order counts |
| internal `ArenaAllocator` | caller passes an allocator | an arena never frees outgrown slab buffers, so doubling would leak about 2× |
| compact rebuilds id_map | two-pointer, moves only displaced orders | fewer copies and map updates; also shrinks slab/id_map when 4× oversized |
| (none) | periodic id_map rehash | std's HashMap leaves tombstones on delete and only clears them when it grows |
| ops without time | trailing `time` argument | every feed event has a timestamp; price levels keep the last update time |
| RSS Linux only | Linux + macOS (`task_info`) | real process memory numbers on the Mac too |

## Comparison with dxFeed (real `OrderBookModel`)

`java/DxFeedBench.java` replays the **identical event streams** (written by
`orderbook-bench --dump-feed`) through the real dxFeed path:

```
DXPublisher -> in-process LOCAL_HUB endpoint (QD) -> DXFeed -> OrderBookModel
```

Each Zig op becomes an `Order` event (source NTV, scope ORDER) carrying the
order's full new state. A removal is published with `REMOVE_EVENT`. Events
go out in batches of 100 (`BATCH=` to change), and listeners run on the
publishing thread, so when `publishEvents` returns the model is up to date.
The harness checks this after every phase: the model's buy/sell order counts
and total sizes must exactly match what the stream should produce, or the
run fails. A second pass sends the same events to a counting subscriber with
no model, to separate the cost of the delivery path from the model itself.

```bash
scripts/run_bench.sh            # Zig bench, feed dump, dxFeed replay, comparison table
BATCH=1 scripts/run_bench.sh    # publish one event per call
```

Needs `DXFEED_LIB` (default `~/Documents/lib`) with `dxfeed-api.jar`,
`qds.jar` and `dxlib.jar`. The monitoring jars are deliberately left off the
classpath: with them present, every endpoint starts MARS, which sends
multicast traffic and adds overhead.

### Results: Apple M1, dxFeed 3.337, Java 17.0.15 (G1, 2 GB heap), batch 100

| ns per event | Zig | dxFeed total | Zig faster by |
|---|---:|---:|---:|
| load  | 73 | 812  | 11× |
| churn | 73 | 1809 | 25× |
| drain | 146 | 2032 | 14× |
| all   | 77 | 1774 | 23× |

(For the model/path split, see the profile below. The separate "path only" run turned out unreliable.)

| Bytes per resting order | Zig logical | Zig RSS | dxFeed heap total | dxFeed model only | dxFeed hub copy |
|---:|---:|---:|---:|---:|---:|
| 1,000   | 103 | 344 | 257 | 209 | 48 |
| 10,000  | 127 | 134 | 291 | 185 | 105 |
| 100,000 | 101 | 109 | 250 | 187 | 63 |

These repeat within a few percent across runs. Publishing one event per
call (batch 1) brings dxFeed to about 2,360 ns/event, and batch 1000 is
about the same as batch 100.

### How to read the comparison

- **23× is Zig versus the whole dxFeed path, not book versus book.**
  A Java Flight Recorder profile (1 ms sampling) of the dxFeed side shows
  where its time goes. In this benchmark, with the model attached: **model
  47%, delivery path 53%** (event → QD record, hub storage and
  subscriptions, record → `Order` objects). In the live stress test: model
  73%, path 27% (QD hub 15%, delivery 4%, conversion in 3.5%). Inside the
  model, the per-order sorted tree (`CheckedTreeList`) takes about 41% and
  the per-source index (a sorted array that shifts on every removal) about
  29%. Book versus book, Zig is therefore roughly **11× faster** here
  (about 830 ns of model time per event against 77 ns).
  *Correction:* an earlier version estimated the path at about 70%, by
  subtracting a separate counting-subscriber run (the "path only" column
  in `compare.py`). That run turned out unreliable: it was much slower
  than the path's share of a normal run. Trust the profile.
- **The two books don't do the same job.** `OrderBookModel` keeps every
  order sorted individually in price-time priority, with observable lists
  and change listeners. The Zig book stores orders plus aggregated price
  levels only, so it can't list the individual orders at a price in
  priority order. That favors Zig. A fairer book-to-book comparison would
  add per-level order queues to Zig.
- **Memory:** the model alone is about 1.8× Zig per order at 100k orders
  (187 vs 101 B). With the hub's stored copy of every order it's about
  2.5× (250 B). The dxFeed figures are live heap after a forced GC; the
  JVM's own fixed overhead is not counted.
- **GC was not a factor**: no collections at all during the timed phases
  with a 2 GB heap. The gap is per-event work, not GC pauses.
- **82 of 2,199,092 events were not delivered** by dxFeed, and the final
  books still matched exactly. The feed contains 206 updates that leave an
  order's price and size unchanged. When the millisecond timestamp also
  matches the stored order, there is nothing new to deliver. Zig processes
  those updates anyway.
- Both sides are single-threaded, with no network.

## Live stress test (Grafana)

```bash
scripts/stress.sh          # builds everything, opens Grafana, ~5.5 minutes
scripts/stress.sh down     # stop Grafana/Prometheus afterwards
colima stop zibbo          # and the VM, when you're done with it
```

The Zig book (`src/stress.zig`) and the dxFeed `OrderBookModel`
(`java/DxFeedStress.java`) run **at the same time** in two containers with
**identical limits: 2 CPUs and 2 GB each, pinned to separate vCPUs** (Zig 2–3,
Java 4–5; Prometheus and Grafana on 0–1). Both run inside a dedicated colima
VM (profile `zibbo`, 6 vCPUs / 8 GB), which the script starts if needed
without changing your global Docker context.

- **Same events:** both replay the dumped streams, one event from each of
  the 10 books in turn, in batches of 64. A stream that reaches its end
  drains its book to empty, then starts again. Both sides check that the
  book really is empty at that point.
- **Staggered books:** before the clock starts, book *b* is advanced
  (untimed) to *b*/10 of the way into its cycle. Without this, all 10 books
  emptied and refilled at the same moment every ~10 s, and those cheap
  moments showed up as throughput spikes, even above the offered rate for
  a side that was behind.
- **Open-loop load:** each batch has a scheduled arrival time from a rising
  rate schedule (default 100k → 15M events/s in 25 s steps, 300 s in total;
  set `SCHEDULE=rate:secs,...` to change it). A book that keeps up sleeps
  until the next batch is due. One that can't runs flat out, and its delay
  from the schedule keeps growing instead of the load quietly slowing down.
- **Synchronised start:** both load their streams, then begin on the same
  wall-clock instant.
- **Metrics:** each side serves Prometheus metrics on :9100 (scraped every
  second): events/s, offered rate, how far behind schedule, p50/p99/max
  delay per half-second, RSS, CPU time, busy share and resting orders.
  dxFeed also reports heap and GC. Grafana (http://localhost:3000, no login)
  refreshes every second.

### Results: one full run (M1, colima VZ VM, the earlier 15 s-step schedule)

| Offered events/s | Zig processed | Zig p99 delay | dxFeed processed | dxFeed behind at end of step |
|---:|---:|---:|---:|---:|
| 100k | 100k | 0.27 ms | 100k | 0 (p99 1.1 ms) |
| 200k | 200k | 0.12 ms | 200k | 0 (p99 3.2 ms) |
| 300k | 300k | 0.07 ms | 210k | 4.9 s |
| 500k | 500k | 0.07 ms | 230k | 21 s |
| 1M | 1.0M | 0.13 ms | 220k | 93 s |
| 3M | 3.0M | 0.22 ms | | |
| 5M | 5.0M | 25 ms (at the limit) | | |
| 7.5M | 5.6M (4.5 s behind) | | | |
| 10M | 5.8M (15 s behind) | | | |

- **Where each one stops keeping up:** dxFeed at about **210–230k
  events/s**, Zig at about **5.7M events/s** (about 26× higher). Both are
  lower than in the batch benchmark (0.57M and 12.9M), likely because events
  alternate between 10 books every event (worse cache locality than
  replaying one book at a time) and because of the VM. The ratio between
  the two is about the same.
- **Memory:** Zig RSS stayed at 103–111 MB for the whole run, about 105 MB
  of which is the preloaded event stream. dxFeed RSS grew from 319 MB to
  934 MB, with up to 789 MB of heap in use, against a 1 GB heap limit.
- **CPU:** both used about 1 core, since each book is single-threaded.
  dxFeed peaked at 1.2–1.5 cores while its JIT and GC threads worked.
  GC took on average 0.2% of dxFeed's time, at most 1.4%: not what limits it.
- **Busy share while keeping up** at 100–200k events/s: Zig about 17%,
  dxFeed about 52%. That's the headroom left on each side.
- **Noise:** one short trial run showed a single 0.9 s Zig stall at 3M/s,
  which the full run did not. Treat isolated spikes as VM or host
  scheduling noise. The M1's 4 power-saving cores can still run vCPU
  threads.
