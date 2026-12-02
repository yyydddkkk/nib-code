const std = @import("std");
const os = @import("builtin").os.tag;
const InputMode = @import("input_mode.zig").InputMode;
const session = @import("../session.zig");
const Status = @import("turn_activity.zig").Status;

const stderr = std.Io.File.stderr;

pub fn read(io: std.Io, allocator: std.mem.Allocator) !?[]const u8 {
    const supports_utf8_erase = os == .linux or os == .macos;
    const erase = if (supports_utf8_erase) InputMode.enable() else {};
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

pub fn turn(s: *session.Session, env: *const std.process.Environ.Map, prompt: []const u8, cancel: *const std.atomic.Value(bool), detail: *?[]u8) !void {
    var status = Status.init(s.io, env);
    var ticker = status.start();
    defer status.stop(&ticker);
    try s.turn(prompt, .{ .ctx = &status, .emit = Status.event, .onModelActivity = Status.activity }, cancel, detail);
}
