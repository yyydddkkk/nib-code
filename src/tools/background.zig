const std = @import("std");
const Tools = @import("../tools.zig").Tools;
const agent = @import("agent.zig");
const bash = @import("bash.zig");
const Inbox = @import("../session/inbox.zig").Inbox;
const Log = @import("../session/log.zig").Log;
const BackgroundEvent = @import("../session/events.zig").Background;
const output = @import("../session/output.zig");

pub const Background = struct {
    mutex: std.Io.Mutex = .init,
    // Join/reap/destruction serialize here; workers only acquire mutex.
    lifecycle: std.Io.Mutex = .init,
    jobs: std.ArrayList(*Job) = .empty,
    cancel: std.atomic.Value(bool) = .init(false),
    interactive_cancel: ?*const std.atomic.Value(bool) = null,
    inbox: ?*Inbox = null,
    log: ?*Log = null,
    turn_step: u32 = 0,
    bash_active: usize = 0,
    stop_requests: std.ArrayList([]const u8) = .empty,
    runs: std.ArrayList(*@import("../session/run_job.zig").Job) = .empty,

    pub const bash_limit = @import("../sandbox.zig").tool_concurrency;

    const Job = struct {
        t: *Tools,
        gpa: std.mem.Allocator,
        args: []u8,
        prompt: []u8,
        description: []u8 = &.{},
        registered_ms: i64 = 0,
        started_ms: ?i64 = null,
        ended_ms: ?i64 = null,
        deadline_ms: ?i64 = null,
        state: []const u8 = "queued",
        id: []u8,
        kind: BackgroundEvent.Kind,
        detached: bool = false,
        worktree: bool = false,
        foreground: bool = false,
        direct_result: ?@import("../sandbox.zig").ToolResult = null,
        cfg: ?@import("../provider.zig").Config = null,
        fork_input: ?[]u8 = null,
        cancel: std.atomic.Value(bool) = .init(false),
        run: usize,
        origin: ?@import("../tools.zig").RunOrigin = null,
        invocation: usize = 0,
        thread: ?std.Thread = null,
        done: std.atomic.Value(bool) = .init(false),
        completed: std.Io.Event = .unset,
        announced: bool = false,
        delivered: bool = false,
        failure: ?anyerror = null,
        execution: @import("../sandbox/timing.zig").Execution = .{},

        fn join(job: *Job) void {
            if (job.thread) |thread| {
                thread.join();
                job.thread = null;
            }
        }

        fn reap(job: *Job) void {
            if (!job.done.load(.acquire)) return;
            job.join();
            job.gpa.free(job.args);
            job.gpa.free(job.prompt);
            if (job.fork_input) |input| job.gpa.free(input);
            job.fork_input = null;
            job.args = &.{};
            job.prompt = &.{};
        }

        fn destroy(job: *Job) void {
            job.gpa.free(job.args);
            job.gpa.free(job.prompt);
            if (job.fork_input) |input| job.gpa.free(input);
            job.fork_input = null;
            job.gpa.free(job.description);
            job.gpa.free(job.id);
            job.gpa.destroy(job);
        }

        fn work(job: *Job) void {
            job.finish() catch |err| {
                if (job.kind == .agent) job.t.agent_sessions.release(job.t.io, job.id);
                job.failure = err;
            };
            if (job.kind == .bash) {
                const bg = &job.t.background;
                bg.mutex.lockUncancelable(job.t.io);
                bg.bash_active -= 1;
                bg.mutex.unlock(job.t.io);
            }
            const bg = &job.t.background;
            bg.mutex.lockUncancelable(job.t.io);
            job.ended_ms = @import("../sandbox/timing.zig").Execution.now(job.t.io);
            if (job.cancel.load(.acquire) and !std.mem.eql(u8, job.state, "superseded")) job.state = "canceled";
            bg.mutex.unlock(job.t.io);
            job.done.store(true, .release);
            job.completed.set(job.t.io);
        }

        fn finish(job: *Job) !void {
            const gpa = job.gpa;
            const t = job.t;
            var bash_outcome: bash.Outcome = .unknown;
            const result = switch (job.kind) {
                .agent => agent.execute(t, gpa, job.args, &job.cancel, job.id, job.run, true, job.fork_input, job.cfg),
                .run => unreachable,
                .bash => bash.executeBackground(t, gpa, job.args, &job.cancel, .{ .id = job.id, .run = job.run, .background = true, .kind = .bash, .prompt = "" }, &job.execution, &bash_outcome, job.origin),
            } catch |err| try @import("../tools.zig").fail(gpa, "{s}", .{@errorName(err)});
            if (job.worktree) {
                const bg = &t.background;
                bg.mutex.lockUncancelable(t.io);
                if (job.foreground) {
                    job.direct_result = result;
                    job.state = taskState(gpa, result);
                    bg.mutex.unlock(t.io);
                    t.agent_sessions.release(t.io, job.id);
                    return;
                }
                bg.mutex.unlock(t.io);
            }
            defer switch (result) {
                inline else => |bytes| gpa.free(bytes),
            };
            try job.deliver(result, bash_outcome);
        }

        fn deliver(job: *Job, result: @import("../sandbox.zig").ToolResult, bash_outcome: bash.Outcome) !void {
            const t = job.t;
            const gpa = job.gpa;
            const bg = &t.background;
            const bash_status = if (bash_outcome == .reported) bash_outcome.reported else null;
            const state = if (job.kind == .bash) switch (bash_outcome) {
                .reported => |status| if (status.elapsed_ms != null) "timed_out" else if (status.exit_code == 0) "done" else "failed",
                .canceled => "canceled",
                .superseded => "superseded",
                .unknown => "failed",
            } else taskState(gpa, result);
            bg.mutex.lockUncancelable(t.io);
            job.state = state;
            const detached = job.detached;
            bg.mutex.unlock(t.io);
            if (!job.worktree and t.background.cancel.load(.acquire)) {
                if (job.kind == .agent) t.agent_sessions.release(t.io, job.id);
                return;
            }
            const json = try messageResult(gpa, job.kind, job.id, result);
            defer gpa.free(json);
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
            defer parsed.deinit();
            const ok = std.mem.eql(u8, state, "done") or std.mem.eql(u8, state, "superseded");
            const execution = if (job.execution.end_ms_epoch > 0) job.execution else null;
            const prefix = if (job.kind == .bash)
                try bashPrefix(gpa, job.id, bash_outcome, execution)
            else
                try std.fmt.allocPrint(gpa, "[background {s} {s} finished]\n", .{ @tagName(job.kind), job.id });
            defer gpa.free(prefix);
            const outputs_dir = try t.outputsDir(gpa);
            defer if (outputs_dir) |dir| gpa.free(dir);
            const bash_body: []const u8 = if (bash_status != null) parsed.value.object.get("output").?.string else "";
            const heading: ?[]u8 = if (bash_status) |status| blk: {
                if (status.elapsed_ms) |elapsed| break :blk try std.fmt.allocPrint(gpa, "timed out after {d} ms\n\n", .{elapsed});
                if (status.exit_code) |code| break :blk try std.fmt.allocPrint(gpa, "exit_code: {d}\n\n", .{code});
                break :blk try gpa.dupe(u8, "exit_code: null\n\n");
            } else null;
            defer if (heading) |text| gpa.free(text);
            const full_bash = if (heading) |text| try std.mem.concat(gpa, u8, &.{ text, bash_body }) else null;
            defer if (full_bash) |text| gpa.free(text);
            const full_text: ?[]const u8 = if (full_bash) |text| text else if (job.kind == .agent) blk: {
                const value = parsed.value.object.get("text") orelse break :blk null;
                break :blk if (value == .string) value.string else null;
            } else null;
            const save: ?output.Save = if (outputs_dir) |dir| .{ .io = t.io, .dir = dir } else null;
            const message = try output.renderMessage(gpa, prefix, json, if (job.cfg) |cfg| cfg.limits.run_output_bytes else output.max_bytes, .{
                .save = save,
                .raw_full = full_text,
                .truncated = if (heading) |text| .{ .heading = text, .body = bash_body } else null,
            });
            defer message.deinit(gpa);
            const inbox = bg.inbox.?;
            if (job.kind == .agent) {
                t.agent_sessions.mutex.lockUncancelable(t.io);
                defer t.agent_sessions.mutex.unlock(t.io);
                _ = try inbox.enqueueBackground(gpa, t.io, job.id, job.kind, .finished, ok, message.text, detached, job.invocation, execution);
                t.agent_sessions.releaseLocked(job.id);
            } else {
                const completion: ?@import("../session/inbox.zig").BashCompletion = if (bash_status) |value| .{ .status = value, .output_path = message.output_path } else null;
                _ = try inbox.enqueueCompletion(gpa, t.io, job.id, job.kind, .finished, ok, message.text, job.detached, job.invocation, null, execution, null, completion);
            }
        }
    };

    pub fn start(bg: *Background, t: *Tools, gpa: std.mem.Allocator, kind: BackgroundEvent.Kind, args: []const u8, prompt: []const u8) ![]u8 {
        return (try bg.startWithId(t, gpa, kind, args, prompt, null, null, false)).result;
    }

    pub fn startAgent(bg: *Background, t: *Tools, gpa: std.mem.Allocator, args: []const u8, prompt: []const u8, id: []const u8, fork_input: ?[]const u8, foreground: bool, transferred: *bool) !@import("../sandbox.zig").ToolResult {
        const started = try bg.startWithId(t, gpa, .agent, args, prompt, id, fork_input, foreground);
        transferred.* = true;
        if (!foreground) return .{ .ok = started.result };
        gpa.free(started.result);
        const job = started.job;
        while (true) {
            bg.mutex.lockUncancelable(t.io);
            if (job.done.load(.acquire)) {
                defer bg.mutex.unlock(t.io);
                if (job.failure) |err| return err;
                const result = job.direct_result.?;
                job.direct_result = null;
                return result;
            }
            // The mutex transfers result ownership from the waiting Run to the Session inbox.
            const canceled = t.cancelFlag().load(.acquire);
            if (canceled and job.direct_result == null and bg.interactive_cancel.?.load(.acquire)) {
                defer bg.mutex.unlock(t.io);
                job.foreground = false;
                job.delivered = false;
                try bg.log.?.background(t.io, gpa, .{ .id = job.id, .kind = .agent, .state = .started }, bg.turn_step);
                return error.Canceled;
            }
            bg.mutex.unlock(t.io);
            if (canceled) job.cancel.store(true, .release);
            job.completed.waitTimeout(t.io, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch {};
        }
    }

    fn startWithId(bg: *Background, t: *Tools, gpa: std.mem.Allocator, kind: BackgroundEvent.Kind, args: []const u8, prompt: []const u8, task_id: ?[]const u8, fork_input: ?[]const u8, foreground: bool) !struct { job: *Job, result: []u8 } {
        bg.lifecycle.lockUncancelable(t.io);
        defer bg.lifecycle.unlock(t.io);
        bg.mutex.lockUncancelable(t.io);
        defer bg.mutex.unlock(t.io);
        if (bg.cancel.load(.acquire) or (bg.interactive_cancel != null and bg.interactive_cancel.?.load(.acquire))) return error.Canceled;
        if (bg.inbox == null) return error.BackgroundUnavailable;
        if (kind == .bash and bg.bash_active >= bash_limit) return error.BackgroundBashLimit;
        const log = bg.log orelse return error.BackgroundUnavailable;
        const detached = if (kind == .bash) blk: {
            const parsed = try std.json.parseFromSlice(struct { detached: bool = false }, gpa, args, .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            break :blk parsed.value.detached;
        } else false;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        const progress_id = task_id orelse try t.progress.add(gpa, t.io, kind, prompt, t.runId(), true);
        if (detached) try t.progress.update(gpa, t.io, .{ .id = progress_id, .run = t.runId(), .kind = kind, .background = true, .detached = true, .prompt = prompt, .state = .queued });
        const id = try gpa.dupe(u8, progress_id);
        errdefer gpa.free(id);
        const copy = try gpa.dupe(u8, args);
        errdefer gpa.free(copy);
        const prompt_copy = try gpa.dupe(u8, prompt);
        errdefer gpa.free(prompt_copy);
        const result = try std.json.Stringify.valueAlloc(gpa, .{ .id = id }, .{});
        errdefer gpa.free(result);
        const fork_copy = if (fork_input) |input| try gpa.dupe(u8, input) else null;
        errdefer if (fork_copy) |input| gpa.free(input);
        try bg.jobs.ensureUnusedCapacity(gpa, 1);
        var end = @min(prompt.len, 80);
        while (end > 0 and !std.unicode.utf8ValidateSlice(prompt[0..end])) end -= 1;
        const description = try gpa.dupe(u8, prompt[0..end]);
        for (description) |*byte| {
            if (byte.* < 0x20 or byte.* == 0x7f) byte.* = ' ';
        }
        errdefer gpa.free(description);
        job.* = .{ .description = description, .registered_ms = @import("../sandbox/timing.zig").Execution.now(t.io), .t = t, .gpa = gpa, .args = copy, .prompt = prompt_copy, .id = id, .kind = kind, .detached = detached, .fork_input = fork_copy, .run = t.runId(), .invocation = t.progress.currentInvocation(t.io, id) };
        if (t.scope()) |scope| job.origin = scope.origin;
        job.cfg = t.cfg;
        job.worktree = kind == .agent and bg.interactive_cancel != null and t.agent_sessions.worktree(t.io, id) != null;
        job.foreground = foreground;
        job.announced = foreground;
        job.delivered = foreground;
        if (!foreground) try log.background(t.io, gpa, .{ .id = id, .kind = kind, .state = .started }, bg.turn_step);
        @import("../sandbox.zig").tool_identity = .{ .id = progress_id, .background = !foreground };
        bg.jobs.appendAssumeCapacity(job);
        errdefer _ = bg.jobs.pop();
        if (kind == .bash) bg.bash_active += 1;
        job.thread = std.Thread.spawn(.{}, Job.work, .{job}) catch |err| {
            if (foreground) return err;
            if (kind == .bash) bg.bash_active -= 1;
            try t.progress.update(gpa, t.io, .{ .id = id, .run = job.run, .invocation = job.invocation, .kind = kind, .background = true, .detached = detached, .fork = if (kind == .agent) t.agent_sessions.isFork(t.io, id) else false, .prompt = prompt, .state = .failed });
            bg.mutex.unlock(t.io);
            defer bg.mutex.lockUncancelable(t.io);
            try job.deliver(.{ .err = @constCast(@errorName(err)) }, .unknown);
            if (kind == .agent) t.agent_sessions.release(t.io, id);
            job.done.store(true, .release);
            return .{ .job = job, .result = result };
        };
        return .{ .job = job, .result = result };
    }

    pub fn adoptRun(bg: *Background, job: *@import("../session/run_job.zig").Job) !bool {
        const t = job.t;
        bg.lifecycle.lockUncancelable(t.io);
        defer bg.lifecycle.unlock(t.io);
        bg.mutex.lockUncancelable(t.io);
        defer bg.mutex.unlock(t.io);
        var active: usize = 0;
        for (bg.runs.items) |run| if (!run.done.load(.acquire)) {
            active += 1;
        };
        if (active >= @import("../sandbox.zig").tool_concurrency) return false;
        try bg.runs.ensureUnusedCapacity(job.gpa, 1);
        job.id = try t.progress.add(job.gpa, t.io, .run, "Run", job.scope.id, true);
        try bg.log.?.background(t.io, job.gpa, .{ .id = job.id, .kind = .run, .state = .started }, bg.turn_step);
        bg.runs.appendAssumeCapacity(job);
        return true;
    }

    pub fn setTurnStep(bg: *Background, io: std.Io, step: u32) void {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        bg.turn_step = step;
    }

    pub fn pending(bg: *Background, io: std.Io) bool {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        for (bg.runs.items) |job| if (!job.delivered) return true;
        for (bg.jobs.items) |job| if (!job.detached and !job.delivered) return true;
        return false;
    }

    pub fn anyPending(bg: *Background, io: std.Io) bool {
        return bg.undeliveredCount(io) != 0;
    }

    pub fn undeliveredCount(bg: *Background, io: std.Io) usize {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        var count: usize = 0;
        for (bg.runs.items) |job| {
            if (!job.delivered) count += 1;
        }
        for (bg.jobs.items) |job| {
            if (!job.delivered) count += 1;
        }
        return count;
    }

    /// IDs of undelivered non-detached tasks, except the Run with scope id `own_run`; memory comes from `a`.
    pub fn pendingIds(bg: *Background, a: std.mem.Allocator, io: std.Io, own_run: ?usize) ![]const []const u8 {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        var ids: std.ArrayList([]const u8) = .empty;
        for (bg.runs.items) |job| if (!job.delivered and job.scope.id != own_run) try ids.append(a, try a.dupe(u8, job.id));
        for (bg.jobs.items) |job| if (!job.detached and !job.delivered) try ids.append(a, try a.dupe(u8, job.id));
        return ids.items;
    }

    pub fn outstanding(bg: *Background, io: std.Io, id: []const u8) bool {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        for (bg.runs.items) |job| if (!job.delivered and std.mem.eql(u8, job.id, id)) return true;
        for (bg.jobs.items) |job| if (!job.delivered and std.mem.eql(u8, job.id, id)) return true;
        return false;
    }

    pub fn pendingNames(bg: *Background, gpa: std.mem.Allocator, io: std.Io) ![]u8 {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        var names: std.ArrayList(u8) = .empty;
        errdefer names.deinit(gpa);
        for (bg.jobs.items) |job| {
            if (job.detached or job.delivered) continue;
            if (names.items.len > 0) try names.appendSlice(gpa, ", ");
            try names.print(gpa, "{s} {s}", .{ @tagName(job.kind), job.id });
        }
        for (bg.runs.items) |job| {
            if (job.delivered) continue;
            if (names.items.len > 0) try names.appendSlice(gpa, ", ");
            try names.print(gpa, "run {s}", .{job.id});
        }
        return names.toOwnedSlice(gpa);
    }

    pub fn delivered(bg: *Background, io: std.Io, id: []const u8, invocation: usize) void {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        for (bg.runs.items) |job| if (std.mem.eql(u8, job.id, id)) {
            job.delivered = true;
            return;
        };
        for (bg.jobs.items) |job| if (!job.delivered and job.invocation == invocation and std.mem.eql(u8, job.id, id)) {
            job.delivered = true;
            return;
        };
    }

    pub fn poll(bg: *Background, io: std.Io, ctx: *anyopaque, emit: *const fn (*anyopaque, BackgroundEvent) anyerror!void) !void {
        bg.lifecycle.lockUncancelable(io);
        defer bg.lifecycle.unlock(io);
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        for (bg.runs.items) |job| {
            if (!job.announced) {
                try bg.emitUnlocked(io, ctx, emit, .{ .id = job.id, .kind = .run, .state = .started });
                job.announced = true;
            }
            if (job.collected) continue;
            try job.t.progress.update(job.gpa, io, .{ .id = job.id, .run = job.scope.id, .kind = .run, .background = true, .prompt = "Run", .elapsed_ms = if (job.done.load(.acquire)) job.elapsed_ms else job.timing.elapsed(), .state = if (job.done.load(.acquire)) switch (job.state) {
                .done => .done,
                .failed => .failed,
                .canceled => .canceled,
                .timed_out => .timed_out,
            } else .working });
            if (!job.done.load(.acquire)) continue;
            var scratch: std.heap.ArenaAllocator = .init(job.gpa);
            defer scratch.deinit();
            const completion = job.completion(scratch.allocator()) catch |err| {
                job.collected = true;
                job.delivered = true;
                return err;
            };
            const text = try std.fmt.allocPrint(job.gpa, "[background run {s} finished]\n{s}", .{ job.id, completion.output });
            defer job.gpa.free(text);
            _ = try bg.inbox.?.enqueueCompletion(job.gpa, io, job.id, .run, .finished, completion.ok, text, false, 0, completion, completion.execution, job.scope.id, null);
            job.collected = true;
            job.releaseExecution();
        }
        for (bg.jobs.items) |job| {
            if (!job.announced) {
                try bg.emitUnlocked(io, ctx, emit, .{ .id = job.id, .kind = job.kind, .state = .started });
                job.announced = true;
            }
            job.reap();
            if (job.foreground) continue;
            if (job.done.load(.acquire)) if (job.failure) |err| {
                job.failure = null;
                // No inbox result will arrive after an internal worker failure.
                job.delivered = true;
                return err;
            };
        }
    }

    fn emitUnlocked(bg: *Background, io: std.Io, ctx: *anyopaque, emit: *const fn (*anyopaque, BackgroundEvent) anyerror!void, event: BackgroundEvent) !void {
        bg.mutex.unlock(io);
        defer bg.mutex.lockUncancelable(io);
        try emit(ctx, event);
    }

    pub const Task = struct {
        id: []const u8,
        kind: BackgroundEvent.Kind,
        description: []const u8,
        state: []const u8,
        elapsed_ms: u64,
        deadline_ms: ?i64 = null,
        detached: bool = false,
    };

    pub fn snapshot(bg: *Background, a: std.mem.Allocator, io: std.Io) ![]Task {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        const now = @import("../sandbox/timing.zig").Execution.now(io);
        const tasks = try a.alloc(Task, bg.jobs.items.len + bg.runs.items.len);
        for (bg.jobs.items, tasks[0..bg.jobs.items.len]) |job, *task| {
            task.* = .{ .id = try a.dupe(u8, job.id), .kind = job.kind, .description = try a.dupe(u8, job.description), .state = job.state, .elapsed_ms = @intCast(@max((job.ended_ms orelse now) - (job.started_ms orelse job.registered_ms), 0)), .deadline_ms = job.deadline_ms, .detached = job.detached };
        }
        for (bg.runs.items, tasks[bg.jobs.items.len..]) |job, *task| {
            const done = job.done.load(.acquire);
            task.* = .{ .id = try a.dupe(u8, job.id), .kind = .run, .description = try std.fmt.allocPrint(a, "Run (step {d})", .{job.step}), .state = if (done) @tagName(job.state) else "working", .elapsed_ms = if (done) job.elapsed_ms else @intCast(@max(now - job.execution.start_ms_epoch, 0)) };
        }
        return tasks;
    }

    pub fn waitingTask(bg: *Background, io: std.Io) ?struct { id: []const u8, elapsed_ms: u64 } {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        const now = @import("../sandbox/timing.zig").Execution.now(io);
        for (bg.runs.items) |job| {
            if (job.delivered) continue;
            const ms: u64 = if (job.done.load(.acquire)) job.elapsed_ms else @intCast(@max(now - job.execution.start_ms_epoch, 0));
            return .{ .id = job.id, .elapsed_ms = ms };
        }
        for (bg.jobs.items) |job| {
            if (job.detached or job.delivered) continue;
            const ms = @max((job.ended_ms orelse now) - (job.started_ms orelse job.registered_ms), 0);
            return .{ .id = job.id, .elapsed_ms = @intCast(ms) };
        }
        return null;
    }

    pub fn beginTask(bg: *Background, io: std.Io, id: []const u8, timeout_ms: i64) void {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        for (bg.jobs.items) |job| {
            if (!std.mem.eql(u8, job.id, id) or job.done.load(.acquire)) continue;
            const now = @import("../sandbox/timing.zig").Execution.now(io);
            job.started_ms = now;
            job.deadline_ms = if (timeout_ms > 0) now +| timeout_ms else null;
            job.state = "working";
        }
    }

    pub fn requestStopAll(bg: *Background, io: std.Io) void {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        for (bg.runs.items) |job| job.cancel.store(true, .release);
        for (bg.jobs.items) |job| job.cancel.store(true, .release);
    }

    pub fn requestStop(bg: *Background, gpa: std.mem.Allocator, io: std.Io, id: []const u8) !void {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        const copy = try gpa.dupe(u8, id);
        errdefer gpa.free(copy);
        try bg.stop_requests.append(gpa, copy);
    }

    pub fn takeStop(bg: *Background, io: std.Io) ?[]const u8 {
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        if (bg.stop_requests.items.len == 0) return null;
        return bg.stop_requests.orderedRemove(0);
    }

    pub fn stopById(bg: *Background, io: std.Io, id: []const u8) !bool {
        return bg.stopTask(io, id, false);
    }

    pub fn stopTask(bg: *Background, io: std.Io, id: []const u8, user: bool) !bool {
        bg.lifecycle.lockUncancelable(io);
        defer bg.lifecycle.unlock(io);
        bg.mutex.lockUncancelable(io);
        for (bg.runs.items) |job| if (std.mem.eql(u8, job.id, id)) {
            if (!user and job.scope.id == (@as(*Tools, @fieldParentPtr("background", bg))).runId()) {
                bg.mutex.unlock(io);
                return error.CannotStopCurrentRun;
            }
            const stopped = !job.done.load(.acquire);
            job.cancel.store(true, .release);
            bg.mutex.unlock(io);
            bg.lifecycle.unlock(io);
            defer bg.lifecycle.lockUncancelable(io);
            const t: *Tools = @fieldParentPtr("background", bg);
            while (!job.done.load(.acquire)) {
                if (t.cancelFlag().load(.acquire)) return error.Canceled;
                try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(20), .clock = .awake }, io);
            }
            job.join();
            return stopped;
        };
        var index = bg.jobs.items.len;
        const job = while (index > 0) {
            index -= 1;
            const candidate = bg.jobs.items[index];
            if (std.mem.eql(u8, candidate.id, id)) break candidate;
        } else {
            bg.mutex.unlock(io);
            return error.UnknownBackgroundTask;
        };
        const stopped = !job.done.load(.acquire);
        job.cancel.store(true, .release);
        bg.mutex.unlock(io);
        job.join();
        job.reap();
        return stopped;
    }

    pub fn finishTurn(bg: *Background, gpa: std.mem.Allocator, io: std.Io, aborted: bool) void {
        if (aborted) {
            bg.cleanup(gpa, bg.interactive_cancel != null);
            return;
        }
        bg.lifecycle.lockUncancelable(io);
        defer bg.lifecycle.unlock(io);
        bg.mutex.lockUncancelable(io);
        for (bg.runs.items) |job| job.cancel.store(true, .release);
        for (bg.jobs.items) |job| if (!job.detached) {
            job.cancel.store(true, .release);
        };
        bg.mutex.unlock(io);
        for (bg.runs.items) |job| job.join();
        for (bg.jobs.items) |job| {
            if (!job.detached) job.join();
            job.reap();
        }
    }

    pub fn stop(bg: *Background, gpa: std.mem.Allocator) void {
        bg.cleanup(gpa, false);
    }

    fn cleanup(bg: *Background, gpa: std.mem.Allocator, keep_worktrees: bool) void {
        // Background is owned by Tools; teardown shares the same lifecycle lock as stopById.
        const t: *Tools = @fieldParentPtr("background", bg);
        const io = t.io;
        bg.mutex.lockUncancelable(io);
        bg.cancel.store(true, .release);
        for (bg.runs.items) |job| job.cancel.store(true, .release);
        bg.mutex.unlock(io);
        for (bg.runs.items) |job| job.join();
        bg.lifecycle.lockUncancelable(io);
        defer bg.lifecycle.unlock(io);
        bg.mutex.lockUncancelable(io);
        for (bg.jobs.items) |job| {
            if (keep_worktrees and job.worktree) {
                job.detached = true;
                job.announced = true;
            } else job.cancel.store(true, .release);
        }
        bg.mutex.unlock(io);
        for (bg.jobs.items) |job| {
            if (!keep_worktrees or !job.worktree or job.delivered) job.join();
        }
        bg.mutex.lockUncancelable(io);
        defer bg.mutex.unlock(io);
        var retained: usize = 0;
        for (bg.jobs.items) |job| {
            if (keep_worktrees and job.worktree and !job.delivered) {
                bg.jobs.items[retained] = job;
                retained += 1;
            } else {
                job.destroy();
            }
        }
        bg.jobs.shrinkRetainingCapacity(retained);
        if (retained == 0) bg.jobs.clearAndFree(gpa);
        for (bg.runs.items) |job| job.destroy();
        bg.runs.clearAndFree(gpa);
        if (keep_worktrees) return;
        for (bg.stop_requests.items) |id| gpa.free(id);
        bg.stop_requests.clearAndFree(gpa);
        bg.inbox = null;
        bg.log = null;
    }
};

fn bashPrefix(gpa: std.mem.Allocator, id: []const u8, outcome: bash.Outcome, execution: ?@import("../sandbox/timing.zig").Execution) ![]u8 {
    var buf: [16]u8 = undefined;
    const status = switch (outcome) {
        .reported => |value| if (value.elapsed_ms != null) "timed out" else if (value.exit_code) |code|
            try std.fmt.bufPrint(&buf, "exit {d}", .{code})
        else
            "exit status unknown",
        .canceled => "canceled",
        .superseded => "superseded",
        .unknown => "exit status unknown",
    };
    const elapsed = if (outcome == .reported and outcome.reported.elapsed_ms != null) outcome.reported.elapsed_ms else if (execution) |e| @as(u64, @intCast(@max(0, e.end_ms_epoch -| e.start_ms_epoch))) else null;
    return if (elapsed) |ms|
        std.fmt.allocPrint(gpa, "[background bash {s} finished · {s} · {d} ms]\n", .{ id, status, ms })
    else
        std.fmt.allocPrint(gpa, "[background bash {s} finished · {s}]\n", .{ id, status });
}

fn messageResult(gpa: std.mem.Allocator, kind: BackgroundEvent.Kind, id: []const u8, result: @import("../sandbox.zig").ToolResult) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (result == .err) {
        const safe = try maskText(a, result.err);
        return if (kind == .agent)
            std.json.Stringify.valueAlloc(gpa, .{ .ok = false, .id = id, .text = "", .changes = @as([]const struct {}, &.{}), .@"error" = safe }, .{})
        else
            std.json.Stringify.valueAlloc(gpa, .{ .@"error" = safe }, .{});
    }
    if (kind == .bash) {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.ok, .{});
        try maskField(a, parsed, "output");
        return std.json.Stringify.valueAlloc(gpa, parsed, .{});
    }
    const Parsed = struct { ok: bool, id: ?[]const u8 = null, worktree: ?[]const u8 = null, text: []const u8, changes: std.json.Value, @"error": ?[]const u8 = null };
    var parsed = try std.json.parseFromSliceLeaky(Parsed, a, result.ok, .{ .ignore_unknown_fields = true });
    parsed.text = try maskText(a, parsed.text);
    if (parsed.@"error") |text| parsed.@"error" = try maskText(a, text);
    if (parsed.worktree) |path| parsed.worktree = try maskText(a, path);
    if (parsed.changes == .array) for (parsed.changes.array.items) |change| try maskField(a, change, "path");
    return std.json.Stringify.valueAlloc(gpa, parsed, .{ .emit_null_optional_fields = false });
}

fn maskText(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return (try @import("../sandbox/redaction.zig").mask(a, text, .plain)) orelse text;
}

fn maskField(a: std.mem.Allocator, value: std.json.Value, key: []const u8) !void {
    if (value != .object) return error.InvalidBackgroundResult;
    if (value.object.getPtr(key)) |field| if (field.* == .string) {
        field.string = try maskText(a, field.string);
    };
}

test "background agent text and failures are masked before formatting" {
    const t = std.testing;
    const token = @import("../sandbox/redaction.zig").test_openai;
    for ([_]@import("../sandbox.zig").ToolResult{
        .{ .ok = @constCast("{\"ok\":true,\"id\":\"a1\",\"text\":\"\\n" ++ token ++ "\",\"changes\":[{\"path\":\"" ++ token ++ "\"}],\"usage\":{}}") },
        .{ .ok = @constCast("{\"ok\":false,\"id\":\"a1\",\"text\":\"partial\",\"changes\":[],\"error\":\"failure: " ++ token ++ "\"}") },
        .{ .err = @constCast("failed: " ++ token) },
    }, [_][]const u8{
        "{\"ok\":true,\"id\":\"a1\",\"text\":\"\\n[REDACTED]\",\"changes\":[{\"path\":\"[REDACTED]\"}]}",
        "{\"ok\":false,\"id\":\"a1\",\"text\":\"partial\",\"changes\":[],\"error\":\"failure: [REDACTED]\"}",
        "{\"ok\":false,\"id\":\"a1\",\"text\":\"\",\"changes\":[],\"error\":\"failed: [REDACTED]\"}",
    }) |result, expected| {
        const published = try messageResult(t.allocator, .agent, "a1", result);
        defer t.allocator.free(published);
        try t.expectEqualStrings(expected, published);
    }
}

test "background worker failures are reported once and stop being pending" {
    const testing = std.testing;
    var t: Tools = .{ .io = testing.io, .home = "/tmp" };
    defer t.background.jobs.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    try t.agent_sessions.add(testing.allocator, testing.io, "a1", "child", true);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var jobs: [2]Background.Job = undefined;
    for (&jobs, [_]BackgroundEvent.Kind{ .agent, .bash }, [_][]const u8{ "a1", "b2" }) |*job, kind, id| {
        job.* = .{
            .t = &t,
            .gpa = failing.allocator(),
            .args = &.{},
            .prompt = &.{},
            .id = @constCast(id),
            .kind = kind,
            .run = 1,
        };
        try t.background.jobs.append(testing.allocator, job);
    }
    t.background.bash_active = 1;
    const Sink = struct {
        starts: usize = 0,
        background: *Background,

        fn emit(ctx: *anyopaque, event: BackgroundEvent) !void {
            const sink: *@This() = @ptrCast(@alignCast(ctx));
            try testing.expect(sink.background.mutex.tryLock());
            sink.background.mutex.unlock(testing.io);
            try testing.expectEqual(.started, event.state);
            sink.starts += 1;
        }
    };
    var sink: Sink = .{ .background = &t.background };
    try testing.expect(t.background.pending(testing.io));
    try t.background.poll(testing.io, &sink, Sink.emit);
    try testing.expectEqual(@as(usize, 2), sink.starts);
    for (&jobs) |*job| {
        const thread = try std.Thread.spawn(.{}, Background.Job.work, .{job});
        thread.join();
        try testing.expect(job.done.load(.acquire));
        try testing.expectEqual(error.OutOfMemory, job.failure.?);
    }
    try testing.expectEqualStrings("a1", try t.agent_sessions.reserve(testing.io, "a1"));
    try testing.expectEqual(@as(usize, 0), t.background.bash_active);
    try testing.expectError(error.OutOfMemory, t.background.poll(testing.io, &sink, Sink.emit));
    try testing.expectEqual(null, jobs[0].failure);
    try testing.expect(jobs[0].delivered);
    try testing.expect(!jobs[1].delivered);
    try testing.expect(t.background.pending(testing.io));
    try testing.expectError(error.OutOfMemory, t.background.poll(testing.io, &sink, Sink.emit));
    try testing.expect(!t.background.pending(testing.io));
    try t.background.poll(testing.io, &sink, Sink.emit);
    try t.background.poll(testing.io, &sink, Sink.emit);
    try testing.expectEqual(@as(usize, 2), sink.starts);
}

test "background starts share per-kind foreground counters and leave terminal progress" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/session.jsonl", .{tmp.sub_path});
    defer testing.allocator.free(path);
    var log = try Log.create(testing.io, path);
    defer log.close(testing.io);
    var inbox: Inbox = .{};
    defer inbox.batch.deinit(testing.allocator);
    var t: Tools = .{ .io = testing.io, .home = "/home/nobody", .cfg = .{ .model = "m", .base_url = "", .api_key = "", .sandbox = .{ .mode = .off } } };
    defer t.progress.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    defer t.background.stop(testing.allocator);
    t.background.inbox = &inbox;
    t.background.log = &log;
    _ = try t.progress.add(testing.allocator, testing.io, .agent, "foreground", 1, false);
    var timing: @import("../sandbox.zig").RunTiming = .init(testing.io, .now(testing.io, .awake));
    var host = t.host();
    host.timing = &timing;
    const result = try @import("../sandbox.zig").eval(testing.allocator, testing.io, "[await tools.bash({command: 'true', background: true}), await tools.agent({prompt: 'child', background: true})]", .{}, host, null);
    defer result.deinit(testing.allocator);
    try testing.expect(result.ok);
    try testing.expectEqualStrings("[{\"id\":\"b1\"},{\"id\":\"a2\"}]", result.text);
    for (t.background.jobs.items) |job| {
        if (job.thread) |thread| thread.join();
        job.thread = null;
        try testing.expect(job.done.load(.acquire));
    }
    try testing.expectEqual(@as(usize, 2), timing.count);
    try testing.expectEqualStrings("b1", timing.entries[0].id.?);
    try testing.expectEqualStrings("a2", timing.entries[1].id.?);
    for (timing.entries[0..timing.count]) |call| try testing.expectEqual(@as(?bool, true), call.background);
    try testing.expectEqualStrings("a1", t.progress.slots.items[0].value.id);
    try testing.expectEqual(.done, t.progress.slots.items[1].value.state);
    try testing.expectEqual(.failed, t.progress.slots.items[2].value.state);
    try testing.expectEqual(@as(usize, 2), inbox.batch.items.items.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tasks = try t.background.snapshot(arena.allocator(), testing.io);
    try testing.expectEqual(@as(usize, 2), tasks.len);
    try testing.expectEqualStrings("true", tasks[0].description);
    try testing.expectEqualStrings("done", tasks[0].state);
    try testing.expectEqualStrings("failed", tasks[1].state);
    try testing.expect(tasks[0].deadline_ms != null);
    t.background.stop(testing.allocator);
    try testing.expectEqualStrings("b1", timing.entries[0].id.?);
}

fn testBashJob(t: *Tools, command: []const u8, detached: bool) ![]const u8 {
    const gpa = std.testing.allocator;
    const bg = &t.background;
    const job = try gpa.create(Background.Job);
    errdefer gpa.destroy(job);
    const args = try std.json.Stringify.valueAlloc(gpa, .{ .command = command, .background = true, .detached = detached }, .{});
    errdefer gpa.free(args);
    const prompt = try gpa.dupe(u8, command);
    errdefer gpa.free(prompt);
    const progress_id = try t.progress.add(gpa, t.io, .bash, command, 1, true);
    const id = try gpa.dupe(u8, progress_id);
    errdefer gpa.free(id);
    bg.mutex.lockUncancelable(t.io);
    defer bg.mutex.unlock(t.io);
    try bg.jobs.ensureUnusedCapacity(gpa, 1);
    job.* = .{ .t = t, .gpa = gpa, .args = args, .prompt = prompt, .id = id, .kind = .bash, .detached = detached, .run = 1 };
    bg.bash_active += 1;
    errdefer bg.bash_active -= 1;
    job.thread = try std.Thread.spawn(.{}, Background.Job.work, .{job});
    bg.jobs.appendAssumeCapacity(job);
    return id;
}

test "normal turn finish retains detached jobs and concurrent stop delivers exactly once" {
    const testing = std.testing;
    var inbox: Inbox = .{};
    defer inbox.batch.deinit(testing.allocator);
    var t: Tools = .{ .io = testing.io, .home = "/home/nobody" };
    defer t.progress.deinit(testing.allocator);
    t.background.inbox = &inbox;
    defer t.background.stop(testing.allocator);
    const foreground = try testBashJob(&t, "sleep 5", false);
    const detached = try testBashJob(&t, "sleep 5", true);
    try testing.expect(t.background.pending(testing.io));
    const names = try t.background.pendingNames(testing.allocator, testing.io);
    defer testing.allocator.free(names);
    try testing.expectEqualStrings("bash b1", names);
    t.background.finishTurn(testing.allocator, testing.io, false);
    try testing.expectEqual(@as(usize, 2), t.background.jobs.items.len);
    try testing.expectEqual(@as(usize, 1), t.background.bash_active);
    try testing.expect(!t.background.cancel.load(.acquire));
    try testing.expectEqual(@as(usize, 1), inbox.batch.items.items.len);
    try testing.expect(std.mem.indexOf(u8, inbox.batch.items.items[0].text, "canceled") != null);
    try testing.expect(!try t.background.stopById(testing.io, foreground));
    t.background.delivered(testing.io, foreground, 0);
    try testing.expect(!t.background.pending(testing.io));
    try testing.expect(t.background.anyPending(testing.io));
    const Stopper = struct {
        t: *Tools,
        id: []const u8,
        stopped: bool = false,

        fn work(stopper: *@This()) void {
            stopper.stopped = stopper.t.background.stopById(stopper.t.io, stopper.id) catch @panic("stop failed");
        }
    };
    var stoppers: [4]Stopper = undefined;
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer for (threads[0..spawned]) |thread| thread.join();
        for (&stoppers, &threads) |*stopper, *thread| {
            stopper.* = .{ .t = &t, .id = detached };
            thread.* = try std.Thread.spawn(.{}, Stopper.work, .{stopper});
            spawned += 1;
        }
    }
    var stopped: usize = 0;
    for (stoppers) |stopper| if (stopper.stopped) {
        stopped += 1;
    };
    try testing.expectEqual(@as(usize, 1), stopped);
    try testing.expectEqual(@as(usize, 0), t.background.bash_active);
    try testing.expectEqual(@as(usize, 2), inbox.batch.items.items.len);
    try testing.expect(std.mem.indexOf(u8, inbox.batch.items.items[1].text, "canceled") != null);
    for (t.background.jobs.items) |job| {
        try testing.expect(job.thread == null);
        try testing.expectEqual(@as(usize, 0), job.args.len);
        try testing.expectEqual(@as(usize, 0), job.prompt.len);
    }
    t.background.delivered(testing.io, detached, 0);
    try testing.expect(!t.background.anyPending(testing.io));
    try testing.expect(!try t.background.stopById(testing.io, detached));
    try testing.expectError(error.UnknownBackgroundTask, t.background.stopById(testing.io, "b99"));
    t.background.finishTurn(testing.allocator, testing.io, false);
    try testing.expectEqual(@as(usize, 2), inbox.batch.items.items.len);
}

test "aborted turn stops detached jobs and suppresses completion" {
    const testing = std.testing;
    var inbox: Inbox = .{};
    defer inbox.batch.deinit(testing.allocator);
    var t: Tools = .{ .io = testing.io, .home = "/home/nobody" };
    defer t.progress.deinit(testing.allocator);
    defer t.background.stop(testing.allocator);
    t.background.inbox = &inbox;
    _ = try testBashJob(&t, "sleep 5", true);
    t.background.finishTurn(testing.allocator, testing.io, true);
    try testing.expectEqual(@as(usize, 0), t.background.jobs.items.len);
    try testing.expectEqual(@as(usize, 0), t.background.bash_active);
    try testing.expect(t.background.cancel.load(.acquire));
    try testing.expect(inbox.empty(testing.io));
    try testing.expect(t.background.inbox == null);
    try testing.expect(t.background.log == null);
}

test "finished detached jobs are joined and compacted without losing their known IDs" {
    const testing = std.testing;
    var inbox: Inbox = .{};
    defer inbox.batch.deinit(testing.allocator);
    var t: Tools = .{ .io = testing.io, .home = "/home/nobody" };
    defer t.progress.deinit(testing.allocator);
    defer t.background.stop(testing.allocator);
    t.background.inbox = &inbox;
    const id = try testBashJob(&t, "true", true);
    const job = t.background.jobs.items[0];
    job.join();
    try testing.expect(job.done.load(.acquire));
    try testing.expect(!try t.background.stopById(testing.io, id));
    try testing.expectEqual(@as(usize, 0), job.args.len);
    try testing.expectEqual(@as(usize, 0), job.prompt.len);
    try testing.expectEqual(@as(usize, 1), inbox.batch.items.items.len);
    try testing.expect(!t.background.pending(testing.io));
    try testing.expect(t.background.anyPending(testing.io));
    t.background.delivered(testing.io, id, 0);
    try testing.expect(!t.background.anyPending(testing.io));
}

test "detached shell exit completes the job and kills descendants" {
    const testing = std.testing;
    for ([_][]const u8{ "", " >/dev/null 2>&1" }) |redirect| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var inbox: Inbox = .{};
        defer inbox.batch.deinit(testing.allocator);
        var t: Tools = .{ .io = testing.io, .home = "/home/nobody" };
        defer t.progress.deinit(testing.allocator);
        defer t.background.stop(testing.allocator);
        t.background.inbox = &inbox;
        const command = try std.fmt.allocPrint(testing.allocator, "(sleep 0.5; echo survived > .zig-cache/tmp/{s}/survived){s} & echo started; exit 7", .{ tmp.sub_path, redirect });
        defer testing.allocator.free(command);
        const id = try testBashJob(&t, command, true);
        const job = t.background.jobs.items[0];
        const deadline = std.Io.Clock.Timestamp.fromNow(testing.io, .{ .raw = .fromSeconds(2), .clock = .awake });
        while (!job.done.load(.acquire)) {
            if (std.Io.Clock.Timestamp.now(testing.io, .awake).compare(.gte, deadline)) return error.JobDidNotFinish;
            try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(10), .clock = .awake }, testing.io);
        }
        job.join();
        try testing.expect(!try t.background.stopById(testing.io, id));
        try testing.expectEqual(@as(usize, 0), t.background.bash_active);
        try testing.expectEqual(@as(usize, 1), inbox.batch.items.items.len);
        try testing.expect(std.mem.indexOf(u8, inbox.batch.items.items[0].text, "\"exit_code\":7") != null);
        try testing.expectEqual(.failed, t.progress.slots.items[0].value.state);
        try testing.expect(t.progress.slots.items[0].value.detached);
        try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(600), .clock = .awake }, testing.io);
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "survived", .{}));
    }
}

test "stopping and resuming an agent keeps reservations and deliveries invocation scoped" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/session.jsonl", .{tmp.sub_path});
    defer testing.allocator.free(path);
    var log = try Log.create(testing.io, path);
    defer log.close(testing.io);
    var inbox: Inbox = .{};
    defer inbox.batch.deinit(testing.allocator);
    var t: Tools = .{ .io = testing.io, .home = "/unused", .cfg = .{ .model = "m", .base_url = "", .api_key = "", .limits = .{ .agent_concurrency = 1 } }, .agents_active = 1 };
    defer t.progress.deinit(testing.allocator);
    defer t.agent_sessions.deinit(testing.allocator);
    defer t.background.stop(testing.allocator);
    t.background.inbox = &inbox;
    t.background.log = &log;
    const started = try agent.agent(&t, testing.allocator, "{\"prompt\":\"first\",\"background\":true}");
    defer @import("../tools.zig").freeResult(started);
    try testing.expectEqualStrings("{\"id\":\"a1\"}", started.ok);
    try t.agent_sessions.bind(testing.allocator, testing.io, "a1", "child");
    try testing.expectError(error.AgentBusy, t.agent_sessions.reserve(testing.io, "a1"));
    try testing.expect(try t.background.stopById(testing.io, "a1"));
    try testing.expect(!try t.background.stopById(testing.io, "a1"));
    const first = t.background.jobs.items[0];
    try testing.expect(first.done.load(.acquire));
    try testing.expect(!first.delivered);
    try testing.expectEqualStrings("child", t.agent_sessions.session(testing.io, "a1").?);
    const resumed = try agent.agent(&t, testing.allocator, "{\"prompt\":\"second\",\"resume\":\"a1\",\"background\":true}");
    defer @import("../tools.zig").freeResult(resumed);
    try testing.expectEqualStrings("{\"id\":\"a1\"}", resumed.ok);
    const second = t.background.jobs.items[1];
    try testing.expect(first.invocation != second.invocation);
    try testing.expect(try t.background.stopById(testing.io, "a1"));
    try testing.expect(!try t.background.stopById(testing.io, "a1"));
    const resumed_again = try agent.agent(&t, testing.allocator, "{\"prompt\":\"third\",\"resume\":\"a1\",\"background\":true}");
    defer @import("../tools.zig").freeResult(resumed_again);
    try testing.expectEqualStrings("{\"id\":\"a1\"}", resumed_again.ok);
    const third = t.background.jobs.items[2];
    t.background.delivered(testing.io, "a1", second.invocation);
    try testing.expect(!first.delivered);
    try testing.expect(second.delivered);
    try testing.expect(!third.delivered);
    t.background.delivered(testing.io, "a1", first.invocation);
    t.background.delivered(testing.io, "a1", first.invocation);
    try testing.expect(first.delivered);
    try testing.expect(!third.delivered);
    try testing.expectError(error.AgentBusy, t.agent_sessions.reserve(testing.io, "a1"));
    try testing.expect(try t.background.stopById(testing.io, "a1"));
    try testing.expect(!try t.background.stopById(testing.io, "a1"));
    try testing.expectEqualStrings("a1", try t.agent_sessions.reserve(testing.io, "a1"));
    t.background.delivered(testing.io, "a1", third.invocation);
    try testing.expect(!t.background.anyPending(testing.io));
    try testing.expectError(error.AgentBusy, t.agent_sessions.reserve(testing.io, "a1"));
    try testing.expectEqualStrings("child", t.agent_sessions.session(testing.io, "a1").?);
    try testing.expectEqual(@as(usize, 3), inbox.batch.items.items.len);
    for (inbox.batch.items.items, t.background.jobs.items) |item, job| {
        try testing.expectEqualStrings("a1", item.background.?.id);
        try testing.expectEqual(job.invocation, item.invocation);
        try testing.expect(!item.detached);
        try testing.expect(job.thread == null);
        try testing.expectEqual(@as(usize, 0), job.args.len);
        try testing.expectEqual(@as(usize, 0), job.prompt.len);
    }
}

test "background agent failure publishes its task ID without a child session ID" {
    const testing = std.testing;
    const result = try messageResult(testing.allocator, .agent, "a1", .{ .err = @constCast("AgentFailed") });
    defer testing.allocator.free(result);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("a1", parsed.value.object.get("id").?.string);
    try testing.expect(!parsed.value.object.contains("session"));
    try testing.expect(!parsed.value.object.get("ok").?.bool);
}

fn taskState(gpa: std.mem.Allocator, result: @import("../sandbox.zig").ToolResult) []const u8 {
    if (result == .err) {
        if (std.mem.indexOf(u8, result.err, "timed out") != null) return "timed_out";
        if (std.mem.indexOf(u8, result.err, "canceled") != null) return "canceled";
        return "failed";
    }
    const parsed = std.json.parseFromSlice(struct { superseded_by: ?[]const u8 = null, ok: ?bool = null, exit_code: ?i64 = null, timed_out: bool = false }, gpa, result.ok, .{ .ignore_unknown_fields = true }) catch return "failed";
    defer parsed.deinit();
    if (parsed.value.timed_out) return "timed_out";
    if (parsed.value.superseded_by != null) return "superseded";
    return if (parsed.value.ok orelse (parsed.value.exit_code != null and parsed.value.exit_code.? == 0)) "done" else "failed";
}

test "normal Turn cleanup and stopping finished Runs preserve their completed status" {
    const t = std.testing;
    var tools: Tools = .{ .io = t.io, .home = "/unused" };
    defer tools.background.stop(t.allocator);
    const job = try @import("../session/run_job.zig").Job.create(&tools, t.allocator, "1", null, 1, 0, null);
    try tools.background.runs.append(t.allocator, job);
    job.join();
    tools.background.finishTurn(t.allocator, t.io, false);
    try t.expect(!try tools.background.stopTask(t.io, job.id, true));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const tasks = try tools.background.snapshot(arena.allocator(), t.io);
    try t.expectEqualStrings("done", tasks[0].state);
}
