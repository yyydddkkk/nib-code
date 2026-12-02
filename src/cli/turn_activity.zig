const std = @import("std");
const session = @import("../session.zig");

const Phase = enum {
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

pub const Status = struct {
    const clear = "\r\x1b[2K";

    io: std.Io,
    enabled: bool,
    ellipsis: bool = false,
    mutex: std.Io.Mutex = .init,
    phase: ?Phase = .waiting,
    shown: ?Phase = null,
    shown_seconds: i64 = -1,

    pub fn init(io: std.Io, env: *const std.process.Environ.Map) Status {
        return .{ .io = io, .enabled = !std.mem.eql(u8, env.get("TERM") orelse "", "dumb") and (std.Io.File.stderr().supportsAnsiEscapeCodes(io) catch false) };
    }

    pub fn start(s: *Status) ?std.Io.Future(void) {
        return if (s.enabled) s.io.concurrent(tick, .{s}) catch null else null;
    }

    pub fn stop(s: *Status, task: *?std.Io.Future(void)) void {
        if (task.*) |*f| f.cancel(s.io);
        s.hide() catch {};
    }

    pub fn event(ctx: *anyopaque, ev: session.Event) !void {
        const s: *Status = @ptrCast(@alignCast(ctx));
        if (!s.enabled) return;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const current = s.phase;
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
        s.phase = next;
    }

    pub fn activity(ctx: *anyopaque, activity_event: session.ModelActivity) !void {
        const s: *Status = @ptrCast(@alignCast(ctx));
        if (activity_event == .waiting) s.set(.background);
    }

    pub fn tool(s: *Status, name: []const u8) void {
        if (std.mem.eql(u8, name, "bash")) s.set(.command);
        if (std.mem.eql(u8, name, "agent")) s.set(.agent);
    }

    fn set(s: *Status, phase: Phase) void {
        if (!s.enabled) return;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.phase = phase;
    }

    pub fn hide(s: *Status) !void {
        if (!s.enabled) return;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.phase = null;
        if (s.shown != null) {
            s.shown = null;
            try std.Io.File.stderr().writeStreamingAll(s.io, clear);
        }
    }

    fn draw(s: *Status, seconds: i64) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const phase = s.phase orelse return;
        if (phase == s.shown and seconds == s.shown_seconds) return;
        var buffer: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, clear ++ "{s}{s} · {d}s", .{ phase.label(), if (s.ellipsis) "..." else "", seconds }) catch unreachable;
        s.shown = phase;
        s.shown_seconds = seconds;
        try std.Io.File.stderr().writeStreamingAll(s.io, line);
    }

    fn tick(s: *Status) void {
        const start_time = std.Io.Clock.awake.now(s.io);
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(350) }, s.io) catch return;
        while (true) {
            s.draw(start_time.durationTo(std.Io.Clock.awake.now(s.io)).toSeconds()) catch return;
            std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(100) }, s.io) catch return;
        }
    }
};
