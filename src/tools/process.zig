const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;
const detach_tty = builtin.os.tag == .macos or builtin.os.tag == .linux;
const WindowsJob = @import("windows_job.zig").Job;
const secrets = @import("secrets.zig");
const Execution = @import("../sandbox/timing.zig").Execution;

pub const helper_command = "__tool_exec";

pub const selfExecutable = @import("executable.zig").path;

pub fn helper(io: std.Io, args: []const []const u8) !noreturn {
    if (!detach_tty) return error.UnsupportedOs;
    if (args.len == 0) return error.InvalidArguments;
    // Zig's Darwin ioctl constants omit TIOCNOTTY (_IO('t', 113)).
    const tiocnotty = if (builtin.os.tag == .macos) 0x20007471 else std.posix.T.IOCNOTTY;
    const tty = std.c.open("/dev/tty", .{ .NONBLOCK = true, .CLOEXEC = true });
    switch (std.posix.errno(tty)) {
        .SUCCESS => {
            defer _ = std.c.close(tty);
            if (std.c.ioctl(tty, tiocnotty) != 0) return error.DetachTerminalFailed;
        },
        .NOENT, .NXIO, .NODEV, .NOTTY => {},
        else => return error.OpenTerminalFailed,
    }
    return std.process.replace(io, .{ .argv = args });
}

pub const Result = struct {
    term: std.process.Child.Term,
    output: []u8,
    stop: ?Stop = null,
};

// Descendants outside the process group (setsid daemons) may hold the pipe forever.
const drain_cap_ms = 500;

const Stop = error{ Canceled, TimedOut };

pub const Options = struct {
    execution: ?*Execution = null,
    inherit_api_key: ?[]const u8 = null,
    inherit_env: []const []const u8 = &.{},
    strip_api_key: ?[]const u8 = null,
    spawn: std.process.SpawnOptions,
    cancel: *const std.atomic.Value(bool),
    timeout_ms: i64,
    input: ?[]const u8 = null,
    termination_grace_ms: u32 = 0,
    max_output_bytes: usize = 8 * 1024 * 1024,
    on_tick: ?struct { ctx: *anyopaque, emit: *const fn (*anyopaque) void } = null,
    on_line: ?struct { ctx: *anyopaque, emit: *const fn (*anyopaque, []const u8) void, consume: bool = false } = null,
};

const Group = if (windows) struct {
    job: WindowsJob,

    fn kill(group: *@This()) void {
        group.job.close();
    }

    fn finish(group: *@This()) void {
        group.kill();
    }
} else struct {
    pid: std.posix.pid_t,
    io: std.Io,
    grace_ms: u32,
    stopped: bool = false,

    fn finish(group: *@This()) void {
        group.grace_ms = 0;
        group.kill();
    }

    fn kill(group: *@This()) void {
        if (group.stopped) return;
        group.stopped = true;
        if (group.grace_ms > 0) {
            std.posix.kill(-group.pid, .TERM) catch {};
            std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(group.grace_ms), .clock = .awake }, group.io) catch {};
        }
        std.posix.kill(-group.pid, .KILL) catch {};
    }
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options) !Result {
    var opts = options.spawn;
    var env = if (opts.environ_map) |map| try map.clone(gpa) else try inheritedEnvironment(gpa);
    defer env.deinit();
    secrets.removeFrom(&env);
    if (options.strip_api_key) |name| _ = env.swapRemove(name);
    if (options.inherit_api_key) |name| if (options.spawn.environ_map) |source| {
        if (source.get(name)) |value| try env.put(name, value);
    };
    if (options.spawn.environ_map) |source| for (options.inherit_env) |name| {
        if (source.get(name)) |value| try env.put(name, value);
    };
    opts.environ_map = &env;
    if (options.input != null) opts.stdin = .pipe;
    var group: Group = undefined;
    if (windows) {
        group = .{ .job = try WindowsJob.init() };
        opts.start_suspended = true;
        opts.create_no_window = true;
    } else opts.pgid = 0;
    errdefer if (windows) group.kill();
    var launch = std.heap.ArenaAllocator.init(gpa);
    defer launch.deinit();
    // The unit test executable cannot dispatch nib's internal commands.
    if (detach_tty and !builtin.is_test) {
        const a = launch.allocator();
        const executable = try selfExecutable(io, a);
        opts.argv = try std.mem.concat(a, []const u8, &.{ &.{ executable, helper_command }, opts.argv });
    }
    if (options.execution) |execution| execution.start_ms_epoch = Execution.now(io);
    var child = try std.process.spawn(io, opts);
    defer child.kill(io);
    if (windows) {
        try group.job.start(&child);
    } else {
        group = .{ .pid = child.id.?, .io = io, .grace_ms = options.termination_grace_ms };
    }
    defer group.kill();
    const Input = struct {
        fn write(file: std.Io.File, i: std.Io, bytes: []const u8) anyerror!void {
            defer file.close(i);
            var writer = file.writer(i, &.{});
            try writer.interface.writeAll(bytes);
            try writer.interface.flush();
        }
    };
    var feeder: ?std.Io.Future(anyerror!void) = null;
    defer if (feeder) |*f| {
        group.kill();
        _ = f.cancel(io) catch {};
    };
    if (options.input) |input| {
        const file = child.stdin.?;
        child.stdin = null;
        feeder = io.concurrent(Input.write, .{ file, io, input }) catch |err| {
            file.close(io);
            return err;
        };
    }

    // Child.wait closes its streams; the reader must retain stdout through the final drain.
    const stdout = child.stdout.?;
    child.stdout = null;
    defer stdout.close(io);
    const Wait = struct {
        fn work(c: *std.process.Child, i: std.Io, done: *std.Io.Event, execution: ?*Execution) !std.process.Child.Term {
            defer done.set(i);
            defer if (execution) |value| {
                value.end_ms_epoch = Execution.now(i);
            };
            return c.wait(i);
        }
    };
    var done: std.Io.Event = .unset;
    var waiter = try io.concurrent(Wait.work, .{ &child, io, &done, options.execution });
    defer {
        group.kill();
        _ = waiter.await(io) catch {};
    }

    var streams: std.Io.File.MultiReader.Buffer(1) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(gpa, io, streams.toStreams(), &.{stdout});
    defer mr.deinit();
    const deadline: ?std.Io.Clock.Timestamp = if (options.timeout_ms == 0) null else .fromNow(io, .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake });
    var stop: ?Stop = null;
    var line_start: usize = 0;
    var scanned: usize = 0;
    var exited_at: ?std.Io.Clock.Timestamp = null;
    while (true) {
        if (options.on_tick) |observer| observer.emit(observer.ctx);
        if (done.isSet()) {
            group.finish();
            if (exited_at == null) exited_at = .now(io, .awake);
        } else if (stop == null) check(io, options.cancel, deadline) catch |err| {
            stop = err;
            group.kill();
        };
        mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => if (exited_at != null) break,
            else => return err,
        };
        if (exited_at) |at| if (at.durationTo(.now(io, .awake)).raw.toMilliseconds() > drain_cap_ms) break;
        const buffered = mr.reader(0).buffered();
        if (buffered.len > options.max_output_bytes) return error.OutputLimit;
        if (options.on_line) |observer| {
            while (std.mem.indexOfScalarPos(u8, buffered, scanned, '\n')) |end| {
                observer.emit(observer.ctx, buffered[line_start..end]);
                line_start = end + 1;
                scanned = line_start;
            }
            scanned = buffered.len;
            if (observer.consume) {
                mr.reader(0).toss(line_start);
                scanned -= line_start;
                line_start = 0;
            }
        }
    }
    try mr.checkAnyError();
    while (!done.isSet()) {
        if (options.on_tick) |observer| observer.emit(observer.ctx);
        if (stop == null) check(io, options.cancel, deadline) catch |err| {
            stop = err;
            group.kill();
        };
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            else => {
                group.kill();
                return err;
            },
        };
    }
    const term = try waiter.await(io);
    group.finish();
    if (feeder) |*f| {
        f.cancel(io) catch |err| {
            if (stop == null) return err;
        };
        feeder = null;
    }
    return .{ .term = term, .output = try mr.toOwnedSlice(0), .stop = stop };
}

fn check(io: std.Io, cancel: *const std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp) Stop!void {
    if (cancel.load(.acquire)) return error.Canceled;
    if (deadline) |end| if (std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, end)) return error.TimedOut;
}

pub fn inheritedEnvironment(gpa: std.mem.Allocator) !std.process.Environ.Map {
    const environ: std.process.Environ = .{ .block = if (windows) .global else .{ .slice = std.mem.span(std.c.environ) } };
    return environ.createMap(gpa);
}

test "process strips credentials and preserves ordinary environment" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    for (secrets.environment_names) |name| try env.put(name, "fictional-secret");
    try env.put("NIB_TEST_ORDINARY", "kept");
    var cancel: std.atomic.Value(bool) = .init(false);
    const result = try run(std.testing.allocator, std.testing.io, .{
        .spawn = .{ .argv = &.{"env"}, .environ_map = &env, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 1000,
    });
    defer std.testing.allocator.free(result.output);
    try std.testing.expect(result.term.success());
    try std.testing.expect(std.mem.indexOf(u8, result.output, "fictional-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "NIB_TEST_ORDINARY=kept") != null);
    try std.testing.expect(env.contains("NIB_API_KEY"));
}

const testing = std.testing;

test "process deadline covers a blocked stdin writer" {
    const input = try testing.allocator.alloc(u8, 128 * 1024);
    defer testing.allocator.free(input);
    @memset(input, 'x');
    var cancel: std.atomic.Value(bool) = .init(false);
    const start = std.Io.Clock.awake.now(testing.io);
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "sleep 5" }, .stdout = .pipe, .stderr = .ignore },
        .input = input,
        .cancel = &cancel,
        .timeout_ms = 50,
    });
    defer testing.allocator.free(result.output);
    try testing.expectEqual(error.TimedOut, result.stop.?);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
}

test "process observes complete lines before exit without changing collected output" {
    const Capture = struct {
        first: ?std.Io.Timestamp = null,
        output: std.ArrayList(u8) = .empty,
        fn line(ctx: *anyopaque, bytes: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            if (c.first == null) c.first = std.Io.Clock.awake.now(testing.io);
            c.output.appendSlice(testing.allocator, bytes) catch unreachable;
            c.output.append(testing.allocator, '|') catch unreachable;
        }
    };
    var capture: Capture = .{};
    defer capture.output.deinit(testing.allocator);
    var cancel: std.atomic.Value(bool) = .init(false);
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "printf fir; sleep 0.05; printf 'st\nsec'; sleep 0.25; printf 'ond\ntrailing'" }, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 2000,
        .on_line = .{ .ctx = &capture, .emit = Capture.line },
    });
    defer testing.allocator.free(result.output);
    try testing.expect(result.term.success());
    try testing.expectEqualStrings("first|second|", capture.output.items);
    try testing.expectEqualStrings("first\nsecond\ntrailing", result.output);
    try testing.expect(capture.first.?.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() >= 200);

    capture.output.clearRetainingCapacity();
    const consumed = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "printf 'first\\nsecond\\ntrailing'" }, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 2000,
        .on_line = .{ .ctx = &capture, .emit = Capture.line, .consume = true },
    });
    defer testing.allocator.free(consumed.output);
    try testing.expectEqualStrings("first|second|", capture.output.items);
    try testing.expectEqualStrings("trailing", consumed.output);
}

test "process returns on shell exit and kills descendants holding stdout" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancel: std.atomic.Value(bool) = .init(false);
    const start = std.Io.Clock.awake.now(testing.io);
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{
            .argv = &.{ "bash", "-c", "(sleep 0.5; echo survived > survived) & printf 'started\n'; exit 7" },
            .cwd = .{ .dir = tmp.dir },
            .stdout = .pipe,
            .stderr = .ignore,
        },
        .cancel = &cancel,
        .timeout_ms = 2000,
    });
    defer testing.allocator.free(result.output);
    try testing.expectEqual(@as(?Stop, null), result.stop);
    try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, result.term);
    try testing.expectEqualStrings("started\n", result.output);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
    try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(600), .clock = .awake }, testing.io);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "survived", .{}));
}

test "process returns on shell exit when a setsid daemon holds the pipe" {
    var cancel: std.atomic.Value(bool) = .init(false);
    const start = std.Io.Clock.awake.now(testing.io);
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "setsid sh -c 'sleep 30' & echo before; exit 0" }, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 10000,
    });
    defer testing.allocator.free(result.output);
    try testing.expectEqualStrings("before\n", result.output);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 3000);
}

test "process drains buffered output and final lines after shell exit" {
    const Capture = struct {
        lines: usize = 0,
        fn line(ctx: *anyopaque, bytes: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            testing.expectEqualStrings("line", bytes) catch unreachable;
            c.lines += 1;
        }
    };
    var capture: Capture = .{};
    var cancel: std.atomic.Value(bool) = .init(false);
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "sleep 5 & printf 'line\n%.0s' {1..20000}; printf tail; exit 9" }, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 2000,
        .on_line = .{ .ctx = &capture, .emit = Capture.line },
    });
    defer testing.allocator.free(result.output);
    try testing.expectEqual(@as(?Stop, null), result.stop);
    try testing.expectEqual(std.process.Child.Term{ .exited = 9 }, result.term);
    try testing.expectEqual(20000, capture.lines);
    try testing.expectEqual(100004, result.output.len);
    try testing.expect(std.mem.endsWith(u8, result.output, "line\ntail"));
}

test "process zero timeout has no deadline even after output pipes close" {
    var cancel: std.atomic.Value(bool) = .init(false);
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "exec 1>&- 2>&-; sleep 0.05" }, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 0,
    });
    defer testing.allocator.free(result.output);
    try testing.expect(result.term.success());
    try testing.expect(result.stop == null);
}

test "process zero timeout still honors cancellation" {
    var cancel: std.atomic.Value(bool) = .init(false);
    const Observer = struct {
        fn tick(ctx: *anyopaque) void {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx));
            flag.store(true, .release);
        }
    };
    const result = try run(testing.allocator, testing.io, .{
        .spawn = .{ .argv = &.{ "bash", "-c", "sleep 5" }, .stdout = .pipe, .stderr = .ignore },
        .cancel = &cancel,
        .timeout_ms = 0,
        .on_tick = .{ .ctx = &cancel, .emit = Observer.tick },
    });
    defer testing.allocator.free(result.output);
    try testing.expectEqual(error.Canceled, result.stop.?);
}

test "only the selected API key reaches nib children and custom keys are stripped from bash" {
    const t = std.testing;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("SITE_KEY", "fake-custom-secret");
    try env.put("OPENAI_API_KEY", "other-fake-secret");
    var cancel: std.atomic.Value(bool) = .init(false);
    for ([_]bool{ false, true }) |inherit| {
        const result = try run(t.allocator, t.io, .{
            .spawn = .{ .argv = &.{"env"}, .environ_map = &env, .stdout = .pipe, .stderr = .ignore },
            .cancel = &cancel,
            .timeout_ms = 1000,
            .strip_api_key = if (inherit) null else "SITE_KEY",
            .inherit_api_key = if (inherit) "SITE_KEY" else null,
        });
        defer t.allocator.free(result.output);
        try t.expectEqual(inherit, std.mem.indexOf(u8, result.output, "fake-custom-secret") != null);
        try t.expect(std.mem.indexOf(u8, result.output, "other-fake-secret") == null);
    }
}
