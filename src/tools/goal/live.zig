const std = @import("std");
const plan = @import("plan.zig");
const Progress = @import("../../session/events.zig").Progress;
const Allocator = std.mem.Allocator;

pub const State = @FieldType(plan.Result, "state");

pub const Activity = struct {
    index: usize,
    agent: []const u8,
    step: u32,
    tool: []const u8 = "",
    file: []const u8 = "",
};

pub const Event = union(enum) {
    states: struct { goal: plan.State, tasks: []const State, times: []const plan.Times },
    activity: Activity,
    preview: @import("../agent/preview.zig").Delta,
};

// The coordinator's stdout is private to its owner. Parallel attempts share this pipe.
var output_mutex: std.Io.Mutex = .init;

pub fn send(io: std.Io, gpa: Allocator, event: Event) void {
    const line = std.fmt.allocPrint(gpa, "{f}\n", .{std.json.fmt(event, .{})}) catch return;
    defer gpa.free(line);
    output_mutex.lockUncancelable(io);
    defer output_mutex.unlock(io);
    std.Io.File.stdout().writeStreamingAll(io, line) catch {};
}

pub fn states(io: std.Io, gpa: Allocator, record: plan.Record) void {
    const results = record.results;
    var buf: [32]State = undefined;
    for (results, 0..) |r, i| buf[i] = r.state;
    send(io, gpa, .{ .states = .{ .goal = record.state, .tasks = buf[0..results.len], .times = record.task_times orelse &.{} } });
}

fn first(items: []const []const u8) []const u8 {
    if (items.len == 0) return "";
    const text = items[0];
    var n = @min(text.len, 256);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

pub fn activity(io: std.Io, gpa: Allocator, index: usize, p: Progress) void {
    send(io, gpa, .{ .activity = .{
        .index = index,
        .agent = p.id,
        .step = p.step,
        .tool = first(p.tools),
        .file = first(p.files),
    } });
}

pub const Row = struct {
    id: []const u8,
    branch: ?[]const u8,
    checkout: ?[]const u8,
    times: plan.Times = .{},
    state: State,
    progress: ?Activity = null,
};

pub const Snapshot = struct {
    id: []const u8,
    rows: []const Row,
    state: plan.State,
};

pub const Board = struct {
    mutex: std.Io.Mutex = .init,
    rows: []Row,
    state: plan.State,
    latest: [32]?std.json.Parsed(Event) = @splat(null),

    pub fn init(a: Allocator, record: plan.Record) !Board {
        const rows = try a.alloc(Row, record.results.len);
        for (rows, record.plan.tasks, record.results) |*row, task, result| {
            row.* = .{
                .id = try a.dupe(u8, task.id),
                .branch = if (task.worktree.branch) |branch| try a.dupe(u8, branch) else null,
                .checkout = if (task.worktree.use) |path| try a.dupe(u8, path) else null,
                .state = result.state,
            };
        }
        return .{ .rows = rows, .state = record.state };
    }

    pub fn deinit(board: *Board) void {
        for (board.latest) |item| if (item) |parsed| parsed.deinit();
    }

    pub fn update(board: *Board, io: std.Io, gpa: Allocator, line: []const u8, streams: *@import("../agent/preview.zig").Streams) bool {
        const parsed = std.json.parseFromSlice(Event, gpa, line, .{ .allocate = .alloc_always }) catch return false;
        if (parsed.value == .preview) {
            streams.update(io, gpa, board, parsed.value.preview);
            parsed.deinit();
            return false;
        }
        board.mutex.lockUncancelable(io);
        defer board.mutex.unlock(io);
        switch (parsed.value) {
            .preview => unreachable,
            .states => |values| if (values.tasks.len == board.rows.len) {
                board.state = values.goal;
                for (board.rows, values.tasks, 0..) |*row, state, i| {
                    if (i < values.times.len) row.times = values.times[i];
                    if (state == .pending or (state == .running and row.state != state)) row.progress = null;
                    row.state = state;
                }
            },
            .activity => |p| if (p.index < board.rows.len) {
                if (board.latest[p.index]) |old| old.deinit();
                board.latest[p.index] = parsed;
                board.rows[p.index].progress = p;
                return true;
            },
        }
        parsed.deinit();
        return true;
    }

    pub fn snapshot(board: *Board, io: std.Io, a: Allocator, id: []const u8) !Snapshot {
        board.mutex.lockUncancelable(io);
        defer board.mutex.unlock(io);
        return .{ .id = try a.dupe(u8, id), .state = board.state, .rows = try @import("../../session/history.zig").copyPayload(a, board.rows) };
    }
};
