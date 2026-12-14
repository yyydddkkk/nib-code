const std = @import("std");
const vaxis = @import("vaxis");
const Session = @import("../session.zig").Session;
const Progress = @import("../session/events.zig").Progress;
const sidebar = @import("agents/sidebar.zig");
const git = @import("title.zig");
const Times = @import("../session/events.zig").AgentTimes;
const plan = @import("../tools/goal/plan.zig");
const Viewer = @import("agent_view.zig").Viewer;
const fmt = @import("format.zig");
const Allocator = std.mem.Allocator;
const dim: vaxis.Style = .{ .dim = true };
const bold: vaxis.Style = .{ .bold = true };
const blue: vaxis.Style = .{ .fg = .{ .index = 4 } };

const states = [_][]const u8{ "running", "queued", "failed", "blocked", "timed out", "interrupted", "canceled", "completed", "history" };
const Span = struct { start: usize = 0, end: usize, style: vaxis.Style };

fn stateStyle(state: []const u8) vaxis.Style {
    if (std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "reviewing")) return .{ .fg = .{ .index = 6 } };
    if (std.mem.eql(u8, state, "completed")) return .{ .fg = .{ .index = 2 } };
    if (std.mem.eql(u8, state, "failed")) return .{ .fg = .{ .index = 1 } };
    if (std.mem.eql(u8, state, "queued")) return dim;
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

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    return trimmed[0 .. std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len];
}

fn branchName(head: []const u8) []const u8 {
    return switch (git.parseHead(head)) {
        .branch, .detached => |name| name,
        .unknown => "",
    };
}

fn millis(start: i64, end: i64) u64 {
    return @intCast(@divFloor(@max(0, end -| start), std.time.ns_per_ms));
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

    fn draw(goal: Goal, pane: vaxis.Window, y: u16, target: []const u8, buf: []u8) void {
        const slash = std.mem.indexOfScalar(u8, target, '/') orelse return;
        const state = if (goal.state == .running and goal.verified == goal.total) "reviewing" else @tagName(goal.state);
        const text = std.fmt.bufPrint(buf, "Goal {s} · {d}/{d} verified · {s}", .{ target[5..slash], goal.verified, goal.total, state }) catch return;
        styledLine(pane, y, text, dim, &.{.{ .start = text.len - state.len, .end = text.len, .style = stateStyle(state) }});
    }
};

const Task = struct {
    goal: ?Goal,
    order: usize,
    target: []const u8,
    title: []const u8,
    branch: []const u8,
    state: []const u8,
    times: Times,
    invocation: usize = 0,
    clock: [64]u8 = undefined,

    fn marker(t: *const Task) []const u8 {
        if (std.mem.eql(u8, t.state, "running")) return "●";
        if (std.mem.eql(u8, t.state, "queued")) return "○";
        if (std.mem.eql(u8, t.state, "completed")) return "✓";
        if (std.mem.eql(u8, t.state, "failed")) return "✗";
        if (std.mem.eql(u8, t.state, "history") or std.mem.eql(u8, t.state, "canceled")) return "−";
        return "!";
    }

    fn timestamp(t: *const Task) i64 {
        return (if (t.active()) t.times.started_ns else t.times.ended_ns) orelse 0;
    }

    fn timeText(t: *Task, now: i64) []const u8 {
        const start = t.times.started_ns orelse return "";
        const end = if (t.active()) now else t.times.ended_ns orelse return "";
        return fmt.duration(&t.clock, millis(start, end));
    }

    fn priority(t: *const Task) u8 {
        if (std.mem.eql(u8, t.state, "running")) return 0;
        if (std.mem.eql(u8, t.state, "queued")) return 1;
        return 2;
    }

    fn before(_: void, a: Task, b: Task) bool {
        if (a.priority() != b.priority()) return a.priority() < b.priority();
        if (a.timestamp() != b.timestamp()) return a.timestamp() > b.timestamp();
        return a.order > b.order;
    }

    fn active(t: *const Task) bool {
        return t.priority() < 2;
    }

    fn deinit(t: Task, gpa: Allocator) void {
        gpa.free(t.target);
        gpa.free(t.title);
        gpa.free(t.branch);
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
    activity: [256]u8 = undefined,
    main_branch: ?[]u8 = null,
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
    list: sidebar.List = .{},
    showing_viewer: bool = false,
    has_selection: bool = false,
    return_col: u16 = 0,
    pressed: ?vaxis.Mouse = null,
    viewer: ?Viewer = null,
    selection: @import("selection.zig").Selection = .{},
    main_update: enum { none, reply, failed } = .none,

    pub fn deinit(p: *Page, io: std.Io, gpa: Allocator) void {
        p.dropViewer(io, gpa);
        for (p.tasks.items) |task| task.deinit(gpa);
        p.tasks.deinit(gpa);
        if (p.main_branch) |name| gpa.free(name);
        p.* = .{};
    }

    fn dropViewer(p: *Page, io: std.Io, gpa: Allocator) void {
        if (p.viewer) |*v| v.deinit(io, gpa);
        p.viewer = null;
        p.selection.clear();
    }

    fn select(p: *Page, io: std.Io, gpa: Allocator, index: usize) void {
        if (index >= p.tasks.items.len) return;
        p.has_selection = true;
        p.list.follow = true;
        if (p.selected == index) return;
        p.dropViewer(io, gpa);
        p.selected = index;
    }

    fn put(p: *Page, s: *Session, target: []const u8, title: []const u8, branch: []const u8, state: []const u8, invocation: usize, goal: ?Goal, times: Times) !void {
        const gpa = s.gpa;
        var next: Task = .{
            .goal = goal,
            .order = p.tasks.items.len,
            .target = try gpa.dupe(u8, target),
            .title = "",
            .branch = "",
            .state = state,
            .times = times,
            .invocation = invocation,
        };
        errdefer next.deinit(gpa);
        const name = firstLine(title);
        const fit = fmt.fit(if (name.len > 0) name else target, 160);
        next.title = clean(try std.mem.concat(gpa, u8, &.{ fit.text, fit.suffix }));
        next.branch = clean(try gpa.dupe(u8, branch));
        for (p.tasks.items) |*old| {
            if (!std.mem.eql(u8, old.target, target)) continue;
            if (invocation < old.invocation) {
                next.deinit(gpa);
                return;
            }
            if (old.invocation == invocation and old.priority() == next.priority()) {
                if (next.times.started_ns == null) next.times.started_ns = old.times.started_ns;
                if (next.times.ended_ns == null) next.times.ended_ns = old.times.ended_ns;
            }
            next.order = old.order;
            if (old.priority() != next.priority() or old.timestamp() != next.timestamp()) p.reorder = true;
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
            try p.put(s, entry.id, entry.title orelse entry.id, if (entry.worktree) |wt| branchName(wt.head) else "", "history", 0, null, .{});
        }
    }

    pub fn progress(p: *Page, s: *Session, event: Progress) !void {
        if (event.kind != .agent) return;
        try p.bind(s);
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const branch = if (s.tools.agent_sessions.worktree(s.io, event.id)) |wt| branchName(wt.head) else shared: {
            if (p.main_branch == null or event.state == .queued) {
                const cwd = try std.process.currentPathAlloc(s.io, a);
                const root = try @import("../session/instructions.zig").projectRoot(s.io, a, cwd);
                const current = git.readBranch(s.io, s.gpa, root) orelse try s.gpa.dupe(u8, "");
                if (p.main_branch) |old| s.gpa.free(old);
                p.main_branch = current;
            }
            break :shared p.main_branch.?;
        };
        const times = event.agent_times orelse if (event.state == .queued) Times{ .started_ns = Times.now(s.io) } else Times{};
        try p.put(s, event.id, event.prompt, branch, fmt.state(@tagName(event.state)), event.invocation, null, times);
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
            for (r.plan.tasks, r.results, 0..) |task, result, i| {
                const id = try std.fmt.allocPrint(a, "goal:{s}/{s}", .{ r.plan.id, task.id });
                const state = switch (result.state) {
                    .verified => "completed",
                    .running, .pending => if (r.state == .running) "interrupted" else @tagName(r.state),
                    else => @tagName(result.state),
                };
                const branch = task.worktree.branch orelse if (result.root orelse task.worktree.use) |root| git.readBranch(s.io, a, root) orelse "" else "";
                try p.put(s, id, task.id, branch, state, 0, owner, if (r.task_times) |times| times[i] else .{});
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
                const branch = row.branch orelse if (row.checkout) |root| git.readBranch(s.io, a, root) orelse "" else "";
                const state = switch (row.state) {
                    .verified => "completed",
                    .pending => "queued",
                    else => @tagName(row.state),
                };
                try p.put(s, id, row.id, branch, state, 0, owner, if (row.state == .pending) .{} else row.times);
            }
        }
        p.revision = revision;
        p.count();
    }

    fn count(p: *Page) void {
        if (p.reorder) {
            const old_index = p.selected;
            const selected = p.tasks.items[old_index].order;
            std.mem.sort(Task, p.tasks.items, {}, Task.before);
            for (p.tasks.items, 0..) |task, i| {
                if (task.order == selected) p.selected = i;
            }
            var active: usize = 0;
            for (p.tasks.items) |*task| {
                if (!task.active()) break;
                active += 1;
            }
            p.list.reorder(.{ .active = active, .count = p.tasks.items.len }, old_index, p.selected);
            p.pressed = null;
            p.reorder = false;
        }
        var buf: std.Io.Writer = .fixed(&p.summary);
        buf.writeAll("Agents") catch unreachable;
        p.running = p.list.layout.active != 0;
        p.span_count = 0;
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
    }

    pub fn drawBar(p: *Page, win: vaxis.Window, y: u16, height: u16) void {
        p.row = if (height > 0) y else null;
        if (height > 0) bar(win, y, p.summary[0..p.summary_len], dim, p.spans[0..p.span_count], "Shift+←", &.{});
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
            try p.put(s, name, name, "", "history", 0, null, .{});
            p.selected = p.tasks.items.len - 1;
            p.count();
        }
        p.dropViewer(s.io, s.gpa);
        p.viewer = v;
        p.has_selection = true;
        p.list.follow = true;
        p.full = true;
        p.direct = true;
    }

    pub fn show(p: *Page) void {
        p.open = true;
        p.main_update = .none;
        p.list.hover = null;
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
        const left = m.col < p.list.width;
        const back = m.row == 0 and m.col >= p.return_col;
        const index = if (left) p.list.at(m.row) else null;
        p.list.hover = if (m.type == .motion or m.type == .press) index else null;
        if (!p.selection.active and (left or m.row == 0)) {
            if (m.type == .press) {
                p.pressed = if (m.button == .left) m else null;
                if (left and (m.button == .wheel_up or m.button == .wheel_down)) {
                    p.list.wheel(m.button == .wheel_up);
                    p.list.hover = p.list.at(m.row);
                }
            }
            if (m.type == .drag) p.pressed = null;
            if (m.type != .release) return;
            const down = p.pressed orelse return;
            p.pressed = null;
            if (down.col != m.col or down.row != m.row) return;
            if (back) {
                p.close();
            } else if (index) |i| {
                p.select(app.io, app.gpa, i);
                if (p.list.width == win.width) p.full = true;
            } else if (!left and m.row == 0 and p.viewer != null) p.full = true;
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

    fn drawList(p: *Page, win: vaxis.Window, status: @import("status.zig").Status, now: i64) void {
        const list = p.list;
        const layout = list.layout;
        if (win.width < 5) return;
        const inner = win.child(.{ .x_off = 2, .width = win.width - 4 });
        line(inner, 0, "Agents", bold);
        const prefix = "Agents · ".len;
        var spans: [states.len]Span = undefined;
        for (p.spans[0..p.span_count], 0..) |span, i| {
            spans[i] = .{ .start = span.start - prefix, .end = span.end - prefix, .style = span.style };
        }
        if (p.summary_len > prefix) styledLine(inner, 1, p.summary[prefix..p.summary_len], dim, spans[0..p.span_count]);
        if (layout.count == 0) line(inner, sidebar.header, "No agents in this Session", dim);
        for (0..win.height) |y| {
            const row: u16 = @intCast(y);
            var bg = status.run_hover_bg;
            var reverse = false;
            if (y >= sidebar.header and layout.count > 0) {
                const logical = list.offset + y - sidebar.header;
                if (layout.hit(logical)) |i| {
                    const task = &p.tasks.items[i];
                    const selected = i == p.selected;
                    if (selected) {
                        bg = if (status.user_bg != .default) status.user_bg else status.hover_bg;
                        line(win, row, "▎", blue);
                    } else if (list.hover == i) {
                        bg = status.hover_bg;
                        reverse = bg == .default;
                    }
                    if (logical == layout.top(i)) {
                        line(inner, row, task.marker(), stateStyle(task.state));
                        const time = task.timeText(now);
                        const x = inner.width -| @as(u16, @intCast(time.len));
                        if (x > 3) {
                            line(inner.child(.{ .x_off = 2, .width = x - 3 }), row, task.title, if (selected) bold else .{});
                        }
                        if (time.len != 0 and x >= 2) line(inner.child(.{ .x_off = x }), row, time, dim);
                    } else if (inner.width > 4) {
                        if (task.branch.len > 0) {
                            line(inner.child(.{ .x_off = 2 }), row, "⎇", dim);
                            line(inner.child(.{ .x_off = 4 }), row, task.branch, dim);
                        } else line(inner.child(.{ .x_off = 2 }), row, task.state, dim);
                    }
                } else if (layout.recent() and logical == layout.active * 2 + 1) {
                    line(inner, row, "Recent", dim);
                }
            }
            if (bg != .default or reverse) sidebar.shade(win, row, bg, reverse);
        }
        list.scrollbar(win);
    }

    fn heading(p: *Page, task: *Task, pane: vaxis.Window, now: i64, hint: []const u8) u16 {
        const back = pane.width -| (vaxis.gwidth.gwidth(hint, pane.screen.width_method) +| 1);
        if (back > 1) line(pane.child(.{ .width = back - 1 }), 0, task.title, bold);
        var label: std.Io.Writer = .fixed(&p.activity);
        label.print("{s} · ", .{task.target}) catch unreachable;
        const start = label.end;
        label.writeAll(task.state) catch unreachable;
        const state: Span = .{ .start = start, .end = label.end, .style = stateStyle(task.state) };
        const elapsed = task.timeText(now);
        if (elapsed.len > 0) label.print(" · {s}{s}", .{ if (task.active()) "" else "took ", elapsed }) catch unreachable;
        label.writeAll(" · read-only") catch unreachable;
        styledLine(pane, 1, label.buffered(), dim, &.{state});
        var y: u16 = 2;
        if (task.branch.len != 0 and pane.width > 2) {
            line(pane, y, "⎇", dim);
            line(pane.child(.{ .x_off = 2 }), y, task.branch, dim);
            y += 1;
        }
        if (task.goal) |goal| {
            goal.draw(pane, y, task.target, &p.goal_label);
            y += 1;
        }
        if (pane.height > y + 2) {
            for (0..pane.width) |x| pane.writeCell(@intCast(x), y, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = dim });
            y += 2;
        }
        return @min(y, pane.height);
    }

    pub fn draw(p: *Page, s: *Session, win: vaxis.Window, status: @import("status.zig").Status) void {
        win.clear();
        win.hideCursor();
        p.showing_viewer = false;
        if (win.height == 0 or win.width == 0) return;
        if (p.tasks.items.len > 0 and !p.has_selection) p.select(s.io, s.gpa, 0);
        p.list.resize(win, p.full, p.selected);
        const now = Times.now(s.io);
        const width = if (p.tasks.items.len == 0) win.width else p.list.width;
        if (width > 0) p.drawList(win.child(.{ .width = width }), status, now);
        const main = "Main  Shift+→";
        const hint: []const u8 = switch (p.main_update) {
            .none => main,
            .reply => "● " ++ main,
            .failed => "! " ++ main,
        };
        p.return_col = win.width -| (vaxis.gwidth.gwidth(hint, win.screen.width_method) +| 2);
        const hint_style = if (p.main_update == .failed) stateStyle("failed") else blue;
        styledLine(win.child(.{ .x_off = p.return_col }), 0, hint, dim, &.{.{ .end = hint.len - main.len, .style = hint_style }});
        if (width == win.width or win.width - width <= 4) return;

        const pane = win.child(.{ .x_off = width + 2, .width = win.width - width - 4 });
        const task = &p.tasks.items[p.selected];
        const y = p.heading(task, pane, now, hint);
        if (y >= pane.height) return;
        p.showing_viewer = true;
        if (p.viewer == null and !std.mem.eql(u8, task.state, "queued")) p.viewer = Viewer.open(s, s.gpa, task.target) catch null;
        if (p.viewer) |*v| {
            if (task.active()) v.dirty = true;
            v.refresh(s, s.gpa) catch {
                v.failed = true;
                v.dirty = false;
            };
            const show_activity = v.streaming and pane.height > y + 2;
            const body = pane.child(.{ .y_off = y, .height = pane.height - y - @as(u16, @intFromBool(show_activity)) });
            v.draw(body, status);
            if (show_activity) line(pane, pane.height - 1, "● Generating response", stateStyle("running"));
            p.selection.updateHistory(v.frame, v.transcript.entries.items);
            p.selection.highlightHistory(win.screen, v.frame, v.transcript.entries.items);
        } else line(pane, y, if (task.active()) "Waiting for child Session" else "Agent history unavailable", dim);
    }
};

test "Agents page orders by start and completion time, never by task id or arrival" {
    const t = std.testing;
    var page: Page = .{};
    var s: Session = undefined;
    s.io = t.io;
    s.gpa = t.allocator;
    defer page.deinit(t.io, t.allocator);
    try page.put(&s, "a1", "First\nignored", "main", "running", 1, null, .{ .started_ns = 10 });
    try page.put(&s, "a2", "Second", "feat/two", "running", 2, null, .{ .started_ns = 20 });
    try page.put(&s, "a3", "Third", "", "queued", 3, null, .{ .started_ns = 30 });
    page.count();
    page.select(t.io, t.allocator, 0);
    try t.expectEqualStrings("a2", page.tasks.items[page.selected].target);
    try t.expectEqualStrings("First", page.tasks.items[1].title);
    try page.put(&s, "a1", "First", "main", "failed", 1, null, .{ .started_ns = 10, .ended_ns = 100 });
    try page.put(&s, "a2", "Second", "feat/two", "completed", 2, null, .{ .started_ns = 20, .ended_ns = 90 });
    page.count();
    try t.expectEqualStrings("a3", page.tasks.items[0].target);
    try t.expectEqualStrings("a1", page.tasks.items[1].target);
    try t.expectEqualStrings("a2", page.tasks.items[page.selected].target);
    const finished = &page.tasks.items[page.selected];
    const sec = std.time.ns_per_s;
    finished.times = .{ .started_ns = 10 * sec, .ended_ns = 75 * sec };
    try t.expectEqualStrings("1m5s", finished.timeText(80 * sec));
    try t.expectEqualStrings("1m5s", finished.timeText(3600 * sec));
    finished.times.ended_ns = null;
    try t.expectEqualStrings("", finished.timeText(3600 * sec));
}

test "Agents sidebar highlights both active rows and keeps recent tasks compact" {
    const t = std.testing;
    var page: Page = .{};
    var s: Session = undefined;
    s.io = t.io;
    s.gpa = t.allocator;
    defer page.deinit(t.io, t.allocator);
    try page.put(&s, "a1", "修复登录 · very long title that must not overlap the time", "fix/login", "running", 1, null, .{ .started_ns = 1 });
    try page.put(&s, "a2", "Recent", "", "completed", 2, null, .{ .ended_ns = 2 });
    try page.put(&s, "a3", "Earlier", "", "failed", 3, null, .{ .ended_ns = 1 });
    page.count();
    const status: @import("status.zig").Status = .{
        .cfg = undefined,
        .user_bg = .{ .index = 4 },
        .hover_bg = .{ .index = 8 },
        .run_hover_bg = .{ .index = 7 },
    };
    for ([_]u16{ 60, 120, 160 }, [_]u16{ 60, 38, 44 }) |cols, side| {
        var screen = try vaxis.Screen.init(t.allocator, .{ .cols = cols, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(t.allocator);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = cols, .height = 12, .screen = &screen };
        page.list.resize(win, false, 0);
        try t.expectEqual(side, page.list.width);
        page.list.hover = 1;
        page.drawList(win.child(.{ .width = side }), status, 2 * std.time.ns_per_s + 1);
        try t.expectEqualStrings("s", screen.readCell(side - 3, 3).?.char.grapheme);
        try t.expectEqualStrings("⎇", screen.readCell(4, 4).?.char.grapheme);
        try t.expectEqualStrings("✓", screen.readCell(2, 8).?.char.grapheme);
        try t.expectEqualStrings("✗", screen.readCell(2, 9).?.char.grapheme);
        try t.expectEqualDeep(status.user_bg, screen.readCell(1, 3).?.style.bg);
        try t.expectEqualDeep(status.user_bg, screen.readCell(1, 4).?.style.bg);
        try t.expectEqualDeep(status.hover_bg, screen.readCell(1, 8).?.style.bg);
        try t.expectEqualDeep(status.run_hover_bg, screen.readCell(1, 9).?.style.bg);
    }
}

test "Agents bar reserves the right edge for Shift+Left at every width" {
    const t = std.testing;
    var page: Page = .{};
    var s: Session = undefined;
    s.io = t.io;
    s.gpa = t.allocator;
    defer page.deinit(t.io, t.allocator);
    try page.put(&s, "a1", "first", "", "running", 1, null, .{});
    try page.put(&s, "a2", "second", "", "completed", 2, null, .{});
    try page.put(&s, "a2", "resumed", "", "running", 3, null, .{});
    try page.put(&s, "a2", "stale", "", "completed", 2, null, .{});
    try page.put(&s, "goal:batch/one", "third", "", "failed", 0, null, .{});
    try page.put(&s, "a3", "last", "", "completed", 4, null, .{});
    page.count();
    try t.expectEqualStrings("Agents · 2 running · 1 failed · 1 completed", page.summary[0..page.summary_len]);
    for ([_]u16{ 16, 60, 120, 160 }) |cols| {
        var screen = try vaxis.Screen.init(t.allocator, .{ .cols = cols, .rows = 3, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(t.allocator);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = cols, .height = 3, .screen = &screen };
        page.drawBar(win, 1, 1);
        if (cols >= 60) {
            try t.expectEqual(vaxis.Color{ .index = 6 }, screen.readCell(10, 1).?.style.fg);
            try t.expectEqual(vaxis.Color{ .index = 1 }, screen.readCell(23, 1).?.style.fg);
            try t.expectEqual(vaxis.Color{ .index = 2 }, screen.readCell(35, 1).?.style.fg);
            try t.expectEqual(vaxis.Color.default, screen.readCell(8, 1).?.style.fg);
        }
        try t.expectEqualStrings("←", screen.readCell(cols - 2, 1).?.char.grapheme);
        try t.expectEqualStrings(" ", screen.readCell(0, 2).?.char.grapheme);
        try t.expectEqualStrings(" ", screen.readCell(0, 0).?.char.grapheme);
    }
}
