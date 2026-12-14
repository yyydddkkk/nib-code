const std = @import("std");
const vaxis = @import("vaxis");
const Session = @import("../session.zig").Session;
const Progress = @import("../session/events.zig").Progress;
const plan = @import("../tools/goal/plan.zig");
const Viewer = @import("agent_view.zig").Viewer;
const fmt = @import("format.zig");
const Allocator = std.mem.Allocator;
const dim: vaxis.Style = .{ .dim = true };
const blue: vaxis.Style = .{ .fg = .{ .index = 4 } };

const states = [_][]const u8{ "failed", "blocked", "timed out", "interrupted", "running", "queued", "canceled", "completed", "history" };
const Span = struct { start: usize = 0, end: usize, style: vaxis.Style };

fn stateStyle(state: []const u8) vaxis.Style {
    if (std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "reviewing")) return .{ .fg = .{ .index = 6 } };
    if (std.mem.eql(u8, state, "completed")) return .{ .fg = .{ .index = 2 } };
    if (std.mem.eql(u8, state, "failed")) return .{ .fg = .{ .index = 1 } };
    if (std.mem.eql(u8, state, "queued")) return .{ .fg = .{ .index = 5 } };
    if (std.mem.eql(u8, state, "history") or std.mem.eql(u8, state, "canceled")) return dim;
    return .{ .fg = .{ .index = 3 } };
}

fn line(win: vaxis.Window, y: u16, text: []const u8, style: vaxis.Style) void {
    styledLine(win, y, text, style, &.{});
}

fn styledLine(win: vaxis.Window, y: u16, text: []const u8, style: vaxis.Style, spans: []const Span) void {
    if (y >= win.height or win.width == 0) return;
    const fit = fmt.fitWidth(text, win.width, win.screen.width_method, false);
    var segments: [2 * states.len + 2]vaxis.Segment = undefined;
    var n: usize = 0;
    var pos: usize = 0;
    for (spans) |span| {
        if (span.start >= fit.text.len) break;
        if (span.start > pos) {
            segments[n] = .{ .text = fit.text[pos..span.start], .style = style };
            n += 1;
        }
        pos = @min(span.end, fit.text.len);
        segments[n] = .{ .text = fit.text[span.start..pos], .style = span.style };
        n += 1;
    }
    segments[n] = .{ .text = fit.text[pos..], .style = style };
    segments[n + 1] = .{ .text = fit.suffix, .style = style };
    _ = win.child(.{ .y_off = y, .height = 1 }).print(segments[0 .. n + 2], .{ .wrap = .none });
}

fn bar(win: vaxis.Window, y: u16, label: []const u8, style: vaxis.Style, spans: []const Span, hint: []const u8, hint_spans: []const Span) void {
    const right = win.width -| (vaxis.gwidth.gwidth(hint, win.screen.width_method) +| 1);
    if (right > 2) styledLine(win.child(.{ .x_off = 1, .width = right - 2 }), y, label, style, spans);
    styledLine(win.child(.{ .x_off = right }), y, hint, dim, hint_spans);
}

fn listWidth(width: u16, full: bool) u16 {
    if (full) return 0;
    if (width < 90) return width;
    return @min(44, width / 3);
}

const Goal = struct {
    verified: usize,
    total: usize,
    state: plan.State,

    fn init(tasks: anytype, state: plan.State) Goal {
        var verified: usize = 0;
        for (tasks) |task| if (task.state == .verified) {
            verified += 1;
        };
        return .{ .verified = verified, .total = tasks.len, .state = state };
    }

    fn draw(goal: Goal, pane: vaxis.Window, target: []const u8, buf: []u8) void {
        const slash = std.mem.indexOfScalar(u8, target, '/') orelse return;
        const state = if (goal.state == .running and goal.verified == goal.total) "reviewing" else @tagName(goal.state);
        const text = std.fmt.bufPrint(buf, "Goal {s} · {d}/{d} verified · {s}", .{ target[5..slash], goal.verified, goal.total, state }) catch return;
        styledLine(pane, 1, text, dim, &.{.{ .start = text.len - state.len, .end = text.len, .style = stateStyle(state) }});
    }
};

const Task = struct {
    goal: ?Goal,
    order: usize,
    target: []const u8,
    title: []const u8,
    detail: []const u8,
    state: []const u8,
    started: std.Io.Clock.Timestamp,
    elapsed: ?u64 = null,
    invocation: usize = 0,
    clock: [64]u8 = undefined,
    status_buf: [160]u8 = undefined,

    fn priority(t: *const Task) u8 {
        if (std.mem.eql(u8, t.state, "running")) return 0;
        if (std.mem.eql(u8, t.state, "queued")) return 1;
        return 2;
    }

    fn before(_: void, a: Task, b: Task) bool {
        if (a.priority() != b.priority()) return a.priority() < b.priority();
        return a.order < b.order;
    }

    fn active(t: Task) bool {
        return t.priority() < 2;
    }

    fn stateSpan(t: *const Task) Span {
        return .{ .end = t.state.len, .style = stateStyle(t.state) };
    }

    fn status(t: *Task, io: std.Io) []const u8 {
        if (t.elapsed == 0) return t.state;
        const ms = t.elapsed orelse @as(u64, @intCast(@max(0, t.started.untilNow(io).raw.toMilliseconds())));
        return std.fmt.bufPrint(&t.status_buf, "{s} · {s}", .{ t.state, fmt.duration(&t.clock, ms) }) catch t.state;
    }

    fn deinit(t: Task, gpa: Allocator) void {
        gpa.free(t.target);
        gpa.free(t.title);
        gpa.free(t.detail);
    }
};

fn clean(text: []u8) []const u8 {
    for (text) |*c| if (c.* < 32 or c.* == 127) {
        c.* = ' ';
    };
    return text;
}

pub const Page = struct {
    owner: [32]u8 = @splat(0),
    revision: ?usize = null,
    finished_revision: ?usize = null,
    reorder: bool = false,
    live_len: usize = 0,
    tasks: std.ArrayList(Task) = .empty,
    goal_label: [128]u8 = undefined,
    summary: [256]u8 = undefined,
    summary_len: usize = 0,
    spans: [states.len]Span = undefined,
    span_count: usize = 0,
    running: bool = false,
    row: ?u16 = null,
    open: bool = false,
    full: bool = false,
    direct: bool = false,
    selected: usize = 0,
    first: usize = 0,
    list_width: u16 = 0,
    showing_viewer: bool = false,
    visible: u16 = 0,
    pressed: ?vaxis.Mouse = null,
    viewer: ?Viewer = null,
    selection: @import("selection.zig").Selection = .{},
    main_update: []const u8 = "Main  Shift+→",

    pub fn deinit(p: *Page, io: std.Io, gpa: Allocator) void {
        p.dropViewer(io, gpa);
        for (p.tasks.items) |task| task.deinit(gpa);
        p.tasks.deinit(gpa);
        p.* = .{};
    }

    fn dropViewer(p: *Page, io: std.Io, gpa: Allocator) void {
        if (p.viewer) |*v| v.deinit(io, gpa);
        p.viewer = null;
        p.selection.clear();
    }

    fn select(p: *Page, io: std.Io, gpa: Allocator, index: usize) void {
        if (index >= p.tasks.items.len or p.selected == index) return;
        p.dropViewer(io, gpa);
        p.selected = index;
    }

    fn put(p: *Page, s: *Session, target: []const u8, title: []const u8, detail: []const u8, state: []const u8, invocation: usize, goal: ?Goal) !void {
        const gpa = s.gpa;
        var next: Task = .{
            .goal = goal,
            .order = p.tasks.items.len,
            .target = try gpa.dupe(u8, target),
            .title = "",
            .detail = "",
            .state = state,
            .started = .now(s.io, .awake),
            .invocation = invocation,
        };
        errdefer next.deinit(gpa);
        next.title = clean(try gpa.dupe(u8, title));
        next.detail = clean(try gpa.dupe(u8, detail));
        if (!next.active()) next.elapsed = 0;
        for (p.tasks.items) |*old| {
            if (!std.mem.eql(u8, old.target, target)) continue;
            if (invocation < old.invocation) {
                next.deinit(gpa);
                return;
            }
            if (old.invocation == invocation and (!next.active() or old.active())) {
                next.started = old.started;
                if (!next.active()) next.elapsed = old.elapsed orelse @intCast(@max(1, old.started.untilNow(s.io).raw.toMilliseconds()));
            }
            next.order = old.order;
            if (old.priority() != next.priority()) p.reorder = true;
            old.deinit(gpa);
            old.* = next;
            return;
        }
        try p.tasks.append(gpa, next);
        p.reorder = true;
    }

    fn bind(p: *Page, s: *Session) !void {
        if (std.mem.eql(u8, &p.owner, s.id)) return;
        p.deinit(s.io, s.gpa);
        p.owner = s.id[0..32].*;
        for (s.log.agent_sessions) |entry| {
            try p.put(s, entry.id, entry.id, if (entry.worktree) |wt| wt.root else "", "history", 0, null);
        }
    }

    pub fn progress(p: *Page, s: *Session, event: Progress) !void {
        if (event.kind != .agent) return;
        try p.bind(s);
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const prompt = fmt.fit(event.prompt, 100);
        const title = try std.fmt.allocPrint(a, "{s}  {s}{s}", .{ event.id, prompt.text, prompt.suffix });
        var detail: std.ArrayList(u8) = .empty;
        try detail.print(a, "step {d}", .{event.step});
        if (event.tools.len != 0) try detail.print(a, " · {s}", .{event.tools[0]});
        if (event.files.len != 0) try detail.print(a, " {s}", .{event.files[0]});
        if (s.tools.agent_sessions.worktree(s.io, event.id)) |wt| {
            const prefix = "ref: refs/heads/";
            try detail.print(a, " · {s}", .{if (std.mem.startsWith(u8, wt.head, prefix)) wt.head[prefix.len..] else wt.head});
        }
        try p.put(s, event.id, title, detail.items, fmt.state(@tagName(event.state)), event.invocation, null);
        p.count();
    }

    fn savedGoals(p: *Page, s: *Session, a: Allocator) !void {
        const path = try std.fs.path.join(a, &.{ s.options.home, "goals", s.id });
        var dir = std.Io.Dir.cwd().openDir(s.io, path, .{ .iterate = true }) catch return;
        defer dir.close(s.io);
        var it = dir.iterate();
        while (try it.next(s.io)) |entry| {
            var scratch = std.heap.ArenaAllocator.init(s.gpa);
            defer scratch.deinit();
            if (entry.kind != .directory or !plan.validId(entry.name)) continue;
            const folder = try std.fs.path.join(a, &.{ path, entry.name });
            const r = plan.Record.load(s.io, scratch.allocator(), folder) catch continue;
            if (!std.mem.eql(u8, r.owner, s.id) or !std.mem.eql(u8, r.plan.id, entry.name)) continue;
            const owner = Goal.init(r.results, if (r.state == .running) .interrupted else r.state);
            for (r.plan.tasks, r.results) |task, result| {
                const id = try std.fmt.allocPrint(a, "goal:{s}/{s}", .{ r.plan.id, task.id });
                const state = switch (result.state) {
                    .verified => "completed",
                    .running, .pending => if (r.state == .running) "interrupted" else @tagName(r.state),
                    else => @tagName(result.state),
                };
                try p.put(s, id, id, task.worktree.branch orelse result.root orelse task.worktree.use orelse "", state, 0, owner);
            }
        }
    }

    pub fn update(p: *Page, s: *Session) !void {
        try p.bind(s);
        const manager = s.tools.goals orelse {
            p.count();
            return;
        };
        const revision = manager.revision.load(.acquire);
        const finished = manager.finished_revision.load(.acquire);
        if (p.revision == revision and p.finished_revision == finished) return;
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // The terminal notification can be dropped when the UI queue is full.
        if (p.finished_revision != finished) try p.savedGoals(s, a);
        p.finished_revision = finished;
        for (try manager.snapshots(s.io, a, s.id)) |goal| {
            const owner = Goal.init(goal.rows, goal.state);
            for (goal.rows) |row| {
                const id = try std.fmt.allocPrint(a, "goal:{s}/{s}", .{ goal.id, row.id });
                var detail: std.ArrayList(u8) = .empty;
                if (row.progress) |activity| {
                    try detail.print(a, "step {d} · ", .{activity.step});
                    if (activity.tool.len > 0) try detail.print(a, "{s} {s} · ", .{ activity.tool, activity.file });
                }
                try detail.appendSlice(a, row.worktree);
                const state = switch (row.state) {
                    .verified => "completed",
                    .pending => "queued",
                    else => @tagName(row.state),
                };
                try p.put(s, id, id, detail.items, state, 0, owner);
            }
        }
        p.revision = revision;
        p.count();
    }

    fn count(p: *Page) void {
        if (p.reorder) {
            const selected = p.tasks.items[p.selected].order;
            std.mem.sort(Task, p.tasks.items, {}, Task.before);
            for (p.tasks.items, 0..) |task, i| {
                if (task.order == selected) p.selected = i;
            }
            p.pressed = null;
            p.reorder = false;
        }
        var buf: std.Io.Writer = .fixed(&p.summary);
        buf.writeAll("Agents") catch unreachable;
        p.running = false;
        p.span_count = 0;
        for (p.tasks.items) |task| {
            p.running = p.running or task.active();
        }
        for (states) |state| {
            var n: usize = 0;
            for (p.tasks.items) |task| if (std.mem.eql(u8, task.state, state)) {
                n += 1;
            };
            if (n == 0) continue;
            buf.writeAll(" · ") catch break;
            const start = buf.end;
            buf.print("{d} {s}", .{ n, state }) catch break;
            p.spans[p.span_count] = .{ .start = start, .end = buf.end, .style = stateStyle(state) };
            p.span_count += 1;
        }
        p.summary_len = buf.end;
        p.live_len = buf.end;
    }

    pub fn refreshBar(p: *Page, io: std.Io) void {
        if (!p.running) return;
        const task = &p.tasks.items[0];
        const ms: u64 = @intCast(@max(0, task.started.untilNow(io).raw.toMilliseconds()));
        var clock: [64]u8 = undefined;
        const suffix = std.fmt.bufPrint(p.summary[p.summary_len..], " · {s} {s}", .{ task.target, fmt.duration(&clock, ms) }) catch return;
        p.live_len = p.summary_len + suffix.len;
    }

    pub fn drawBar(p: *Page, win: vaxis.Window, y: u16, height: u16) void {
        p.row = if (height > 0) y else null;
        if (height > 0) bar(win, y, p.summary[0..p.live_len], dim, p.spans[0..p.span_count], "Shift+←", &.{});
    }

    pub fn needsTicks(p: *const Page) bool {
        return p.open and (p.running or p.showing_viewer and p.viewer != null and p.viewer.?.dirty);
    }

    pub fn inspect(p: *Page, s: *Session, name: []const u8) !void {
        try p.update(s);
        var v = try Viewer.open(s, s.gpa, name);
        errdefer v.deinit(s.io, s.gpa);
        for (p.tasks.items, 0..) |task, i| {
            if (std.mem.eql(u8, name, task.target)) {
                p.selected = i;
                break;
            }
        } else {
            try p.put(s, name, name, "", "history", 0, null);
            p.selected = p.tasks.items.len - 1;
            p.count();
        }
        p.dropViewer(s.io, s.gpa);
        p.viewer = v;
        p.full = true;
        p.direct = true;
    }

    pub fn show(p: *Page, io: std.Io, gpa: Allocator) void {
        if (!p.direct and p.running and p.tasks.items[p.selected].priority() != p.tasks.items[0].priority()) p.select(io, gpa, 0);
        p.open = true;
        p.main_update = "Main  Shift+→";
        p.pressed = null;
        p.selection.clear();
        if (p.viewer) |*v| v.dirty = true;
    }

    fn close(p: *Page) void {
        p.open = false;
        p.full = false;
        p.direct = false;
        p.selection.clear();
    }

    pub fn key(p: *Page, s: *Session, k: vaxis.Key, height: u16) void {
        if (k.matches(vaxis.Key.right, .{ .shift = true }) or k.matches('q', .{}) or k.matches('c', .{ .ctrl = true })) {
            p.close();
        } else if (k.matches(vaxis.Key.escape, .{})) {
            if (p.full and !p.direct) p.full = false else p.close();
        } else if (k.matches(vaxis.Key.enter, .{})) {
            if (p.tasks.items.len > 0) p.full = true;
        } else if (!p.full and k.matches(vaxis.Key.up, .{})) {
            p.select(s.io, s.gpa, p.selected -| 1);
        } else if (!p.full and k.matches(vaxis.Key.down, .{})) {
            p.select(s.io, s.gpa, p.selected + 1);
        } else if (p.viewer) |*v| v.key(k, height);
    }

    pub fn mouse(p: *Page, app: anytype, m: vaxis.Mouse) !void {
        const win = app.vx.window();
        if (m.row < 0 or m.col < 0) return;
        if (!p.selection.active and (m.row == 0 or m.col < p.list_width or m.row == 1 and !p.full)) {
            if (m.type == .press) {
                p.pressed = if (m.button == .left) m else null;
                if (m.button == .wheel_up) p.select(app.io, app.gpa, p.selected -| 1);
                if (m.button == .wheel_down) p.select(app.io, app.gpa, p.selected + 1);
            }
            if (m.type != .release) return;
            const down = p.pressed orelse return;
            p.pressed = null;
            if (down.col != m.col or down.row != m.row) return;
            if (m.row == 0) {
                p.close();
                return;
            }
            if (m.col >= p.list_width) {
                if (p.tasks.items.len != 0) p.full = true;
                return;
            }
            const i = @as(usize, @intCast(m.row - 1)) / 3;
            if (i < p.visible and p.first + i < p.tasks.items.len) {
                p.select(app.io, app.gpa, p.first + i);
                if (p.list_width == win.width) p.full = true;
            }
            return;
        }
        p.pressed = null;
        const v = if (p.viewer) |*v| v else return;
        if (m.button == .wheel_up or m.button == .wheel_down) {
            v.mouse(m);
            return;
        }
        if (p.selection.mouseInHistory(m, win.screen, v.frame, v.transcript.entries.items)) {
            const text = try p.selection.textInHistory(app.gpa, win.screen, v.frame, v.transcript.entries.items);
            defer app.gpa.free(text);
            p.selection.clear();
            try @import("selection.zig").copy(app.vx, app.w, app.gpa, app.io, app.environ, text);
            return;
        }
        v.mouse(m);
    }

    pub fn draw(p: *Page, s: *Session, win: vaxis.Window, status: @import("status.zig").Status) void {
        win.clear();
        win.hideCursor();
        if (win.height == 0 or win.width == 0) return;
        bar(win, 0, p.summary[0..p.summary_len], blue, p.spans[0..p.span_count], p.main_update, &.{});
        if (p.tasks.items.len == 0) {
            line(win, 2, " No agents in this Session", dim);
            return;
        }
        p.list_width = listWidth(win.width, p.full);
        p.visible = @max(1, (win.height - 1) / 3);
        if (p.selected < p.first) p.first = p.selected;
        if (p.selected >= p.first + p.visible) p.first = p.selected + 1 - p.visible;
        p.first = @min(p.first, p.tasks.items.len -| p.visible);
        if (p.list_width > 2) {
            const split = p.list_width < win.width;
            if (split) {
                const divider = win.child(.{ .x_off = p.list_width - 1, .width = 1 });
                for (1..win.height) |row| line(divider, @intCast(row), "│", dim);
            }
            const col = win.child(.{ .x_off = 2, .width = p.list_width - @as(u16, if (split) 4 else 2) });
            for (p.tasks.items[p.first..], 0..) |*task, i| {
                if (i >= p.visible) break;
                const y: u16 = @intCast(1 + i * 3);
                const selected = p.first + i == p.selected;
                if (selected) line(win, y, "▎", blue);
                line(col, y, task.title, if (selected) blue else .{});
                styledLine(col, y + 1, task.status(s.io), dim, &.{task.stateSpan()});
                line(col, y + 2, task.detail, dim);
            }
        }
        p.showing_viewer = p.list_width < win.width and win.height > 2;
        if (!p.showing_viewer) return;
        const task = &p.tasks.items[p.selected];
        const pane = win.child(.{ .x_off = p.list_width + @as(u16, @intFromBool(!p.full)), .y_off = 1, .height = win.height -| 2 });
        if (p.viewer == null and !std.mem.eql(u8, task.state, "queued")) p.viewer = Viewer.open(s, s.gpa, task.target) catch null;
        if (p.viewer) |*v| {
            if (task.active()) v.dirty = true;
            v.refresh(s, s.gpa) catch {
                v.failed = true;
                v.dirty = false;
            };
            v.draw(pane, status, if (task.goal != null) 2 else 1);
        } else line(pane, 0, if (task.active()) "Waiting for child Session" else "Agent history unavailable", dim);
        if (task.goal) |goal| goal.draw(pane, task.target, &p.goal_label);
        const footer = win.child(.{ .x_off = p.list_width, .y_off = win.height - 1, .height = 1 });
        const streaming = p.viewer != null and p.viewer.?.streaming;
        const hint = if (streaming) "Generating response" else task.status(s.io);
        const span: Span = if (streaming) .{ .end = hint.len, .style = stateStyle("running") } else task.stateSpan();
        bar(footer, 0, task.detail, dim, &.{}, hint, &.{span});
        if (p.viewer) |*v| {
            p.selection.updateHistory(v.frame, v.transcript.entries.items);
            p.selection.highlightHistory(win.screen, v.frame, v.transcript.entries.items);
        }
    }
};

test "Agents bar reserves the right edge for Shift+Left at every width" {
    const t = std.testing;
    try t.expectEqual(60, listWidth(60, false));
    try t.expectEqual(0, listWidth(60, true));
    try t.expectEqual(40, listWidth(120, false));
    try t.expectEqual(44, listWidth(160, false));
    var page: Page = .{};
    var s: Session = undefined;
    s.io = t.io;
    s.gpa = t.allocator;
    defer page.deinit(t.io, t.allocator);
    try page.put(&s, "a1", "first", "", "running", 1, null);
    try page.put(&s, "a2", "second", "", "completed", 2, null);
    try page.put(&s, "a2", "resumed", "", "running", 3, null);
    try page.put(&s, "a2", "stale", "", "completed", 2, null);
    try page.put(&s, "goal:batch/one", "third", "", "failed", 0, null);
    try page.put(&s, "a3", "last", "", "completed", 4, null);
    page.count();
    try t.expectEqualStrings("Agents · 1 failed · 2 running · 1 completed", page.summary[0..page.summary_len]);
    for ([_]u16{ 16, 60, 120, 160 }) |cols| {
        var screen = try vaxis.Screen.init(t.allocator, .{ .cols = cols, .rows = 3, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(t.allocator);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = cols, .height = 3, .screen = &screen };
        page.drawBar(win, 1, 1);
        if (cols >= 60) {
            try t.expectEqual(vaxis.Color{ .index = 1 }, screen.readCell(10, 1).?.style.fg);
            try t.expectEqual(vaxis.Color{ .index = 6 }, screen.readCell(23, 1).?.style.fg);
            try t.expectEqual(vaxis.Color{ .index = 2 }, screen.readCell(35, 1).?.style.fg);
            try t.expectEqual(vaxis.Color.default, screen.readCell(8, 1).?.style.fg);
        }
        try t.expectEqualStrings("←", screen.readCell(cols - 2, 1).?.char.grapheme);
        try t.expectEqualStrings(" ", screen.readCell(0, 2).?.char.grapheme);
        try t.expectEqualStrings(" ", screen.readCell(0, 0).?.char.grapheme);
    }
}
