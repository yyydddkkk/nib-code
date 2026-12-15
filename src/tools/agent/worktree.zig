const std = @import("std");
const tools = @import("../../tools.zig");
const Tools = tools.Tools;
const jail = @import("../bash/jail.zig");
const process = @import("../process.zig");
const Allocator = std.mem.Allocator;
const Cancel = *const std.atomic.Value(bool);
const cwd = std.Io.Dir.cwd;

pub const Request = struct {
    use: ?[]const u8 = null,
    create: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    base: ?[]const u8 = null,

    pub fn valid(req: Request) bool {
        if (req.use != null) return req.create == null and req.branch == null and req.base == null;
        if (req.create == null) return false;
        const branch = req.branch orelse return false;
        const base = req.base orelse return false;
        return branch.len != 0 and branch[0] != '-' and base.len != 0 and
            std.mem.indexOfScalar(u8, branch, 0) == null and std.mem.indexOfScalar(u8, base, 0) == null;
    }
};

pub const Binding = struct {
    root: []const u8,
    gitdir: []const u8,
    common: []const u8,
    head: []const u8,
    base_revision: ?[]const u8 = null,
    root_inode: std.Io.File.INode,
    gitdir_inode: std.Io.File.INode,

    pub fn eql(b: Binding, other: Binding) bool {
        return b.root_inode == other.root_inode and b.gitdir_inode == other.gitdir_inode and
            std.mem.eql(u8, b.root, other.root) and std.mem.eql(u8, b.gitdir, other.gitdir) and
            std.mem.eql(u8, b.common, other.common) and std.mem.eql(u8, b.head, other.head);
    }

    pub fn acquire(b: Binding, t: *Tools, gpa: Allocator, dir: []const u8) !std.Io.File {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        if (!std.mem.eql(u8, dir, b.root)) return error.WorktreeMismatch;
        const lock = cwd().openFile(t.io, b.gitdir, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
            if (err == error.WouldBlock) return error.WorktreeBusy;
            return err;
        };
        errdefer lock.close(t.io);
        if (!b.eql(try inspect(t, scratch.allocator(), t.cancelFlag(), dir))) return error.WorktreeChanged;
        return lock;
    }
};

pub fn clearGitOverrides(env: *std.process.Environ.Map) void {
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES" }) |name| _ = env.swapRemove(name);
}

fn git(t: *Tools, a: Allocator, cancel: Cancel, dir: []const u8, op: enum { inspect, base, add }, argv: []const []const u8) ![]const u8 {
    if (cancel.load(.acquire)) return error.Canceled;
    var env = try (t.environ orelse return error.AgentEnvironmentUnavailable).clone(a);
    defer env.deinit();
    clearGitOverrides(&env);
    const result = try process.run(a, t.io, .{
        .spawn = .{ .argv = try t.sandboxedArgv(a, argv), .cwd = .{ .path = dir }, .environ_map = &env, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore },
        .strip_api_key = if (t.cfg) |cfg| cfg.api_key_env else null,
        .cancel = cancel,
        .timeout_ms = if (op == .add) 1_800_000 else 10_000,
    });
    if (result.stop) |err| return err;
    if (!result.term.success()) return switch (op) {
        .inspect => error.InvalidGitWorktree,
        .base => error.InvalidWorktreeBase,
        .add => error.WorktreeAddFailed,
    };
    return result.output;
}

pub fn porcelainStatus(t: *Tools, a: Allocator, cancel: Cancel, root: []const u8) ![]const u8 {
    return git(t, a, cancel, root, .inspect, &.{
        "git", "--no-optional-locks", "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "--untracked-files=normal", "-z",
    });
}

pub fn commitId(t: *Tools, a: Allocator, cancel: Cancel, project: []const u8, base: []const u8) ![]const u8 {
    const rev = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{base});
    const output = try git(t, a, cancel, project, .base, &.{ "git", "rev-parse", "--verify", "--end-of-options", rev });
    return std.mem.trimEnd(u8, output, "\r\n");
}

pub fn includes(t: *Tools, a: Allocator, root: []const u8, revision: []const u8, ancestor: []const u8) !bool {
    _ = git(t, a, t.cancelFlag(), root, .inspect, &.{ "git", "merge-base", "--is-ancestor", ancestor, revision }) catch |err| switch (err) {
        error.InvalidGitWorktree => return false,
        else => return err,
    };
    return true;
}

pub fn observe(t: *Tools, a: Allocator, cancel: Cancel, root: []const u8, row: *@import("../../session/log/schema.zig").AgentHandoff) !void {
    const output = try git(t, a, cancel, root, .inspect, &.{ "git", "--no-optional-locks", "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "--untracked-files=normal", "-z" });
    var lines = std.mem.splitScalar(u8, output, 0);
    const prefix = "# branch.oid ";
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) {
            const oid = line[prefix.len..];
            if (oid.len == 40 or oid.len == 64) row.revision = oid;
        } else if (line.len != 0 and line[0] != '#') {
            row.dirty = true;
            return;
        }
    }
    if (row.revision != null) row.dirty = false;
}

pub fn cleanRevision(t: *Tools, a: Allocator) !?[]const u8 {
    const root = try std.process.currentPathAlloc(t.io, a);
    const status = try git(t, a, t.cancelFlag(), root, .inspect, &.{ "git", "status", "--porcelain", "-z" });
    if (status.len > 0) return null;
    return std.mem.trimEnd(u8, try git(t, a, t.cancelFlag(), root, .inspect, &.{ "git", "rev-parse", "--verify", "HEAD" }), "\r\n");
}

fn inspect(t: *Tools, a: Allocator, cancel: Cancel, root: []const u8) !Binding {
    const paths = try git(t, a, cancel, root, .inspect, &.{ "git", "rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir" });
    var lines = std.mem.splitScalar(u8, paths, '\n');
    var canonical: [3][]const u8 = undefined;
    for (&canonical) |*path| {
        const raw = lines.next() orelse return error.InvalidGitWorktree;
        if (!std.fs.path.isAbsolute(raw)) return error.InvalidGitWorktree;
        path.* = try cwd().realPathFileAlloc(t.io, raw, a);
    }
    if (lines.rest().len != 0 or !std.mem.eql(u8, root, canonical[0])) return error.ExpectedWorktreeRoot;
    const head_path = try std.fs.path.join(a, &.{ canonical[1], "HEAD" });
    const head = try cwd().readFileAlloc(t.io, head_path, a, .limited(4096));
    return .{
        .root = root,
        .gitdir = canonical[1],
        .common = canonical[2],
        .head = std.mem.trimEnd(u8, head, "\r\n"),
        .root_inode = (try cwd().statFile(t.io, root, .{})).inode,
        .gitdir_inode = (try cwd().statFile(t.io, canonical[1], .{})).inode,
    };
}

pub fn resolve(t: *Tools, a: Allocator, cancel: Cancel, req: Request) !Binding {
    const path = req.use orelse req.create.?;
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidWorktreePath;
    const here = try std.process.currentPathAlloc(t.io, a);
    const project = try @import("../../session/instructions.zig").projectRoot(t.io, a, here);
    const parent = try inspect(t, a, cancel, project);
    const root = if (req.use != null) try cwd().realPathFileAlloc(t.io, path, a) else if (std.fs.path.dirname(path) == null)
        try managedDestination(t, a, parent, path)
    else
        try destination(t, a, path);
    if (std.mem.eql(u8, root, project)) return error.SameWorktree;
    if (try t.checkWritable(a, root) != null) return error.WorktreeOutsideWritableRoots;
    try t.checkCredentialPath(a, root);
    try t.checkCredentialPath(a, try tools.normalizedPath(t.io, a, try std.fs.path.join(a, &.{ root, "auth.json" })));

    if (req.create != null) {
        if (jail.allows(&.{parent.common}, root)) return error.InvalidWorktreePath;
        if (t.sandboxEnabled() and jail.unavailable(t.io) != null) return error.WorktreeSandboxUnavailable;
        const commit = try commitId(t, a, cancel, project, req.base.?);
        _ = try git(t, a, cancel, project, .add, &.{ "git", "worktree", "add", "-b", req.branch.?, "--", root, commit });
    }
    const list = try git(t, a, cancel, project, .inspect, &.{ "git", "worktree", "list", "--porcelain", "-z" });
    const base = try listedRevision(list, root);
    var target = try inspect(t, a, cancel, root);
    target.base_revision = base;
    if (!std.mem.eql(u8, parent.common, target.common) or std.mem.eql(u8, parent.gitdir, target.gitdir)) return error.WorktreeMismatch;
    if (req.branch) |branch| {
        const expected = try std.fmt.allocPrint(a, "ref: refs/heads/{s}", .{branch});
        if (!std.mem.eql(u8, target.head, expected)) return error.WorktreeChanged;
    }
    return target;
}

fn managedDestination(t: *Tools, a: Allocator, repo: Binding, name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidWorktreePath;
    const home = try cwd().realPathFileAlloc(t.io, t.data_home orelse return error.MissingDataHome, a);
    const project = std.fs.path.basename(std.fs.path.dirname(repo.common) orelse repo.root);
    const key = try std.fmt.allocPrint(a, "{s}-{x}", .{ project, std.hash.Wyhash.hash(0, repo.common) });
    const dir = try std.fs.path.join(a, &.{ home, "worktrees", key });
    if (try t.checkWritable(a, dir) != null) return error.WorktreeOutsideWritableRoots;
    if (!std.mem.eql(u8, dir, try tools.normalizedPath(t.io, a, dir))) return error.InvalidWorktreePath;
    try cwd().createDirPath(t.io, dir);
    return destination(t, a, try std.fs.path.join(a, &.{ dir, name }));
}

fn destination(t: *Tools, a: Allocator, path: []const u8) ![]const u8 {
    const parent = try cwd().realPathFileAlloc(t.io, std.fs.path.dirname(path) orelse ".", a);
    const root = try std.fs.path.join(a, &.{ parent, std.fs.path.basename(path) });
    if (cwd().statFile(t.io, root, .{ .follow_symlinks = false })) |_| {
        return error.WorktreeDestinationExists;
    } else |err| if (err != error.FileNotFound) return err;
    if (std.mem.indexOfScalar(u8, root, '\n') != null) return error.InvalidWorktreePath;
    return root;
}

fn listedRevision(list: []const u8, root: []const u8) !?[]const u8 {
    const prefix = "worktree ";
    var fields = std.mem.splitScalar(u8, list, 0);
    while (fields.next()) |field| {
        if (!std.mem.startsWith(u8, field, prefix) or !std.mem.eql(u8, field[prefix.len..], root)) continue;
        const head = fields.next() orelse return null;
        if (!std.mem.startsWith(u8, head, "HEAD ")) return null;
        const oid = head["HEAD ".len..];
        if (std.mem.allEqual(u8, oid, '0')) return null;
        return oid;
    }
    return error.UnregisteredWorktree;
}

test "worktree lookup matches a full NUL-delimited checkout path" {
    const entries = "worktree /main\x00HEAD abc\x00\x00worktree /feat one\x00HEAD def\x00detached\x00\x00";
    try std.testing.expectEqualStrings("def", (try listedRevision(entries, "/feat one")).?);
    try std.testing.expectError(error.UnregisteredWorktree, listedRevision(entries, "/feat"));
    try std.testing.expectError(error.UnregisteredWorktree, listedRevision(entries, "/feat one/src"));
}
