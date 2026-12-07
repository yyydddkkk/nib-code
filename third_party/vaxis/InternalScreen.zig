const std = @import("std");
const assert = std.debug.assert;
const Style = @import("StoredStyle.zig").StoredStyle;
const Cell = @import("Cell.zig");
const MouseShape = @import("Mouse.zig").Shape;
const CursorShape = Cell.CursorShape;

const log = std.log.scoped(.vaxis);

const InternalScreen = @This();

const Grapheme = struct {
    const inline_size = @sizeOf([*]u8);
    storage: union { small: [inline_size]u8, large: [*]u8 } = .{ .small = [_]u8{' '} ++ @as([inline_size - 1]u8, @splat(0)) },
    len: usize = 1,

    fn bytes(g: *const Grapheme) []const u8 {
        return if (g.len <= inline_size) g.storage.small[0..g.len] else g.storage.large[0..g.len];
    }

    fn set(g: *Grapheme, alloc: std.mem.Allocator, text: []const u8) !void {
        if (text.len <= inline_size) {
            var small: [inline_size]u8 = undefined;
            @memcpy(small[0..text.len], text);
            g.deinit(alloc);
            g.storage = .{ .small = small };
        } else if (g.len > inline_size) {
            if (g.len == text.len) {
                @memcpy(g.storage.large[0..g.len], text);
            } else {
                const replacement = try alloc.dupe(u8, text);
                g.deinit(alloc);
                g.storage = .{ .large = replacement.ptr };
            }
        } else {
            g.storage = .{ .large = (try alloc.dupe(u8, text)).ptr };
        }
        g.len = text.len;
    }

    fn deinit(g: *Grapheme, alloc: std.mem.Allocator) void {
        if (g.len > inline_size) alloc.free(g.storage.large[0..g.len]);
    }
};

pub const InternalCell = struct {
    char: Grapheme = .{},
    style: Style = .{},
    link: ?*OwnedLink = null,
    // if we got skipped because of a wide character
    skipped: bool = false,
    default: bool = true,

    // If we should skip rendering *this* round due to being printed over previously (from a scaled
    // cell, for example)
    skip: bool = false,

    scale: Cell.Scale = .{},

    pub fn eql(self: *const InternalCell, cell: Cell) bool {
        return self.eqlParts(cell.char.grapheme, .from(cell.style), cell.default, cell.link);
    }

    pub inline fn eqlPlain(self: *const InternalCell, cell: *const @import("Screen.zig").StoredCell) bool {
        return self.eqlParts(cell.grapheme, cell.style, cell.default, .{});
    }

    inline fn eqlParts(self: *const InternalCell, grapheme: []const u8, style: Style, is_default: bool, current_link: Cell.Hyperlink) bool {
        if (self.default and is_default) return true;
        const link = self.hyperlink();
        return std.mem.eql(u8, self.char.bytes(), grapheme) and
            Style.eql(self.style, style) and
            std.mem.eql(u8, link.uri, current_link.uri) and
            std.mem.eql(u8, link.params, current_link.params);
    }
    fn hyperlink(cell: InternalCell) Cell.Hyperlink {
        const link = cell.link orelse return .{};
        return .{ .uri = link.uri.items, .params = link.params.items };
    }
};

const OwnedLink = struct {
    uri: std.ArrayList(u8) = .empty,
    params: std.ArrayList(u8) = .empty,

    fn set(link: *OwnedLink, alloc: std.mem.Allocator, value: Cell.Hyperlink) void {
        link.uri.clearRetainingCapacity();
        link.uri.appendSlice(alloc, value.uri) catch |err| log.warn("couldn't write uri: {t}", .{err});
        link.params.clearRetainingCapacity();
        link.params.appendSlice(alloc, value.params) catch |err| log.warn("couldn't write uri_id: {t}", .{err});
    }
};

arena: *std.heap.ArenaAllocator,
width: u16 = 0,
height: u16 = 0,

buf: []InternalCell,

cursor_vis: bool = false,
cursor_shape: CursorShape = .default,

mouse_shape: MouseShape = .default,

/// sets each cell to the default cell
pub fn init(gpa: std.mem.Allocator, w: u16, h: u16) !InternalScreen {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();
    var screen = InternalScreen{
        .arena = arena,
        .buf = try arena.allocator().alloc(InternalCell, @as(usize, @intCast(w)) * h),
    };
    @memset(screen.buf, .{});
    screen.width = w;
    screen.height = h;
    return screen;
}

pub fn deinit(self: *InternalScreen, alloc: std.mem.Allocator) void {
    for (self.buf) |*cell| cell.char.deinit(alloc);
    self.arena.deinit();
    alloc.destroy(self.arena);
    self.* = undefined;
}

/// writes a cell to a location. 0 indexed
pub fn writeCell(
    self: *InternalScreen,
    col: u16,
    row: u16,
    cell: Cell,
) void {
    if (self.width <= col) {
        // column out of bounds
        return;
    }
    if (self.height <= row) {
        // height out of bounds
        return;
    }
    const i = (@as(usize, @intCast(row)) * self.width) + col;
    assert(i < self.buf.len);
    self.buf[i].char.set(self.arena.child_allocator, cell.char.grapheme) catch |err| {
        log.warn("couldn't write grapheme: {t}", .{err});
    };
    if (self.buf[i].link) |link| {
        link.set(self.arena.allocator(), cell.link);
    } else if (cell.link.uri.len != 0 or cell.link.params.len != 0) {
        const link = self.arena.allocator().create(OwnedLink) catch |err| {
            log.warn("couldn't store hyperlink: {t}", .{err});
            self.buf[i].style = .from(cell.style);
            self.buf[i].default = cell.default;
            return;
        };
        link.* = .{};
        link.set(self.arena.allocator(), cell.link);
        self.buf[i].link = link;
    }
    self.buf[i].style = .from(cell.style);
    self.buf[i].default = cell.default;
}

pub fn readCell(self: *InternalScreen, col: u16, row: u16) ?Cell {
    if (self.width <= col) {
        // column out of bounds
        return null;
    }
    if (self.height <= row) {
        // height out of bounds
        return null;
    }
    const i = (@as(usize, row) * self.width) + col;
    assert(i < self.buf.len);
    const cell = &self.buf[i];
    return .{
        .char = .{ .grapheme = cell.char.bytes() },
        .style = cell.style.toStyle(),
        .link = cell.hyperlink(),
        .default = cell.default,
    };
}

test "InternalScreen: out-of-bounds read/write are ignored" {
    var screen = try InternalScreen.init(std.testing.allocator, 2, 2);
    defer screen.deinit(std.testing.allocator);

    const sentinel: Cell = .{ .char = .{ .grapheme = "A", .width = 1 } };
    screen.writeCell(0, 1, sentinel);

    const oob_cell: Cell = .{ .char = .{ .grapheme = "X", .width = 1 } };
    screen.writeCell(2, 0, oob_cell);
    const read_back = screen.readCell(0, 1) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.eql(u8, read_back.char.grapheme, "A"));
    try std.testing.expect(screen.readCell(2, 0) == null);
}

test {
    std.testing.refAllDecls(@This());
}
