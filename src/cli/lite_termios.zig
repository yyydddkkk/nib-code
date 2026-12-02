const linux = @import("std").os.linux;

const signals = [_]linux.SIG{ .INT, .TERM, .HUP, .QUIT };
var saved: linux.termios = undefined;

pub const Guard = struct {
    previous: [signals.len]linux.Sigaction = undefined,
    installed: usize = 0,

    pub fn enable() ?Guard {
        if (linux.errno(linux.tcgetattr(0, &saved)) != .SUCCESS) return null;
        var raw = saved;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.IEXTEN = false;
        raw.cc[@backingInt(linux.V.MIN)] = 1;
        raw.cc[@backingInt(linux.V.TIME)] = 0;
        raw.cc[@backingInt(linux.V.SUSP)] = 0;
        const action: linux.Sigaction = .{ .handler = .{ .handler = interrupted }, .mask = linux.sigemptyset(), .flags = linux.SA.RESETHAND };
        var guard: Guard = .{};
        for (signals, &guard.previous) |sig, *previous| {
            if (linux.errno(linux.sigaction(sig, &action, previous)) != .SUCCESS) {
                guard.restore();
                return null;
            }
            guard.installed += 1;
        }
        if (linux.errno(linux.tcsetattr(0, .NOW, &raw)) != .SUCCESS) {
            guard.restore();
            return null;
        }
        return guard;
    }

    pub fn restore(guard: *const Guard) void {
        _ = linux.tcsetattr(0, .NOW, &saved);
        for (signals[0..guard.installed], guard.previous[0..guard.installed]) |sig, *previous|
            _ = linux.sigaction(sig, previous, null);
    }
};

fn interrupted(sig: linux.SIG) callconv(.c) void {
    _ = linux.tcsetattr(0, .NOW, &saved);
    _ = linux.tgkill(linux.getpid(), linux.gettid(), sig);
}
