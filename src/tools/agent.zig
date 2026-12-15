const std = @import("std");
const sandbox = @import("../sandbox.zig");
const tools = @import("../tools.zig");
const Tools = tools.Tools;
const fail = tools.fail;
const provider = @import("../provider.zig");
const JsonEvent = events.JsonEvent;
const process = @import("process.zig");
const events = @import("../session/events.zig");
const Progress = events.Progress;

const checkout = @import("agent/worktree.zig");
const Args = struct { prompt: []const u8, title: ?[]const u8 = null, goal_check: ?[]const u8 = null, goal_index: ?usize = null, worktree: ?checkout.Request = null, @"resume": ?[]const u8 = null, fork: bool = false, timeout_ms: i64 = 1_800_000, model: ?[]const u8 = null, effort: ?[]const u8 = null, background: bool = false };

fn shortTitle(args: Args) ?[]const u8 {
    const raw = std.mem.trim(u8, args.title orelse return null, &std.ascii.whitespace);
    if (raw.len == 0) return null;
    var end = @min(raw.len, 512);
    while (end > 0 and end < raw.len and raw[end] & 0xc0 == 0x80) end -= 1;
    const line = raw[0..end];
    return line[0 .. std.mem.indexOfAny(u8, line, "\r\n") orelse line.len];
}

fn label(t: *Tools, args: Args) []const u8 {
    if (t.goals != null) if (shortTitle(args)) |title| return title;
    return args.prompt;
}

pub fn agent(t: *Tools, gpa: std.mem.Allocator, args: []const u8) !sandbox.ToolResult {
    if (@import("builtin").os.tag == .windows) return @import("../tools.zig").fail(gpa, "tools.agent is unavailable in the Windows CLI preview", .{});
    const a = std.json.parseFromSlice(Args, gpa, args, .{ .ignore_unknown_fields = true }) catch
        return fail(gpa, "expected {{ prompt: string, title?: string, worktree?: object, resume?: string, fork?: boolean, timeout_ms?: number, model?: string, effort?: string, background?: boolean }}", .{});
    defer a.deinit();
    const raw = try std.json.parseFromSlice(std.json.Value, gpa, args, .{});
    defer raw.deinit();
    if (t.depth != 0 or t.forked) return fail(gpa, "{s}", .{if (t.forked) "agent is unavailable inside a forked sub-agent" else "agent is unavailable inside a sub-agent"});
    if (raw.value.object.contains("fork") and raw.value.object.contains("resume"))
        return fail(gpa, "fork and resume cannot be passed together", .{});
    if (raw.value.object.get("worktree")) |value| {
        if (value != .object or a.value.worktree == null or !a.value.worktree.?.valid() or
            value.object.count() != @as(usize, if (a.value.worktree.?.use != null) 1 else 3))
            return fail(gpa, "worktree expects {{use: path}} or {{create: path, branch, base}}", .{});
        if (raw.value.object.contains("fork") or raw.value.object.contains("resume"))
            return fail(gpa, "worktree cannot be combined with fork or resume", .{});
    }
    if (a.value.fork and t.forkSnapshot() == null) return fail(gpa, "fork requires a current conversation history", .{});
    if (raw.value.object.get("resume")) |value| {
        if (value != .string) return fail(gpa, "resume must be a string", .{});
    }
    if (a.value.timeout_ms <= 0) return fail(gpa, "timeout_ms must be positive", .{});
    var cfg = t.cfg orelse return error.AgentConfigUnavailable;
    if (a.value.fork) {
        cfg.thinking = t.forkSnapshot().?.thinking;
        cfg.reasoning_effort = t.forkSnapshot().?.reasoning_effort;
    }
    if (a.value.model) |model| cfg.model = model;
    if (a.value.effort) |effort| try cfg.setEffort(effort);
    const id = if (a.value.@"resume") |requested| block: {
        const reserved = t.agent_sessions.reserve(t.io, requested) catch |err| {
            const out: Output = .{ .id = requested };
            return out.result(gpa, 0, @errorName(err), null);
        };
        break :block reserved;
    } else block: {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const binding = if (a.value.worktree) |target| checkout.resolve(t, scratch.allocator(), t.cancelFlag(), target) catch |err| {
            if (target.create) |path| return fail(gpa, "worktree {f}: {s}; check Git state before retrying", .{ std.json.fmt(path, .{}), @errorName(err) });
            return err;
        } else null;
        const allocated = try t.progress.addAgent(gpa, t.io, label(t, a.value), t.runId(), a.value.background, a.value.fork);
        try t.agent_sessions.add(gpa, t.io, allocated, null, true);
        errdefer t.agent_sessions.release(t.io, allocated);
        if (binding) |tree| try t.agent_sessions.setWorktree(gpa, t.io, allocated, tree);
        t.agent_sessions.setFork(t.io, allocated, a.value.fork);
        break :block allocated;
    };
    var transferred = false;
    errdefer if (!transferred) t.agent_sessions.release(t.io, id);
    if (a.value.@"resume" != null)
        try t.progress.restart(gpa, t.io, .{ .id = id, .prompt = label(t, a.value), .run = t.runId(), .background = a.value.background, .fork = t.agent_sessions.isFork(t.io, id), .state = .queued });
    if (cfg.api_key_env != null or cfg.key_source == .store) cfg.api_key = "";
    const fork_input = if (a.value.fork) blk: {
        var copy = t.forkSnapshot().?;
        copy.id = id;
        break :blk try std.json.Stringify.valueAlloc(gpa, @import("agent/input.zig").Input{ .prompt = a.value.prompt, .config = cfg, .fork = copy, .undo_dir = t.undo_dir }, .{});
    } else null;
    defer if (fork_input) |input| gpa.free(input);
    if (a.value.background or (t.background.interactive_cancel != null and t.agent_sessions.worktree(t.io, id) != null)) {
        return t.background.startAgent(t, gpa, args, label(t, a.value), id, fork_input, !a.value.background, &transferred);
    }
    sandbox.tool_identity = .{ .id = id };
    transferred = true;
    return execute(t, gpa, args, t.cancelFlag(), id, t.runId(), false, fork_input, t.cfg);
}

pub fn execute(t: *Tools, gpa: std.mem.Allocator, args: []const u8, cancel: *const std.atomic.Value(bool), id: []const u8, run_id: usize, background: bool, fork_input: ?[]const u8, config: ?provider.Config) !sandbox.ToolResult {
    defer if (!background) t.agent_sessions.release(t.io, id);
    const session = t.agent_sessions.session(t.io, id);
    const binding = t.agent_sessions.worktree(t.io, id);
    const a = try std.json.parseFromSlice(Args, gpa, args, .{ .ignore_unknown_fields = true });
    defer a.deinit();
    var cfg = config orelse return error.AgentConfigUnavailable;
    if (a.value.model) |model| cfg.model = model;
    if (a.value.effort) |effort| try cfg.setEffort(effort);
    var tracker: Tracker = .{
        .t = t,
        .arena = .init(gpa),
        .value = .{ .id = id, .run = run_id, .invocation = t.progress.currentInvocation(t.io, id), .background = background, .fork = t.agent_sessions.isFork(t.io, id), .prompt = label(t, a.value) },
        .title = shortTitle(a.value),
        .goal_index = if (t.goal_task and t.depth == 0) a.value.goal_index else null,
        .output = .{ .id = id, .requested_session = session, .worktree = if (binding) |tree| tree.root else null },
    };
    defer tracker.arena.deinit();
    defer t.addUsage(tracker.output.usage);
    var state: @FieldType(Progress, "state") = .failed;
    var row: @import("../session/log/schema.zig").AgentHandoff = .{
        .id = id,
        .worktree = tracker.output.worktree,
        .base_revision = if (binding) |tree| tree.base_revision else null,
        .outcome = .started,
    };
    try recordHandoff(t, gpa, row);
    defer {
        row.outcome = switch (state) {
            .done => .done,
            .canceled => .canceled,
            .timed_out => .timed_out,
            else => .failed,
        };
        recordHandoff(t, gpa, row) catch {};
    }
    defer {
        tracker.preview("");
        if (t.goals != null) {
            if (tracker.value.agent_times == null) tracker.value.agent_times = .{};
            tracker.value.agent_times.?.ended_ns = events.AgentTimes.now(t.io);
        }
        tracker.value.state = state;
        tracker.publish();
    }
    if (cancel.load(.acquire)) {
        state = .canceled;
        return error.Canceled;
    }
    t.agents_mutex.lockUncancelable(t.io);
    while (t.agents_active >= cfg.limits.agent_concurrency and !cancel.load(.acquire))
        t.agents_changed.waitTimeout(t.io, &t.agents_mutex, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch {};
    const canceled = cancel.load(.acquire);
    if (!canceled) t.agents_active += 1;
    t.agents_mutex.unlock(t.io);
    if (canceled) {
        state = .canceled;
        return error.Canceled;
    }
    if (t.goals != null) tracker.value.agent_times = .{ .started_ns = events.AgentTimes.now(t.io) };
    tracker.publish();
    defer {
        t.agents_mutex.lockUncancelable(t.io);
        t.agents_active -= 1;
        t.agents_changed.signal(t.io);
        t.agents_mutex.unlock(t.io);
    }
    var env = try (t.environ orelse return error.AgentEnvironmentUnavailable).clone(gpa);
    defer env.deinit();
    if (binding) |tree| {
        checkout.clearGitOverrides(&env);
        try env.put("PWD", tree.root);
        if (session != null) {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            var lookup: Tools = .{ .io = t.io, .home = t.home, .data_home = t.data_home, .environ = t.environ, .cfg = cfg };
            const current = checkout.resolve(&lookup, scratch.allocator(), cancel, .{ .use = tree.root }) catch |err| {
                if (err == error.Canceled) {
                    state = .canceled;
                    return error.Canceled;
                }
                return tracker.output.result(gpa, 0, @errorName(err), null);
            };
            if (!tree.eql(current)) return tracker.output.result(gpa, 0, "WorktreeChanged", null);
        }
    }
    const depth = try std.fmt.allocPrint(gpa, "{d}", .{t.depth + 1});
    defer gpa.free(depth);
    try env.put("NIB_AGENT_DEPTH", depth);
    try env.put("NIB_PARENT_SESSION_ID", t.session_id orelse return error.MissingSessionId);
    const executable = try process.selfExecutable(t.io, gpa);
    defer gpa.free(executable);
    if (cfg.api_key_env != null or cfg.key_source == .store) cfg.api_key = "";
    const input = fork_input orelse try std.json.Stringify.valueAlloc(gpa, @import("agent/input.zig").Input{ .prompt = a.value.prompt, .config = cfg, .worktree = binding, .budget = @import("goal/budget.zig").active, .goal_check = if (t.goal_task) a.value.goal_check else null, .undo_dir = if (binding != null) null else t.undo_dir }, .{});
    defer if (fork_input == null) gpa.free(input);
    if (background) t.background.beginTask(t.io, id, a.value.timeout_ms);
    const started = std.Io.Clock.awake.now(t.io);
    var mcp_env: std.ArrayList([]const u8) = .empty;
    defer mcp_env.deinit(gpa);
    try inheritMcp(gpa, cfg, &mcp_env);
    const result = process.run(gpa, t.io, .{
        .spawn = .{ .cwd = if (binding) |tree| .{ .path = tree.root } else .inherit, .argv = if (session) |child| &.{ executable, "ask", "--json", "--agent-input", "--resume", child, "-" } else &.{ executable, "ask", "--json", "--agent-input", "-" }, .environ_map = &env, .stdout = .pipe, .stderr = .ignore },
        .input = input,
        .inherit_api_key = cfg.api_key_env,
        .inherit_env = mcp_env.items,
        .cancel = cancel,
        .timeout_ms = a.value.timeout_ms,
        .termination_grace_ms = 500,
        .on_line = .{ .ctx = &tracker, .emit = Tracker.line },
    }) catch |err| {
        if (cancel.load(.acquire)) {
            state = .canceled;
            return error.Canceled;
        }
        return tracker.output.result(gpa, started.durationTo(std.Io.Clock.awake.now(t.io)).toMilliseconds(), @errorName(err), null);
    };
    defer gpa.free(result.output);
    if (result.stop == null) {
        const tail = if (std.mem.lastIndexOfScalar(u8, result.output, '\n')) |last| result.output[last + 1 ..] else result.output;
        if (tail.len > 0) tracker.capture(tail);
    }
    const output = &tracker.output;
    tracker.value.usage = output.usage;
    if (output.steps) |steps| tracker.value.step = steps;
    if (cancel.load(.acquire) or (if (result.stop) |stop| stop == error.Canceled else false)) {
        state = .canceled;
        return error.Canceled;
    }
    const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(t.io)).toMilliseconds();
    const reason: ?[]const u8 = if (if (result.stop) |stop| stop == error.TimedOut else false) reason: {
        state = .timed_out;
        break :reason "stopped due to timeout";
    } else if (!result.term.success())
        output.failure orelse "AgentFailed (process crashed or exited nonzero)"
    else if (output.failure) |failure| failure else if (!output.ended) "MissingAgentResult" else null;
    if (reason == null) state = .done;
    if (binding) |tree| if (!t.goal_task and output.child_id != null) {
        checkout.observe(t, tracker.arena.allocator(), cancel, tree.root, &row) catch {};
    };
    return output.result(gpa, elapsed_ms, reason, if (state == .timed_out) a.value.timeout_ms else null);
}

fn recordHandoff(t: *Tools, gpa: std.mem.Allocator, row: @import("../session/log/schema.zig").AgentHandoff) !void {
    const log = t.background.log orelse return;
    if (t.goal_task) return;
    t.agent_sessions.mutex.lockUncancelable(t.io);
    defer t.agent_sessions.mutex.unlock(t.io);
    try t.agent_sessions.saveLocked(gpa, t.io, log, row);
}

pub fn inheritMcp(gpa: std.mem.Allocator, cfg: provider.Config, mcp_env: *std.ArrayList([]const u8)) !void {
    for (cfg.mcp_servers) |server| {
        if (!server.enabled) continue;
        try mcp_env.appendSlice(gpa, server.env);
        for (server.env_bindings) |env_binding| {
            const names = try @import("../mcp/templates.zig").references(gpa, env_binding.value);
            defer gpa.free(names);
            try mcp_env.appendSlice(gpa, names);
        }
        if (server.header_env) |name| try mcp_env.append(gpa, name);
    }
}

const Change = struct { path: []const u8, added: usize, removed: usize, created: bool = false };

const Output = struct {
    text: std.ArrayList(u8) = .empty,
    usage: provider.Usage = .{},
    changes: std.ArrayList(Change) = .empty,
    child_id: ?[]const u8 = null,
    requested_session: ?[]const u8 = null,
    worktree: ?[]const u8 = null,
    id: []const u8 = "",
    steps: ?u32 = null,
    ended: bool = false,
    failure: ?[]const u8 = null,

    fn observe(out: *Output, gpa: std.mem.Allocator, a: std.mem.Allocator, bytes: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const value = try std.json.parseFromSliceLeaky(std.json.Value, temp, bytes, .{});
        if (value != .object) return error.InvalidAgentOutput;
        const obj = value.object;
        if (obj.contains("start")) {
            if (out.child_id != null) return error.InvalidAgentOutput;
            const event = try std.json.parseFromValueLeaky(JsonEvent, temp, value, .{});
            if (out.requested_session) |id| {
                if (!std.mem.eql(u8, id, event.start.session_id)) return error.InvalidAgentOutput;
            }
            out.child_id = try a.dupe(u8, event.start.session_id);
        }
        if (obj.get("delta")) |delta| {
            const d = try std.json.parseFromValueLeaky(struct { kind: provider.Kind, text: []const u8 }, temp, delta, .{ .ignore_unknown_fields = true });
            if (d.kind == .text) try out.text.appendSlice(a, d.text);
        }
        if (obj.get("usage")) |usage| out.usage = try std.json.parseFromValueLeaky(provider.Usage, temp, usage, .{ .ignore_unknown_fields = true });
        const completed_run = obj.get("run_end") orelse if (obj.get("background")) |b| (if (b == .object) b.object.get("completion") else null) else null;
        if (completed_run) |run| {
            if (run == .null) return;

            const r = try std.json.parseFromValueLeaky(struct { changes: []const Change = &.{} }, temp, run, .{ .ignore_unknown_fields = true });
            for (r.changes) |change| {
                for (out.changes.items) |*known| {
                    if (!std.mem.eql(u8, known.path, change.path)) continue;
                    known.added += change.added;
                    known.removed += change.removed;
                    known.created = known.created or change.created;
                    break;
                } else {
                    var summary = change;
                    summary.path = try a.dupe(u8, change.path);
                    try out.changes.append(a, summary);
                }
            }
        }
        if (obj.contains("end") or obj.contains("error")) {
            if (out.ended) return error.InvalidAgentOutput;
            const event = try std.json.parseFromValueLeaky(JsonEvent, temp, value, .{ .ignore_unknown_fields = true });
            out.ended = true;
            switch (event) {
                .end => |end| {
                    out.text.clearRetainingCapacity();
                    try out.text.appendSlice(a, end.text);
                    out.usage = end.usage;
                    out.steps = end.steps;
                },
                .@"error" => |err| {
                    out.failure = try a.dupe(u8, err.message);
                    out.usage = err.usage;
                    out.steps = err.steps;
                },
                else => return error.InvalidAgentOutput,
            }
        }
    }

    fn result(out: *const Output, gpa: std.mem.Allocator, elapsed_ms: i64, reason: ?[]const u8, timeout_ms: ?i64) !sandbox.ToolResult {
        if (reason) |message| {
            const detail = if (timeout_ms) |limit|
                try std.fmt.allocPrint(gpa, "subagent stopped due to timeout after {d} ms (limit {d} ms); task id: {s}. Files it changed may be incomplete; inspect them before continuing.", .{ elapsed_ms, limit, out.id })
            else
                try std.fmt.allocPrint(gpa, "subagent: {s} after {d} ms; task id: {s}. Files it changed may be incomplete; inspect them before continuing.", .{ message, elapsed_ms, out.id });
            defer gpa.free(detail);
            return .{ .ok = try std.json.Stringify.valueAlloc(gpa, .{ .ok = false, .id = out.id, .@"error" = detail, .text = out.text.items, .usage = out.usage, .changes = out.changes.items, .worktree = out.worktree }, .{ .emit_null_optional_fields = false }) };
        }
        return .{ .ok = try std.json.Stringify.valueAlloc(gpa, .{ .ok = true, .id = out.id, .text = out.text.items, .usage = out.usage, .changes = out.changes.items, .worktree = out.worktree }, .{ .emit_null_optional_fields = false }) };
    }
};

const Tracker = struct {
    t: *Tools,
    arena: std.heap.ArenaAllocator,
    value: Progress,
    goal_index: ?usize = null,
    title: ?[]const u8 = null,
    completed_steps: u32 = 0,
    reply_started: bool = false,
    pending_reply: bool = false,
    post_run_usage: bool = false,
    output: Output = .{},
    preview_from: usize = 0,

    fn preview(tr: *Tracker, text: []const u8) void {
        const child = tr.output.child_id orelse return;
        const delta: @import("agent/preview.zig").Delta = .{ .child = child, .from = tr.preview_from, .text = text };
        const gpa = tr.arena.child_allocator;
        if (tr.goal_index != null) {
            @import("goal/live.zig").send(tr.t.io, gpa, .{ .preview = delta });
        } else if (tr.t.goals) |manager| manager.streams.update(tr.t.io, gpa, null, delta);
    }

    fn publish(tr: *Tracker) void {
        if (tr.goal_index) |index| {
            if (tr.output.child_id != null) @import("goal/live.zig").activity(tr.t.io, tr.arena.child_allocator, index, tr.value);
            return;
        }
        tr.t.progress.update(tr.arena.child_allocator, tr.t.io, tr.value) catch {};
    }

    fn line(ctx: *anyopaque, bytes: []const u8) void {
        const tr: *Tracker = @ptrCast(@alignCast(ctx));
        tr.capture(bytes);
        tr.observe(bytes) catch {};
    }

    fn capture(tr: *Tracker, bytes: []const u8) void {
        const had_session = tr.output.child_id != null;
        const previous = tr.output.text.items.len;
        tr.output.observe(tr.arena.child_allocator, tr.arena.allocator(), bytes) catch |err| {
            tr.output.failure = @errorName(err);
        };
        if (!tr.output.ended and tr.output.text.items.len > previous) tr.preview(tr.output.text.items[previous..]);
        if (!had_session) if (tr.output.child_id) |session| {
            tr.bindSession(session) catch |err| {
                tr.output.failure = @errorName(err);
                return;
            };
            if (tr.goal_index != null) tr.publish();
        };
    }

    fn bindSession(tr: *Tracker, session: []const u8) !void {
        const t = tr.t;
        const gpa = tr.arena.child_allocator;
        if (t.agent_sessions.session(t.io, tr.value.id)) |known| {
            if (!std.mem.eql(u8, known, session)) return error.AgentSessionMismatch;
            return;
        }
        const log = t.background.log orelse return error.AgentLogUnavailable;
        try log.agentSession(t.io, gpa, .{ .title = tr.title, .id = tr.value.id, .session = session, .fork = tr.value.fork, .worktree = t.agent_sessions.worktree(t.io, tr.value.id) });
        try t.agent_sessions.bind(gpa, t.io, tr.value.id, session);
    }

    fn observe(tr: *Tracker, bytes: []const u8) !void {
        const gpa = tr.arena.child_allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        if (obj.get("step")) |step| {
            tr.preview("");
            if (step == .object) if (step.object.get("from")) |from| {
                if (from == .integer) tr.preview_from = std.math.cast(usize, from.integer) orelse 0;
            };
        } else if (obj.contains("retry") or obj.contains("notice")) {
            tr.preview("");
        }
        const a = tr.arena.allocator();
        if (tr.goal_index != null) {
            if (obj.get("step")) |step| {
                if (step == .object) if (step.object.get("n")) |n| {
                    if (n == .integer) tr.value.step = std.math.cast(u32, n.integer) orelse return;
                    tr.publish();
                };
                return;
            }
            if (obj.contains("delta") or obj.contains("usage")) return;
        }
        if (obj.contains("notice")) {
            tr.pending_reply = false;
            return;
        }
        if (obj.contains("delta")) {
            if (tr.reply_started) return;
            tr.value.step = tr.completed_steps + 1;
            tr.reply_started = true;
        } else if (!obj.contains("run_start") and !obj.contains("usage") and !obj.contains("run_end")) return;
        if (obj.get("run_start")) |code| {
            if (code != .string) return;
            if (tr.pending_reply) {
                tr.completed_steps += 1;
                tr.value.step = tr.completed_steps;
                tr.pending_reply = false;
            }
            var used: std.ArrayList([]const u8) = .empty;
            var rest = code.string;
            while (std.mem.indexOf(u8, rest, "tools.")) |i| {
                rest = rest[i + 6 ..];
                var end: usize = 0;
                while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
                if (end == 0) continue;
                const name = rest[0..end];
                var call = end;
                while (call < rest.len and std.ascii.isWhitespace(rest[call])) call += 1;
                if (call == rest.len or rest[call] != '(') continue;
                for (used.items) |known| {
                    if (std.mem.eql(u8, name, known)) break;
                } else try used.append(a, try a.dupe(u8, name));
            }
            tr.value.tools = used.items;
            tr.value.files = &.{};
        }
        const completed_run = obj.get("run_end") orelse if (obj.get("background")) |b| (if (b == .object) b.object.get("completion") else null) else null;
        if (completed_run) |run| {
            if (run == .null) return;

            const r = try std.json.parseFromValue(struct {
                changes: []const struct { path: []const u8 } = &.{},
                tool_summary: ?struct { files: []const struct { path: []const u8, tool: []const u8 } = &.{} } = null,
            }, gpa, run, .{ .ignore_unknown_fields = true });
            defer r.deinit();
            var files: std.ArrayList([]const u8) = .empty;
            for (r.value.changes) |change| try files.append(a, try a.dupe(u8, change.path));
            if (tr.goal_index != null) if (r.value.tool_summary) |summary| {
                for (summary.files) |file| {
                    if (files.items.len != 0) break;
                    if (std.mem.eql(u8, file.tool, "read")) try files.append(a, try a.dupe(u8, file.path));
                }
            };
            tr.value.files = files.items;
            tr.post_run_usage = true;
        }
        if (obj.get("usage")) |snapshot| {
            const u = try std.json.parseFromValue(provider.Usage, gpa, snapshot, .{ .ignore_unknown_fields = true });
            defer u.deinit();
            tr.value.usage = u.value;
            // Each Run repeats the Step's usage; compaction usage has no following Run.
            if (tr.post_run_usage) {
                tr.post_run_usage = false;
            } else if (tr.reply_started) {
                tr.completed_steps = tr.value.step;
                tr.reply_started = false;
            } else tr.pending_reply = true;
        }
        tr.publish();
    }
};

test "child progress counts Steps rather than Runs and ignores compaction snapshots" {
    const testing = std.testing;
    var t: Tools = .{ .io = testing.io, .home = "/unused" };
    defer t.progress.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    var tr: Tracker = .{
        .t = &t,
        .arena = .init(testing.allocator),
        .value = .{ .id = try t.progress.add(testing.allocator, testing.io, .agent, "child", 0, false), .prompt = "child" },
    };
    defer tr.arena.deinit();
    try tr.observe("{\"delta\":{}}");
    try tr.observe("{\"delta\":{}}");
    try tr.observe("{\"usage\":{\"prompt_tokens\":100}}");
    try tr.observe("{\"run_start\":\"await tools.edit({}); await tools.edit({}); await tools.read({}); typeof tools.agent\"}");
    try testing.expectEqual(@as(u32, 1), tr.value.step);
    try testing.expectEqual(@as(usize, 2), tr.value.tools.len);
    try testing.expectEqualStrings("edit", tr.value.tools[0]);
    try tr.observe("{\"run_end\":{\"changes\":[{\"path\":\"a.zig\",\"diff\":\"unused\"}]}}");
    try testing.expectEqualStrings("a.zig", tr.value.files[0]);
    try tr.observe("{\"usage\":{\"prompt_tokens\":100}}");
    try tr.observe("{\"run_start\":\"await tools.bash({})\"}");
    try testing.expectEqual(@as(u32, 1), tr.value.step);
    try testing.expectEqual(@as(usize, 0), tr.value.files.len);
    try tr.observe("{\"run_end\":{}}");
    try tr.observe("{\"usage\":{\"prompt_tokens\":100}}");
    try tr.observe("{\"usage\":{\"prompt_tokens\":150}}");
    try tr.observe("{\"notice\":\"compacted\"}");
    try tr.observe("{\"delta\":{}}");
    try testing.expectEqual(@as(u32, 2), tr.value.step);
    try tr.observe("{\"usage\":{\"prompt_tokens\":250}}");
    try tr.observe("{\"run_start\":\"tools.read({})\"}");
    try tr.observe("{\"run_end\":{}}");
    try tr.observe("{\"usage\":{\"prompt_tokens\":250}}");
    try tr.observe("{\"usage\":{\"prompt_tokens\":350}}");
    try tr.observe("{\"run_start\":\"tools.read({})\"}");
    try testing.expectEqual(@as(u32, 3), tr.value.step);
    try testing.expectEqual(@as(u64, 350), tr.value.usage.prompt_tokens);
}

test "agent output retains only returned data and terminal text overrides deltas" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Output = .{ .id = "a1" };
    for (0..500) |_| try out.observe(testing.allocator, arena.allocator(), "{\"delta\":{\"kind\":\"reasoning\",\"text\":\"ignored reasoning\"}}");
    try testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try out.observe(testing.allocator, arena.allocator(), "{\"delta\":{\"kind\":\"text\",\"text\":\"partial\"}}");
    try testing.expectEqualStrings("partial", out.text.items);
    try out.observe(testing.allocator, arena.allocator(), "{\"run_end\":{\"changes\":[{\"path\":\"a\",\"added\":2,\"removed\":1,\"created\":true,\"diff\":\"not retained\"}]}}");
    try testing.expectEqualStrings("a", out.changes.items[0].path);
    try out.observe(testing.allocator, arena.allocator(), "{\"background\":{\"kind\":\"run\",\"completion\":{\"changes\":[{\"path\":\"a\",\"added\":3,\"removed\":0}]}}}");
    try testing.expectEqual(@as(usize, 5), out.changes.items[0].added);
    try out.observe(testing.allocator, arena.allocator(), "{\"start\":{\"session_id\":\"0123456789abcdef0123456789abcdef\"}}");
    try out.observe(testing.allocator, arena.allocator(), "{\"end\":{\"text\":\"final\",\"usage\":{\"prompt_tokens\":10},\"steps\":2}}");
    try testing.expectEqualStrings("final", out.text.items);
    try testing.expectEqual(@as(u64, 10), out.usage.prompt_tokens);
    const result = try out.result(testing.allocator, 1, null, null);
    defer tools.freeResult(result);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.ok, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("ok").?.bool);
    try testing.expectEqualStrings("a1", parsed.value.object.get("id").?.string);
    try testing.expect(!parsed.value.object.contains("session"));
}

test "agent failure without output is data and queued user cancellation rejects" {
    const testing = std.testing;
    const out: Output = .{};
    const result = try out.result(testing.allocator, 12, "AgentFailed", null);
    defer tools.freeResult(result);
    try testing.expect(result == .ok);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.ok, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expect(!obj.get("ok").?.bool);
    try testing.expectEqualStrings("", obj.get("text").?.string);
    try testing.expect(!obj.contains("session"));
    var t: Tools = .{ .io = testing.io, .home = "/unused", .cfg = .{ .model = "m", .base_url = "", .api_key = "" }, .agents_active = 4 };
    defer t.progress.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    t.cancel.store(true, .release);
    try testing.expectError(error.Canceled, agent(&t, testing.allocator, "{\"prompt\":\"cancelled\"}"));
    try testing.expectEqual(@as(usize, 4), t.agents_active);
}

test "foreground agent records its ID even when startup fails and continues across Runs" {
    const testing = std.testing;
    var t: Tools = .{ .io = testing.io, .home = "/unused", .cfg = .{ .model = "m", .base_url = "", .api_key = "" } };
    defer t.progress.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    var timing: sandbox.RunTiming = .init(testing.io, .now(testing.io, .awake));
    var host = t.host();
    host.timing = &timing;
    for (0..2) |_| {
        t.cancel.store(false, .release);
        const result = try sandbox.eval(testing.allocator, testing.io, "await tools.agent({prompt: 'child'})", .{}, host, null);
        defer result.deinit(testing.allocator);
        try testing.expect(!result.ok);
        try testing.expectEqual(.failed, t.progress.slots.items[0].value.state);
        t.progress.clear(testing.allocator);
    }
    try testing.expectEqualStrings("a1", timing.entries[0].id.?);
    try testing.expectEqualStrings("a2", timing.entries[1].id.?);
    try testing.expectEqual(@as(?bool, false), timing.entries[0].background);
    try testing.expectEqual(@as(u64, 1), t.progress.next_bash_id);
}

test "execute publishes the reserved invocation on foreground and background cancellation" {
    const testing = std.testing;
    var t: Tools = .{ .io = testing.io, .home = "/unused", .run_id = 1, .cfg = .{ .model = "m", .base_url = "", .api_key = "" } };
    defer t.progress.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    const id = try t.progress.add(testing.allocator, t.io, .agent, "first", 1, false);
    try t.agent_sessions.add(testing.allocator, t.io, id, "child-session", true);
    const first = t.progress.currentInvocation(t.io, id);
    t.cancel.store(true, .release);
    try testing.expectError(error.Canceled, execute(&t, testing.allocator, "{\"prompt\":\"first\"}", &t.cancel, id, 1, false, null, t.cfg));
    try t.progress.restart(testing.allocator, t.io, .{ .id = id, .run = 1, .prompt = "second", .background = true, .state = .queued });
    _ = try t.agent_sessions.reserve(t.io, id);
    defer t.agent_sessions.release(t.io, id);
    const second = t.progress.currentInvocation(t.io, id);
    try testing.expect(second > first);
    try testing.expectError(error.Canceled, execute(&t, testing.allocator, "{\"prompt\":\"second\",\"resume\":\"a1\",\"background\":true}", &t.cancel, id, 1, true, null, t.cfg));
    try testing.expectEqual(@as(usize, 2), t.progress.slots.items.len);
    for (t.progress.slots.items, [_]usize{ first, second }, [_]bool{ false, true }) |slot, invocation, background| {
        try testing.expectEqualStrings("a1", slot.value.id);
        try testing.expectEqual(invocation, slot.value.invocation);
        try testing.expectEqual(background, slot.value.background);
        try testing.expectEqual(.canceled, slot.value.state);
    }
}
