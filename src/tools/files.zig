const std = @import("std");
const sandbox = @import("../sandbox.zig");
const tools = @import("../tools.zig");
const Tools = tools.Tools;
const fail = tools.fail;
const atomic_file = @import("atomic_file.zig");
const file_state = @import("file_state.zig");
const undo = @import("undo.zig");

pub fn read(t: *Tools, gpa: std.mem.Allocator, args: []const u8) !sandbox.ToolResult {
    const A = struct { path: []const u8, offset: ?usize = null, limit: ?usize = null, tail: ?usize = null };
    const a = std.json.parseFromSlice(A, gpa, args, .{ .ignore_unknown_fields = true }) catch
        return fail(gpa, "expected {{ path: string, offset?: number, limit?: number, tail?: number }}", .{});
    defer a.deinit();
    if (a.value.tail) |tail| {
        if (a.value.offset != null or a.value.limit != null)
            return fail(gpa, "tail cannot be combined with offset or limit", .{});
        if (tail == 0 or tail > max_tail)
            return fail(gpa, "tail must be between 1 and {d}", .{max_tail});
    }
    const offset = a.value.offset orelse 1;
    const limit = a.value.limit orelse 2000;

    const path = try t.resolveRunPath(gpa, a.value.path);
    defer gpa.free(path);
    try t.checkCredentialPath(gpa, path);
    const lock = try file_state.lock(t, gpa, path);
    defer lock.close(t.io);
    const file = std.Io.Dir.cwd().openFile(t.io, path, .{}) catch |err|
        return fail(gpa, "{s}: {s}", .{ a.value.path, @errorName(err) });
    defer file.close(t.io);
    const stat = try file.stat(t.io);
    if (stat.size > read_file_limit) return fail(gpa, "{s}: StreamTooLong", .{a.value.path});
    var reader = file.reader(t.io, &.{});
    var page: Page = undefined;
    var first_offset = offset;
    if (a.value.tail) |tail| {
        const tail_page = readTail(gpa, &reader.interface, tail) catch |err|
            return fail(gpa, "{s}: {s}", .{ a.value.path, @errorName(err) });
        page = .{ .text = tail_page.text, .next_offset = null };
        first_offset = tail_page.first_line;
    } else {
        page = readPage(gpa, &reader.interface, offset, limit, if (stat.kind == .file and stat.size != 0) stat.size else null) catch |err|
            return fail(gpa, "{s}: {s}", .{ a.value.path, @errorName(err) });
    }
    defer gpa.free(page.text);
    checkReadStat(stat, try file.stat(t.io)) catch |err|
        return fail(gpa, "{s}: {s}", .{ a.value.path, @errorName(err) });
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    std.json.Stringify.value(page, .{}, &encoded.writer) catch return error.OutOfMemory;
    const result = try encoded.toOwnedSliceSentinel(0);
    errdefer gpa.free(result);
    try t.file_state.remember(t.io, gpa, path, stat);
    if (t.scope()) |scope| try scope.reads.read(t.io, gpa, path, .from(stat), first_offset, page.next_offset);
    return .{ .ok_z = result };
}

// Match the inclusive cap of allocRemaining(..., .limited(undo.file_limit + 1)).
const read_file_limit = undo.file_limit + 1;
const read_buffer_size = 16 * 1024;
const max_tail = 2000;
const Page = struct { text: []const u8, next_offset: ?usize };
const Tail = struct { text: []const u8, first_line: usize };

fn readTail(gpa: std.mem.Allocator, reader: *std.Io.Reader, tail: usize) !Tail {
    if (tail == 0) return error.InvalidTail;
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| gpa.free(line);
        lines.deinit(gpa);
    }
    var head: usize = 0;
    var pushed: usize = 0;
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(gpa);
    var buffer: [read_buffer_size]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const len = try reader.readSliceShort(&buffer);
        if (len == 0) break;
        total += len;
        if (total > read_file_limit) return error.StreamTooLong;
        var pos: usize = 0;
        while (pos < len) {
            const nl = std.mem.indexOfScalarPos(u8, buffer[0..len], pos, '\n');
            const end = if (nl) |index| index + 1 else len;
            try current.appendSlice(gpa, buffer[pos..end]);
            if (nl != null) {
                try pushTailLine(gpa, &lines, &head, tail, try current.toOwnedSlice(gpa));
                current = .empty;
                pushed += 1;
            }
            pos = end;
        }
    }
    if (current.items.len > 0) {
        try pushTailLine(gpa, &lines, &head, tail, try current.toOwnedSlice(gpa));
        pushed += 1;
    }
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var bytes: usize = 0;
    for (lines.items) |line| bytes += line.len;
    try text.ensureTotalCapacity(gpa, bytes);
    for (0..lines.items.len) |i| {
        const index = (head + i) % lines.items.len;
        try text.appendSlice(gpa, lines.items[index]);
    }
    return .{ .text = try text.toOwnedSlice(gpa), .first_line = if (pushed == 0) 1 else pushed - lines.items.len + 1 };
}

fn pushTailLine(gpa: std.mem.Allocator, lines: *std.ArrayList([]u8), head: *usize, tail: usize, line: []u8) !void {
    errdefer gpa.free(line);
    if (lines.items.len < tail) {
        try lines.append(gpa, line);
        return;
    }
    gpa.free(lines.items[head.*]);
    lines.items[head.*] = line;
    head.* = (head.* + 1) % tail;
}

fn readPage(gpa: std.mem.Allocator, reader: *std.Io.Reader, offset: usize, limit: usize, known_size: ?u64) !Page {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var buffer: [read_buffer_size]u8 = undefined;
    var total: usize = 0;
    var line: usize = 1;
    var remaining = limit;
    var next_offset: ?usize = null;
    while (true) {
        const lookahead = line >= offset and remaining == 0 and next_offset == null;
        const capacity = @min(if (lookahead) 1 else buffer.len, read_file_limit + 1 - total);
        const len = try reader.readSliceShort(buffer[0..capacity]);
        if (len == 0) break;
        total += len;
        if (total > read_file_limit) return error.StreamTooLong;
        var pos: usize = 0;
        while (pos < len and next_offset == null) {
            if (line >= offset and remaining == 0) {
                next_offset = line;
                break;
            }
            const newline = std.mem.indexOfScalarPos(u8, buffer[0..len], pos, '\n');
            const end = if (newline) |nl| nl + 1 else len;
            if (line >= offset) try text.appendSlice(gpa, buffer[pos..end]);
            if (newline != null) {
                if (line >= offset) remaining -= 1;
                line += 1;
            }
            pos = end;
        }
        // Size-less streams must reach EOF to enforce the same whole-input limit.
        if (next_offset != null and known_size != null and total <= known_size.?) break;
    }
    return .{ .text = try text.toOwnedSlice(gpa), .next_offset = next_offset };
}

fn checkReadStat(before: std.Io.File.Stat, after: std.Io.File.Stat) !void {
    if (after.size > read_file_limit) return error.StreamTooLong;
    if (before.inode != after.inode or before.size != after.size or before.mtime.nanoseconds != after.mtime.nanoseconds)
        return error.FileChangedDuringRead;
}

fn writeBlocked(t: *Tools, gpa: std.mem.Allocator, path: []const u8) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const why = (try t.checkWritable(arena.allocator(), path)) orelse return null;
    return why;
}

pub fn edit(t: *Tools, gpa: std.mem.Allocator, args: []const u8) !sandbox.ToolResult {
    const A = struct {
        path: ?[]const u8 = null,
        old_text: ?[]const u8 = null,
        new_text: ?[]const u8 = null,
        all: ?bool = null,
        edits: ?[]const Edit = null,
    };
    const expected = "expected {{ path: string, old_text: string, new_text: string, all?: boolean }} or {{ edits: Edit[] }}";
    const a = std.json.parseFromSlice(A, gpa, args, .{ .ignore_unknown_fields = true }) catch
        return fail(gpa, expected, .{});
    defer a.deinit();
    const input = a.value;
    if (input.edits) |edits| {
        if (input.path != null or input.old_text != null or input.new_text != null or input.all != null)
            return fail(gpa, expected, .{});
        return editBatch(t, gpa, edits);
    }
    const v: Edit = .{
        .path = input.path orelse return fail(gpa, expected, .{}),
        .old_text = input.old_text orelse return fail(gpa, expected, .{}),
        .new_text = input.new_text orelse return fail(gpa, expected, .{}),
        .all = input.all orelse false,
    };
    const path = try t.resolveRunPath(gpa, v.path);
    defer gpa.free(path);
    try t.checkCredentialPath(gpa, path);
    if (try writeBlocked(t, gpa, path)) |why| return fail(gpa, "{s}: {s}", .{ v.path, why });
    const lock = try file_state.lock(t, gpa, path);
    defer lock.close(t.io);
    if (t.cancelFlag().load(.acquire)) return error.Canceled;
    if (v.old_text.len == 0) return fail(gpa, "old_text is empty; use write to create a file", .{});

    const dir = std.Io.Dir.cwd();
    const data = dir.readFileAlloc(t.io, path, gpa, .limited(undo.file_limit + 1)) catch |err|
        return fail(gpa, "{s}: {s}", .{ v.path, @errorName(err) });
    defer gpa.free(data);

    const count = std.mem.count(u8, data, v.old_text);
    if (count == 0) {
        const changed = if (dir.statFile(t.io, path, .{})) |stat| t.file_state.changed(t.io, path, stat) else |_| false;
        const closest = closestLine(data, v.old_text);
        if (changed and closest != null)
            return fail(gpa, "old_text not found in {s}; file changed since last read/write; closest line: L{d}", .{ v.path, closest.? });
        if (changed)
            return fail(gpa, "old_text not found in {s}; file changed since last read/write", .{v.path});
        if (closest) |line_no|
            return fail(gpa, "old_text not found in {s}; closest line: L{d}", .{ v.path, line_no });
        return fail(gpa, "old_text not found in {s}", .{v.path});
    }
    if (count > 1 and !v.all)
        return fail(gpa, "old_text matches {d} times in {s}; include more surrounding text or pass all: true", .{ count, v.path });

    const out = try std.mem.replaceOwned(u8, gpa, data, v.old_text, v.new_text);
    defer gpa.free(out);
    var published = false;
    publishEdit(t, gpa, path, data, out, .{}, &published) catch |err|
        return fail(gpa, "{s}: {s}", .{ v.path, @errorName(err) });
    return .{ .ok = try std.fmt.allocPrint(gpa, "{{\"replaced\":{d}}}", .{count}) };
}

const Edit = struct { path: []const u8, old_text: []const u8, new_text: []const u8, all: bool = false };

fn publishEdit(t: *Tools, gpa: std.mem.Allocator, path: []const u8, data: []const u8, out: []const u8, options: atomic_file.Options, published: *bool) !void {
    if (t.cancelFlag().load(.acquire)) return error.Canceled;
    var snapshot = undo.prepare(t, gpa, path, data, out);
    defer if (snapshot) |*s| s.deinit(t, gpa);
    const written = try atomic_file.replace(t.io, gpa, path, out, options);
    published.* = true;
    if (snapshot) |*s| s.commit(t, gpa, out);
    if (!std.mem.eql(u8, data, out)) try t.recovery.record(gpa, t.io, path, data, out);
    try t.file_state.remember(t.io, gpa, path, written);
    try t.noteChange(gpa, path, data, out);
    if (t.scope()) |scope| scope.reads.forget(t.io, gpa, path);
}

const Candidate = struct {
    path: []const u8,
    index: usize,
    version: file_state.State.Version = undefined,
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,

    fn load(self: *Candidate, io: std.Io, gpa: std.mem.Allocator) !void {
        const dir = std.Io.Dir.cwd();
        const stat = try dir.statFile(io, self.path, .{});
        if (stat.kind != .file) return error.NotFile;
        self.version = .from(stat);
        self.before = try dir.readFileAlloc(io, self.path, gpa, .limited(read_file_limit));
    }

    fn verify(self: Candidate, io: std.Io, gpa: std.mem.Allocator) !void {
        const dir = std.Io.Dir.cwd();
        if (!std.meta.eql(self.version, file_state.State.Version.from(try dir.statFile(io, self.path, .{}))))
            return error.FileChanged;
        const current = try dir.readFileAlloc(io, self.path, gpa, .limited(read_file_limit));
        defer gpa.free(current);
        if (!std.mem.eql(u8, current, self.before.?)) return error.FileChanged;
    }
};

fn editBatch(t: *Tools, gpa: std.mem.Allocator, edits: []const Edit) !sandbox.ToolResult {
    if (edits.len == 0 or edits.len > 128) return fail(gpa, "expected 1 to 128 edits", .{});
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var files: std.ArrayList(Candidate) = .empty;
    defer for (files.items) |file| {
        if (file.before) |bytes| gpa.free(bytes);
        if (file.after) |bytes| gpa.free(bytes);
    };
    const indices = try alloc.alloc(usize, edits.len);
    var paths: std.ArrayList([]const u8) = .empty;
    for (edits, 0..) |op, i| {
        if (op.old_text.len == 0) return fail(gpa, "preflight edits[{d}] {s}: old_text is empty", .{ i, op.path });
        const path = t.resolveRunPath(alloc, op.path) catch |err|
            return fail(gpa, "preflight edits[{d}] {s}: {s}", .{ i, op.path, @errorName(err) });
        t.checkCredentialPath(gpa, path) catch |err|
            return fail(gpa, "preflight edits[{d}] {s}: {s}", .{ i, op.path, @errorName(err) });
        if (try writeBlocked(t, gpa, path)) |why| return fail(gpa, "preflight edits[{d}] {s}: {s}", .{ i, op.path, why });
        indices[i] = for (files.items, 0..) |file, j| {
            if (std.mem.eql(u8, file.path, path)) break j;
        } else blk: {
            try paths.append(alloc, path);
            try files.append(alloc, .{ .path = path, .index = i });
            break :blk files.items.len - 1;
        };
    }
    // Match undo's global lock order, independent of edit order.
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    const locks = try alloc.alloc(std.Io.File, paths.items.len);
    var held: usize = 0;
    defer for (locks[0..held]) |lock| lock.close(t.io);
    for (paths.items) |path| {
        locks[held] = try file_state.lock(t, gpa, path);
        held += 1;
    }
    var retained: usize = 0;
    var replaced: usize = 0;
    for (edits, indices, 0..) |op, index, i| {
        if (t.cancelFlag().load(.acquire)) return error.Canceled;
        const file = &files.items[index];
        if (file.before == null) file.load(t.io, gpa) catch |err|
            return fail(gpa, "preflight edits[{d}] {s}: {s}", .{ i, op.path, @errorName(err) });
        const data = file.after orelse file.before.?;
        const count = std.mem.count(u8, data, op.old_text);
        if (count == 0 or (count > 1 and !op.all))
            return fail(gpa, "preflight edits[{d}] {s}: old_text matches {d} times", .{ i, op.path, count });
        if (op.new_text.len > op.old_text.len and op.new_text.len - op.old_text.len > (read_file_limit - data.len) / count)
            return fail(gpa, "preflight edits[{d}] {s}: StreamTooLong", .{ i, op.path });
        if (file.after == null) retained += data.len else retained -= data.len;
        retained += data.len - count * op.old_text.len + count * op.new_text.len;
        if (retained > 128 * 1024 * 1024)
            return fail(gpa, "preflight edits[{d}] {s}: batch exceeds 128 MiB", .{ i, op.path });
        const out = try std.mem.replaceOwned(u8, gpa, data, op.old_text, op.new_text);
        if (file.after) |prev| gpa.free(prev);
        file.after = out;
        replaced += count;
    }
    return publishBatch(t, gpa, files.items, edits, replaced);
}

fn publishBatch(t: *Tools, gpa: std.mem.Allocator, files: []const Candidate, edits: []const Edit, replaced: usize) !sandbox.ToolResult {
    for (files) |file| {
        if (t.cancelFlag().load(.acquire)) return error.Canceled;
        file.verify(t.io, gpa) catch |err|
            return fail(gpa, "preflight edits[{d}] {s}: {s}", .{ file.index, edits[file.index].path, @errorName(err) });
    }
    var changed: std.ArrayList([]const u8) = .empty;
    defer changed.deinit(gpa);
    try changed.ensureTotalCapacity(gpa, files.len);
    for (files) |file| {
        const data = file.before.?;
        const out = file.after.?;
        if (std.mem.eql(u8, data, out)) continue;
        const path = edits[file.index].path;
        var published = false;
        publishEdit(t, gpa, file.path, data, out, .{ .expected = file.version }, &published) catch |err| {
            if (published) changed.appendAssumeCapacity(path);
            const list = try std.json.Stringify.valueAlloc(gpa, changed.items, .{});
            defer gpa.free(list);
            return fail(gpa, "publication edits[{d}] {s}: {s}; changed: {s}", .{ file.index, path, @errorName(err), list });
        };
        changed.appendAssumeCapacity(path);
    }
    return .{ .ok = try std.fmt.allocPrint(gpa, "{{\"replaced\":{d}}}", .{replaced}) };
}

pub fn write(t: *Tools, gpa: std.mem.Allocator, args: []const u8) !sandbox.ToolResult {
    const A = struct { path: []const u8, content: []const u8 };
    const a = std.json.parseFromSlice(A, gpa, args, .{ .ignore_unknown_fields = true }) catch
        return fail(gpa, "expected {{ path: string, content: string }}", .{});
    defer a.deinit();
    const v = a.value;
    const path = try t.resolveRunPath(gpa, v.path);
    defer gpa.free(path);
    try t.checkCredentialPath(gpa, path);
    if (try writeBlocked(t, gpa, path)) |why| return fail(gpa, "{s}: {s}", .{ v.path, why });
    const lock = try file_state.lock(t, gpa, path);
    defer lock.close(t.io);
    if (t.cancelFlag().load(.acquire)) return error.Canceled;

    const dir = std.Io.Dir.cwd();
    const current = dir.statFile(t.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return fail(gpa, "{s}: {s}", .{ v.path, @errorName(err) }),
    };
    if (current) |stat| {
        if (t.file_state.changed(t.io, path, stat))
            return fail(gpa, "{s} changed since this session last read or wrote it (by bash, a background agent, or the user); read it again before overwriting", .{v.path});
    }
    var can_track = true;
    const before = dir.readFileAlloc(t.io, path, gpa, .limited(undo.file_limit + 1)) catch |err| before: {
        if (err != error.FileNotFound) can_track = false;
        break :before null;
    };
    defer if (before) |data| gpa.free(data);
    const changed = before == null or !std.mem.eql(u8, before.?, v.content);
    const scope = t.scope();
    const incomplete = changed and current != null and scope != null and scope.?.reads.incomplete(t.io, path, .from(current.?));
    if (!can_track) undo.markIncomplete(t, gpa, .snapshot_unavailable);
    var snapshot = if (can_track) undo.prepare(t, gpa, path, before, v.content) else null;
    defer if (snapshot) |*s| s.deinit(t, gpa);
    if (std.fs.path.dirname(path)) |parent| dir.createDirPath(t.io, parent) catch |err|
        return fail(gpa, "{s}: {s}", .{ parent, @errorName(err) });
    const written = atomic_file.replace(t.io, gpa, path, v.content, .{}) catch |err|
        return fail(gpa, "{s}: {s}", .{ v.path, @errorName(err) });
    if (snapshot) |*s| s.commit(t, gpa, v.content);
    if (changed) try t.recovery.record(gpa, t.io, path, before, v.content);
    try t.file_state.remember(t.io, gpa, path, written);
    if (can_track) try t.noteChange(gpa, path, before, v.content) else t.bash_commands.changed(t.io);
    if (scope) |run_scope| run_scope.reads.forget(t.io, gpa, path);
    const warning: ?[]const u8 = if (incomplete) "Overwrote a file not fully read in this Run; unread content may have been lost. Use tools.edit or read all pages from line 1." else null;
    return .{ .ok = try std.json.Stringify.valueAlloc(gpa, .{ .bytes = v.content.len, .warning = warning }, .{ .emit_null_optional_fields = false }) };
}

fn closestLine(data: []const u8, old_text: []const u8) ?usize {
    var needle: []const u8 = "";
    var old_lines = std.mem.splitScalar(u8, old_text, '\n');
    while (old_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) {
            needle = trimmed;
            break;
        }
    }
    if (needle.len == 0) return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var line_no: usize = 1;
    var substring_hit: ?usize = null;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, needle)) return line_no;
        if (substring_hit == null and needle.len >= 8 and std.mem.indexOf(u8, trimmed, needle) != null) substring_hit = line_no;
    }
    return substring_hit;
}

const testing = std.testing;
const callTool = tools.callTool;
const freeResult = tools.freeResult;

test "write then edit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/a/b.txt", .{tmp.sub_path});
    defer testing.allocator.free(path);
    const args = struct {
        fn f(comptime fmt: []const u8, a: anytype) ![]u8 {
            return std.fmt.allocPrint(testing.allocator, fmt, a);
        }
    }.f;

    const w = try args("{{\"path\":\"{s}\",\"content\":\"one two two\\n\"}}", .{path});
    defer testing.allocator.free(w);
    const wr = try callTool("write", w);
    defer freeResult(wr);
    try testing.expectEqualStrings("{\"bytes\":12}", wr.ok);

    const ambiguous = try args("{{\"path\":\"{s}\",\"old_text\":\"two\",\"new_text\":\"2\"}}", .{path});
    defer testing.allocator.free(ambiguous);
    const amb = try callTool("edit", ambiguous);
    defer freeResult(amb);
    try testing.expect(std.mem.startsWith(u8, amb.err, "old_text matches 2 times"));

    const all_args = try args("{{\"path\":\"{s}\",\"old_text\":\"two\",\"new_text\":\"2\",\"all\":true}}", .{path});
    defer testing.allocator.free(all_args);
    const ar = try callTool("edit", all_args);
    defer freeResult(ar);
    try testing.expectEqualStrings("{\"replaced\":2}", ar.ok);

    const missing = try args("{{\"path\":\"{s}\",\"old_text\":\"zzz\",\"new_text\":\"\"}}", .{path});
    defer testing.allocator.free(missing);
    const mr = try callTool("edit", missing);
    defer freeResult(mr);
    try testing.expect(std.mem.startsWith(u8, mr.err, "old_text not found"));

    const content = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1024));
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("one 2 2\n", content);
}

test "edit reports factual hints when old_text is not found" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "h.txt", .data = "alpha\n    beta_target()\ngamma\n" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/h.txt", .{tmp.sub_path});
    defer testing.allocator.free(path);
    const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(home);
    var t: Tools = .{ .io = testing.io, .home = home };
    defer t.file_state.deinit(testing.allocator);

    const read_args = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\"}}", .{path});
    defer testing.allocator.free(read_args);
    const rr = try read(&t, testing.allocator, read_args);
    defer freeResult(rr);
    try testing.expect(rr == .ok_z);

    // Wrong indentation: closest line hint without claiming external change.
    const indent_args = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\",\"old_text\":\"\\tbeta_target()\\n\",\"new_text\":\"x\"}}", .{path});
    defer testing.allocator.free(indent_args);
    const ir = try edit(&t, testing.allocator, indent_args);
    defer freeResult(ir);
    try testing.expect(std.mem.indexOf(u8, ir.err, "closest line: L2") != null);
    try testing.expect(std.mem.indexOf(u8, ir.err, "file changed") == null);

    // External modification: reports both external change and closest line.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "h.txt", .data = "changed\nalpha\n    beta_target()\ngamma\n" });
    const cr = try edit(&t, testing.allocator, indent_args);
    defer freeResult(cr);
    try testing.expect(std.mem.indexOf(u8, cr.err, "file changed since last read/write") != null);
    try testing.expect(std.mem.indexOf(u8, cr.err, "closest line: L3") != null);
}

test "read slices lines and reports errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "a\nb\nc\nd\n" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/f.txt", .{tmp.sub_path});
    defer testing.allocator.free(path);
    const args = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\",\"offset\":2,\"limit\":2}}", .{path});
    defer testing.allocator.free(args);

    const r = try callTool("read", args);
    defer freeResult(r);
    try testing.expectEqualStrings("{\"text\":\"b\\nc\\n\",\"next_offset\":4}", r.ok_z);
    try testing.expectEqual(@as(u8, 0), r.ok_z[r.ok_z.len]);

    const missing = try callTool("read", "{\"path\":\"/nonexistent/x\"}");
    defer freeResult(missing);
    try testing.expect(std.mem.endsWith(u8, missing.err, "FileNotFound"));

    const bad = try callTool("read", "{}");
    defer freeResult(bad);
    try testing.expect(std.mem.startsWith(u8, bad.err, "expected"));
}

test "read tail returns the last lines as a page" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "a\nb\nc\nd" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/f.txt", .{tmp.sub_path});
    defer testing.allocator.free(path);

    const args = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\",\"tail\":2}}", .{path});
    defer testing.allocator.free(args);
    const r = try callTool("read", args);
    defer freeResult(r);
    try testing.expectEqualStrings("{\"text\":\"c\\nd\",\"next_offset\":null}", r.ok_z);

    const all_args = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\",\"tail\":9}}", .{path});
    defer testing.allocator.free(all_args);
    const all = try callTool("read", all_args);
    defer freeResult(all);
    try testing.expectEqualStrings("{\"text\":\"a\\nb\\nc\\nd\",\"next_offset\":null}", all.ok_z);

    const overlap = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\",\"tail\":2,\"offset\":1}}", .{path});
    defer testing.allocator.free(overlap);
    const rejected = try callTool("read", overlap);
    defer freeResult(rejected);
    try testing.expect(std.mem.startsWith(u8, rejected.err, "tail cannot be combined"));

    const zero = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\",\"tail\":0}}", .{path});
    defer testing.allocator.free(zero);
    const bad = try callTool("read", zero);
    defer freeResult(bad);
    try testing.expect(std.mem.startsWith(u8, bad.err, "tail must be between"));
}

test "read tail handles buffer boundaries, long lines, empty input, and the size cap" {
    const long = try testing.allocator.alloc(u8, read_buffer_size + 5);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    const suffix = "\none\ntwo\nthree";
    const data = try std.mem.concat(testing.allocator, u8, &.{ long, suffix[0..] });
    defer testing.allocator.free(data);
    var reader = std.Io.Reader.fixed(data);
    const tail = try readTail(testing.allocator, &reader, 2);
    defer testing.allocator.free(tail.text);
    try testing.expectEqualStrings("two\nthree", tail.text);
    try testing.expectEqual(@as(usize, 3), tail.first_line);

    const prefix = "a\n";
    const last = try std.mem.concat(testing.allocator, u8, &.{ prefix[0..], long });
    defer testing.allocator.free(last);
    var last_reader = std.Io.Reader.fixed(last);
    const only = try readTail(testing.allocator, &last_reader, 1);
    defer testing.allocator.free(only.text);
    try testing.expectEqualStrings(long, only.text);
    try testing.expectEqual(@as(usize, 2), only.first_line);

    var newline_reader = std.Io.Reader.fixed("a\nb\n");
    const newline = try readTail(testing.allocator, &newline_reader, 1);
    defer testing.allocator.free(newline.text);
    try testing.expectEqualStrings("b\n", newline.text);
    try testing.expectEqual(@as(usize, 2), newline.first_line);

    var empty_reader = std.Io.Reader.fixed("");
    const empty = try readTail(testing.allocator, &empty_reader, 2);
    defer testing.allocator.free(empty.text);
    try testing.expectEqualStrings("", empty.text);
    try testing.expectEqual(@as(usize, 1), empty.first_line);

    const huge = try testing.allocator.alloc(u8, read_file_limit + 1);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    var huge_reader = std.Io.Reader.fixed(huge);
    try testing.expectError(error.StreamTooLong, readTail(testing.allocator, &huge_reader, 1));
}

test "parallel edits lock the normalized path through read and write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "abcdefghijklmnop" });
    const code = try std.fmt.allocPrint(testing.allocator,
        \\await Promise.all(Array.from('abcdefghijklmnop', (letter, i) => tools.edit({{
        \\ path: '.zig-cache/tmp/{s}/' + (i % 2 ? './f' : 'f'), old_text: letter, new_text: letter.toUpperCase()
        \\}})))
    , .{tmp.sub_path});
    defer testing.allocator.free(code);
    const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(home);
    var t: Tools = .{ .io = testing.io, .home = home };
    defer t.file_state.deinit(testing.allocator);
    const result = try sandbox.eval(testing.allocator, testing.io, code, .{}, t.host(), null);
    defer result.deinit(testing.allocator);
    try testing.expect(result.ok);
    const data = try tmp.dir.readFileAlloc(testing.io, "f", testing.allocator, .limited(100));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("ABCDEFGHIJKLMNOP", data);
}

test "edit and write refuse paths outside the writable roots as data" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "inside.txt", .data = "old" });
    try tmp.dir.symLink(testing.io, "/usr/share", "escape", .{});
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    var t: Tools = .{ .io = testing.io, .home = root, .cfg = .{ .base_url = "", .api_key = "", .model = "m", .sandbox = .{ .mode = .workspace } } };
    defer t.file_state.deinit(testing.allocator);
    const outside = [_][]const u8{ "/usr/share/nib-sandbox-test", "escape/nib-sandbox-test", "../../../../../../../usr/share/nib-sandbox-test" };
    for (outside) |relative| {
        const path = if (std.mem.startsWith(u8, relative, "escape")) try std.fs.path.join(testing.allocator, &.{ root, relative }) else try testing.allocator.dupe(u8, relative);
        defer testing.allocator.free(path);
        const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = path, .old_text = "a", .new_text = "b", .content = "x" }, .{});
        defer testing.allocator.free(args);
        for ([_][]const u8{ "edit", "write" }) |name| {
            const result = Tools.call(&t, testing.allocator, name, args);
            defer freeResult(result);
            try testing.expect(std.mem.indexOf(u8, result.err, "sandbox only allows writes inside the project") != null);
        }
    }
    const inside = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}/inside.txt\",\"old_text\":\"old\",\"new_text\":\"new\"}}", .{root});
    defer testing.allocator.free(inside);
    const ok = Tools.call(&t, testing.allocator, "edit", inside);
    defer freeResult(ok);
    try testing.expectEqualStrings("{\"replaced\":1}", ok.ok);
    t.cfg.?.sandbox.mode = .off;
    const off = Tools.call(&t, testing.allocator, "write", "{\"path\":\"/nonexistent-nib-dir/x\",\"content\":\"x\"}");
    defer freeResult(off);
    try testing.expect(std.mem.indexOf(u8, off.err, "sandbox") == null);
}

test "credential file tools deny default custom and symlink paths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".codex");
    try tmp.dir.createDirPath(testing.io, "custom");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".codex/auth.json", .data = "fictional-default" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "custom/auth.json", .data = "fictional-custom" });
    try tmp.dir.symLink(testing.io, "custom/auth.json", "alias", .{});
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    const custom = try std.fs.path.join(testing.allocator, &.{ root, "custom" });
    defer testing.allocator.free(custom);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("CODEX_HOME", custom);
    var t: Tools = .{ .io = testing.io, .home = root, .environ = &env };
    for ([_][]const u8{ ".codex/auth.json", "custom/auth.json", "alias" }) |relative| {
        const path = try std.fs.path.join(testing.allocator, &.{ root, relative });
        defer testing.allocator.free(path);
        const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = path, .old_text = "fictional", .new_text = "changed", .content = "changed" }, .{});
        defer testing.allocator.free(args);
        for ([_][]const u8{ "read", "edit", "write" }) |name| {
            const result = Tools.call(&t, testing.allocator, name, args);
            defer freeResult(result);
            try testing.expectEqualStrings("CredentialAccessDenied", result.err);
        }
    }
    const data = try tmp.dir.readFileAlloc(testing.io, "custom/auth.json", testing.allocator, .limited(100));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("fictional-custom", data);
}

test "file tools refuse nib's own credential store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "nibhome");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "nibhome/auth.json", .data = "{\"keys\":{\"x\":\"fictional-stored\"}}" });
    try tmp.dir.symLink(testing.io, "nibhome/auth.json", "alias", .{});
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    const data_home = try std.fs.path.join(testing.allocator, &.{ root, "nibhome" });
    defer testing.allocator.free(data_home);
    var t: Tools = .{ .io = testing.io, .home = root, .data_home = data_home };
    for ([_][]const u8{ "nibhome/auth.json", "alias" }) |relative| {
        const path = try std.fs.path.join(testing.allocator, &.{ root, relative });
        defer testing.allocator.free(path);
        const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = path, .old_text = "fictional", .new_text = "changed", .content = "changed" }, .{});
        defer testing.allocator.free(args);
        for ([_][]const u8{ "read", "edit", "write" }) |name| {
            const result = Tools.call(&t, testing.allocator, name, args);
            defer freeResult(result);
            try testing.expectEqualStrings("CredentialAccessDenied", result.err);
        }
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var found = false;
    for (try t.credentialPaths(arena.allocator())) |path| {
        if (std.mem.endsWith(u8, path, "nibhome/auth.json")) found = true;
    }
    try testing.expect(found);
}

test "read and write round trip more than 16 KiB inside JS" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    for (0..3000) |_| try bytes.appendSlice(testing.allocator, "中文\t\"\\0123456789");
    try bytes.appendSlice(testing.allocator, "\r\nlast line without newline");
    const content = bytes.items;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = content });
    const code = try std.fmt.allocPrint(testing.allocator,
        \\const path = '.zig-cache/tmp/{s}/f';
        \\const page = await tools.read({{path}});
        \\if (page.next_offset !== null) throw new Error('unexpected page');
        \\await tools.write({{path, content: page.text}});
    , .{tmp.sub_path});
    defer testing.allocator.free(code);
    const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(home);
    var t: Tools = .{ .io = testing.io, .home = home };
    defer t.file_state.deinit(testing.allocator);
    const result = try sandbox.eval(testing.allocator, testing.io, code, .{}, t.host(), null);
    defer result.deinit(testing.allocator);
    try testing.expect(result.ok);
    const actual = try tmp.dir.readFileAlloc(testing.io, "f", testing.allocator, .limited(content.len + 1));
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(content, actual);
}

test "read default pagination reconstructs every byte in JS" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    for (0..1100) |_| try bytes.appendSlice(testing.allocator, "中文\r\n\nthird\nfourth\n");
    try bytes.appendSlice(testing.allocator, "last without newline");
    const content = bytes.items;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = content });
    const code = try std.fmt.allocPrint(testing.allocator,
        \\const path = '.zig-cache/tmp/{s}/f';
        \\let offset = 1, text = '', pages = 0;
        \\do {{
        \\  const page = await tools.read({{path, offset}});
        \\  text += page.text;
        \\  offset = page.next_offset;
        \\  if (++pages > 3) throw new Error('pagination did not finish');
        \\  if (pages < 3 && offset !== 1 + pages * 2000) throw new Error('wrong offset');
        \\}} while (offset !== null);
        \\if (pages !== 3) throw new Error('wrong default limit');
        \\await tools.write({{path, content: text}});
    , .{tmp.sub_path});
    defer testing.allocator.free(code);
    const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(home);
    var t: Tools = .{ .io = testing.io, .home = home };
    defer t.file_state.deinit(testing.allocator);
    const result = try sandbox.eval(testing.allocator, testing.io, code, .{}, t.host(), null);
    defer result.deinit(testing.allocator);
    try testing.expect(result.ok);
    const actual = try tmp.dir.readFileAlloc(testing.io, "f", testing.allocator, .limited(content.len + 1));
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(content, actual);
}

test "read pagination boundaries do not add text" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/f", .{tmp.sub_path});
    defer testing.allocator.free(path);
    const Case = struct { data: []const u8, offset: usize = 1, limit: usize = 2000, text: []const u8, next_offset: ?usize = null };
    for ([_]Case{
        .{ .data = "", .text = "" },
        .{ .data = "a\n", .limit = 1, .text = "a\n" },
        .{ .data = "a\nb", .limit = 1, .text = "a\n", .next_offset = 2 },
        .{ .data = "a\nb", .offset = 2, .limit = 1, .text = "b" },
        .{ .data = "a\n", .offset = 2, .text = "" },
        .{ .data = "a\n", .offset = 100, .text = "" },
        .{ .data = "a", .limit = 0, .text = "", .next_offset = 1 },
        .{ .data = "", .limit = 0, .text = "" },
        .{ .data = "a\nb", .offset = 2, .limit = 0, .text = "", .next_offset = 2 },
        .{ .data = "a\n", .offset = 2, .limit = 0, .text = "" },
        .{ .data = "a\nb", .offset = 0, .limit = 1, .text = "a\n", .next_offset = 2 },
        .{ .data = "中文\r\n\r\n🙂", .offset = 2, .limit = 1, .text = "\r\n", .next_offset = 3 },
        .{ .data = "中文\r\n\r\n🙂", .offset = 3, .limit = 1, .text = "🙂" },
    }) |c| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = c.data });
        const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = path, .offset = c.offset, .limit = c.limit }, .{});
        defer testing.allocator.free(args);
        const result = try callTool("read", args);
        defer freeResult(result);
        const expected = try std.json.Stringify.valueAlloc(testing.allocator, .{ .text = c.text, .next_offset = c.next_offset }, .{});
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, result.ok_z);
    }
}

fn trackedCall(t: *Tools, name: []const u8, args: anytype) !void {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, args, .{});
    defer testing.allocator.free(json);
    const result = Tools.call(t, testing.allocator, name, json);
    defer freeResult(result);
    try testing.expect(result != .err);
}

test "change tracking excludes other writers between and after calls" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/f", .{tmp.sub_path});
    defer testing.allocator.free(path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "base\nother\nlast\n" });
    const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(home);
    var root: Tools = .{ .io = testing.io, .home = home, .track_changes = true };
    defer root.discardChanges(testing.allocator);
    defer root.file_state.deinit(testing.allocator);
    var child: Tools = .{ .io = testing.io, .home = home, .track_changes = true };
    defer child.discardChanges(testing.allocator);
    defer child.file_state.deinit(testing.allocator);
    try trackedCall(&root, "edit", .{ .path = path, .old_text = "base", .new_text = "root" });
    try trackedCall(&child, "edit", .{ .path = path, .old_text = "other", .new_text = "child" });
    try trackedCall(&root, "read", .{ .path = path });
    try trackedCall(&root, "write", .{ .path = path, .content = "root2\nchild\nlast\n" });
    try trackedCall(&child, "read", .{ .path = path });
    try trackedCall(&child, "write", .{ .path = path, .content = "root2\nchild\ntail\n" });
    try tmp.dir.deleteFile(testing.io, "f");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const changes = try root.takeChanges(testing.allocator, arena.allocator());
    try testing.expectEqual(@as(usize, 1), changes.len);
    try testing.expectEqualStrings(path, changes[0].path);
    try testing.expectEqual(@as(usize, 2), changes[0].added);
    try testing.expectEqual(@as(usize, 2), changes[0].removed);
    try testing.expect(!changes[0].created);
    try testing.expectEqualStrings("-base\n+root\n other\n…\n-root\n+root2\n child\n", changes[0].diff);
    const child_changes = try child.takeChanges(testing.allocator, arena.allocator());
    try testing.expectEqual(@as(usize, 1), child_changes.len);
    try testing.expectEqual(@as(usize, 2), child_changes[0].added);
    try testing.expectEqual(@as(usize, 2), child_changes[0].removed);
    try testing.expect(std.mem.indexOf(u8, child_changes[0].diff, "+root") == null);
    try testing.expect(std.mem.indexOf(u8, child_changes[0].diff, "-base") == null);
    try testing.expectEqual(@as(usize, 0), (try root.takeChanges(testing.allocator, arena.allocator())).len);
}

test "change tracking omits no-ops and failed calls but reports empty creation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/f", .{tmp.sub_path});
    defer testing.allocator.free(path);
    const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(home);
    var t: Tools = .{ .io = testing.io, .home = home, .track_changes = true };
    defer t.discardChanges(testing.allocator);
    defer t.file_state.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try trackedCall(&t, "write", .{ .path = path, .content = "" });
    try testing.expectEqual(@as(u64, 1), t.bash_commands.revision);
    const created = try t.takeChanges(testing.allocator, arena.allocator());
    try testing.expectEqual(@as(usize, 1), created.len);
    try testing.expect(created[0].created);
    try testing.expectEqual(@as(usize, 0), created[0].added);
    try testing.expectEqualStrings("", created[0].diff);
    try trackedCall(&t, "write", .{ .path = path, .content = "" });
    try testing.expectEqual(@as(u64, 1), t.bash_commands.revision);
    const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = path, .old_text = "missing", .new_text = "new" }, .{});
    defer testing.allocator.free(args);
    const result = Tools.call(&t, testing.allocator, "edit", args);
    defer freeResult(result);
    try testing.expect(result == .err);
    try testing.expectEqual(@as(u64, 1), t.bash_commands.revision);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "external\n" });
    try testing.expectEqual(@as(usize, 0), (try t.takeChanges(testing.allocator, arena.allocator())).len);
}

const FileTest = struct {
    tmp: testing.TmpDir,
    home: []u8,
    path: []u8,
    host: Tools,

    fn init() !FileTest {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        errdefer testing.allocator.free(home);
        const path = try std.fs.path.join(testing.allocator, &.{ home, "f" });
        return .{ .tmp = tmp, .home = home, .path = path, .host = .{ .io = testing.io, .home = home } };
    }

    fn deinit(f: *FileTest) void {
        f.host.file_state.deinit(testing.allocator);
        testing.allocator.free(f.path);
        testing.allocator.free(f.home);
        f.tmp.cleanup();
    }

    fn call(f: *FileTest, name: []const u8, value: anytype) !sandbox.ToolResult {
        const args = try std.json.Stringify.valueAlloc(testing.allocator, value, .{});
        defer testing.allocator.free(args);
        return Tools.call(&f.host, testing.allocator, name, args);
    }

    fn ok(f: *FileTest, name: []const u8, value: anytype) !void {
        const result = try f.call(name, value);
        defer freeResult(result);
        if (result == .err) std.debug.print("tool failed: {s}\n", .{result.err});
        try testing.expect(result != .err);
    }

    fn content(f: *FileTest, expected: []const u8) !void {
        const actual = try f.tmp.dir.readFileAlloc(testing.io, "f", testing.allocator, .limited(1024));
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(expected, actual);
    }
};

test "batch rejects stale later input before publishing any file" {
    var f = try FileTest.init();
    defer f.deinit();
    const gpa = testing.allocator;
    const second = try std.fs.path.join(gpa, &.{ f.home, "second" });
    defer gpa.free(second);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "old" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "second", .data = "old" });
    const edits = [_]Edit{
        .{ .path = f.path, .old_text = "old", .new_text = "new" },
        .{ .path = second, .old_text = "old", .new_text = "new" },
    };
    var files: [2]Candidate = undefined;
    for (&files, edits, 0..) |*file, op, i| {
        file.* = .{ .path = op.path, .index = i, .after = op.new_text };
        try file.load(testing.io, gpa);
    }
    defer for (files) |file| gpa.free(file.before.?);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "second", .data = "external" });
    const result = try publishBatch(&f.host, gpa, &files, &edits, 2);
    defer freeResult(result);
    try testing.expect(std.mem.startsWith(u8, result.err, "preflight edits[1]"));
    try testing.expect(std.mem.endsWith(u8, result.err, "FileChanged"));
    try f.content("old");
    const actual = try f.tmp.dir.readFileAlloc(testing.io, "second", gpa, .limited(1024));
    defer gpa.free(actual);
    try testing.expectEqualStrings("external", actual);
    const canonical = try tools.normalizedPath(testing.io, gpa, second);
    defer gpa.free(canonical);
    try testing.expectError(error.FileChanged, atomic_file.replace(testing.io, gpa, canonical, "new", .{ .expected = files[1].version }));
}

test "write rejects external changes after paginated read and reread permits overwrite" {
    var f = try FileTest.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "one\ntwo\n" });
    try f.ok("read", .{ .path = f.path, .offset = 2, .limit = 1 });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "external change" });
    const rejected = try f.call("write", .{ .path = f.path, .content = "stale" });
    defer freeResult(rejected);
    try testing.expect(rejected == .err);
    try testing.expect(std.mem.indexOf(u8, rejected.err, f.path) != null);
    try testing.expect(std.mem.indexOf(u8, rejected.err, "read it again before overwriting") != null);
    try f.content("external change");
    try f.ok("read", .{ .path = f.path });
    try f.ok("write", .{ .path = f.path, .content = "fresh" });
    try f.content("fresh");
}

test "write allows unseen existing files and remembers successful writes" {
    var f = try FileTest.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "unseen" });
    try f.ok("write", .{ .path = f.path, .content = "first" });
    try f.ok("write", .{ .path = f.path, .content = "second" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "external longer" });
    const rejected = try f.call("write", .{ .path = f.path, .content = "third" });
    defer freeResult(rejected);
    try testing.expect(rejected == .err);
    try f.content("external longer");
}

test "edit ignores stale state and updates the session observation" {
    var f = try FileTest.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "old" });
    try f.ok("read", .{ .path = f.path });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "external" });
    try f.ok("edit", .{ .path = f.path, .old_text = "external", .new_text = "edited" });
    try f.ok("write", .{ .path = f.path, .content = "after edit" });
    try f.content("after edit");
}

test "file observations are independent per session and follow aliases" {
    var f = try FileTest.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "old" });
    try f.tmp.dir.symLink(testing.io, "f", "alias", .{});
    const alias = try std.fs.path.join(testing.allocator, &.{ f.home, "alias" });
    defer testing.allocator.free(alias);
    try f.ok("read", .{ .path = alias });
    var other: Tools = .{ .io = testing.io, .home = f.home };
    defer other.file_state.deinit(testing.allocator);
    const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = f.path, .content = "other session" }, .{});
    defer testing.allocator.free(args);
    const changed = Tools.call(&other, testing.allocator, "write", args);
    defer freeResult(changed);
    try testing.expect(changed == .ok);
    const rejected = try f.call("write", .{ .path = f.path, .content = "stale" });
    defer freeResult(rejected);
    try testing.expect(rejected == .err);
    try f.content("other session");
}

test "read streaming matches whole-file slicing across buffer boundaries and long lines" {
    const data = try testing.allocator.alloc(u8, 4 * read_buffer_size + 7);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    @memcpy(data[read_buffer_size - 2 ..][0..8], "中文\r\n");
    data[3 * read_buffer_size] = '\n';
    data[3 * read_buffer_size + 1] = '\n';
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 100, std.math.maxInt(usize) }) |offset| {
        for ([_]usize{ 0, 1, 2, 3, 2000, std.math.maxInt(usize) }) |limit| {
            var start: usize = 0;
            var line: usize = 1;
            while (line < offset and start < data.len) : (line += 1) {
                start = if (std.mem.indexOfScalarPos(u8, data, start, '\n')) |nl| nl + 1 else data.len;
            }
            var end = start;
            var n: usize = 0;
            while (n < limit and end < data.len) : (n += 1) {
                end = if (std.mem.indexOfScalarPos(u8, data, end, '\n')) |nl| nl + 1 else data.len;
            }
            for ([_]?u64{ data.len, null }) |known_size| {
                var reader = std.Io.Reader.fixed(data);
                const page = try readPage(testing.allocator, &reader, offset, limit, known_size);
                defer testing.allocator.free(page.text);
                try testing.expectEqualStrings(data[start..end], page.text);
                try testing.expectEqual(if (end < data.len) @as(?usize, line + n) else null, page.next_offset);
            }
        }
    }
}

test "read streaming uses bounded temporary allocation and stops after lookahead" {
    const data = try testing.allocator.alloc(u8, undo.file_limit);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    for (0..data.len / 64) |i| data[i * 64 + 63] = '\n';
    for ([_]usize{ 1, data.len / 64 - 1, data.len / 64 + 1 }) |offset| {
        var storage: [1024]u8 = undefined;
        var allocator = std.heap.FixedBufferAllocator.init(&storage);
        var reader = std.Io.Reader.fixed(data);
        const page = try readPage(allocator.allocator(), &reader, offset, 1, data.len);
        try testing.expectEqual(@as(usize, if (offset <= data.len / 64) 64 else 0), page.text.len);
        if (offset == 1) {
            try testing.expectEqual(@as(usize, read_buffer_size), reader.seek);
            try testing.expectEqual(@as(?usize, 2), page.next_offset);
        } else {
            try testing.expect(reader.seek >= data.len - read_buffer_size);
        }
    }
    @memset(data[0 .. read_buffer_size - 1], 'x');
    data[read_buffer_size - 1] = '\n';
    var reader = std.Io.Reader.fixed(data);
    const page = try readPage(testing.allocator, &reader, 1, 1, data.len);
    defer testing.allocator.free(page.text);
    try testing.expectEqual(@as(usize, read_buffer_size + 1), reader.seek);
    try testing.expectEqual(@as(?usize, 2), page.next_offset);
}

test "read streaming enforces the size limit even without useful size metadata" {
    const data = try testing.allocator.alloc(u8, read_file_limit + 1);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    data[1] = '\n';
    var reader = std.Io.Reader.fixed(data);
    try testing.expectError(error.StreamTooLong, readPage(testing.allocator, &reader, 1, 1, null));
}

test "read preserves the inclusive size boundary for small and empty pages" {
    var f = try FileTest.init();
    defer f.deinit();
    const file = try f.tmp.dir.createFile(testing.io, "f", .{ .read = true });
    defer file.close(testing.io);
    try file.writePositionalAll(testing.io, "a\nb\n", 0);
    for ([_]u64{ undo.file_limit, read_file_limit, read_file_limit + 1, 5 * 1024 * 1024 * 1024 }) |size| {
        try file.setLength(testing.io, size);
        for ([_]usize{ 0, 1 }) |limit| {
            const result = try f.call("read", .{ .path = f.path, .limit = limit });
            defer freeResult(result);
            if (size <= read_file_limit) {
                try testing.expect(result == .ok_z);
                try testing.expectEqualStrings(if (limit == 0) "{\"text\":\"\",\"next_offset\":1}" else "{\"text\":\"a\\n\",\"next_offset\":2}", result.ok_z);
            } else {
                try testing.expect(result == .err);
                try testing.expect(std.mem.endsWith(u8, result.err, "StreamTooLong"));
            }
        }
    }
    const rejected = try f.call("write", .{ .path = f.path, .content = "stale" });
    defer freeResult(rejected);
    try testing.expect(rejected == .err);
}

test "read detects growth truncation and same-size changes during an early page" {
    const Hook = struct {
        var target: std.Io.File = undefined;
        var inode: std.Io.File.INode = undefined;
        var new_size: u64 = 0;
        var mutated = false;

        fn read(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
            const n = try testing.io.vtable.fileReadPositional(userdata, file, data, offset);
            const stat = file.stat(testing.io) catch return error.InputOutput;
            if (!mutated and stat.inode == inode) {
                mutated = true;
                target.writePositionalAll(testing.io, "y", 1) catch return error.InputOutput;
                target.setLength(testing.io, new_size) catch return error.InputOutput;
                target.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = stat.mtime.nanoseconds + std.time.ns_per_s } } }) catch return error.InputOutput;
            }
            return n;
        }
    };
    var f = try FileTest.init();
    defer f.deinit();
    const data = try testing.allocator.alloc(u8, 2 * read_buffer_size);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    data[1] = '\n';
    for ([_]u64{ data.len + 1, data.len - 1, data.len, read_file_limit + 1 }) |size| {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = data });
        Hook.target = try f.tmp.dir.openFile(testing.io, "f", .{ .mode = .read_write });
        defer Hook.target.close(testing.io);
        Hook.inode = (try Hook.target.stat(testing.io)).inode;
        Hook.new_size = size;
        Hook.mutated = false;
        var vtable = testing.io.vtable.*;
        vtable.fileReadPositional = Hook.read;
        f.host.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
        defer f.host.io = testing.io;
        const result = try f.call("read", .{ .path = f.path, .limit = 1 });
        defer freeResult(result);
        try testing.expect(Hook.mutated);
        try testing.expect(result == .err);
        try testing.expect(std.mem.endsWith(u8, result.err, if (size > read_file_limit) "StreamTooLong" else "FileChangedDuringRead"));
        try testing.expectEqual(@as(u32, 0), f.host.file_state.seen.count());
    }
}
