const std = @import("std");

pub const Lines = struct {
    reader: *std.Io.Reader,
    line: std.Io.Writer.Allocating,
    offset: u64 = 0,
    unterminated: bool = false,

    pub fn init(a: std.mem.Allocator, reader: *std.Io.Reader) Lines {
        return .{ .reader = reader, .line = .init(a) };
    }

    pub fn deinit(lines: *Lines) void {
        lines.line.deinit();
    }

    // Only newline-committed records are returned. The offset includes a torn tail.
    pub fn next(lines: *Lines) !?[]const u8 {
        const reader = lines.reader;
        if (reader.buffer.len == 0) return null;
        const buffered = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
        if (std.mem.indexOfScalar(u8, buffered, '\n')) |end| {
            reader.toss(end + 1);
            lines.offset += end + 1;
            return buffered[0..end];
        }
        lines.line.clearRetainingCapacity();
        const len = try reader.streamDelimiterEnding(&lines.line.writer, '\n');
        lines.offset += len;
        if (reader.bufferedLen() == 0) {
            lines.unterminated = len != 0;
            return null;
        }
        reader.toss(1);
        lines.offset += 1;
        return lines.line.written();
    }
};

test "committed lines cross read buffers and exclude the unterminated tail" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = "\nshort\nlonger than the read buffer\nlast";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "log", .data = data });
    const file = try tmp.dir.openFile(t.io, "log", .{});
    defer file.close(t.io);
    var buffer: [4]u8 = undefined;
    var reader = file.reader(t.io, &buffer);
    var lines = Lines.init(t.allocator, &reader.interface);
    defer lines.deinit();
    try t.expectEqualStrings("", (try lines.next()).?);
    try t.expectEqualStrings("short", (try lines.next()).?);
    try t.expectEqualStrings("longer than the read buffer", (try lines.next()).?);
    try t.expectEqual(@as(u64, data.len - 4), lines.offset);
    try t.expect((try lines.next()) == null);
    try t.expect(lines.unterminated);
    try t.expectEqual(@as(u64, data.len), lines.offset);
    try t.expect((try lines.next()) == null);
    try t.expect(lines.unterminated);
}

test "empty and newline terminated input do not need tail repair" {
    const t = std.testing;
    for ([_][]const u8{ "", "\n", "record\n" }) |data| {
        var reader = std.Io.Reader.fixed(data);
        var lines = Lines.init(t.allocator, &reader);
        defer lines.deinit();
        while (try lines.next()) |_| {}
        try t.expect(!lines.unterminated);
        try t.expectEqual(@as(u64, data.len), lines.offset);
    }
}
