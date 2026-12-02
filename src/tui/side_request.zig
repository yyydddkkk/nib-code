const std = @import("std");
const vaxis = @import("vaxis");
const provider = @import("../provider.zig");
const Event = @import("../tui.zig").Event;

const Job = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    loop: *vaxis.Loop(Event),
    cfg: provider.Config,
    question: []const u8,
    cache_key: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    joined: bool = false,
    result: union(enum) { answer: []const u8, failure: []const u8 } = undefined,

    fn run(job: *Job) void {
        job.result = if (job.request()) |answer| .{ .answer = answer } else |err| .{ .failure = @errorName(err) };
        job.loop.postEvent(.side_done) catch {};
    }

    fn request(job: *Job) ![]const u8 {
        const gpa = job.arena.child_allocator;
        var client: std.http.Client = .{ .allocator = gpa, .io = job.io };
        defer client.deinit();
        var detail: ?[]u8 = null;
        defer if (detail) |text| gpa.free(text);
        var attempts: u32 = 0;
        const messages = [_]provider.Message{.{ .role = "user", .content = job.question }};
        const reply = try provider.complete(gpa, job.arena.allocator(), &client, job.cfg, job.cache_key, &messages, "[]", job.cfg.sessionMaxTokens(), .{
            .ctx = job,
            .onDelta = discardDelta,
            .replay_safe = true,
        }, &job.cancel, &detail, &attempts, null);
        if (reply.tool_calls.len > 0) return error.UnexpectedToolCall;
        if (std.mem.trim(u8, reply.text, &std.ascii.whitespace).len == 0) return error.EmptyReply;
        return reply.text;
    }

    fn discardDelta(_: *anyopaque, _: provider.Kind, _: []const u8) !void {}

    fn join(job: *Job) void {
        if (job.joined) return;
        job.thread.join();
        job.joined = true;
    }

    fn destroy(job: *Job) void {
        const gpa = job.arena.child_allocator;
        job.arena.deinit();
        gpa.destroy(job);
    }
};

pub const State = struct {
    job: ?*Job = null,
    visible: bool = false,
    top: u16 = 0,
    scroll: i32 = 0,

    pub fn start(s: *State, gpa: std.mem.Allocator, io: std.Io, loop: *vaxis.Loop(Event), cfg: provider.Config, id: []const u8, question: []const u8) !void {
        if (s.job != null) return error.SideRequestBusy;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .arena = .init(gpa), .io = io, .loop = loop, .cfg = cfg, .question = undefined, .cache_key = undefined };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.question = try a.dupe(u8, question);
        job.cache_key = try std.fmt.allocPrint(a, "{s}:btw", .{id});
        job.cfg.prompt_cache_key = job.cache_key;
        job.cfg.output_schema = null;
        // The provider may still be unwinding after the UI switches models or Sessions.
        inline for (.{ "base_url", "api_key", "model" }) |field| {
            @field(job.cfg, field) = try a.dupe(u8, @field(cfg, field));
        }
        inline for (.{ "custom_provider", "api_key_env", "nib_home", "codex_home", "auth_issuer", "reasoning_effort" }) |field| {
            @field(job.cfg, field) = if (@field(cfg, field)) |value| try a.dupe(u8, value) else null;
        }
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        s.* = .{ .job = job, .visible = true };
    }

    pub fn complete(s: *State) void {
        const job = s.job orelse return;
        job.join();
        if (!s.visible) s.deinit();
    }

    pub fn dismiss(s: *State) void {
        const job = s.job orelse return;
        s.visible = false;
        if (job.joined) s.deinit() else job.cancel.store(true, .release);
    }

    pub fn deinit(s: *State) void {
        if (s.job) |job| {
            job.cancel.store(true, .release);
            job.join();
            job.destroy();
        }
        s.* = .{};
    }

    pub fn rows(s: *const State, height: u16) u16 {
        return if (s.visible) @min(height, @max(3, height / 2)) else 0;
    }

    pub fn draw(s: *State, panel: vaxis.Window, code_bg: vaxis.Color) void {
        if (!s.visible or panel.width == 0 or panel.height == 0) return;
        const job = s.job.?;
        panel.clear();
        const pad: u16 = if (panel.width >= 8) 1 else 0;
        const win = panel.child(.{ .x_off = pad, .width = panel.width - 2 * pad });
        const title = if (!job.joined) "Side request · Waiting for model" else switch (job.result) {
            .answer => "Side request",
            .failure => "Side request failed",
        };
        printLabel(win, 0, title, .{ .bold = true });
        if (win.height >= 5) printLabel(win, 1, job.question, .{ .dim = true });
        if (win.height < 2) return;
        for (0..panel.width) |col| panel.writeCell(@intCast(col), panel.height - 1, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = .{ .dim = true } });
        const body_row: u16 = if (win.height >= 5) 2 else 1;
        const body = win.child(.{ .y_off = body_row, .height = win.height - body_row - 1 });
        if (!job.joined or body.height == 0) return;
        const text, const tint = switch (job.result) {
            .answer => |answer| .{ answer, code_bg },
            .failure => |failure| .{ failure, .default },
        };
        const markdown = @import("markdown.zig");
        const theme: markdown.Theme = .{ .tint = tint };
        var measure = body;
        measure.height = std.math.maxInt(u16);
        const total = markdown.print(measure, text, theme, false);
        s.top = @intCast(std.math.clamp(@as(i64, s.top) + s.scroll, 0, total -| body.height));
        s.scroll = 0;
        _ = markdown.print(body.child(.{ .y_off = -@as(i17, s.top) }), text, theme, true);
    }
};

fn printLabel(win: vaxis.Window, row: u16, label: []const u8, style: vaxis.Style) void {
    const line = win.child(.{ .y_off = row, .height = 1 });
    const fitted = @import("format.zig").fit(std.mem.sliceTo(label, '\n'), line.width);
    _ = line.print(&.{ .{ .text = fitted.text, .style = style }, .{ .text = fitted.suffix, .style = style } }, .{ .wrap = .none });
}
