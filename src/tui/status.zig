const std = @import("std");
const orbit = @import("orbit.zig");
const ui_format = @import("format.zig");
const provider = @import("../provider.zig");
const CodexUsage = @import("../provider/codex_usage.zig").Snapshot;
const ModelActivity = @import("../session/events.zig").ModelActivity;

pub const Phase = enum { thinking, reasoning, writing, scripting, running, waiting, retrying, compacting };

const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

pub const Activity = struct {
    phase: Phase = .thinking,
    since: std.Io.Clock.Timestamp,
    turn_since: std.Io.Clock.Timestamp,
    last_progress: std.Io.Clock.Timestamp,
    tool: []const u8 = "",

    pub const Label = struct { phase: Phase, ms: u64, turn_ms: u64 = 0, quiet_ms: u64 = 0 };

    pub fn start(io: std.Io, phase: Phase) Activity {
        const now: std.Io.Clock.Timestamp = .now(io, .awake);
        return .{ .phase = phase, .since = now, .turn_since = now, .last_progress = now };
    }

    pub fn set(a: *Activity, io: std.Io, phase: Phase) void {
        if (a.phase == phase) return;
        a.phase = phase;
        a.since = .now(io, .awake);
    }

    pub fn deltaPhase(kind: provider.Kind) Phase {
        return if (kind == .reasoning) .reasoning else .writing;
    }

    pub fn modelActivity(a: *Activity, activity: ModelActivity, at: std.Io.Clock.Timestamp) void {
        switch (activity) {
            .data, .script => a.progress(at),
            .started, .finished, .waiting => {},
        }
    }

    pub fn progress(a: *Activity, at: std.Io.Clock.Timestamp) void {
        a.last_progress = at;
    }

    pub fn label(a: Activity, io: std.Io) Label {
        return a.labelAt(.now(io, .awake));
    }

    fn labelAt(a: Activity, now: std.Io.Clock.Timestamp) Label {
        return .{
            .phase = a.phase,
            .ms = @intCast(@max(a.since.durationTo(now).raw.toMilliseconds(), 0)),
            .turn_ms = @intCast(@max(a.turn_since.durationTo(now).raw.toMilliseconds(), 0)),
            .quiet_ms = @intCast(@max(a.last_progress.durationTo(now).raw.toMilliseconds(), 0)),
        };
    }
};

pub const Status = struct {
    goals: ?*@import("agent_tree.zig").Goals = null,
    cfg: provider.Config,
    hovered: ?usize = null,
    hovered_row: ?u16 = null,
    hover_bg: @import("vaxis").Color = .default,
    run_hover_bg: @import("vaxis").Color = .default,
    user_bg: @import("vaxis").Color = .default,
    code_bg: @import("vaxis").Color = .default,
    usage: provider.Usage = .{},
    steps: u32 = 0,
    background_count: usize = 0,
    context: u64 = 0,
    /// Set while a Turn runs.
    busy: ?Activity.Label = null,
    orbital: bool = false,
    /// A transient message, such as a copy confirmation.
    notice: ?[]const u8 = null,
    detail: []const u8 = "",
    /// What an open /provider step asks for; replaces nothing, it is appended to the activity line.
    hint: []const u8 = "",
    /// No usable credentials: the footer says so instead of naming a model.
    signed_out: bool = false,
    /// Dim line at the top of an empty transcript; empty for none.
    title: []const u8 = "",
    revision: usize = 0,
    new_output: bool = false,

    pub fn fastRequested(s: Status) bool {
        return !s.signed_out and s.cfg.codexServiceTier() != null;
    }

    fn hasOrbit(s: Status) bool {
        return s.orbital and s.busy != null;
    }

    pub fn activityGlyph(s: Status) ?[]const u8 {
        const b = s.busy orelse return null;
        return if (s.hasOrbit()) null else spinner[(b.ms / 100) % spinner.len];
    }

    pub fn activityStyle(s: Status) @import("vaxis").Style {
        if (s.busy) |b| {
            if (b.phase == .retrying or b.quiet_ms >= 30_000) return .{ .fg = .{ .index = 3 } };
        }
        return .{ .dim = true };
    }
};

/// Printed slices must survive until vaxis renders the frame.
pub const Text = struct {
    status: [512]u8 = undefined,
    activity: [512]u8 = undefined,
    narrow_activity: [512]u8 = undefined,
    orbit_cell: ?orbit.Cell = null,
    menu_start: u16 = 0,
    menu_indices: [11]?usize = @splat(null),

    pub fn placeOrbit(text: *Text, win: @import("vaxis").Window, label: []const u8, s: Status) void {
        if (s.hasOrbit() and label.len > orbit.prefix.len and std.mem.startsWith(u8, label, orbit.prefix) and win.width > orbit.columns and win.height > 0) {
            text.orbit_cell = .{ .x = @intCast(win.x_off), .y = @intCast(win.y_off) };
        }
    }

    pub fn format(text: *Text, s: Status, scrolled: bool) []const u8 {
        var w: std.Io.Writer = .fixed(&text.activity);
        if (s.busy) |b| {
            const phase = switch (b.phase) {
                .thinking => "Waiting for model",
                .reasoning => "Thinking",
                .writing => "Generating response",
                .scripting => "Writing Run",
                .running => if (s.detail.len > 0) "Running" else "Running Run",
                .waiting => if (s.detail.len > 0) "Waiting for" else "Waiting for background tasks",
                .retrying => "Retrying",
                .compacting => "Compacting context",
            };
            if (s.activityGlyph()) |glyph| w.print("{s} ", .{glyph}) catch {} else w.writeAll(orbit.prefix) catch {};
            w.writeAll(phase) catch {};
            if (s.detail.len > 0) w.print("{s}{s}", .{ if (b.phase == .retrying) " · " else " ", s.detail }) catch {};
            var elapsed: [64]u8 = undefined;
            w.print(" · turn {s}", .{ui_format.duration(&elapsed, b.turn_ms)}) catch {};
            if (b.quiet_ms >= 30_000) w.print(" · no progress {s}", .{ui_format.duration(&elapsed, b.quiet_ms)}) catch {};
        }
        if (s.background_count > 0) {
            if (w.end > 0) w.writeAll(" · ") catch {};
            w.print("{d} background task{s}", .{ s.background_count, if (s.background_count == 1) "" else "s" }) catch {};
        }
        if (scrolled and s.new_output) {
            if (w.end > 0) w.writeAll(" · ") catch {};
            w.writeAll("New output below") catch {};
        }
        if (s.hint.len > 0) {
            if (w.end > 0) w.writeAll(" · ") catch {};
            w.writeAll(s.hint) catch {};
        }
        if (s.notice) |notice| {
            if (w.end > 0) w.writeAll(" · ") catch {};
            w.writeAll(notice) catch {};
        }
        return w.buffered();
    }

    pub fn formatWidth(text: *Text, s: Status, scrolled: bool, width: u16) []const u8 {
        var line = text.format(s, scrolled);
        if (scrolled and s.new_output and @import("vaxis").gwidth.gwidth(line, .unicode) > width) {
            const hint = "New output below";
            const hint_width = @import("vaxis").gwidth.gwidth(hint, .unicode);
            if (width <= hint_width + 3) {
                const fitted = ui_format.fit(hint, width);
                return std.fmt.bufPrint(&text.narrow_activity, "{s}{s}", .{ fitted.text, fitted.suffix }) catch "";
            }
            const full = text.format(s, false);
            const primary = full[0 .. std.mem.indexOf(u8, full, " · turn ") orelse full.len];
            const fitted = ui_format.fit(primary, width - hint_width - 3);
            return std.fmt.bufPrint(&text.narrow_activity, "{s}{s} · {s}", .{ fitted.text, fitted.suffix, hint }) catch hint;
        }
        const vaxis = @import("vaxis");
        const turn_at = if (s.busy != null) std.mem.lastIndexOf(u8, line, " · turn ") else null;
        while (vaxis.gwidth.gwidth(line, .unicode) > width) {
            if (std.mem.lastIndexOf(u8, line, " · ")) |separator| {
                if (turn_at == separator) {
                    const suffix = line[separator..];
                    const suffix_width = vaxis.gwidth.gwidth(suffix, .unicode);
                    if (width > suffix_width) {
                        const primary = ui_format.fit(line[0..separator], width - suffix_width);
                        return std.fmt.bufPrint(&text.narrow_activity, "{s}{s}{s}", .{ primary.text, primary.suffix, suffix }) catch line[separator + 3 ..];
                    }
                }
                line = line[0..separator];
            } else {
                var end: usize = 0;
                var it = vaxis.unicode.graphemeIterator(line);
                while (it.next()) |grapheme| {
                    const next = end + grapheme.bytes(line).len;
                    if (vaxis.gwidth.gwidth(line[0..next], .unicode) > width) break;
                    end = next;
                }
                return line[0..end];
            }
        }
        return line;
    }

    pub fn footer(text: *Text, s: Status, width: u16) []const u8 {
        if (s.signed_out) return if (width >= 14) "Not signed in" else "";
        const effort = s.cfg.loggedEffort();
        const fast = if (s.fastRequested()) " · Fast" else "";
        const vaxis = @import("vaxis");
        if (s.context > 0) {
            const line = std.fmt.bufPrint(&text.status, "{s}{s} · {s} · context {d}%", .{ s.cfg.model, fast, effort, s.context * 100 / @max(s.cfg.context_window, 1) }) catch "";
            if (line.len > 0 and vaxis.gwidth.gwidth(line, .unicode) <= width) return line;
        }
        const line = std.fmt.bufPrint(&text.status, "{s}{s} · {s}", .{ s.cfg.model, fast, effort }) catch "";
        if (line.len > 0 and vaxis.gwidth.gwidth(line, .unicode) <= width) return line;
        if (effort.len > 0 and vaxis.gwidth.gwidth(effort, .unicode) <= width) return effort;
        return if (fast.len > 0 and width >= 4) "Fast" else "";
    }
};

pub fn codexUsageText(buf: []u8, usage: CodexUsage) ![]const u8 {
    var out: std.Io.Writer = .fixed(buf);
    for (usage, 0..) |window, index| {
        const limit = window orelse continue;
        if (out.end != 0) try out.writeByte('\n');
        switch (limit.limit_window_seconds orelse 0) {
            0 => try out.print("Codex {s} limit", .{if (index == 0) "primary" else "secondary"}),
            std.time.s_per_week => try out.writeAll("Codex weekly limit"),
            else => |seconds| try out.print("Codex {f} limit", .{std.Io.Duration.fromSeconds(seconds)}),
        }
        const remaining = limit.remaining();
        const bar_cells = 10;
        const filled = switch (remaining) {
            0 => 0,
            100 => bar_cells,
            else => std.math.clamp((remaining + 5) / 10, 1, bar_cells - 1),
        };
        try out.writeAll(" · ");
        for (0..bar_cells) |cell| try out.writeAll(if (cell < filled) "█" else "░");
        try out.print(" {d}% left", .{remaining});
        if (limit.reset_at) |reset_at| {
            if (reset_at == 0) continue;
            const reset: std.time.epoch.EpochSeconds = .{ .secs = reset_at };
            const year_day = reset.getEpochDay().calculateYearDay();
            const date = year_day.calculateMonthDay();
            const time = reset.getDaySeconds();
            try out.print(" · resets {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
                year_day.year, date.month.numeric(), date.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(),
            });
        }
    }
    return out.buffered();
}

pub fn retryReason(reason: []const u8) []const u8 {
    if (std.mem.indexOf(u8, reason, "rate_limit") != null or std.mem.indexOf(u8, reason, "429") != null) return "rate limit";
    if (std.mem.indexOf(u8, reason, "server_error") != null or std.mem.indexOf(u8, reason, "500") != null) return "provider error";
    if (std.mem.indexOf(u8, reason, "Timeout") != null or std.mem.indexOf(u8, reason, "timed out") != null) return "connection timed out";
    if (std.mem.indexOf(u8, reason, "IncompleteResponse") != null) return "response interrupted";
    const line = reason[0 .. std.mem.indexOfAny(u8, reason, "\r\n") orelse reason.len];
    return @import("transcript/label.zig").promptPrefix(line);
}

test "Codex usage shows remaining bars, percentages, and reset times in UTC" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Codex 5h limit · ██████░░░░ 58% left · resets 2023-11-14 22:13 UTC\nCodex weekly limit · ░░░░░░░░░░ 0% left",
        try codexUsageText(&buf, .{
            .{ .used_percent = 42, .limit_window_seconds = 18000, .reset_at = 1700000000 },
            .{ .used_percent = 100, .limit_window_seconds = 604800 },
        }),
    );
    try std.testing.expectEqualStrings("Codex secondary limit · ██████████ 100% left", try codexUsageText(&buf, .{ null, .{ .used_percent = 0 } }));
    try std.testing.expectEqualStrings(
        "Codex primary limit · █░░░░░░░░░ 1% left\nCodex secondary limit · █████████░ 99% left",
        try codexUsageText(&buf, .{ .{ .used_percent = 99 }, .{ .used_percent = 1 } }),
    );
}

test "activity is optional and footer shows latest reported usage" {
    var text: Text = .{};
    const cfg: provider.Config = .{ .base_url = "", .api_key = "", .model = "m", .context_window = 1000 };
    try std.testing.expectEqualStrings("", text.format(.{ .cfg = cfg }, false));
    try std.testing.expectEqualStrings("", text.format(.{ .cfg = cfg }, true));
    try std.testing.expectEqualStrings("⠙ Running Run · turn <1s · copied 3 chars", text.format(.{ .cfg = cfg, .busy = .{ .phase = .running, .ms = 150 }, .notice = "copied 3 chars" }, false));
    const line = text.footer(.{ .cfg = cfg, .context = 250, .steps = 2, .usage = .{ .prompt_tokens = 1_800_000, .prompt_cache_hit_tokens = 1_692_000, .completion_tokens = 18_000 } }, 200);
    try std.testing.expectEqualStrings("m · default · context 25%", line);
    const busy = text.footer(.{ .cfg = cfg, .context = 400, .steps = 1, .usage = .{ .prompt_tokens = 1200, .completion_tokens = 50, .prompt_cache_hit_tokens = 600 }, .busy = .{ .phase = .running, .ms = 100 } }, 200);
    try std.testing.expectEqualStrings("m · default · context 40%", busy);
}

test "background task count remains visible during model work" {
    const t = std.testing;
    var text: Text = .{};
    const s: Status = .{ .cfg = .{ .base_url = "", .api_key = "", .model = "m" }, .busy = .{ .phase = .thinking, .ms = 0 }, .background_count = 2 };
    try t.expectEqualStrings("⠋ Waiting for model · turn <1s · 2 background tasks", text.format(s, false));
    try t.expectEqualStrings("m · default", text.footer(s, 200));
    try t.expectEqualStrings("2 background tasks", text.format(.{ .cfg = s.cfg, .background_count = 2 }, false));
}

test "only content advances progress; stage changes preserve Turn duration" {
    const t = std.testing;
    var activity = Activity.start(t.io, .thinking);
    const start = activity.since;
    const later = start.addDuration(.{ .raw = .fromMilliseconds(45000), .clock = .awake });
    activity.modelActivity(.started, later);
    activity.modelActivity(.finished, later);
    try t.expectEqual(@as(u64, 45000), activity.labelAt(later).quiet_ms);
    activity.modelActivity(.script, later);
    try t.expectEqual(@as(u64, 0), activity.labelAt(later).quiet_ms);
    activity.set(t.io, .running);
    try t.expectEqual(@as(u64, 45000), activity.labelAt(later).turn_ms);
    activity.modelActivity(.waiting, later);
    try t.expectEqualDeep(later, activity.last_progress);
    var text: Text = .{};
    const cfg: provider.Config = .{ .base_url = "", .api_key = "", .model = "m" };
    const s: Status = .{ .cfg = cfg, .detail = "r3 · 32s", .busy = .{ .phase = .waiting, .ms = 0, .turn_ms = 574000, .quiet_ms = 30000 } };
    try t.expectEqualStrings("⠋ Waiting for r3 · 32s · turn 9m34s · no progress 30s", text.format(s, false));
    for (0..100) |width| {
        const line = text.formatWidth(s, false, @intCast(width));
        try t.expect(@import("vaxis").gwidth.gwidth(line, .unicode) <= width);
        try t.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    }
}

test "footer shows effective effort before usage is available" {
    var text: Text = .{};
    const cfg: provider.Config = .{ .base_url = "", .api_key = "", .model = "m", .context_window = 1000 };
    try std.testing.expectEqualStrings("m · default", text.footer(.{ .cfg = cfg }, 200));
    try std.testing.expectEqualStrings("m · default · context 25%", text.footer(.{ .cfg = cfg, .context = 250 }, 200));
    try std.testing.expectEqualStrings("default", text.footer(.{ .cfg = cfg, .context = 250 }, 7));
    var active = cfg;
    try active.setEffort("high");
    try std.testing.expectEqualStrings("m · high", text.footer(.{ .cfg = active }, 200));
    try std.testing.expectEqualStrings("high", text.footer(.{ .cfg = active }, 4));
    try active.setEffort("off");
    try std.testing.expectEqualStrings("m · off", text.footer(.{ .cfg = active }, 200));
    try std.testing.expectEqualStrings("", text.footer(.{ .cfg = active }, 2));
}

test "retry line names the next attempt and a concise cause" {
    var text: Text = .{};
    const s: Status = .{ .cfg = .{ .base_url = "", .api_key = "", .model = "m" }, .detail = "attempt 2/5 · rate limit", .busy = .{ .phase = .retrying, .ms = 0, .turn_ms = 100_000 } };
    try std.testing.expectEqualStrings("⠋ Retrying · attempt 2/5 · rate limit · turn 1m40s", text.format(s, false));
    try std.testing.expectEqualStrings("rate limit", retryReason("Codex stream failed: rate_limit_exceeded: mock error"));
}

test "narrow activity preserves Turn time before long command details" {
    var text: Text = .{};
    const s: Status = .{ .cfg = .{ .base_url = "", .api_key = "", .model = "m" }, .detail = "bash 很长的构建命令很长的构建命令很长的构建命令很长的构建命令", .busy = .{ .phase = .running, .ms = 0, .turn_ms = 100_000 } };
    const line = text.formatWidth(s, false, 60);
    try std.testing.expect(std.mem.endsWith(u8, line, " · turn 1m40s"));
    try std.testing.expect(std.mem.indexOf(u8, line, "…") != null);
    try std.testing.expect(@import("vaxis").gwidth.gwidth(line, .unicode) <= 60);
}

test "reasoning and text phases and attention colors describe known facts" {
    const t = std.testing;
    try t.expectEqual(Phase.reasoning, Activity.deltaPhase(.reasoning));
    try t.expectEqual(Phase.writing, Activity.deltaPhase(.text));
    const cfg: provider.Config = .{ .base_url = "", .api_key = "", .model = "m" };
    var text: Text = .{};
    for (std.enums.values(Phase)) |phase| {
        var s: Status = .{ .cfg = cfg, .busy = .{ .phase = phase, .ms = 0 } };
        try t.expectEqual(phase != .retrying, s.activityStyle().dim);
        s.busy.?.quiet_ms = 30_000;
        try t.expectEqual(@as(u8, 3), s.activityStyle().fg.index);
    }
    for ([_]struct { Phase, []const u8 }{ .{ .reasoning, "Thinking" }, .{ .writing, "Generating response" }, .{ .scripting, "Writing Run" } }) |case| {
        try t.expect(std.mem.indexOf(u8, text.format(.{ .cfg = cfg, .busy = .{ .phase = case[0], .ms = 0 } }, false), case[1]) != null);
    }
    for ([_]u16{ 58, 60, 120, 160 }) |width| {
        for ([_]bool{ false, true }) |new| {
            const line = text.formatWidth(.{ .cfg = cfg, .new_output = new, .detail = "bash a very long command with many arguments that will not fit", .busy = .{ .phase = .running, .ms = 0, .turn_ms = 120000 } }, true, width);
            try t.expect(std.mem.indexOf(u8, line, if (new) "New output below" else "") != null);
            try t.expect(@import("vaxis").gwidth.gwidth(line, .unicode) <= width);
        }
    }
}

test "signed-out footer names no model and a provider step hint joins the activity line" {
    const t = std.testing;
    const cfg: provider.Config = .{ .base_url = "", .api_key = "", .model = "gpt-6.1-sol" };
    var text: Text = .{};
    try t.expectEqualStrings("Not signed in", text.footer(.{ .cfg = cfg, .signed_out = true, .context = 10 }, 40));
    try t.expectEqualStrings("gpt-6.1-sol · default", text.footer(.{ .cfg = cfg }, 40));
    try t.expectEqualStrings("Waiting for ChatGPT sign-in", text.format(.{ .cfg = cfg, .hint = "Waiting for ChatGPT sign-in" }, false));
}
