const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Delta = struct {
    child: []const u8,
    from: usize,
    text: []const u8,
};

pub const Streams = struct {
    const Draft = struct {
        source: ?*const anyopaque,
        from: usize,
        text: std.ArrayList(u8) = .empty,
        truncated: bool = false,
    };
    mutex: std.Io.Mutex = .init,
    drafts: std.AutoHashMapUnmanaged([32]u8, Draft) = .empty,

    pub fn deinit(s: *Streams, gpa: Allocator) void {
        var it = s.drafts.valueIterator();
        while (it.next()) |draft| draft.text.deinit(gpa);
        s.drafts.deinit(gpa);
    }

    pub fn update(s: *Streams, io: std.Io, gpa: Allocator, source: ?*const anyopaque, d: Delta) void {
        if (d.child.len != 32) return;
        const id = d.child[0..32].*;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (d.text.len == 0) {
            if (s.drafts.fetchRemove(id)) |old| {
                var text = old.value.text;
                text.deinit(gpa);
            }
            return;
        }
        const slot = s.drafts.getOrPut(gpa, id) catch return;
        if (!slot.found_existing) slot.value_ptr.* = .{ .source = source, .from = d.from };
        const draft = slot.value_ptr;
        if (draft.truncated) return;
        // Bound only the transient preview; the committed Step replaces it in full.
        if (draft.text.items.len + d.text.len > 256 * 1024) {
            draft.truncated = true;
            draft.text.appendSlice(gpa, "…") catch {};
        } else draft.text.appendSlice(gpa, d.text) catch {};
    }

    pub fn forget(s: *Streams, io: std.Io, gpa: Allocator, source: *const anyopaque) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        var it = s.drafts.iterator();
        while (it.next()) |item| {
            if (item.value_ptr.source != source) continue;
            item.value_ptr.text.deinit(gpa);
            s.drafts.removeByPtr(item.key_ptr);
        }
    }

    pub fn copy(s: *Streams, io: std.Io, gpa: Allocator, child: [32]u8, from: usize, out: *std.ArrayList(u8)) !void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        out.clearRetainingCapacity();
        const draft = s.drafts.get(child) orelse return;
        if (draft.from == from) try out.appendSlice(gpa, draft.text.items);
    }
};

test "agent previews follow the child and committed history boundary" {
    const t = std.testing;
    var streams: Streams = .{};
    defer streams.deinit(t.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    const a: *const [32]u8 = &@splat('a');
    const b: *const [32]u8 = &@splat('b');
    var source: u8 = 0;
    streams.update(t.io, t.allocator, &source, .{ .child = a, .from = 1, .text = "first " });
    streams.update(t.io, t.allocator, null, .{ .child = b, .from = 1, .text = "other" });
    streams.update(t.io, t.allocator, &source, .{ .child = a, .from = 1, .text = "response" });
    try streams.copy(t.io, t.allocator, a.*, 1, &out);
    try t.expectEqualStrings("first response", out.items);
    try streams.copy(t.io, t.allocator, a.*, 3, &out);
    try t.expectEqual(0, out.items.len);
    streams.forget(t.io, t.allocator, &source);
    try streams.copy(t.io, t.allocator, a.*, 1, &out);
    try t.expectEqual(0, out.items.len);
    try streams.copy(t.io, t.allocator, b.*, 1, &out);
    try t.expectEqualStrings("other", out.items);
    streams.update(t.io, t.allocator, null, .{ .child = b, .from = 1, .text = "" });
    try t.expectEqual(0, streams.drafts.count());
}
