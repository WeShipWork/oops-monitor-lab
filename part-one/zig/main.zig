const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

const version = "0.2.0";
const default_origin = "https://oops.weship.work";
const default_timeout_ms: u64 = 5000;
const default_interval_ms: u64 = 250;
const default_deadline_ms: u64 = 60000;
const max_msg_len: usize = 512;
const max_stderr_tail_bytes: usize = 2048;
const stderr_grace_ms: u64 = 200;

var g_child_pid: std.atomic.Value(i32) = .init(0);

fn forwardSignalHandler(sig: posix.SIG) callconv(.c) void {
    const pid = g_child_pid.load(.seq_cst);
    if (pid > 0) {
        posix.kill(@intCast(pid), sig) catch {};
    }
}

fn installSignalForwarders() void {
    if (builtin.os.tag == .windows) return;
    const act: posix.Sigaction = .{
        .handler = .{ .handler = forwardSignalHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    const sigs = [_]posix.SIG{ .HUP, .INT, .QUIT, .TERM };
    for (sigs) |s| {
        posix.sigaction(s, &act, null);
    }
}

fn writeAllDirect(fd: posix.fd_t, data: []const u8) void {
    var written: usize = 0;
    while (written < data.len) {
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.write(fd, data[written..].ptr, data.len - written);
            const err = posix.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) return;
            written += rc;
        } else {
            const rc = std.c.write(fd, data[written..].ptr, data.len - written);
            if (rc < 0) {
                if (posix.errno(rc) == .INTR) continue;
                return;
            }
            if (rc == 0) return;
            written += @intCast(rc);
        }
    }
}

fn writeStdout(data: []const u8) void {
    writeAllDirect(posix.STDOUT_FILENO, data);
}

fn writeStderr(data: []const u8) void {
    writeAllDirect(posix.STDERR_FILENO, data);
}

fn collapseUtf8All(allocator: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_ws = true;
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        const is_ws = ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
        if (is_ws) {
            if (!in_ws and out.items.len > 0) {
                try out.append(allocator, ' ');
                in_ws = true;
            }
            i += 1;
            continue;
        }
        if (ch < 0x80) {
            try out.append(allocator, ch);
            in_ws = false;
            i += 1;
            continue;
        }
        const cp_len = std.unicode.utf8ByteSequenceLength(ch) catch {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            in_ws = false;
            i += 1;
            continue;
        };
        if (i + cp_len <= raw.len and (std.unicode.utf8Decode(raw[i .. i + cp_len]) catch null) != null) {
            try out.appendSlice(allocator, raw[i .. i + cp_len]);
            in_ws = false;
            i += cp_len;
        } else {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            in_ws = false;
            i += 1;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

fn utf8FloorBoundary(s: []const u8, max_bytes: usize) usize {
    if (s.len <= max_bytes) return s.len;
    var idx = max_bytes;
    while (idx > 0 and (s[idx] & 0xc0) == 0x80) : (idx -= 1) {}
    return idx;
}

fn utf8CeilBoundary(s: []const u8, start_bytes: usize) usize {
    if (start_bytes >= s.len) return s.len;
    var idx = start_bytes;
    while (idx < s.len and (s[idx] & 0xc0) == 0x80) : (idx += 1) {}
    return idx;
}

fn capHead(allocator: Allocator, raw: []const u8) ![]u8 {
    const clean = try collapseUtf8All(allocator, raw);
    defer allocator.free(clean);
    const end = utf8FloorBoundary(clean, max_msg_len);
    return try allocator.dupe(u8, clean[0..end]);
}

fn capWithTail(allocator: Allocator, prefix: []const u8, raw_tail: []const u8) ![]u8 {
    const clean = try collapseUtf8All(allocator, raw_tail);
    defer allocator.free(clean);
    if (clean.len == 0) {
        return try allocator.dupe(u8, prefix);
    }
    if (prefix.len + 2 + clean.len <= max_msg_len) {
        return try std.fmt.allocPrint(allocator, "{s}: {s}", .{ prefix, clean });
    }
    if (prefix.len + 5 >= max_msg_len) {
        return try allocator.dupe(u8, prefix[0..utf8FloorBoundary(prefix, max_msg_len)]);
    }
    const budget = max_msg_len - prefix.len - 5;
    const start = utf8CeilBoundary(clean, clean.len - budget);
    return try std.fmt.allocPrint(allocator, "{s}: ...{s}", .{ prefix, clean[start..] });
}

fn appendJsonEscaped(out: *std.ArrayList(u8), allocator: Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20 or ch == 0x7f) {
                    var esc: [6]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch}) catch unreachable;
                    try out.appendSlice(allocator, formatted);
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn buildPayload(
    allocator: Allocator,
    status: []const u8,
    msg: ?[]const u8,
    ping_ms: ?u64,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"status\":");
    try appendJsonEscaped(&out, allocator, status);
    if (msg) |m| {
        if (m.len > 0) {
            try out.appendSlice(allocator, ",\"msg\":");
            try appendJsonEscaped(&out, allocator, m);
        }
    }
    if (ping_ms) |p| {
        var num_buf: [32]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, ",\"ping\":{d}", .{p}) catch unreachable;
        try out.appendSlice(allocator, num);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn percentEncodeSegment(allocator: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (raw) |b| {
        const unreserved = (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or
            (b >= '0' and b <= '9') or b == '-' or b == '_' or b == '.' or b == '~';
        if (unreserved) {
            try out.append(allocator, b);
        } else {
            var esc: [3]u8 = undefined;
            const formatted = std.fmt.bufPrint(&esc, "%{X:0>2}", .{b}) catch unreachable;
            try out.appendSlice(allocator, formatted);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn resolveUrl(
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    raw_url: ?[]const u8,
    token: ?[]const u8,
    origin: ?[]const u8,
) !?[]u8 {
    if (raw_url) |u| {
        const t = std.mem.trim(u8, u, " \t\r\n");
        if (t.len > 0) return try allocator.dupe(u8, t);
    }
    if (token) |tok| {
        const t = std.mem.trim(u8, tok, " \t\r\n");
        if (t.len > 0) {
            const raw_origin = origin orelse environ.get("OOPS_ORIGIN") orelse default_origin;
            const trimmed_origin = std.mem.trimEnd(u8, std.mem.trim(u8, raw_origin, " \t\r\n"), "/");
            const encoded = try percentEncodeSegment(allocator, t);
            defer allocator.free(encoded);
            return try std.fmt.allocPrint(allocator, "{s}/ping/{s}", .{ trimmed_origin, encoded });
        }
    }
    if (environ.get("OOPS_HEARTBEAT_URL")) |env_url| {
        const t = std.mem.trim(u8, env_url, " \t\r\n");
        if (t.len > 0) return try allocator.dupe(u8, t);
    }
    return null;
}

fn setSockOptRaw(fd: posix.fd_t, level: i32, optname: u32, optval: *const anyopaque, optlen: u32) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.setsockopt(fd, level, optname, @ptrCast(optval), optlen);
    } else {
        _ = std.c.setsockopt(fd, level, optname, optval, optlen);
    }
}

fn configureSocket(req: *std.http.Client.Request, timeout_ms: u64) void {
    const conn = req.connection orelse return;
    const fd = conn.stream_writer.stream.socket.handle;
    const one: c_int = 1;
    setSockOptRaw(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, &one, @sizeOf(c_int));
    const effective = if (timeout_ms == 0) 1 else timeout_ms;
    const tv: posix.timeval = .{
        .sec = @intCast(effective / 1000),
        .usec = @intCast((effective % 1000) * 1000),
    };
    setSockOptRaw(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &tv, @sizeOf(posix.timeval));
    setSockOptRaw(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, &tv, @sizeOf(posix.timeval));
}

fn doHttpStatus(
    client: *std.http.Client,
    method: std.http.Method,
    target_url: []const u8,
    payload: ?[]const u8,
    content_type: ?[]const u8,
    timeout_ms: u64,
) ?u16 {
    const uri = std.Uri.parse(target_url) catch return null;
    var req = client.request(method, uri, .{
        .keep_alive = false,
        .redirect_behavior = if (method == .POST) .not_allowed else @enumFromInt(5),
        .headers = .{
            .content_type = if (content_type) |ct| .{ .override = ct } else .default,
            .user_agent = .{ .override = "oops-monitor/" ++ version ++ " (zig)" },
        },
    }) catch return null;
    defer req.deinit();

    configureSocket(&req, timeout_ms);

    if (payload) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var body_w = req.sendBody(&.{}) catch return null;
        body_w.writer.writeAll(body) catch return null;
        body_w.end() catch return null;
    } else {
        req.sendBodiless() catch return null;
    }

    var redir_buf: [4096]u8 = undefined;
    const resp = req.receiveHead(&redir_buf) catch return null;
    return @intFromEnum(resp.head.status);
}

fn sendHeartbeat(
    allocator: Allocator,
    client: *std.http.Client,
    target_url: []const u8,
    status: []const u8,
    msg: ?[]const u8,
    ping_ms: ?u64,
    timeout_ms: u64,
) bool {
    const body = buildPayload(allocator, status, msg, ping_ms) catch return false;
    defer allocator.free(body);
    const code = doHttpStatus(client, .POST, target_url, body, "application/json", timeout_ms) orelse return false;
    return code >= 200 and code < 300;
}

fn initClientWithProxies(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) std.http.Client {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    client.initDefaultProxies(arena, environ) catch {};
    return client;
}

fn readFlagValue(args: []const [:0]const u8, i: *usize, name: []const u8) ?[]const u8 {
    const arg: []const u8 = args[i.*];
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    i.* += 1;
    if (i.* >= args.len) return null;
    return args[i.*];
}

fn flagMatches(arg: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, arg, name)) return true;
    return arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=';
}

fn parsePosU64(raw: []const u8) ?u64 {
    const v = std.fmt.parseInt(u64, raw, 10) catch return null;
    return if (v > 0) v else null;
}

fn usage() void {
    writeStdout(
        \\oops-monitor - ultra-lightweight heartbeat reporter
        \\
        \\Usage:
        \\  oops-monitor ping --url <url> [--status up|down] [--msg <text>] [--ping <ms>] [--timeout <ms>]
        \\  oops-monitor until --url <url> --check-http <url> [--interval <ms>] [--deadline <ms>] [--timeout <ms>] [--msg <text>]
        \\  oops-monitor wrap --url <url> [--timeout <ms>] [--msg <text>] -- <command...>
        \\
    );
}

fn elapsedMs(io: Io, start: Io.Timestamp) u64 {
    const now = Io.Clock.awake.now(io);
    const ns = start.durationTo(now).toNanoseconds();
    if (ns <= 0) return 0;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn runPing(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    args: []const [:0]const u8,
) !u8 {
    var raw_url: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var status: []const u8 = "up";
    var ping_ms: ?u64 = null;
    var timeout_ms: u64 = default_timeout_ms;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (flagMatches(arg, "--url")) {
            raw_url = readFlagValue(args, &i, "--url") orelse {
                writeStderr("missing value for --url\n");
                return 2;
            };
        } else if (flagMatches(arg, "--token")) {
            token = readFlagValue(args, &i, "--token") orelse {
                writeStderr("missing value for --token\n");
                return 2;
            };
        } else if (flagMatches(arg, "--origin")) {
            origin = readFlagValue(args, &i, "--origin") orelse {
                writeStderr("missing value for --origin\n");
                return 2;
            };
        } else if (flagMatches(arg, "--status")) {
            status = readFlagValue(args, &i, "--status") orelse {
                writeStderr("missing value for --status\n");
                return 2;
            };
            if (!std.mem.eql(u8, status, "up") and !std.mem.eql(u8, status, "down")) {
                writeStderr("--status must be up or down\n");
                return 2;
            }
        } else if (flagMatches(arg, "--msg")) {
            msg = readFlagValue(args, &i, "--msg") orelse {
                writeStderr("missing value for --msg\n");
                return 2;
            };
        } else if (flagMatches(arg, "--ping")) {
            const v = readFlagValue(args, &i, "--ping") orelse {
                writeStderr("missing value for --ping\n");
                return 2;
            };
            ping_ms = std.fmt.parseInt(u64, v, 10) catch {
                writeStderr("--ping must be a non-negative integer\n");
                return 2;
            };
        } else if (flagMatches(arg, "--timeout")) {
            const v = readFlagValue(args, &i, "--timeout") orelse {
                writeStderr("missing value for --timeout\n");
                return 2;
            };
            timeout_ms = parsePosU64(v) orelse {
                writeStderr("--timeout must be a positive integer\n");
                return 2;
            };
        } else {
            writeStderr("unknown flag\n");
            return 2;
        }
    }

    const target_url = (try resolveUrl(gpa, environ, raw_url, token, origin)) orelse {
        writeStderr("provide --url <push-url>, --token <hb_token>, or OOPS_HEARTBEAT_URL\n");
        return 2;
    };
    defer gpa.free(target_url);

    const capped_msg = if (msg) |m| try capHead(gpa, m) else null;
    defer if (capped_msg) |m| gpa.free(m);

    var client = initClientWithProxies(gpa, arena, io, environ);
    defer client.deinit();

    return if (sendHeartbeat(gpa, &client, target_url, status, capped_msg, ping_ms, timeout_ms)) 0 else 1;
}

fn runUntil(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    args: []const [:0]const u8,
) !u8 {
    var raw_url: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var check_http: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var interval_ms: u64 = default_interval_ms;
    var deadline_ms: u64 = default_deadline_ms;
    var timeout_ms: u64 = default_timeout_ms;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (flagMatches(arg, "--url")) {
            raw_url = readFlagValue(args, &i, "--url") orelse return 2;
        } else if (flagMatches(arg, "--token")) {
            token = readFlagValue(args, &i, "--token") orelse return 2;
        } else if (flagMatches(arg, "--origin")) {
            origin = readFlagValue(args, &i, "--origin") orelse return 2;
        } else if (flagMatches(arg, "--check-http")) {
            check_http = readFlagValue(args, &i, "--check-http") orelse return 2;
        } else if (flagMatches(arg, "--interval")) {
            const v = readFlagValue(args, &i, "--interval") orelse return 2;
            interval_ms = parsePosU64(v) orelse return 2;
        } else if (flagMatches(arg, "--deadline")) {
            const v = readFlagValue(args, &i, "--deadline") orelse return 2;
            deadline_ms = parsePosU64(v) orelse return 2;
        } else if (flagMatches(arg, "--timeout")) {
            const v = readFlagValue(args, &i, "--timeout") orelse return 2;
            timeout_ms = parsePosU64(v) orelse return 2;
        } else if (flagMatches(arg, "--msg")) {
            msg = readFlagValue(args, &i, "--msg") orelse return 2;
        } else {
            writeStderr("unknown flag\n");
            return 2;
        }
    }

    const target_url = (try resolveUrl(gpa, environ, raw_url, token, origin)) orelse return 2;
    defer gpa.free(target_url);
    const check_url = check_http orelse return 2;
    const capped_msg = if (msg) |m| try capHead(gpa, m) else null;
    defer if (capped_msg) |m| gpa.free(m);

    var client = initClientWithProxies(gpa, arena, io, environ);
    defer client.deinit();

    const start = Io.Clock.awake.now(io);
    while (true) {
        const elapsed_before = elapsedMs(io, start);
        if (elapsed_before >= deadline_ms) {
            _ = sendHeartbeat(gpa, &client, target_url, "down", "until deadline exceeded", elapsed_before, timeout_ms);
            return 1;
        }
        const rem_ms = deadline_ms - elapsed_before;
        const req_timeout = @min(timeout_ms, rem_ms);

        if (doHttpStatus(&client, .GET, check_url, null, null, req_timeout)) |code| {
            const elapsed_after = elapsedMs(io, start);
            if (code >= 200 and code < 300 and elapsed_after <= deadline_ms) {
                return if (sendHeartbeat(gpa, &client, target_url, "up", capped_msg, elapsed_after, timeout_ms)) 0 else 1;
            }
        }

        const elapsed = elapsedMs(io, start);
        if (elapsed >= deadline_ms) {
            _ = sendHeartbeat(gpa, &client, target_url, "down", "until deadline exceeded", elapsed, timeout_ms);
            return 1;
        }

        const sleep_ms = @min(interval_ms, deadline_ms - elapsed);
        io.sleep(Io.Duration.fromMilliseconds(@intCast(sleep_ms)), .awake) catch {};
    }
}

const StderrReaderCtx = struct {
    fd: posix.fd_t,
    lock: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    buf: [max_stderr_tail_bytes]u8 = undefined,
    len: usize = 0,

    fn acquire(self: *StderrReaderCtx) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn release(self: *StderrReaderCtx) void {
        self.lock.store(false, .release);
    }

    fn appendTail(self: *StderrReaderCtx, data: []const u8) void {
        self.acquire();
        defer self.release();
        if (data.len >= max_stderr_tail_bytes) {
            @memcpy(&self.buf, data[data.len - max_stderr_tail_bytes .. data.len]);
            self.len = max_stderr_tail_bytes;
        } else if (self.len + data.len <= max_stderr_tail_bytes) {
            @memcpy(self.buf[self.len .. self.len + data.len], data);
            self.len += data.len;
        } else {
            const overflow = self.len + data.len - max_stderr_tail_bytes;
            const keep = self.len - overflow;
            std.mem.copyForwards(u8, self.buf[0..keep], self.buf[overflow..self.len]);
            @memcpy(self.buf[keep .. keep + data.len], data);
            self.len = max_stderr_tail_bytes;
        }
    }

    fn snapshot(self: *StderrReaderCtx, out: *[max_stderr_tail_bytes]u8) []const u8 {
        self.acquire();
        defer self.release();
        @memcpy(out[0..self.len], self.buf[0..self.len]);
        return out[0..self.len];
    }
};

fn stderrReaderMain(ctx: *StderrReaderCtx) void {
    defer ctx.done.store(true, .release);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n: usize = blk: {
            if (builtin.os.tag == .linux) {
                const rc = std.os.linux.read(ctx.fd, &chunk, chunk.len);
                const err = posix.errno(rc);
                if (err == .INTR) continue;
                if (err != .SUCCESS) break :blk 0;
                break :blk rc;
            } else {
                const rc = std.c.read(ctx.fd, &chunk, chunk.len);
                if (rc < 0) {
                    if (posix.errno(rc) == .INTR) continue;
                    break :blk 0;
                }
                break :blk @intCast(rc);
            }
        };
        if (n == 0) break;
        writeStderr(chunk[0..n]);
        ctx.appendTail(chunk[0..n]);
    }
}

fn runWrap(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    args: []const [:0]const u8,
) !u8 {
    var raw_url: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var timeout_ms: u64 = default_timeout_ms;
    var cmd_start: usize = args.len;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            cmd_start = i + 1;
            break;
        }
        if (arg.len == 0 or arg[0] != '-') {
            cmd_start = i;
            break;
        }
        if (flagMatches(arg, "--url")) {
            raw_url = readFlagValue(args, &i, "--url") orelse return 2;
        } else if (flagMatches(arg, "--token")) {
            token = readFlagValue(args, &i, "--token") orelse return 2;
        } else if (flagMatches(arg, "--origin")) {
            origin = readFlagValue(args, &i, "--origin") orelse return 2;
        } else if (flagMatches(arg, "--msg")) {
            msg = readFlagValue(args, &i, "--msg") orelse return 2;
        } else if (flagMatches(arg, "--timeout")) {
            const v = readFlagValue(args, &i, "--timeout") orelse return 2;
            timeout_ms = parsePosU64(v) orelse return 2;
        } else {
            writeStderr("unknown flag\n");
            return 2;
        }
    }

    const target_url = (try resolveUrl(gpa, environ, raw_url, token, origin)) orelse return 2;
    defer gpa.free(target_url);
    if (cmd_start >= args.len) return 2;

    const cmd_argv = try gpa.alloc([]const u8, args.len - cmd_start);
    defer gpa.free(cmd_argv);
    for (args[cmd_start..], 0..) |a, idx| {
        cmd_argv[idx] = a;
    }

    var child_env = try environ.clone(gpa);
    defer child_env.deinit();
    _ = child_env.swapRemove("OOPS_HEARTBEAT_URL");
    _ = child_env.swapRemove("OOPS_TOKEN");

    installSignalForwarders();

    const start = Io.Clock.awake.now(io);
    var child = std.process.spawn(io, .{
        .argv = cmd_argv,
        .environ_map = &child_env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .pipe,
    }) catch |err| {
        const elapsed = elapsedMs(io, start);
        var client = initClientWithProxies(gpa, arena, io, environ);
        defer client.deinit();
        const raw_fail = try std.fmt.allocPrint(gpa, "spawn failed: {s}", .{@errorName(err)});
        defer gpa.free(raw_fail);
        const fail_msg = try capHead(gpa, raw_fail);
        defer gpa.free(fail_msg);
        _ = sendHeartbeat(gpa, &client, target_url, "down", fail_msg, elapsed, timeout_ms);
        return 127;
    };

    if (child.id) |pid| {
        g_child_pid.store(@intCast(pid), .seq_cst);
    }

    var reader_ctx: ?*StderrReaderCtx = null;
    var reader_thread: ?std.Thread = null;
    var taken_stderr: ?Io.File = null;
    if (child.stderr) |stderr_file| {
        taken_stderr = stderr_file;
        child.stderr = null;
        const ctx_ptr = try gpa.create(StderrReaderCtx);
        ctx_ptr.* = .{ .fd = stderr_file.handle };
        reader_ctx = ctx_ptr;
        reader_thread = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, stderrReaderMain, .{ctx_ptr}) catch null;
    }

    const term = child.wait(io) catch {
        g_child_pid.store(0, .seq_cst);
        const elapsed = elapsedMs(io, start);
        var client = initClientWithProxies(gpa, arena, io, environ);
        defer client.deinit();
        _ = sendHeartbeat(gpa, &client, target_url, "down", "wait failed", elapsed, timeout_ms);
        return 1;
    };
    g_child_pid.store(0, .seq_cst);

    if (reader_ctx) |ctx_ptr| {
        var waited: u64 = 0;
        while (!ctx_ptr.done.load(.acquire) and waited < stderr_grace_ms) : (waited += 5) {
            io.sleep(Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
        if (ctx_ptr.done.load(.acquire)) {
            if (reader_thread) |t| t.join();
            if (taken_stderr) |f| f.close(io);
        } else {
            if (reader_thread) |t| t.detach();
            if (taken_stderr) |f| f.close(io);
        }
    }

    const elapsed = elapsedMs(io, start);
    const exit_code: u8 = switch (term) {
        .exited => |c| c,
        .signal => |s| @intCast((128 + @intFromEnum(s)) & 0xff),
        else => 1,
    };

    var client = initClientWithProxies(gpa, arena, io, environ);
    defer client.deinit();

    if (exit_code == 0) {
        const capped_msg = if (msg) |m| try capHead(gpa, m) else null;
        defer if (capped_msg) |m| gpa.free(m);
        _ = sendHeartbeat(gpa, &client, target_url, "up", capped_msg, elapsed, timeout_ms);
    } else {
        var snap_buf: [max_stderr_tail_bytes]u8 = undefined;
        const tail_bytes: []const u8 = if (reader_ctx) |ctx_ptr| ctx_ptr.snapshot(&snap_buf) else &.{};
        var prefix_buf: [32]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "exit {d}", .{exit_code}) catch "exit 1";
        const fail_msg = try capWithTail(gpa, prefix, tail_bytes);
        defer gpa.free(fail_msg);
        _ = sendHeartbeat(gpa, &client, target_url, "down", fail_msg, elapsed, timeout_ms);
    }

    if (reader_ctx) |ctx_ptr| {
        if (ctx_ptr.done.load(.acquire)) {
            gpa.destroy(ctx_ptr);
        }
    }
    return exit_code;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        usage();
        return 2;
    }
    const sub: []const u8 = args[1];
    if (std.mem.eql(u8, sub, "-v") or std.mem.eql(u8, sub, "--version")) {
        writeStdout("oops-monitor " ++ version ++ " (zig)\n");
        return 0;
    }
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help")) {
        usage();
        return 0;
    }
    if (std.mem.eql(u8, sub, "ping")) {
        return try runPing(gpa, arena, init.io, init.environ_map, args[2..]);
    }
    if (std.mem.eql(u8, sub, "until")) {
        return try runUntil(gpa, arena, init.io, init.environ_map, args[2..]);
    }
    if (std.mem.eql(u8, sub, "wrap")) {
        return try runWrap(gpa, arena, init.io, init.environ_map, args[2..]);
    }
    usage();
    return 2;
}
