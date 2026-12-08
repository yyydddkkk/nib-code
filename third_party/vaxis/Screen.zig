const std = @import("std");

const Cell = @import("Cell.zig");
const Shape = @import("Mouse.zig").Shape;
const Image = @import("Image.zig");
const Winsize = @import("main.zig").Winsize;
const Method = @import("gwidth.zig").Method;

const Screen = @This();
pub const Cursor = struct { row: u16 = 0, col: u16 = 0 };

width: u16 = 0,
height: u16 = 0,

width_pix: u16 = 0,
height_pix: u16 = 0,

buf: []StoredCell = &.{},
allocator: std.mem.Allocator = undefined,
extras: std.AutoHashMapUnmanaged(usize, Extras) = .empty,

cursor: Cursor = .{},
cursor_vis: bool = false,
cursor_secondary: []Cursor = &.{},

width_method: Method = .wcwidth,

mouse_shape: Shape = .default,
cursor_shape: Cell.CursorShape = .default,

pub const StoredCell = struct {
    grapheme: []const u8 = " ",
    style: @import("StoredStyle.zig").StoredStyle = .{},
    width: u8 = 1,
    scale: Cell.Scale = .{},
    default: bool = false,
    wrapped: bool = false,
    has_extras: bool = false,

    fn from(cell: Cell, has_extras: bool) StoredCell {
        return .{
            .grapheme = cell.char.grapheme,
            .width = cell.char.width,
            .style = .from(cell.style),
            .scale = cell.scale,
            .default = cell.default,
            .wrapped = cell.wrapped,
            .has_extras = has_extras,
        };
    }
};

const Extras = struct {
    link: Cell.Hyperlink = .{},
    image: ?Image.Placement = null,
};

pub fn init(alloc: std.mem.Allocator, winsize: Winsize) std.mem.Allocator.Error!Screen {
    const w = winsize.cols;
    const h = winsize.rows;
    const self = Screen{
        .allocator = alloc,
        .buf = try alloc.alloc(StoredCell, @as(usize, @intCast(w)) * h),
        .width = w,
        .height = h,
        .width_pix = winsize.x_pixel,
        .height_pix = winsize.y_pixel,
    };
    @memset(self.buf, .{});
    return self;
}

pub fn deinit(self: *Screen, alloc: std.mem.Allocator) void {
    self.extras.deinit(alloc);
    alloc.free(self.buf);
}

/// writes a cell to a location. 0 indexed
pub fn writeCell(self: *Screen, col: u16, row: u16, cell: Cell) void {
    if (col >= self.width or
        row >= self.height)
        return;
    const i = (@as(usize, @intCast(row)) * self.width) + col;
    self.writeAt(i, cell);
}

pub fn readCell(self: *const Screen, col: u16, row: u16) ?Cell {
    if (col >= self.width or
        row >= self.height)
        return null;
    const i = (@as(usize, @intCast(row)) * self.width) + col;
    return self.readAt(i);
}

fn hasExtras(cell: Cell) bool {
    return cell.image != null or cell.link.uri.len != 0 or cell.link.params.len != 0;
}

pub fn writeAt(self: *Screen, i: usize, cell: Cell) void {
    const extended = hasExtras(cell);
    if (extended) {
        self.extras.put(self.allocator, i, .{ .link = cell.link, .image = cell.image }) catch
            @panic("cannot store vaxis cell metadata");
    } else if (self.buf[i].has_extras) {
        _ = self.extras.remove(i);
    }
    self.buf[i] = .from(cell, extended);
}

pub fn readAt(self: *const Screen, i: usize) Cell {
    const cell = self.buf[i];
    const extras: Extras = if (cell.has_extras) self.extras.get(i).? else .{};
    return .{
        .char = .{ .grapheme = cell.grapheme, .width = cell.width },
        .style = cell.style.toStyle(),
        .scale = cell.scale,
        .default = cell.default,
        .wrapped = cell.wrapped,
        .link = extras.link,
        .image = extras.image,
    };
}

pub fn fill(self: *Screen, start: usize, end: usize, cell: Cell) void {
    if (hasExtras(cell)) {
        for (start..end) |i| self.writeAt(i, cell);
        return;
    }
    if (self.extras.count() != 0) {
        if (start == 0 and end == self.buf.len) {
            self.extras.clearRetainingCapacity();
        } else {
            for (self.buf[start..end], start..) |stored, i| {
                if (stored.has_extras) _ = self.extras.remove(i);
            }
        }
    }
    @memset(self.buf[start..end], .from(cell, false));
}

pub fn copyFrom(self: *Screen, dst: usize, source: *const Screen, start: usize, len: usize) void {
    if (self.extras.count() == 0 and source.extras.count() == 0) {
        @memmove(self.buf[dst..][0..len], source.buf[start..][0..len]);
    } else if (self == source and dst > start) {
        var i = len;
        while (i > 0) {
            i -= 1;
            self.writeAt(dst + i, source.readAt(start + i));
        }
    } else {
        for (0..len) |i| self.writeAt(dst + i, source.readAt(start + i));
    }
}

pub fn clear(self: *Screen) void {
    self.fill(0, self.buf.len, .{});
}
