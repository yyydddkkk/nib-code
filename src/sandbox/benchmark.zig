const std = @import("std");
pub const enabled = @import("sandbox_probe_options").enabled;
pub const Search = struct {
    walk_ns: i64 = 0,
    compile_ns: i64 = 0,
    scan_wall_ns: i64 = 0,
    collect_ns: i64 = 0,
    entries_visited: u64 = 0,
    files_listed: u64 = 0,
    workers: u64 = 0,
    worker_init_ns: i64 = 0,
    read_ns: i64 = 0,
    match_ns: i64 = 0,
    materialize_ns: i64 = 0,
    files_scanned: u64 = 0,
    bytes_read: u64 = 0,

    pub fn merge(s: *Search, worker: Search) void {
        inline for (.{ "workers", "worker_init_ns", "read_ns", "match_ns", "materialize_ns", "files_scanned", "bytes_read" }) |field|
            @field(s, field) += @field(worker, field);
    }
};

pub threadlocal var search: ?*Search = null;

pub fn searchStart(io: std.Io, sample: ?*Search) i64 {
    if (comptime !enabled) return 0;
    return if (sample != null) @intCast(std.Io.Clock.awake.now(io).nanoseconds) else 0;
}

pub fn searchEnd(io: std.Io, sample: ?*Search, start: i64, comptime field: []const u8) void {
    if (comptime enabled) if (sample) |s| {
        @field(s, field) += searchStart(io, s) - start;
    };
}

pub const Slot = struct {
    search: Search = .{},
    enqueued: i64 = 0,
    dispatch: i64 = 0,
    spawn_begin: i64 = 0,
    spawn_end: i64 = 0,
    worker_enter: i64 = 0,
    tool_begin: i64 = 0,
    tool_end: i64 = 0,
    join_begin: i64 = 0,
    join_end: i64 = 0,
    deliver: i64 = 0,
    record_begin: i64 = 0,
    record_end: i64 = 0,
    bridge_begin: i64 = 0,
    bridge_end: i64 = 0,
    received: i64 = 0,
};

pub const Probe = struct {
    io: std.Io,
    slots: []Slot,
    invalid_ack: bool = false,

    pub fn now(p: *const Probe) i64 {
        return @intCast(std.Io.Clock.awake.now(p.io).nanoseconds);
    }

    // Eval and worker write distinct fields; readers wait until eval has joined all workers.
    pub fn mark(p: *Probe, index: usize, comptime field: []const u8) void {
        @field(p.slots[index], field) = p.now();
    }

    pub fn received(p: *Probe, index: usize) void {
        if (index >= p.slots.len or p.slots[index].received != 0) {
            p.invalid_ack = true;
            return;
        }
        p.mark(index, "received");
    }
};
