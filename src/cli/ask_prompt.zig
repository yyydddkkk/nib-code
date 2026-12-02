const std = @import("std");
const os = @import("builtin").os.tag;
const posix = std.posix;
const session = @import("../session.zig");

const stderr = std.Io.File.stderr;

pub fn read(io: std.Io, allocator: std.mem.Allocator) !?[]const u8 {
    const supports_utf8_erase = os == .linux or os == .macos;
    const erase = if (supports_utf8_erase) Utf8Erase.enable() else {};
    defer if (supports_utf8_erase) {
        if (erase) |*guard| guard.restore();
    };
    try stderr().writeStreamingAll(io, "nib > ");
    var buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &buffer);
    const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.PromptTooLong,
        else => return err,
    } orelse {
        try stderr().writeStreamingAll(io, "\n");
        return null;
    };
    if (std.mem.trim(u8, line, " \t\r").len == 0) return null;
    return try allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
}

const Utf8Erase = struct {
    const signals = [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT };
    const fd = posix.STDIN_FILENO;

    // Only the initial CLI read owns this snapshot; it stays fixed while the handlers are installed.
    var saved: posix.termios = undefined;
    previous: [signals.len]posix.Sigaction = undefined,

    fn enable() ?Utf8Erase {
        const original = posix.tcgetattr(fd) catch return null;
        if (!original.lflag.ICANON or original.iflag.IUTF8) return null;
        var enabled = original;
        enabled.iflag.IUTF8 = true;
        saved = original;
        var guard: Utf8Erase = .{};
        const action: posix.Sigaction = .{
            .handler = .{ .handler = interrupted },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESETHAND,
        };
        for (signals, &guard.previous) |sig, *previous| posix.sigaction(sig, &action, previous);
        posix.tcsetattr(fd, .NOW, enabled) catch {
            guard.restore();
            return null;
        };
        return guard;
    }

    fn restore(guard: *const Utf8Erase) void {
        posix.tcsetattr(fd, .NOW, saved) catch {};
        for (signals, &guard.previous) |sig, *previous| posix.sigaction(sig, previous, null);
    }

    fn interrupted(sig: posix.SIG) callconv(.c) void {
        posix.tcsetattr(fd, .NOW, saved) catch {};
        posix.raise(sig) catch {};
    }
};

pub fn turn(s: *session.Session, env: *const std.process.Environ.Map, prompt: []const u8, cancel: *const std.atomic.Value(bool), detail: *?[]u8) !void {
    var status: Status = .{ .io = s.io };
    const ansi = !std.mem.eql(u8, env.get("TERM") orelse "", "dumb") and (stderr().supportsAnsiEscapeCodes(s.io) catch false);
    var ticker = if (ansi) s.io.concurrent(Status.tick, .{&status}) catch null else null;
    defer if (ticker) |*f| {
        f.cancel(s.io);
        if (status.drawn) stderr().writeStreamingAll(s.io, Status.clear) catch {};
    };
    try s.turn(prompt, .{ .ctx = &status, .emit = Status.event, .onModelActivity = Status.activity }, cancel, detail);
}

const Phase = enum(u8) {
    waiting,
    thinking,
    response,
    script,
    command,
    agent,
    background,
    retrying,
    working,

    fn label(p: Phase) []const u8 {
        return switch (p) {
            .waiting => "Waiting for model",
            .thinking => "Thinking",
            .response => "Preparing response",
            .script => "Running script",
            .command => "Running command",
            .agent => "Running agent",
            .background => "Waiting for background work",
            .retrying => "Retrying model request",
            .working => "Working",
        };
    }
};

const Status = struct {
    const clear = "\r\x1b[2K";

    io: std.Io,
    phase: std.atomic.Value(Phase) = .init(.waiting),
    drawn: bool = false,

    fn event(ctx: *anyopaque, ev: session.Event) !void {
        const s: *Status = @ptrCast(@alignCast(ctx));
        const current = s.phase.load(.monotonic);
        const next: Phase = switch (ev) {
            .step => .waiting,
            .delta => |d| if (d.kind == .reasoning) .thinking else .response,
            .retry => .retrying,
            .run_start => .script,
            .run_end => |r| if (r.background_id != null) .background else .working,
            .progress => |p| switch (p.state) {
                .working => if (current != .script and current != .command and current != .agent and current != .background) return else switch (p.kind) {
                    .bash => .command,
                    .agent => .agent,
                    .run => .script,
                },
                .done, .failed, .canceled, .timed_out => if (current == .command or current == .agent) .working else return,
                .queued => return,
            },
            else => return,
        };
        s.phase.store(next, .monotonic);
    }

    fn activity(ctx: *anyopaque, activity_event: session.ModelActivity) !void {
        const s: *Status = @ptrCast(@alignCast(ctx));
        if (activity_event == .waiting) s.phase.store(.background, .monotonic);
    }

    fn tick(s: *Status) void {
        const start = std.Io.Clock.awake.now(s.io);
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(350) }, s.io) catch return;
        var previous: ?Phase = null;
        var previous_sec: i64 = -1;
        while (true) {
            const phase = s.phase.load(.monotonic);
            const seconds = start.durationTo(std.Io.Clock.awake.now(s.io)).toSeconds();
            if (phase != previous or seconds != previous_sec) {
                var buffer: [96]u8 = undefined;
                const line = std.fmt.bufPrint(&buffer, clear ++ "{s} · {d}s", .{ phase.label(), seconds }) catch unreachable;
                s.drawn = true;
                stderr().writeStreamingAll(s.io, line) catch return;
                previous = phase;
                previous_sec = seconds;
            }
            std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(100) }, s.io) catch return;
        }
    }
};
