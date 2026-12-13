const std = @import("std");
const tools = @import("../tools.zig");
const sandbox = @import("../sandbox.zig");
const Profile = @import("profile.zig").Profile;
const Tuning = @import("tuning.zig").Resolved;

const known_next = "When the next command or read is already known and only depends on this tool's result, do it in the same Run. For example, after a successful edit, run the relevant existing check if one is already known; on failure, return the first useful diagnostic. Do not invent checks to fill the Run.";

pub const tools_json =
    \\[{"type":"function","function":{"name":"run",
    \\"description":"Run JavaScript in a fresh sandbox. The `tools` API it can call is described in the system prompt.",
    \\"parameters":{"type":"object","properties":{"code":{"type":"string",
    \\"description":"JavaScript source. Top-level await is allowed; the last expression's value is returned."},"cwd":{"type":"string","description":"Optional working directory for this Run's file, search, and bash tools. Relative to the Session directory. Does not change writable roots."}},
    \\"required":["code"]}}},
    \\{"type":"function","function":{"name":"rerun","description":"Execute a completed Run again from the beginning in a fresh sandbox, optionally applying exact edits. Base is the Session's 1-based assistant Step and 0-based Run index (e.g. 12:0). Prior effects may repeat. Each old_text must match exactly once; edits apply in order.","parameters":{"type":"object","properties":{"base":{"type":"string"},"edits":{"type":"array","items":{"type":"object","properties":{"old_text":{"type":"string","minLength":1},"new_text":{"type":"string"}},"required":["old_text","new_text"]}}},"required":["base"]}}}]
;

/// Prompt lines that compensate for current models. Each id is registered in
/// docs/compromises.md; NIB_PATCHES_OFF=<id,...|all> drops them so their effect can be measured.
pub const Patch = struct { id: []const u8, text: []const u8, applies_to: Profile.Set = Profile.all };

const except_astra = Profile.all.differenceWith(.initOne(.astra));

pub const patches = [_]Patch{
    .{
        .id = "json-escape",
        .applies_to = except_astra,
        .text =
        \\For file/shell text with backticks, ${ or backslashes, use JSON-escaped double-quoted strings, not template literals, e.g. content: "` ${x} \\path \"quoted\"\n"
        ,
    },
    .{ .id = "no-shell-search", .applies_to = except_astra, .text = "Search with tools.grep/tools.glob, not shell rg/find/grep." },
    .{
        .id = "expected-continuation",
        .text = "A Run can continue while results match expectations and return at the first unexpected result. Command output redirected to a file can be read within the same Run, returning only the needed portion.",
    },
    .{ .id = "script-recovery", .applies_to = except_astra, .text = "A run script's syntax or runtime error means the script needs correction. Fix it and continue the task; do not end the Turn just because a script failed." },
};

fn patchLines(a: std.mem.Allocator, environ: ?*const std.process.Environ.Map, profile: Profile, continuation: Tuning.Continuation) ![]const u8 {
    return renderPatches(a, &patches, environ, profile, continuation);
}

fn renderPatches(a: std.mem.Allocator, list: []const Patch, environ: ?*const std.process.Environ.Map, profile: Profile, continuation: Tuning.Continuation) ![]const u8 {
    const off = if (environ) |e| e.get("NIB_PATCHES_OFF") orelse "" else "";
    var out: std.ArrayList(u8) = .empty;
    for (list) |patch| {
        if (!patch.applies_to.contains(profile) or patchDisabled(off, patch.id)) continue;
        const text = if (continuation == .@"known-next" and std.mem.eql(u8, patch.id, "expected-continuation")) known_next else patch.text;
        try out.print(a, "- {s}\n", .{text});
    }
    return out.toOwnedSlice(a);
}

fn patchDisabled(off: []const u8, id: []const u8) bool {
    var ids = std.mem.splitScalar(u8, off, ',');
    while (ids.next()) |raw| {
        const item = std.mem.trim(u8, raw, " ");
        if (std.mem.eql(u8, item, "all") or std.mem.eql(u8, item, id)) return true;
    }
    return false;
}

pub fn disabledPatches(a: std.mem.Allocator, environ: ?*const std.process.Environ.Map) !?[]const []const u8 {
    const off = if (environ) |e| e.get("NIB_PATCHES_OFF") orelse "" else "";
    var ids: std.ArrayList([]const u8) = .empty;
    for (patches) |patch| {
        if (patchDisabled(off, patch.id)) try ids.append(a, patch.id);
    }
    if (ids.items.len == 0) return null;
    std.mem.sort([]const u8, ids.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    return try ids.toOwnedSlice(a);
}

pub fn systemSha(base: []const u8) [12]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(base, &digest, .{});
    return std.fmt.bytesToHex(digest[0..6].*, .lower);
}

pub const system_template =
    \\You are nib, a coding agent working in {s}.
    \\
    \\You act by calling the `run` tool with JavaScript. Each call runs in a fresh sandbox: no variables survive between calls, so write anything you need later to a file. The script can affect the outside world only through these functions:
    \\
    \\```js
    \\{s}```
    \\
    \\Writing scripts:
    \\- Top-level `await` works. Each Step is a full model round trip; one Run can read several files and make independent edits, returning only what you need.
++ std.fmt.comptimePrint("\n- Tool calls started without awaiting each one (e.g. Promise.all) run concurrently, up to {d} at a time. Use && for dependent shell commands. With semicolons, a bash call normally reports only the last command's exit status. For independent checks, use separate bash calls in the same Run (parallel only when safe) and inspect each exit_code or timed_out.\n", .{sandbox.tool_concurrency}) ++
    \\- Long Runs auto-background while awaiting tools; scripts and captured output stay intact. Continue useful work; no ps, cat/tail logs, sleep, empty Runs or timeout reruns to check/wait. Do not read their redirected logs before completion.
++ "{s}\n" ++
    \\- Unless the user requests delegation, delegate only optional, independent read-only investigations in parallel with your own work. Keep serial edits, builds, tests and reviews in the main loop.
    \\- The last expression and console.log output share {s} per Run, truncated by console call and final result with markers; tool results inside JS remain complete. Locate with grep, then read needed line ranges. Large multi-file output can exceed this display budget: batch reads or print only needed snippets.
++ "\n{s}" ++
    \\{s}
    \\When the task is done, answer the user directly without calling the tool.
;

fn validationRuleText(variant: Tuning.Validation) []const u8 {
    return switch (variant) {
        .single => "- Before full builds/tests, finish implementation, known regression tests, expected results/fixtures and formatting; aim for one full validation. On failure, fix the failures and revalidate. Keep all necessary checks.\n",
        .@"existing-only" => "- Run the project's existing tests or checks when they exist. Unless the user asks, do not write new test scripts or install toolchains only to verify your work.\n",
        .none => "",
    };
}

pub fn backgroundDelivery(delivery: Tuning.Delivery, can_wait: bool) []const u8 {
    return switch (delivery) {
        .user => "Unclaimed results arrive automatically as messages.",
        .tool => if (can_wait) "Results are appended to a later Run's output." else "Results are appended to a later Run's output while you work; if you reply without tools, Session delivers them as messages.",
    };
}

pub fn backgroundWait(can_wait: bool) []const u8 {
    return if (can_wait)
        "If no independent work remains, call `await tools.wait()`."
    else
        "If no independent work remains, reply briefly without tools; Session waits locally and continues the Turn.";
}

const RenderInputs = struct {
    cwd: []const u8,
    tool_docs: []const u8,
    run_output_bytes: usize,
    background_guidance: []const u8,
    validation_guidance: []const u8,
    patch_lines: []const u8,
};

fn render(a: std.mem.Allocator, inputs: RenderInputs) ![]u8 {
    const bytes = inputs.run_output_bytes;
    const budget = if (bytes % 1024 == 0) try std.fmt.allocPrint(a, "{d} KiB", .{bytes / 1024}) else try std.fmt.allocPrint(a, "{d} bytes", .{bytes});
    defer a.free(budget);
    return std.fmt.allocPrint(a, system_template, .{
        inputs.cwd,
        inputs.tool_docs,
        inputs.background_guidance,
        budget,
        inputs.validation_guidance,
        inputs.patch_lines,
    });
}

pub fn renderCommon(a: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const docs = try tools.Tools.commonDocumentation(a);
    defer a.free(docs);
    return render(a, .{
        .cwd = cwd,
        .tool_docs = docs,
        .run_output_bytes = @import("output.zig").max_bytes,
        .background_guidance = "",
        .validation_guidance = "",
        .patch_lines = "",
    });
}

pub fn renderSystem(a: std.mem.Allocator, cwd: []const u8, host: *const tools.Tools, profile: Profile, environ: ?*const std.process.Environ.Map) ![]u8 {
    const docs = try host.documentation(a);
    defer a.free(docs);
    const lines = try patchLines(a, environ, profile, host.tuning.continuation);
    defer a.free(lines);
    const bytes = if (host.cfg) |cfg| cfg.limits.run_output_bytes else @import("output.zig").max_bytes;
    const can_wait = host.waitEnabled();
    const background = try std.fmt.allocPrint(a, " {s} {s}", .{ backgroundDelivery(host.tuning.delivery, can_wait), backgroundWait(can_wait) });
    defer a.free(background);
    return render(a, .{
        .cwd = cwd,
        .tool_docs = docs,
        .run_output_bytes = bytes,
        .background_guidance = background,
        .validation_guidance = validationRuleText(host.tuning.validation),
        .patch_lines = lines,
    });
}

pub fn turnBudgetText(a: std.mem.Allocator, system: []const u8, max_steps: ?usize, user_text: []const u8) ![]const u8 {
    const marker = "This Turn may use at most ";
    if (max_steps) |limit| {
        const fact = try stepLimitPrompt(a, "", limit);
        if (std.mem.indexOf(u8, system, fact[1..]) == null)
            return std.fmt.allocPrint(a, "[Current Turn budget; configuration changed since the system prompt was recorded]{s}\n\n{s}", .{ fact, user_text });
    } else if (std.mem.indexOf(u8, system, marker) != null) {
        return std.fmt.allocPrint(a, "[Current Turn budget: no Step limit; configuration changed since the system prompt was recorded]\n\n{s}", .{user_text});
    }
    return a.dupe(u8, user_text);
}

pub fn stepLimitPrompt(a: std.mem.Allocator, base: []const u8, max_steps: ?usize) ![]const u8 {
    const limit = max_steps orelse return base;
    return std.fmt.allocPrint(a, "{s}\nThis Turn may use at most {d} Steps; when they run out, the Turn stops without another model request.", .{ base, limit });
}

test "system prompt documents every tool in JavaScript" {
    const gpa = std.testing.allocator;
    var host: tools.Tools = .{ .io = std.testing.io, .home = "/unused", .cfg = .{ .provider = .codex, .base_url = "", .api_key = "", .model = @import("../provider/responses.zig").default_model } };
    const prompt = try renderSystem(gpa, "/work", &host, .default, null);
    defer gpa.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "```js\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "{{llm_options}}") == null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "TypeScript") == null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "backticks, ${ or backslashes") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "last expression and console.log output share 32 KiB per Run") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "tool results inside JS remain complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "Tool calls started without awaiting each one (e.g. Promise.all) run concurrently, up to 8 at a time.") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "With semicolons, a bash call normally reports only the last command's exit status.") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "inspect each exit_code or timed_out") != null);
    for ([_][]const u8{ "Unclaimed results arrive automatically as messages", "ps, cat/tail logs, sleep, empty Runs or timeout reruns", "Do not read their redirected logs before completion" }) |text|
        try std.testing.expect(std.mem.indexOf(u8, prompt, text) != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "call `await tools.wait()`") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "independent read-only investigations") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "Keep serial edits, builds, tests and reviews in the main loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "1800000 (30 min)") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "resume:a1 after completion; busy:wait, don't retry/replace") != null);
    for (tools.names) |name| {
        if (std.mem.startsWith(u8, name, "mcp")) continue;
        const call = try std.fmt.allocPrint(gpa, "async {s}(", .{name});
        defer gpa.free(call);
        try std.testing.expect(std.mem.indexOf(u8, prompt, call) != null);
    }
}

test "MCP API descriptions enter context only with enabled servers" {
    const t = std.testing;
    var host: tools.Tools = .{ .io = t.io, .home = "/unused", .cfg = .{ .base_url = "", .api_key = "", .model = "m" } };
    const off = try renderSystem(t.allocator, "/work", &host, .default, null);
    defer t.allocator.free(off);
    try t.expect(std.mem.indexOf(u8, off, "async mcp(") == null);
    host.cfg.?.mcp_servers = &.{.{ .id = "test", .command = "server", .enabled = true }};
    const on = try renderSystem(t.allocator, "/work", &host, .default, null);
    defer t.allocator.free(on);
    try t.expect(std.mem.indexOf(u8, on, "async mcp(") != null);
    try t.expect(std.mem.indexOf(u8, on, "async mcp_schema(") != null);
}

test "system prompt renders configured Run display budget" {
    const t = std.testing;
    var host: tools.Tools = .{ .io = t.io, .home = "/unused", .cfg = .{ .base_url = "", .api_key = "", .model = "m", .limits = .{ .run_output_bytes = 16384 } } };
    const system = try renderSystem(t.allocator, "/work", &host, .default, null);
    defer t.allocator.free(system);
    try t.expect(std.mem.indexOf(u8, system, "share 16 KiB per Run") != null);
    try t.expect(std.mem.indexOf(u8, system, "known regression tests, expected results/fixtures and formatting") != null);
}

test "system prompt never mentions run effort" {
    const t = std.testing;
    var host: tools.Tools = .{ .io = t.io, .home = "/unused", .cfg = .{ .provider = .codex, .base_url = "", .api_key = "", .model = @import("../provider/responses.zig").default_model } };
    const system = try renderSystem(t.allocator, "/work", &host, .default, null);
    defer t.allocator.free(system);
    try t.expect(std.mem.indexOf(u8, system, "run's effort") == null);
    try t.expect(std.mem.indexOf(u8, system, "effort-specific") == null);
}

test "prompt patches can be disabled individually or all at once" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const all_on = try patchLines(gpa, &env, .default, .generic);
    defer gpa.free(all_on);
    for (patches) |patch| try std.testing.expect(std.mem.indexOf(u8, all_on, patch.text) != null);
    for (patches) |disabled| {
        try env.put("NIB_PATCHES_OFF", disabled.id);
        const one_off = try patchLines(gpa, &env, .default, .generic);
        defer gpa.free(one_off);
        for (patches) |patch| {
            try std.testing.expectEqual(
                !std.mem.eql(u8, disabled.id, patch.id),
                std.mem.indexOf(u8, one_off, patch.text) != null,
            );
        }
    }
    try env.put("NIB_PATCHES_OFF", "no-shell-search, all");
    const none = try patchLines(gpa, &env, .default, .generic);
    defer gpa.free(none);
    try std.testing.expectEqualStrings("", none);
}

test "system prompt omits only the disabled patch" {
    const t = std.testing;
    const a = t.allocator;
    const host: tools.Tools = .{ .io = t.io, .home = "/unused", .cfg = .{ .base_url = "", .api_key = "", .model = "m" } };
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const enabled = try renderSystem(a, "/work", &host, .default, &env);
    defer a.free(enabled);

    const disabled_id = "no-shell-search";
    try env.put("NIB_PATCHES_OFF", disabled_id);
    const system = try renderSystem(a, "/work", &host, .default, &env);
    defer a.free(system);

    for (patches) |patch| {
        try t.expect(std.mem.indexOf(u8, enabled, patch.text) != null);
        try t.expectEqual(
            !std.mem.eql(u8, patch.id, disabled_id),
            std.mem.indexOf(u8, system, patch.text) != null,
        );
    }
}

test "known-next changes only the enabled continuation line" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: tools.Tools = .{
        .io = t.io,
        .home = ".",
        .cfg = .{ .base_url = "invalid://local", .api_key = "k", .model = "deepseek-flash" },
        .tuning = Tuning.forProfile(.deepseek),
    };
    const baseline = try renderSystem(a, "/work", &host, .deepseek, null);
    const generic = patches[2].text;
    const start = std.mem.indexOf(u8, baseline, generic).?;
    const expected = try std.mem.concat(a, u8, &.{ baseline[0..start], known_next, baseline[start + generic.len ..] });
    var detail: []const u8 = "";
    host.tuning = try host.tuning.override(a, "continuation=known-next", &detail);
    try t.expectEqualStrings(expected, try renderSystem(a, "/work", &host, .deepseek, null));

    var env: std.process.Environ.Map = .init(a);
    try env.put("NIB_PATCHES_OFF", "expected-continuation");
    const disabled = try renderSystem(a, "/work", &host, .deepseek, &env);
    host.tuning.continuation = .generic;
    try t.expectEqualStrings(disabled, try renderSystem(a, "/work", &host, .deepseek, &env));
}

test "patches apply only to their profiles" {
    const t = std.testing;
    const list = [_]Patch{
        .{ .id = "everywhere", .text = "A" },
        .{ .id = "codex-only", .text = "B", .applies_to = .initOne(.codex) },
        .{ .id = "not-claude", .text = "C", .applies_to = Profile.all.differenceWith(.initOne(.claude)) },
    };
    const expected = [_]struct { Profile, []const u8 }{
        .{ .codex, "- A\n- B\n- C\n" },
        .{ .astra, "- A\n- C\n" },
        .{ .deepseek, "- A\n- C\n" },
        .{ .claude, "- A\n" },
        .{ .default, "- A\n- C\n" },
    };
    for (expected) |case| {
        const lines = try renderPatches(t.allocator, &list, null, case[0], .generic);
        defer t.allocator.free(lines);
        try t.expectEqualStrings(case[1], lines);
    }
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("NIB_PATCHES_OFF", "codex-only");
    const off = try renderPatches(t.allocator, &list, &env, .codex, .generic);
    defer t.allocator.free(off);
    try t.expectEqualStrings("- A\n- C\n", off);
}

test "Astra keeps continuation but omits legacy script and validation guidance" {
    const t = std.testing;
    const host: tools.Tools = .{
        .io = t.io,
        .home = "/unused",
        .cfg = .{ .base_url = "", .api_key = "", .model = "gpt-6.3-astra" },
        .tuning = Tuning.forProfile(.astra),
    };
    const text = try renderSystem(t.allocator, "/work", &host, .astra, null);
    defer t.allocator.free(text);
    for (patches) |patch| {
        try t.expectEqual(std.mem.eql(u8, patch.id, "expected-continuation"), std.mem.indexOf(u8, text, patch.text) != null);
    }
    try t.expect(std.mem.indexOf(u8, text, validationRuleText(.single)) == null);
    try t.expect(std.mem.indexOf(u8, text, "Prefer foreground") != null);
    try t.expect(std.mem.indexOf(u8, text, "await tools.wait()") != null);
}

test "experiment labels hash exact base text and normalize actual disabled patches" {
    const t = std.testing;
    try t.expectEqualStrings("cae662172fd4", &systemSha("base"));
    try t.expect(!std.mem.eql(u8, &systemSha("base"), &systemSha("base changed")));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try t.expectEqual(null, try disabledPatches(a, &env));
    try env.put("NIB_PATCHES_OFF", "unknown, no-shell-search, expected-continuation, json-escape, expected-continuation, json-escape");
    const normalized = (try disabledPatches(a, &env)).?;
    try t.expectEqual(@as(usize, 3), normalized.len);
    try t.expectEqualStrings("expected-continuation", normalized[0]);
    try t.expectEqualStrings("json-escape", normalized[1]);
    try t.expectEqualStrings("no-shell-search", normalized[2]);
    try env.put("NIB_PATCHES_OFF", "all");
    const all = (try disabledPatches(a, &env)).?;
    try t.expectEqual(patches.len, all.len);
    for (patches) |patch| {
        var found = false;
        for (all) |id| found = found or std.mem.eql(u8, id, patch.id);
        try t.expect(found);
    }
    try env.put("NIB_PATCHES_OFF", "unknown");
    try t.expectEqual(null, try disabledPatches(a, &env));
}

test "json-escape patch example survives JS parsing verbatim" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = "e.g. content: ";
    const text = patches[0].text;
    const example = text[std.mem.indexOf(u8, text, marker).? + marker.len ..];
    const code = try std.fmt.allocPrint(std.testing.allocator, "await tools.write({{path: '.zig-cache/tmp/{s}/f', content: {s}}})", .{ tmp.sub_path, example });
    defer std.testing.allocator.free(code);
    const home = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(home);
    var t: tools.Tools = .{ .io = std.testing.io, .home = home };
    defer t.file_state.deinit(std.testing.allocator);
    const result = try sandbox.eval(std.testing.allocator, std.testing.io, code, .{}, t.host(), null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.ok);
    const content = try tmp.dir.readFileAlloc(std.testing.io, "f", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("` ${x} \\path \"quoted\"\n", content);
}

test "run schema requires code and allows cwd" {
    const t = std.testing;
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, tools_json, .{});
    defer parsed.deinit();
    const parameters = parsed.value.array.items[0].object.get("function").?.object.get("parameters").?;
    const required = parameters.object.get("required").?.array.items;
    try t.expectEqual(@as(usize, 1), required.len);
    try t.expectEqualStrings("code", required[0].string);
    const properties = parameters.object.get("properties").?.object;
    try t.expectEqual(@as(usize, 2), properties.count());
    try t.expectEqualStrings("string", properties.get("cwd").?.object.get("type").?.string);
}

test "Step budget facts leave unlimited prompts unchanged" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "unchanged system prompt";
    const unlimited = try stepLimitPrompt(a, base, null);
    try t.expectEqual(base.ptr, unlimited.ptr);
    try t.expectEqualStrings(&systemSha(base), &systemSha(unlimited));
    const limited = try stepLimitPrompt(a, base, 5);
    try t.expectEqualStrings("unchanged system prompt\nThis Turn may use at most 5 Steps; when they run out, the Turn stops without another model request.", limited);
}

test "resumed Turns expose budget changes without rewriting the original system" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const system = try stepLimitPrompt(a, "base", 5);
    try t.expectEqualStrings("prompt", try turnBudgetText(a, system, 5, "prompt"));
    try t.expectEqualStrings("prompt", try turnBudgetText(a, "base", null, "prompt"));
    const enabled = try turnBudgetText(a, "base", 1, "prompt");
    try t.expect(std.mem.indexOf(u8, enabled, "at most 1 Steps") != null);
    const changed = try turnBudgetText(a, system, 7, "prompt");
    try t.expect(std.mem.indexOf(u8, changed, "at most 7 Steps") != null);
    const disabled = try turnBudgetText(a, system, null, "prompt");
    try t.expect(std.mem.indexOf(u8, disabled, "no Step limit") != null);
    try t.expect(std.mem.endsWith(u8, disabled, "\n\nprompt"));
}

test "background prompt matches the host tool table and delivery" {
    const t = std.testing;
    var host: tools.Tools = .{ .io = t.io, .home = ".", .cfg = .{ .base_url = "invalid://local", .api_key = "k", .model = "deepseek-flash" } };
    for (std.meta.tags(Tuning.Delivery)) |delivery| {
        host.tuning.delivery = delivery;
        for ([_]struct { depth: u32, forked: bool, can_wait: bool }{
            .{ .depth = 0, .forked = false, .can_wait = true },
            .{ .depth = 1, .forked = true, .can_wait = true },
            .{ .depth = 1, .forked = false, .can_wait = false },
        }) |session| {
            host.depth = session.depth;
            host.forked = session.forked;
            const text = try renderSystem(t.allocator, "/work", &host, .deepseek, null);
            defer t.allocator.free(text);
            try t.expectEqual(session.can_wait, host.waitEnabled());
            try t.expect(std.mem.containsAtLeast(u8, text, 1, backgroundDelivery(delivery, session.can_wait)));
            try t.expect(std.mem.containsAtLeast(u8, text, 1, backgroundWait(session.can_wait)));
            try t.expectEqual(session.can_wait, std.mem.indexOf(u8, text, "async wait(ids)") != null);
            try t.expectEqual(session.can_wait, std.mem.indexOf(u8, text, "await tools.wait()") != null);
        }
    }
}

test "common footprint uses shared text without selected policy or endpoint tools" {
    const t = std.testing;
    const text = try renderCommon(t.allocator, "/work");
    defer t.allocator.free(text);
    for ([_][]const u8{ "async read", "async llm", "Long Runs auto-background" }) |part| {
        try t.expect(std.mem.indexOf(u8, text, part) != null);
    }
    for ([_][]const u8{ "async search", "async mcp", "async wait", "; current:", "{{llm_" }) |part| {
        try t.expect(std.mem.indexOf(u8, text, part) == null);
    }
    for ([_]bool{ false, true }) |can_wait| {
        for (std.meta.tags(Tuning.Delivery)) |delivery| {
            try t.expect(std.mem.indexOf(u8, text, backgroundDelivery(delivery, can_wait)) == null);
        }
        try t.expect(std.mem.indexOf(u8, text, backgroundWait(can_wait)) == null);
    }
    for (std.meta.tags(Tuning.Validation)) |variant| {
        const guidance = validationRuleText(variant);
        if (guidance.len != 0) try t.expect(std.mem.indexOf(u8, text, guidance) == null);
    }
    for (patches) |patch| try t.expect(std.mem.indexOf(u8, text, patch.text) == null);
}

test "validation variants preserve delivery and remove only validation guidance" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.meta.tags(Tuning.Delivery)) |delivery| {
        var host: tools.Tools = .{ .io = t.io, .home = ".", .cfg = .{ .base_url = "invalid://local", .api_key = "k", .model = "deepseek-flash" }, .tuning = .{ .delivery = delivery } };
        inline for (std.meta.tags(Tuning.Validation)) |variant| {
            host.tuning.validation = variant;
            const system = try renderSystem(a, "/work", &host, .default, null);
            try t.expect(std.mem.indexOf(u8, system, "Full checks") == null);
            try t.expectEqual(variant == .single, std.mem.indexOf(u8, system, "known regression tests, expected results/fixtures") != null);
            try t.expectEqual(variant == .@"existing-only", std.mem.indexOf(u8, system, "do not write new test scripts or install toolchains") != null);
            try t.expect(std.mem.indexOf(u8, system, backgroundDelivery(delivery, true)) != null);
            try t.expect(std.mem.indexOf(u8, system, "Fix it and continue the task") != null);
            try t.expect(std.mem.indexOf(u8, system, "{{validation}}") == null);
        }
    }
}
