const std = @import("std");
const plan = @import("plan.zig");

pub const Budget = struct {
    path: []const u8,
    deadline_ms: i64,
    max_requests: u32,

    pub fn used(b: Budget, io: std.Io) !u64 {
        return (try std.Io.Dir.cwd().statFile(io, b.path, .{})).size;
    }

    fn reserve(b: Budget, io: std.Io) !void {
        const file = try std.Io.Dir.cwd().openFile(io, b.path, .{ .mode = .read_write, .lock = .exclusive });
        defer file.close(io);
        if (plan.now(io) >= b.deadline_ms) return error.GoalDeadline;
        const count = (try file.stat(io)).size;
        if (count >= b.max_requests) return error.GoalRequestLimit;
        try file.setLength(io, count + 1);
    }
};

// Set once before starting any tool threads in a Goal process or one of its children.
pub var active: ?Budget = null;

pub fn charge(io: std.Io) !void {
    if (active) |b| try b.reserve(io);
}

test "goal budget survives reopening and rejects an expired request" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "budget", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(t.io, "budget", t.allocator);
    defer t.allocator.free(path);
    var b: Budget = .{ .path = path, .max_requests = 1, .deadline_ms = std.math.maxInt(i64) };
    try b.reserve(t.io);
    try t.expectError(error.GoalRequestLimit, b.reserve(t.io));
    b.deadline_ms = 0;
    try t.expectError(error.GoalDeadline, b.reserve(t.io));
    try t.expectEqual(1, try b.used(t.io));
}
