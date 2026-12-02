const std = @import("std");
const linux = std.os.linux;
const session_fd = 3;
const executable = "/proc/self/exe";
pub const fingerprint_len = 16;
const flag: [6]u8 linksection(".rodata.lite_start") = "--lite".*;
const continue_short: [2]u8 linksection(".rodata.lite_start") = "-c".*;
const continue_long: [10]u8 linksection(".rodata.lite_start") = "--continue".*;
const resume_flag: [8]u8 linksection(".rodata.lite_start") = "--resume".*;

pub fn isFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, &flag);
}

const Resume = union(enum) {
    fresh,
    latest,
    id: [32:0]u8,
};

pub fn run(args: []const [*:0]const u8) !void {
    var session: Resume = switch (args.len) {
        0 => .fresh,
        1 => if (std.mem.eql(u8, std.mem.span(args[0]), &continue_short) or std.mem.eql(u8, std.mem.span(args[0]), &continue_long)) .latest else return error.InvalidArguments,
        2 => if (std.mem.eql(u8, std.mem.span(args[0]), &resume_flag)) .{ .id = try sessionId(std.mem.span(args[1])) } else return error.InvalidArguments,
        else => return error.InvalidArguments,
    };

    var last_banner: [fingerprint_len:0]u8 = @splat(0);
    var input: [16 * 1024]u8 = undefined;
    while (true) {
        const line = readPrompt(&input) catch |err| switch (err) {
            error.PromptTooLong => {
                try writeAll(1, "nib: Prompt exceeds the line limit\n");
                continue;
            },
            error.InvalidPromptUtf8 => {
                try writeAll(1, "nib: Prompt is not valid UTF-8\n");
                continue;
            },
            else => return err,
        } orelse return;
        const prompt = std.mem.trim(u8, line, " \t\r");
        if (prompt.len == 0) continue;
        if (std.mem.eql(u8, prompt, "/quit")) return;
        const command = prompt[0 .. std.mem.indexOfAny(u8, prompt, " \t") orelse prompt.len];
        if (std.mem.eql(u8, command, "/help")) {
            try writeAll(1, "/help       List commands\n/status     Show model, effort and Fast settings\n/run N      Show saved output for Run N\n/quit       Exit\n");
        } else if (std.mem.eql(u8, command, "/status")) {
            if (!std.mem.eql(u8, prompt, command)) {
                try writeAll(1, "nib: Use /status\n");
                continue;
            }
            const argv = [_:null]?[*:0]const u8{ executable, "__lite_status" };
            try runCommand(&argv);
        } else if (std.mem.eql(u8, command, "/run")) {
            try showRun(std.mem.trim(u8, prompt[command.len..], " \t"), &session);
        } else {
            try turn(prompt, &session, &last_banner);
        }
    }
}

fn showRun(number: []const u8, session: *const Resume) !void {
    var arg: [20:0]u8 = undefined;
    if (number.len == 0 or number.len > 20 or std.mem.indexOfNone(u8, number, "0123456789") != null or std.mem.indexOfNone(u8, number, "0") == null)
        return writeAll(1, "nib: Use /run N (for example, /run 1)\n");
    const id: [*:0]const u8 = switch (session.*) {
        .fresh => return writeAll(1, "nib: No runs in this session yet\n"),
        .latest => "-c",
        .id => |*id| id,
    };
    @memcpy(arg[0..number.len], number);
    arg[number.len] = 0;
    const argv = [_:null]?[*:0]const u8{ executable, "__lite_show_run", id, arg[0..number.len :0] };
    try runCommand(&argv);
}

fn runCommand(argv: [*:null]const ?[*:0]const u8) !void {
    var old_int: std.posix.Sigaction = undefined;
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = ignoreSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, &old_int);
    defer std.posix.sigaction(.INT, &old_int, null);
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return error.LiteForkFailed;
    if (pid == 0) exec(argv);
    _ = wait(@intCast(pid));
}

fn readPrompt(buffer: []u8) !?[]const u8 {
    if (@import("lite_input.zig").columns() != null) {
        if (@import("lite_termios.zig").Guard.enable()) |guard| {
            defer guard.restore();
            return @import("lite_input.zig").readPrompt(buffer);
        }
    }
    const erase = @import("input_mode.zig").InputMode.enable();
    defer if (erase) |guard| guard.restore();
    try writeAll(1, &@import("lite_input.zig").prompt);
    return readLine(buffer);
}

fn readLine(buffer: []u8) !?[]const u8 {
    var len: usize = 0;
    var byte: [1]u8 = undefined;
    var overflow = false;
    while (try read(0, &byte) != 0) {
        if (byte[0] == '\n') break;
        if (len == buffer.len) {
            overflow = true;
        } else {
            buffer[len] = byte[0];
            len += 1;
        }
    } else if (len == 0) return null;
    if (overflow) return error.PromptTooLong;
    return buffer[0..len];
}

fn sessionId(text: []const u8) ![32:0]u8 {
    if (text.len != 32 or std.mem.indexOfNone(u8, text, "0123456789abcdef") != null) return error.InvalidSessionId;
    var id: [32:0]u8 = undefined;
    @memcpy(id[0..32], text);
    id[32] = 0;
    return id;
}

pub fn sendTurnState(id: []const u8, fingerprint: *const [fingerprint_len]u8) !void {
    defer _ = linux.close(session_fd);
    try writeAll(session_fd, id);
    try writeAll(session_fd, fingerprint);
}

fn turn(prompt: []const u8, session: *Resume, last_banner: *[fingerprint_len:0]u8) !void {
    var old_int: std.posix.Sigaction = undefined;
    var old_pipe: std.posix.Sigaction = undefined;
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = ignoreSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, &old_int);
    defer std.posix.sigaction(.INT, &old_int, null);
    std.posix.sigaction(.PIPE, &action, &old_pipe);
    defer std.posix.sigaction(.PIPE, &old_pipe, null);

    var argv = [_:null]?[*:0]const u8{ executable, "__lite_turn", last_banner, "ask", "-", null, null };
    switch (session.*) {
        .fresh => {},
        .latest => argv[5] = "--continue",
        .id => |*id| {
            argv[5] = "--resume";
            argv[6] = id;
        },
    }
    const input_pipe = try makePipe();
    errdefer {
        _ = linux.close(input_pipe[0]);
        _ = linux.close(input_pipe[1]);
    }
    const id_pipe = try makePipe();
    errdefer {
        _ = linux.close(id_pipe[0]);
        _ = linux.close(id_pipe[1]);
    }
    const fork = linux.fork();
    if (linux.errno(fork) != .SUCCESS) return error.LiteForkFailed;
    if (fork == 0) {
        if (linux.errno(linux.dup2(input_pipe[0], 0)) != .SUCCESS or linux.errno(linux.dup2(id_pipe[1], session_fd)) != .SUCCESS) linux.exit(126);
        exec(&argv);
    }
    const pid: linux.pid_t = @intCast(fork);
    _ = linux.close(input_pipe[0]);
    _ = linux.close(id_pipe[1]);
    writeAll(input_pipe[1], prompt) catch {};
    _ = linux.close(input_pipe[1]);
    var state: [32 + fingerprint_len]u8 = undefined;
    var len: usize = 0;
    while (len < state.len) {
        const n = read(id_pipe[0], state[len..]) catch break;
        if (n == 0) break;
        len += n;
    }
    _ = linux.close(id_pipe[0]);
    const status = wait(pid);
    if (len == state.len) {
        session.* = .{ .id = sessionId(state[0..32]) catch return error.LiteInvalidWorkerSession };
        @memcpy(last_banner[0..fingerprint_len], state[32..]);
    }
    if (status != 0) writeAll(1, "\n") catch {};
}

fn exec(argv: [*:null]const ?[*:0]const u8) noreturn {
    _ = linux.execve(executable, argv, std.c.environ);
    writeAll(2, "nib: Could not start worker\n") catch {};
    linux.exit(126);
}

fn wait(pid: linux.pid_t) i32 {
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    return status;
}

fn makePipe() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.LitePipeFailed;
    return fds;
}

pub fn read(fd: linux.fd_t, bytes: []u8) !usize {
    while (true) {
        const rc = linux.read(fd, bytes.ptr, bytes.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.LiteReadFailed,
        }
    }
}

pub fn writeAll(fd: linux.fd_t, bytes: []const u8) !void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.write(fd, bytes[sent..].ptr, bytes.len - sent);
        switch (linux.errno(rc)) {
            .SUCCESS => sent += rc,
            .INTR => continue,
            else => return error.LiteWriteFailed,
        }
    }
}

fn ignoreSignal(_: std.posix.SIG) callconv(.c) void {}
