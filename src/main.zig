const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const memory = @import("memory.zig");
const feed = @import("feed.zig");
const OrderBook = @import("orderbook.zig").OrderBook;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const FeedConfig = feed.FeedConfig;
const OpKind = feed.OpKind;

// ----------------------------------------------------------------------
// Report shape (serialized as JSON to stdout)
// ----------------------------------------------------------------------

const BookResult = struct {
    symbol: []const u8,
    active_orders: usize,
    slab_capacity_bytes: usize,
    slab_used_bytes: usize,
    id_map_bytes: usize,
    occupied_bits_bytes: usize,
    price_index_bytes: usize,
    total_logical_bytes: usize,
    rss_kb: ?usize,
    bytes_per_order: f64,
    utilization_pct: f64,
    price_levels: usize,
    load_ns_per_op: f64,
};

const Aggregate = struct {
    total_active_orders: usize,
    total_logical_bytes: usize,
    total_rss_kb: ?usize,
    bytes_per_order: f64,
    avg_utilization_pct: f64,
};

const ScalePoint = struct {
    orders: usize,
    total_logical_bytes: usize,
    slab_capacity_bytes: usize,
    id_map_bytes: usize,
    price_index_bytes: usize,
    bytes_per_order: f64,
    rss_delta_kb: ?usize,
    rss_bytes_per_order: ?f64,
    load_ns_per_op: f64,
};

const Throughput = struct {
    phase: []const u8,
    ops: u64,
    elapsed_ns: u64,
    ops_per_sec: f64,
    ns_per_op: f64,
};

const Latency = struct {
    op: []const u8,
    count: u64,
    mean_ns: f64,
    p50_ns: u64,
    p90_ns: u64,
    p99_ns: u64,
    p999_ns: u64,
    max_ns: u64,
};

const Checkpoint = struct {
    label: []const u8,
    rss_kb: ?usize,
    footprint_kb: ?usize,
};

const Report = struct {
    implementation: []const u8 = "zig",
    build: struct {
        zig_version: []const u8,
        optimize: []const u8,
        os: []const u8,
        arch: []const u8,
    },
    config: struct {
        num_symbols: usize,
        orders_per_symbol: usize,
        churn_ops_per_symbol: usize,
        price_levels: usize,
        initial_capacity: usize,
        seed: u64,
    },
    timer: struct {
        resolution_ns: u64,
        overhead_ns: u64,
    },
    books: []const BookResult,
    aggregate: Aggregate,
    scaling: []const ScalePoint,
    throughput: []const Throughput,
    latency: []const Latency,
    checkpoints: []const Checkpoint,
    feed: feed.FeedStats,
};

// ----------------------------------------------------------------------
// Harness
// ----------------------------------------------------------------------

const Options = struct {
    cfg: FeedConfig = .{},
    initial_capacity: usize = 16,
    dump_dir: ?[]const u8 = null,
    latency: bool = true,
    pretty: bool = true,
};

const usage =
    \\usage: orderbook-bench [options] > results_zig.json
    \\
    \\  --symbols N     books to run (default 10)
    \\  --orders N      resting orders loaded per book (default 10000)
    \\  --churn N       mixed events per book after load (default 200000)
    \\  --levels N      distinct prices per book (default 200)
    \\  --seed N        feed seed (default 42)
    \\  --initial-capacity N  slots each book pre-allocates (default 16, so
    \\                  growth is part of what's measured)
    \\  --quick         small run: 2 books, 2000 orders, 20000 churn
    \\  --dump-feed DIR write every book's event stream (and the scaling
    \\                  streams) to DIR as binary files, then exit
    \\  --no-latency    skip the per-op latency pass
    \\  --compact-json  minified JSON
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const opts = parseArgs(init.minimal.args) catch |err| {
        std.debug.print("{s}\nerror: {t}\n", .{ usage, err });
        std.process.exit(2);
    } orelse {
        std.debug.print("{s}", .{usage});
        return;
    };
    const cfg = opts.cfg;

    if (opts.dump_dir) |dir| return dumpFeed(gpa, io, cfg, dir);

    if (builtin.mode != .ReleaseFast)
        std.debug.print("warning: {t} build - use `zig build -Doptimize=ReleaseFast` for real numbers\n", .{builtin.mode});

    var b: Bench = .{ .gpa = gpa, .arena = arena, .io = io, .initial_capacity = opts.initial_capacity };
    try b.checkpoint("start");

    const timer_overhead = b.calibrateTimer();
    const timer_res: u64 = if (Io.Clock.awake.resolution(io)) |d| @intCast(d.nanoseconds) else |_| 0;

    // --- memory scaling: one book at 1k / 10k / 100k orders ---------------
    var scaling: std.ArrayList(ScalePoint) = .empty;
    for (scaling_sizes) |n| {
        var s = try feed.generate(gpa, scalingConfig(cfg, n), 0);
        defer s.deinit(gpa);

        const rss0 = rssKb();
        var book = try OrderBook.init(gpa, "SCALE", 16);
        defer book.deinit();
        const t0 = b.now();
        for (s.phase(.load)) |op| try feed.apply(&book, op);
        const t1 = b.now();
        const rss1 = rssKb();
        try b.checkpoint(try std.fmt.allocPrint(arena, "scaling: after loading {d} orders", .{n}));

        const st = book.getMemoryStats();
        const delta = subOpt(rss1, rss0);
        try scaling.append(arena, .{
            .orders = n,
            .total_logical_bytes = st.total_logical_bytes,
            .slab_capacity_bytes = st.slab_capacity_bytes,
            .id_map_bytes = st.id_map_bytes,
            .price_index_bytes = st.price_index_bytes,
            .bytes_per_order = div(st.total_logical_bytes, n),
            .rss_delta_kb = delta,
            .rss_bytes_per_order = if (delta) |d| div(d * 1024, n) else null,
            .load_ns_per_op = div(t1 - t0, n),
        });
    }

    // --- feed generation (not timed) ----------------------------------------
    const streams = try arena.alloc(feed.Stream, cfg.num_symbols);
    var fstats: feed.FeedStats = .{};
    for (streams, 0..) |*s, i| {
        s.* = try feed.generate(gpa, cfg, i);
        fstats.addCounts(s.counts);
    }
    defer for (streams) |*s| s.deinit(gpa);
    const symbols = try arena.alloc([]const u8, cfg.num_symbols);
    for (symbols, 0..) |*sym, i| sym.* = try std.fmt.allocPrint(arena, "SYM{d}", .{i});
    try b.checkpoint("feed generated (baseline for book checkpoints)");

    // --- warmup ------------------------------------------------------------
    for (streams, symbols) |s, sym| {
        var book = try OrderBook.init(gpa, sym, b.initial_capacity);
        defer book.deinit();
        for (s.ops) |op| try feed.apply(&book, op);
    }

    // --- throughput pass (no per-op timers) -------------------------------
    const books = try arena.alloc(OrderBook, cfg.num_symbols);
    for (books, symbols) |*bk, sym| bk.* = try OrderBook.init(gpa, sym, b.initial_capacity);
    var books_live = true;
    defer if (books_live) for (books) |*bk| bk.deinit();
    try b.checkpoint("books initialized");

    const results = try arena.alloc(BookResult, cfg.num_symbols);
    var load_ns: u64 = 0;
    var load_ops: u64 = 0;
    for (books, streams, results) |*bk, s, *res| {
        const ops = s.phase(.load);
        const rss0 = rssKb();
        const t0 = b.now();
        for (ops) |op| try feed.apply(bk, op);
        const t1 = b.now();
        const rss1 = rssKb();
        load_ns += t1 - t0;
        load_ops += ops.len;

        const st = bk.getMemoryStats();
        res.* = .{
            .symbol = bk.symbol,
            .active_orders = st.active_orders,
            .slab_capacity_bytes = st.slab_capacity_bytes,
            .slab_used_bytes = st.slab_used_bytes,
            .id_map_bytes = st.id_map_bytes,
            .occupied_bits_bytes = st.occupied_bits_bytes,
            .price_index_bytes = st.price_index_bytes,
            .total_logical_bytes = st.total_logical_bytes,
            .rss_kb = subOpt(rss1, rss0),
            .bytes_per_order = div(st.total_logical_bytes, st.active_orders),
            .utilization_pct = st.utilization_pct,
            .price_levels = bk.bids.count() + bk.asks.count(),
            .load_ns_per_op = div(t1 - t0, ops.len),
        };
    }
    try b.checkpoint("after load (all books)");

    const churn = b.runPhase(books, streams, .churn);
    try b.checkpoint("after churn");
    const drain = b.runPhase(books, streams, .drain);
    try b.checkpoint("after drain (all orders executed/cancelled)");
    for (books) |*bk| bk.compact();
    try b.checkpoint("after compact");
    for (books) |bk| {
        fstats.compactions += bk.compactions;
        fstats.map_rehashes += bk.map_rehashes;
    }
    for (books) |*bk| bk.deinit();
    books_live = false;
    try b.checkpoint("after deinit");

    const total_ops = load_ops + churn.ops + drain.ops;
    const total_ns = load_ns + churn.ns + drain.ns;
    const throughput = [_]Throughput{
        mkThroughput("load", load_ops, load_ns),
        mkThroughput("churn", churn.ops, churn.ns),
        mkThroughput("drain", drain.ops, drain.ns),
        mkThroughput("all", total_ops, total_ns),
    };

    // --- latency pass (every op individually timed) -----------------------
    const latency: []const Latency = if (opts.latency) try b.latencyPass(streams, symbols) else &.{};

    // --- aggregate & output --------------------------------------------------
    var agg: Aggregate = .{ .total_active_orders = 0, .total_logical_bytes = 0, .total_rss_kb = 0, .bytes_per_order = 0, .avg_utilization_pct = 0 };
    for (results) |r| {
        agg.total_active_orders += r.active_orders;
        agg.total_logical_bytes += r.total_logical_bytes;
        agg.avg_utilization_pct += r.utilization_pct;
        agg.total_rss_kb = if (agg.total_rss_kb != null and r.rss_kb != null) agg.total_rss_kb.? + r.rss_kb.? else null;
    }
    agg.bytes_per_order = div(agg.total_logical_bytes, agg.total_active_orders);
    agg.avg_utilization_pct = if (results.len == 0) 0 else agg.avg_utilization_pct / @as(f64, @floatFromInt(results.len));

    const report: Report = .{
        .build = .{
            .zig_version = builtin.zig_version_string,
            .optimize = @tagName(builtin.mode),
            .os = @tagName(builtin.os.tag),
            .arch = @tagName(builtin.cpu.arch),
        },
        .config = .{
            .num_symbols = cfg.num_symbols,
            .orders_per_symbol = cfg.orders_per_symbol,
            .churn_ops_per_symbol = cfg.churn_ops,
            .price_levels = cfg.price_levels,
            .initial_capacity = opts.initial_capacity,
            .seed = cfg.seed,
        },
        .timer = .{ .resolution_ns = timer_res, .overhead_ns = timer_overhead },
        .books = results,
        .aggregate = agg,
        .scaling = scaling.items,
        .throughput = &throughput,
        .latency = latency,
        .checkpoints = b.checkpoints.items,
        .feed = fstats,
    };

    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &stdout.interface;
    try std.json.Stringify.value(report, .{ .whitespace = if (opts.pretty) .indent_2 else .minified }, w);
    try w.writeByte('\n');
    try w.flush();

    printSummary(report);
}

const scaling_sizes = [_]usize{ 1_000, 10_000, 100_000 };

fn scalingConfig(cfg: FeedConfig, n: usize) FeedConfig {
    var c = cfg;
    c.orders_per_symbol = n;
    c.churn_ops = 0;
    return c;
}

// Writes exactly the streams the benchmark replays: SYM{i}.bin per book and
// scale_{n}.bin for the scaling loads, so another implementation can replay
// the identical events.
fn dumpFeed(gpa: Allocator, io: Io, cfg: FeedConfig, path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, path);
    var dir = try cwd.openDir(io, path, .{});
    defer dir.close(io);
    var name_buf: [64]u8 = undefined;
    var total: usize = 0;
    for (0..cfg.num_symbols) |i| {
        var s = try feed.generate(gpa, cfg, i);
        defer s.deinit(gpa);
        try feed.writeStream(io, dir, try std.fmt.bufPrint(&name_buf, "SYM{d}.bin", .{i}), s);
        total += s.ops.len;
    }
    for (scaling_sizes) |n| {
        var s = try feed.generate(gpa, scalingConfig(cfg, n), 0);
        defer s.deinit(gpa);
        try feed.writeStream(io, dir, try std.fmt.bufPrint(&name_buf, "scale_{d}.bin", .{n}), s);
    }
    std.debug.print("wrote {d} books ({d} events) + {d} scaling streams to {s}\n", .{ cfg.num_symbols, total, scaling_sizes.len, path });
}

const Bench = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    initial_capacity: usize,
    checkpoints: std.ArrayList(Checkpoint) = .empty,

    inline fn now(b: *const Bench) u64 {
        return @intCast(Io.Timestamp.now(b.io, .awake).toNanoseconds());
    }

    fn checkpoint(b: *Bench, label: []const u8) !void {
        try b.checkpoints.append(b.arena, .{
            .label = label,
            .rss_kb = rssKb(),
            .footprint_kb = memory.readFootprintKb() catch null,
        });
    }

    // Median cost of one back-to-back pair of clock reads.
    fn calibrateTimer(b: *const Bench) u64 {
        var samples: [10_001]u64 = undefined;
        for (&samples) |*s| {
            const a = b.now();
            const c = b.now();
            s.* = c - a;
        }
        std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
        return samples[samples.len / 2];
    }

    const PhaseResult = struct { ops: u64, ns: u64 };

    fn runPhase(b: *const Bench, books: []OrderBook, streams: []const feed.Stream, p: feed.Phase) PhaseResult {
        var ops: u64 = 0;
        const t0 = b.now();
        for (books, streams) |*bk, s| {
            const phase_ops = s.phase(p);
            for (phase_ops) |op| feed.apply(bk, op) catch |err| std.debug.panic("{t} applying {t} to order {d}", .{ err, op.kind, op.order_id });
            ops += phase_ops.len;
        }
        return .{ .ops = ops, .ns = b.now() - t0 };
    }

    fn latencyPass(b: *Bench, streams: []const feed.Stream, symbols: []const []const u8) ![]const Latency {
        var per_kind: [feed.op_kind_count]std.ArrayList(u32) = @splat(.empty);
        defer for (&per_kind) |*l| l.deinit(b.gpa);
        var kind_totals: [feed.op_kind_count]usize = @splat(0);
        for (streams) |s| for (s.counts, 0..) |c, k| {
            kind_totals[k] += c;
        };
        var total: usize = 0;
        for (&per_kind, kind_totals) |*l, c| {
            try l.ensureTotalCapacity(b.gpa, c);
            total += c;
        }

        for (streams, symbols) |s, sym| {
            var book = try OrderBook.init(b.gpa, sym, b.initial_capacity);
            defer book.deinit();
            for (s.ops) |op| {
                const t0 = b.now();
                try feed.apply(&book, op);
                const t1 = b.now();
                per_kind[@intFromEnum(op.kind)].appendAssumeCapacity(@intCast(@min(t1 - t0, std.math.maxInt(u32))));
            }
        }

        var out: std.ArrayList(Latency) = .empty;
        var all = try b.gpa.alloc(u32, total);
        defer b.gpa.free(all);
        var n: usize = 0;
        for (&per_kind, 0..) |*l, k| {
            if (l.items.len == 0) continue;
            @memcpy(all[n..][0..l.items.len], l.items);
            n += l.items.len;
            try out.append(b.arena, summarize(@tagName(@as(OpKind, @enumFromInt(k))), l.items));
        }
        try out.append(b.arena, summarize("all", all[0..n]));
        return out.items;
    }
};

fn summarize(name: []const u8, samples: []u32) Latency {
    std.mem.sort(u32, samples, {}, std.sort.asc(u32));
    var sum: u64 = 0;
    for (samples) |s| sum += s;
    const pct = struct {
        fn at(s: []const u32, q: f64) u64 {
            const i: usize = @intFromFloat(q * @as(f64, @floatFromInt(s.len)));
            return s[@min(i, s.len - 1)];
        }
    }.at;
    return .{
        .op = name,
        .count = samples.len,
        .mean_ns = div(sum, samples.len),
        .p50_ns = pct(samples, 0.50),
        .p90_ns = pct(samples, 0.90),
        .p99_ns = pct(samples, 0.99),
        .p999_ns = pct(samples, 0.999),
        .max_ns = samples[samples.len - 1],
    };
}

fn mkThroughput(phase: []const u8, ops: u64, ns: u64) Throughput {
    return .{
        .phase = phase,
        .ops = ops,
        .elapsed_ns = ns,
        .ops_per_sec = if (ns == 0) 0 else @as(f64, @floatFromInt(ops)) * 1e9 / @as(f64, @floatFromInt(ns)),
        .ns_per_op = div(ns, ops),
    };
}

fn rssKb() ?usize {
    return memory.readRssKb() catch null;
}

fn subOpt(a: ?usize, b: ?usize) ?usize {
    const x = a orelse return null;
    const y = b orelse return null;
    return if (x > y) x - y else 0;
}

fn div(a: anytype, b: anytype) f64 {
    if (b == 0) return 0;
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b));
}

fn parseArgs(args: std.process.Args) !?Options {
    var o: Options = .{};
    var it = args.iterate();
    _ = it.skip();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
        if (std.mem.eql(u8, arg, "--quick")) {
            o.cfg.num_symbols = 2;
            o.cfg.orders_per_symbol = 2_000;
            o.cfg.churn_ops = 20_000;
        } else if (std.mem.eql(u8, arg, "--no-latency")) {
            o.latency = false;
        } else if (std.mem.eql(u8, arg, "--compact-json")) {
            o.pretty = false;
        } else if (std.mem.eql(u8, arg, "--dump-feed")) {
            o.dump_dir = it.next() orelse return error.MissingValue;
        } else {
            const val = it.next() orelse return error.MissingValue;
            const n = try std.fmt.parseInt(u64, val, 10);
            if (std.mem.eql(u8, arg, "--symbols")) {
                o.cfg.num_symbols = n;
            } else if (std.mem.eql(u8, arg, "--orders")) {
                o.cfg.orders_per_symbol = n;
            } else if (std.mem.eql(u8, arg, "--churn")) {
                o.cfg.churn_ops = n;
            } else if (std.mem.eql(u8, arg, "--levels")) {
                o.cfg.price_levels = n;
            } else if (std.mem.eql(u8, arg, "--seed")) {
                o.cfg.seed = n;
            } else if (std.mem.eql(u8, arg, "--initial-capacity")) {
                o.initial_capacity = n;
            } else return error.UnknownOption;
        }
    }
    if (o.cfg.num_symbols == 0 or o.cfg.orders_per_symbol == 0) return error.ZeroSize;
    return o;
}

fn printSummary(r: Report) void {
    const p = std.debug.print;
    p("\n== orderbook-bench ({s}, {s}-{s}, zig {s}) ==\n", .{ r.build.optimize, r.build.os, r.build.arch, r.build.zig_version });
    p("{d} books x {d} orders, {d} churn events/book, {d} price levels\n\n", .{ r.config.num_symbols, r.config.orders_per_symbol, r.config.churn_ops_per_symbol, r.config.price_levels });

    p("memory per order (one book, logical | RSS delta):\n", .{});
    for (r.scaling) |s| {
        p("  {d:>7} orders  {d:>7.1} B/order", .{ s.orders, s.bytes_per_order });
        if (s.rss_bytes_per_order) |x| p("  | {d:>7.1} B/order", .{x});
        p("   (slab {d} KB, id_map {d} KB, levels {d} KB)\n", .{ s.slab_capacity_bytes / 1024, s.id_map_bytes / 1024, s.price_index_bytes / 1024 });
    }
    p("  all books loaded: {d:.1} B/order logical, {d:.0}% slab utilization\n\n", .{ r.aggregate.bytes_per_order, r.aggregate.avg_utilization_pct * 100 });

    p("throughput:\n", .{});
    for (r.throughput) |t| p("  {s:<6} {d:>10} ops  {d:>7.1} ns/op  {d:>7.2} M ops/s\n", .{ t.phase, t.ops, t.ns_per_op, t.ops_per_sec / 1e6 });

    if (r.latency.len > 0) {
        p("\nlatency per op (ns; timer resolution {d}, overhead {d} included):\n", .{ r.timer.resolution_ns, r.timer.overhead_ns });
        p("  {s:<8} {s:>9} {s:>7} {s:>6} {s:>6} {s:>6} {s:>7} {s:>8}\n", .{ "op", "count", "mean", "p50", "p90", "p99", "p99.9", "max" });
        for (r.latency) |l| p("  {s:<8} {d:>9} {d:>7.1} {d:>6} {d:>6} {d:>6} {d:>7} {d:>8}\n", .{ l.op, l.count, l.mean_ns, l.p50_ns, l.p90_ns, l.p99_ns, l.p999_ns, l.max_ns });
    }

    p("\nRSS checkpoints (KB):\n", .{});
    for (r.checkpoints) |c| {
        if (c.rss_kb) |kb| p("  {d:>8}  {s}\n", .{ kb, c.label }) else p("       n/a  {s}\n", .{c.label});
    }
    p("\ncompactions {d}, id_map rehashes {d}\n", .{ r.feed.compactions, r.feed.map_rehashes });
}

// Zig only collects tests from files reachable via @import from the root
// file passed to `zig test`/`addTest`.
test {
    _ = @import("types.zig");
    _ = @import("price_index.zig");
    _ = @import("memory.zig");
    _ = @import("orderbook.zig");
    _ = @import("feed.zig");
}
