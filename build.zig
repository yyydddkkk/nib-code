const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const qjs_optimize = b.option(std.builtin.OptimizeMode, "qjs-optimize", "Override QuickJS optimization") orelse optimize;

    // No quickjs-libc: it would give scripts fs/net/process access.
    const qjs_dep = b.dependency("quickjs", .{});
    const qjs = b.addLibrary(.{
        .name = "quickjs",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = qjs_optimize,
            .link_libc = true,
        }),
    });
    qjs.root_module.addCSourceFiles(.{
        .root = qjs_dep.path(""),
        .files = &.{ "quickjs.c", "libregexp.c", "libunicode.c", "dtoa.c" },
        .flags = &.{ "-D_GNU_SOURCE", "-funsigned-char", "-fwrapv", "-fno-sanitize=undefined" },
    });
    qjs.root_module.addIncludePath(qjs_dep.path(""));
    qjs.root_module.linkSystemLibrary("m", .{});

    const qjs_c = b.addTranslateC(.{
        .root_source_file = qjs_dep.path("quickjs.h"),
        .target = target,
        .optimize = optimize,
    });

    const vaxis_dep = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const vaxis = patchedVaxis(b, vaxis_dep);

    const options = b.addOptions();
    const version = @import("build.zig.zon").version;
    options.addOption([]const u8, "version", version);
    // Git refs are external to Zig's configuration cache, including worktree refs.
    b.graph.poisonCache();
    const commit = switch (b.runFallible(&.{ "git", "rev-parse", "--short", "HEAD" }, .{ .cwd = .{ .path = b.root.joinString(b.allocator, "") catch @panic("OOM") }, .stderr_behavior = .ignore })) {
        .success => |output| std.mem.trim(u8, output, " \r\n"),
        else => "",
    };
    options.addOption([]const u8, "nib_version", if (commit.len == 0) version else b.fmt("{s}+{s}", .{ version, commit }));

    const production_probe = b.addOptions();
    production_probe.addOption(bool, "enabled", false);
    const benchmark_probe = b.addOptions();
    benchmark_probe.addOption(bool, "enabled", true);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis },
            .{ .name = "qjs", .module = qjs_c.createModule() },
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "sandbox_probe_options", .module = production_probe.createModule() },
        },
    });
    mod.linkLibrary(qjs);

    const exe = b.addExecutable(.{ .name = "nib", .root_module = mod });
    exe.root_module.strip = b.option(bool, "strip", "Strip the nib executable");
    if (b.option(bool, "lite-layout", "Group Lite startup code and data (x86_64-linux-musl)") orelse false) {
        if (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux or target.result.abi != .musl)
            @panic("-Dlite-layout requires -Dtarget=x86_64-linux-musl");
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.setLinkerScript(b.path("scripts/lite-layout.ld"));
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run nib").dependOn(&run_cmd.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    b.step("test", "Run tests").dependOn(&tests.step);

    const footprint = b.addExecutable(.{
        .name = "prompt-footprint",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/prompt_footprint.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nib", .module = mod }},
        }),
    });
    const footprint_run = b.addRunArtifact(footprint);
    b.step("prompt-footprint", "Dump fixed prompt fixtures without contacting a model").dependOn(&footprint_run.step);

    const bench_sandbox = b.createModule(.{
        .root_source_file = b.path("src/sandbox.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis },
            .{ .name = "qjs", .module = qjs_c.createModule() },
            .{ .name = "sandbox_probe_options", .module = benchmark_probe.createModule() },
        },
    });
    bench_sandbox.linkLibrary(qjs);
    const bench_module = b.createModule(.{
        .root_source_file = b.path("scripts/bench_scheduler.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sandbox", .module = bench_sandbox }},
    });
    const bench = b.addExecutable(.{ .name = "bench-scheduler", .root_module = bench_module });
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    b.step("bench-scheduler", "Measure native tool scheduling (ReleaseFast only)").dependOn(&bench_run.step);
    const bench_tests = b.addRunArtifact(b.addTest(.{ .root_module = bench_module }));
    b.step("test-bench-scheduler", "Test scheduler benchmark probes and fixtures").dependOn(&bench_tests.step);

    const real_bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis },
            .{ .name = "qjs", .module = qjs_c.createModule() },
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "sandbox_probe_options", .module = benchmark_probe.createModule() },
        },
    });
    real_bench_module.linkLibrary(qjs);
    const real_bench = b.addExecutable(.{ .name = "bench-tools", .root_module = real_bench_module });
    const real_bench_install = b.addInstallArtifact(real_bench, .{});
    b.step("bench-tools", "Build standalone real-tool benchmark (ReleaseFast only)").dependOn(&real_bench_install.step);
}

fn patchedVaxis(b: *std.Build, dep: *std.Build.Dependency) *std.Build.Module {
    const queue_path = "src/queue.zig";
    const source_path = dep.builder.root.joinString(b.allocator, queue_path) catch @panic("OOM");
    const queue = std.Io.Dir.cwd().readFileAlloc(b.graph.io, source_path, b.allocator, .limited(64 * 1024)) catch |err| std.debug.panic("cannot read vaxis queue: {s}", .{@errorName(err)});
    // The pinned vaxis queue can strand its producer under Debug backpressure when helpers take Queue by value.
    const old = "(self: Self";
    if (std.mem.count(u8, queue, old) != 5) @panic("revisit the vaxis queue patch after updating vaxis");
    const patched = std.mem.replaceOwned(u8, b.allocator, queue, old, "(self: *const Self") catch @panic("OOM");
    const vaxis_path = "src/Vaxis.zig";
    const vaxis_source_path = dep.builder.root.joinString(b.allocator, vaxis_path) catch @panic("OOM");
    const vaxis = std.Io.Dir.cwd().readFileAlloc(b.graph.io, vaxis_source_path, b.allocator, .limited(128 * 1024)) catch |err| std.debug.panic("cannot read vaxis renderer: {s}", .{@errorName(err)});
    const options = "pub const Options = struct {";
    const clear = "if (vx.caps.kitty_graphics)\n                try io.writeAll(ctlseqs.kitty_graphics_clear);";
    if (std.mem.count(u8, vaxis, options) != 1 or std.mem.count(u8, vaxis, clear) != 1)
        @panic("revisit the vaxis graphics patch after updating vaxis");
    // nib owns its image placements; a text diff must not delete them before they can be replaced.
    const with_option = std.mem.replaceOwned(u8, b.allocator, vaxis, options, options ++ "\n    keep_image_placements: bool = false,") catch @panic("OOM");
    const with_images = std.mem.replaceOwned(u8, b.allocator, with_option, clear, "if (vx.caps.kitty_graphics and !vx.opts.keep_image_placements)\n                try io.writeAll(ctlseqs.kitty_graphics_clear);") catch @panic("OOM");
    const renderer = patchVaxisRenderer(b, with_images);
    const window = patchVaxisWindow(b, dep);
    const view_path = "src/widgets/View.zig";
    const view = readVaxisSource(b, dep, view_path);
    const view_clear = replacePinned(b, view, "pub fn clear(self: View)", "pub fn clear(self: *View)", 1);
    const view_mut = replacePinned(b, view_clear, "pub fn fill(self: View,", "pub fn fill(self: *View,", 1);
    const view_fill = replacePinned(b, view_mut, "@memset(self.screen.buf, cell);", "self.screen.fill(0, self.screen.buf.len, cell);", 1);
    const view_draw = replacePinned(b, view_fill, "@memcpy(win.screen.buf[dst_start..dst_end], self.screen.buf[src_start..src_end]);", "win.screen.copyFrom(dst_start, &self.screen, src_start, src_end - src_start);", 1);
    const view_compact = replacePinned(b, view_draw, "        const dst_end: usize = @intCast(dst_start + width);\n", "", 1);

    const sources = b.addWriteFiles();
    _ = sources.addCopyDirectory(dep.path("src"), "src", .{ .exclude_extensions = &.{ "queue.zig", "Vaxis.zig", "Screen.zig", "View.zig", "Window.zig" } });
    _ = sources.add(queue_path, patched);
    _ = sources.add(vaxis_path, renderer);
    _ = sources.add("src/Window.zig", window);
    _ = sources.add(view_path, view_compact);
    for ([_][]const u8{
        "src/widgets/terminal/Screen.zig",
        "src/widgets/CodeView.zig",
        "src/widgets/ScrollView.zig",
        "src/widgets/TextView.zig",
        "src/vxfw/ListView.zig",
        "src/vxfw/ScrollView.zig",
        "src/vxfw/SplitView.zig",
    }) |path| _ = sources.addCopyFile(dep.path(path), path);
    _ = sources.addCopyFile(b.path("third_party/vaxis/StoredStyle.zig"), "src/StoredStyle.zig");
    _ = sources.addCopyFile(b.path("third_party/vaxis/Screen.zig"), "src/Screen.zig");
    _ = sources.addCopyFile(b.path("third_party/vaxis/InternalScreen.zig"), "src/InternalScreen.zig");
    const module = dep.module("vaxis");
    module.root_source_file = sources.getDirectory().path(b, "src/main.zig");
    return module;
}

fn patchVaxisRenderer(b: *std.Build, source: []const u8) []const u8 {
    const loops = "const cell = self.screen.buf[i];";
    if (std.mem.count(u8, source, loops) != 2) @panic("revisit vaxis render loops");
    const first = std.mem.indexOf(u8, source, loops).?;
    const second = std.mem.lastIndexOf(u8, source, loops).?;
    const diff_loop = source[first..second];
    const compact = replacePinned(b, diff_loop, loops, "const stored = &self.screen.buf[i];", 1);
    const width = replacePinned(b, compact, "if (cell.char.width != 0) break :blk cell.char.width;", "if (stored.width != 0) break :blk stored.width;", 1);
    const glyph = replacePinned(b, width, "gwidth.gwidth(cell.char.grapheme, method)", "gwidth.gwidth(stored.grapheme, method)", 1);
    const wrap = replacePinned(b, glyph, "if (!cell.wrapped)", "if (!stored.wrapped)", 1);
    const skip = replacePinned(b, wrap,
        \\        const last = self.screen_last.buf[i];
        \\        if ((!self.refresh and
        \\            last.eql(cell) and
        \\            !last.skipped and
        \\            cell.image == null) or
        \\            last.skip)
    ,
        \\        const last = &self.screen_last.buf[i];
        \\        const unchanged = !self.refresh and !last.skipped and sameRenderCell(last, &self.screen, i, stored);
        \\        if (unchanged or last.skip)
    , 1);
    const draw = replacePinned(b, skip, "        self.screen_last.buf[i].skipped = false;", "        const cell = self.screen.readAt(i);\n        self.screen_last.buf[i].skipped = false;", 1);
    const helper =
        \\fn sameRenderCell(last: *const InternalScreen.InternalCell, screen: *const Screen, i: usize, stored: *const Screen.StoredCell) bool {
        \\    if (!stored.has_extras) return last.eqlPlain(stored);
        \\    const cell = screen.readAt(i);
        \\    return cell.image == null and last.eql(cell);
        \\}
        \\
    ;
    return std.mem.concat(b.allocator, u8, &.{
        helper, source[0..first], draw, "const cell = self.screen.readAt(i);", source[second + loops.len ..],
    }) catch @panic("OOM");
}

fn patchVaxisWindow(b: *std.Build, dep: *std.Build.Dependency) []const u8 {
    const window = readVaxisSource(b, dep, "src/Window.zig");
    const fill = replacePinned(b, window, "@memset(self.screen.buf[start..end], cell);", "self.screen.fill(start, end, cell);", 2);
    const copy = replacePinned(b, fill, "@memcpy(self.screen.buf[dst_start..dst_end], self.screen.buf[src_start..src_end]);", "self.screen.copyFrom(dst_start, self.screen, src_start, src_end - src_start);", 1);
    const compact = replacePinned(b, copy, "        const dst_end = dst_start + self.width;\n", "", 1);
    return replacePinned(b, compact, "    if (n > self.height) return;", "    if (n == 0 or n > self.height) return;", 1);
}

fn readVaxisSource(b: *std.Build, dep: *std.Build.Dependency, path: []const u8) []const u8 {
    const absolute = dep.builder.root.joinString(b.allocator, path) catch @panic("OOM");
    return std.Io.Dir.cwd().readFileAlloc(b.graph.io, absolute, b.allocator, .limited(128 * 1024)) catch |err|
        std.debug.panic("cannot read vaxis source {s}: {t}", .{ path, err });
}

fn replacePinned(b: *std.Build, text: []const u8, old: []const u8, new: []const u8, count: usize) []const u8 {
    if (std.mem.count(u8, text, old) != count)
        std.debug.panic("revisit the vaxis patch for {s} after updating vaxis", .{old});
    return std.mem.replaceOwned(u8, b.allocator, text, old, new) catch @panic("OOM");
}
