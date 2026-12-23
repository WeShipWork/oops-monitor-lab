const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const net = @import("net.zig");

const max_tail: usize = 2048;
const grace_ms: i64 = 200;

const Actions = extern struct { room: [128]u8 align(16) };

extern "c" fn posix_spawnp(pid: *c.pid_t, file: [*:0]const u8, actions: *const Actions, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn posix_spawn_file_actions_init(actions: *Actions) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(actions: *Actions, from: c_int, to: c_int) c_int;

var child_pid: std.atomic.Value(i32) = .init(0);
var bell: [2]posix.fd_t = .{ -1, -1 };

fn forward(sig: posix.SIG) callconv(.c) void {
    const pid = child_pid.load(.seq_cst);
    if (pid > 0) _ = c.kill(pid, sig);
}

fn ring(_: posix.SIG) callconv(.c) void {
    const saved = c._errno().*;
    _ = c.write(bell[1], "x", 1);
    c._errno().* = saved;
}

fn handle(sig: posix.SIG, handler: *const fn (posix.SIG) callconv(.c) void) void {
    const act: posix.Sigaction = .{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(sig, &act, null);
}

fn pipe(quiet: bool) ?[2]posix.fd_t {
    var ends: [2]posix.fd_t = undefined;
    if (c.pipe(&ends) != 0) return null;
    for (ends) |fd| {
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
        if (quiet) _ = c.fcntl(fd, c.F.SETFL, nonblock);
    }
    return ends;
}

const Tail = struct {
    room: [max_tail]u8 = undefined,
    len: usize = 0,

    fn add(self: *Tail, data: []const u8) void {
        const fresh = data[data.len -| max_tail..];
        const keep = @min(self.len, max_tail - fresh.len);
        std.mem.copyForwards(u8, self.room[0..keep], self.room[self.len - keep .. self.len]);
        @memcpy(self.room[keep..][0..fresh.len], fresh);
        self.len = keep + fresh.len;
    }
};

pub const Outcome = union(enum) {
    refused: []const u8,
    exited: struct { code: u8, tail: []const u8 },
};

var tail: Tail = .{};

fn secret(entry: []const u8) bool {
    return std.mem.startsWith(u8, entry, "OOPS_HEARTBEAT_URL=") or std.mem.startsWith(u8, entry, "OOPS_TOKEN=");
}

fn reap(pid: c.pid_t, how: c_int) ?u8 {
    var status: c_int = 0;
    while (true) {
        const got = c.waitpid(pid, &status, how);
        if (got == 0) return null;
        if (got < 0) {
            if (posix.errno(got) == .INTR) continue;
            return 1;
        }
        const raw: u32 = @bitCast(status);
        const sig = raw & 0x7f;
        return @truncate(if (sig == 0) raw >> 8 else 128 + sig);
    }
}

fn relay(fd: posix.fd_t, echo: *const fn ([]const u8) void) bool {
    var chunk: [4096]u8 = undefined;
    const n = c.read(fd, &chunk, chunk.len);
    if (n < 0) return posix.errno(n) == .INTR;
    if (n == 0) return false;
    const data = chunk[0..@intCast(n)];
    echo(data);
    tail.add(data);
    return true;
}

pub fn run(gpa: std.mem.Allocator, argv: []const [*:0]const u8, environ: []const ?[*:0]const u8, echo: *const fn ([]const u8) void) !Outcome {
    const args = try gpa.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, args) |from, *to| to.* = from;
    const envp = try gpa.allocSentinel(?[*:0]const u8, environ.len, null);
    var kept: usize = 0;
    for (environ) |entry| {
        if (secret(std.mem.span(entry.?))) continue;
        envp[kept] = entry;
        kept += 1;
    }
    envp[kept] = null;

    const err_pipe = pipe(false) orelse return .{ .refused = "SystemResources" };
    bell = pipe(true) orelse return .{ .refused = "SystemResources" };
    for ([_]posix.SIG{ .HUP, .INT, .QUIT, .TERM }) |sig| handle(sig, forward);
    handle(.CHLD, ring);

    var actions: Actions = undefined;
    _ = posix_spawn_file_actions_init(&actions);
    _ = posix_spawn_file_actions_adddup2(&actions, err_pipe[1], posix.STDERR_FILENO);
    var pid: c.pid_t = 0;
    const failed: c.E = @fromBackingInt(@intCast(posix_spawnp(&pid, argv[0], &actions, null, args.ptr, envp.ptr)));
    _ = c.close(err_pipe[1]);
    switch (failed) {
        .SUCCESS => {},
        .NOENT => return .{ .refused = "FileNotFound" },
        .ACCES => return .{ .refused = "AccessDenied" },
        .NOEXEC => return .{ .refused = "InvalidExe" },
        else => return .{ .refused = "SystemResources" },
    }
    child_pid.store(pid, .seq_cst);

    var code: ?u8 = null;
    var stop: i64 = 0;
    var open = true;
    while (true) {
        if (code == null) {
            code = reap(pid, c.W.NOHANG);
            if (code != null) {
                child_pid.store(0, .seq_cst);
                stop = net.nowMs() + grace_ms;
            }
        }
        if (code != null and (!open or net.nowMs() >= stop)) break;
        var fds = [2]c.pollfd{
            .{ .fd = if (open) err_pipe[0] else -1, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = bell[0], .events = c.POLL.IN, .revents = 0 },
        };
        const wait: c_int = if (code == null) -1 else @intCast(@max(0, stop - net.nowMs()));
        if (c.poll(&fds, 2, wait) <= 0) continue;
        if (fds[0].revents != 0) open = relay(err_pipe[0], echo);
        if (fds[1].revents != 0) {
            var drop: [64]u8 = undefined;
            _ = c.read(bell[0], &drop, drop.len);
        }
    }
    return .{ .exited = .{ .code = code.?, .tail = tail.room[0..tail.len] } };
}
