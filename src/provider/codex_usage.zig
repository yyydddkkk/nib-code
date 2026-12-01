const std = @import("std");
const auth = @import("../auth/codex.zig");
const Config = @import("../provider.zig").Config;
const Env = std.process.Environ.Map;

pub const Window = struct {
    used_percent: u32,
    limit_window_seconds: ?u32 = null,
    reset_at: ?u32 = null,

    pub fn remaining(w: Window) u32 {
        return 100 - @min(w.used_percent, 100);
    }
};

pub const Snapshot = [2]?Window;

fn parse(a: std.mem.Allocator, body: []const u8) !Snapshot {
    const Payload = struct {
        rate_limit: ?struct {
            primary_window: ?Window = null,
            secondary_window: ?Window = null,
        } = null,
    };
    const payload = try std.json.parseFromSliceLeaky(Payload, a, body, .{ .ignore_unknown_fields = true });
    const limits = payload.rate_limit orelse return error.NoUsageWindows;
    if (limits.primary_window == null and limits.secondary_window == null) return error.NoUsageWindows;
    return .{ limits.primary_window, limits.secondary_window };
}

pub fn fetch(gpa: std.mem.Allocator, io: std.Io, env: *const Env, cfg: Config) !Snapshot {
    const Outcome = union(enum) { usage: anyerror!Snapshot, timeout: std.Io.Cancelable!void };
    var buffer: [2]Outcome = undefined;
    var select = std.Io.Select(Outcome).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.usage, request, .{ gpa, io, env, cfg });
    try select.concurrent(.timeout, std.Io.Clock.Duration.sleep, .{ .{ .raw = .fromSeconds(5), .clock = .awake }, io });
    return switch (try select.await()) {
        .usage => |usage| usage,
        .timeout => |timer| blk: {
            try timer;
            break :blk error.Timeout;
        },
    };
}

fn request(gpa: std.mem.Allocator, io: std.Io, env: *const Env, cfg: Config) anyerror!Snapshot {
    var login = try auth.load(gpa, io, .{ .nib_home = cfg.nib_home, .codex_home = cfg.codex_home });
    defer login.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    try client.initDefaultProxies(a, env);
    const url = try std.fmt.allocPrint(a, "{s}/wham/usage", .{std.mem.trimEnd(u8, cfg.base_url, "/")});
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{login.access_token});
    var body: std.Io.Writer = .fixed(try a.alloc(u8, 64 * 1024));
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .redirect_behavior = .unhandled,
        .headers = .{ .authorization = .{ .override = bearer } },
        .extra_headers = &.{
            .{ .name = "chatgpt-account-id", .value = login.account_id },
            .{ .name = "accept", .value = "application/json" },
            .{ .name = "originator", .value = "nib" },
        },
        .response_writer = &body,
    });
    if (result.status.class() != .success) return error.UsageRejected;
    return parse(a, body.buffered());
}

test "Codex usage parses both windows and bounds remaining percentages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limits = try parse(a,
        \\{"plan_type":"plus","rate_limit":{"allowed":false,"primary_window":{"used_percent":42,"limit_window_seconds":18000,"reset_at":1700000000,"reset_after_seconds":600},"secondary_window":{"used_percent":110,"limit_window_seconds":604800}}}
    );
    try std.testing.expectEqual(@as(u32, 58), limits[0].?.remaining());
    try std.testing.expectEqual(@as(?u32, 18000), limits[0].?.limit_window_seconds);
    try std.testing.expectEqual(@as(?u32, 1700000000), limits[0].?.reset_at);
    try std.testing.expectEqual(@as(u32, 0), limits[1].?.remaining());
    try std.testing.expectEqual(@as(?u32, 604800), limits[1].?.limit_window_seconds);
    try std.testing.expectEqual(@as(?u32, null), limits[1].?.reset_at);
}

test "Codex usage omits absent windows instead of inventing allowance" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limits = try parse(a, "{\"rate_limit\":{\"primary_window\":null,\"secondary_window\":{\"used_percent\":0}}}");
    try std.testing.expect(limits[0] == null);
    try std.testing.expectEqual(@as(u32, 100), limits[1].?.remaining());
    for ([_][]const u8{ "{}", "{\"rate_limit\":null}", "{\"rate_limit\":{}}" }) |body| {
        try std.testing.expectError(error.NoUsageWindows, parse(a, body));
    }
}
