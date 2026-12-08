const std = @import("std");
const vaxis = @import("vaxis");
const intraline = @import("intraline.zig");
const FileDiff = @import("changes.zig").ChangeText.FileDiff;

pub const preview_lines = 20;
pub const Action = union(enum) { details, result, full_result, script, file: usize, bash: usize };
pub const OperationState = struct { open: bool = false, rows: Rows = .{}, heading_rows: Rows = .{}, body_end: u16 = 0, label: [128]u8 = undefined };
pub const Rows = struct {
    first: u16 = 0,
    count: u16 = 0,

    fn end(r: Rows) u16 {
        return r.first +| r.count;
    }

    fn contains(r: Rows, row: u16) bool {
        return row >= r.first and row < r.end();
    }
};

pub const Hit = struct { action: Action, rows: Rows };

const Layout = struct {
    columns: Columns = .{},
    result: Rows = .{},
    preview: Rows = .{},
    output: Rows = .{},
    full_result: Rows = .{},
    script: Rows = .{},
    script_body: Rows = .{},
};

pub const State = struct {
    open: ?bool = null,
    result_open: ?bool = null,
    full_result: bool = false,
    script_open: bool = false,
    layout: Layout = .{},

    // vaxis retains printed slices until the frame is rendered.
    result_label: [80]u8 = undefined,
    script_label: [80]u8 = undefined,
    preview_label: [100]u8 = undefined,

    pub fn hit(s: *const State, files: []const FileDiff, row: u16) ?Hit {
        inline for (.{ .result, .full_result, .script }) |action| {
            const rows = @field(s.layout, @tagName(action));
            if (rows.contains(row)) return .{ .action = action, .rows = rows };
        }
        for (files, 0..) |*f, i| {
            if (f.heading_rows.contains(row)) return .{ .action = .{ .file = i }, .rows = f.heading_rows };
        }
        return null;
    }

    pub const Disclosure = struct { heading: Rows, end: u16 };

    pub fn disclosure(s: *const State, e: anytype, action: Action, height: u16) ?Disclosure {
        return switch (action) {
            .file => |i| if (i < e.changes.files.len and e.changes.files[i].expanded()) .{ .heading = e.changes.files[i].heading_rows, .end = e.changes.files[i].body_end } else null,
            .bash => |i| if (i < e.operation_states.items.len and e.operation_states.items[i].open) .{ .heading = e.operation_states.items[i].rows, .end = e.operation_states.items[i].body_end } else null,
            .result => if (s.expanded(e) and s.resultExpanded(e)) .{ .heading = s.layout.result, .end = s.layout.script.first } else null,
            .script => if (s.expanded(e) and s.script_open) .{ .heading = s.layout.script, .end = height } else null,
            .details, .full_result => null,
        };
    }

    pub fn expanded(s: *const State, e: anytype) bool {
        return s.open orelse (e.run != .running and e.run != .background and needsAttention(e));
    }

    fn needsAttention(e: anytype) bool {
        var attention = switch (e.run) {
            .failed, .warning, .lost, .timed_out, .canceled => true,
            else => e.hasWarning(),
        };
        if (e.tool_summary) |summary| {
            if ((summary.failures orelse 0) > 0) attention = true;
            for (summary.files) |file| if (file.failed) {
                attention = true;
                break;
            };
        }
        return attention;
    }

    pub fn resultExpanded(s: *const State, e: anytype) bool {
        return s.result_open orelse (e.changes.file_count == 0 or needsAttention(e));
    }

    pub fn toggle(s: *State, e: anytype, action: Action) void {
        switch (action) {
            .details => s.open = !s.expanded(e),
            .result => s.result_open = !s.resultExpanded(e),
            .full_result => s.full_result = !s.full_result,
            .script => s.script_open = !s.script_open,
            .bash => |i| e.operation_states.items[i].open = !e.operation_states.items[i].open,
            .file => |i| {
                const f = &e.changes.files[i];
                f.open = !f.expanded();
            },
        }
    }
};

pub fn lineCount(text: []const u8) usize {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    return if (trimmed.len == 0) 0 else std.mem.count(u8, trimmed, "\n") + 1;
}

fn preview(text: []const u8) []const u8 {
    var end: usize = 0;
    for (0..preview_lines) |_| {
        const next = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse return text;
        end = next + 1;
    }
    return std.mem.trimEnd(u8, text[0..end], "\n");
}

const Painter = struct {
    win: vaxis.Window,
    commit: bool,
    row: u16 = 0,

    // Named blocks keep their measured placement even when the paint window clips them.
    fn line(p: *Painter, indent: u16, segments: []const vaxis.Segment, placement: ?*Rows) void {
        if (p.commit) if (placement) |rows| {
            _ = p.printLine(rows.first, rows.count, indent, segments);
            p.row = rows.end();
            return;
        };
        const first = p.row;
        const r = p.printLine(first, null, indent, segments);
        const count = @max(1, r.row +| @intFromBool(r.col > 0));
        if (placement) |rows| rows.* = .{ .first = first, .count = count };
        p.row +|= count;
    }

    fn printLine(p: *Painter, row: u16, height: ?u16, indent: u16, segments: []const vaxis.Segment) vaxis.Window.PrintResult {
        const x = @min(indent, p.win.width -| 1);
        return p.win.child(.{ .x_off = x, .y_off = row, .height = height }).print(segments, .{ .wrap = .grapheme, .commit = p.commit });
    }

    fn heading(p: *Painter, text: []const u8, placement: *Rows, indent: u16) void {
        p.line(indent, &.{.{ .text = text, .style = .{ .dim = true } }}, placement);
    }

    fn file(p: *Painter, f: *FileDiff, expanded: bool, columns: Columns) void {
        _ = expanded;
        const path = f.header[0..f.path_len];
        const leaf = if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| at + 1 else 0;
        const added = if (f.added > 0) std.fmt.bufPrint(&f.added_label, "+{d}", .{f.added}) catch unreachable else "";
        const removed = if (f.removed > 0) std.fmt.bufPrint(&f.removed_label, "−{d}", .{f.removed}) catch unreachable else "";
        const aligned = columns.end <= p.win.width;
        const segments = [_]vaxis.Segment{
            .{ .text = path[0..leaf], .style = .{ .dim = true } },
            .{ .text = path[leaf..], .style = @import("label.zig").object },
            .{ .text = if (f.created) " (new)" else "", .style = .{ .dim = true } },
            .{ .text = if (!aligned and added.len + removed.len > 0) " " else "" },
            .{ .text = if (aligned) "" else added, .style = .{ .fg = .{ .index = 2 } } },
            .{ .text = if (!aligned and added.len > 0 and removed.len > 0) " " else "" },
            .{ .text = if (aligned) "" else removed, .style = .{ .fg = .{ .index = 1 } } },
        };
        p.line(4, &segments, &f.heading_rows);
        if (aligned and p.commit) {
            const row = p.win.child(.{ .y_off = f.heading_rows.first, .height = 1 });
            if (added.len > 0) _ = row.child(.{ .x_off = @intCast(columns.added_end - row.gwidth(added)) }).printSegment(.{ .text = added, .style = .{ .fg = .{ .index = 2 } } }, .{ .wrap = .none, .commit = p.commit });
            if (removed.len > 0) _ = row.child(.{ .x_off = @intCast(columns.removed_start) }).printSegment(.{ .text = removed, .style = .{ .fg = .{ .index = 1 } } }, .{ .wrap = .none, .commit = p.commit });
        }
    }

    fn diff(p: *Painter, text: []const u8, base_bg: vaxis.Color) void {
        var lines: intraline.Lines = .{ .text = text };
        while (p.row < p.win.height) {
            const item = lines.next() orelse break;
            const style: vaxis.Style = switch (item.line[0]) {
                '+' => .{ .fg = .{ .index = 2 }, .bg = diffBackground(base_bg, true) },
                '-' => .{ .fg = .{ .index = 1 }, .bg = diffBackground(base_bg, false) },
                ' ' => .{ .dim = true },
                else => .{ .dim = true, .bold = true },
            };
            const first = p.row;
            if (item.emphasis) |r| {
                var strong = style;
                strong.bold = true;
                p.line(6, &.{ .{ .text = item.line[0..r.start], .style = style }, .{ .text = item.line[r.start..r.end], .style = strong }, .{ .text = item.line[r.end..], .style = style } }, null);
            } else p.line(6, &.{.{ .text = item.line, .style = style }}, null);
            if (p.commit and style.bg != .default) {
                for (first..@min(p.row, p.win.height)) |row| {
                    for (@min(6, p.win.width -| 1)..p.win.width) |col| {
                        var cell = p.win.readCell(@intCast(col), @intCast(row)) orelse continue;
                        cell.style.bg = style.bg;
                        cell.default = false;
                        p.win.writeCell(@intCast(col), @intCast(row), cell);
                    }
                }
            }
        }
    }
};

fn diffBackground(base: vaxis.Color, added: bool) vaxis.Color {
    if (base != .rgb) return .default;
    const tint: [3]u8 = if (added) .{ 30, 180, 65 } else .{ 210, 45, 55 };
    var rgb: [3]u8 = undefined;
    for (base.rgb, tint, &rgb) |b, t, *out| out.* = @intCast((@as(u16, b) * 7 + t) / 8);
    return .{ .rgb = rgb };
}

const Columns = struct {
    added_end: u32 = 0,
    removed_start: u32 = 0,
    end: u32 = 0,

    fn measure(win: vaxis.Window, files: []FileDiff) Columns {
        var path: u32 = 0;
        var added: u32 = 0;
        var removed: u32 = 0;
        for (files) |f| {
            path = @max(path, win.gwidth(f.header[0..f.path_len]) + @as(u32, if (f.created) 6 else 0));
            if (f.added > 0) added = @max(added, 1 + @as(u32, @intCast(std.fmt.count("{d}", .{f.added}))));
            if (f.removed > 0) removed = @max(removed, 1 + @as(u32, @intCast(std.fmt.count("{d}", .{f.removed}))));
        }
        const added_end = 4 + path + 2 + added;
        const removed_start = added_end + @intFromBool(added > 0 and removed > 0);
        return .{ .added_end = added_end, .removed_start = removed_start, .end = removed_start + removed };
    }
};

pub fn ordered(e: anytype) bool {
    const summary = e.tool_summary orelse return false;
    if (summary.omitted != 0 or summary.operations.len == 0 or e.run != .ok or e.hasWarning()) return false;
    var edit_groups: usize = 0;
    var in_edit = false;
    var bash_seen = false;
    var read_seen = false;
    var search_seen = false;
    for (summary.operations) |op| {
        const edit = isEdit(op.name);
        if (edit and !in_edit) edit_groups += 1;
        in_edit = edit;
        if (op.failed) return false;
        if (edit) continue;
        if (std.mem.eql(u8, op.name, "bash")) {
            if (op.detail == null or op.output == null) return false;
            bash_seen = true;
        } else if (std.mem.eql(u8, op.name, "read")) {
            read_seen = true;
        } else if (std.mem.eql(u8, op.name, "grep") or std.mem.eql(u8, op.name, "glob")) {
            search_seen = true;
        } else return false;
    }
    if (edit_groups > 1) {
        for (summary.operations) |op| if (isEdit(op.name) and op.detail == null) return false;
        for (e.changes.files) |f| if (editGroup(summary.operations, f.header[0..f.path_len]) == null) return false;
    }
    return (bash_seen or (edit_groups > 0 and (read_seen or search_seen)) or (read_seen and search_seen)) and (edit_groups == 0 or e.changes.files.len > 0);
}

fn isEdit(name: []const u8) bool {
    return std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write");
}

// A Run's recorded diff is cumulative per file, so it belongs to a group only if all its edits are in that group.
fn editGroup(ops: []const @import("../../session/tool_summary.zig").Operation, path: []const u8) ?usize {
    var group: usize = 0;
    var match: ?usize = null;
    for (ops, 0..) |op, i| {
        if (!isEdit(op.name)) continue;
        if (i == 0 or !isEdit(ops[i - 1].name)) group = i;
        if (!std.mem.eql(u8, op.detail orelse continue, path)) continue;
        if (match != null and match.? != group) return null;
        match = group;
    }
    return match;
}

pub fn drawOrdered(e: anytype, win: vaxis.Window, commit: bool) u16 {
    var p: Painter = .{ .win = win, .commit = commit };
    const ops = e.tool_summary.?.operations;
    if (!commit) e.details.layout = .{ .columns = Columns.measure(win, e.changes.files) };
    var groups: usize = 0;
    for (ops, 0..) |op, index| if (isEdit(op.name) and (index == 0 or !isEdit(ops[index - 1].name))) {
        groups += 1;
    };
    var i: usize = 0;
    while (i < ops.len) {
        const op = ops[i];
        const state = &e.operation_states.items[i];
        if (isEdit(op.name)) {
            var count: usize = 0;
            for (e.changes.files) |f| if (groups == 1 or editGroup(ops, f.header[0..f.path_len]) == i) {
                count += 1;
            };
            const title = std.fmt.bufPrint(&state.label, "edit {d} file{s}", .{ count, if (count == 1) "" else "s" }) catch unreachable;
            p.heading(title, &state.heading_rows, 2);
            for (e.changes.files) |*f| {
                if (groups > 1 and editGroup(ops, f.header[0..f.path_len]) != i) continue;
                p.file(f, f.expanded(), e.details.layout.columns);
                if (f.expanded()) p.diff(f.diff, e.code_bg);
                if (!commit) f.body_end = p.row;
            }
            i += 1;
            while (i < ops.len and isEdit(ops[i].name)) : (i += 1) {}
            continue;
        }
        if (std.mem.eql(u8, op.name, "bash")) {
            const single = i + 1 == ops.len or !std.mem.eql(u8, ops[i + 1].name, "bash");
            if (!single) p.heading("bash", &state.heading_rows, 2);
            while (i < ops.len and std.mem.eql(u8, ops[i].name, "bash")) : (i += 1) {
                const b = ops[i];
                const s = &e.operation_states.items[i];
                const cmd = std.mem.sliceTo(b.detail.?, '\n');
                var duration: [64]u8 = undefined;
                const elapsed = @import("../format.zig").duration(&duration, b.duration_ms);
                const suffix = if (b.timed_out) std.fmt.bufPrint(&s.label, " · {s} · timed out", .{elapsed}) catch unreachable else if (b.exit_code != null and b.exit_code.? != 0) std.fmt.bufPrint(&s.label, " · {s} · exit {d}", .{ elapsed, b.exit_code.? }) catch unreachable else std.fmt.bufPrint(&s.label, " · {s}", .{elapsed}) catch unreachable;
                p.line(if (single) 2 else 4, &.{ .{ .text = if (single) "bash " else "", .style = .{ .dim = true } }, .{ .text = b.id orelse "", .style = .{ .dim = true } }, .{ .text = if (b.id != null) " " else "" }, .{ .text = cmd }, .{ .text = suffix, .style = .{ .dim = true, .fg = if (b.timed_out) .{ .index = 3 } else if (b.exit_code != null and b.exit_code.? != 0) .{ .index = 1 } else .default } } }, &s.rows);
                if (s.open) {
                    p.line(if (single) 4 else 6, &.{.{ .text = if (b.output.?.len == 0) "No output" else std.mem.trimEnd(u8, b.output.?, "\n") }}, null);
                    if (b.truncated) p.line(if (single) 4 else 6, &.{.{ .text = "Output preview truncated", .style = .{ .dim = true } }}, null);
                }
                if (!commit) s.body_end = p.row;
            }
            continue;
        }
        // Consecutive reads/searches stay on one row where space permits.
        var end = i + 1;
        while (end < ops.len and std.mem.eql(u8, ops[end].name, op.name)) : (end += 1) {}
        var segments: [1001]vaxis.Segment = undefined;
        var n: usize = 1;
        segments[0] = .{ .text = op.name, .style = .{ .dim = true } };
        for (ops[i..end], 0..) |item, j| {
            segments[n] = .{ .text = if (j == 0) " " else " · ", .style = .{ .dim = true } };
            n += 1;
            if (item.query) |query| {
                segments[n] = .{ .text = query, .style = .{ .dim = true } };
                n += 1;
                segments[n] = .{ .text = " · ", .style = .{ .dim = true } };
                n += 1;
            }
            const path = item.detail orelse "";
            const leaf = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |at| at + 1 else 0;
            segments[n] = .{ .text = path[0..leaf], .style = .{ .dim = true } };
            n += 1;
            segments[n] = .{ .text = path[leaf..], .style = .{ .dim = true } };
            n += 1;
        }
        p.line(2, segments[0..n], &state.heading_rows);
        i = end;
    }
    return draw(e, win, commit, p.row);
}

pub fn drawFiles(e: anytype, win: vaxis.Window, commit: bool, prefix_rows: u16) u16 {
    var p: Painter = .{ .win = win, .commit = commit, .row = prefix_rows };
    if (!commit) e.details.layout = .{ .columns = Columns.measure(win, e.changes.files) };
    for (e.changes.files) |*f| {
        p.file(f, f.expanded(), e.details.layout.columns);
        if (f.expanded()) p.diff(f.diff, e.code_bg);
        if (!commit) f.body_end = p.row;
    }
    return p.row;
}

pub fn draw(e: anytype, win: vaxis.Window, commit: bool, prefix_rows: u16) u16 {
    var p: Painter = .{ .win = win, .commit = commit, .row = prefix_rows };
    const s = &e.details;
    const layout = &s.layout;
    if (e.changesOnly()) return p.row;
    if (!s.expanded(e)) return p.row;
    const output = std.mem.trimEnd(u8, e.output.items, "\n");
    const count = lineCount(output);
    const result_open = s.resultExpanded(e);
    const result_title = std.fmt.bufPrint(&s.result_label, "Result · {d} {s}", .{ count, if (count == 1) "line" else "lines" }) catch unreachable;
    p.heading(result_title, &layout.result, 4);
    if (result_open) {
        const limited = count > preview_lines and !s.full_result;
        if (limited) {
            const label = std.fmt.bufPrint(&s.preview_label, "Preview · first {d} of {d} lines", .{ preview_lines, count }) catch unreachable;
            p.line(6, &.{.{ .text = label, .style = .{ .dim = true } }}, &layout.preview);
        }
        p.line(6, &.{.{ .text = if (output.len == 0) "No result" else if (limited) preview(output) else output }}, &layout.output);
        if (count > preview_lines) p.heading(if (limited) "Show full result" else "Show preview", &layout.full_result, 6);
    }
    const script_title = std.fmt.bufPrint(&s.script_label, "Script · {d} {s}", .{ lineCount(e.text.items), if (lineCount(e.text.items) == 1) "line" else "lines" }) catch unreachable;
    p.heading(script_title, &layout.script, 4);
    if (s.script_open) p.line(6, &.{.{ .text = std.mem.trimEnd(u8, e.text.items, "\n") }}, &layout.script_body);
    return p.row;
}
