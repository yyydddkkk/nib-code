const std = @import("std");
const tools = @import("../../tools.zig");
const sandbox = @import("../../sandbox.zig");
const registry = @import("registry.zig");
const WorkingDir = @import("../working_dir.zig").WorkingDir;
const Allocator = std.mem.Allocator;

const Snapshot = struct {
    worktree: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    dirty: ?bool = null,
};

pub const Check = struct {
    name: []const u8,
    cwd: []const u8,
    origin: ?tools.RunOrigin = null,
    background: bool,
    before: Snapshot = .{},
    after: Snapshot = .{},
    reported_counts: ?Counts = null,

    pub fn report(self: *Check, a: Allocator, output: []const u8) void {
        const text = std.mem.trimEnd(u8, output, &std.ascii.whitespace);
        const last = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| text[i + 1 ..] else text;
        const prefix = "nib-check: ";
        if (last.len > 1024 or !std.mem.startsWith(u8, last, prefix)) return;
        const counts = std.json.parseFromSliceLeaky(Counts, a, last[prefix.len..], .{}) catch return;
        if (counts.passed != null or counts.failed != null or counts.skipped != null) self.reported_counts = counts;
    }
};

const Counts = struct { passed: ?u32 = null, failed: ?u32 = null, skipped: ?u32 = null };

const Comparison = enum { same_clean_revision, changed, indeterminate };

fn compare(left: Snapshot, right: Snapshot) Comparison {
    const root = left.worktree orelse return .indeterminate;
    if (!std.mem.eql(u8, root, right.worktree orelse return .indeterminate)) return .changed;
    const rev = left.revision orelse return .indeterminate;
    if (!std.mem.eql(u8, rev, right.revision orelse return .indeterminate)) return .changed;
    const dirty = left.dirty orelse return .indeterminate;
    if (dirty != (right.dirty orelse return .indeterminate)) return .changed;
    return if (dirty) .indeterminate else .same_clean_revision;
}

pub fn observe(t: *tools.Tools, a: Allocator, cancel: *const std.atomic.Value(bool), cwd: []const u8) Snapshot {
    if (@import("builtin").os.tag == .windows or cancel.load(.acquire)) return .{};
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const root = @import("../../session/instructions.zig").projectRoot(t.io, tmp, cwd) catch return .{};
    const marker = std.fs.path.join(tmp, &.{ root, ".git" }) catch return .{};
    std.Io.Dir.cwd().access(t.io, marker, .{}) catch return .{};
    const output = @import("../agent/worktree.zig").porcelainStatus(t, tmp, cancel, root) catch return .{};
    var snapshot = Snapshot{ .worktree = a.dupe(u8, root) catch return .{}, .dirty = false };
    var fields = std.mem.splitScalar(u8, output, 0);
    const prefix = "# branch.oid ";
    while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, prefix)) {
            const oid = field[prefix.len..];
            if (oid.len == 40 or oid.len == 64) snapshot.revision = a.dupe(u8, oid) catch null;
        } else if (field.len != 0 and field[0] != '#') {
            snapshot.dirty = true;
            break;
        }
    }
    return snapshot;
}

const Attempt = struct {
    id: []const u8,
    name: []const u8,
    cwd: []const u8,
    run: usize,
    output_ref: struct { origin: ?tools.RunOrigin, bash_id: []const u8, background: bool },
    status: []const u8,
    exit_code: ?u8,
    reported_counts: ?Counts,
    before: Snapshot,
    after: Snapshot,
    inputs: Comparison,
    vs_current: Comparison,
};

pub fn checks(t: *tools.Tools, gpa: Allocator, args: []const u8) !sandbox.ToolResult {
    const log = t.background.log orelse return error.SessionLogUnavailable;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Args = struct { name: ?[]const u8 = null, cwd: ?[]const u8 = null, offset: usize = 0 };
    const input = std.json.parseFromSliceLeaky(Args, a, args, .{}) catch
        return tools.fail(gpa, "expected {{name?: string, cwd?: string, offset?: number}}", .{});
    const cwd = try WorkingDir.open(t, gpa, input.cwd, t.runCwd());
    defer cwd.close(t, gpa);
    const current = observe(t, a, t.cancelFlag(), cwd.path);

    // Only scan the committed prefix; a concurrent background writer can keep appending.
    log.mutex.lockUncancelable(t.io);
    const end = log.offset;
    log.mutex.unlock(t.io);
    var buffer: [8192]u8 = undefined;
    var reader = log.file.reader(t.io, &buffer);
    var lines = @import("../../session/log/lines.zig").Lines.init(gpa, &reader.interface);
    defer lines.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var attempts: std.ArrayList(Attempt) = .empty;
    var matched: usize = 0;
    var next: ?usize = null;
    while (lines.offset < end) {
        if (t.cancelFlag().load(.acquire)) return error.Canceled;
        const line = try lines.next() orelse break;
        if (std.mem.indexOf(u8, line, "\"check\":") == null) continue;
        defer _ = scratch.reset(.retain_capacity);
        const record = std.json.parseFromSliceLeaky(struct { bash: ?registry.Event = null }, scratch.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
        const event = record.bash orelse continue;
        const check = event.check orelse continue;
        if (event.state != .finished) continue;
        if (input.name) |name| if (!std.mem.eql(u8, name, check.name)) continue;
        matched += 1;
        if (matched <= input.offset) continue;
        if (attempts.items.len == 32) {
            next = matched - 1;
            break;
        }
        const inputs = compare(check.before, check.after);
        const now = compare(check.before, current);
        const attempt: Attempt = .{
            .id = event.id,
            .name = check.name,
            .cwd = check.cwd,
            .run = event.run,
            .output_ref = .{ .origin = check.origin, .bash_id = event.id, .background = check.background },
            .status = if (event.superseded_by != null) "superseded" else if (event.status) |status| @tagName(status) else "unknown",
            .exit_code = event.exit_code,
            .reported_counts = check.reported_counts,
            .before = check.before,
            .after = check.after,
            .inputs = inputs,
            .vs_current = if (now == .changed) .changed else if (inputs == .same_clean_revision) now else .indeterminate,
        };
        try attempts.append(a, try @import("../../session/history.zig").copyPayload(a, attempt));
    }
    return .{ .ok = try std.json.Stringify.valueAlloc(gpa, .{ .current = current, .attempts = attempts.items, .next_offset = next }, .{}) };
}

test "only a final explicit report supplies counts, preserving missing and zero" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var check: Check = .{ .cwd = ".", .name = "suite", .background = false };
    for ([_][]const u8{
        "890 passed",
        "nib-check: {\"passed\":891}\nmore output",
        "nib-check: {\"failed\":-1}",
        "nib-check: {\"passed\":2,\"passed\":3}",
        "nib-check: {}",
    }) |output| {
        check.report(arena.allocator(), output);
        try t.expectEqual(null, check.reported_counts);
    }
    check.report(arena.allocator(), "log\nnib-check: {\"passed\":890,\"failed\":0}\r\n");
    try t.expectEqualDeep(Counts{ .passed = 890, .failed = 0 }, check.reported_counts.?);
}

test "dirty check inputs never compare equal based on HEAD alone" {
    const t = std.testing;
    const clean = Snapshot{ .worktree = "/a", .revision = "a", .dirty = false };
    var other = clean;
    try t.expectEqual(.same_clean_revision, compare(clean, other));
    other.dirty = true;
    try t.expectEqual(.changed, compare(clean, other));
    try t.expectEqual(.indeterminate, compare(other, other));
    try t.expectEqual(.indeterminate, compare(clean, .{}));
    other = clean;
    other.revision = "b";
    try t.expectEqual(.changed, compare(clean, other));
    other = clean;
    other.worktree = "/b";
    try t.expectEqual(.changed, compare(clean, other));
}
