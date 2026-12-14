const std = @import("std");
const atomic = @import("../atomic_file.zig");
const worktree = @import("../agent/worktree.zig");
const Allocator = std.mem.Allocator;
const Usage = @import("../../provider.zig").Usage;

pub const Task = struct {
    id: []const u8,
    prompt: []const u8,
    worktree: worktree.Request,
    check: []const u8,
    after: []const []const u8 = &.{},
    integrate: bool = false,
};

pub const Plan = struct {
    id: []const u8,
    objective: []const u8,
    acceptance: []const u8,
    tasks: []const Task,
    max_requests: u32 = 200,
    max_attempts: u8 = 3,
    timeout_ms: i64 = 3_600_000,

    pub fn index(p: Plan, id: []const u8) ?usize {
        for (p.tasks, 0..) |task, i| if (std.mem.eql(u8, task.id, id)) return i;
        return null;
    }

    pub fn validate(p: Plan) !void {
        if (!validId(p.id) or blank(p.objective) or blank(p.acceptance)) return error.InvalidGoal;
        if (p.tasks.len == 0 or p.tasks.len > 32) return error.InvalidGoalTaskCount;
        if (p.max_requests == 0 or p.max_requests > 10000 or p.max_attempts == 0 or p.max_attempts > 10 or
            p.timeout_ms <= 0 or p.timeout_ms > 86_400_000) return error.InvalidGoalBudget;
        for (p.tasks, 0..) |task, i| {
            if (!validId(task.id) or blank(task.prompt) or blank(task.check) or p.index(task.id).? != i) return error.InvalidGoalTask;
            const wt = task.worktree;
            if (!wt.valid()) return error.InvalidGoalWorktree;
            const root = wt.use orelse wt.create.?;
            if (blank(root)) return error.InvalidGoalWorktree;
            for (p.tasks[0..i]) |other| {
                if (std.mem.eql(u8, root, other.worktree.use orelse other.worktree.create.?)) return error.DuplicateGoalWorktree;
            }
            if (task.integrate and (task.after.len < 2 or wt.create == null)) return error.InvalidIntegrationTask;
            if (task.after.len > p.tasks.len) return error.InvalidGoalDependency;
            for (task.after, 0..) |dep, j| {
                _ = p.index(dep) orelse return error.UnknownGoalDependency;
                for (task.after[0..j]) |previous| if (std.mem.eql(u8, previous, dep)) return error.DuplicateGoalDependency;
            }
            if (wt.base) |base| if (std.mem.startsWith(u8, base, "@task:")) {
                for (task.after) |dep| {
                    if (std.mem.eql(u8, dep, base[6..])) break;
                } else return error.MissingGoalDependency;
            };
        }
        var seen: [32]bool = @splat(false);
        for (0..p.tasks.len) |_| {
            for (p.tasks, 0..) |task, i| {
                if (seen[i]) continue;
                for (task.after) |dep| {
                    if (!seen[p.index(dep).?]) break;
                } else {
                    seen[i] = true;
                    break;
                }
            } else return error.CyclicGoalDependencies;
        }
    }
};

pub fn blank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 48) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub const Report = struct {
    text: []const u8,
    passed: bool = false,
    evidence: []const u8 = "",
    revision: ?[]const u8 = null,
};

pub const Result = struct {
    state: enum { pending, running, verified, failed, blocked, interrupted } = .pending,
    attempts: u8 = 0,
    agent: ?[]const u8 = null,
    root: ?[]const u8 = null,
    report: ?Report = null,
    usage: Usage = .{},
    correction: ?[]const u8 = null,
    base: ?[]const u8 = null,
};

pub const State = enum { running, completed, blocked, canceled, interrupted };

pub const Times = @import("../../session/events.zig").AgentTimes;

pub const Record = struct {
    task_times: ?[]Times = null,
    plan: Plan,
    owner: []const u8,
    cwd: []const u8,
    deadline_ms: i64,
    coordinator: ?[]const u8 = null,
    state: State = .running,
    message: []const u8 = "",
    results: []Result,
    reviews: u16 = 0,
    review_usage: Usage = .{},

    pub fn revise(r: *Record, i: usize, prompt: []const u8) void {
        r.results[i].state = .pending;
        r.results[i].correction = prompt;
        var changed: [32]bool = @splat(false);
        changed[i] = true;
        for (0..r.results.len) |_| {
            var more = false;
            for (r.plan.tasks, r.results, 0..) |task, *result, j| {
                if (changed[j]) continue;
                for (task.after) |id| {
                    if (!changed[r.plan.index(id).?]) continue;
                    changed[j] = true;
                    more = true;
                    if (result.state != .interrupted) {
                        result.state = .pending;
                        result.correction = "A prerequisite changed; recheck the new input before continuing.";
                    }
                    break;
                }
            }
            if (!more) break;
        }
    }

    pub fn save(r: Record, io: std.Io, gpa: Allocator, dir: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try std.fs.path.join(a, &.{ dir, "state.json" });
        const bytes = try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false });
        _ = try atomic.replace(io, a, path, bytes, .{ .permissions = atomic.private_file, .sync = true });
    }

    pub fn load(io: std.Io, a: Allocator, dir: []const u8) !Record {
        const path = try std.fs.path.join(a, &.{ dir, "state.json" });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
        const r = try std.json.parseFromSliceLeaky(Record, a, bytes, .{});
        try r.plan.validate();
        if (r.results.len != r.plan.tasks.len) return error.InvalidGoalRecord;
        if (r.task_times) |times| if (times.len != r.results.len) return error.InvalidGoalRecord;
        return r;
    }
};

pub fn ownerLock(io: std.Io, dir: []const u8) !std.Io.File {
    return std.Io.Dir.cwd().openFile(io, dir, .{ .lock = .exclusive, .lock_nonblocking = true });
}

pub fn isOwned(io: std.Io, dir: []const u8) !bool {
    const file = ownerLock(io, dir) catch |err| switch (err) {
        error.WouldBlock => return true,
        else => return err,
    };
    file.close(io);
    return false;
}

pub fn now(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

test "goal plans reject ambiguous ids, missing prerequisites, cycles and implicit inputs" {
    const t = std.testing;
    var tasks = [_]Task{
        .{ .id = "a", .prompt = "one", .worktree = .{ .use = "one" }, .check = "test one" },
        .{ .id = "b", .prompt = "two", .worktree = .{ .create = "two", .branch = "b", .base = "@task:a" }, .check = "test two", .after = &.{"a"} },
    };
    const p: Plan = .{ .id = "example", .objective = "example", .acceptance = "both pass", .tasks = &tasks };
    try p.validate();
    tasks[0].after = &.{"b"};
    try t.expectError(error.CyclicGoalDependencies, p.validate());
    tasks[0].after = &.{"c"};
    try t.expectError(error.UnknownGoalDependency, p.validate());
    tasks[0].after = &.{};
    tasks[1].after = &.{};
    try t.expectError(error.MissingGoalDependency, p.validate());
    tasks[1].id = "a";
    try t.expectError(error.InvalidGoalTask, p.validate());
}
