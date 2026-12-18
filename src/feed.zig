const std = @import("std");
const types = @import("types.zig");
const OrderBook = @import("orderbook.zig").OrderBook;

const Allocator = std.mem.Allocator;
const Side = types.Side;

pub const FeedConfig = struct {
    num_symbols: usize = 10,
    /// Resting orders loaded into each book, and the size churn hovers around.
    orders_per_symbol: usize = 10_000,
    /// Mixed events per book after the load phase.
    churn_ops: usize = 200_000,
    /// Distinct prices per book, split evenly between bids and asks.
    price_levels: usize = 200,
    price_tick: i64 = 100,
    mid_price: i64 = 10_000_000,
    size_min: i64 = 1,
    size_max: i64 = 1000,
    /// Shares of the non-add churn events. Whatever is left over is MODIFY.
    cancel_rate: f32 = 0.30,
    execute_rate: f32 = 0.40,
    partial_rate: f32 = 0.10,
    replace_rate: f32 = 0.05,
    seed: u64 = 42,
};

pub const OpKind = enum(u8) { add, modify, replace, execute, partial, cancel };
pub const op_kind_count = @typeInfo(OpKind).@"enum".fields.len;

/// One feed event. Field meaning depends on `kind`:
///   add      price, size, side
///   modify   size = new size
///   replace  price = new price, size = new size
///   execute  size = executed size, price = trade price, aux = trade id
///   partial  size = remaining size
///   cancel   -
pub const Op = extern struct {
    order_id: u64,
    price: i64,
    size: i64,
    time: i64,
    aux: u64,
    kind: OpKind,
    side: Side,
    _pad: [6]u8 = [_]u8{0} ** 6,
};

pub const Phase = enum { load, churn, drain };

/// A book's full event stream. ops[0..load_end] is the load phase,
/// ops[load_end..churn_end] churn, ops[churn_end..] drain to empty.
pub const Stream = struct {
    ops: []Op,
    load_end: usize,
    churn_end: usize,
    counts: [op_kind_count]u64,

    pub fn phase(self: Stream, p: Phase) []const Op {
        return switch (p) {
            .load => self.ops[0..self.load_end],
            .churn => self.ops[self.load_end..self.churn_end],
            .drain => self.ops[self.churn_end..],
        };
    }

    pub fn deinit(self: *Stream, gpa: Allocator) void {
        gpa.free(self.ops);
        self.* = undefined;
    }
};

pub const FeedStats = struct {
    total_adds: u64 = 0,
    total_executes: u64 = 0,
    total_partials: u64 = 0,
    total_cancels: u64 = 0,
    total_modifies: u64 = 0,
    total_replaces: u64 = 0,
    compactions: u64 = 0,
    map_rehashes: u64 = 0,

    pub fn addCounts(self: *FeedStats, counts: [op_kind_count]u64) void {
        self.total_adds += counts[@intFromEnum(OpKind.add)];
        self.total_executes += counts[@intFromEnum(OpKind.execute)];
        self.total_partials += counts[@intFromEnum(OpKind.partial)];
        self.total_cancels += counts[@intFromEnum(OpKind.cancel)];
        self.total_modifies += counts[@intFromEnum(OpKind.modify)];
        self.total_replaces += counts[@intFromEnum(OpKind.replace)];
    }
};

const Live = struct { id: u64, price: i64, size: i64, side: Side };

/// Deterministic for a given (config, book_index).
pub fn generate(gpa: Allocator, config: FeedConfig, book_index: usize) Allocator.Error!Stream {
    var prng = std.Random.DefaultPrng.init(config.seed ^ (@as(u64, book_index) +% 1) *% 0x9E3779B97F4A7C15);
    const r = prng.random();

    var g: Gen = .{ .r = r, .cfg = config, .next_id = (@as(u64, book_index) + 1) << 40 };
    var ops: std.ArrayList(Op) = .empty;
    errdefer ops.deinit(gpa);
    try ops.ensureTotalCapacity(gpa, config.orders_per_symbol * 2 + config.churn_ops + config.churn_ops / 2);
    var live: std.ArrayList(Live) = .empty;
    defer live.deinit(gpa);
    try live.ensureTotalCapacity(gpa, config.orders_per_symbol * 2);

    for (0..config.orders_per_symbol) |_| try g.add(gpa, &ops, &live);
    const load_end = ops.items.len;

    const target = config.orders_per_symbol;
    const lo = target - target / 20;
    const hi = target + target / 20;
    for (0..config.churn_ops) |_| {
        // Removal odds per non-add event are ~0.6, so p_add 0.375 holds the
        // book size steady; nudge it when the book drifts.
        const p_add: f32 = if (live.items.len < lo) 0.6 else if (live.items.len > hi) 0.2 else 0.375;
        if (live.items.len == 0 or r.float(f32) < p_add) {
            try g.add(gpa, &ops, &live);
        } else {
            try g.mutate(gpa, &ops, &live);
        }
    }
    const churn_end = ops.items.len;

    // Drain: every remaining order leaves, in random order.
    r.shuffle(Live, live.items);
    for (live.items) |o| {
        if (r.boolean()) {
            try g.push(gpa, &ops, .{ .order_id = o.id, .price = 0, .size = 0, .time = g.tick(), .aux = 0, .kind = .cancel, .side = o.side });
        } else {
            g.trade_id += 1;
            try g.push(gpa, &ops, .{ .order_id = o.id, .price = o.price, .size = o.size, .time = g.tick(), .aux = g.trade_id, .kind = .execute, .side = o.side });
        }
    }
    live.clearRetainingCapacity();

    return .{
        .ops = try ops.toOwnedSlice(gpa),
        .load_end = load_end,
        .churn_end = churn_end,
        .counts = g.counts,
    };
}

const Gen = struct {
    r: std.Random,
    cfg: FeedConfig,
    next_id: u64,
    time: i64 = 0,
    trade_id: u64 = 0,
    counts: [op_kind_count]u64 = [_]u64{0} ** op_kind_count,

    fn tick(g: *Gen) i64 {
        g.time += g.r.intRangeAtMost(i64, 1, 1000);
        return g.time;
    }

    // Prices cluster near the top of book: level k from the touch is
    // chosen with density falling off as k grows (u^2 skew).
    fn price(g: *Gen, side: Side) i64 {
        const per_side = @max(g.cfg.price_levels / 2, 1);
        const u = g.r.float(f64);
        const k: i64 = @intCast(@min(per_side - 1, @as(usize, @intFromFloat(u * u * @as(f64, @floatFromInt(per_side))))));
        return switch (side) {
            .Buy => g.cfg.mid_price - g.cfg.price_tick * (1 + k),
            .Sell => g.cfg.mid_price + g.cfg.price_tick * (1 + k),
        };
    }

    fn size(g: *Gen) i64 {
        return g.r.intRangeAtMost(i64, g.cfg.size_min, g.cfg.size_max);
    }

    fn push(g: *Gen, gpa: Allocator, ops: *std.ArrayList(Op), op: Op) Allocator.Error!void {
        g.counts[@intFromEnum(op.kind)] += 1;
        try ops.append(gpa, op);
    }

    fn add(g: *Gen, gpa: Allocator, ops: *std.ArrayList(Op), live: *std.ArrayList(Live)) Allocator.Error!void {
        const side: Side = if (g.r.boolean()) .Buy else .Sell;
        const o: Live = .{ .id = g.next_id, .price = g.price(side), .size = g.size(), .side = side };
        g.next_id += 1;
        try live.append(gpa, o);
        try g.push(gpa, ops, .{ .order_id = o.id, .price = o.price, .size = o.size, .time = g.tick(), .aux = 0, .kind = .add, .side = side });
    }

    fn mutate(g: *Gen, gpa: Allocator, ops: *std.ArrayList(Op), live: *std.ArrayList(Live)) Allocator.Error!void {
        const pick = g.r.uintLessThan(usize, live.items.len);
        const o = &live.items[pick];
        const t = g.tick();
        const c = g.cfg;
        const u = g.r.float(f32);

        if (u < c.cancel_rate) {
            try g.push(gpa, ops, .{ .order_id = o.id, .price = 0, .size = 0, .time = t, .aux = 0, .kind = .cancel, .side = o.side });
            _ = live.swapRemove(pick);
        } else if (u < c.cancel_rate + c.execute_rate) {
            // 75% of executions fill the whole order.
            const full = o.size == 1 or g.r.float(f32) < 0.75;
            const qty = if (full) o.size else g.r.intRangeAtMost(i64, 1, o.size - 1);
            g.trade_id += 1;
            try g.push(gpa, ops, .{ .order_id = o.id, .price = o.price, .size = qty, .time = t, .aux = g.trade_id, .kind = .execute, .side = o.side });
            if (full) _ = live.swapRemove(pick) else o.size -= qty;
        } else if (u < c.cancel_rate + c.execute_rate + c.partial_rate and o.size > 1) {
            const remaining = g.r.intRangeAtMost(i64, 1, o.size - 1);
            try g.push(gpa, ops, .{ .order_id = o.id, .price = 0, .size = remaining, .time = t, .aux = 0, .kind = .partial, .side = o.side });
            o.size = remaining;
        } else if (u < c.cancel_rate + c.execute_rate + c.partial_rate + c.replace_rate) {
            o.price = g.price(o.side);
            o.size = g.size();
            try g.push(gpa, ops, .{ .order_id = o.id, .price = o.price, .size = o.size, .time = t, .aux = 0, .kind = .replace, .side = o.side });
        } else {
            o.size = g.size();
            try g.push(gpa, ops, .{ .order_id = o.id, .price = 0, .size = o.size, .time = t, .aux = 0, .kind = .modify, .side = o.side });
        }
    }
};

/// Applies one event to a book.
pub inline fn apply(book: *OrderBook, op: Op) !void {
    switch (op.kind) {
        .add => try book.addOrder(.{
            .order_id = op.order_id,
            .price = op.price,
            .size = op.size,
            .trade_id = 0,
            .trade_price = 0,
            .trade_size = 0,
            .time = op.time,
            .side = op.side,
            .action = .New,
        }),
        .modify => try book.modifyOrder(op.order_id, op.size, op.time),
        .replace => try book.replaceOrder(op.order_id, op.price, op.size, op.time),
        .execute => try book.executeOrder(op.order_id, op.size, op.price, op.aux, op.time),
        .partial => try book.partialExecute(op.order_id, op.size, op.time),
        .cancel => try book.cancelOrder(op.order_id),
    }
}

const testing = std.testing;

test "Op is 48 bytes" {
    try testing.expectEqual(48, @sizeOf(Op));
}

test "generated stream applies cleanly and drains the book to empty" {
    const cfg: FeedConfig = .{ .orders_per_symbol = 2_000, .churn_ops = 20_000 };
    var s = try generate(testing.allocator, cfg, 0);
    defer s.deinit(testing.allocator);

    var book = try OrderBook.init(testing.allocator, "T", 16);
    defer book.deinit();

    for (s.phase(.load)) |op| try apply(&book, op);
    try testing.expectEqual(@as(usize, 2_000), book.active_count);
    try book.validate();

    for (s.phase(.churn)) |op| try apply(&book, op);
    try book.validate();
    // Churn holds the book near its loaded size.
    try testing.expect(book.active_count > 1_500 and book.active_count < 2_500);
    // Prices stay within the configured level band.
    try testing.expect(book.bids.count() <= 100 and book.asks.count() <= 100);

    for (s.phase(.drain)) |op| try apply(&book, op);
    try testing.expectEqual(@as(usize, 0), book.active_count);
    try book.validate();

    var total: u64 = 0;
    for (s.counts) |c| total += c;
    try testing.expectEqual(@as(u64, s.ops.len), total);
}

test "generation is deterministic per (seed, book) and differs across books" {
    const cfg: FeedConfig = .{ .orders_per_symbol = 500, .churn_ops = 2_000 };
    var a = try generate(testing.allocator, cfg, 3);
    defer a.deinit(testing.allocator);
    var b = try generate(testing.allocator, cfg, 3);
    defer b.deinit(testing.allocator);
    var c = try generate(testing.allocator, cfg, 4);
    defer c.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a.ops), std.mem.sliceAsBytes(b.ops));
    try testing.expect(a.ops[0].order_id != c.ops[0].order_id);
}

/// Binary stream file, read by the Java replay (java/DxFeedBench.java).
/// Little-endian:
///   [8]u8  magic "ZBFEED01"
///   u64    op count
///   u64    load_end
///   u64    churn_end
///   op count x Op (48 bytes each, layout as declared above)
pub const file_magic = "ZBFEED01";

pub fn writeStream(io: std.Io, dir: std.Io.Dir, name: []const u8, s: Stream) !void {
    comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
    var file = try dir.createFile(io, name, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writerStreaming(io, &buf);
    const w = &fw.interface;
    try w.writeAll(file_magic);
    for ([_]u64{ s.ops.len, s.load_end, s.churn_end }) |v| try w.writeAll(&std.mem.toBytes(v));
    try w.writeAll(std.mem.sliceAsBytes(s.ops));
    try w.flush();
}

/// Reads a file written by writeStream(). The returned stream owns `ops`.
pub fn readStream(gpa: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !Stream {
    const bytes = try dir.readFileAllocOptions(io, name, gpa, .unlimited, .of(u64), null);
    defer gpa.free(bytes);
    if (bytes.len < 32 or !std.mem.eql(u8, bytes[0..8], file_magic)) return error.BadFeedFile;
    const n = std.mem.readInt(u64, bytes[8..16], .little);
    const load_end = std.mem.readInt(u64, bytes[16..24], .little);
    const churn_end = std.mem.readInt(u64, bytes[24..32], .little);
    if (bytes.len != 32 + n * @sizeOf(Op) or load_end > churn_end or churn_end > n) return error.BadFeedFile;
    const ops = try gpa.alloc(Op, n);
    @memcpy(std.mem.sliceAsBytes(ops), bytes[32..]);
    var counts = [_]u64{0} ** op_kind_count;
    for (ops) |op| counts[@intFromEnum(op.kind)] += 1;
    return .{ .ops = ops, .load_end = load_end, .churn_end = churn_end, .counts = counts };
}
