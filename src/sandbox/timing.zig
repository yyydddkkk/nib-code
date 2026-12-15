const std = @import("std");

pub const Execution = struct {
    start_ms_epoch: i64 = 0,
    end_ms_epoch: i64 = 0,

    pub fn now(io: std.Io) i64 {
        return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    }
};

pub const Call = struct {
    name: []const u8,
    start_ms: u64,
    end_ms: u64,
    ok: bool,
    run_index: usize,
    path: ?[]const u8 = null,
    result_bytes: ?u64 = null,
    dispatched: bool = true,
    background: ?bool = null,
    id: ?[]const u8 = null,
    command: ?[]const u8 = null,
    bash_output: ?[]const u8 = null,
    bash_exit: ?i64 = null,
    bash_output_truncated: bool = false,
    bash_timed_out: bool = false,
    search_query: ?[]const u8 = null,
    edit_path: ?[]const u8 = null,
};

pub const Run = struct {
    io: std.Io,
    detail_allocator: ?std.mem.Allocator = null,
    run_cwd: ?[]const u8 = null,
    started: std.Io.Clock.Timestamp,
    run_index: usize = 0,
    entries: [200]Call = undefined,
    count: usize = 0,
    omitted: u64 = 0,
    llm_calls: u64 = 0,
    agent_calls: u64 = 0,
    tool_bytes: u64 = 0,
    output_bytes: u64 = 0,
    bash_preview_bytes: usize = 0,

    pub fn init(io: std.Io, started: std.Io.Clock.Timestamp) Run {
        return .{ .io = io, .started = started };
    }

    pub fn elapsed(r: *const Run) u64 {
        return @intCast(@max(r.started.untilNow(r.io).raw.toMilliseconds(), 0));
    }

    // Dispatch owns reservations; workers complete distinct slots under the sandbox queue mutex.
    pub fn reserve(r: *Run, name: []const u8) ?usize {
        if (std.mem.eql(u8, name, "llm")) r.llm_calls += 1;
        if (std.mem.eql(u8, name, "agent")) r.agent_calls += 1;
        return r.reserveEntry(name);
    }

    pub fn reserveEntry(r: *Run, name: []const u8) ?usize {
        if (r.count == r.entries.len) {
            r.omitted +|= 1;
            return null;
        }
        const index = r.count;
        r.entries[index] = .{
            .name = stableName(name),
            .start_ms = 0,
            .end_ms = 0,
            .ok = false,
            .run_index = r.run_index,
            .result_bytes = 0,
        };
        r.count += 1;
        return index;
    }

    pub fn describe(r: *Run, index: ?usize, name: []const u8, args: []const u8) !void {
        const a = r.detail_allocator orelse return;
        const i = index orelse return;
        if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write")) {
            const parsed = std.json.parseFromSlice(struct { path: []const u8 }, a, args, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const tools = @import("../tools.zig");
            const joined = try tools.joinRelative(a, r.run_cwd, parsed.value.path);
            defer if (joined) |value| a.free(value);
            const path = tools.normalizedPath(r.io, a, joined orelse parsed.value.path) catch return;
            defer a.free(path);
            const cwd = try std.process.currentPathAlloc(r.io, a);
            defer a.free(cwd);
            const shown = if (path.len > cwd.len and std.mem.startsWith(u8, path, cwd) and path[cwd.len] == '/') path[cwd.len + 1 ..] else path;
            r.entries[i].edit_path = try a.dupe(u8, shown);
            return;
        }
        if (std.mem.eql(u8, name, "bash")) {
            const parsed = std.json.parseFromSlice(struct { command: []const u8 }, a, args, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const command = parsed.value.command;
            r.entries[i].command = try maskedPrefix(a, command, 1024);
            return;
        }
        if (std.mem.eql(u8, name, "wait")) {
            r.entries[i].path = try waitDetail(a, args);
            return;
        }
        if (std.mem.eql(u8, name, "mcp") or std.mem.eql(u8, name, "mcp_schema")) {
            const parsed = std.json.parseFromSlice(struct { name: []const u8 }, a, args, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            r.entries[i].path = try a.dupe(u8, parsed.value.name);
            return;
        }
        if (!std.mem.eql(u8, name, "read") and !std.mem.eql(u8, name, "view") and !std.mem.eql(u8, name, "grep") and !std.mem.eql(u8, name, "glob")) return;
        const parsed = std.json.parseFromSlice(struct { path: ?[]const u8 = null, pattern: ?[]const u8 = null }, a, args, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const path = parsed.value.path orelse if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "view")) return else ".";
        r.entries[i].path = try a.dupe(u8, path);
        if (parsed.value.pattern) |query| r.entries[i].search_query = try maskedPrefix(a, query, 256);
    }

    pub fn captureBash(r: *Run, scratch: std.mem.Allocator, index: ?usize, tool_result: @import("../sandbox.zig").ToolResult) void {
        const a = r.detail_allocator orelse return;
        const i = index orelse return;
        const entry = &r.entries[i];
        if (entry.command == null or entry.background == true) return;
        const bytes = switch (tool_result) {
            .ok, .ok_z => |json| json,
            .err => return,
        };
        const parsed = std.json.parseFromSlice(struct { output: ?[]const u8 = null, exit_code: ?i64 = null, timed_out: bool = false }, scratch, bytes, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const output = parsed.value.output orelse return;
        const limit = @min(8192, 32768 -| r.bash_preview_bytes);
        entry.bash_output = maskedPrefix(a, output, limit) catch return;
        entry.bash_exit = parsed.value.exit_code;
        entry.bash_timed_out = parsed.value.timed_out;
        entry.bash_output_truncated = output.len > limit;
        r.bash_preview_bytes += entry.bash_output.?.len;
    }

    pub fn undoReservation(r: *Run, index: ?usize, name: []const u8) void {
        if (std.mem.eql(u8, name, "llm")) r.llm_calls -= 1;
        if (std.mem.eql(u8, name, "agent")) r.agent_calls -= 1;
        if (index) |i| {
            std.debug.assert(i + 1 == r.count);
            r.count -= 1;
        } else {
            r.omitted -= 1;
        }
    }

    pub fn result(r: *Run, index: ?usize, bytes: usize) void {
        r.tool_bytes += bytes;
        if (index) |i| r.entries[i].result_bytes = bytes;
    }

    pub fn complete(r: *Run, index: usize, start_ms: u64, end_ms: u64, ok: bool) void {
        const entry = &r.entries[index];
        entry.start_ms = start_ms;
        entry.end_ms = end_ms;
        entry.ok = ok;
    }
};

fn maskedPrefix(a: std.mem.Allocator, text: []const u8, limit: usize) ![]const u8 {
    const masked = try @import("redaction.zig").mask(a, text, .plain);
    defer if (masked) |m| a.free(m);
    const value = masked orelse text;
    var end = @min(value.len, limit);
    while (end > 0 and end < value.len and value[end] & 0xc0 == 0x80) end -= 1;
    return a.dupe(u8, value[0..end]);
}

fn waitDetail(a: std.mem.Allocator, args: []const u8) !?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, args, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value == .object) return "all pending";
    if (parsed.value != .array) return null;
    const items = parsed.value.array.items;
    if (items.len == 0) return "no tasks";
    var ids: [4][]const u8 = undefined;
    var show_ids = items.len <= ids.len;
    for (items, 0..) |item, i| {
        if (item != .string) return null;
        const id = item.string;
        if (id.len < 2 or id.len > 12 or std.mem.indexOfScalar(u8, "abr", id[0]) == null or std.mem.indexOfNone(u8, id[1..], "0123456789") != null) show_ids = false;
        if (i < ids.len) ids[i] = id;
    }
    if (!show_ids) return try std.fmt.allocPrint(a, "{d} task{s}", .{ items.len, if (items.len == 1) "" else "s" });
    return try std.mem.join(a, ", ", ids[0..items.len]);
}

fn stableName(name: []const u8) []const u8 {
    inline for (.{ "mcp", "mcp_schema", "read", "view", "write", "edit", "grep", "glob", "bash", "checks", "stop", "wait", "fetch", "search", "agent", "llm", "sleep" }) |known| {
        if (std.mem.eql(u8, name, known)) return known;
    }
    return "unknown";
}

test "wait timing labels requested tasks without changing arguments" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var r: Run = .init(t.io, .now(t.io, .awake));
    r.detail_allocator = arena.allocator();
    const cases = .{
        .{ "{}", "all pending" },
        .{ "[]", "no tasks" },
        .{ "[\"b1\",\"a2\",\"r3\"]", "b1, a2, r3" },
        .{ "[\"b1\",\"b2\",\"b3\",\"b4\",\"b5\"]", "5 tasks" },
        .{ "[\"not an id\\n\"]", "1 task" },
    };
    inline for (cases) |c| {
        const i = r.reserve("wait").?;
        try r.describe(i, "wait", c[0]);
        try t.expectEqualStrings(c[1], r.entries[i].path.?);
    }
    const invalid = r.reserve("wait").?;
    try r.describe(invalid, "wait", "[1]");
    try t.expect(r.entries[invalid].path == null);
}

test "bounded calls retain dispatch order and count omitted invocations" {
    const t = std.testing;
    var r: Run = .init(t.io, .now(t.io, .awake));
    for (0..203) |i| {
        r.run_index = i / 100;
        if (r.reserve("bash")) |index| r.complete(index, i, i + 10, i % 2 == 0);
    }
    try t.expectEqual(@as(usize, 200), r.count);
    try t.expectEqual(@as(u64, 3), r.omitted);
    try t.expectEqual(@as(usize, 1), r.entries[199].run_index);
    try t.expectEqual(@as(u64, 209), r.entries[199].end_ms);
    try t.expect(!r.entries[199].ok);
    try t.expect(r.entries[0].ok);
}

test "names survive source mutation and collector copies" {
    const t = std.testing;
    var r: Run = .init(t.io, .now(t.io, .awake));
    var name = [_]u8{ 'r', 'e', 'a', 'd' };
    _ = r.reserve(&name);
    _ = r.reserve("custom");
    name[0] = 'x';
    const copy = r;
    r = .init(t.io, .now(t.io, .awake));
    try t.expectEqualStrings("read", copy.entries[0].name);
    try t.expectEqualStrings("unknown", copy.entries[1].name);
}

test "failed dispatch releases its reservation including overflow" {
    const t = std.testing;
    var r: Run = .init(t.io, .now(t.io, .awake));
    r.undoReservation(r.reserve("read"), "read");
    try t.expectEqual(@as(usize, 0), r.count);
    for (0..200) |_| _ = r.reserve("read");
    r.undoReservation(r.reserve("read"), "read");
    try t.expectEqual(@as(usize, 200), r.count);
    try t.expectEqual(@as(u64, 0), r.omitted);
}

test "delegation counts include overflow and exclude failed dispatch" {
    const t = std.testing;
    var r: Run = .init(t.io, .now(t.io, .awake));
    r.undoReservation(r.reserve("agent"), "agent");
    try t.expectEqual(@as(u64, 0), r.agent_calls);
    for (0..205) |_| _ = r.reserve("agent");
    _ = r.reserve("llm");
    r.undoReservation(r.reserve("llm"), "llm");
    try t.expectEqual(@as(u64, 205), r.agent_calls);
    try t.expectEqual(@as(u64, 1), r.llm_calls);
    try t.expectEqual(@as(u64, 6), r.omitted);
}
