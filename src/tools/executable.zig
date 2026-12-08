const std = @import("std");
const builtin = @import("builtin");
const atomic = @import("atomic_file.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

var pinned: ?Pin = null;

pub fn init(a: Allocator, io: Io, home: []const u8) !void {
    if (builtin.os.tag != .macos) return;
    const source = try std.process.executablePathAlloc(io, a);
    defer a.free(source);
    pinned = try Pin.create(a, io, home, source);
}

pub fn deinit(io: Io) void {
    if (pinned) |*pin| pin.close(io);
    pinned = null;
}

pub fn path(io: Io, a: Allocator) ![:0]u8 {
    // Linux resolves this at exec time to the running image, even after atomic replacement.
    if (builtin.os.tag == .linux) return a.dupeSentinel(u8, "/proc/self/exe", 0);
    if (pinned) |pin| return a.dupeSentinel(u8, pin.executable, 0);
    return std.process.executablePathAlloc(io, a);
}

const Pin = struct {
    a: Allocator,
    directory: []const u8,
    executable: []const u8,
    lease: Io.File,

    fn create(a: Allocator, io: Io, home: []const u8, source: []const u8) !Pin {
        const cwd = Io.Dir.cwd();
        const root_path = try std.fs.path.join(a, &.{ home, "executables" });
        defer a.free(root_path);
        _ = try cwd.createDirPathStatus(io, root_path, atomic.private_dir);
        const root_real = try cwd.realPathFileAlloc(io, root_path, a);
        defer a.free(root_real);
        const root = try cwd.openDir(io, root_real, .{ .iterate = true });
        defer root.close(io);

        // Serialize publication and sweeping; a directory without a lease is an abandoned creation.
        const guard = try root.createFile(io, "lock", .{ .truncate = false, .lock = .exclusive, .permissions = atomic.private_file });
        defer guard.close(io);
        var random: [16]u8 = undefined;
        io.random(&random);
        const name = std.fmt.bytesToHex(random, .lower);
        const directory = try std.fs.path.join(a, &.{ root_real, &name });
        errdefer a.free(directory);
        try root.createDir(io, &name, atomic.private_dir);
        errdefer root.deleteTree(io, &name) catch {};
        const dir = try root.openDir(io, &name, .{});
        defer dir.close(io);
        const lease = try dir.createFile(io, "lease", .{ .exclusive = true, .lock = .exclusive, .permissions = atomic.private_file });
        errdefer lease.close(io);
        const executable = try std.fs.path.join(a, &.{ directory, "nib" });
        errdefer a.free(executable);
        cwd.hardLink(source, dir, "nib", io, .{ .follow_symlinks = true }) catch |err| switch (err) {
            error.CrossDevice, error.OperationUnsupported, error.PermissionDenied, error.AccessDenied, error.LinkQuotaExceeded, error.ReadOnlyFileSystem => try cwd.copyFile(source, dir, "nib", io, .{}),
            else => return err,
        };
        try sweep(io, root);
        return .{ .a = a, .directory = directory, .executable = executable, .lease = lease };
    }

    fn close(pin: *Pin, io: Io) void {
        Io.Dir.cwd().deleteTree(io, pin.directory) catch {};
        pin.lease.close(io);
        pin.a.free(pin.executable);
        pin.a.free(pin.directory);
        pin.* = undefined;
    }
};

fn sweep(io: Io, root: Io.Dir) !void {
    var it = root.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or entry.name.len != 32 or std.mem.indexOfNone(u8, entry.name, "0123456789abcdef") != null) continue;
        const dir = root.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        const lease = dir.openFile(io, "lease", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
            if (err == error.FileNotFound) root.deleteTree(io, entry.name) catch {};
            continue;
        };
        defer lease.close(io);
        root.deleteTree(io, entry.name) catch {};
    }
}

test "executable pins survive replacement and sweep only abandoned directories" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    const source = try std.fs.path.join(a, &.{ home, "source" });
    defer a.free(source);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source", .data = "old", .flags = .{ .permissions = .fromMode(0o755) } });
    var first = try Pin.create(a, t.io, home, source);
    defer first.close(t.io);
    const cwd = Io.Dir.cwd();
    try t.expectEqual((try cwd.statFile(t.io, source, .{})).inode, (try cwd.statFile(t.io, first.executable, .{})).inode);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "replacement", .data = "new" });
    try tmp.dir.rename("replacement", tmp.dir, "source", t.io);
    const abandoned = try Pin.create(a, t.io, home, source);
    const abandoned_dir = try a.dupe(u8, abandoned.directory);
    defer a.free(abandoned_dir);
    abandoned.lease.close(t.io);
    a.free(abandoned.executable);
    a.free(abandoned.directory);
    try tmp.dir.createDirPath(t.io, "executables/0123456789abcdef0123456789abcdef");
    try tmp.dir.createDirPath(t.io, "executables/unrelated");
    var second = try Pin.create(a, t.io, home, source);
    const second_dir = try a.dupe(u8, second.directory);
    defer a.free(second_dir);
    const old = try cwd.readFileAlloc(t.io, first.executable, a, .unlimited);
    defer a.free(old);
    const new = try cwd.readFileAlloc(t.io, second.executable, a, .unlimited);
    defer a.free(new);
    try t.expectEqualStrings("old", old);
    try t.expectEqualStrings("new", new);
    try t.expectError(error.FileNotFound, cwd.access(t.io, abandoned_dir, .{}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "executables/0123456789abcdef0123456789abcdef", .{}));
    try tmp.dir.access(t.io, "executables/unrelated", .{});
    second.close(t.io);
    try t.expectError(error.FileNotFound, cwd.access(t.io, second_dir, .{}));
}

test "failed executable pin creation removes its private directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    const missing = try std.fs.path.join(a, &.{ home, "missing" });
    defer a.free(missing);
    try t.expectError(error.FileNotFound, Pin.create(a, t.io, home, missing));
    const root = try tmp.dir.openDir(t.io, "executables", .{ .iterate = true });
    defer root.close(t.io);
    var it = root.iterate();
    const entry = (try it.next(t.io)).?;
    try t.expectEqualStrings("lock", entry.name);
    try t.expectEqual(@as(?Io.Dir.Entry, null), try it.next(t.io));
}
