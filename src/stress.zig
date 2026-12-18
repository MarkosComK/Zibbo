//! Live stress test: replays the dumped feed against a rising, open-loop
//! arrival schedule and serves Prometheus metrics while it runs.
//!
//! Open loop: every batch of events has a *scheduled* arrival time taken from
//! the rate schedule. When the book keeps up, it sleeps until the next batch
//! is due. When it can't, it runs flat out and falls behind: the delay is
//! measured from each batch's scheduled time, so being overloaded shows up as
//! growing latency instead of the load generator quietly slowing down.
//!
//! The Java side (java/DxFeedStress.java) implements the same loop, schedule,
//! batch size and metric names, so both appear on the same Grafana charts.

const std = @import("std");
const builtin = @import("builtin");
const feed = @import("feed.zig");
const memory = @import("memory.zig");
const OrderBook = @import("orderbook.zig").OrderBook;

const Io = std.Io;
const Allocator = std.mem.Allocator;

const batch_size = 64;
const tick_ns: u64 = 500 * std.time.ns_per_ms;

const Step = struct { rate: f64, end_ns: u64 };

const usage =
    \\usage: orderbook-stress --feed DIR [options]
    \\
    \\  --feed DIR        directory written by `orderbook-bench --dump-feed`
    \\  --schedule S      rate:seconds steps, e.g. 100000:15,1000000:15
    \\  --port N          Prometheus metrics port (default 9100)
    \\  --start-at MS     wall-clock epoch ms to start (both sides start together)
    \\  --linger S        keep serving final metrics for S seconds (default 15)
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var feed_dir: ?[]const u8 = null;
    var schedule_text: []const u8 = "100000:25,200000:25,300000:25,500000:25,750000:25,1000000:25,2000000:25,3000000:25,5000000:25,7500000:25,10000000:25,15000000:25";
    var port: u16 = 9100;
    var start_at_ms: ?i64 = null;
    var linger_s: u64 = 15;
    var it = init.minimal.args.iterate();
    _ = it.skip();
    while (it.next()) |arg| {
        const val = it.next() orelse {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        };
        if (std.mem.eql(u8, arg, "--feed")) feed_dir = val
        else if (std.mem.eql(u8, arg, "--schedule")) schedule_text = val
        else if (std.mem.eql(u8, arg, "--port")) port = try std.fmt.parseInt(u16, val, 10)
        else if (std.mem.eql(u8, arg, "--start-at")) start_at_ms = try std.fmt.parseInt(i64, val, 10)
        else if (std.mem.eql(u8, arg, "--linger")) linger_s = try std.fmt.parseInt(u64, val, 10)
        else {
            std.debug.print("{s}unknown option {s}\n", .{ usage, arg });
            std.process.exit(2);
        }
    }
    const dir_path = feed_dir orelse {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    const steps = try parseSchedule(gpa, schedule_text);
    defer gpa.free(steps);
    const duration_ns = steps[steps.len - 1].end_ns;

    // --- load streams and books ------------------------------------------------
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    var streams: std.ArrayList(feed.Stream) = .empty;
    defer {
        for (streams.items) |*s| s.deinit(gpa);
        streams.deinit(gpa);
    }
    var name_buf: [64]u8 = undefined;
    while (true) {
        const name = try std.fmt.bufPrint(&name_buf, "SYM{d}.bin", .{streams.items.len});
        const s = feed.readStream(gpa, io, dir, name) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        try streams.append(gpa, s);
    }
    if (streams.items.len == 0) return error.NoFeedFiles;
    const n_books = streams.items.len;

    const books = try gpa.alloc(OrderBook, n_books);
    defer gpa.free(books);
    for (books, 0..) |*b, i| b.* = try OrderBook.init(gpa, try std.fmt.bufPrint(&name_buf, "SYM{d}", .{i}), 16);
    defer for (books) |*b| b.deinit();
    const cursors = try gpa.alloc(usize, n_books);
    defer gpa.free(cursors);
    // Stagger the books (untimed): book b starts b/n of the way into its
    // cycle. Otherwise all books drain and refill in lockstep, and those
    // moments (small, cheap books) show up as synchronized throughput spikes.
    for (books, streams.items, cursors, 0..) |*book, s, *cur, b| {
        cur.* = s.ops.len * b / n_books;
        for (s.ops[0..cur.*]) |op| try feed.apply(book, op);
    }

    // --- metrics server ---------------------------------------------------------
    var snap: Snapshot = .{};
    snap.publish("stress_up{impl=\"zig\"} 1\n");
    const server_thread = try std.Thread.spawn(.{}, serveMetrics, .{ io, port, &snap });
    server_thread.detach();
    std.debug.print("zig: {d} books loaded, metrics on :{d}, schedule {d} steps / {d}s\n", .{ n_books, port, steps.len, duration_ns / std.time.ns_per_s });

    // --- wait for the common start ---------------------------------------------
    if (start_at_ms) |at| {
        while (true) {
            const now_ms: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .real).toNanoseconds(), std.time.ns_per_ms));
            if (now_ms >= at) break;
            Io.sleep(io, .fromMilliseconds(@min(at - now_ms, 50)), .awake) catch {};
        }
    }

    // --- run ---------------------------------------------------------------------
    var lat_samples: std.ArrayList(u64) = .empty;
    defer lat_samples.deinit(gpa);
    try lat_samples.ensureTotalCapacity(gpa, 1 << 20);

    var st: State = .{};
    const t0 = monoNs(io);
    var sched_ns: f64 = 0; // scheduled arrival of the next batch, relative to t0
    var step_idx: usize = 0;
    var global: u64 = 0;
    var next_tick: u64 = tick_ns;
    var win_start: u64 = 0;
    var win_processed: u64 = 0;
    var win_busy: u64 = 0;

    while (true) {
        const now = monoNs(io) - t0;
        if (now >= duration_ns) break;

        if (now >= next_tick) {
            st.publishTick(&snap, gpa, books, &lat_samples, .{
                .now = now,
                .window_ns = now - win_start,
                .window_processed = win_processed,
                .window_busy = win_busy,
                // Offered load follows the wall clock, not the book's (possibly
                // lagging) position in the schedule.
                .offered = steps[stepAt(steps, now)].rate,
                .lag_ns = if (@as(f64, @floatFromInt(now)) > sched_ns) @as(f64, @floatFromInt(now)) - sched_ns else 0,
                .step = stepAt(steps, now),
                .running = true,
            });
            win_start = now;
            win_processed = 0;
            win_busy = 0;
            next_tick = now + tick_ns;
        }

        const sched_u: u64 = @intFromFloat(sched_ns);
        if (sched_u > now) {
            // Ahead of schedule: idle until the batch is due (sleep for long
            // gaps, spin for short ones so we don't oversleep).
            const gap = sched_u - now;
            if (gap > 200 * std.time.ns_per_us) Io.sleep(io, .fromNanoseconds(gap - 100 * std.time.ns_per_us), .awake) catch {};
            continue;
        }

        // Process one batch.
        for (0..batch_size) |_| {
            const b = global % n_books;
            global += 1;
            const s = &streams.items[b];
            const op = s.ops[cursors[b]];
            feed.apply(&books[b], op) catch |err| std.debug.panic("{t} on {t} order {d}", .{ err, op.kind, op.order_id });
            cursors[b] += 1;
            if (cursors[b] == s.ops.len) {
                // End of the stream's cycle: the book must be empty again,
                // which is what lets the same order ids be replayed.
                if (books[b].active_count != 0) st.cycle_errors += 1;
                cursors[b] = 0;
                st.cycles += 1;
            }
        }
        const done = monoNs(io) - t0;
        lat_samples.append(gpa, done - @min(done, sched_u)) catch {};
        st.processed += batch_size;
        win_processed += batch_size;
        win_busy += done - now;

        while (step_idx + 1 < steps.len and sched_ns >= @as(f64, @floatFromInt(steps[step_idx].end_ns))) step_idx += 1;
        sched_ns += batch_size * 1e9 / steps[step_idx].rate;
    }

    // Final snapshot, then keep serving it so Prometheus scrapes the end state.
    const end = monoNs(io) - t0;
    st.publishTick(&snap, gpa, books, &lat_samples, .{
        .now = end,
        .window_ns = end - win_start,
        .window_processed = win_processed,
        .window_busy = win_busy,
        .offered = 0,
        .lag_ns = if (@as(f64, @floatFromInt(end)) > sched_ns) @as(f64, @floatFromInt(end)) - sched_ns else 0,
        .step = step_idx,
        .running = false,
    });
    var out_buf: [512]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    try stdout.interface.print("{{\"impl\":\"zig\",\"processed\":{d},\"cycles\":{d},\"cycle_errors\":{d},\"lag_s\":{d:.3},\"max_latency_s\":{d:.6}}}\n", .{
        st.processed, st.cycles, st.cycle_errors, st.last_lag_s, @as(f64, @floatFromInt(st.max_latency_ns)) / 1e9,
    });
    try stdout.interface.flush();
    Io.sleep(io, .fromSeconds(@intCast(linger_s)), .awake) catch {};
}

fn stepAt(steps: []const Step, t_ns: u64) usize {
    for (steps, 0..) |s, i| if (t_ns < s.end_ns) return i;
    return steps.len - 1;
}

fn monoNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn parseSchedule(gpa: Allocator, text: []const u8) ![]Step {
    var list: std.ArrayList(Step) = .empty;
    errdefer list.deinit(gpa);
    var end: u64 = 0;
    var parts = std.mem.tokenizeScalar(u8, text, ',');
    while (parts.next()) |part| {
        const colon = std.mem.indexOfScalar(u8, part, ':') orelse return error.BadSchedule;
        const rate = try std.fmt.parseFloat(f64, part[0..colon]);
        const secs = try std.fmt.parseFloat(f64, part[colon + 1 ..]);
        if (rate <= 0 or secs <= 0) return error.BadSchedule;
        end += @intFromFloat(secs * 1e9);
        try list.append(gpa, .{ .rate = rate, .end_ns = end });
    }
    if (list.items.len == 0) return error.BadSchedule;
    return list.toOwnedSlice(gpa);
}

// ----------------------------------------------------------------------------
// Metrics
// ----------------------------------------------------------------------------

const State = struct {
    processed: u64 = 0,
    cycles: u64 = 0,
    cycle_errors: u64 = 0,
    max_latency_ns: u64 = 0,
    last_lag_s: f64 = 0,

    const Tick = struct {
        now: u64,
        window_ns: u64,
        window_processed: u64,
        window_busy: u64,
        offered: f64,
        lag_ns: f64,
        step: usize,
        running: bool,
    };

    fn publishTick(st: *State, snap: *Snapshot, gpa: Allocator, books: []OrderBook, lat: *std.ArrayList(u64), t: Tick) void {
        _ = gpa;
        var p50: u64 = 0;
        var p99: u64 = 0;
        var pmax: u64 = 0;
        if (lat.items.len > 0) {
            std.mem.sort(u64, lat.items, {}, std.sort.asc(u64));
            p50 = lat.items[lat.items.len / 2];
            p99 = lat.items[@min(lat.items.len - 1, lat.items.len * 99 / 100)];
            pmax = lat.items[lat.items.len - 1];
        }
        lat.clearRetainingCapacity();
        st.max_latency_ns = @max(st.max_latency_ns, pmax);
        st.last_lag_s = t.lag_ns / 1e9;

        var orders: usize = 0;
        var book_bytes: usize = 0;
        for (books) |*b| {
            const m = b.getMemoryStats();
            orders += m.active_orders;
            book_bytes += m.total_logical_bytes;
        }
        const win_s = @as(f64, @floatFromInt(@max(t.window_ns, 1))) / 1e9;
        const rss_bytes: u64 = if (memory.readRssKb()) |kb| kb * 1024 else |_| 0;

        var buf: [4096]u8 = undefined;
        const text = std.fmt.bufPrint(&buf,
            \\stress_up{{impl="zig"}} 1
            \\stress_running{{impl="zig"}} {d}
            \\stress_elapsed_seconds{{impl="zig"}} {d:.3}
            \\stress_step{{impl="zig"}} {d}
            \\stress_offered_rate{{impl="zig"}} {d:.0}
            \\stress_processed_total{{impl="zig"}} {d}
            \\stress_processed_rate{{impl="zig"}} {d:.0}
            \\stress_lag_seconds{{impl="zig"}} {d:.6}
            \\stress_latency_seconds{{impl="zig",quantile="0.5"}} {d:.9}
            \\stress_latency_seconds{{impl="zig",quantile="0.99"}} {d:.9}
            \\stress_latency_seconds{{impl="zig",quantile="1"}} {d:.9}
            \\stress_busy_ratio{{impl="zig"}} {d:.4}
            \\stress_book_orders{{impl="zig"}} {d}
            \\stress_book_bytes{{impl="zig"}} {d}
            \\stress_cycles_total{{impl="zig"}} {d}
            \\stress_cycle_errors_total{{impl="zig"}} {d}
            \\process_resident_memory_bytes{{impl="zig"}} {d}
            \\process_cpu_seconds_total{{impl="zig"}} {d:.3}
            \\
        , .{
            @intFromBool(t.running),
            @as(f64, @floatFromInt(t.now)) / 1e9,
            t.step,
            t.offered,
            st.processed,
            @as(f64, @floatFromInt(t.window_processed)) / win_s,
            t.lag_ns / 1e9,
            @as(f64, @floatFromInt(p50)) / 1e9,
            @as(f64, @floatFromInt(p99)) / 1e9,
            @as(f64, @floatFromInt(pmax)) / 1e9,
            @as(f64, @floatFromInt(t.window_busy)) / @as(f64, @floatFromInt(@max(t.window_ns, 1))),
            orders,
            book_bytes,
            st.cycles,
            st.cycle_errors,
            rss_bytes,
            cpuSeconds(),
        }) catch return;
        snap.publish(text);
    }
};

/// Process CPU time (user + system), for CPU usage per second in Grafana.
fn cpuSeconds() f64 {
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    const tv = struct {
        fn s(t: anytype) f64 {
            return @as(f64, @floatFromInt(t.sec)) + @as(f64, @floatFromInt(t.usec)) / 1e6;
        }
    }.s;
    return tv(ru.utime) + tv(ru.stime);
}

/// Latest metrics text, written by the main loop and read by the HTTP thread.
const Snapshot = struct {
    lock: std.atomic.Mutex = .unlocked,
    buf: [4096]u8 = undefined,
    len: usize = 0,

    fn publish(s: *Snapshot, text: []const u8) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
        defer s.lock.unlock();
        const n = @min(text.len, s.buf.len);
        @memcpy(s.buf[0..n], text[0..n]);
        s.len = n;
    }

    fn read(s: *Snapshot, out: []u8) []const u8 {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
        defer s.lock.unlock();
        const n = @min(s.len, out.len);
        @memcpy(out[0..n], s.buf[0..n]);
        return out[0..n];
    }
};

fn serveMetrics(io: Io, port: u16, snap: *Snapshot) void {
    const addr = Io.net.IpAddress.parseIp4("0.0.0.0", port) catch unreachable;
    var server = addr.listen(io, .{ .reuse_address = true }) catch |err| {
        std.debug.print("metrics: cannot listen on :{d}: {t}\n", .{ port, err });
        return;
    };
    defer server.deinit(io);
    while (true) {
        const stream = server.accept(io) catch continue;
        defer stream.close(io);
        var rbuf: [4096]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var req = http.receiveHead() catch continue;
        var body_buf: [4096]u8 = undefined;
        const body = snap.read(&body_buf);
        req.respond(body, .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; version=0.0.4" }},
        }) catch {};
    }
}
