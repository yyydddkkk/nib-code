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
    baseline: ?[]u8 = null,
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
        if (s.baseline) |v| gpa.free(v);
        s.previous_id = null;
        s.properties = null;
        s.baseline = null;
    }

    pub fn degrade(s: *State, gpa: std.mem.Allocator, reason: []const u8) void {
        s.reset(gpa);
        s.degraded = reason;
        s.last = .{ .fallback_reason = reason };
    }

    pub fn payload(s: *State, a: std.mem.Allocator, gpa: std.mem.Allocator, body: []const u8, force_full: bool) ![]const u8 {
        var request = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        const input = request.object.fetchOrderedRemove("input").?.value;
        const properties = try std.json.Stringify.valueAlloc(a, request, .{});
        var start: usize = 0;
        var incremental = false;
        var reason: ?[]const u8 = if (force_full) "previous_response_not_found" else s.reset_reason;
        var mismatch: ?usize = null;
        if (!force_full and s.socket != null and s.previous_id != null and s.properties != null and s.baseline != null and std.mem.eql(u8, properties, s.properties.?)) {
            switch (try matchPrefix(gpa, input.array.items, s.baseline.?)) {
                .matched => |count| {
                    start = count;
                    incremental = true;
                    reason = null;
                    try request.object.put(a, "previous_response_id", .{ .string = s.previous_id.? });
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
                const old_reasoning = previous.object.get("reasoning");
                const new_reasoning = request.object.get("reasoning");
                if ((old_reasoning == null) != (new_reasoning == null) or
                    (old_reasoning != null and !equal(old_reasoning.?, new_reasoning.?))) reason = "effort_changed";
            }
        }
        var delta: std.array_list.Managed(std.json.Value) = .init(a);
        try delta.appendSlice(input.array.items[start..]);
        const value: std.json.Value = .{ .array = delta };
        try request.object.put(a, "input", value);
        try request.object.put(a, "type", .{ .string = "response.create" });
        if (s.socket) |socket| if (socket.turn_state) |turn_state| {
            var object: std.json.ObjectMap = .empty;
            try object.put(a, "x-codex-turn-state", .{ .string = turn_state });
            try request.object.put(a, "client_metadata", .{ .object = object });
        };
        var frame: std.Io.Writer.Allocating = .init(a);
        defer frame.deinit();
        const input_bytes = writePayload(&frame, request.object) catch return error.OutOfMemory;
        const payload_bytes = try frame.toOwnedSlice();
        s.last = .{
            .transport = .websocket,
            .incremental = incremental,
            .input_items = delta.items.len,
            .input_bytes = input_bytes,
            .fallback_reason = s.last.fallback_reason,
            .fallback_at = s.last.fallback_at,
            .fallback_detail = s.last.fallback_detail,
            .full_reason = reason,
            .mismatch_index = mismatch,
        };
        return payload_bytes;
    }

    pub fn remember(s: *State, gpa: std.mem.Allocator, body: []const u8, id: ?[]const u8, output: []const ?std.json.Value) !void {
        s.clearPrevious(gpa);
        s.reset_reason = "missing_response_id";
        const response_id = id orelse return;
        if (response_id.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var request = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        var input = request.object.fetchOrderedRemove("input").?.value;
        for (output) |maybe| {
            const item = maybe orelse return;
            const normalized = try normalize(a, item) orelse {
                s.reset_reason = "unsupported_output";
                return;
            };
            try input.array.append(normalized);
        }
        const properties = try std.json.Stringify.valueAlloc(gpa, request, .{});
        errdefer gpa.free(properties);
        const baseline = try std.json.Stringify.valueAlloc(gpa, input, .{});
        errdefer gpa.free(baseline);
        s.previous_id = try gpa.dupe(u8, response_id);
        s.properties = properties;
        s.baseline = baseline;
    }
};

fn writePayload(frame: *std.Io.Writer.Allocating, request: std.json.ObjectMap) !usize {
    var json: std.json.Stringify = .{ .writer = &frame.writer };
    var input_bytes: usize = 0;
    try json.beginObject();
    var fields = request.iterator();
    while (fields.next()) |field| {
        try json.objectField(field.key_ptr.*);
        if (std.mem.eql(u8, field.key_ptr.*, "input")) {
            try json.beginWriteRaw();
            const start = frame.written().len;
            try std.json.Stringify.value(field.value_ptr.*, .{}, &frame.writer);
            input_bytes = frame.written().len - start;
            json.endWriteRaw();
        } else {
            try json.write(field.value_ptr.*);
        }
    }
    try json.endObject();
    return input_bytes;
}

const PrefixMatch = union(enum) { matched: usize, mismatch: usize };

fn matchPrefix(gpa: std.mem.Allocator, input: []const std.json.Value, baseline: []const u8) !PrefixMatch {
    var scanner: std.json.Scanner = .initCompleteInput(gpa, baseline);
    defer scanner.deinit();
    if (try scanner.next() != .array_begin) return error.InvalidResponse;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var i: usize = 0;
    while (try scanner.peekNextTokenType() != .array_end) : (i += 1) {
        if (i == input.len) return .{ .mismatch = i };
        const previous = try std.json.Value.jsonParse(scratch.allocator(), &scanner, .{ .max_value_len = baseline.len });
        if (!equal(previous, input[i])) return .{ .mismatch = i };
        _ = scratch.reset(.retain_capacity);
    }
    _ = try scanner.next();
    if (try scanner.next() != .end_of_document) return error.InvalidResponse;
    return .{ .matched = i };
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

test "prefix matching compares values and stops at the first mismatching item" {
    const t = std.testing;
    const parsed = try std.json.parseFromSlice([]const std.json.Value, t.allocator,
        \\[{"a":{"p":[1,"你好"]},"b":true},{"v":2.5},null]
    , .{});
    defer parsed.deinit();
    const input = parsed.value;
    const prefix =
        \\[{"b":true,"a":{"p":[1,"\u4f60\u597d"]}},{"v":2.5}]
    ;
    try t.expectEqual(PrefixMatch{ .matched = 0 }, try matchPrefix(t.allocator, input, "[]"));
    try t.expectEqual(PrefixMatch{ .matched = 2 }, try matchPrefix(t.allocator, input, prefix));
    try t.expectEqual(PrefixMatch{ .mismatch = 1 }, try matchPrefix(t.allocator, input[0..1], prefix));
    try t.expectEqual(PrefixMatch{ .mismatch = 1 }, try matchPrefix(t.allocator, input,
        \\[{"b":true,"a":{"p":[1,"你好"]}},{"v":2},null]
    ));
    try t.expectError(error.UnexpectedEndOfInput, matchPrefix(t.allocator, input, "["));
}

test "payload counts the serialized input once and preserves field order" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: State = .{ .socket = .{ .connection = undefined, .turn_state = @constCast("mock-turn") } };
    for ([_][]const u8{
        "[]",
        "[{\"role\":\"user\",\"content\":\"你好\\n\\\"quoted\\\"\"}]",
    }) |input| {
        const body = try std.fmt.allocPrint(a, "{{\"model\":\"m\",\"input\":{s},\"store\":false}}", .{input});
        const expected = try std.fmt.allocPrint(a, "{{\"model\":\"m\",\"store\":false,\"input\":{s},\"type\":\"response.create\",\"client_metadata\":{{\"x-codex-turn-state\":\"mock-turn\"}}}}", .{input});
        try t.expectEqualStrings(expected, try s.payload(a, t.allocator, body, false));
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
    const body = "{\"model\":\"m\",\"input\":[{\"role\":\"user\",\"content\":\"hi\"}]}";
    const item = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"message\",\"role\":\"assistant\",\"id\":\"msg1\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}", .{});
    try s.remember(t.allocator, body, "resp1", &.{item});
    s.socket = .{ .connection = undefined };
    const next = "{\"model\":\"m\",\"input\":[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"hello\"},{\"role\":\"user\",\"content\":\"next\"}]}";
    const delta = try std.json.parseFromSliceLeaky(std.json.Value, a, try s.payload(a, t.allocator, next, false), .{});
    try t.expect(s.last.incremental and s.last.input_items == 1);
    try t.expectEqualStrings("resp1", delta.object.get("previous_response_id").?.string);
    try t.expectEqualStrings("[{\"role\":\"user\",\"content\":\"next\"}]", try std.json.Stringify.valueAlloc(a, delta.object.get("input").?, .{}));
    try t.expectEqual("[{\"role\":\"user\",\"content\":\"next\"}]".len, s.last.input_bytes);
    _ = try s.payload(a, t.allocator, next, true);
    try t.expect(!s.last.incremental and s.last.input_items == 3);
    _ = try s.payload(a, t.allocator, body, false);
    try t.expect(!s.last.incremental);
    try t.expectEqualStrings("input_prefix_mismatch", s.last.full_reason.?);
    try t.expectEqual(@as(?usize, 1), s.last.mismatch_index);
    _ = try s.payload(a, t.allocator, "{\"model\":\"other\",\"input\":[]}", false);
    try t.expect(!s.last.incremental);
    for ([_][]const u8{ "instructions", "tools", "reasoning", "text" }) |key| {
        var changed = try std.json.parseFromSliceLeaky(std.json.Value, a, next, .{});
        try changed.object.put(a, key, .{ .string = "changed" });
        _ = try s.payload(a, t.allocator, try std.json.Stringify.valueAlloc(a, changed, .{}), false);
        try t.expect(!s.last.incremental);
        try t.expectEqualStrings(if (std.mem.eql(u8, key, "reasoning")) "effort_changed" else "properties_changed", s.last.full_reason.?);
    }
    s.socket = null;
    _ = try s.payload(a, t.allocator, next, false);
    try t.expect(!s.last.incremental);
    s.degrade(t.allocator, "WebSocketHandshake");
    try t.expectEqualStrings("WebSocketHandshake", s.degraded.?);
    try t.expect(s.previous_id == null and s.baseline == null and s.last.transport == .sse);
}
