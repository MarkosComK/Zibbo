# Rust vs dxFeed (Java): the whole order book chain

This branch (`rust`) compares **complete components**, not one piece
against a full pipeline. Both sides run the same chain on the same events:

| Layer | Rust (`src/`) | dxFeed (Java) |
|---|---|---|
| Publish a batch of events | `Hub::publish` | `DXPublisher.publishEvents` |
| Event → record | `record::encode` (packed flags, compact decimals) | `OrderDelegate.putEvent` |
| Hub: storage per symbol, drop no-op updates, subscriptions, per-subscriber buffers | `hub.rs` | QD `Collector` (History contract) |
| Record → event, deliver to listeners | `record::decode`, listener | `DXFeedImpl` event delivery |
| Order book model: snapshot/tx handling, per-source index, price-time book | `model.rs` | `OrderBookModel` |

The Zig implementation (book only, with its own benchmarks and the earlier
Zig vs dxFeed results) is frozen on the `bench` branch.

## Fairness rules

- **Same events:** `orderbook-bench --dump-feed` writes the streams once,
  and both sides replay the identical files.
- **Same payload:** the Rust `Order` has the same fields as dxFeed's,
  including the packed `flags` word, and is the same size (136 bytes; a
  symbol handle is one pointer, like a compressed JVM reference). The hub
  record keeps the fields of QD's default dxFeed scheme (48 bytes), with
  decimals packed into 32-bit ints.
- **Same work per event:** conversion both ways, storage of the latest
  record per order, dropping removals of unknown orders and unchanged
  updates, a copy per subscriber, delivery, then the model. Removing a
  symbol's last subscriber frees its storage on both sides.
- **Same harness:** identical warmup (2 full replays), publish batches of
  100, single-threaded synchronous delivery (the Java endpoint runs
  listeners on the publishing thread), and an exact check after every
  phase: each model's order counts and total sizes must equal what the
  stream produces, or the run fails.
- **Deliberate differences, stated:** the data structures differ. Java
  keeps each side as a balanced tree of orders and each source's index as
  a sorted array. Rust keeps price levels with time-ordered queues (sort
  keys inline), a compact id hash table, and chunked storage. Both give
  the same ordered per-order view. The Rust build uses `target-cpu=native`,
  as the JVM's JIT also uses the host's instruction set. QD drops slightly
  more unchanged updates than the Rust hub (84 vs 11 of 2.2M), because
  their notion of "unchanged" differs in timestamp precision. Both books
  still match exactly.

## Run it

```bash
cargo test --release            # unit tests
scripts/run_bench.sh            # Rust + dxFeed batch benchmark, comparison table
scripts/stress.sh               # live stress test in Grafana (see below)
```

Needs `DXFEED_LIB` (default `~/Documents/lib`) with `dxfeed-api.jar`,
`qds.jar` and `dxlib.jar`. Only those three go on the classpath. The
monitoring jars would start MARS, which sends multicast traffic.

## Batch benchmark: Apple M1, Rust 1.87, dxFeed 3.337 on Java 17 (G1, 2 GB heap)

10 books × 10k orders, 200k churn events per book, 2.2M events.

| ns per event, whole chain | Rust | dxFeed | Rust faster by |
|---|---:|---:|---:|
| load  | 104 | 843  | 8× |
| churn | 209 | 2124 | 10× |
| drain | 206 | 2067 | 10× |
| **all** | **204** | **2063** | **10×** |

| Live heap per resting order | Rust total | Rust model | Rust hub | dxFeed total | dxFeed model | dxFeed hub |
|---:|---:|---:|---:|---:|---:|---:|
| 1,000   | 317 | 245 | 72 | 257 | 209 | 48 |
| 10,000  | 248 | 190 | 57 | 291 | 185 | 105 |
| 100,000 | 235 | 182 | 54 | 250 | 187 | 63 |

### What this says

- **Speed: about 10× for the same full chain.** No garbage collection ran
  during the timed phases, so this is per-event work, not GC pauses.
- **Live data: about even.** dxFeed's Java objects are already lean (packed
  flags, 4-byte compressed references), and Rust carries the same fields.
  The first Rust version actually used *more* memory than Java (about
  300 B/order) until its growable arrays were replaced with chunked storage
  and compact tables. Rust has no automatic advantage on live data; it has
  to be designed in. At 1k orders Rust is higher, because storage is
  allocated in 256-entry chunks.
- **Where memory really differs is the process under load.** In the stress
  test below, the JVM's resident memory grows to about 0.9 GB, while Rust's
  stays at about 90 MB including the preloaded event streams. That gap is
  garbage-collector headroom (the JVM grows its heap toward `-Xmx` when
  allocation is high) and the runtime itself, not live data. Whether Java
  could run in much less memory at the same throughput, for example with a
  smaller `-Xmx`, is the next thing to measure before using this in a cost
  argument.

### Where dxFeed's time goes (JFR profile, 1 ms sampling)

| | batch benchmark | stress test |
|---|---:|---:|
| `OrderBookModel` | 47% | 73% |
| ↳ per-order sorted tree (`CheckedTreeList`) | | 41% |
| ↳ per-source index (sorted array, shifts on removal) | | 29% |
| hub (QD storage and subscriptions) | 53% total path | 15% |
| conversions + delivery | | 7.5% |

Part of the gap is data-structure choice that Java could fix too. The index
array, for example, shifts on every removal, so it gets slower as books
grow.

## Live stress test (Grafana)

```bash
scripts/stress.sh          # builds everything, opens Grafana, ~5.5 minutes
scripts/stress.sh down     # stop Grafana/Prometheus afterwards
colima stop zibbo          # and the VM
```

Both chains run **at the same time** in containers with identical limits
(2 CPUs, 2 GB each, pinned to separate vCPUs) inside a dedicated colima VM
(profile `zibbo`, 6 vCPUs / 8 GB). Same open-loop rising schedule (100k →
15M events/s, 25 s steps), batches of 64 interleaved across the 10 books,
staggered book cycles, synchronised start, Prometheus every second and
Grafana refreshing every second. The script uses the standalone
`docker-compose` and the classic Docker builder, because the Docker Desktop
plugins in `~/.docker/cli-plugins` exit 255 without a message against colima.

**Trial run (40 s, M1):** Rust kept up at 200k events/s and peaked at about
1.1M/s when overloaded, with RSS flat at about 90 MB. dxFeed fell behind
at 200k/s (about 175–180k/s), with RSS growing from 346 MB to 882 MB.
Both books emptied correctly at every cycle end.

**Caveat, contention on a laptop:** alone, the Rust container handles
about 1.8–2.1M events/s on this interleaved workload, close to native
(1.95M/s). Running next to the Java container drops it to about 1.1M/s,
while Java loses about 10%. The M1 has 4 performance cores behind the VM's
6 vCPUs, so the two compete for cores, cache and memory bandwidth, and the
memory-heavy Rust loop suffers more. The simultaneous run therefore
*understates* Rust's lead. Dedicated server cores would reduce this. The
interleaved stress workload is also slower than the batch benchmark on both
sides, because every event touches a different book and each batch fans out
to 10 models.
