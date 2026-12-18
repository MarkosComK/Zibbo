// Live stress test, dxFeed side. Same open-loop schedule, batch size (64),
// event interleaving and metric names as src/stress.zig, so both show up on
// the same Grafana charts. Events go DXPublisher -> LOCAL_HUB -> OrderBookModel
// exactly as in DxFeedBench (whose Replay class this reuses).

import com.dxfeed.api.DXEndpoint;
import com.dxfeed.api.DXPublisher;
import com.dxfeed.event.IndexedEvent;
import com.dxfeed.event.market.Order;
import com.dxfeed.event.market.OrderSource;
import com.dxfeed.event.market.Scope;
import com.dxfeed.event.market.Side;
import com.dxfeed.model.market.OrderBookModel;
import com.sun.net.httpserver.HttpServer;

import java.io.OutputStream;
import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.locks.LockSupport;

public final class DxFeedStress {
    static final int BATCH = 64;
    static final long TICK_NS = 500_000_000L;
    static volatile String snapshot = "stress_up{impl=\"java\"} 1\n";

    public static void main(String[] args) throws Exception {
        Path feedDir = null;
        String schedule = "100000:25,200000:25,300000:25,500000:25,750000:25,1000000:25,2000000:25,3000000:25,5000000:25,7500000:25,10000000:25,15000000:25";
        int port = 9100;
        long startAt = 0;
        long lingerS = 15;
        for (int i = 0; i + 1 < args.length; i += 2) {
            switch (args[i]) {
                case "--feed" -> feedDir = Path.of(args[i + 1]);
                case "--schedule" -> schedule = args[i + 1];
                case "--port" -> port = Integer.parseInt(args[i + 1]);
                case "--start-at" -> startAt = Long.parseLong(args[i + 1]);
                case "--linger" -> lingerS = Long.parseLong(args[i + 1]);
                default -> throw new IllegalArgumentException("unknown option " + args[i]);
            }
        }
        if (feedDir == null) throw new IllegalArgumentException("--feed DIR is required");

        // schedule
        String[] parts = schedule.split(",");
        double[] rates = new double[parts.length];
        long[] stepEnd = new long[parts.length];
        long end = 0;
        for (int i = 0; i < parts.length; i++) {
            String[] rs = parts[i].split(":");
            rates[i] = Double.parseDouble(rs[0]);
            end += (long) (Double.parseDouble(rs[1]) * 1e9);
            stepEnd[i] = end;
        }
        long durationNs = end;

        // streams, endpoint, models
        List<DxFeedBench.Replay> books = new ArrayList<>();
        for (int i = 0; Files.exists(feedDir.resolve("SYM" + i + ".bin")); i++)
            books.add(new DxFeedBench.Replay("SYM" + i, feedDir.resolve("SYM" + i + ".bin")));
        int nBooks = books.size();
        if (nBooks == 0) throw new IllegalStateException("no SYM*.bin in " + feedDir);
        DXEndpoint endpoint = DxFeedBench.newEndpoint();
        DXPublisher pub = endpoint.getPublisher();
        OrderBookModel[] models = new OrderBookModel[nBooks];
        for (int i = 0; i < nBooks; i++) models[i] = DxFeedBench.newModel(endpoint.getFeed(), books.get(i).symbol);
        int[] cursors = new int[nBooks];
        // Stagger the books (untimed), exactly as src/stress.zig does: book b
        // starts b/n of the way into its cycle, so books don't all drain and
        // refill in lockstep.
        DxFeedBench.Publisher preroll = new DxFeedBench.Publisher(pub, 100);
        for (int b = 0; b < nBooks; b++) {
            DxFeedBench.Replay r = books.get(b);
            cursors[b] = (int) ((long) r.n * b / nBooks);
            preroll.publish(r, 0, cursors[b]);
        }
        Order[] pool = new Order[BATCH];
        for (int i = 0; i < BATCH; i++) pool[i] = new Order();
        List<Order> list = new ArrayList<>(BATCH);

        HttpServer http = HttpServer.create(new InetSocketAddress(port), 0);
        http.createContext("/metrics", ex -> {
            byte[] body = snapshot.getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().add("Content-Type", "text/plain; version=0.0.4");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        http.start();
        System.err.printf("java: %d books loaded, metrics on :%d, schedule %d steps / %ds%n",
            nBooks, port, rates.length, durationNs / 1_000_000_000L);

        while (System.currentTimeMillis() < startAt)
            Thread.sleep(Math.min(50, startAt - System.currentTimeMillis()));

        // run
        Stats st = new Stats();
        long t0 = System.nanoTime();
        double sched = 0;
        int step = 0;
        long global = 0;
        long nextTick = TICK_NS, winStart = 0, winProcessed = 0, winBusy = 0;
        long[] lat = new long[1 << 16];
        int nLat = 0;

        while (true) {
            long now = System.nanoTime() - t0;
            if (now >= durationNs) break;

            if (now >= nextTick) {
                // Offered load follows the wall clock, not this book's (possibly
                // lagging) position in the schedule.
                int wallStep = 0;
                while (wallStep + 1 < rates.length && now >= stepEnd[wallStep]) wallStep++;
                st.publish(now, now - winStart, winProcessed, winBusy, rates[wallStep],
                    Math.max(0, now - sched), wallStep, true, lat, nLat, models);
                nLat = 0;
                winStart = now;
                winProcessed = 0;
                winBusy = 0;
                nextTick = now + TICK_NS;
            }

            long schedL = (long) sched;
            if (schedL > now) {
                long gap = schedL - now;
                if (gap > 200_000) LockSupport.parkNanos(gap - 100_000);
                else Thread.onSpinWait();
                continue;
            }

            // one batch
            list.clear();
            for (int k = 0; k < BATCH; k++) {
                int b = (int) (global % nBooks);
                global++;
                DxFeedBench.Replay r = books.get(b);
                int i = cursors[b];
                Order o = pool[list.size()];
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
                if (++cursors[b] == r.n) {
                    // End of this stream's cycle: publish what we have and check
                    // the book is empty, so the same indices can be replayed.
                    pub.publishEvents(list);
                    list.clear();
                    if (models[b].getBuyOrders().size() + models[b].getSellOrders().size() != 0) st.cycleErrors++;
                    cursors[b] = 0;
                    st.cycles++;
                }
            }
            if (!list.isEmpty()) pub.publishEvents(list);
            long done = System.nanoTime() - t0;
            if (nLat == lat.length) lat = Arrays.copyOf(lat, nLat * 2);
            lat[nLat++] = Math.max(0, done - schedL);
            st.processed += BATCH;
            winProcessed += BATCH;
            winBusy += done - now;

            while (step + 1 < rates.length && sched >= stepEnd[step]) step++;
            sched += BATCH * 1e9 / rates[step];
        }

        long endNs = System.nanoTime() - t0;
        st.publish(endNs, endNs - winStart, winProcessed, winBusy, 0, Math.max(0, endNs - sched), step, false, lat, nLat, models);
        System.out.printf(Locale.ROOT, "{\"impl\":\"java\",\"processed\":%d,\"cycles\":%d,\"cycle_errors\":%d,\"lag_s\":%.3f,\"max_latency_s\":%.6f}%n",
            st.processed, st.cycles, st.cycleErrors, st.lastLagS, st.maxLatencyNs / 1e9);
        System.out.flush();
        Thread.sleep(lingerS * 1000);
        http.stop(0);
        for (OrderBookModel m : models) m.close();
        endpoint.close();
    }

    static final class Stats {
        long processed, cycles, cycleErrors, maxLatencyNs;
        double lastLagS;
        final com.sun.management.OperatingSystemMXBean os =
            (com.sun.management.OperatingSystemMXBean) ManagementFactory.getOperatingSystemMXBean();

        void publish(long now, long windowNs, long winProcessed, long winBusy, double offered, double lagNs,
                     int step, boolean running, long[] lat, int nLat, OrderBookModel[] models) {
            long p50 = 0, p99 = 0, pmax = 0;
            if (nLat > 0) {
                Arrays.sort(lat, 0, nLat);
                p50 = lat[nLat / 2];
                p99 = lat[Math.min(nLat - 1, (int) ((long) nLat * 99 / 100))];
                pmax = lat[nLat - 1];
            }
            maxLatencyNs = Math.max(maxLatencyNs, pmax);
            lastLagS = lagNs / 1e9;
            long orders = 0;
            for (OrderBookModel m : models) orders += m.getBuyOrders().size() + m.getSellOrders().size();
            long gcCount = 0, gcMs = 0;
            for (GarbageCollectorMXBean gc : ManagementFactory.getGarbageCollectorMXBeans()) {
                gcCount += Math.max(0, gc.getCollectionCount());
                gcMs += Math.max(0, gc.getCollectionTime());
            }
            var heap = ManagementFactory.getMemoryMXBean().getHeapMemoryUsage();
            double winS = Math.max(windowNs, 1) / 1e9;
            String l = "{impl=\"java\"}";
            StringBuilder sb = new StringBuilder(2048);
            line(sb, "stress_up" + l, 1);
            line(sb, "stress_running" + l, running ? 1 : 0);
            line(sb, "stress_elapsed_seconds" + l, now / 1e9);
            line(sb, "stress_step" + l, step);
            line(sb, "stress_offered_rate" + l, offered);
            line(sb, "stress_processed_total" + l, processed);
            line(sb, "stress_processed_rate" + l, winProcessed / winS);
            line(sb, "stress_lag_seconds" + l, lagNs / 1e9);
            line(sb, "stress_latency_seconds{impl=\"java\",quantile=\"0.5\"}", p50 / 1e9);
            line(sb, "stress_latency_seconds{impl=\"java\",quantile=\"0.99\"}", p99 / 1e9);
            line(sb, "stress_latency_seconds{impl=\"java\",quantile=\"1\"}", pmax / 1e9);
            line(sb, "stress_busy_ratio" + l, (double) winBusy / Math.max(windowNs, 1));
            line(sb, "stress_book_orders" + l, orders);
            line(sb, "stress_cycles_total" + l, cycles);
            line(sb, "stress_cycle_errors_total" + l, cycleErrors);
            line(sb, "process_resident_memory_bytes" + l, rssBytes());
            line(sb, "process_cpu_seconds_total" + l, os.getProcessCpuTime() / 1e9);
            line(sb, "jvm_heap_used_bytes" + l, heap.getUsed());
            line(sb, "jvm_heap_committed_bytes" + l, heap.getCommitted());
            line(sb, "jvm_gc_collections_total" + l, gcCount);
            line(sb, "jvm_gc_seconds_total" + l, gcMs / 1e3);
            snapshot = sb.toString();
        }

        static void line(StringBuilder sb, String name, double v) {
            sb.append(name).append(' ').append(String.format(Locale.ROOT, "%.9g", v)).append('\n');
        }

        static long rssBytes() {
            try {
                for (String s : Files.readAllLines(Path.of("/proc/self/status")))
                    if (s.startsWith("VmRSS:")) return Long.parseLong(s.replaceAll("[^0-9]", "")) * 1024;
            } catch (Exception ignored) { }
            return 0; // not Linux
        }
    }
}
