const posix = @import("std").posix;

pub const InputMode = struct {
    const signals = [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT };
    const fd = posix.STDIN_FILENO;

    // The prompt owns this snapshot until it restores the terminal and signal handlers.
    var saved: posix.termios = undefined;
    previous: [signals.len]posix.Sigaction = undefined,

    pub fn enable() ?InputMode {
        const original = posix.tcgetattr(fd) catch return null;
        if (!original.lflag.ICANON or original.iflag.IUTF8) return null;
        var enabled = original;
        enabled.iflag.IUTF8 = true;
        saved = original;
        var guard: InputMode = .{};
        const action: posix.Sigaction = .{
            .handler = .{ .handler = interrupted },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESETHAND,
        };
        for (signals, &guard.previous) |sig, *previous| posix.sigaction(sig, &action, previous);
        posix.tcsetattr(fd, .NOW, enabled) catch {
            guard.restore();
            return null;
        };
        return guard;
    }

    pub fn restore(guard: *const InputMode) void {
        posix.tcsetattr(fd, .NOW, saved) catch {};
        for (signals, &guard.previous) |sig, *previous| posix.sigaction(sig, previous, null);
    }

    fn interrupted(sig: posix.SIG) callconv(.c) void {
        posix.tcsetattr(fd, .NOW, saved) catch {};
        posix.raise(sig) catch {};
    }
};
