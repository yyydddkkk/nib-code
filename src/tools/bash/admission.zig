const std = @import("std");
const Tools = @import("../../tools.zig").Tools;
const File = std.Io.File;

pub const Lease = struct {
    capacity: File,
    slot: File,

    pub fn release(self: Lease, io: std.Io) void {
        self.slot.close(io);
        self.capacity.close(io);
    }
};

fn create(dir: std.Io.Dir, io: std.Io, name: []const u8) !File {
    return dir.createFile(io, name, .{ .read = true, .truncate = false, .permissions = @import("../atomic_file.zig").private_file });
}

fn capacityLock(dir: std.Io.Dir, io: std.Io, limit: usize) !File {
    // Lock the existing directory so even the first creation of the lock files is serialized.
    const guard = try dir.openFile(io, ".", .{ .lock = .exclusive });
    defer guard.close(io);
    const file = try create(dir, io, "limit");
    errdefer file.close(io);
    // The first participant after idle sets capacity; all contenders retain a shared lock.
    if (try file.tryLock(io, .exclusive)) {
        (try create(dir, io, "interactive")).close(io);
        for (0..limit) |index| {
            var buf: [16]u8 = undefined;
            (try create(dir, io, try std.fmt.bufPrint(&buf, "slot-{d}", .{index}))).close(io);
        }
        try file.writePositionalAll(io, &.{@intCast(limit)}, 0);
        try file.downgradeLock(io);
    } else {
        try file.lock(io, .shared);
        var byte: [1]u8 = undefined;
        if (try file.readPositionalAll(io, &byte, 0) != 1 or byte[0] != limit) return error.HeavyJobLimitConflict;
    }
    return file;
}

pub fn acquire(t: *Tools, a: std.mem.Allocator, cancel: *const std.atomic.Value(bool), replaced: *const std.atomic.Value(bool)) !Lease {
    const io = t.io;
    if (!std.fs.path.isAbsolute(t.home)) return error.MissingUserHome;
    const path = try std.fs.path.join(a, &.{ t.home, ".nib", "locks", "heavy" });
    defer a.free(path);
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = @import("../atomic_file.zig").private_dir });
    defer dir.close(io);
    const limit = if (t.cfg) |cfg| cfg.limits.heavy_jobs else 2;
    const capacity = try capacityLock(dir, io, limit);
    errdefer capacity.close(io);
    const priority = try dir.openFile(io, "interactive", .{ .mode = .read_write });
    defer priority.close(io);
    if (!t.goal_task) try priority.lock(io, .shared);
    while (!cancel.load(.acquire) and !replaced.load(.acquire)) {
        if (!t.goal_task or try priority.tryLock(io, .exclusive)) {
            defer if (t.goal_task) priority.unlock(io);
            for (0..limit) |index| {
                var buf: [16]u8 = undefined;
                const slot = try dir.openFile(io, try std.fmt.bufPrint(&buf, "slot-{d}", .{index}), .{ .mode = .read_write });
                errdefer slot.close(io);
                if (try slot.tryLock(io, .exclusive)) return .{ .slot = slot, .capacity = capacity };
                slot.close(io);
            }
        }
        try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(50), .clock = .awake }, io);
    }
    return error.Canceled;
}

test "heavy admission shares a capacity until all slots release" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const shared = try capacityLock(tmp.dir, io, 2);
    {
        defer shared.close(io);
        const other = try capacityLock(tmp.dir, io, 2);
        defer other.close(io);
        try t.expectError(error.HeavyJobLimitConflict, capacityLock(tmp.dir, io, 3));
    }
    const changed = try capacityLock(tmp.dir, io, 3);
    changed.close(io);
}
