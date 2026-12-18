const std = @import("std");
const types = @import("types.zig");
const memory = @import("memory.zig");
const PriceLevelIndex = @import("price_index.zig").PriceLevelIndex;

const Allocator = std.mem.Allocator;
const OrderEntry = types.OrderEntry;
const PriceLevel = types.PriceLevel;
const Side = types.Side;

/// Internal storage slot index. Kept separate from the market-issued
/// `order_id` (u64) on purpose: `id_map` bridges the two ID spaces.
///
/// u32 rather than the u16 in the original plan: u16 caps a book at 65,535
/// resting orders, which the 100k-order benchmark checkpoint already exceeds.
/// Costs 2 extra bytes per id_map slot.
pub const SlotIndex = u32;
const NO_SLOT: SlotIndex = std.math.maxInt(SlotIndex);
const MAX_SLOTS: usize = NO_SLOT; // NO_SLOT itself is never a valid index

pub const Error = error{
    DuplicateOrderId,
    OrderNotFound,
    InvalidSize,
    CapacityExceeded,
} || Allocator.Error;

const IdMap = std.AutoHashMapUnmanaged(u64, SlotIndex);

/// Order-by-order book for one symbol.
///
///   slab      []OrderEntry, 64-byte aligned: one cache line per order
///   free list intrusive: a freed slot stores the next free index in its own
///             order_id field, so the free list costs 0 extra bytes
///   occupied  1 bit per slot, needed by compact() to find holes
///   id_map    order_id (u64) -> slot (u32), open addressing
///   bids/asks aggregated price levels, independent of slot positions
///
/// Every mutating operation does all fallible work (allocation) before it
/// changes any state, so an error leaves the book exactly as it was.
pub const OrderBook = struct {
    gpa: Allocator,
    symbol: []const u8, // borrowed, caller keeps it alive

    slab: []align(64) OrderEntry,
    slab_len: usize, // high-water mark: slots [0, slab_len) are live or free-listed
    active_count: usize,
    free_head: SlotIndex,
    initial_capacity: usize,

    occupied: []u64,

    id_map: IdMap,
    // Zig's HashMap deletes with tombstones and only clears them when it
    // grows. Under add/delete churn at a stable size it never grows, so
    // tombstones pile up and probe lengths degrade. We count removals and
    // rehash in place once they're a meaningful fraction of capacity.
    map_tombstones: usize,

    bids: PriceLevelIndex,
    asks: PriceLevelIndex,

    compactions: u64,
    map_rehashes: u64,

    pub fn init(gpa: Allocator, symbol: []const u8, initial_capacity: usize) Error!OrderBook {
        const cap = @max(initial_capacity, 16);
        if (cap > MAX_SLOTS) return error.CapacityExceeded;

        const slab = try gpa.alignedAlloc(OrderEntry, .@"64", cap);
        errdefer gpa.free(slab);

        const occupied = try gpa.alloc(u64, wordsFor(cap));
        errdefer gpa.free(occupied);
        @memset(occupied, 0);

        var id_map: IdMap = .empty;
        try id_map.ensureTotalCapacity(gpa, @intCast(cap));

        return .{
            .gpa = gpa,
            .symbol = symbol,
            .slab = slab,
            .slab_len = 0,
            .active_count = 0,
            .free_head = NO_SLOT,
            .initial_capacity = cap,
            .occupied = occupied,
            .id_map = id_map,
            .map_tombstones = 0,
            .bids = PriceLevelIndex.init(.Buy),
            .asks = PriceLevelIndex.init(.Sell),
            .compactions = 0,
            .map_rehashes = 0,
        };
    }

    pub fn deinit(self: *OrderBook) void {
        self.gpa.free(self.slab);
        self.gpa.free(self.occupied);
        self.id_map.deinit(self.gpa);
        self.bids.deinit(self.gpa);
        self.asks.deinit(self.gpa);
        self.* = undefined;
    }

    // ------------------------------------------------------------------
    // Operations
    // ------------------------------------------------------------------

    /// NEW: rest a new order on the book.
    pub fn addOrder(self: *OrderBook, entry: OrderEntry) Error!void {
        if (entry.size <= 0) return error.InvalidSize;

        try self.reserveMap(1);
        try self.ensureSlot();
        const gop = self.id_map.getOrPutAssumeCapacity(entry.order_id);
        if (gop.found_existing) return error.DuplicateOrderId;
        self.sideIndex(entry.side).add(self.gpa, entry.price, entry.size, entry.time) catch |err| {
            self.id_map.removeByPtr(gop.key_ptr);
            self.map_tombstones += 1;
            return err;
        };

        // Infallible from here.
        const idx = self.takeSlot();
        gop.value_ptr.* = idx;
        self.slab[idx] = entry;
        self.slab[idx].action = .New;
        self.setBit(idx);
        self.active_count += 1;
    }

    /// REPLACE: price and/or size change (queue priority is lost in a real
    /// venue; this book aggregates by level, so priority isn't modelled).
    pub fn replaceOrder(self: *OrderBook, order_id: u64, new_price: i64, new_size: i64, time: i64) Error!void {
        if (new_size <= 0) return error.InvalidSize;
        const idx = self.id_map.get(order_id) orelse return error.OrderNotFound;
        const e = &self.slab[idx];
        const ix = self.sideIndex(e.side);
        if (new_price == e.price) {
            ix.update(e.price, new_size - e.size, time);
        } else {
            try ix.add(self.gpa, new_price, new_size, time);
            ix.remove(e.price, e.size);
        }
        e.price = new_price;
        e.size = new_size;
        e.time = time;
        e.action = .Replace;
    }

    /// MODIFY: size change at the same price (priority kept).
    pub fn modifyOrder(self: *OrderBook, order_id: u64, new_size: i64, time: i64) Error!void {
        if (new_size <= 0) return error.InvalidSize;
        const idx = self.id_map.get(order_id) orelse return error.OrderNotFound;
        const e = &self.slab[idx];
        self.sideIndex(e.side).update(e.price, new_size - e.size, time);
        e.size = new_size;
        e.time = time;
        e.action = .Modify;
    }

    /// EXECUTE: `size` traded against this order. Removes the order when it
    /// is fully filled, otherwise leaves the remainder resting.
    pub fn executeOrder(self: *OrderBook, order_id: u64, size: i64, trade_price: i64, trade_id: u64, time: i64) Error!void {
        const entry = self.id_map.getEntry(order_id) orelse return error.OrderNotFound;
        const idx = entry.value_ptr.*;
        const e = &self.slab[idx];
        if (size <= 0 or size > e.size) return error.InvalidSize;

        if (size == e.size) {
            self.removeAt(idx, entry.key_ptr);
            return;
        }
        self.sideIndex(e.side).update(e.price, -size, time);
        e.size -= size;
        e.trade_id = trade_id;
        e.trade_price = trade_price;
        e.trade_size = size;
        e.time = time;
        e.action = .Partial;
    }

    /// PARTIAL: the feed reports the size left after a fill. 0 = fully filled.
    pub fn partialExecute(self: *OrderBook, order_id: u64, remaining_size: i64, time: i64) Error!void {
        const entry = self.id_map.getEntry(order_id) orelse return error.OrderNotFound;
        const idx = entry.value_ptr.*;
        const e = &self.slab[idx];
        if (remaining_size < 0 or remaining_size >= e.size) return error.InvalidSize;

        if (remaining_size == 0) {
            self.removeAt(idx, entry.key_ptr);
            return;
        }
        const executed = e.size - remaining_size;
        self.sideIndex(e.side).update(e.price, -executed, time);
        e.size = remaining_size;
        e.trade_price = e.price;
        e.trade_size = executed;
        e.time = time;
        e.action = .Partial;
    }

    /// DELETE: remove the order from the book.
    pub fn deleteOrder(self: *OrderBook, order_id: u64) Error!void {
        const entry = self.id_map.getEntry(order_id) orelse return error.OrderNotFound;
        self.removeAt(entry.value_ptr.*, entry.key_ptr);
    }

    pub fn cancelOrder(self: *OrderBook, order_id: u64) Error!void {
        return self.deleteOrder(order_id);
    }

    // ------------------------------------------------------------------
    // Queries
    // ------------------------------------------------------------------

    pub fn getOrder(self: *const OrderBook, order_id: u64) ?OrderEntry {
        const idx = self.id_map.get(order_id) orelse return null;
        return self.slab[idx];
    }

    pub fn getBestBid(self: *const OrderBook) ?PriceLevel {
        return self.bids.best();
    }

    pub fn getBestAsk(self: *const OrderBook) ?PriceLevel {
        return self.asks.best();
    }

    pub fn getPriceLevels(self: *const OrderBook, side: Side, depth: usize, out: []PriceLevel) usize {
        return switch (side) {
            .Buy => self.bids.topN(depth, out),
            .Sell => self.asks.topN(depth, out),
        };
    }

    // ------------------------------------------------------------------
    // Compaction (trigger mirrors the Java policy: unused > max(size/4, 25))
    // ------------------------------------------------------------------

    fn unusedCount(self: *const OrderBook) usize {
        return self.slab_len - self.active_count;
    }

    fn shouldCompact(self: *const OrderBook) bool {
        return self.unusedCount() > @max(self.active_count >> 2, 25);
    }

    /// Packs live orders into [0, active_count). Two-pointer: the lowest hole
    /// takes the highest live order, so only `unused` entries move (order
    /// within the slab doesn't matter - the price index doesn't reference
    /// slots). Afterwards releases memory the book no longer needs.
    pub fn compact(self: *OrderBook) void {
        var lo: usize = 0;
        var hi: usize = self.slab_len;
        while (true) {
            while (lo < hi and self.testBit(@intCast(lo))) lo += 1;
            while (hi > lo and !self.testBit(@intCast(hi - 1))) hi -= 1;
            if (lo >= hi) break;
            // lo is a hole, hi-1 is live, lo < hi-1
            const src: SlotIndex = @intCast(hi - 1);
            const dst: SlotIndex = @intCast(lo);
            self.slab[dst] = self.slab[src];
            self.id_map.getPtr(self.slab[dst].order_id).?.* = dst;
            self.setBit(dst);
            self.clearBit(src);
            lo += 1;
            hi -= 1;
        }
        std.debug.assert(lo == self.active_count);
        self.slab_len = self.active_count;
        self.free_head = NO_SLOT;
        self.compactions += 1;

        self.shrinkToFit();
    }

    // Give memory back after a book drains. Hysteresis (shrink only when 4x
    // oversized, to 2x) so a book hovering around a size doesn't thrash.
    // Failing to shrink is harmless: we just keep the bigger buffers.
    fn shrinkToFit(self: *OrderBook) void {
        const want = @max(self.initial_capacity, std.math.ceilPowerOfTwoAssert(usize, @max(self.slab_len, 1) * 2));
        if (self.slab.len >= want * 2) {
            if (self.gpa.realloc(self.slab, want)) |s| {
                self.slab = s;
                // occupied may stay larger than needed; it only has to cover slab.len
                if (self.gpa.realloc(self.occupied, wordsFor(want))) |o| self.occupied = o else |_| {}
            } else |_| {}
        }

        const map_want = @max(self.initial_capacity, self.active_count * 2);
        if (self.id_map.capacity() >= map_want * 4) {
            self.rebuildMap(map_want) catch self.rehashMap();
        } else if (self.map_tombstones > 0) {
            self.rehashMap();
        }
    }

    fn rebuildMap(self: *OrderBook, capacity: usize) Allocator.Error!void {
        var fresh: IdMap = .empty;
        try fresh.ensureTotalCapacity(self.gpa, @intCast(capacity));
        var it = self.id_map.iterator();
        while (it.next()) |kv| fresh.putAssumeCapacityNoClobber(kv.key_ptr.*, kv.value_ptr.*);
        self.id_map.deinit(self.gpa);
        self.id_map = fresh;
        self.map_tombstones = 0;
        self.map_rehashes += 1;
    }

    fn rehashMap(self: *OrderBook) void {
        if (self.id_map.capacity() == 0) return;
        self.id_map.rehash(std.hash_map.AutoContext(u64){});
        self.map_tombstones = 0;
        self.map_rehashes += 1;
    }

    // ------------------------------------------------------------------
    // Memory accounting
    // ------------------------------------------------------------------

    pub fn getMemoryStats(self: *const OrderBook) memory.MemoryStats {
        const slab_capacity_bytes = self.slab.len * @sizeOf(OrderEntry);
        const id_map_bytes = mapAllocatedBytes(self.id_map.capacity());
        const occupied_bits_bytes = self.occupied.len * @sizeOf(u64);
        const price_index_bytes = self.bids.allocatedBytes() + self.asks.allocatedBytes();
        const total = slab_capacity_bytes + id_map_bytes + occupied_bits_bytes +
            price_index_bytes + @sizeOf(OrderBook);
        return .{
            .slab_capacity_bytes = slab_capacity_bytes,
            .slab_used_bytes = self.active_count * @sizeOf(OrderEntry),
            .id_map_bytes = id_map_bytes,
            .free_list_bytes = 0, // intrusive
            .occupied_bits_bytes = occupied_bits_bytes,
            .price_index_bytes = price_index_bytes,
            .total_logical_bytes = total,
            .active_orders = self.active_count,
            .utilization_pct = if (self.slab.len == 0) 0 else @as(f32, @floatFromInt(self.active_count)) / @as(f32, @floatFromInt(self.slab.len)),
        };
    }

    // Mirrors HashMapUnmanaged.allocate(): one buffer holding a header,
    // 1 metadata byte per slot, then the key array and the value array.
    fn mapAllocatedBytes(cap: usize) usize {
        if (cap == 0) return 0;
        const header = std.mem.alignForward(usize, 2 * @sizeOf(usize) + @sizeOf(u32), @alignOf(usize));
        const meta_end = header + cap;
        const keys_end = std.mem.alignForward(usize, meta_end, @alignOf(u64)) + cap * @sizeOf(u64);
        const vals_end = std.mem.alignForward(usize, keys_end, @alignOf(SlotIndex)) + cap * @sizeOf(SlotIndex);
        return std.mem.alignForward(usize, vals_end, @alignOf(usize));
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    inline fn sideIndex(self: *OrderBook, side: Side) *PriceLevelIndex {
        return switch (side) {
            .Buy => &self.bids,
            .Sell => &self.asks,
        };
    }

    fn removeAt(self: *OrderBook, idx: SlotIndex, key_ptr: *u64) void {
        const e = &self.slab[idx];
        self.sideIndex(e.side).remove(e.price, e.size);
        self.id_map.removeByPtr(key_ptr);
        self.map_tombstones += 1;
        self.freeSlot(idx);
        self.active_count -= 1;

        if (self.shouldCompact()) {
            self.compact();
        } else if (self.map_tombstones * 4 > self.id_map.capacity()) {
            self.rehashMap();
        }
    }

    fn reserveMap(self: *OrderBook, n: u32) Allocator.Error!void {
        const before = self.id_map.capacity();
        try self.id_map.ensureUnusedCapacity(self.gpa, n);
        // A grow rebuilds the table, which drops every tombstone.
        if (self.id_map.capacity() != before) self.map_tombstones = 0;
    }

    fn ensureSlot(self: *OrderBook) Error!void {
        if (self.free_head != NO_SLOT or self.slab_len < self.slab.len) return;
        if (self.slab.len >= MAX_SLOTS) return error.CapacityExceeded;
        const new_cap = @min(self.slab.len * 2, MAX_SLOTS);
        // Grow the bitset first: it must always cover slab.len, and a bigger
        // bitset with a smaller slab is still a valid state if the slab
        // realloc fails.
        const old_words = self.occupied.len;
        const new_words = wordsFor(new_cap);
        if (new_words > old_words) {
            self.occupied = try self.gpa.realloc(self.occupied, new_words);
            @memset(self.occupied[old_words..], 0);
        }
        self.slab = try self.gpa.realloc(self.slab, new_cap);
    }

    // Caller must have called ensureSlot().
    fn takeSlot(self: *OrderBook) SlotIndex {
        if (self.free_head != NO_SLOT) {
            const idx = self.free_head;
            self.free_head = @intCast(self.slab[idx].order_id);
            return idx;
        }
        const idx: SlotIndex = @intCast(self.slab_len);
        self.slab_len += 1;
        return idx;
    }

    fn freeSlot(self: *OrderBook, idx: SlotIndex) void {
        self.clearBit(idx);
        self.slab[idx].order_id = self.free_head;
        self.free_head = idx;
    }

    inline fn wordsFor(slots: usize) usize {
        return (slots + 63) / 64;
    }
    inline fn bitMask(idx: SlotIndex) u64 {
        return @as(u64, 1) << @as(u6, @truncate(idx));
    }
    inline fn setBit(self: *OrderBook, idx: SlotIndex) void {
        self.occupied[idx >> 6] |= bitMask(idx);
    }
    inline fn clearBit(self: *OrderBook, idx: SlotIndex) void {
        self.occupied[idx >> 6] &= ~bitMask(idx);
    }
    inline fn testBit(self: *const OrderBook, idx: SlotIndex) bool {
        return self.occupied[idx >> 6] & bitMask(idx) != 0;
    }

    /// Full consistency check, O(N). For tests and debugging only.
    pub fn validate(self: *const OrderBook) !void {
        var live: usize = 0;
        for (0..self.slab_len) |i| {
            if (!self.testBit(@intCast(i))) continue;
            live += 1;
            const e = self.slab[i];
            const mapped = self.id_map.get(e.order_id) orelse return error.LiveSlotNotInMap;
            if (mapped != i) return error.MapPointsElsewhere;
            if (e.size <= 0) return error.NonPositiveSize;
        }
        if (live != self.active_count) return error.ActiveCountMismatch;
        if (self.id_map.count() != self.active_count) return error.MapCountMismatch;
        for (self.slab_len..self.slab.len) |i| if (self.testBit(@intCast(i))) return error.BitBeyondHighWater;

        var free_len: usize = 0;
        var f = self.free_head;
        while (f != NO_SLOT) : (f = @intCast(self.slab[f].order_id)) {
            if (f >= self.slab_len or self.testBit(f)) return error.BadFreeList;
            free_len += 1;
            if (free_len > self.slab_len) return error.FreeListCycle;
        }
        if (free_len != self.unusedCount()) return error.FreeListLengthMismatch;

        inline for (.{ &self.bids, &self.asks }, .{ Side.Buy, Side.Sell }) |ix, side| {
            for (ix.levels.items, 0..) |lvl, li| {
                if (li > 0 and lvl.price == ix.levels.items[li - 1].price) return error.DuplicateLevel;
                var size: i64 = 0;
                var n: u32 = 0;
                for (0..self.slab_len) |i| {
                    if (!self.testBit(@intCast(i))) continue;
                    const e = self.slab[i];
                    if (e.side == side and e.price == lvl.price) {
                        size += e.size;
                        n += 1;
                    }
                }
                if (size != lvl.size or n != lvl.count) return error.LevelAggregateMismatch;
            }
        }
    }
};

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

fn order(id: u64, side: Side, price: i64, size: i64) OrderEntry {
    return .{
        .order_id = id,
        .price = price,
        .size = size,
        .trade_id = 0,
        .trade_price = 0,
        .trade_size = 0,
        .time = @intCast(id),
        .side = side,
        .action = .New,
    };
}

test "add orders and query best bid/ask" {
    var book = try OrderBook.init(testing.allocator, "T", 4);
    defer book.deinit();

    try book.addOrder(order(1, .Buy, 100, 10));
    try book.addOrder(order(2, .Buy, 101, 5));
    try book.addOrder(order(3, .Sell, 103, 7));
    try book.addOrder(order(4, .Sell, 102, 1));
    try book.addOrder(order(5, .Buy, 101, 2));

    try testing.expectEqual(@as(i64, 101), book.getBestBid().?.price);
    try testing.expectEqual(@as(i64, 7), book.getBestBid().?.size);
    try testing.expectEqual(@as(u32, 2), book.getBestBid().?.count);
    try testing.expectEqual(@as(i64, 102), book.getBestAsk().?.price);
    try testing.expectEqual(@as(usize, 5), book.active_count);
    try book.validate();
}

test "duplicate id and invalid size are rejected without side effects" {
    var book = try OrderBook.init(testing.allocator, "T", 4);
    defer book.deinit();
    try book.addOrder(order(1, .Buy, 100, 10));
    try testing.expectError(error.DuplicateOrderId, book.addOrder(order(1, .Sell, 200, 1)));
    try testing.expectError(error.InvalidSize, book.addOrder(order(2, .Buy, 100, 0)));
    try testing.expectEqual(@as(usize, 1), book.active_count);
    try testing.expect(book.getBestAsk() == null);
    try book.validate();
}

test "unknown order id" {
    var book = try OrderBook.init(testing.allocator, "T", 4);
    defer book.deinit();
    try testing.expectError(error.OrderNotFound, book.deleteOrder(9));
    try testing.expectError(error.OrderNotFound, book.modifyOrder(9, 1, 0));
    try testing.expectError(error.OrderNotFound, book.executeOrder(9, 1, 1, 1, 0));
}

test "modify, replace, partial, execute, delete keep levels in sync" {
    var book = try OrderBook.init(testing.allocator, "T", 4);
    defer book.deinit();
    try book.addOrder(order(1, .Buy, 100, 10));
    try book.addOrder(order(2, .Buy, 100, 20));

    try book.modifyOrder(1, 15, 10);
    try testing.expectEqual(@as(i64, 35), book.getBestBid().?.size);

    try book.replaceOrder(2, 99, 4, 11);
    try testing.expectEqual(@as(i64, 100), book.getBestBid().?.price);
    try testing.expectEqual(@as(u32, 1), book.getBestBid().?.count);

    try book.partialExecute(1, 5, 12);
    try testing.expectEqual(@as(i64, 5), book.getOrder(1).?.size);
    try testing.expectEqual(@as(i64, 10), book.getOrder(1).?.trade_size);

    try book.executeOrder(1, 2, 100, 77, 13);
    try testing.expectEqual(@as(i64, 3), book.getBestBid().?.size);
    try testing.expectEqual(@as(u64, 77), book.getOrder(1).?.trade_id);

    try testing.expectError(error.InvalidSize, book.executeOrder(1, 4, 100, 78, 14));
    try book.executeOrder(1, 3, 100, 78, 14); // fully filled -> removed
    try testing.expect(book.getOrder(1) == null);
    try testing.expectEqual(@as(i64, 99), book.getBestBid().?.price);

    try book.deleteOrder(2);
    try testing.expect(book.getBestBid() == null);
    try testing.expectEqual(@as(usize, 0), book.active_count);
    try book.validate();
}

test "freed slots are reused before the slab grows" {
    var book = try OrderBook.init(testing.allocator, "T", 16);
    defer book.deinit();
    for (0..16) |i| try book.addOrder(order(i, .Buy, 100, 1));
    try book.deleteOrder(3);
    try book.addOrder(order(100, .Buy, 100, 1));
    try testing.expectEqual(@as(usize, 16), book.slab.len);
    try testing.expectEqual(@as(usize, 16), book.slab_len);
    try book.validate();
}

test "slab grows past initial capacity, getPriceLevels depth" {
    var book = try OrderBook.init(testing.allocator, "T", 16);
    defer book.deinit();
    for (0..1000) |i| try book.addOrder(order(i, .Sell, @intCast(1000 + i % 50), 1));
    try testing.expect(book.slab.len >= 1000);
    var out: [5]PriceLevel = undefined;
    try testing.expectEqual(@as(usize, 5), book.getPriceLevels(.Sell, 5, &out));
    try testing.expectEqual(@as(i64, 1000), out[0].price);
    try testing.expectEqual(@as(i64, 1004), out[4].price);
    try testing.expectEqual(@as(u32, 20), out[0].count);
    try book.validate();
}

test "draining triggers compaction and gives memory back" {
    var book = try OrderBook.init(testing.allocator, "T", 16);
    defer book.deinit();
    const n = 10_000;
    for (0..n) |i| try book.addOrder(order(i, if (i % 2 == 0) .Buy else .Sell, @intCast(i % 300), 1));
    const peak = book.getMemoryStats();

    // Delete 99% in a scattered pattern.
    for (0..n) |i| if (i % 100 != 0) try book.deleteOrder(i);
    try book.validate();
    try testing.expectEqual(@as(usize, n / 100), book.active_count);
    try testing.expect(book.compactions > 0);
    try testing.expect(book.unusedCount() <= @max(book.active_count >> 2, 25));

    const after = book.getMemoryStats();
    try testing.expect(after.slab_capacity_bytes * 4 <= peak.slab_capacity_bytes);
    try testing.expect(after.id_map_bytes * 4 <= peak.id_map_bytes);

    // Survivors are still addressable after being moved.
    var i: usize = 0;
    while (i < n) : (i += 100) try testing.expect(book.getOrder(i) != null);
}

test "steady churn keeps map healthy (tombstones get rehashed)" {
    var book = try OrderBook.init(testing.allocator, "T", 1024);
    defer book.deinit();
    for (0..1000) |i| try book.addOrder(order(i, .Buy, 100, 1));
    const cap = book.id_map.capacity();
    var next: u64 = 1000;
    for (0..200_000) |_| {
        try book.deleteOrder(next - 1000);
        try book.addOrder(order(next, .Buy, 100, 1));
        next += 1;
    }
    try testing.expectEqual(cap, book.id_map.capacity());
    try testing.expect(book.map_rehashes > 0);
    try book.validate();
}

test "memory stats: 64 bytes per slab slot, intrusive free list" {
    var book = try OrderBook.init(testing.allocator, "T", 1024);
    defer book.deinit();
    for (0..1000) |i| try book.addOrder(order(i, .Buy, @intCast(i % 10), 1));
    const s = book.getMemoryStats();
    try testing.expectEqual(@as(usize, 1024 * 64), s.slab_capacity_bytes);
    try testing.expectEqual(@as(usize, 1000 * 64), s.slab_used_bytes);
    try testing.expectEqual(@as(usize, 0), s.free_list_bytes);
    try testing.expectEqual(@as(usize, 16 * 8), s.occupied_bits_bytes);
    try testing.expect(s.id_map_bytes > 0);
    try testing.expectEqual(@as(usize, 1000), s.active_orders);
}

test "allocation failure leaves the book unchanged" {
    // Walk the failing allocation through every point in a run of operations.
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        var book = OrderBook.init(gpa, "T", 16) catch continue;
        defer book.deinit();
        var i: u64 = 0;
        while (i < 200) : (i += 1) {
            book.addOrder(order(i, if (i % 2 == 0) .Buy else .Sell, @intCast(i), 1)) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expect(book.getOrder(i) == null);
                break;
            };
        }
        try book.validate();
    }
}

test "randomized ops agree with a naive reference model" {
    const gpa = testing.allocator;
    var book = try OrderBook.init(gpa, "T", 16);
    defer book.deinit();
    var ref = std.AutoHashMap(u64, OrderEntry).init(gpa);
    defer ref.deinit();
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(gpa);

    var prng = std.Random.DefaultPrng.init(0xB00C);
    const r = prng.random();
    var next_id: u64 = 1;

    for (0..30_000) |step| {
        const t: i64 = @intCast(step);
        const roll = r.uintLessThan(u32, 100);
        if (ids.items.len == 0 or roll < 40) {
            const side: Side = if (r.boolean()) .Buy else .Sell;
            const e = order(next_id, side, r.intRangeAtMost(i64, 90, 110), r.intRangeAtMost(i64, 1, 50));
            try book.addOrder(e);
            try ref.put(next_id, e);
            try ids.append(gpa, next_id);
            next_id += 1;
            continue;
        }
        const pick = r.uintLessThan(usize, ids.items.len);
        const id = ids.items[pick];
        const cur = ref.getPtr(id).?;
        switch (roll % 5) {
            0 => {
                try book.deleteOrder(id);
                _ = ref.remove(id);
                _ = ids.swapRemove(pick);
            },
            1 => {
                const ns = r.intRangeAtMost(i64, 1, 50);
                try book.modifyOrder(id, ns, t);
                cur.size = ns;
            },
            2 => {
                const np = r.intRangeAtMost(i64, 90, 110);
                const ns = r.intRangeAtMost(i64, 1, 50);
                try book.replaceOrder(id, np, ns, t);
                cur.price = np;
                cur.size = ns;
            },
            3 => {
                const sz = r.intRangeAtMost(i64, 1, cur.size);
                try book.executeOrder(id, sz, cur.price, step, t);
                if (sz == cur.size) {
                    _ = ref.remove(id);
                    _ = ids.swapRemove(pick);
                } else cur.size -= sz;
            },
            else => {
                const rem = r.intRangeLessThan(i64, 0, cur.size);
                try book.partialExecute(id, rem, t);
                if (rem == 0) {
                    _ = ref.remove(id);
                    _ = ids.swapRemove(pick);
                } else cur.size = rem;
            },
        }
        if (step % 5000 == 0) try book.validate();
    }

    try book.validate();
    try testing.expectEqual(ref.count(), book.active_count);
    var it = ref.iterator();
    while (it.next()) |kv| {
        const got = book.getOrder(kv.key_ptr.*).?;
        try testing.expectEqual(kv.value_ptr.price, got.price);
        try testing.expectEqual(kv.value_ptr.size, got.size);
        try testing.expectEqual(kv.value_ptr.side, got.side);
    }
}
