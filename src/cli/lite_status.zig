const std = @import("std");
const Config = @import("../provider.zig").Config;
const config = @import("../config.zig");
const auth = @import("../auth.zig");
const fingerprint_len = @import("lite.zig").fingerprint_len;

const Fast = enum {
    not_supported,
    off,
    requested,

    fn resolve(cfg: Config) Fast {
        if (!cfg.supportsCodexFast()) return .not_supported;
        return if (cfg.codexServiceTier() != null) .requested else .off;
    }

    fn label(value: Fast) []const u8 {
        return switch (value) {
            .not_supported => "not supported",
            .off => "off",
            .requested => "requested (priority)",
        };
    }
};

pub fn show(init: std.process.Init, output: *std.Io.Writer, detail: *?[]u8) !void {
    const a = init.arena.allocator();
    const home = try config.home(a, init.environ_map);
    var config_detail: ?[]u8 = null;
    const cfg = config.load(a, init.io, init.environ_map, home, &config_detail) catch |err| {
        if (config_detail) |message| detail.* = try init.gpa.dupe(u8, message);
        return err;
    };
    try output.writeAll("Provider: ");
    try writeLabel(output, cfg.name());
    try output.writeAll("\nModel: ");
    try writeLabel(output, cfg.model);
    try output.print("\nEffort: {s}\nFast: {s}\n", .{ cfg.loggedEffort(), Fast.resolve(cfg).label() });
    if (!auth.current(a, init.io, cfg).available()) try output.writeAll("Sign-in required · run nib login\n");
    try output.flush();
}

pub fn announce(cfg: Config, previous: []const u8, output: *std.Io.Writer) ![fingerprint_len]u8 {
    const effort = cfg.loggedEffort();
    const fast = Fast.resolve(cfg);
    var hash = std.hash.Wyhash.init(0);
    for ([_][]const u8{ @tagName(cfg.provider), cfg.name(), cfg.model, effort, @tagName(fast) }) |part| {
        hash.update(part);
        hash.update("\x00");
    }
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, hash.final(), .little);
    const fingerprint = std.fmt.bytesToHex(bytes, .lower);
    if (!std.mem.eql(u8, previous, &fingerprint)) {
        try writeLabel(output, cfg.name());
        try output.writeAll(" · ");
        try writeLabel(output, cfg.model);
        try output.print(" · effort {s}{s}\n", .{ effort, if (fast == .requested) " · Fast requested" else "" });
        try output.flush();
    }
    return fingerprint;
}

fn writeLabel(output: *std.Io.Writer, label: []const u8) !void {
    var start: usize = 0;
    for (label, 0..) |byte, i| {
        if (byte >= 0x20 and byte != 0x7f) continue;
        try output.writeAll(label[start..i]);
        try output.print("\\x{x:0>2}", .{byte});
        start = i + 1;
    }
    try output.writeAll(label[start..]);
}

test "Fast reports configuration, not provider confirmation" {
    const t = std.testing;
    var cfg: Config = .{ .provider = .codex, .model = "gpt-6.2-sol", .base_url = "", .api_key = "" };
    try t.expectEqual(Fast.off, Fast.resolve(cfg));
    cfg.codex_fast = true;
    try t.expectEqual(Fast.requested, Fast.resolve(cfg));
    cfg.model = "not-in-catalog";
    try t.expectEqual(Fast.not_supported, Fast.resolve(cfg));
    cfg.provider = .openai;
    cfg.model = "gpt-6.2-sol";
    try t.expectEqual(Fast.not_supported, Fast.resolve(cfg));
}

test "model announcement only repeats on changes" {
    const t = std.testing;
    var cfg: Config = .{ .provider = .codex, .model = "gpt-6.2-sol", .base_url = "", .api_key = "", .reasoning_effort = "medium" };
    var output: std.Io.Writer.Allocating = .init(t.allocator);
    defer output.deinit();
    const first = try announce(cfg, "", &output.writer);
    try t.expectEqualStrings("codex · gpt-6.2-sol · effort medium\n", output.written());
    output.clearRetainingCapacity();
    try t.expectEqual(first, try announce(cfg, &first, &output.writer));
    try t.expectEqualStrings("", output.written());
    cfg.codex_fast = true;
    const changed = try announce(cfg, &first, &output.writer);
    try t.expect(!std.mem.eql(u8, &first, &changed));
    try t.expectEqualStrings("codex · gpt-6.2-sol · effort medium · Fast requested\n", output.written());
    output.clearRetainingCapacity();
    cfg.reasoning_effort = "high";
    _ = try announce(cfg, &changed, &output.writer);
    try t.expectEqualStrings("codex · gpt-6.2-sol · effort high · Fast requested\n", output.written());
}
