const std = @import("std");
const vaxis = @import("vaxis");

pub const header = 3;
pub const Layout = struct {
    active: usize = 0,
    count: usize = 0,

    pub fn recent(l: Layout) bool {
        return l.active > 0 and l.active < l.count;
    }

    pub fn top(l: Layout, index: usize) usize {
        if (index < l.active) return index * 2;
        return index + l.active + @as(usize, if (l.recent()) 3 else 0);
    }

    pub fn height(l: Layout) usize {
        return l.top(l.count);
    }

    pub fn hit(l: Layout, row: usize) ?usize {
        if (row < 2 * l.active) return row / 2;
        const start = l.top(l.active);
        if (row < start or row >= l.height()) return null;
        return l.active + row - start;
    }
};

pub const List = struct {
    layout: Layout = .{},
    width: u16 = 0,
    visible: usize = 0,
    offset: usize = 0,
    hover: ?usize = null,
    follow: bool = true,

    pub fn resize(list: *List, win: vaxis.Window, full: bool, selected: usize) void {
        list.width = if (full) 0 else if (win.width < 90) win.width else std.math.clamp(win.width *| 8 / 25, 30, 44);
        const visible = win.height -| header;
        if (visible != list.visible or full) list.hover = null;
        list.visible = visible;
        list.clamp();
        if (list.follow) list.reveal(selected);
    }

    fn clamp(list: *List) void {
        list.offset = @min(list.offset, list.layout.height() -| list.visible);
    }

    pub fn reveal(list: *List, selected: usize) void {
        if (list.visible == 0 or selected >= list.layout.count) return;
        const top = list.layout.top(selected);
        const h: usize = if (selected < list.layout.active and list.visible > 1) 2 else 1;
        list.offset = std.math.clamp(list.offset, top + h -| list.visible, top);
    }

    pub fn reorder(list: *List, next: Layout, old_index: usize, new_index: usize) void {
        const old = list.layout.top(old_index);
        if (old_index < list.layout.count and old >= list.offset and old < list.offset + list.visible) {
            list.offset = next.top(new_index) -| (old - list.offset);
        }
        list.layout = next;
        list.hover = null;
        list.clamp();
    }

    pub fn wheel(list: *List, up: bool) void {
        list.follow = false;
        list.offset = if (up) list.offset -| 3 else list.offset + 3;
        list.clamp();
    }

    pub fn at(list: List, row: i16) ?usize {
        if (row < header or row >= header + list.visible) return null;
        return list.layout.hit(list.offset + @as(usize, @intCast(row)) - header);
    }

    pub fn scrollbar(list: List, win: vaxis.Window) void {
        const total = list.layout.height();
        if (list.visible == 0 or total <= list.visible or win.width == 0) return;
        const size = std.math.clamp(list.visible * list.visible / total, 1, @min(3, list.visible));
        const first = header + (list.visible - size) * list.offset / (total - list.visible);
        for (first..first + size) |row| {
            win.writeCell(win.width - 1, @intCast(row), .{ .char = .{ .grapheme = "▐", .width = 1 }, .style = .{ .dim = true } });
        }
    }
};

pub fn shade(win: vaxis.Window, row: u16, bg: vaxis.Color, reverse: bool) void {
    if (row >= win.height) return;
    const start = (@as(usize, @intCast(win.y_off)) + row) * win.screen.width + @as(usize, @intCast(win.x_off));
    for (win.screen.buf[start..][0..win.width]) |*cell| {
        cell.style.bg = bg;
        if (reverse) cell.style.flags.reverse = true;
        cell.default = false;
    }
}

test "Agents list hit testing skips Recent and wheel scroll does not follow selection" {
    const t = std.testing;
    var list: List = .{ .layout = .{ .active = 2, .count = 10 }, .visible = 9 };
    try t.expectEqual(15, list.layout.height());
    try t.expectEqual(0, list.at(3).?);
    try t.expectEqual(0, list.at(4).?);
    try t.expectEqual(1, list.at(6).?);
    for (7..10) |i| try t.expect(list.at(@intCast(i)) == null);
    try t.expectEqual(2, list.at(10).?);
    list.wheel(false);
    try t.expect(!list.follow);
    try t.expectEqual(1, list.at(3).?);
    list.reorder(.{ .active = 1, .count = 10 }, 2, 4);
    try t.expectEqual(4, list.at(7).?);
}
