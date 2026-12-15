const std = @import("std");
const tools = @import("../../tools.zig");
const sandbox = @import("../../sandbox.zig");
const checkout = @import("worktree.zig");
const Handoff = @import("../../session/log/schema.zig").AgentHandoff;

const Args = struct {
    id: ?[]const u8 = null,
    offset: usize = 0,
    result_ref: ?u64 = null,
    integrated_at: ?[]const u8 = null,
};

const Task = struct {
    id: []const u8,
    busy: bool,
    observed: Handoff,
    integration: []const u8,
};

pub fn handoff(t: *tools.Tools, gpa: std.mem.Allocator, args: []const u8) !sandbox.ToolResult {
    if (t.depth != 0 or t.forked or t.goal_task) return error.ParentSessionRequired;
    if (t.session_id == null) return error.ParentSessionRequired;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const input = std.json.parseFromSliceLeaky(Args, a, args, .{}) catch
        return tools.fail(gpa, "expected {{id?, offset?}} or {{id, result_ref, integrated_at}}", .{});
    if (input.id != null and input.offset != 0) return error.InvalidOffset;
    if ((input.integrated_at == null) != (input.result_ref == null)) return error.IncompleteReceipt;
    if (input.integrated_at) |commit| {
        if (input.id == null) return error.MissingAgentId;
        if (commit.len != 40 and commit.len != 64) return error.InvalidCommit;
        for (commit) |c| if (!std.ascii.isHex(c)) return error.InvalidCommit;
        const root = try std.process.currentPathAlloc(t.io, a);
        const resolved = try checkout.commitId(t, a, t.cancelFlag(), root, commit);
        if (!std.mem.eql(u8, resolved, commit)) return error.InvalidCommit;
    }
    const registry = &t.agent_sessions;
    registry.mutex.lockUncancelable(t.io);
    defer registry.mutex.unlock(t.io);
    var tasks: std.ArrayList(Task) = .empty;
    var next: ?usize = null;
    for (registry.entries.items, 0..) |entry, i| {
        if (i < input.offset) continue;
        if (input.id) |id| if (!std.mem.eql(u8, id, entry.id)) continue;
        if (tasks.items.len == 32) {
            next = i;
            break;
        }
        var row = entry.handoff orelse Handoff{
            .id = entry.id,
            .worktree = if (entry.worktree) |tree| tree.root else null,
        };
        if (input.integrated_at) |commit| {
            if (entry.busy) return error.AgentBusy;
            if (row.result_ref != input.result_ref) return error.StaleAgentResult;
            if (row.integrated_at) |prior| {
                if (!std.mem.eql(u8, prior, commit)) return error.ConflictingReceipt;
            } else {
                row.integrated_at = commit;
                try registry.saveLocked(gpa, t.io, t.background.log orelse return error.AgentLogUnavailable, row);
            }
        }
        try tasks.append(a, .{ .id = entry.id, .busy = entry.busy, .observed = row, .integration = row.integrated_at orelse "unknown" });
    }
    if (input.id != null and tasks.items.len == 0) return error.AgentNotFound;
    return .{ .ok = try std.json.Stringify.valueAlloc(gpa, .{ .tasks = tasks.items, .next_offset = next }, .{}) };
}

test "handoff pages old mappings without exposing child IDs or inferring completion" {
    const t = std.testing;
    var host: tools.Tools = .{ .io = t.io, .home = ".", .session_id = "parent" };
    defer host.agent_sessions.deinit(t.allocator);
    for (1..34) |i| {
        var buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "a{d}", .{i});
        try host.agent_sessions.add(t.allocator, t.io, id, "private-child", i == 33);
    }
    const first = try handoff(&host, t.allocator, "{}");
    defer tools.freeResult(first);
    try t.expect(std.mem.indexOf(u8, first.ok, "private-child") == null);
    const Page = struct { tasks: []const Task, next_offset: ?usize };
    const page = try std.json.parseFromSlice(Page, t.allocator, first.ok, .{});
    defer page.deinit();
    try t.expectEqual(32, page.value.tasks.len);
    try t.expectEqual(32, page.value.next_offset.?);
    try t.expectEqual(.unknown, page.value.tasks[0].observed.outcome);
    try t.expectEqualStrings("unknown", page.value.tasks[0].integration);
    const last = try handoff(&host, t.allocator, "{\"offset\":32}");
    defer tools.freeResult(last);
    const tail = try std.json.parseFromSlice(Page, t.allocator, last.ok, .{});
    defer tail.deinit();
    try t.expectEqual(1, tail.value.tasks.len);
    try t.expect(tail.value.tasks[0].busy);
    try t.expectEqual(null, tail.value.next_offset);
    try t.expectError(error.AgentNotFound, handoff(&host, t.allocator, "{\"id\":\"a34\"}"));
    host.forked = true;
    try t.expectError(error.ParentSessionRequired, handoff(&host, t.allocator, "{}"));
}
