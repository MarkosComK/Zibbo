const std = @import("std");
const types = @import("types.zig");
const PriceLevel = types.PriceLevel;
const Side = types.Side;
const Allocator = std.mem.Allocator;

// Aggregated, sorted view of price levels for one side of the book.
//
// Stores (price, size, order count) aggregates only - never slot indices into
// the slab - so compact() never has to touch it.
//
// Levels live in a growable array instead of a fixed [1024]PriceLevel:
// memory is proportional to the number of distinct prices actually in use
// (a 1k-order book doesn't pay for 80 KB of empty levels), and there is no
// hard level cap to overflow. Insert/remove are a binary search plus a
// memmove; for the few hundred levels a real book has this beats a tree on
// cache locality.
//
//   Bids: sorted descending (best = highest = index 0)
//   Asks: sorted ascending  (best = lowest  = index 0)
pub const PriceLevelIndex = struct {
    levels: std.ArrayList(PriceLevel),
    side: Side,

    pub fn init(side: Side) PriceLevelIndex {
        return .{ .levels = .empty, .side = side };
    }

    pub fn deinit(self: *PriceLevelIndex, gpa: Allocator) void {
        self.levels.deinit(gpa);
        self.* = undefined;
    }

    pub fn ensureTotalCapacity(self: *PriceLevelIndex, gpa: Allocator, n: usize) Allocator.Error!void {
        try self.levels.ensureTotalCapacity(gpa, n);
    }

    pub fn count(self: *const PriceLevelIndex) usize {
        return self.levels.items.len;
    }

    /// A new order of `size` rests at `price`: level size += size, count += 1.
    /// Creates the level if needed. The only fallible operation (may grow).
    pub fn add(self: *PriceLevelIndex, gpa: Allocator, price: i64, size: i64, time: i64) Allocator.Error!void {
        const r = self.findIndex(price);
        if (r.found) {
            const lvl = &self.levels.items[r.index];
            lvl.size += size;
            lvl.count += 1;
            lvl.time = time;
            return;
        }
        try self.levels.insert(gpa, r.index, .{
            .price = price,
            .size = size,
            .implied_size = 0,
            .count = 1,
            .time = time,
        });
    }

    /// An order already resting at `price` changed size by `size_delta`
    /// (modify, partial execution). Order count is unchanged.
    pub fn update(self: *PriceLevelIndex, price: i64, size_delta: i64, time: i64) void {
        const r = self.findIndex(price);
        std.debug.assert(r.found);
        if (!r.found) return;
        const lvl = &self.levels.items[r.index];
        lvl.size += size_delta;
        lvl.time = time;
        std.debug.assert(lvl.size > 0);
    }

    /// An order of `size` left `price` (delete, full execution, replace away):
    /// level size -= size, count -= 1. The level is dropped when its last
    /// order leaves.
    pub fn remove(self: *PriceLevelIndex, price: i64, size: i64) void {
        const r = self.findIndex(price);
        std.debug.assert(r.found);
        if (!r.found) return;
        const lvl = &self.levels.items[r.index];
        lvl.size -= size;
        lvl.count -= 1;
        if (lvl.count == 0) {
            std.debug.assert(lvl.size == 0);
            _ = self.levels.orderedRemove(r.index);
        }
    }

    pub fn best(self: *const PriceLevelIndex) ?PriceLevel {
        if (self.levels.items.len == 0) return null;
        return self.levels.items[0];
    }

    /// Copies up to `n` levels (bounded by `out.len`) into `out`, best first.
    /// Caller-owned buffer, no allocation. Returns how many were written.
    pub fn topN(self: *const PriceLevelIndex, n: usize, out: []PriceLevel) usize {
        const limit = @min(n, @min(self.levels.items.len, out.len));
        @memcpy(out[0..limit], self.levels.items[0..limit]);
        return limit;
    }

    pub fn allocatedBytes(self: *const PriceLevelIndex) usize {
        return self.levels.capacity * @sizeOf(PriceLevel);
    }

    const FindResult = struct { index: usize, found: bool };

    // Binary search. Returns the matching index when `price` is tracked,
    // otherwise the insertion point that keeps this side sorted.
    fn findIndex(self: *const PriceLevelIndex, price: i64) FindResult {
        const items = self.levels.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const mid_price = items[mid].price;
            if (mid_price == price) return .{ .index = mid, .found = true };
            if (self.isBetter(mid_price, price)) lo = mid + 1 else hi = mid;
        }
        return .{ .index = lo, .found = false };
    }

    // "isBetter(a, b)" means "a sorts before b" on this side.
    inline fn isBetter(self: *const PriceLevelIndex, a: i64, b: i64) bool {
        return switch (self.side) {
            .Buy => a > b,
            .Sell => a < b,
        };
    }
};

const testing = std.testing;

test "init starts empty" {
    const idx = PriceLevelIndex.init(.Buy);
    try testing.expectEqual(@as(usize, 0), idx.count());
    try testing.expect(idx.best() == null);
}

test "bids sort descending, best is highest price" {
    var idx = PriceLevelIndex.init(.Buy);
    defer idx.deinit(testing.allocator);
    try idx.add(testing.allocator, 10000, 5, 1);
    try idx.add(testing.allocator, 10500, 3, 2);
    try idx.add(testing.allocator, 9500, 7, 3);

    try testing.expectEqual(@as(usize, 3), idx.count());
    try testing.expectEqual(@as(i64, 10500), idx.levels.items[0].price);
    try testing.expectEqual(@as(i64, 10000), idx.levels.items[1].price);
    try testing.expectEqual(@as(i64, 9500), idx.levels.items[2].price);
    try testing.expectEqual(@as(i64, 10500), idx.best().?.price);
}

test "asks sort ascending, best is lowest price" {
    var idx = PriceLevelIndex.init(.Sell);
    defer idx.deinit(testing.allocator);
    try idx.add(testing.allocator, 10000, 5, 1);
    try idx.add(testing.allocator, 10500, 3, 2);
    try idx.add(testing.allocator, 9500, 7, 3);

    try testing.expectEqual(@as(i64, 9500), idx.levels.items[0].price);
    try testing.expectEqual(@as(i64, 10000), idx.levels.items[1].price);
    try testing.expectEqual(@as(i64, 10500), idx.levels.items[2].price);
}

test "add on existing price accumulates size and count" {
    var idx = PriceLevelIndex.init(.Buy);
    defer idx.deinit(testing.allocator);
    try idx.add(testing.allocator, 10000, 5, 1);
    try idx.add(testing.allocator, 10000, 3, 2);

    try testing.expectEqual(@as(usize, 1), idx.count());
    const lvl = idx.best().?;
    try testing.expectEqual(@as(i64, 8), lvl.size);
    try testing.expectEqual(@as(u32, 2), lvl.count);
    try testing.expectEqual(@as(i64, 2), lvl.time);
}

test "update changes size but not count" {
    var idx = PriceLevelIndex.init(.Buy);
    defer idx.deinit(testing.allocator);
    try idx.add(testing.allocator, 10000, 5, 1);
    idx.update(10000, -2, 2);
    idx.update(10000, 10, 3);
    const lvl = idx.best().?;
    try testing.expectEqual(@as(i64, 13), lvl.size);
    try testing.expectEqual(@as(u32, 1), lvl.count);
}

test "remove drops the level only when its last order leaves" {
    var idx = PriceLevelIndex.init(.Sell);
    defer idx.deinit(testing.allocator);
    try idx.add(testing.allocator, 10000, 4, 1);
    try idx.add(testing.allocator, 10000, 6, 2);

    idx.remove(10000, 4);
    try testing.expectEqual(@as(usize, 1), idx.count());
    try testing.expectEqual(@as(i64, 6), idx.best().?.size);
    try testing.expectEqual(@as(u32, 1), idx.best().?.count);

    idx.remove(10000, 6);
    try testing.expectEqual(@as(usize, 0), idx.count());
    try testing.expect(idx.best() == null);
}

test "topN copies best-first up to the smaller of n, count and out.len" {
    var idx = PriceLevelIndex.init(.Buy);
    defer idx.deinit(testing.allocator);
    try idx.add(testing.allocator, 10000, 5, 1);
    try idx.add(testing.allocator, 10500, 3, 2);
    try idx.add(testing.allocator, 9500, 7, 3);
    try idx.add(testing.allocator, 11000, 1, 4);

    var out: [2]PriceLevel = undefined;
    try testing.expectEqual(@as(usize, 2), idx.topN(5, &out));
    try testing.expectEqual(@as(i64, 11000), out[0].price);
    try testing.expectEqual(@as(i64, 10500), out[1].price);

    var big: [10]PriceLevel = undefined;
    try testing.expectEqual(@as(usize, 4), idx.topN(10, &big));
}

test "many levels: stays sorted with no fixed cap" {
    var idx = PriceLevelIndex.init(.Sell);
    defer idx.deinit(testing.allocator);
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..5000) |i| try idx.add(testing.allocator, r.intRangeAtMost(i64, 0, 1_000_000), 1, @intCast(i));
    const items = idx.levels.items;
    for (1..items.len) |i| try testing.expect(items[i - 1].price < items[i].price);
}
