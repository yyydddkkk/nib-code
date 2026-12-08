const std = @import("std");
const linux = std.os.linux;
const lite = @import("lite.zig");

extern "c" fn wcwidth(wchar: c_int) c_int;

pub const prompt: [6]u8 linksection(".rodata.lite_start") = "nib > ".*;
const small_prompt: [2]u8 linksection(".rodata.lite_start") = "> ".*;

pub fn columns() ?usize {
    var size: std.posix.winsize = undefined;
    if (linux.errno(linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&size))) != .SUCCESS) return null;
    return if (size.col == 0) 80 else size.col;
}

pub fn readPrompt(buffer: []u8) !?[]const u8 {
    try lite.writeAll(1, labelFor(columns() orelse 80));
    var input: [4]u8 = undefined;
    var pending: usize = 0;
    var expected: usize = 0;
    var len: usize = 0;
    var escape: enum { none, start, sequence } = .none;
    var byte: [1]u8 = undefined;
    while (try lite.read(0, &byte) != 0) {
        const b = byte[0];
        if (b == '\n' or b == '\r') {
            try lite.writeAll(1, "\n");
            if (pending != 0) return error.InvalidPromptUtf8;
            return buffer[0..len];
        }
        switch (escape) {
            .none => {},
            .start => {
                escape = .none;
                if (b == '[' or b == 'O') {
                    escape = .sequence;
                    continue;
                }
            },
            .sequence => {
                if (b >= 0x40 and b <= 0x7e) escape = .none;
                if (b >= 0x20) continue;
                escape = .none;
            },
        }
        switch (b) {
            0x1b => escape = .start,
            0x08, 0x7f => {
                if (pending != 0) {
                    pending = 0;
                } else if (len != 0) {
                    len = previous(buffer[0..len]);
                    try draw(buffer[0..len]);
                }
            },
            0x04 => if (len == 0 and pending == 0) return null,
            0x15 => {
                len = 0;
                pending = 0;
                try draw("");
            },
            0x17 => {
                while (len != 0 and buffer[len - 1] == ' ') len -= 1;
                while (len != 0 and buffer[len - 1] != ' ') len = previous(buffer[0..len]);
                pending = 0;
                try draw(buffer[0..len]);
            },
            0x00...0x03, 0x05...0x07, 0x0b...0x0c, 0x0e...0x14, 0x16, 0x18...0x1a, 0x1c...0x1f => {},
            else => {
                if (pending == 0) {
                    expected = std.unicode.utf8ByteSequenceLength(b) catch {
                        try lite.writeAll(1, "\x07");
                        continue;
                    };
                } else if (b & 0xc0 != 0x80) {
                    pending = 0;
                    try lite.writeAll(1, "\x07");
                    if (b >= 0x80) continue;
                    expected = 1;
                }
                input[pending] = if (b == '\t') ' ' else b;
                pending += 1;
                if (pending != expected) continue;
                pending = 0;
                const char = input[0..expected];
                _ = std.unicode.utf8Decode(char) catch {
                    try lite.writeAll(1, "\x07");
                    continue;
                };
                if (char.len > buffer.len - len) {
                    try lite.writeAll(1, "\x07");
                    continue;
                }
                @memcpy(buffer[len..][0..char.len], char);
                len += char.len;
                try draw(buffer[0..len]);
            },
        }
    }
    return if (len == 0) null else buffer[0..len];
}

fn previous(text: []const u8) usize {
    var i = text.len - 1;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

fn tailStart(text: []const u8, limit: usize) usize {
    var end = text.len;
    var used: usize = 0;
    while (end > 0) {
        const start = previous(text[0..end]);
        const cp = std.unicode.utf8Decode(text[start..end]) catch unreachable;
        const width: usize = if (cp < 0x80) 1 else blk: {
            const w = wcwidth(cp);
            break :blk if (w < 0) 2 else @intCast(w);
        };
        if (width > limit - used) break;
        used += width;
        end = start;
    }
    return end;
}

fn labelFor(cols: usize) []const u8 {
    return if (cols > prompt.len) &prompt else if (cols > 2) &small_prompt else if (cols == 2) small_prompt[0..1] else "";
}

noinline fn draw(text: []const u8) !void {
    const cols = columns() orelse 80;
    const label = labelFor(cols);
    const limit = cols -| (label.len + 1);
    const start = tailStart(text, limit);
    const move = switch (label.len) {
        6 => "\r\x1b[6C\x1b[K",
        2 => "\r\x1b[2C\x1b[K",
        1 => "\r\x1b[1C\x1b[K",
        else => "\r\x1b[K",
    };
    try lite.writeAll(1, move);
    if (start == 0) {
        try lite.writeAll(1, text);
    } else if (limit >= 2) {
        try lite.writeAll(1, "‹ ");
        try lite.writeAll(1, text[tailStart(text, limit - 2)..]);
    }
}
