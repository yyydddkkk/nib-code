const std = @import("std");
const vaxis = @import("vaxis");
const Progress = @import("../session/events.zig").Progress;

pub const Tree = struct {
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(tree: *Tree, gpa: std.mem.Allocator) void {
        for (tree.rows.items) |row| gpa.free(row.text);
        tree.rows.deinit(gpa);
        tree.* = .{};
    }

    pub fn update(tree: *Tree, gpa: std.mem.Allocator, agents: []const Progress) !void {
        var next: Tree = .{};
        errdefer next.deinit(gpa);
        var count: usize = 0;
        for (agents) |p| if (p.kind != .run) {
            count += 1;
        };
        try next.rows.ensureTotalCapacity(gpa, count);
        for (agents) |p| {
            if (p.kind == .run) continue;
            next.rows.appendAssumeCapacity(try Row.init(gpa, p));
        }
        tree.deinit(gpa);
        tree.* = next;
    }

    pub fn print(tree: *const Tree, win: vaxis.Window, commit: bool) u16 {
        for (tree.rows.items, 0..) |*row, i| {
            row.print(win.child(.{ .y_off = @intCast(i), .height = 1 }), commit);
        }
        return @intCast(tree.rows.items.len);
    }
};

const Row = struct {
    text: []u8,
    prompt_start: usize,
    command_word_len: usize,
    prompt_end: usize,
    status_end: usize,
    tools_end: usize,
    prompt_omitted: bool,
    status_style: vaxis.Style,

    fn init(gpa: std.mem.Allocator, p: Progress) !Row {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        try text.print(gpa, "    {s}{s} ", .{ p.id, if (p.fork) " fork" else "" });
        const prompt_start = text.items.len;
        var end: usize = 0;
        var chars: usize = 0;
        const prompt = if (p.kind == .bash) std.mem.trimStart(u8, p.prompt, &std.ascii.whitespace) else p.prompt;
        const command_word_len = if (p.kind == .bash) std.mem.indexOfAny(u8, prompt, &std.ascii.whitespace) orelse prompt.len else 0;
        var it = vaxis.unicode.graphemeIterator(prompt);
        while (it.next()) |grapheme| {
            const bytes = grapheme.bytes(prompt);
            const count = std.unicode.utf8CountCodepoints(bytes) catch bytes.len;
            if (chars + count > 40) break;
            chars += count;
            end += bytes.len;
        }
        try text.appendSlice(gpa, prompt[0..end]);
        const prompt_end = text.items.len;
        const live = p.state == .queued or p.state == .working;
        const state = if (p.detached) (if (live) "running" else @import("format.zig").state(@tagName(p.state))) else if (p.background and !live and p.state == .done) "waiting" else @import("format.zig").state(@tagName(p.state));
        if (p.kind != .agent) {
            try text.appendSlice(gpa, " · ");
            try appendElapsed(gpa, &text, p.elapsed_ms);
            if (p.superseded_by) |id| {
                try text.print(gpa, " · superseded by {s}", .{id});
            } else try text.print(gpa, " · {s}", .{state});
        } else {
            try text.print(gpa, " · {s} · step {d}", .{ state, p.step });
        }
        if (p.exit_code) |code| try text.print(gpa, " {s} exit {d}", .{ if (code == 0) "✓" else "✗", code });
        if (p.detached) try text.appendSlice(gpa, " · detached");
        const status_end = text.items.len;
        for (p.tools, 0..) |name, i| {
            try text.appendSlice(gpa, if (i == 0) " · " else ", ");
            try text.appendSlice(gpa, name);
        }
        const tools_end = text.items.len;
        for (p.files, 0..) |path, i| {
            try text.appendSlice(gpa, if (i > 0) ", " else if (p.tools.len > 0) " " else " · ");
            try text.appendSlice(gpa, path);
        }
        for (text.items) |*byte| {
            if (byte.* < 0x20 or byte.* == 0x7f) byte.* = ' ';
        }
        return .{
            .text = try text.toOwnedSlice(gpa),
            .prompt_start = prompt_start,
            .command_word_len = command_word_len,
            .prompt_end = prompt_end,
            .status_end = status_end,
            .tools_end = tools_end,
            .prompt_omitted = end < prompt.len,
            .status_style = if (p.state == .failed) .{ .dim = true, .fg = .{ .index = 1 } } else if (p.state == .timed_out or p.state == .canceled) .{ .dim = true, .fg = .{ .index = 3 } } else .{ .dim = true },
        };
    }

    fn print(row: *const Row, win: vaxis.Window, commit: bool) void {
        const prefix = row.text[0..row.prompt_start];
        const status = row.text[row.prompt_end..row.status_end];
        const used = fit(win, row.text[row.status_end..row.tools_end], win.width -| (width(win, prefix) +| width(win, status)), false);
        const fixed = width(win, prefix) +| width(win, status) +| width(win, used.text) +| width(win, used.suffix);
        const prompt = fit(win, row.text[row.prompt_start..row.prompt_end], win.width -| fixed, row.prompt_omitted);
        const files = fit(win, row.text[row.tools_end..], win.width -| (fixed +| width(win, prompt.text) +| width(win, prompt.suffix)), false);
        const dim: vaxis.Style = .{ .dim = true };
        const word_end = @min(row.command_word_len, prompt.text.len);
        _ = win.print(&.{
            .{ .text = prefix, .style = dim },
            .{ .text = prompt.text[0..word_end] },
            .{ .text = prompt.text[word_end..], .style = if (row.command_word_len > 0) .{} else dim },
            .{ .text = prompt.suffix, .style = dim },
            .{ .text = status, .style = row.status_style },
            .{ .text = used.text, .style = dim },
            .{ .text = used.suffix, .style = dim },
            .{ .text = files.text, .style = dim },
            .{ .text = files.suffix, .style = dim },
        }, .{ .wrap = .none, .commit = commit });
    }
};

pub fn appendElapsed(gpa: std.mem.Allocator, out: *std.ArrayList(u8), elapsed_ms: u64) !void {
    var buf: [64]u8 = undefined;
    try out.appendSlice(gpa, @import("format.zig").duration(&buf, elapsed_ms));
}

fn width(win: vaxis.Window, text: []const u8) u16 {
    return vaxis.gwidth.gwidth(text, win.screen.width_method);
}

fn fit(win: vaxis.Window, text: []const u8, columns: u16, omitted: bool) @import("format.zig").Fitted {
    return @import("format.zig").fitWidth(text, columns, win.screen.width_method, omitted);
}

pub const Goals = struct {
    const Line = struct { text: []const u8, target: ?[]const u8 = null };
    arena: std.heap.ArenaAllocator.State = .init,
    owner: []const u8 = "",
    revision: usize = 0,
    lines: []const Line = &.{},
    offset: usize = 0,
    first: u16 = 0,
    visible: u16 = 0,
    press: ?struct { row: i16, col: i16, target: u64 } = null,

    pub fn deinit(tree: *Goals, gpa: std.mem.Allocator) void {
        tree.arena.promote(gpa).deinit();
        tree.* = .{};
    }

    pub fn update(tree: *Goals, gpa: std.mem.Allocator, io: std.Io, manager: *@import("../tools/goal.zig").Manager, owner: []const u8) !void {
        const revision = manager.revision.load(.acquire);
        const same = std.mem.eql(u8, tree.owner, owner);
        if (same and revision == tree.revision) return;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var rows: std.ArrayList(Line) = .empty;
        for (try manager.snapshots(io, a, owner)) |goal| {
            var done: usize = 0;
            for (goal.rows) |row| if (row.state == .verified) {
                done += 1;
            };
            try rows.append(a, .{ .text = try std.fmt.allocPrint(a, "  goal:{s} · {d}/{d} verified{s}", .{ goal.id, done, goal.rows.len, if (done == goal.rows.len) " · reviewing" else "" }) });
            for (goal.rows) |row| {
                var text: std.ArrayList(u8) = .empty;
                try text.print(a, "    {s} · {s}", .{ row.id, @tagName(row.state) });
                if (row.progress) |p| {
                    if (p.step != 0) try text.print(a, " · step {d}", .{p.step});
                    if (p.tool.len != 0) try text.print(a, " · {s}", .{p.tool});
                    if (p.file.len != 0) try text.print(a, " {s}", .{p.file});
                }
                try text.print(a, " · {s}", .{row.worktree});
                for (text.items) |*ch| if (ch.* < 32 or ch.* == 127) {
                    ch.* = ' ';
                };
                try rows.append(a, .{ .text = text.items, .target = try std.fmt.allocPrint(a, "goal:{s}/{s}", .{ goal.id, row.id }) });
            }
        }
        const owned = try a.dupe(u8, owner);
        tree.arena.promote(gpa).deinit();
        if (!same or rows.items.len == 0) tree.offset = 0;
        tree.arena = arena.state;
        tree.owner = owned;
        tree.revision = revision;
        tree.lines = rows.items;
    }

    pub fn draw(tree: *Goals, win: vaxis.Window, first: u16, height: u16) void {
        tree.first = first;
        tree.visible = height;
        tree.offset = @min(tree.offset, tree.lines.len -| height);
        for (tree.lines[tree.offset..][0..height], 0..) |line, i| {
            const fit_line = fit(win, line.text, win.width, false);
            const style: vaxis.Style = .{ .dim = line.target != null };
            _ = win.child(.{ .y_off = @intCast(first + i), .height = 1 }).print(&.{
                .{ .text = fit_line.text, .style = style }, .{ .text = fit_line.suffix, .style = style },
            }, .{ .wrap = .none });
        }
    }

    pub fn mouse(tree: *Goals, m: vaxis.Mouse) ?[]const u8 {
        if (m.type == .drag) tree.press = null;
        if (m.row < tree.first or m.row >= tree.first + tree.visible) {
            if (m.type != .motion) tree.press = null;
            return null;
        }
        const i = tree.offset + @as(usize, @intCast(m.row)) - tree.first;
        if (i >= tree.lines.len) return "";
        const target = tree.lines[i].target orelse "";
        const hash = std.hash.Wyhash.hash(0, target);
        if (m.type == .press) {
            if (m.button == .wheel_up) tree.offset -|= 1;
            if (m.button == .wheel_down) tree.offset += 1;
            tree.press = if (m.button == .left) .{ .row = m.row, .col = m.col, .target = hash } else null;
        } else if (m.type == .release) {
            const press = tree.press orelse return "";
            tree.press = null;
            if (press.row == m.row and press.col == m.col and press.target == hash) return target;
        }
        return "";
    }
};

const testing = std.testing;

fn expectLine(screen: *vaxis.Screen, y: u16, expected: []const u8) !void {
    var x: u16 = 0;
    var it = vaxis.unicode.graphemeIterator(expected);
    while (it.next()) |g| {
        const bytes = g.bytes(expected);
        const cell = screen.readCell(x, y).?;
        try testing.expectEqualStrings(bytes, cell.char.grapheme);
        x += vaxis.gwidth.gwidth(bytes, screen.width_method);
    }
    while (x < screen.width) : (x += 1) try testing.expectEqualStrings(" ", screen.readCell(x, y).?.char.grapheme);
}

test "tree rows fit Unicode prompts and files around state step and tools" {
    const gpa = testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 120, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 4, .screen = &screen };
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{
        .{ .id = "a1", .prompt = "修复登录流程，补充测试", .step = 56, .tools = &.{ "edit", "bash" }, .files = &.{"src/auth.zig"} },
        .{ .id = "a2", .prompt = "check config", .state = .done, .step = 27, .tools = &.{ "grep", "read" } },
        .{ .id = "a3", .prompt = "test", .state = .failed, .step = 38, .files = &.{"docs/config.md"} },
    });
    try testing.expectEqual(@as(u16, 3), tree.print(win, true));
    try expectLine(&screen, 0, "    a1 修复登录流程，补充测试 · running · step 56 · edit, bash src/auth.zig");
    try expectLine(&screen, 1, "    a2 check config · completed · step 27 · grep, read");
    try expectLine(&screen, 2, "    a3 test · failed · step 38 · docs/config.md");
    try expectLine(&screen, 3, "");

    win.clear();
    win.width = 47;
    _ = tree.print(win, true);
    try expectLine(&screen, 0, "    a1 修复登… · running · step 56 · edit, bash");
    win.width = 120;
    win.clear();
    win.width = 74;
    _ = tree.print(win, true);
    try expectLine(&screen, 0, "    a1 修复登录流程，补充测试 · running · step 56 · edit, bash src/auth.z…");
}

test "tree previews sanitize control bytes and cap prompts without wrapping" {
    const gpa = testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 120, .rows = 3, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 3, .screen = &screen };
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{
        .{ .id = "a1", .prompt = "line\nnext\r\t\x1b", .state = .queued, .files = &.{"a\nb"} },
        .{ .id = "a2", .prompt = "12345678901234567890123456789012345678901234567890", .state = .timed_out, .step = 4 },
    });
    _ = tree.print(win, true);
    try expectLine(&screen, 0, "    a1 line next    · queued · step 0 · a b");
    try expectLine(&screen, 1, "    a2 1234567890123456789012345678901234567890… · timed out · step 4");
    try expectLine(&screen, 2, "");
    for (0..121) |columns| {
        win.width = 120;
        win.clear();
        win.width = @intCast(columns);
        try testing.expectEqual(@as(u16, 2), tree.print(win, false));
        try testing.expectEqual(@as(u16, 2), tree.print(win, true));
        try expectLine(&screen, 2, "");
    }
}

test "truncation preserves complete graphemes" {
    var screen: vaxis.Screen = .{ .width_method = .unicode };
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 8, .height = 1, .screen = &screen };
    const text = "á👩‍💻xyz";
    const fitted = fit(win, text, 4, false);
    try testing.expectEqualStrings("á👩‍💻", fitted.text);
    try testing.expectEqualStrings("…", fitted.suffix);
}

test "mixed task ids retain input order and background hides terminal states until delivery" {
    const gpa = testing.allocator;
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{
        .{ .id = "a10", .prompt = "first", .step = 2 },
        .{ .id = "b2", .kind = .bash, .prompt = "echo ready", .background = true, .state = .done, .elapsed_ms = 192_900 },
        .{ .id = "a2", .prompt = "last", .background = true, .state = .failed, .step = 7 },
    });
    try testing.expectEqualStrings("    a10 first · running · step 2", tree.rows.items[0].text);
    try testing.expectEqualStrings("    b2 echo ready · 3m12s · waiting", tree.rows.items[1].text);
    try testing.expectEqualStrings("    a2 last · failed · step 7", tree.rows.items[2].text);
}

test "bash elapsed formatting at the minute boundary" {
    const gpa = testing.allocator;
    const cases = .{
        .{ 0, "<1s" },
        .{ 42_399, "42s" },
        .{ 59_999, "59s" },
        .{ 60_000, "1m0s" },
        .{ 192_999, "3m12s" },
        .{ 3_600_000, "1h0m0s" },
    };
    inline for (cases) |case| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try appendElapsed(gpa, &text, case[0]);
        try testing.expectEqualStrings(case[1], text.items);
    }
}

test "numbered bash rows use normal foreground for the command" {
    const gpa = testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 70, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 70, .height = 4, .screen = &screen };
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{
        .{ .id = "b12", .kind = .bash, .prompt = "git status --short" },
        .{ .id = "b13", .kind = .bash, .prompt = "\n  gh\tpr list" },
        .{ .id = "b14", .kind = .bash, .prompt = "set -eu\nprintf ready" },
        .{ .id = "b15", .kind = .bash, .prompt = "bash -n script.sh" },
    });
    _ = tree.print(win, true);
    const lines = [_][]const u8{
        "    b12 git status --short · <1s · running",
        "    b13 gh pr list · <1s · running",
        "    b14 set -eu printf ready · <1s · running",
        "    b15 bash -n script.sh · <1s · running",
    };
    for (lines, 0..) |line, y| {
        try expectLine(&screen, @intCast(y), line);
        for (0..screen.width) |x| {
            const cell = screen.readCell(@intCast(x), @intCast(y)).?;
            try testing.expectEqual(vaxis.Color.default, cell.style.fg);
            if (x == 8) try testing.expect(!cell.style.dim);
        }
    }
}

test "narrow bash rows preserve id duration and delivery state before command" {
    const gpa = testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 60, .rows = 3, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 35, .height = 3, .screen = &screen };
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{
        .{ .id = "b2", .kind = .bash, .prompt = "abcdefghijklmnopqrstuvwxyz", .background = true, .elapsed_ms = 42_300 },
        .{ .id = "b3", .kind = .bash, .prompt = "abcdefghijklmnopqrstuvwxyz", .background = true, .state = .done, .elapsed_ms = 192_000 },
    });
    _ = tree.print(win, true);
    try expectLine(&screen, 0, "    b2 abcdefghijk… · 42s · running");
    try expectLine(&screen, 1, "    b3 abcdefghi… · 3m12s · waiting");
    try expectLine(&screen, 2, "");
}

test "narrow agent rows reserve state and step before long tool and file names" {
    const gpa = testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 60, .rows = 2, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 31, .height = 2, .screen = &screen };
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{.{ .id = "a2", .prompt = "a long prompt", .step = 12, .tools = &.{ "read", "edit", "write" }, .files = &.{"src/a_very_long_path.zig"} }});
    _ = tree.print(win, true);
    try expectLine(&screen, 0, "    a2  · running · step 12 · …");
    win.clear();
    win.width = 27;
    _ = tree.print(win, true);
    try expectLine(&screen, 0, "    a2  · running · step 12");
    try expectLine(&screen, 1, "");
}

test "detached shows terminal states while ordinary background waits for delivery" {
    const gpa = testing.allocator;
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.update(gpa, &.{
        .{ .id = "b1", .kind = .bash, .prompt = "server", .background = true, .detached = true },
        .{ .id = "b2", .kind = .bash, .prompt = "test", .background = true },
        .{ .id = "b3", .kind = .bash, .prompt = "exit", .background = true, .detached = true, .state = .done },
        .{ .id = "b4", .kind = .bash, .prompt = "stop", .background = true, .detached = true, .state = .canceled },
    });
    try testing.expectEqualStrings("    b1 server · <1s · running · detached", tree.rows.items[0].text);
    try testing.expectEqualStrings("    b2 test · <1s · running", tree.rows.items[1].text);
    try testing.expectEqualStrings("    b3 exit · <1s · completed · detached", tree.rows.items[2].text);
    try testing.expectEqualStrings("    b4 stop · <1s · canceled · detached", tree.rows.items[3].text);
}

test "fork label follows task id" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    try tree.update(testing.allocator, &.{.{ .id = "a3", .fork = true, .prompt = "child" }});
    try testing.expectEqualStrings("    a3 fork child · running · step 0", tree.rows.items[0].text);
}
