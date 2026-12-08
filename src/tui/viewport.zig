const std = @import("std");
const vaxis = @import("vaxis");
const Entry = @import("transcript.zig").Entry;
const Transcript = @import("transcript.zig").Transcript;

pub const Anchor = struct {
    entry: usize = 0,
    row: u16 = 0,

    fn atOrAfter(a: Anchor, b: Anchor) bool {
        return a.entry > b.entry or (a.entry == b.entry and a.row >= b.row);
    }
};

pub const Scrollbar = struct {
    first: u16,
    rows: u16,
    offset: u64,
    max_offset: u64,

    pub fn layout(entries: []Entry, win: vaxis.Window, top: Anchor) ?Scrollbar {
        if (win.height == 0) return null;
        var total: u64 = 0;
        var offset: u64 = top.row;
        for (entries, 0..) |*entry, i| {
            const rows = entry.extent(win);
            total += rows;
            if (i < top.entry) offset += rows;
        }
        total -|= 1; // Match bottom(), which excludes the trailing gap.
        const visible: u64 = win.height;
        if (total <= visible) return null;
        const rows = @min(3, @max(1, visible * visible / total));
        const travel = visible - rows;
        offset = @min(offset, total - visible);
        const first = offset * travel / (total - visible);
        return .{ .first = @intCast(first), .rows = @intCast(rows), .offset = offset, .max_offset = total - visible };
    }
};

/// Follows the bottom until scrolled up; then stays anchored to the top entry,
/// so streamed output does not move what is on screen.
pub const Viewport = struct {
    /// null while following the bottom.
    top: ?Anchor = null,
    /// Rows to scroll at the next layout; negative is up.
    pending: i64 = 0,

    revision: usize = 0,
    new_output: bool = false,
    disclosure: ?struct { entry: usize, control: Entry.Control } = null,
    scrollbar_grab: ?u16 = null,

    pub fn dragScrollbar(v: *Viewport, bar: Scrollbar, win: vaxis.Window, top: Anchor, row: i32) void {
        const grab = v.scrollbar_grab orelse return;
        const travel = win.height -| bar.rows;
        if (travel == 0) return;
        const first: u64 = @intCast(std.math.clamp(row - win.y_off - grab, 0, travel));
        if (first == bar.first and first != 0 and first != travel) return;
        if (first == travel) {
            v.top = null;
            v.pending = 0;
        } else {
            v.top = top;
            const target = (first * bar.max_offset + travel - 1) / travel;
            v.pending = @as(i64, @intCast(target)) - @as(i64, @intCast(bar.offset));
        }
    }

    pub const Sticky = struct { anchor: Anchor, rows: u16 };

    pub fn sticky(v: *Viewport, entries: []Entry, win: vaxis.Window, top: Anchor) ?Sticky {
        const target = v.disclosure orelse return null;
        if (target.entry >= entries.len) {
            v.disclosure = null;
            return null;
        }
        if (target.entry != top.entry) return null;
        const region = entries[target.entry].disclosure(win, target.control) orelse {
            v.disclosure = null;
            return null;
        };
        const heading = region.heading;
        if (heading.count == 0 or heading.count >= win.height or region.end -| heading.first <= win.height or top.row <= heading.first or top.row >= region.end) return null;
        return .{ .anchor = .{ .entry = target.entry, .row = heading.first }, .rows = @min(heading.count, region.end - top.row) };
    }

    pub fn observe(v: *Viewport, revision: usize, was_scrolled: bool) void {
        if (v.top == null or !was_scrolled) v.new_output = false else if (v.revision != revision) v.new_output = true;
        v.revision = revision;
    }

    pub fn removed(v: *Viewport, index: usize) void {
        if (v.disclosure) |*target| {
            if (target.entry > index) target.entry -= 1 else if (target.entry == index) v.disclosure = null;
        }
        if (v.top) |*top| {
            if (top.entry > index) top.entry -= 1 else if (top.entry == index) top.row = 0;
        }
    }

    pub fn bottom(entries: []Entry, win: vaxis.Window) Anchor {
        var i = entries.len;
        var rows: i64 = -1;
        while (i > 0 and rows < win.height) {
            i -= 1;
            rows += @as(i64, entries[i].extent(win));
        }
        return .{ .entry = i, .row = @intCast(@max(rows - win.height, 0)) };
    }

    /// Call after toggling an entry the user is looking at: pins the current
    /// top so its title keeps its screen row, unless it is the latest details
    /// entry while following the bottom.
    pub fn toggled(v: *Viewport, frame: Anchor, follow: bool) void {
        if (v.top == null and !follow) v.top = frame;
    }

    pub fn layout(v: *Viewport, entries: []Entry, win: vaxis.Window) Anchor {
        const end = bottom(entries, win);
        var top = v.top orelse end;
        if (entries.len > 0) top.entry = @min(top.entry, entries.len - 1);
        if (entries.len > 0) top.row = @min(top.row, entries[top.entry].height(win));
        var left = @abs(v.pending);
        while (left > 0 and entries.len > 0) {
            if (v.pending < 0) {
                const step = @min(left, top.row);
                top.row -= @intCast(step);
                left -= step;
                if (left == 0 or top.entry == 0) break;
                top.entry -= 1;
                top.row = entries[top.entry].extent(win);
            } else {
                const step = @min(left, @as(u32, entries[top.entry].extent(win)) - top.row);
                top.row += @intCast(step);
                left -= step;
                if (top.row < entries[top.entry].extent(win)) break;
                if (top.entry + 1 == entries.len) break;
                top.entry += 1;
                top.row = 0;
            }
        }
        v.pending = 0;
        if (top.atOrAfter(end)) {
            v.top = null;
            return end;
        }
        v.top = top;
        return top;
    }
};

const testing = std.testing;

test "viewport anchors survive streaming and appended Run output then resume following" {
    const gpa = testing.allocator;
    var screen: vaxis.Screen = .{};
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 4, .screen = &screen };
    var t: Transcript = .{};
    defer t.deinit(gpa);
    try t.add(gpa, .user, "one");
    try t.add(gpa, .assistant, "two\nthree\nfour");
    var view: Viewport = .{ .pending = -2 };
    const top = view.layout(t.entries.items, win);
    try testing.expect(view.top != null);
    try t.entries.items[1].text.appendSlice(gpa, "\nfive\nsix");
    try testing.expectEqualDeep(top, view.layout(t.entries.items, win));
    try t.add(gpa, .info, "output\nmore output");
    try testing.expectEqualDeep(top, view.layout(t.entries.items, win));
    view.pending = 100;
    _ = view.layout(t.entries.items, win);
    try testing.expect(view.top == null);
    try t.add(gpa, .assistant, "done");
    try testing.expectEqualDeep(Viewport.bottom(t.entries.items, win), view.layout(t.entries.items, win));
}

test "viewport can traverse all 5000 entries and gaps in both directions" {
    const gpa = testing.allocator;
    const entries = try gpa.alloc(Entry, 5000);
    defer gpa.free(entries);
    for (entries) |*e| e.* = .{ .kind = .info };
    var screen: vaxis.Screen = .{};
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 10, .height = 4, .screen = &screen };
    var view: Viewport = .{ .pending = -100_000 };
    try testing.expectEqualDeep(Anchor{}, view.layout(entries, win));
    view.pending = 1;
    try testing.expectEqualDeep(Anchor{ .row = 1 }, view.layout(entries, win));
    view.pending = 1;
    try testing.expectEqualDeep(Anchor{ .entry = 1 }, view.layout(entries, win));
    view.pending = -1;
    try testing.expectEqualDeep(Anchor{ .row = 1 }, view.layout(entries, win));
    view.pending = 100_000;
    try testing.expectEqualDeep(Viewport.bottom(entries, win), view.layout(entries, win));
    try testing.expect(view.top == null);
}

test "scrollbar tracks rendered rows, including gaps, and reaches both ends" {
    var entries: [10]Entry = @splat(.{ .kind = .info });
    var screen: vaxis.Screen = .{};
    var win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 5, .screen = &screen };
    try testing.expectEqualDeep(Scrollbar{ .first = 0, .rows = 1, .offset = 0, .max_offset = 14 }, Scrollbar.layout(&entries, win, .{}).?);
    try testing.expectEqualDeep(Scrollbar{ .first = 2, .rows = 1, .offset = 7, .max_offset = 14 }, Scrollbar.layout(&entries, win, .{ .entry = 3, .row = 1 }).?);
    try testing.expectEqualDeep(Scrollbar{ .first = 4, .rows = 1, .offset = 14, .max_offset = 14 }, Scrollbar.layout(&entries, win, Viewport.bottom(&entries, win)).?);
    win.height = 10;
    try testing.expectEqualDeep(Scrollbar{ .first = 7, .rows = 3, .offset = 9, .max_offset = 9 }, Scrollbar.layout(&entries, win, Viewport.bottom(&entries, win)).?);
    var view: Viewport = .{ .scrollbar_grab = 1 };
    const bottom = Viewport.bottom(&entries, win);
    const bar = Scrollbar.layout(&entries, win, bottom).?;
    view.dragScrollbar(bar, win, bottom, 1);
    try testing.expectEqualDeep(Anchor{}, view.layout(&entries, win));
    const at_top = Scrollbar.layout(&entries, win, .{}).?;
    view.dragScrollbar(at_top, win, .{}, 5);
    const middle = view.layout(&entries, win);
    try testing.expectEqual(@as(u16, 4), Scrollbar.layout(&entries, win, middle).?.first);
    view.dragScrollbar(Scrollbar.layout(&entries, win, middle).?, win, middle, 9);
    try testing.expectEqualDeep(bottom, view.layout(&entries, win));
    try testing.expect(view.top == null);
    win.height = 19;
    try testing.expect(Scrollbar.layout(&entries, win, .{}) == null);
    win.height = 0;
    try testing.expect(Scrollbar.layout(&entries, win, .{}) == null);
}

test "new output is sticky only while browsing history" {
    var v: Viewport = .{ .top = .{} };
    v.observe(1, false);
    try testing.expect(!v.new_output);
    v.observe(1, true);
    try testing.expect(!v.new_output);
    v.observe(2, true);
    try testing.expect(v.new_output);
    v.observe(2, true);
    try testing.expect(v.new_output);
    v.top = null;
    v.observe(3, true);
    try testing.expect(!v.new_output);
}
