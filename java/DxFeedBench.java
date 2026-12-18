// Replays the Zig benchmark's event streams through the real dxFeed path:
//   DXPublisher -> in-process LOCAL_HUB endpoint (QD) -> DXFeed -> OrderBookModel
// and reports throughput per phase, heap per order and GC activity in the
// same JSON sections as the Zig harness.
//
// Build & run: scripts/run_bench.sh (or see BENCHMARK.md).

import com.dxfeed.api.DXEndpoint;
import com.dxfeed.api.DXFeed;
import com.dxfeed.api.DXFeedSubscription;
import com.dxfeed.api.DXPublisher;
import com.dxfeed.event.IndexedEvent;
import com.dxfeed.event.market.Order;
import com.dxfeed.event.market.OrderSource;
import com.dxfeed.event.market.Scope;
import com.dxfeed.event.market.Side;
import com.dxfeed.model.market.OrderBookModel;

import java.io.IOException;
import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

public final class DxFeedBench {
    // Op layout written by feed.zig writeStream(): 48 bytes, little-endian.
    static final int OP_SIZE = 48;
    static final int ADD = 0, MODIFY = 1, REPLACE = 2, EXECUTE = 3, PARTIAL = 4, CANCEL = 5;
    static final String[] KIND = {"add", "modify", "replace", "execute", "partial", "cancel"};
    static final long TIME_BASE_MS = 1_700_000_000_000L;
    static final double PRICE_SCALE = 1e-4; // feed prices are integers; any exact scale works

    // ------------------------------------------------------------------
    // Replay: a stream pre-resolved to full order states
    // ------------------------------------------------------------------

    /**
     * dxFeed Order events carry the full state of an order, not a delta, so
     * "modify size to X" must be published as the order's complete new state.
     * We resolve that before timing starts: every Zig op becomes either
     * "publish this state" or "remove this index", and the timed loop does no
     * lookups of its own.
     */
    static final class Replay {
        final String symbol;
        final int n, loadEnd, churnEnd;
        final long[] index;
        final double[] price, size;
        final boolean[] buy, remove;
        final long[] timeMs;
        final long[] counts = new long[KIND.length];
        /** Expected book after load/churn/drain: {buyOrders, sellOrders, buySize, sellSize}. */
        final double[][] expected = new double[3][];

        Replay(String symbol, Path file) throws IOException {
            this.symbol = symbol;
            ByteBuffer b = ByteBuffer.wrap(Files.readAllBytes(file)).order(ByteOrder.LITTLE_ENDIAN);
            byte[] magic = new byte[8];
            b.get(magic);
            if (!new String(magic, StandardCharsets.US_ASCII).equals("ZBFEED01"))
                throw new IOException(file + ": not a Zibbo feed file");
            n = Math.toIntExact(b.getLong());
            loadEnd = Math.toIntExact(b.getLong());
            churnEnd = Math.toIntExact(b.getLong());
            index = new long[n];
            price = new double[n];
            size = new double[n];
            buy = new boolean[n];
            remove = new boolean[n];
            timeMs = new long[n];

            // order_id -> {price, size, side(0 buy / 1 sell)} in feed integers
            Map<Long, long[]> live = new HashMap<>();
            for (int i = 0; i < n; i++) {
                int p = 32 + i * OP_SIZE;
                long id = b.getLong(p), opPrice = b.getLong(p + 8), opSize = b.getLong(p + 16);
                long time = b.getLong(p + 24);
                int kind = b.get(p + 40), side = b.get(p + 41);
                counts[kind]++;

                long[] st = live.get(id);
                boolean gone = false;
                switch (kind) {
                    case ADD -> { st = new long[]{opPrice, opSize, side}; live.put(id, st); }
                    case MODIFY -> st[1] = opSize;
                    case REPLACE -> { st[0] = opPrice; st[1] = opSize; }
                    case EXECUTE -> { st[1] -= opSize; gone = st[1] == 0; }
                    case PARTIAL -> { st[1] = opSize; gone = st[1] == 0; }
                    case CANCEL -> gone = true;
                    default -> throw new IOException("bad op kind " + kind);
                }
                // Per-symbol index: the low 32 bits hold the order; NTV's source id
                // goes above them. +1 keeps (int) index != 0, which OrderBookModel
                // would read as a legacy snapshot-end marker.
                long idx = (id & ((1L << 40) - 1)) + 1;
                if (idx >= (1L << 32)) throw new IOException("order index does not fit 32 bits");
                index[i] = idx;
                price[i] = st[0] * PRICE_SCALE;
                size[i] = gone ? 0 : st[1];
                buy[i] = st[2] == 0;
                remove[i] = gone;
                timeMs[i] = TIME_BASE_MS + time / 1_000_000;
                if (gone) live.remove(id);

                if (i + 1 == loadEnd) expected[0] = snapshot(live);
                if (i + 1 == churnEnd) expected[1] = snapshot(live);
            }
            if (loadEnd == 0) expected[0] = snapshot(live);
            if (churnEnd == loadEnd) expected[1] = expected[0];
            expected[2] = snapshot(live);
        }

        private static double[] snapshot(Map<Long, long[]> live) {
            double[] e = new double[4];
            for (long[] st : live.values()) {
                int s = (int) st[2];
                e[s] += 1;
                e[2 + s] += st[1];
            }
            return e;
        }

        int phaseStart(int phase) { return phase == 0 ? 0 : phase == 1 ? loadEnd : churnEnd; }
        int phaseEnd(int phase) { return phase == 0 ? loadEnd : phase == 1 ? churnEnd : n; }
    }

    // ------------------------------------------------------------------
    // Publishing
    // ------------------------------------------------------------------

    static final class Publisher {
        final DXPublisher pub;
        final int batch;
        final Order[] pool;
        final List<Order> list;

        Publisher(DXPublisher pub, int batch) {
            this.pub = pub;
            this.batch = batch;
            this.pool = new Order[batch];
            for (int i = 0; i < batch; i++) pool[i] = new Order();
            this.list = new ArrayList<>(batch);
        }

        // DXPublisher allows events to be reused once publishEvents returns,
        // so the publisher side allocates nothing per event.
        void publish(Replay r, int from, int to) {
            for (int i = from; i < to; ) {
                list.clear();
                int end = Math.min(to, i + batch);
                for (int k = 0; i < end; i++, k++) {
                    Order o = pool[k];
                    o.setEventSymbol(r.symbol);
                    o.setIndex(r.index[i]);
                    o.setSource(OrderSource.NTV);
                    o.setScope(Scope.ORDER);
                    o.setOrderSide(r.buy[i] ? Side.BUY : Side.SELL);
                    o.setPrice(r.price[i]);
                    o.setSizeAsDouble(r.size[i]);
                    o.setTime(r.timeMs[i]);
                    o.setEventFlags(r.remove[i] ? IndexedEvent.REMOVE_EVENT : 0);
                    list.add(o);
                }
                pub.publishEvents(list);
            }
        }
    }

    static DXEndpoint newEndpoint() {
        DXEndpoint e = DXEndpoint.create(DXEndpoint.Role.LOCAL_HUB);
        // Deliver to listeners on the publishing thread: no hand-off between
        // threads, and the model is up to date when publishEvents returns
        // (checked after every phase, see awaitBook).
        e.executor(Runnable::run);
        return e;
    }

    static OrderBookModel newModel(DXFeed feed, String symbol) {
        OrderBookModel m = new OrderBookModel();
        m.setSymbol(symbol);
        m.attach(feed);
        return m;
    }

    // ------------------------------------------------------------------
    // Checks and measurement helpers
    // ------------------------------------------------------------------

    static double[] bookState(OrderBookModel m) {
        double[] s = new double[4];
        for (Order o : m.getBuyOrders()) { s[0]++; s[2] += o.getSizeAsDouble(); }
        for (Order o : m.getSellOrders()) { s[1]++; s[3] += o.getSizeAsDouble(); }
        return s;
    }

    /**
     * Returns how many extra ns it took after publishing returned for the
     * model to reach the expected book (0 when delivery is synchronous).
     * Throws if it never does: the replay must be exact, not approximate.
     */
    static int lateDeliveries = 0; // checks where the model was not yet up to date

    static long awaitBook(OrderBookModel m, double[] expected, String what) throws InterruptedException {
        long t0 = System.nanoTime();
        for (int attempt = 0; ; attempt++) {
            double[] s = bookState(m);
            if (java.util.Arrays.equals(s, expected)) {
                if (attempt > 0) lateDeliveries++;
                return System.nanoTime() - t0;
            }
            if (System.nanoTime() - t0 > 10_000_000_000L)
                throw new IllegalStateException(what + ": model book " + java.util.Arrays.toString(s) +
                    " != expected " + java.util.Arrays.toString(expected));
            Thread.sleep(1);
        }
    }

    static long usedHeap() {
        for (int i = 0; i < 4; i++) {
            System.gc();
            try { Thread.sleep(30); } catch (InterruptedException ignored) {}
        }
        Runtime rt = Runtime.getRuntime();
        return rt.totalMemory() - rt.freeMemory();
    }

    static long[] gcTotals() {
        long count = 0, ms = 0;
        for (GarbageCollectorMXBean gc : ManagementFactory.getGarbageCollectorMXBeans()) {
            count += Math.max(0, gc.getCollectionCount());
            ms += Math.max(0, gc.getCollectionTime());
        }
        return new long[]{count, ms};
    }

    // ------------------------------------------------------------------
    // Benchmark
    // ------------------------------------------------------------------

    public static void main(String[] args) throws Exception {
        Path feedDir = null, out = null;
        int batch = 100;
        for (int i = 0; i < args.length; i++) {
            switch (args[i]) {
                case "--feed" -> feedDir = Path.of(args[++i]);
                case "--out" -> out = Path.of(args[++i]);
                case "--batch" -> batch = Integer.parseInt(args[++i]);
                default -> { System.err.println("unknown option " + args[i]); System.exit(2); }
            }
        }
        if (feedDir == null || out == null) {
            System.err.println("usage: DxFeedBench --feed DIR --out results_java.json [--batch N]");
            System.exit(2);
        }

        List<Replay> books = new ArrayList<>();
        for (int i = 0; Files.exists(feedDir.resolve("SYM" + i + ".bin")); i++)
            books.add(new Replay("SYM" + i, feedDir.resolve("SYM" + i + ".bin")));
        int[] scaleSizes = {1_000, 10_000, 100_000};
        List<Replay> scale = new ArrayList<>();
        for (int n : scaleSizes) scale.add(new Replay("SCALE", feedDir.resolve("scale_" + n + ".bin")));
        if (books.isEmpty()) throw new IOException("no SYM*.bin in " + feedDir);

        Json j = new Json();
        j.open();
        j.field("implementation", "java-dxfeed");
        j.key("build").open()
            .field("java_version", System.getProperty("java.version"))
            .field("vm", System.getProperty("java.vm.name"))
            .field("dxfeed_version", pkgVersion(DXEndpoint.class))
            .field("gc", gcNames())
            .field("max_heap_mb", Runtime.getRuntime().maxMemory() >> 20)
            .field("os", System.getProperty("os.name"))
            .field("arch", System.getProperty("os.arch"))
            .close();
        j.key("config").open()
            .field("num_symbols", books.size())
            .field("orders_per_symbol", books.get(0).loadEnd)
            .field("churn_ops_per_symbol", books.get(0).churnEnd - books.get(0).loadEnd)
            .field("publish_batch", batch)
            .field("path", "DXPublisher -> LOCAL_HUB endpoint -> DXFeed -> OrderBookModel")
            .close();

        // --- warmup: full replay of every stream, results discarded -------
        for (int w = 0; w < 2; w++) {
            DXEndpoint e = newEndpoint();
            Publisher p = new Publisher(e.getPublisher(), batch);
            for (Replay r : books) {
                OrderBookModel m = newModel(e.getFeed(), r.symbol);
                p.publish(r, 0, r.n);
                awaitBook(m, r.expected[2], "warmup " + r.symbol);
                m.close();
            }
            e.closeAndAwaitTermination();
        }

        // --- scaling: one book at 1k / 10k / 100k orders --------------------
        j.key("scaling").openArray();
        for (Replay r : scale) {
            // Run A: timed load, total heap of model + hub storage.
            DXEndpoint e = newEndpoint();
            Publisher p = new Publisher(e.getPublisher(), batch);
            long base = usedHeap();
            OrderBookModel m = newModel(e.getFeed(), r.symbol);
            long t0 = System.nanoTime();
            p.publish(r, 0, r.loadEnd);
            long t1 = System.nanoTime();
            awaitBook(m, r.expected[0], "scaling " + r.loadEnd);
            long total = usedHeap() - base;
            m.close();
            e.closeAndAwaitTermination();

            // Run B: same load with a second, listener-less subscription holding
            // the symbol, so closing the model frees only the model's memory.
            e = newEndpoint();
            p = new Publisher(e.getPublisher(), batch);
            DXFeedSubscription<Order> hold = e.getFeed().createSubscription(Order.class);
            hold.addSymbols(r.symbol);
            m = newModel(e.getFeed(), r.symbol);
            p.publish(r, 0, r.loadEnd);
            awaitBook(m, r.expected[0], "scaling/split " + r.loadEnd);
            long withModel = usedHeap();
            m.close();
            m = null; // let the closed model become unreachable before measuring
            long model = withModel - usedHeap();
            hold.close();
            e.closeAndAwaitTermination();

            j.openItem()
                .field("orders", r.loadEnd)
                .field("heap_bytes", total)
                .field("bytes_per_order", (double) total / r.loadEnd)
                .field("model_bytes", model)
                .field("model_bytes_per_order", (double) model / r.loadEnd)
                .field("hub_bytes_per_order", (double) (total - model) / r.loadEnd)
                .field("load_ns_per_op", (double) (t1 - t0) / r.loadEnd)
                .close();
            System.err.printf(Locale.ROOT, "  scaling %7d orders: %7.1f B/order heap (model %.1f, hub %.1f), %.1f ns/event%n",
                r.loadEnd, (double) total / r.loadEnd, (double) model / r.loadEnd,
                (double) (total - model) / r.loadEnd, (double) (t1 - t0) / r.loadEnd);
        }
        j.closeArray();

        // --- measured pass ----------------------------------------------------
        DXEndpoint e = newEndpoint();
        Publisher p = new Publisher(e.getPublisher(), batch);
        OrderBookModel[] models = new OrderBookModel[books.size()];
        for (int i = 0; i < models.length; i++) models[i] = newModel(e.getFeed(), books.get(i).symbol);
        long base = usedHeap();

        j.key("books").openArray();
        long loadNs = 0, loadOps = 0, settleNs = 0;
        long[] gcLoad = {0, 0};
        long prevHeap = base;
        for (int i = 0; i < models.length; i++) {
            Replay r = books.get(i);
            long[] g0 = gcTotals();
            long t0 = System.nanoTime();
            p.publish(r, 0, r.loadEnd);
            long t1 = System.nanoTime();
            long[] g = diff(gcTotals(), g0); // only GCs during publishing, not our forced ones
            gcLoad[0] += g[0];
            gcLoad[1] += g[1];
            settleNs += awaitBook(models[i], r.expected[0], "load " + r.symbol);
            loadNs += t1 - t0;
            loadOps += r.loadEnd;
            long heap = usedHeap();
            long bookBytes = heap - prevHeap;
            prevHeap = heap;
            j.openItem()
                .field("symbol", r.symbol)
                .field("active_orders", r.loadEnd)
                .field("heap_bytes", bookBytes)
                .field("bytes_per_order", (double) bookBytes / r.loadEnd)
                .field("load_ns_per_op", (double) (t1 - t0) / r.loadEnd)
                .close();
        }
        j.closeArray();
        long heapLoaded = usedHeap() - base;

        long[] churn = runPhase(p, books, models, 1);
        long[] drain = runPhase(p, books, models, 2);
        settleNs += churn[2] + drain[2];
        long heapDrained = usedHeap() - base;
        for (OrderBookModel m : models) m.close();
        e.closeAndAwaitTermination();

        // --- pipeline-only pass: same events, a counting subscriber instead of
        // OrderBookModel. Separates the cost of the publish/QD/delivery path
        // from the model itself, and proves no events were conflated.
        long[] pipeNs = new long[3];
        long published = 0;
        final long[] delivered = {0};
        {
            DXEndpoint pe = newEndpoint();
            Publisher pp = new Publisher(pe.getPublisher(), batch);
            DXFeedSubscription<Order> sub = pe.getFeed().createSubscription(Order.class);
            sub.addEventListener(events -> delivered[0] += events.size());
            for (Replay r : books) sub.addSymbols(r.symbol);
            delivered[0] = 0;
            for (int phase = 0; phase < 3; phase++) {
                long t0 = System.nanoTime();
                for (Replay r : books) {
                    pp.publish(r, r.phaseStart(phase), r.phaseEnd(phase));
                    published += r.phaseEnd(phase) - r.phaseStart(phase);
                }
                pipeNs[phase] = System.nanoTime() - t0;
            }
            sub.close();
            pe.closeAndAwaitTermination();
        }

        long totalOps = loadOps + churn[0] + drain[0];
        long totalNs = loadNs + churn[1] + drain[1];
        j.key("aggregate").open()
            .field("total_active_orders", loadOps)
            .field("heap_bytes_after_load", heapLoaded)
            .field("bytes_per_order", (double) heapLoaded / loadOps)
            .field("heap_bytes_after_drain", heapDrained)
            .close();
        j.key("throughput").openArray();
        throughput(j, "load", loadOps, loadNs);
        throughput(j, "churn", churn[0], churn[1]);
        throughput(j, "drain", drain[0], drain[1]);
        throughput(j, "all", totalOps, totalNs);
        j.closeArray();
        j.key("pipeline_only").openArray();
        throughput(j, "load", loadOps, pipeNs[0]);
        throughput(j, "churn", churn[0], pipeNs[1]);
        throughput(j, "drain", drain[0], pipeNs[2]);
        throughput(j, "all", totalOps, pipeNs[0] + pipeNs[1] + pipeNs[2]);
        j.closeArray();
        j.field("events_published", published);
        // Delivered counts the events the subscriber received, including the
        // initial empty-snapshot marker per symbol. Fewer than published would
        // mean QD conflated updates.
        j.field("events_delivered", delivered[0]);
        j.key("gc").open()
            .field("load_collections", gcLoad[0]).field("load_ms", gcLoad[1])
            .field("churn_collections", churn[3]).field("churn_ms", churn[4])
            .field("drain_collections", drain[3]).field("drain_ms", drain[4])
            .close();
        // true = every check right after publishEvents returned already saw the
        // exact expected book, i.e. the timed loop covers delivery into the model.
        j.field("delivery_synchronous", lateDeliveries == 0 ? "true" : "false");
        long[] kinds = new long[KIND.length];
        for (Replay r : books) for (int k = 0; k < KIND.length; k++) kinds[k] += r.counts[k];
        j.key("feed").open();
        for (int k = 0; k < KIND.length; k++) j.field("total_" + KIND[k], kinds[k]);
        j.close();
        j.close();
        Files.writeString(out, j.toString() + "\n");

        System.err.printf(Locale.ROOT, "%njava-dxfeed (batch %d): load %.1f ns/event, churn %.1f, drain %.1f, all %.1f (%.2f M events/s)%n",
            batch, (double) loadNs / loadOps, (double) churn[1] / churn[0], (double) drain[1] / drain[0],
            (double) totalNs / totalOps, totalOps * 1e3 / totalNs);
        System.err.printf(Locale.ROOT, "pipeline only (no model): all %.1f ns/event; delivered %d of %d published events%n",
            (double) (pipeNs[0] + pipeNs[1] + pipeNs[2]) / totalOps, delivered[0], published);
        System.err.printf(Locale.ROOT, "heap after load: %.1f B/order; GC during churn: %d collections, %d ms; wrote %s%n",
            (double) heapLoaded / loadOps, churn[3], churn[4], out);
    }

    /** Returns {ops, ns, settle_ns, gc_count, gc_ms}. */
    static long[] runPhase(Publisher p, List<Replay> books, OrderBookModel[] models, int phase) throws InterruptedException {
        long ops = 0;
        long[] gc0 = gcTotals();
        long t0 = System.nanoTime();
        for (Replay r : books) {
            p.publish(r, r.phaseStart(phase), r.phaseEnd(phase));
            ops += r.phaseEnd(phase) - r.phaseStart(phase);
        }
        long ns = System.nanoTime() - t0;
        long[] gc = diff(gcTotals(), gc0);
        long settle = 0;
        for (int i = 0; i < models.length; i++)
            settle += awaitBook(models[i], books.get(i).expected[phase], "phase " + phase + " " + books.get(i).symbol);
        return new long[]{ops, ns, settle, gc[0], gc[1]};
    }

    static long[] diff(long[] a, long[] b) { return new long[]{a[0] - b[0], a[1] - b[1]}; }

    static void throughput(Json j, String phase, long ops, long ns) {
        j.openItem()
            .field("phase", phase)
            .field("ops", ops)
            .field("elapsed_ns", ns)
            .field("ops_per_sec", ns == 0 ? 0 : ops * 1e9 / ns)
            .field("ns_per_op", ops == 0 ? 0 : (double) ns / ops)
            .close();
    }

    static String pkgVersion(Class<?> c) {
        String v = c.getPackage().getImplementationVersion();
        return v == null ? "unknown" : v;
    }

    static String gcNames() {
        StringBuilder sb = new StringBuilder();
        for (GarbageCollectorMXBean gc : ManagementFactory.getGarbageCollectorMXBeans()) {
            if (sb.length() > 0) sb.append(", ");
            sb.append(gc.getName());
        }
        return sb.toString();
    }

    /** Minimal JSON writer (no dependencies). */
    static final class Json {
        private final StringBuilder sb = new StringBuilder();
        private final ArrayList<Boolean> first = new ArrayList<>();
        private int depth() { return first.size(); }
        private void sep() {
            if (depth() == 0) return;
            if (!first.get(depth() - 1)) sb.append(',');
            first.set(depth() - 1, false);
            sb.append('\n').append("  ".repeat(depth()));
        }
        Json open() { sb.append('{'); first.add(true); return this; }
        Json openArray() { sb.append('['); first.add(true); return this; }
        Json openItem() { sep(); return open(); }
        Json close() { first.remove(depth() - 1); sb.append('\n').append("  ".repeat(depth())).append('}'); return this; }
        Json closeArray() { first.remove(depth() - 1); sb.append('\n').append("  ".repeat(depth())).append(']'); return this; }
        Json key(String k) { sep(); sb.append('"').append(k).append("\": "); return this; }
        Json field(String k, String v) { key(k); sb.append('"').append(v.replace("\\", "\\\\").replace("\"", "\\\"")).append('"'); return this; }
        Json field(String k, long v) { key(k); sb.append(v); return this; }
        Json field(String k, double v) { key(k); sb.append(String.format(Locale.ROOT, "%.4f", v)); return this; }
        @Override public String toString() { return sb.toString(); }
    }
}
