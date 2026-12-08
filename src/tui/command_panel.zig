const std = @import("std");
const vaxis = @import("vaxis");

pub const Panel = struct {
    text: std.ArrayList(u8) = .empty,
    failed: bool = false,
    pending_usage: bool = false,
    top: u16 = 0,
    scroll: i32 = 0,

    pub fn clear(p: *Panel) void {
        p.text.clearRetainingCapacity();
        p.failed = false;
        p.pending_usage = false;
        p.top = 0;
        p.scroll = 0;
    }

    pub fn deinit(p: *Panel, a: std.mem.Allocator) void {
        p.text.deinit(a);
    }

    pub fn add(p: *Panel, a: std.mem.Allocator, failed: bool, text: []const u8) !void {
        if (p.text.items.len != 0) try p.text.append(a, '\n');
        try p.text.appendSlice(a, text);
        p.failed = p.failed or failed;
    }

    fn total(p: Panel, win: vaxis.Window) u16 {
        var measure = win;
        measure.height = std.math.maxInt(u16);
        const r = measure.printSegment(.{ .text = p.text.items }, .{ .wrap = .grapheme, .commit = false });
        return @max(1, r.row +| @intFromBool(r.col > 0));
    }

    pub fn rows(p: Panel, win: vaxis.Window, limit: u16) u16 {
        if (p.text.items.len == 0 or win.width == 0) return 0;
        return @min(limit, p.total(win));
    }

    pub fn draw(p: *Panel, win: vaxis.Window) void {
        if (win.height == 0 or win.width == 0) return;
        p.top = @intCast(std.math.clamp(@as(i64, p.top) + p.scroll, 0, p.total(win) -| win.height));
        p.scroll = 0;
        _ = win.child(.{ .y_off = -@as(i17, p.top) }).printSegment(.{ .text = p.text.items, .style = .{ .fg = if (p.failed) .{ .index = 1 } else .default } }, .{ .wrap = .grapheme });
    }
};

test "result scrolling stays below the input and closing releases rows" {
    const t = std.testing;
    var screen = try vaxis.Screen.init(t.allocator, .{ .cols = 60, .rows = 10, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(t.allocator);
    const root: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 60, .height = 10, .screen = &screen };
    var panel: Panel = .{};
    defer panel.deinit(t.allocator);
    try panel.add(t.allocator, false, "one\ntwo\nthree\nfour\nfive");
    try t.expectEqual(@as(u16, 3), panel.rows(root, 3));
    _ = root.child(.{ .y_off = 6, .height = 1 }).printSegment(.{ .text = "input" }, .{});
    const win = root.child(.{ .y_off = 7, .height = 3 });
    panel.draw(win);
    try t.expectEqualStrings("o", screen.readCell(0, 7).?.char.grapheme);
    panel.scroll = 3;
    panel.draw(win);
    try t.expectEqualStrings("t", screen.readCell(0, 7).?.char.grapheme);
    try t.expectEqualStrings("f", screen.readCell(0, 9).?.char.grapheme);
    try t.expectEqualStrings("i", screen.readCell(0, 6).?.char.grapheme);
    panel.clear();
    try t.expectEqual(@as(u16, 0), panel.rows(root, 3));
}
