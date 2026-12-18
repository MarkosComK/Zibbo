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

| ns per event | Zig | dxFeed total | dxFeed path only | dxFeed model share | Zig faster by |
|---|---:|---:|---:|---:|---:|
| load  | 73 | 812  | 373  | 440 | 11× |
| churn | 73 | 1809 | 1292 | 517 | 25× |
| drain | 146 | 2032 | 1552 | 481 | 14× |
| all   | 77 | 1774 | 1262 | 512 | 23× |

| Bytes per resting order | Zig logical | Zig RSS | dxFeed heap total | dxFeed model only | dxFeed hub copy |
|---:|---:|---:|---:|---:|---:|
| 1,000   | 103 | 344 | 257 | 209 | 48 |
| 10,000  | 127 | 134 | 291 | 185 | 105 |
| 100,000 | 101 | 109 | 250 | 187 | 63 |

These repeat within a few percent across runs. Publishing one event per
call (batch 1) brings dxFeed to about 2,360 ns/event, and batch 1000 is
about the same as batch 100.

### How to read the comparison

- **23× is Zig versus the whole dxFeed path, not book versus book.** About
  1,260 ns of dxFeed's 1,770 ns per event is the path: converting the event
  to a QD record, the hub storing it, and turning it back into `Order`
  objects for subscribers. The model's share is found by subtracting the two
  runs (about 510 ns), so it's approximate. Against that, the Zig book is
  **about 6–7× faster**.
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
