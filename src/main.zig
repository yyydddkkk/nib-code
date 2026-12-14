const std = @import("std");
const builtin = @import("builtin");
const os = builtin.os.tag;
const windows = os == .windows;
const lite_supported = os == .linux and builtin.cpu.arch == .x86_64;
const sandbox = @import("sandbox.zig");
const provider = @import("provider.zig");
const config = @import("config.zig");
const ask_prompt = @import("cli/ask_prompt.zig");
const tui = @import("tui.zig");
const JsonEvent = @import("session/events.zig").JsonEvent;
const Session = @import("session.zig").Session;
const Event = @import("session.zig").Event;

pub const prompt_footprint = @import("session/prompt_footprint.zig");

pub const std_options: std.Options = .{
    .signal_stack_size = if (os == .linux and !std.debug.default_enable_segfault_handler) null else (std.Options{}).signal_stack_size,
};

const MainInit = if (lite_supported) std.process.Init.Minimal else std.process.Init;

pub fn main(init: MainInit) void {
    if (comptime lite_supported) {
        const args = init.args.vector;
        if (args.len > 1 and @import("cli/lite.zig").isFlag(std.mem.span(args[1]))) {
            @import("cli/lite.zig").run(args[2..]) catch |err| {
                std.debug.print("nib: {s}\n", .{errorMessage(err)});
                std.process.exit(1);
            };
            return;
        }
        @call(.never_inline, linuxMainFull, .{init});
    } else {
        mainFull(init);
    }
}

fn linuxMainFull(minimal: std.process.Init.Minimal) void {
    const check_leaks = switch (@import("builtin").mode) {
        .debug, .safe => true,
        .fast, .small => false,
    };
    var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = if (check_leaks) safe_allocator.allocator() else std.heap.c_allocator;
    defer if (check_leaks) {
        _ = safe_allocator.deinit();
    };
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(gpa, .{ .argv0 = .init(minimal.args), .environ = minimal.environ });
    defer threaded.deinit();
    var environ_map = minimal.environ.createMap(gpa) catch |err| std.process.fatal("failed to parse environment variables: {t}", .{err});
    defer environ_map.deinit();
    const preopens = std.process.Preopens.init(arena.allocator()) catch |err| std.process.fatal("failed to init preopens: {t}", .{err});
    mainFull(.{
        .minimal = minimal,
        .arena = &arena,
        .gpa = gpa,
        .io = threaded.io(),
        .environ_map = &environ_map,
        .preopens = preopens,
    });
}

fn mainFull(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(1);
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    var failure: JsonEvent.Failure = .{};
    var detail: ?[]u8 = null;
    defer if (detail) |d| init.gpa.free(d);
    const json = args.len > 1 and std.mem.eql(u8, args[1], "ask") and for (args[2..]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) break true;
    } else false;
    var reload: ?[]const []const u8 = null;
    run(init, args, &out.interface, json, &detail, &failure, &reload) catch |err| {
        if (json) {
            failure.message = detail orelse switch (err) {
                error.MissingPrompt, error.InvalidArguments => @errorName(err),
                else => errorMessage(err),
            };
            JsonEvent.write(.{ .@"error" = failure }, &out.interface) catch {};
        } else std.debug.print("nib: {s}\n", .{detail orelse errorMessage(err)});
        std.process.exit(1);
    };
    if (reload) |argv| {
        const err = std.process.replace(init.io, .{ .argv = argv });
        std.debug.print("nib: reload failed: {s} · resume with nib --resume {s}\n", .{ @errorName(err), argv[2] });
        std.process.exit(1);
    }
}

fn run(init: std.process.Init, args: []const []const u8, stdout: *std.Io.Writer, json: bool, detail: *?[]u8, failure: *JsonEvent.Failure, reload: *?[]const []const u8) !void {
    const gpa = init.gpa;
    const tool_process = @import("tools/process.zig");
    if (args.len > 1 and std.mem.eql(u8, args[1], tool_process.helper_command)) {
        tool_process.helper(init.io, args[2..]) catch |err| {
            std.debug.print("nib: tool launch: {s}\n", .{@errorName(err)});
            std.process.exit(126);
        };
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], @import("tools/bash/jail.zig").helper_command)) {
        @import("tools/bash/jail.zig").helper(init.io, args[2..]) catch |err| {
            std.debug.print("nib: sandbox: {s}\n", .{@errorName(err)});
            std.process.exit(126);
        };
        std.process.exit(126);
    }
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(help);
            var config_detail: ?[]u8 = null;
            const active: ?provider.Config = blk: {
                const home_path = config.home(init.arena.allocator(), init.environ_map) catch break :blk null;
                break :blk config.load(init.arena.allocator(), init.io, init.environ_map, home_path, &config_detail) catch null;
            };
            if (active) |cfg| try stdout.print("Active provider: {s}\n", .{cfg.name()}) else try stdout.writeAll("Active provider: unavailable (invalid configuration)\n");
            return stdout.flush();
        }
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V"))) {
        try stdout.print("nib {s}\n", .{@import("build_options").version});
        return stdout.flush();
    }
    if (args.len > 1 and (std.mem.eql(u8, args[1], "login") or std.mem.eql(u8, args[1], "logout"))) {
        if (windows) return error.WindowsLoginUnavailable;
        const cli = @import("auth/cli.zig");
        return if (args[1].len == 5) cli.login(init, args[2..], stdout) else cli.logout(init, args[2..], stdout);
    }
    if (lite_supported and args.len == 2 and std.mem.eql(u8, args[1], "__lite_status")) {
        return @import("cli/lite_status.zig").show(init, stdout, detail);
    }
    if (lite_supported and args.len == 4 and std.mem.eql(u8, args[1], "__lite_show_run")) {
        return @import("cli/lite_runs.zig").show(init, args[2], args[3], stdout);
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "replay")) {
        return @import("replay.zig").run(init, args[2..], stdout);
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "plugin")) return @import("plugin.zig").cli(init, args[2..], stdout);
    if (args.len > 1 and std.mem.eql(u8, args[1], "update")) {
        return @import("update.zig").run(init, args[2..], stdout, detail);
    }
    const js = args.len >= 3 and std.mem.eql(u8, args[1], "js");

    var options: Session.Options = .{
        .environ = init.environ_map,
        .depth = if (init.environ_map.get("NIB_AGENT_DEPTH")) |v| try std.fmt.parseInt(u32, v, 10) else 0,
        .parent_session_id = init.environ_map.get("NIB_PARENT_SESSION_ID"),
        .home = try config.home(init.arena.allocator(), init.environ_map),
        .user_home = config.userHome(init.environ_map) orelse "",
    };
    const executable = @import("tools/executable.zig");
    try executable.init(init.arena.allocator(), init.io, options.home);
    defer executable.deinit(init.io);
    var effort: ?[]const u8 = null;
    var agent_input = false;
    var ask = false;
    var prompt: ?[]const u8 = null;
    const lite_worker = lite_supported and args.len >= 5 and std.mem.eql(u8, args[1], "__lite_turn");
    var i: usize = if (js) args.len else if (lite_worker) 3 else 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!ask and std.mem.eql(u8, arg, "ask")) {
            ask = true;
        } else if (ask and std.mem.eql(u8, arg, "--agent-input")) {
            agent_input = true;
        } else if (ask and std.mem.eql(u8, arg, "--json")) {} else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--continue")) {
            options.continue_latest = true;
        } else if (std.mem.eql(u8, arg, "--effort")) {
            i += 1;
            if (i == args.len) return error.MissingReasoningEffort;
            effort = args[i];
        } else if (std.mem.eql(u8, arg, "--resume")) {
            i += 1;
            if (i == args.len) return error.MissingSessionId;
            options.resume_id = args[i];
        } else if (arg.len > 1 and arg[0] == '-') {
            detail.* = try std.fmt.allocPrint(gpa, "Unknown option: {s} · run nib --help", .{arg});
            return error.InvalidArguments;
        } else if (ask and prompt == null) {
            prompt = arg;
        } else return error.InvalidArguments;
    }
    if (options.continue_latest and options.resume_id != null) return error.ConflictingResumeOptions;
    const interactive_ask = ask and prompt == null and !agent_input and !json and try std.Io.File.stdin().isTty(init.io);
    if (interactive_ask) {
        prompt = (try ask_prompt.read(init.io, init.arena.allocator())) orelse return;
    } else if (ask and prompt == null) return error.MissingPrompt;
    if (ask and !agent_input) {
        if (!interactive_ask and std.mem.eql(u8, prompt.?, "-")) {
            var input = std.Io.File.stdin().reader(init.io, &.{});
            prompt = try input.interface.allocRemaining(init.arena.allocator(), .unlimited);
        }
        try validatePrompt(prompt.?);
    }

    var client: std.http.Client = .{ .allocator = gpa, .io = init.io };
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);

    var cfg: provider.Config = undefined;
    var goal_dir: ?[]const u8 = null;
    var goal_check: ?[]const u8 = null;
    if (agent_input) {
        var input = std.Io.File.stdin().reader(init.io, &.{});
        const data = try input.interface.allocRemaining(init.arena.allocator(), .unlimited);
        const envelope = try std.json.parseFromSliceLeaky(@import("tools/agent/input.zig").Input, init.arena.allocator(), data, .{});
        try validatePrompt(envelope.prompt);
        cfg = envelope.config;
        const a = init.arena.allocator();
        var credentials = try @import("auth.zig").Lookup.init(a, init.io, init.environ_map, options.home);
        defer credentials.deinit();
        try credentials.apply(a, &cfg);
        prompt = envelope.prompt;
        options.fork = envelope.fork;
        options.worktree = envelope.worktree;
        goal_dir = envelope.goal_dir;
        goal_check = envelope.goal_check;
        @import("tools/goal/budget.zig").active = envelope.budget;
        options.undo_dir = envelope.undo_dir;
    } else {
        var config_detail: ?[]u8 = null;
        cfg = config.load(init.arena.allocator(), init.io, init.environ_map, options.home, &config_detail) catch |err| {
            if (config_detail) |message| detail.* = try gpa.dupe(u8, message);
            return err;
        };
    }
    if (js) {
        const r = try sandbox.eval(gpa, init.io, args[2], .{}, null, null);
        defer r.deinit(gpa);
        try stdout.print("{s}{s}{s}\n", .{ r.logs, if (r.ok) "" else "error: ", r.text });
        try stdout.flush();
        if (!r.ok) return error.ScriptFailed;
        return;
    }
    if (windows and cfg.sandbox.mode == .workspace) return error.WindowsWorkspaceUnavailable;
    if (effort) |value| try cfg.setEffort(value);
    const resuming = options.resume_id != null or options.continue_latest;
    if (!agent_input) options.resume_config_allocator = init.arena.allocator();
    if (ask and !resuming) try requireCredential(init, cfg, detail, false);
    options.undo_enabled = !ask;
    var goals: @import("tools/goal.zig").Manager = .{};
    if (!windows and !ask and options.depth == 0) options.goals = &goals;
    var session = try Session.init(gpa, init.io, &client, cfg, options);
    defer session.deinit();
    session.tools.goal_task = goal_dir != null or goal_check != null;
    if (session.tools.goal_task) session.tools.goal_cancel = &ask_cancel;
    if (resuming) {
        if (effort) |value| try session.cfg.setEffort(value);
        session.tools.cfg = session.cfg;
        cfg = session.cfg;
        if (ask) try requireCredential(init, cfg, detail, !agent_input);
    }
    defer {
        failure.usage = session.usage;
        failure.steps = session.steps;
        if (session.summary) |summary| failure.timing = summary.timing;
    }

    if (ask) {
        const Print = struct {
            w: *std.Io.Writer,
            json: bool,
            child: ?*Session,
            fn emit(ctx: *anyopaque, ev: Event) !void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (ev == .turn_end) return;
                if (self.child) |child| if (ev == .step) {
                    const step = ev.step;
                    try self.w.print("{f}\n", .{std.json.fmt(.{ .step = .{ .n = step.n, .effort = step.effort, .from = child.history.items.len } }, .{})});
                    return self.w.flush();
                };
                if (self.json) return JsonEvent.write(.{ .event = ev }, self.w);
                switch (ev) {
                    .delta => |d| if (d.kind == .text) {
                        try self.w.writeAll(d.text);
                        try self.w.flush();
                    },
                    .run_start => |started| {
                        if (started.cwd) |cwd| std.debug.print("\n\x1b[33mrun\x1b[0m · cwd {f}\n{s}\n", .{ std.json.fmt(cwd, .{}), started.code }) else std.debug.print("\n\x1b[33mrun ▸\x1b[0m {s}\n", .{started.code});
                    },
                    .run_end => |r| {
                        std.debug.print("\x1b[2m{s}\x1b[0m\n", .{r.output});
                        for (r.changes) |c| std.debug.print("\x1b[2mchanged {s}{s} +{d} −{d}\x1b[0m\n", .{ c.path, if (c.created) " (new)" else "", c.added, c.removed });
                    },
                    .retry => |r| std.debug.print("\x1b[2mretry {d} in {d}s: {s}\x1b[0m\n", .{ r.attempt, r.delay_ms / 1000, r.reason }),
                    .step, .usage, .progress, .background, .turn_end => {},
                    .notice => |m| std.debug.print("\x1b[2m{s}\x1b[0m\n", .{m}),
                }
            }
        };
        if (windows) {
            if (SetConsoleCtrlHandler(onConsoleControl, .TRUE) == .FALSE) return error.ConsoleControlHandlerFailed;
        } else {
            const action: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
            session.interrupt_signal = &ask_signal;
            std.posix.sigaction(.TERM, &action, null);
            std.posix.sigaction(.INT, &action, null);
        }
        defer if (windows) {
            _ = SetConsoleCtrlHandler(onConsoleControl, .FALSE);
        };
        if (goal_dir) |dir| return @import("session/goal.zig").run(&session, dir, &ask_cancel);
        if (json) try JsonEvent.write(.{ .start = .{ .session_id = session.id } }, stdout);
        var p: Print = .{ .w = stdout, .json = json, .child = if (agent_input) &session else null };
        var hook_status: []const u8 = "failed";
        defer @import("session/hooks.zig").TurnJob.start(&session, hook_status, null) catch {};
        errdefer if (ask_cancel.load(.acquire)) {
            hook_status = "cancelled";
        };
        if (interactive_ask) {
            try ask_prompt.turn(&session, init.environ_map, prompt.?, &ask_cancel, detail);
        } else if (lite_worker) {
            const lite_runs = @import("cli/lite_runs.zig");
            var status = @import("cli/turn_activity.zig").Status.init(session.io, init.environ_map);
            status.ellipsis = true;
            var printer: lite_runs.Printer = .{ .output = stdout, .status = &status };
            if (options.resume_id != null or options.continue_latest)
                printer.number = try lite_runs.count(init, options.home, session.id);
            const fingerprint = try @import("cli/lite_status.zig").announce(session.cfg, args[2], stdout);
            try @import("cli/lite.zig").sendTurnState(session.id, &fingerprint);
            var ticker = status.start();
            defer status.stop(&ticker);
            try session.turn(prompt.?, printer.sink(), &ask_cancel, detail);
        } else {
            try session.turn(prompt.?, .{ .ctx = &p, .emit = Print.emit }, &ask_cancel, detail);
        }
        hook_status = "completed";
        if (lite_worker) {
            try stdout.writeByte('\n');
            return stdout.flush();
        }
        if (interactive_ask) {
            const text = session.history.items[session.history.items.len - 1].content orelse "";
            try stdout.writeAll(text);
            if (text.len != 0 and text[text.len - 1] != '\n') try stdout.writeByte('\n');
            return stdout.flush();
        }
        if (json) {
            const text = session.history.items[session.history.items.len - 1].content orelse "";
            const answer = if (goal_check) |command| try @import("session/goal.zig").verify(&session, init.arena.allocator(), command, text) else text;
            try JsonEvent.write(.{ .end = .{
                .text = answer,
                .usage = session.usage,
                .steps = session.steps,
                .timing = session.summary.?.timing,
            } }, stdout);
            return;
        }
        try stdout.print("\n", .{});
        try stdout.flush();
        const u = session.usage;
        std.debug.print("[{s}] turn: {d} step{s}, in={d} (cache hit {d}) out={d}\n", .{
            cfg.model, session.steps, if (session.steps == 1) "" else "s", u.prompt_tokens, u.prompt_cache_hit_tokens, u.completion_tokens,
        });
        return;
    }

    // Capture the on-disk path before the binary can be replaced by a build or update.
    const a = init.arena.allocator();
    const reload_path = if (windows) "" else try std.process.executablePathAlloc(init.io, a);
    if (try tui.run(init, &session)) {
        const id = try a.dupe(u8, session.id);
        reload.* = try a.dupe([]const u8, if (effort) |value| &.{ reload_path, "--resume", id, "--effort", value } else &.{ reload_path, "--resume", id });
    }
}

const help =
    \\nib · a coding agent whose unit of work is a Run
    \\
    \\Usage:
    \\  nib [options]                         Open the TUI
    \\
++ (if (lite_supported) "  nib --lite [-c|--resume ID]            Open the experimental line interface\n" else "") ++
    \\  nib ask [options] [prompt|-]           Ask once; prompts on a terminal if omitted
    \\  nib js <code>                         Run sandbox JavaScript
    \\  nib login [service] [--device]        Sign in or store a key; no service lists them
    \\  nib plugin [list|install|uninstall|on|off] Manage extension packages
    \\  nib update [version]                  Upgrade in place
    \\  nib logout <service>                  Remove nib's stored credential
    \\  nib replay <session-id> --all [--json] Replay recorded Runs offline
    \\
    \\Options:
    \\  -h, --help            Show help
    \\  -V, --version         Show version
    \\  -c, --continue        Continue this directory's latest session
    \\  --resume <id>         Resume a session (32 lowercase hex characters)
    \\  --effort <level>      Set reasoning effort; /effort lists levels
    \\  --json                Stream NDJSON events (ask only)
    \\
    \\TUI: Enter sends · Shift+Enter adds a line · Esc cancels · Ctrl+O opens latest details · click a Run
    \\Type / for commands, /help for keys, /status for timing, cache and Codex usage.
    \\First run: nib, then /provider to sign in; /model picks a model.
    \\Setup: see README.md and docs/config.md.
    \\
;

var ask_cancel: std.atomic.Value(bool) = .init(false);

var ask_signal: std.atomic.Value(std.posix.SIG) = .init(.INT);

fn onSignal(signal: std.posix.SIG) callconv(.c) void {
    ask_signal.store(signal, .release);
    ask_cancel.store(true, .release);
}

extern "kernel32" fn SetConsoleCtrlHandler(handler: *const fn (u32) callconv(.winapi) std.os.windows.BOOL, add: std.os.windows.BOOL) callconv(.winapi) std.os.windows.BOOL;

fn onConsoleControl(event: u32) callconv(.winapi) std.os.windows.BOOL {
    switch (event) {
        0, 1 => ask_cancel.store(true, .release), // CTRL_C_EVENT and CTRL_BREAK_EVENT
        else => return .FALSE,
    }
    return .TRUE;
}

fn requireCredential(init: std.process.Init, cfg: provider.Config, detail: *?[]u8, resuming: bool) !void {
    if (@import("auth.zig").current(init.arena.allocator(), init.io, cfg).available()) return;
    if (!resuming and init.environ_map.get("NIB_PROVIDER") == null) {
        detail.* = try init.gpa.dupe(u8, "No provider · run nib login");
    } else if (cfg.provider == .codex) {
        detail.* = try init.gpa.dupe(u8, "codex: not signed in; run nib login codex.");
    } else {
        detail.* = try std.fmt.allocPrint(init.gpa, "{s}: no API key; set {s} or run nib login {s}.", .{ cfg.name(), cfg.api_key_env orelse "the provider key environment variable", cfg.name() });
    }
    return error.MissingApiKey;
}

fn validatePrompt(prompt: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(prompt)) return error.InvalidPromptUtf8;
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidArguments => "Invalid arguments · run nib --help",
        error.MissingPrompt => "Missing prompt · run nib --help",
        error.InvalidPromptUtf8 => "Prompt is not valid UTF-8",
        error.PromptTooLong => "Prompt is too long · use nib ask - for longer input",
        error.AgentSessionParentMismatch => "Cannot continue a session that is not a child of this parent session.",
        error.SessionBusy => "Session is busy in another process; wait for its current task to finish.",
        error.LiteRunNotFound => "No such Run in this session",
        error.LiteOutputUnavailable => "No saved output for this Run",
        error.InvalidSessionId => "Session ID must be exactly 32 lowercase hexadecimal characters.",
        error.InvalidReplayArguments => "Use nib replay <session-id> --run <step>:<run> [--script <file>] [--json], or nib replay <session-id> --all [--json].",
        error.ReplayMetadataNotFound => "No replay recording found for this Run; recording must be enabled when the original Run executes.",
        error.ReplayRunNotFound => "Run not found; step counts assistant messages across the entire session (1-based), run indexes tool_calls (0-based).",
        error.InvalidReasoningEffort, error.MissingReasoningEffort => "Use --effort default|off|none|minimal|low|medium|high|xhigh|max (model support varies).",
        error.UnknownService => "Unknown service · run nib login to list services",
        error.EmptyKey => "API key cannot be empty",
        error.WindowsLoginUnavailable => "The login command is unavailable on Windows; use /provider in the TUI or set your provider's API key environment variable.",
        error.WindowsTerminalRequired => "Run nib in a Windows terminal to use the TUI, or use nib ask.",
        error.WindowsWorkspaceUnavailable => "Workspace isolation is unavailable in the Windows preview.",
        error.SessionProviderMismatch => "Cannot resume this session with a different provider; use its original NIB_PROVIDER or start a new session.",
        error.SessionModelMismatch => "Cannot fork this session with a different model; use the parent session's model.",
        error.UnknownCodexModelContextWindow => "Unknown Codex model context window; set NIB_CONTEXT_WINDOW explicitly (see pi model catalog).",
        else => @errorName(err),
    };
}

test {
    if (lite_supported) _ = @import("cli/lite_status.zig");
    _ = @import("replay.zig");
    _ = @import("auth.zig");
    _ = @import("auth/store.zig");
    _ = @import("auth/oauth.zig");
    _ = @import("auth/codex.zig");
    _ = @import("auth/login.zig");
    _ = @import("auth/models.zig");
    _ = @import("auth/cli.zig");
    _ = sandbox;
    _ = provider;
    _ = config;
    _ = @import("provider/sse.zig");
    _ = @import("tools.zig");
    _ = @import("tools/policy.zig");
    _ = @import("tools/process.zig");
    _ = @import("tools/executable.zig");
    _ = @import("tools/walk.zig");
    _ = @import("tools/regex.zig");
    _ = @import("tools/grep.zig");
    _ = @import("tools/html.zig");
    _ = @import("tools/diff.zig");
    _ = @import("tools/agent/preview.zig");
    _ = @import("tui/agents.zig");
    _ = @import("tui/agent_view.zig");
    _ = @import("tui/editor.zig");
    _ = @import("tui/commands.zig");
    _ = @import("tui/reflect.zig");
    _ = @import("tui/transcript.zig");
    _ = @import("tui/viewport.zig");
    _ = @import("tui/menu.zig");
    _ = @import("tui/provider_flow.zig");
    _ = @import("tui/providers.zig");
    _ = @import("tui/status.zig");
    _ = @import("tui/view.zig");
    _ = @import("tui/selection.zig");
    _ = @import("session.zig");
    _ = @import("session/profile.zig");
    _ = @import("update.zig");
}
