const std = @import("std");
const builtin = @import("builtin");

// Logical byte accounting for one OrderBook, computed from struct sizes and
// slot counts - no OS involvement. Filled in by OrderBook.getMemoryStats()
// in orderbook.zig; this module just defines the shape and (separately) how
// to get ground truth from the OS to compare it against.
pub const MemoryStats = struct {
    slab_capacity_bytes: usize,
    slab_used_bytes: usize,
    id_map_bytes: usize,
    free_list_bytes: usize,
    occupied_bits_bytes: usize,
    price_index_bytes: usize,
    total_logical_bytes: usize,
    active_orders: usize,
    utilization_pct: f32,
};

// Reads current resident set size from /proc/self/status - the number of
// bytes of this process actually held in physical memory, as opposed to
// MemoryStats' logical byte count (what our data structures think they use).
// Comparing the two is the point: any gap is allocator overhead, padding,
// or fragmentation the logical model can't see.
//
// Linux reads /proc/self/status; macOS asks the kernel via task_info().
// Other platforms return error.Unsupported - callers should then rely on
// logical stats alone.
pub fn readRssKb() !usize {
    return switch (builtin.os.tag) {
        .linux => readRssKbLinux(),
        .macos => (try readDarwinVmInfo()).resident_size / 1024,
        else => error.Unsupported,
    };
}

// macOS "physical footprint": what Activity Monitor's Memory column shows.
// Closer to "memory this process is responsible for" than RSS, because it
// excludes clean shared pages and includes compressed memory.
pub fn readFootprintKb() !usize {
    if (builtin.os.tag != .macos) return error.Unsupported;
    return (try readDarwinVmInfo()).phys_footprint / 1024;
}

fn readDarwinVmInfo() !std.c.task_vm_info_data_t {
    var info: std.c.task_vm_info_data_t = undefined;
    var count: std.c.mach_msg_type_number_t = std.c.TASK.VM.INFO_COUNT;
    const kr = std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &count);
    if (kr != 0) return error.TaskInfoFailed;
    return info;
}

fn readRssKbLinux() !usize {
    const io = std.Io.Threaded.global_single_threaded.io();
    var file = try std.Io.Dir.openFileAbsolute(io, "/proc/self/status", .{});
    defer file.close(io);

    var buf: [8192]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = file.readStreaming(io, &.{buf[len..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        len += n;
    }

    return parseVmRssKb(buf[0..len]);
}

// /proc/self/status is a flat "Key:\tvalue\n" text file. VmRSS is reported
// as e.g. "VmRSS:\t    1234 kB" - we want just the numeric field.
fn parseVmRssKb(status: []const u8) !usize {
    const prefix = "VmRSS:";
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        var fields = std.mem.tokenizeAny(u8, line[prefix.len..], " \t");
        const digits = fields.next() orelse return error.VmRssNotFound;
        return std.fmt.parseInt(usize, digits, 10);
    }
    return error.VmRssNotFound;
}

test "parseVmRssKb extracts the number from a VmRSS line" {
    const status =
        \\Name:   orderbook-bench
        \\State:  R (running)
        \\VmRSS:      8192 kB
        \\VmSize:   123456 kB
    ;
    try std.testing.expectEqual(@as(usize, 8192), try parseVmRssKb(status));
}

test "parseVmRssKb fails when VmRSS is missing" {
    const status =
        \\Name:   orderbook-bench
        \\State:  R (running)
    ;
    try std.testing.expectError(error.VmRssNotFound, parseVmRssKb(status));
}

test "readRssKb returns a plausible value on Linux and macOS" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const kb = try readRssKb();
    try std.testing.expect(kb > 0);
}
