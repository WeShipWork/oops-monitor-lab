const std = @import("std");
const c = std.c;
const child = @import("child.zig");
const net = @import("net.zig");
const Allocator = std.mem.Allocator;
const posix = std.posix;

const version = "0.2.0";
const default_origin = "https://oops.weship.work";
const default_timeout_ms: u64 = 5000;
const default_interval_ms: u64 = 250;
const default_deadline_ms: u64 = 60000;
const max_msg_len: usize = 512;
const agent = "oops-monitor/" ++ version ++ " (zig)";

fn writeAllDirect(fd: posix.fd_t, data: []const u8) void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = c.write(fd, data[written..].ptr, data.len - written);
        if (rc < 0 and posix.errno(rc) == .INTR) continue;
        if (rc <= 0) return;
        written += @intCast(rc);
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
            const raw_origin = origin orelse net.env("OOPS_ORIGIN") orelse default_origin;
            const trimmed_origin = std.mem.trimEnd(u8, std.mem.trim(u8, raw_origin, " \t\r\n"), "/");
            const encoded = try percentEncodeSegment(allocator, t);
            defer allocator.free(encoded);
            return try std.fmt.allocPrint(allocator, "{s}/ping/{s}", .{ trimmed_origin, encoded });
        }
    }
    if (net.env("OOPS_HEARTBEAT_URL")) |env_url| {
        const t = std.mem.trim(u8, env_url, " \t\r\n");
        if (t.len > 0) return try allocator.dupe(u8, t);
    }
    return null;
}

fn sendHeartbeat(
    allocator: Allocator,
    target_url: []const u8,
    status: []const u8,
    msg: ?[]const u8,
    ping_ms: ?u64,
    timeout_ms: u64,
) bool {
    const body = buildPayload(allocator, status, msg, ping_ms) catch return false;
    defer allocator.free(body);
    const code = net.post(target_url, body, timeout_ms, agent) catch return false;
    return code >= 200 and code < 300;
}

fn readFlagValue(args: []const [*:0]const u8, i: *usize, name: []const u8) ?[]const u8 {
    const arg = std.mem.span(args[i.*]);
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    i.* += 1;
    if (i.* >= args.len) return null;
    return std.mem.span(args[i.*]);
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

fn elapsedMs(start: i64) u64 {
    return @intCast(@max(0, net.nowMs() - start));
}

fn runPing(
    gpa: Allocator,
    args: []const [*:0]const u8,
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
        const arg = std.mem.span(args[i]);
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

    const target_url = (try resolveUrl(gpa, raw_url, token, origin)) orelse {
        writeStderr("provide --url <push-url>, --token <hb_token>, or OOPS_HEARTBEAT_URL\n");
        return 2;
    };
    defer gpa.free(target_url);

    const capped_msg = if (msg) |m| try capHead(gpa, m) else null;
    defer if (capped_msg) |m| gpa.free(m);

    return if (sendHeartbeat(gpa, target_url, status, capped_msg, ping_ms, timeout_ms)) 0 else 1;
}

fn runUntil(
    gpa: Allocator,
    args: []const [*:0]const u8,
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
        const arg = std.mem.span(args[i]);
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

    const target_url = (try resolveUrl(gpa, raw_url, token, origin)) orelse return 2;
    defer gpa.free(target_url);
    const check_url = check_http orelse return 2;
    const capped_msg = if (msg) |m| try capHead(gpa, m) else null;
    defer if (capped_msg) |m| gpa.free(m);

    const start = net.nowMs();
    while (true) {
        const elapsed_before = elapsedMs(start);
        if (elapsed_before >= deadline_ms) {
            _ = sendHeartbeat(gpa, target_url, "down", "until deadline exceeded", elapsed_before, timeout_ms);
            return 1;
        }
        const rem_ms = deadline_ms - elapsed_before;
        const req_timeout = @min(timeout_ms, rem_ms);

        if (net.check(check_url, req_timeout, agent)) |code| {
            const elapsed_after = elapsedMs(start);
            if (code >= 200 and code < 300 and elapsed_after <= deadline_ms) {
                return if (sendHeartbeat(gpa, target_url, "up", capped_msg, elapsed_after, timeout_ms)) 0 else 1;
            }
        } else |_| {}

        const elapsed = elapsedMs(start);
        if (elapsed >= deadline_ms) {
            _ = sendHeartbeat(gpa, target_url, "down", "until deadline exceeded", elapsed, timeout_ms);
            return 1;
        }

        const sleep_ms = @min(interval_ms, deadline_ms - elapsed);
        _ = c.poll(&.{}, 0, @intCast(@min(sleep_ms, std.math.maxInt(c_int))));
    }
}

fn runWrap(
    gpa: Allocator,
    args: []const [*:0]const u8,
    environ: []const ?[*:0]const u8,
) !u8 {
    var raw_url: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var timeout_ms: u64 = default_timeout_ms;
    var cmd_start: usize = args.len;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = std.mem.span(args[i]);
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

    const target_url = (try resolveUrl(gpa, raw_url, token, origin)) orelse return 2;
    defer gpa.free(target_url);
    if (cmd_start >= args.len) return 2;

    const start = net.nowMs();
    const outcome = try child.run(gpa, args[cmd_start..], environ, writeStderr);
    const elapsed = elapsedMs(start);
    const ran = switch (outcome) {
        .exited => |ran| ran,
        .refused => |reason| {
            const raw_fail = try std.fmt.allocPrint(gpa, "spawn failed: {s}", .{reason});
            _ = sendHeartbeat(gpa, target_url, "down", try capHead(gpa, raw_fail), elapsed, timeout_ms);
            return 127;
        },
    };
    if (ran.code == 0) {
        const capped_msg = if (msg) |m| try capHead(gpa, m) else null;
        _ = sendHeartbeat(gpa, target_url, "up", capped_msg, elapsed, timeout_ms);
    } else {
        var prefix_buf: [32]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "exit {d}", .{ran.code}) catch "exit 1";
        _ = sendHeartbeat(gpa, target_url, "down", try capWithTail(gpa, prefix, ran.tail), elapsed, timeout_ms);
    }
    return ran.code;
}

fn ignore(_: posix.SIG) callconv(.c) void {}

pub fn main(init: std.process.Init.Minimal) !u8 {
    const gpa = std.heap.c_allocator;
    const quiet: posix.Sigaction = .{ .handler = .{ .handler = ignore }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &quiet, null);
    const args = init.args.vector;
    if (args.len < 2) {
        usage();
        return 2;
    }
    const sub = std.mem.span(args[1]);
    if (std.mem.eql(u8, sub, "-v") or std.mem.eql(u8, sub, "--version")) {
        writeStdout("oops-monitor " ++ version ++ " (zig)\n");
        return 0;
    }
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help")) {
        usage();
        return 0;
    }
    if (std.mem.eql(u8, sub, "ping")) {
        return try runPing(gpa, args[2..]);
    }
    if (std.mem.eql(u8, sub, "until")) {
        return try runUntil(gpa, args[2..]);
    }
    if (std.mem.eql(u8, sub, "wrap")) {
        return try runWrap(gpa, args[2..], init.environ.block.slice);
    }
    usage();
    return 2;
}
