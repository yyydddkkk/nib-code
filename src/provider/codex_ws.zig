const std = @import("std");
const websocket = @import("websocket.zig");

pub const Info = struct {
    transport: enum { sse, websocket } = .sse,
    incremental: bool = false,
    input_items: usize = 0,
    input_bytes: usize = 0,
    fallback_reason: ?[]const u8 = null,
    fallback_at: ?i64 = null,
    fallback_detail: ?[]const u8 = null,
    full_reason: ?[]const u8 = null,
    mismatch_index: ?usize = null,
};

pub const State = struct {
    reused: bool = false,
    stale_socket: bool = false,
    socket: ?websocket.Connection = null,
    scope: ?[32]u8 = null,
    previous_id: ?[]u8 = null,
    properties: ?[]u8 = null,
    baseline: ?Baseline = null,
    degraded: ?[]const u8 = null,
    degraded_at: ?i64 = null,
    reset_reason: []const u8 = "first_request",
    last: Info = .{},

    pub fn reset(s: *State, gpa: std.mem.Allocator) void {
        if (s.socket) |*socket| socket.close(gpa);
        s.socket = null;
        s.scope = null;
        s.clearPrevious(gpa);
    }

    pub fn clearPrevious(s: *State, gpa: std.mem.Allocator) void {
        if (s.previous_id) |v| gpa.free(v);
        if (s.properties) |v| gpa.free(v);
        if (s.baseline) |v| v.deinit(gpa);
        s.previous_id = null;
        s.properties = null;
        s.baseline = null;
    }

    pub fn degrade(s: *State, gpa: std.mem.Allocator, reason: []const u8) void {
        s.reset(gpa);
        s.degraded = reason;
        s.last = .{ .fallback_reason = reason };
    }

    pub fn payload(s: *State, a: std.mem.Allocator, gpa: std.mem.Allocator, request: Request, force_full: bool) !FrameParts {
        var input = request.input[1 .. request.input.len - 1];
        var previous_id: ?[]const u8 = null;
        var reason: ?[]const u8 = if (force_full) "previous_response_not_found" else s.reset_reason;
        var mismatch: ?usize = null;
        var count: ?usize = null;
        if (!force_full and s.socket != null and s.previous_id != null and s.properties != null and s.baseline != null and std.mem.eql(u8, request.properties, s.properties.?)) {
            switch (try matchPrefix(gpa, request.input, s.baseline.?)) {
                .matched => |tail| {
                    input = tail.bytes;
                    count = tail.count;
                    previous_id = s.previous_id;
                    reason = null;
                },
                .mismatch => |index| {
                    mismatch = index;
                    reason = "input_prefix_mismatch";
                },
            }
        } else if (!force_full and s.previous_id != null) {
            reason = if (s.socket == null) "reconnect" else "properties_changed";
            if (s.properties) |old| {
                const previous = try std.json.parseFromSliceLeaky(std.json.Value, a, old, .{});
                const current = try std.json.parseFromSliceLeaky(std.json.Value, a, request.properties, .{});
                const old_reasoning = previous.object.get("reasoning");
                const new_reasoning = current.object.get("reasoning");
                if ((old_reasoning == null) != (new_reasoning == null) or
                    (old_reasoning != null and !equal(old_reasoning.?, new_reasoning.?))) reason = "effort_changed";
            }
        }
        const input_items = count orelse try countInput(a, request.input);
        const turn_state = if (s.socket) |socket| socket.turn_state else null;
        const frame = try makeFrame(a, request.properties, input, previous_id, turn_state);
        s.last = .{
            .transport = .websocket,
            .incremental = previous_id != null,
            .input_items = input_items,
            .input_bytes = input.len + 2,
            .fallback_reason = s.last.fallback_reason,
            .fallback_at = s.last.fallback_at,
            .fallback_detail = s.last.fallback_detail,
            .full_reason = reason,
            .mismatch_index = mismatch,
        };
        return frame;
    }

    pub fn remember(s: *State, gpa: std.mem.Allocator, request: Request, id: ?[]const u8, output: []const ?std.json.Value) !void {
        s.clearPrevious(gpa);
        s.reset_reason = "missing_response_id";
        const response_id = id orelse return;
        if (response_id.len == 0) return;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var suffix: std.Io.Writer.Allocating = .init(gpa);
        defer suffix.deinit();
        var separator: []const u8 = if (request.input.len == 2) "" else ",";
        for (output) |maybe| {
            const item = maybe orelse return;
            const normalized = try normalize(scratch.allocator(), item) orelse {
                s.reset_reason = "unsupported_output";
                return;
            };
            suffix.writer.print("{s}{f}", .{ separator, std.json.fmt(normalized, .{}) }) catch return error.OutOfMemory;
            separator = ",";
            _ = scratch.reset(.retain_capacity);
        }
        const properties = try gpa.dupe(u8, request.properties);
        errdefer gpa.free(properties);
        const baseline = try Baseline.init(gpa, request, suffix.written());
        errdefer baseline.deinit(gpa);
        s.previous_id = try gpa.dupe(u8, response_id);
        s.properties = properties;
        s.baseline = baseline;
    }
};

pub const Request = struct {
    // Compact JSON from the Responses encoder. Properties is the ordered object without input.
    properties: []const u8,
    input: []const u8,
    sources: []const Source = &.{},
};

pub const Source = struct {
    offset: usize,
    bytes: []const u8,
};

const Baseline = struct {
    owned: []const u8,
    // Each source replaces the null token at its offset in owned JSON.
    sources: []const Source = &.{},

    fn init(gpa: std.mem.Allocator, request: Request, suffix: []const u8) !Baseline {
        if (request.sources.len == 0)
            return .{ .owned = try std.mem.concat(gpa, u8, &.{ request.input[0 .. request.input.len - 1], suffix, "]" }) };

        var size = request.input.len + suffix.len;
        for (request.sources) |src| size -= src.bytes.len - "null".len;
        const owned = try gpa.alloc(u8, size);
        errdefer gpa.free(owned);
        const sources = try gpa.alloc(Source, request.sources.len);
        var cursor: usize = 0;
        var writer: std.Io.Writer = .fixed(owned);
        for (request.sources, sources) |src, *stored| {
            writer.writeAll(request.input[cursor..src.offset]) catch unreachable;
            stored.* = .{ .offset = writer.end, .bytes = src.bytes };
            writer.writeAll("null") catch unreachable;
            cursor = src.offset + src.bytes.len;
        }
        writer.writeAll(request.input[cursor .. request.input.len - 1]) catch unreachable;
        writer.writeAll(suffix) catch unreachable;
        writer.writeByte(']') catch unreachable;
        return .{ .owned = owned, .sources = sources };
    }

    fn deinit(b: Baseline, gpa: std.mem.Allocator) void {
        gpa.free(b.sources);
        gpa.free(b.owned);
    }
};

const FrameParts = [7][]const u8;

fn makeFrame(a: std.mem.Allocator, properties: []const u8, input: []const u8, previous_id: ?[]const u8, turn_state: ?[]const u8) !FrameParts {
    const property_bytes = properties[0 .. properties.len - 1];
    const separator: []const u8 = if (property_bytes.len == 1) "" else ",";
    const previous = if (previous_id) |id|
        try std.fmt.allocPrint(a, "{s}\"previous_response_id\":{f},", .{ separator, std.json.fmt(id, .{}) })
    else
        separator;
    const metadata = if (turn_state) |state|
        try std.fmt.allocPrint(a, ",\"client_metadata\":{f}", .{std.json.fmt(.{ .@"x-codex-turn-state" = state }, .{})})
    else
        "";
    return .{ property_bytes, previous, "\"input\":[", input, "],\"type\":\"response.create\"", metadata, "}" };
}

fn countInput(a: std.mem.Allocator, input: []const u8) !usize {
    var scanner: std.json.Scanner = .initCompleteInput(a, input);
    defer scanner.deinit();
    if (try scanner.next() != .array_begin) return error.InvalidResponse;
    return countRemaining(&scanner);
}

fn countRemaining(scanner: *std.json.Scanner) !usize {
    var count: usize = 0;
    while (try scanner.peekNextTokenType() != .array_end) : (count += 1) try scanner.skipValue();
    return count;
}

const PrefixMatch = union(enum) {
    matched: struct { bytes: []const u8, count: usize },
    mismatch: usize,
};

fn matchPrefix(gpa: std.mem.Allocator, input: []const u8, baseline: Baseline) !PrefixMatch {
    var old: std.json.Scanner = .initCompleteInput(gpa, baseline.owned);
    defer old.deinit();
    var current: std.json.Scanner = .initCompleteInput(gpa, input);
    defer current.deinit();
    if (try old.next() != .array_begin or try current.next() != .array_begin) return error.InvalidResponse;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var i: usize = 0;
    var sources = baseline.sources;
    while (try old.peekNextTokenType() != .array_end) : (i += 1) {
        if (try current.peekNextTokenType() == .array_end) return .{ .mismatch = i };
        if (sources.len > 0 and old.cursor == sources[0].offset) {
            const src = sources[0].bytes;
            sources = sources[1..];
            _ = try old.next();
            const start = current.cursor;
            try current.skipValue();
            const next_bytes = input[start..current.cursor];
            if (!std.mem.eql(u8, src, next_bytes)) {
                const previous = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), src, .{});
                const next = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), next_bytes, .{});
                if (!equal(previous, next)) return .{ .mismatch = i };
            }
        } else {
            const previous = try std.json.Value.jsonParse(scratch.allocator(), &old, .{ .max_value_len = baseline.owned.len });
            const next = try std.json.Value.jsonParse(scratch.allocator(), &current, .{ .max_value_len = input.len });
            if (!equal(previous, next)) return .{ .mismatch = i };
        }
        _ = scratch.reset(.retain_capacity);
    }
    _ = try old.next();
    if (try old.next() != .end_of_document) return error.InvalidResponse;
    _ = try current.peekNextTokenType();
    const tail = current.cursor;
    const count = try countRemaining(&current);
    return .{ .matched = .{ .bytes = input[tail..current.cursor], .count = count } };
}

fn extends(input: []const std.json.Value, baseline: []const std.json.Value) bool {
    if (input.len < baseline.len) return false;
    for (baseline, input[0..baseline.len]) |old, current| if (!equal(old, current)) return false;
    return true;
}

fn equal(a: std.json.Value, b: std.json.Value) bool {
    if (@as(std.meta.Tag(std.json.Value), a) != @as(std.meta.Tag(std.json.Value), b)) return false;
    return switch (a) {
        .null => true,
        .bool => a.bool == b.bool,
        .integer => a.integer == b.integer,
        .float => a.float == b.float,
        .number_string => std.mem.eql(u8, a.number_string, b.number_string),
        .string => std.mem.eql(u8, a.string, b.string),
        .array => a.array.items.len == b.array.items.len and extends(a.array.items, b.array.items),
        .object => blk: {
            if (a.object.count() != b.object.count()) break :blk false;
            var it = a.object.iterator();
            while (it.next()) |entry| if (!equal(entry.value_ptr.*, b.object.get(entry.key_ptr.*) orelse break :blk false)) break :blk false;
            break :blk true;
        },
    };
}

pub fn normalize(a: std.mem.Allocator, item: std.json.Value) !?std.json.Value {
    if (item != .object) return null;
    const kind = item.object.get("type") orelse return null;
    if (kind != .string) return null;
    if (std.mem.eql(u8, kind.string, "reasoning")) return item;
    var object: std.json.ObjectMap = .empty;
    if (std.mem.eql(u8, kind.string, "function_call") or std.mem.eql(u8, kind.string, "custom_tool_call")) {
        for ([_][]const u8{ "type", "call_id", "name" }) |key| try object.put(a, key, item.object.get(key) orelse return null);
        const key: []const u8 = if (std.mem.eql(u8, kind.string, "function_call")) "arguments" else "input";
        try object.put(a, key, item.object.get(key) orelse return null);
    } else if (std.mem.eql(u8, kind.string, "message")) {
        const content = item.object.get("content") orelse return null;
        if (content != .array) return null;
        var text: std.Io.Writer.Allocating = .init(a);
        for (content.array.items) |part| {
            if (part != .object) return null;
            const part_type = part.object.get("type") orelse return null;
            if (part_type != .string) return null;
            const key: []const u8 = if (std.mem.eql(u8, part_type.string, "output_text")) "text" else if (std.mem.eql(u8, part_type.string, "refusal")) "refusal" else return null;
            const value = part.object.get(key) orelse return null;
            if (value != .string) return null;
            try text.writer.writeAll(value.string);
        }
        try object.put(a, "role", item.object.get("role") orelse return null);
        try object.put(a, "content", .{ .string = text.written() });
        if (item.object.get("phase")) |phase| if (phase != .null) {
            try object.put(a, "phase", phase);
        };
    } else return null;
    return .{ .object = object };
}

fn testPayload(state: *State, a: std.mem.Allocator, gpa: std.mem.Allocator, request: Request, force_full: bool) ![]const u8 {
    const parts = try state.payload(a, gpa, request, force_full);
    return std.mem.concat(a, u8, &parts);
}

test "saved prefix compares borrowed objects and preserves raw fallback" {
    const t = std.testing;
    const shared = "{\"type\":\"reasoning\",\"encrypted_content\":\"the same opaque value already in history\"}";
    const input = "[null," ++ shared ++ ",null]";
    var state: State = .{};
    defer state.clearPrevious(t.allocator);
    try state.remember(t.allocator, .{
        .input = input,
        .properties = "{}",
        .sources = &.{.{ .offset = "[null,".len, .bytes = shared }},
    }, "r1", &.{});
    try t.expectEqualStrings("[null,null,null]", state.baseline.?.owned);
    try t.expectEqual(@as(usize, 1), state.baseline.?.sources.len);
    state.socket = .{ .connection = undefined };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const next = "[null,{\"encrypted_content\":\"the same opaque value already in history\",\"type\":\"reasoning\"},null,42]";
    try t.expectEqualStrings("{\"previous_response_id\":\"r1\",\"input\":[42],\"type\":\"response.create\"}", try testPayload(&state, a, t.allocator, .{ .input = next, .properties = "{}" }, false));
    const mismatch = "[null,null,null,42]";
    try t.expectEqualStrings("{\"input\":" ++ mismatch ++ ",\"type\":\"response.create\"}", try testPayload(&state, a, t.allocator, .{ .input = mismatch, .properties = "{}" }, false));
    try t.expectEqual(@as(?usize, 1), state.last.mismatch_index);
}

test "prefix matching handles nested structural equality and returns the serialized tail" {
    const t = std.testing;
    const input =
        \\[{"a":{"p":[1,"你好"]},"b":true},{"v":2.5},null,["tail"]]
    ;
    const prefix =
        \\[{"b":true,"a":{"p":[1,"\u4f60\u597d"]}},{"v":2.5}]
    ;
    for ([_][]const u8{ "[]", prefix, input }, [_]usize{ 4, 2, 0 }) |old, expected| {
        const result = (try matchPrefix(t.allocator, input, .{ .owned = old })).matched;
        try t.expectEqual(expected, result.count);
        try t.expectEqualStrings(switch (expected) {
            4 => input[1 .. input.len - 1],
            2 => "null,[\"tail\"]",
            else => "",
        }, result.bytes);
    }
    try t.expectEqual(PrefixMatch{ .mismatch = 1 }, try matchPrefix(t.allocator, "[{\"b\":true,\"a\":{\"p\":[1,\"你好\"]}}]", .{ .owned = prefix }));
    try t.expectEqual(PrefixMatch{ .mismatch = 1 }, try matchPrefix(t.allocator, input, .{ .owned =
        \\[{"b":true,"a":{"p":[1,"你好"]}},{"v":2},null]
    }));
    try t.expectError(error.UnexpectedEndOfInput, matchPrefix(t.allocator, input, .{ .owned = "[" }));
}

test "payload counts the serialized input and preserves field order" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: State = .{ .socket = .{ .connection = undefined, .turn_state = @constCast("mock-turn") } };
    for ([_][]const u8{
        "[]",
        "[{\"role\":\"user\",\"content\":\"你好\\n\\\"quoted\\\"\"}]",
    }) |input| {
        const request: Request = .{ .properties = "{\"model\":\"m\",\"store\":false}", .input = input };
        const expected = try std.fmt.allocPrint(a, "{{\"model\":\"m\",\"store\":false,\"input\":{s},\"type\":\"response.create\",\"client_metadata\":{{\"x-codex-turn-state\":\"mock-turn\"}}}}", .{input});
        try t.expectEqualStrings(expected, try testPayload(&s, a, t.allocator, request, false));
        try t.expectEqual(input.len, s.last.input_bytes);
    }
}

test "continuation requires live connection, same properties and input plus output prefix" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: State = .{};
    defer s.clearPrevious(t.allocator);
    const body: Request = .{ .properties = "{\"model\":\"m\"}", .input = "[{\"role\":\"user\",\"content\":\"hi\"}]" };
    const item = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"message\",\"role\":\"assistant\",\"id\":\"msg1\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}", .{});
    try s.remember(t.allocator, body, "resp1", &.{item});
    s.socket = .{ .connection = undefined };
    const next: Request = .{ .properties = body.properties, .input = "[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"hello\"},{\"role\":\"user\",\"content\":\"next\"}]" };
    const delta = try std.json.parseFromSliceLeaky(std.json.Value, a, try testPayload(&s, a, t.allocator, next, false), .{});
    try t.expect(s.last.incremental and s.last.input_items == 1);
    try t.expectEqualStrings("resp1", delta.object.get("previous_response_id").?.string);
    try t.expectEqualStrings("[{\"role\":\"user\",\"content\":\"next\"}]", try std.json.Stringify.valueAlloc(a, delta.object.get("input").?, .{}));
    try t.expectEqual("[{\"role\":\"user\",\"content\":\"next\"}]".len, s.last.input_bytes);
    _ = try testPayload(&s, a, t.allocator, next, true);
    try t.expect(!s.last.incremental and s.last.input_items == 3);
    _ = try testPayload(&s, a, t.allocator, body, false);
    try t.expect(!s.last.incremental);
    try t.expectEqualStrings("input_prefix_mismatch", s.last.full_reason.?);
    try t.expectEqual(@as(?usize, 1), s.last.mismatch_index);
    _ = try testPayload(&s, a, t.allocator, .{ .properties = "{\"model\":\"other\"}", .input = "[]" }, false);
    try t.expect(!s.last.incremental);
    for ([_][]const u8{ "instructions", "tools", "reasoning", "text" }) |key| {
        const properties = try std.fmt.allocPrint(a, "{{\"model\":\"m\",\"{s}\":\"changed\"}}", .{key});
        _ = try testPayload(&s, a, t.allocator, .{ .properties = properties, .input = next.input }, false);
        try t.expect(!s.last.incremental);
        try t.expectEqualStrings(if (std.mem.eql(u8, key, "reasoning")) "effort_changed" else "properties_changed", s.last.full_reason.?);
    }
    s.socket = null;
    _ = try testPayload(&s, a, t.allocator, next, false);
    try t.expect(!s.last.incremental);
    s.degrade(t.allocator, "WebSocketHandshake");
    try t.expectEqualStrings("WebSocketHandshake", s.degraded.?);
    try t.expect(s.previous_id == null and s.baseline == null and s.last.transport == .sse);
}
