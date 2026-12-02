const std = @import("std");
const session = @import("../session.zig");
const runner = @import("../session/run.zig");
const replay = @import("../replay.zig");
const session_log = @import("../session/log.zig");
const Status = @import("turn_activity.zig").Status;

pub const Printer = struct {
    output: *std.Io.Writer,
    number: usize = 0,
    partial_line: bool = false,
    status: *Status,
    streaming: bool = false,

    pub fn sink(p: *Printer) session.Sink {
        return .{ .ctx = p, .emit = emit, .onRunsCommitted = committed, .onModelActivity = activity, .onToolActivity = toolActivity };
    }

    fn emit(ctx: *anyopaque, event: session.Event) !void {
        const p: *Printer = @ptrCast(@alignCast(ctx));
        switch (event) {
            .step, .run_start, .retry => {
                try p.endLine();
                try p.output.flush();
                try Status.event(p.status, event);
            },
            .delta => |delta| if (delta.kind == .text and delta.text.len != 0) {
                if (!p.streaming) try p.status.hide();
                p.streaming = true;
                try p.output.writeAll(delta.text);
                p.partial_line = !std.mem.endsWith(u8, delta.text, "\n");
                try p.output.flush();
            } else if (delta.kind == .reasoning and !p.streaming) try Status.event(p.status, event),
            .notice => |text| if (text.len != 0) {
                try p.endLine();
                try p.output.print("{s}\n", .{text});
                try p.output.flush();
            },
            .background => |status| if (status.completion) |completion| {
                try p.endLine();
                try p.output.print("Run {s} · {s}\n", .{ status.id, if (completion.ok) "completed" else "failed" });
                try p.output.flush();
            },
            .turn_end => {
                try p.endLine();
                try p.output.flush();
            },
            else => try Status.event(p.status, event),
        }
    }

    fn activity(ctx: *anyopaque, event: session.ModelActivity) !void {
        const p: *Printer = @ptrCast(@alignCast(ctx));
        if (event == .waiting) {
            try p.endLine();
            try p.output.flush();
            try Status.activity(p.status, event);
        }
    }

    fn toolActivity(ctx: *anyopaque, name: []const u8) !void {
        const p: *Printer = @ptrCast(@alignCast(ctx));
        p.status.tool(name);
    }

    fn endLine(p: *Printer) !void {
        try p.status.hide();
        p.streaming = false;
        if (p.partial_line) try p.output.writeByte('\n');
        p.partial_line = false;
    }

    fn committed(ctx: *anyopaque, runs: []const runner.Executed) !void {
        if (runs.len == 0) return;
        const p: *Printer = @ptrCast(@alignCast(ctx));
        try p.endLine();
        for (runs) |run| {
            p.number += 1;
            try p.output.print("Run {d}", .{p.number});
            if (run.background_id) |id| {
                try p.output.print(" · running in background ({s})", .{id});
            } else if (!run.ok) {
                try p.output.writeAll(" · failed");
            } else {
                const summary = run.tool_summary orelse @import("../session/tool_summary.zig").Summary{};
                for (summary.counts) |item| {
                    try p.output.print(" · {s}", .{item.name});
                    if (item.count > 1) try p.output.print(" ×{d}", .{item.count});
                }
                if (summary.omitted != 0) try p.output.print(" · {d} more", .{summary.omitted});
                if (summary.counts.len == 0 and summary.omitted == 0) try p.output.writeAll(" · completed");
                if ((summary.failures orelse 0) != 0) try p.output.print(" · {d} failed", .{summary.failures.?});
            }
            try p.output.writeByte('\n');
            if (!run.ok) try printOutput(p.output, firstLine(run.error_text orelse run.output));
            if (run.ok) if (run.completion_summary) |text| {
                try printOutput(p.output, firstLine(text));
            };
        }
        try p.output.flush();
    }
};

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    return trimmed[0 .. std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len];
}

fn readLog(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
}

pub fn count(init: std.process.Init, home: []const u8, id: []const u8) !usize {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/sessions/{s}.jsonl", .{ home, id });
    return (try replay.loadLoggedRuns(a, try readLog(init.io, a, path), true)).len;
}

pub fn show(init: std.process.Init, id: []const u8, number: []const u8, output: *std.Io.Writer) !void {
    const index = std.fmt.parseInt(usize, number, 10) catch return error.LiteRunNotFound;
    if (index == 0) return error.LiteRunNotFound;
    const a = init.arena.allocator();
    const home = try @import("../config.zig").home(a, init.environ_map);
    const dir = try std.fs.path.join(a, &.{ home, "sessions" });
    const path = if (std.mem.eql(u8, id, "-c")) blk: {
        const cwd = try std.process.currentPathAlloc(init.io, a);
        break :blk try session_log.latest(init.io, a, dir, cwd);
    } else blk: {
        if (id.len != 32 or std.mem.indexOfNone(u8, id, "0123456789abcdef") != null) return error.InvalidSessionId;
        break :blk try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ dir, id });
    };
    const data = readLog(init.io, a, path) catch |err| switch (err) {
        error.FileNotFound => return error.LiteRunNotFound,
        else => return err,
    };
    const runs = try replay.loadLoggedRuns(a, data, true);
    if (index > runs.len) return error.LiteRunNotFound;
    const saved = runs[index - 1].expected orelse return error.LiteOutputUnavailable;
    const output_dir = try std.fmt.allocPrint(a, "{s}/{s}.outputs/", .{ dir, std.fs.path.stem(path) });
    try output.print("Run {d} output\n", .{index});
    if (!try showArtifact(init.io, a, output_dir, saved, output)) try printOutput(output, saved);
    try output.flush();
}

fn showArtifact(io: std.Io, a: std.mem.Allocator, dir: []const u8, saved: []const u8, output: *std.Io.Writer) !bool {
    var lines = std.mem.splitScalar(u8, saved, '\n');
    var found = false;
    while (lines.next()) |line| {
        if (line.len == 0 or line[line.len - 1] != ']') continue;
        const partial = std.mem.startsWith(u8, line, "[full output (first 16 MiB): ");
        const prefix = if (partial) "[full output (first 16 MiB): " else "[full output: ";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const path = line[prefix.len .. line.len - 1];
        if (!std.mem.startsWith(u8, path, dir)) continue;
        const name = path[dir.len..];
        if (name.len != 36 or !std.mem.endsWith(u8, name, ".txt") or std.mem.indexOfNone(u8, name[0..32], "0123456789abcdef") != null) continue;
        const file = std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch continue;
        defer file.close(io);
        const stat = file.stat(io) catch continue;
        if (stat.kind != .file) continue;
        const max_bytes = @import("../session/output.zig").max_saved_bytes;
        var reader = file.reader(io, &.{});
        const bytes = reader.interface.allocRemaining(a, .limited(max_bytes)) catch continue;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, name[0..32], &std.fmt.bytesToHex(digest[0..16].*, .lower))) continue;
        try printOutput(output, bytes);
        if (partial) try output.writeAll("[Only the first 16 MiB were saved]\n");
        found = true;
    }
    return found;
}

fn printOutput(output: *std.Io.Writer, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, i| switch (byte) {
        '\n', '\t', 0x20...0x7e, 0x80...0xff => {},
        else => {
            try output.writeAll(text[start..i]);
            try output.print("\\x{x:0>2}", .{byte});
            start = i + 1;
        },
    };
    try output.writeAll(text[start..]);
    if (!std.mem.endsWith(u8, text, "\n")) try output.writeByte('\n');
}
