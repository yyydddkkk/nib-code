const std = @import("std");
const sandbox = @import("sandbox.zig");
const tools = @import("tools.zig");
const process = @import("tools/process.zig");
const jail = @import("tools/bash/jail.zig");
const b = sandbox.benchmark;

const Workload = struct {
    name: []const u8,
    tool: []const u8,
    calls: usize,
    recorded: bool,
    code: []const u8,
};

fn emit(out: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    if (@import("builtin").mode != .fast) @compileError("real-tool benchmark requires -Doptimize=ReleaseFast");
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], process.helper_command)) try process.helper(init.io, args[2..]);
    if (args.len > 1 and std.mem.eql(u8, args[1], jail.helper_command)) {
        try jail.helper(init.io, args[2..]);
        std.process.exit(126);
    }
    if (args.len != 6) return error.ExpectedManifestRecordingHomeSamplesWarmups;
    const io = init.io;
    const gpa = std.heap.c_allocator;
    const samples = try std.fmt.parseInt(usize, args[4], 10);
    const warmups = try std.fmt.parseInt(usize, args[5], 10);
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(1024 * 1024));
    defer gpa.free(manifest);
    const workloads = try std.json.parseFromSlice([]const Workload, gpa, manifest, .{});
    defer workloads.deinit();
    if (samples == 0 or workloads.value.len == 0) return error.EmptyBenchmark;
    for (workloads.value) |w| if (w.calls == 0 or w.calls > 200) return error.InvalidCallCount;

    var t: tools.Tools = .{
        .io = io,
        .home = args[3],
        .data_home = args[3],
        .environ = init.environ_map,
        .cfg = .{ .base_url = "", .model = "", .api_key = "", .sandbox = .{ .mode = .workspace } },
    };
    defer t.file_state.deinit(gpa);
    defer t.progress.deinit(gpa);
    var buf: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    const out = &stdout.interface;
    if (jail.unavailable(io) != null) return error.WorkspaceSandboxUnavailable;
    try emit(out, .{ .kind = "conditions", .sandbox = t.sandboxStatus(), .concurrency = sandbox.tool_concurrency });
    var slots: [200]b.Slot = undefined;
    var probe: b.Probe = .{ .io = io, .slots = &slots };
    const configurations = workloads.value.len * 2;
    var nonce: usize = 0;
    for (0..samples + warmups) |round| {
        for (0..configurations) |offset| {
            const configuration = (round + offset) % configurations;
            const w = workloads.value[configuration / 2];
            const traced = configuration % 2 == 1;
            nonce += 1;
            t.progress.clear(gpa);
            var scope: tools.RunScope = .{ .tools = &t, .id = nonce };
            defer scope.reads.deinit(gpa);
            defer scope.changes.discard(gpa);
            defer tools.clearImages(&scope.images, gpa);
            var recorder = sandbox.Recorder.init(gpa, io, args[2], w.recorded);
            defer recorder.deinit();
            @memset(&slots, .{});
            probe.slots = slots[0..w.calls];
            probe.invalid_ack = false;
            var timing: sandbox.RunTiming = .init(io, .now(io, .awake));
            var host = scope.hostWithPoll();
            host.timing = &timing;
            host.record = if (w.recorded) &recorder else null;
            host.benchmark_probe = if (traced) &probe else null;
            const begin = probe.now();
            if (w.recorded) recorder.begin(1, 0);
            const eval_begin = probe.now();
            const outcome = try sandbox.eval(gpa, io, w.code, .{}, host, null);
            const eval_end = probe.now();
            defer outcome.deinit(gpa);
            if (w.recorded) recorder.finish(if (outcome.ok) .ok else .@"error");
            const end = probe.now();
            if (!outcome.ok) {
                std.debug.print("{s}: {s}\n", .{ w.name, outcome.text });
                return error.InvalidResult;
            }
            if (!std.mem.eql(u8, outcome.text, "true") or timing.count != w.calls or timing.omitted != 0 or probe.invalid_ack or outcome.bash.failed != 0) return error.InvalidResult;
            for (timing.entries[0..timing.count]) |call| {
                if (!call.ok or !call.dispatched or !std.mem.eql(u8, call.name, w.tool)) return error.InvalidCall;
            }
            if (t.jail_unavailable.load(.acquire) != 0) return error.WorkspaceSandboxUnavailable;
            if (w.recorded) {
                if (!recorder.enabled or recorder.incomplete or recorder.seq != w.calls or recorder.seen.count() != w.calls or recorder.offset == 0) return error.RecordingFailed;
                try std.Io.Dir.cwd().deleteFile(io, args[2]);
            }
            if (traced) for (probe.slots) |s| {
                if (!(eval_begin <= s.enqueued and s.enqueued <= s.tool_begin and s.tool_begin <= s.tool_end and s.tool_end <= s.bridge_begin and s.bridge_begin <= s.bridge_end and s.bridge_end <= s.received and s.received <= eval_end)) return error.InvalidStageOrder;
            };
            if (round >= warmups) try emit(out, .{
                .kind = "run",
                .workload = w.name,
                .round = round - warmups,
                .traced = traced,
                .calls = w.calls,
                .run_ns = end - begin,
                .eval_ns = eval_end - eval_begin,
                .before_eval_ns = eval_begin - begin,
                .record_finish_ns = end - eval_end,
                .result_bytes = timing.tool_bytes,
                .record_bytes = recorder.offset,
                .slots = if (traced) probe.slots else &.{},
            });
        }
    }
}
