const std = @import("std");
const vaxis = @import("vaxis");
const Session = @import("../session.zig").Session;
const schema = @import("../session/log/schema.zig");
const Lines = @import("../session/log/lines.zig").Lines;
const plan = @import("../tools/goal/plan.zig");
const Transcript = @import("transcript.zig").Transcript;
const view = @import("view.zig");
const Allocator = std.mem.Allocator;

fn openLog(io: std.Io, a: Allocator, home: []const u8, id: []const u8) !std.Io.File {
    if (id.len != 32 or std.mem.indexOfNone(u8, id, "0123456789abcdef") != null) return error.InvalidSessionId;
    const path = try std.fmt.allocPrint(a, "{s}/sessions/{s}.jsonl", .{ home, id });
    return std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
}

const Target = struct { parent: []const u8, child: []const u8 };

fn resolve(s: *Session, a: Allocator, name: []const u8) !Target {
    if (!std.mem.startsWith(u8, name, "goal:")) {
        const child = s.tools.agent_sessions.session(s.io, name) orelse return error.AgentUnavailable;
        return .{ .parent = s.id, .child = child };
    }
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return error.InvalidGoal;
    const id = name[5..slash];
    const task = name[slash + 1 ..];
    if (!plan.validId(id) or !plan.validId(task)) return error.InvalidGoal;
    const dir = try std.fs.path.join(a, &.{ s.options.home, "goals", s.id, id });
    const r = try plan.Record.load(s.io, a, dir);
    if (!std.mem.eql(u8, r.owner, s.id) or !std.mem.eql(u8, r.plan.id, id)) return error.GoalMismatch;
    const index = r.plan.index(task) orelse return error.UnknownGoalTask;
    const parent = r.coordinator orelse return error.AgentUnavailable;
    var agent = r.results[index].agent;
    if (s.tools.goals) |manager| {
        for (try manager.snapshots(s.io, a, s.id)) |goal| {
            if (!std.mem.eql(u8, goal.id, id)) continue;
            for (goal.rows) |row| if (std.mem.eql(u8, row.id, task)) {
                if (row.progress) |p| agent = p.agent;
            };
        }
    }
    const local = agent orelse return error.AgentUnavailable;
    const file = try openLog(s.io, a, s.options.home, parent);
    defer file.close(s.io);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(s.io, &buf);
    var lines = Lines.init(a, &reader.interface);
    defer lines.deinit();
    const header = try schema.parseRecord(a, try lines.next() orelse return error.AgentUnavailable);
    if (!std.mem.eql(u8, header.parent_session_id orelse "", s.id)) return error.AgentSessionParentMismatch;
    while (try lines.next()) |line| {
        const record = try schema.parseRecord(a, line);
        if (record.agent_session) |binding| {
            if (std.mem.eql(u8, binding.id, local)) return .{ .parent = parent, .child = binding.session };
        }
    }
    return error.AgentUnavailable;
}

pub const Viewer = struct {
    file: std.Io.File,
    child: [32]u8 = undefined,
    preview: std.ArrayList(u8) = .empty,
    streaming: bool = false,
    title: []u8,
    offset: u64 = 0,
    length: usize = 0,
    last: ?std.Io.Clock.Timestamp = null,
    transcript: Transcript = .{},
    scroll: @import("viewport.zig").Viewport = .{},
    frame: ?view.Frame = null,
    pressed: ?vaxis.Mouse = null,
    failed: bool = false,
    dirty: bool = true,

    pub fn open(s: *Session, gpa: Allocator, name: []const u8) !Viewer {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const target = try resolve(s, a, name);
        const file = try openLog(s.io, a, s.options.home, target.child);
        errdefer file.close(s.io);
        var buf: [8192]u8 = undefined;
        var reader = file.reader(s.io, &buf);
        var lines = Lines.init(a, &reader.interface);
        defer lines.deinit();
        const header = try schema.parseRecord(a, try lines.next() orelse return error.AgentUnavailable);
        if (!std.mem.eql(u8, header.parent_session_id orelse "", target.parent)) return error.AgentSessionParentMismatch;
        const title = try std.fmt.allocPrint(gpa, "Esc back · {s} · read-only · {s}", .{ name, header.cwd orelse "" });
        for (title) |*ch| if (ch.* < 32 or ch.* == 127) {
            ch.* = ' ';
        };
        return .{ .file = file, .child = target.child[0..32].*, .title = title, .offset = lines.offset, .length = header.messages.len };
    }

    pub fn deinit(v: *Viewer, io: std.Io, gpa: Allocator) void {
        v.file.close(io);
        v.preview.deinit(gpa);
        gpa.free(v.title);
        v.transcript.deinit(gpa);
    }

    // Follow newline-committed records only. Never lock, repair or resume a running child.
    fn read(v: *Viewer, io: std.Io, gpa: Allocator) !void {
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        if (v.last) |last| if (last.durationTo(now).raw.toMilliseconds() < 200) return;
        v.last = now;
        v.dirty = false;
        const size = (try v.file.stat(io)).size;
        if (size <= v.offset) return;
        var buf: [8192]u8 = undefined;
        var reader = v.file.reader(io, &buf);
        try reader.seekTo(v.offset);
        const base = v.offset;
        var lines = Lines.init(gpa, &reader.interface);
        defer lines.deinit();
        while (lines.offset < 1024 * 1024) {
            const line = try lines.next() orelse return;
            v.offset = base + lines.offset;
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var record = schema.parseRecord(a, line) catch continue;
            if (record.messages.len == 0) continue;
            v.clearPreview(gpa);
            const append = record.from == v.length;
            v.length = record.from + record.messages.len;
            if (!append) continue;
            const messages = try a.dupe(@import("../provider.zig").Message, record.messages);
            record.from = 0;
            const tasks: std.StringHashMap(@import("../tools/bash/registry.zig").Event) = .init(a);
            try @import("../session/log/replay.zig").restoreToolSummaries(a, messages, record, &tasks);
            try v.transcript.addHistory(gpa, messages);
        }
        v.dirty = v.offset < size;
    }

    fn clearPreview(v: *Viewer, gpa: Allocator) void {
        if (!v.streaming) return;
        var e = v.transcript.entries.pop().?;
        e.deinit(gpa);
        v.scroll.removed(v.transcript.entries.items.len);
        v.streaming = false;
    }

    pub fn refresh(v: *Viewer, s: *Session, gpa: Allocator) !void {
        if (v.dirty) try v.read(s.io, gpa);
        const manager = s.tools.goals orelse return;
        try manager.streams.copy(s.io, gpa, v.child, v.length, &v.preview);
        const text = v.preview.items;
        if (v.streaming) {
            const old = v.transcript.lastAnswer().?;
            if (std.mem.startsWith(u8, text, old)) {
                try v.transcript.appendDelta(gpa, .text, text[old.len..]);
                return;
            }
            v.clearPreview(gpa);
        }
        if (text.len != 0) {
            try v.transcript.add(gpa, .assistant, text);
            v.streaming = true;
        }
    }

    pub fn draw(v: *Viewer, win: vaxis.Window, status: @import("status.zig").Status, header_rows: u16) void {
        win.clear();
        win.hideCursor();
        v.frame = null;
        if (win.height == 0 or win.width == 0) return;
        const label = if (v.failed) "Esc back · Agent history unavailable" else v.title;
        _ = win.child(.{ .height = 1 }).printSegment(.{ .text = label, .style = .{ .dim = true } }, .{ .wrap = .none });
        if (win.height <= header_rows) return;
        const body = win.child(.{ .y_off = header_rows, .height = win.height - header_rows, .x_off = @min(1, win.width - 1), .width = @max(1, win.width -| 2) });
        const entries = v.transcript.entries.items;
        if (entries.len == 0) {
            _ = body.printSegment(.{ .text = "Waiting for output", .style = .{ .dim = true } }, .{});
            return;
        }
        view.prepareEntries(entries, status.cfg.simple);
        const top = v.scroll.layout(entries, body);
        v.frame = .{ .window = body, .top = top };
        view.drawBody(body, entries, top, status);
    }

    pub fn key(v: *Viewer, k: vaxis.Key, height: u16) void {
        const page: i64 = @max(1, height / 2);
        if (k.matches(vaxis.Key.page_up, .{})) v.scroll.pending -= page;
        if (k.matches(vaxis.Key.page_down, .{})) v.scroll.pending += page;
        if (k.matches(vaxis.Key.up, .{})) v.scroll.pending -= 1;
        if (k.matches(vaxis.Key.down, .{})) v.scroll.pending += 1;
        if (k.matches(vaxis.Key.end, .{})) v.scroll = .{};
        if (k.matches('o', .{ .ctrl = true })) {
            if (v.transcript.latestDetails()) |i| v.transcript.toggle(i);
        }
    }

    pub fn mouse(v: *Viewer, m: vaxis.Mouse) void {
        if (m.type == .press) {
            if (m.button == .wheel_up) v.scroll.pending -= 3;
            if (m.button == .wheel_down) v.scroll.pending += 3;
            v.pressed = if (m.button == .left) m else null;
        }
        if (m.type == .drag) v.pressed = null;
        if (m.type != .release) return;
        const down = v.pressed orelse return;
        v.pressed = null;
        if (down.row != m.row or down.col != m.col or m.row < 1 or m.col < 0) return;
        const frame = v.frame orelse return;
        if (m.row < frame.window.y_off or m.row >= frame.window.y_off + frame.window.height) return;
        const entries = v.transcript.entries.items;
        const pos = @import("selection/history.zig").position(frame, entries, @intCast(m.col), @intCast(m.row)) orelse return;
        const entry = &entries[pos.entry];
        const hit = entry.control(frame.window, pos.row) orelse return;
        entry.toggleControl(hit);
        v.scroll.toggled(frame.top, v.transcript.latestDetails() == pos.entry);
    }
};

test "read-only viewer follows committed Steps across a partial write and compaction" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const writer = try tmp.dir.createFile(t.io, "child", .{ .read = true, .lock = .exclusive });
    defer writer.close(t.io);
    var viewer: Viewer = .{
        .file = try tmp.dir.openFile(t.io, "child", .{}),
        .title = try t.allocator.dupe(u8, "agent"),
        .length = 1,
    };
    defer viewer.deinit(t.io, t.allocator);
    const first = "{\"from\":1,\"messages\":[{\"role\":\"user\",\"content\":\"task\"},{\"role\":\"assistant\",\"content\":\"answer\"}]}";
    const rest = "\n{\"from\":1,\"messages\":[{\"role\":\"user\",\"content\":\"summary\"}]}\n{\"from\":2,\"messages\":[{\"role\":\"assistant\",\"content\":\"done\"}]}\n";
    try writer.writeStreamingAll(t.io, first);
    try viewer.read(t.io, t.allocator);
    try t.expectEqual(@as(u64, 0), viewer.offset);
    try writer.writeStreamingAll(t.io, rest);
    viewer.last = null;
    try viewer.read(t.io, t.allocator);
    try t.expectEqual(@as(usize, 3), viewer.transcript.entries.items.len);
    try t.expectEqualStrings("done", viewer.transcript.lastAnswer().?);
    try t.expectEqual(first.len + rest.len, (try writer.stat(t.io)).size);
}
