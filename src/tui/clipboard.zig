const std = @import("std");
const builtin = @import("builtin");
const image = @import("../image.zig");

pub const Result = union(enum) {
    /// PNG bytes owned by the caller.
    png: []u8,
    no_tool,
    no_image,
    too_large,
};

const mac_script =
    \\ObjC.import('AppKit');
    \\const pasteboard = $.NSPasteboard.generalPasteboard;
    \\let data = pasteboard.dataForType($.NSPasteboardTypePNG);
    \\if (data.isNil()) {
    \\    const tiff = pasteboard.dataForType($.NSPasteboardTypeTIFF);
    \\    if (tiff.isNil()) throw Error('No clipboard image');
    \\    const bitmap = $.NSBitmapImageRep.imageRepWithData(tiff);
    \\    if (bitmap.isNil()) throw Error('Invalid clipboard image');
    \\    data = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $.NSDictionary.dictionary);
    \\    if (data.isNil()) throw Error('Could not encode clipboard image');
    \\}
    \\$.NSFileHandle.fileHandleWithStandardOutput.writeData(data);
;

const linux_script =
    \\if [ -n "$WAYLAND_DISPLAY" ] && command -v wl-paste >/dev/null 2>&1; then exec wl-paste --type image/png
    \\elif command -v xclip >/dev/null 2>&1; then exec xclip -selection clipboard -t image/png -o
    \\fi
    \\exit 127
;

/// Tests only: replaces the system clipboard reader.
pub var reader_override: ?*const fn (std.mem.Allocator) Result = null;

pub fn readImage(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Result {
    if (reader_override) |read| return read(gpa);
    if (builtin.os.tag == .windows) return @import("clipboard/windows.zig").readImage(gpa);
    const ran = std.process.run(gpa, io, .{
        .argv = if (builtin.os.tag == .macos) &.{ "osascript", "-l", "JavaScript", "-e", mac_script } else &.{ "/bin/sh", "-c", linux_script },
        .environ_map = env,
        .stdout_limit = .limited(image.max_bytes),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    }) catch |err| switch (err) {
        error.StreamTooLong => return .too_large,
        error.Timeout => return .no_image,
        else => return err,
    };
    defer gpa.free(ran.stderr);
    const code: ?u8 = switch (ran.term) {
        .exited => |value| value,
        else => null,
    };
    if (code == 127) {
        gpa.free(ran.stdout);
        return .no_tool;
    }
    if (code != 0 or image.probe(ran.stdout) == null) {
        gpa.free(ran.stdout);
        return .no_image;
    }
    return .{ .png = ran.stdout };
}
