const std = @import("std");

/// A necessary case-sensitive ASCII substring, not a sufficient match.
/// Unsupported syntax or excessive nesting disables the optimization.
pub fn requiredLiteral(pattern: []const u8) ?[]const u8 {
    var parser: Parser = .{ .pattern = pattern };
    const best = parser.expression(0) catch return anchoredPrefix(pattern);
    return if (parser.pos == pattern.len and best.len >= 3) best else null;
}

// Preserve the previous anchored-prefix fast path for syntax the analyzer does not model.
fn anchoredPrefix(pattern: []const u8) ?[]const u8 {
    if (pattern.len < 4 or pattern[0] != '^' or std.mem.indexOfScalar(u8, pattern, '|') != null) return null;
    var end: usize = 1;
    while (end < pattern.len and (std.ascii.isAlphanumeric(pattern[end]) or pattern[end] == '_' or pattern[end] == ' ')) : (end += 1) {}
    if (end < 4) return null;
    if (end < pattern.len and std.mem.indexOfScalar(u8, ".[(\\$", pattern[end]) == null) return null;
    return pattern[1..end];
}

const Parser = struct {
    pattern: []const u8,
    pos: usize = 0,

    const Unsupported = error{Unsupported};
    const Repeat = enum { once, required, optional };

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.pattern.len) p.pattern[p.pos] else null;
    }

    fn take(p: *Parser) Unsupported!u8 {
        const ch = p.peek() orelse return error.Unsupported;
        p.pos += 1;
        return ch;
    }

    fn eat(p: *Parser, ch: u8) bool {
        if (p.peek() != ch) return false;
        p.pos += 1;
        return true;
    }

    fn longer(best: *[]const u8, candidate: []const u8) void {
        if (candidate.len > best.len) best.* = candidate;
    }

    fn expression(p: *Parser, depth: usize) Unsupported![]const u8 {
        if (depth > 32) return error.Unsupported;
        const best = try p.sequence(depth);
        if (!p.eat('|')) return best;
        // A literal from only one alternative is not mandatory.
        while (true) {
            _ = try p.sequence(depth);
            if (!p.eat('|')) break;
        }
        return "";
    }

    fn sequence(p: *Parser, depth: usize) Unsupported![]const u8 {
        var best: []const u8 = "";
        var run_start: ?usize = null;
        while (p.peek()) |ch| {
            if (ch == ')' or ch == '|') break;
            const start = p.pos;
            p.pos += 1;
            var candidate: []const u8 = "";
            const literal = switch (ch) {
                0x20...0x7e => switch (ch) {
                    '(' => group: {
                        if (p.eat('?') and !p.eat(':')) return error.Unsupported;
                        candidate = try p.expression(depth + 1);
                        if (!p.eat(')')) return error.Unsupported;
                        break :group false;
                    },
                    '[' => class: {
                        try p.characterClass();
                        break :class false;
                    },
                    '\\' => escaped: {
                        try p.escape();
                        break :escaped false;
                    },
                    '.', '^', '$' => false,
                    '*', '+', '?', '{', '}', ']' => return error.Unsupported,
                    else => true,
                },
                else => return error.Unsupported,
            };
            const atom_end = p.pos;
            const repeat = try p.quantifier();
            if (literal and repeat == .once) {
                if (run_start == null) run_start = start;
                continue;
            }
            if (literal and repeat == .required) {
                // The first repetition is adjacent to the preceding literal run.
                longer(&best, p.pattern[run_start orelse start .. atom_end]);
            } else if (run_start) |run| {
                longer(&best, p.pattern[run..start]);
            }
            run_start = null;
            if (repeat != .optional) longer(&best, candidate);
        }
        if (run_start) |run| longer(&best, p.pattern[run..p.pos]);
        return best;
    }

    fn escape(p: *Parser) Unsupported!void {
        switch (try p.take()) {
            'b', 'B', 'd', 'D', 's', 'S', 'w', 'W', 'n', 'r', 't', 'f', 'v', '\\', '/', '.', '^', '$', '|', '?', '*', '+', '(', ')', '[', ']', '{', '}', '-' => {},
            else => return error.Unsupported,
        }
    }

    fn characterClass(p: *Parser) Unsupported!void {
        while (true) {
            switch (try p.take()) {
                ']' => return,
                '\\' => try p.escape(),
                0x20...0x5b, 0x5e...0x7e => {},
                else => return error.Unsupported,
            }
        }
    }

    fn digits(p: *Parser) bool {
        const start = p.pos;
        while (p.peek()) |ch| {
            if (!std.ascii.isDigit(ch)) break;
            p.pos += 1;
        }
        return p.pos != start;
    }

    fn quantifier(p: *Parser) Unsupported!Repeat {
        const result: Repeat = switch (p.peek() orelse return .once) {
            '*', '?' => optional: {
                p.pos += 1;
                break :optional .optional;
            },
            '+' => required: {
                p.pos += 1;
                break :required .required;
            },
            '{' => bounded: {
                p.pos += 1;
                const start = p.pos;
                if (!p.digits()) return error.Unsupported;
                const minimum = std.fmt.parseInt(u16, p.pattern[start..p.pos], 10) catch return error.Unsupported;
                if (p.eat(',')) {
                    const upper = p.pos;
                    if (p.digits()) _ = std.fmt.parseInt(u16, p.pattern[upper..p.pos], 10) catch return error.Unsupported;
                }
                if (!p.eat('}')) return error.Unsupported;
                break :bounded if (minimum == 0) .optional else .required;
            },
            else => return .once,
        };
        _ = p.eat('?');
        return result;
    }
};

test "necessary literals agree with QuickJS on ASCII and UTF-16 text" {
    const regex = @import("regex.zig");
    const allocator = std.testing.allocator;
    var engine: regex.Engine = undefined;
    try engine.init(null);
    defer engine.deinit();
    const atoms = [_][]const u8{ "abc", "(abc)", "(?:abc)", "[ab]", ".", "\\d", "(abc|def)", "\\b" };
    const repeats = [_][]const u8{ "", "?", "*", "+", "{0,2}", "{1,2}?" };
    const tails = [_][]const u8{ "", "def", "abc?", "(?:def|abc)", "def|abc", "$" };
    const texts = [_][]const u8{ "", "ab", "abc", "def", "abcdef", "abcabc", "defdef", "1def", "xdef", "abc\ndef", "中文abc", "😀def", "ab中文def", "abc def" };
    for (atoms) |atom| for (repeats) |repeat| for (tails) |tail| {
        const source = try std.fmt.allocPrintSentinel(allocator, "{s}{s}{s}", .{ atom, repeat, tail }, 0);
        defer allocator.free(source);
        const required = requiredLiteral(source) orelse continue;
        var message: [128]u8 = undefined;
        const compiled = regex.Regex.compile(&engine, source, false, &message) catch |err| {
            if (err == error.InvalidPattern) continue;
            return err;
        };
        defer compiled.deinit(&engine);
        const scratch = try allocator.alloc(?[*]u8, compiled.scratch_len);
        defer allocator.free(scratch);
        for (texts) |text| {
            const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
            defer allocator.free(wide);
            const byte_hit = try compiled.find(&engine, u8, text, 0, scratch);
            const wide_hit = try compiled.find(&engine, u16, wide, 0, scratch);
            if (byte_hit != null or wide_hit != null) {
                if (std.mem.indexOf(u8, text, required) == null) {
                    std.debug.print("pattern {s}, text {s}, required {s}\\n", .{ source, text, required });
                    return error.UnsoundPrefilter;
                }
            }
        }
    };
}

test "extract only necessary literal runs" {
    const cases = [_]struct { pattern: []const u8, expected: ?[]const u8 }{
        .{ .pattern = "^pub fn find[A-Za-z_]*\\(", .expected = "pub fn find" },
        .{ .pattern = "\\bSession\\b", .expected = "Session" },
        .{ .pattern = "(?:BENCH_RARE_[0-9]{4})$", .expected = "BENCH_RARE_" },
        .{ .pattern = "foo.*longer_suffix", .expected = "longer_suffix" },
        .{ .pattern = "(foo|bar)mandatory", .expected = "mandatory" },
        .{ .pattern = "foo|bar", .expected = null },
        .{ .pattern = "^(?:alpha)?$", .expected = null },
        .{ .pattern = "(alpha){0,2}beta", .expected = "beta" },
        .{ .pattern = "(alpha){01,2}?", .expected = "alpha" },
        .{ .pattern = "^alpha?", .expected = "alph" },
        .{ .pattern = "^alpha{0,2}", .expected = "alph" },
        .{ .pattern = "abc+", .expected = "abc" },
        .{ .pattern = "[a-z|\\]]needle", .expected = "needle" },
        .{ .pattern = "prefix\\|suffix", .expected = "prefix" },
        .{ .pattern = "(?i:alpha)beta", .expected = null },
        .{ .pattern = "(?!alpha)beta", .expected = null },
        .{ .pattern = "(?<=alpha)beta", .expected = null },
        .{ .pattern = "(alpha)\\1", .expected = null },
        .{ .pattern = "\\u0061lpha", .expected = null },
        .{ .pattern = "alpha中文", .expected = null },
        .{ .pattern = "^alpha.*中文", .expected = "alpha" },
        .{ .pattern = "^alpha(?=beta)", .expected = "alpha" },
        .{ .pattern = "^alpha(?=beta)|other", .expected = null },
        .{ .pattern = "alpha{bad}", .expected = null },
        .{ .pattern = "ab", .expected = null },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.expected, requiredLiteral(case.pattern));
    try std.testing.expectEqual(@as(?[]const u8, null), requiredLiteral("((((((((((((((((((((((((((((((((((alpha))))))))))))))))))))))))))))))))))"));
}
