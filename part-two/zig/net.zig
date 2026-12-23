const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const c = std.c;
const posix = std.posix;
const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;

const max_head: usize = 64 * 1024;
const max_target: usize = 8192;
const max_hops: usize = 6;
const gpa = std.heap.c_allocator;

pub const Fault = error{ BadUrl, BadProxy, Resolve, Connect, TimedOut, Broken, Untrusted, BadResponse, TooManyRedirects };

pub fn io() Io {
    return Io.Threaded.global_single_threaded.io();
}

pub fn nowMs() i64 {
    return @intCast(@divFloor(Io.Clock.awake.now(io()).nanoseconds, std.time.ns_per_ms));
}

pub fn env(name: [*:0]const u8) ?[]const u8 {
    const raw = c.getenv(name) orelse return null;
    const text = std.mem.trim(u8, std.mem.span(raw), " \t\r\n");
    return if (text.len > 0) text else null;
}

const Url = struct {
    secure: bool,
    host: []const u8,
    port: u16,
    path: []const u8,

    fn parse(text: []const u8) Fault!Url {
        for (text) |b| {
            if (b <= 32 or b == 127 or b == '\\') return error.BadUrl;
        }
        const mark = std.mem.find(u8, text, "://") orelse return error.BadUrl;
        const secure = std.ascii.eqlIgnoreCase(text[0..mark], "https");
        if (!secure and !std.ascii.eqlIgnoreCase(text[0..mark], "http")) return error.BadUrl;
        const rest = text[mark + 3 ..];
        const cut = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
        const authority = rest[0..cut];
        if (std.mem.findScalar(u8, authority, '@') != null) return error.BadUrl;
        var host = authority;
        var after: []const u8 = "";
        if (std.mem.startsWith(u8, authority, "[")) {
            const end = std.mem.findScalar(u8, authority, ']') orelse return error.BadUrl;
            host = authority[1..end];
            after = authority[end + 1 ..];
        } else if (std.mem.findScalar(u8, authority, ':')) |colon| {
            host = authority[0..colon];
            after = authority[colon..];
        }
        if (host.len == 0 or host.len > 253) return error.BadUrl;
        if (after.len > 0 and after[0] != ':') return error.BadUrl;
        const port = if (after.len > 1)
            std.fmt.parseInt(u16, after[1..], 10) catch return error.BadUrl
        else
            defaultPort(secure);
        if (port == 0) return error.BadUrl;
        const tail = rest[cut..];
        return .{
            .secure = secure,
            .host = host,
            .port = port,
            .path = tail[0 .. std.mem.findScalar(u8, tail, '#') orelse tail.len],
        };
    }

    fn isIp6(u: Url) bool {
        return std.mem.findScalar(u8, u.host, ':') != null;
    }

    fn putEndpoint(u: Url, w: *Io.Writer) Io.Writer.Error!void {
        if (u.isIp6()) try w.print("[{s}]:{d}", .{ u.host, u.port }) else try w.print("{s}:{d}", .{ u.host, u.port });
    }

    fn putAuthority(u: Url, w: *Io.Writer) Io.Writer.Error!void {
        if (u.port != defaultPort(u.secure)) return u.putEndpoint(w);
        if (u.isIp6()) try w.print("[{s}]", .{u.host}) else try w.writeAll(u.host);
    }

    fn putSite(u: Url, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(if (u.secure) "https://" else "http://");
        try u.putAuthority(w);
    }

    fn putTarget(u: Url, w: *Io.Writer) Io.Writer.Error!void {
        if (!std.mem.startsWith(u8, u.path, "/")) try w.writeByte('/');
        try w.writeAll(u.path);
    }

    fn putNext(u: Url, w: *Io.Writer, location: []const u8) Io.Writer.Error!void {
        const mark = std.mem.findAny(u8, location, ":/?#") orelse location.len;
        if (std.mem.startsWith(u8, location[mark..], ":")) return w.writeAll(location);
        if (std.mem.startsWith(u8, location, "//")) {
            try w.writeAll(if (u.secure) "https:" else "http:");
            return w.writeAll(location);
        }
        try u.putSite(w);
        const path = u.path[0 .. std.mem.findScalar(u8, u.path, '?') orelse u.path.len];
        if (std.mem.startsWith(u8, location, "#")) return u.putTarget(w);
        if (std.mem.startsWith(u8, location, "?")) {
            try w.writeAll(if (path.len > 0) path else "/");
        } else if (!std.mem.startsWith(u8, location, "/")) {
            try w.writeAll(if (std.mem.findScalarLast(u8, path, '/')) |i| path[0 .. i + 1] else "/");
        }
        try w.writeAll(location);
    }
};

fn defaultPort(secure: bool) u16 {
    return if (secure) 443 else 80;
}

/// The path with its `.` and `..` segments resolved in place, and the query kept.
fn withoutDots(room: *[max_target]u8, path: []const u8) []const u8 {
    const cut = std.mem.findScalar(u8, path, '?') orelse path.len;
    if (cut == 0) return path;
    const start = @intFromPtr(path.ptr) - @intFromPtr(room);
    var parts = std.mem.splitScalar(u8, path[1..cut], '/');
    var end = start;
    while (parts.next()) |part| {
        const dot = std.mem.eql(u8, part, ".");
        const up = std.mem.eql(u8, part, "..");
        if (up) end = start + (std.mem.findScalarLast(u8, room[start..end], '/') orelse 0);
        if (dot or up) {
            if (parts.peek() != null) continue;
            room[end] = '/';
            end += 1;
            continue;
        }
        room[end] = '/';
        std.mem.copyForwards(u8, room[end + 1 ..], part);
        end += 1 + part.len;
    }
    std.mem.copyForwards(u8, room[end..], path[cut..]);
    return room[start .. end + path.len - cut];
}

fn exempt(list: []const u8, u: Url) bool {
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |raw| {
        var name = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, name, "*")) return true;
        if (std.mem.findScalarLast(u8, name, ':')) |colon| {
            if (std.fmt.parseInt(u16, name[colon + 1 ..], 10)) |port| {
                if (std.mem.findScalar(u8, name[0..colon], ':') == null or std.mem.endsWith(u8, name[0..colon], "]")) {
                    if (port != u.port) continue;
                    name = name[0..colon];
                }
            } else |_| {}
        }
        if (std.mem.startsWith(u8, name, "*")) name = name[1..];
        name = std.mem.trimEnd(u8, std.mem.trimStart(u8, name, ".["), "]");
        if (name.len == 0 or name.len > u.host.len) continue;
        const at = u.host.len - name.len;
        if (std.ascii.eqlIgnoreCase(u.host[at..], name) and (at == 0 or u.host[at - 1] == '.')) return true;
    }
    return false;
}

fn isLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "::1")) return true;
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    for (host) |b| {
        if (b != '.' and !std.ascii.isDigit(b)) return false;
    }
    return true;
}

fn proxyFor(u: Url, room: *[max_target]u8) Fault!?Url {
    const raw = (if (u.secure)
        env("https_proxy") orelse env("HTTPS_PROXY")
    else
        env("http_proxy") orelse env("HTTP_PROXY")) orelse env("all_proxy") orelse env("ALL_PROXY") orelse return null;
    if (isLoopback(u.host)) return null;
    if (env("no_proxy") orelse env("NO_PROXY")) |list| {
        if (exempt(list, u)) return null;
    }
    const full = if (std.mem.find(u8, raw, "://") != null)
        raw
    else
        std.fmt.bufPrint(room, "http://{s}", .{raw}) catch return error.BadProxy;
    const proxy = Url.parse(full) catch return error.BadProxy;
    return if (proxy.secure) error.BadProxy else proxy;
}

fn left(deadline: i64) Fault!c_int {
    const ms = deadline - nowMs();
    return if (ms > 0) @intCast(@min(ms, std.math.maxInt(c_int))) else error.TimedOut;
}

fn awaitFd(fd: posix.fd_t, events: i16, deadline: i64) Fault!void {
    while (true) {
        var one = [1]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const n = c.poll(&one, 1, try left(deadline));
        if (n > 0) return;
        if (n < 0 and posix.errno(n) != .INTR) return error.Broken;
    }
}

const Lookup = struct {
    name: [256:0]u8 = undefined,
    port: [8:0]u8 = undefined,
    done: [2]posix.fd_t = undefined,
    found: ?*c.addrinfo = null,

    fn ask(self: *Lookup) bool {
        var hints = std.mem.zeroes(c.addrinfo);
        hints.socktype = c.SOCK.STREAM;
        return @backingInt(c.getaddrinfo(&self.name, &self.port, &hints, &self.found)) == 0;
    }

    fn work(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
        const self: *Lookup = @ptrCast(@alignCast(raw.?));
        const answer: [1]u8 = .{@intFromBool(self.ask())};
        _ = c.write(self.done[1], &answer, 1);
        return null;
    }
};

const Place = struct {
    info: c.addrinfo,
    addr: extern union { any: c.sockaddr, in: c.sockaddr.in, in6: c.sockaddr.in6 },
};

var place: Place = undefined;

fn literal(u: Url) ?*c.addrinfo {
    const parsed = Io.net.IpAddress.parse(u.host, u.port) catch return null;
    place.info = std.mem.zeroes(c.addrinfo);
    switch (parsed) {
        .ip4 => |ip| {
            place.addr = .{ .in = .{ .port = std.mem.nativeToBig(u16, u.port), .addr = @bitCast(ip.bytes) } };
            place.info.family = c.AF.INET;
            place.info.addrlen = @sizeOf(c.sockaddr.in);
        },
        .ip6 => |ip| {
            place.addr = .{ .in6 = .{ .port = std.mem.nativeToBig(u16, u.port), .flowinfo = 0, .addr = ip.bytes, .scope_id = 0 } };
            place.info.family = c.AF.INET6;
            place.info.addrlen = @sizeOf(c.sockaddr.in6);
        },
    }
    place.info.addr = &place.addr.any;
    return &place.info;
}

fn resolve(u: Url, deadline: i64) Fault!*c.addrinfo {
    if (literal(u)) |found| return found;
    const job = gpa.create(Lookup) catch return error.Resolve;
    job.* = .{};
    @memcpy(job.name[0..u.host.len], u.host);
    job.name[u.host.len] = 0;
    _ = std.fmt.bufPrintSentinel(&job.port, "{d}", .{u.port}, 0) catch unreachable;
    if (c.pipe(&job.done) != 0) return error.Resolve;
    for (job.done) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    var thread: c.pthread_t = undefined;
    if (c.pthread_create(&thread, null, Lookup.work, job) != .SUCCESS) return error.Resolve;
    _ = c.pthread_detach(thread);
    try awaitFd(job.done[0], c.POLL.IN, deadline);
    var answer: [1]u8 = undefined;
    const n = c.read(job.done[0], &answer, 1);
    _ = c.close(job.done[0]);
    _ = c.close(job.done[1]);
    if (n != 1 or answer[0] == 0) return error.Resolve;
    return job.found orelse error.Resolve;
}

fn connectOne(at: *const c.addrinfo, deadline: i64) Fault!posix.fd_t {
    const fd = c.socket(@intCast(at.family), c.SOCK.STREAM, 0);
    if (fd < 0) return error.Connect;
    errdefer _ = c.close(fd);
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    _ = c.fcntl(fd, c.F.SETFL, flags | nonblock);
    const on: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &on, @sizeOf(c_int));
    const rc = c.connect(fd, at.addr.?, at.addrlen);
    if (rc == 0) return fd;
    switch (posix.errno(rc)) {
        .INPROGRESS, .INTR => {},
        else => return error.Connect,
    }
    try awaitFd(fd, c.POLL.OUT, deadline);
    var status: c_int = 0;
    var size: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &status, &size) != 0 or status != 0) return error.Connect;
    return fd;
}

fn dial(u: Url, deadline: i64) Fault!posix.fd_t {
    const list = try resolve(u, deadline);
    defer if (list != &place.info) c.freeaddrinfo(list);
    var at: ?*c.addrinfo = list;
    while (at) |one| : (at = one.next) {
        return connectOne(one, deadline) catch |err| switch (err) {
            error.TimedOut => return err,
            else => continue,
        };
    }
    return error.Connect;
}

const Wire = struct {
    fd: posix.fd_t,
    deadline: i64,

    fn send(self: *Wire, data: []const u8) Fault!void {
        var sent: usize = 0;
        while (sent < data.len) {
            const n = c.write(self.fd, data[sent..].ptr, data.len - sent);
            if (n > 0) {
                sent += @intCast(n);
                continue;
            }
            switch (posix.errno(n)) {
                .INTR => {},
                .AGAIN => try awaitFd(self.fd, c.POLL.OUT, self.deadline),
                else => return error.Broken,
            }
        }
    }

    fn recv(self: *Wire, into: []u8) Fault!usize {
        while (true) {
            const n = c.read(self.fd, into.ptr, into.len);
            if (n >= 0) return @intCast(n);
            switch (posix.errno(n)) {
                .INTR => {},
                .AGAIN => try awaitFd(self.fd, c.POLL.IN, self.deadline),
                else => return error.Broken,
            }
        }
    }
};

var inbound: [tls.max_ciphertext_record_len]u8 = undefined;
var outbound: [tls.max_ciphertext_record_len]u8 = undefined;
var plain_in: [tls.max_ciphertext_record_len]u8 = undefined;
var plain_out: [2048]u8 = undefined;
var roots: Bundle = .empty;
var roots_lock: Io.RwLock = .init;
var roots_ready = false;

const Secure = struct {
    wire: *Wire,
    session: tls.Client = undefined,
    reader: Io.Reader = .{ .vtable = &.{ .stream = pull }, .buffer = &inbound, .seek = 0, .end = 0 },
    writer: Io.Writer = .{ .vtable = &.{ .drain = push }, .buffer = &outbound },

    fn pull(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Secure = @fieldParentPtr("reader", r);
        if (!roots_ready) {
            roots.rescan(gpa, io(), Io.Clock.real.now(io())) catch return error.ReadFailed;
            roots_ready = true;
        }
        const room = limit.slice(try w.writableSliceGreedy(1));
        const n = self.wire.recv(room) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }

    fn push(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Secure = @fieldParentPtr("writer", w);
        self.wire.send(w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        var used: usize = 0;
        for (data, 0..) |part, i| {
            for (0..if (i + 1 == data.len) splat else 1) |_| {
                self.wire.send(part) catch return error.WriteFailed;
                used += part.len;
            }
        }
        return used;
    }

    fn open(self: *Secure, host: []const u8) Fault!void {
        var seed: [tls.Client.Options.entropy_len]u8 = undefined;
        io().randomSecure(&seed) catch return error.Broken;
        self.session = tls.Client.init(&self.reader, &self.writer, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = gpa, .io = io(), .lock = &roots_lock, .bundle = &roots } },
            .read_buffer = &plain_in,
            .write_buffer = &plain_out,
            .entropy = &seed,
            .realtime_now = Io.Clock.real.now(io()),
            .allow_truncation_attacks = true,
        }) catch |err| return switch (err) {
            error.ReadFailed, error.WriteFailed => error.Broken,
            else => error.Untrusted,
        };
    }

    fn send(self: *Secure, data: []const u8) Fault!void {
        self.session.writer.writeAll(data) catch return error.Broken;
        self.session.writer.flush() catch return error.Broken;
        self.writer.flush() catch return error.Broken;
    }

    fn recv(self: *Secure, into: []u8) Fault!usize {
        while (true) {
            var parts = [1][]u8{into};
            const n = self.session.reader.readVec(&parts) catch |err| switch (err) {
                error.EndOfStream => return 0,
                error.ReadFailed => return error.Broken,
            };
            if (n > 0) return n;
        }
    }
};

const Head = struct {
    status: u16,
    location: []const u8 = "",
    body_at: usize,

    fn parseStatus(line: []const u8) ?u16 {
        if (!std.mem.startsWith(u8, line, "HTTP/1.1 ") and !std.mem.startsWith(u8, line, "HTTP/1.0 ")) return null;
        const code = line[9 .. std.mem.findScalarPos(u8, line, 9, ' ') orelse line.len];
        if (code.len != 3) return null;
        for (code) |b| if (!std.ascii.isDigit(b)) return null;
        const status = std.fmt.parseInt(u16, code, 10) catch return null;
        return if (status < 100 or status > 599 or status == 101) null else status;
    }

    fn parse(raw: []const u8) Fault!?Head {
        const end = std.mem.find(u8, raw, "\r\n\r\n") orelse
            return if (raw.len >= max_head) error.BadResponse else null;
        var lines = std.mem.splitSequence(u8, raw[0..end], "\r\n");
        const status = parseStatus(lines.first()) orelse return error.BadResponse;
        var head: Head = .{ .status = status, .body_at = end + 4 };
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "location")) head.location = std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
        return head;
    }
};

var inbox: [max_head]u8 = undefined;

fn exchange(link: anytype, request: []const u8, tunnel: bool) Fault!Head {
    try link.send(request);
    var start: usize = 0;
    var end: usize = 0;
    while (true) {
        while (try Head.parse(inbox[start..end])) |head| {
            if (head.status >= 200) return head;
            start += head.body_at;
        }
        const room = inbox[end..@min(inbox.len, end + if (tunnel) @as(usize, 1) else 4096)];
        if (room.len == 0) return error.BadResponse;
        const n = try link.recv(room);
        if (n == 0) return error.Broken;
        end += n;
    }
}

fn putRequest(w: *Io.Writer, u: Url, body: ?[]const u8, absolute: bool, agent: []const u8) Io.Writer.Error!void {
    try w.writeAll(if (body != null) "POST " else "GET ");
    if (absolute) try u.putSite(w);
    try u.putTarget(w);
    try w.writeAll(" HTTP/1.1\r\nHost: ");
    try u.putAuthority(w);
    try w.print("\r\nUser-Agent: {s}\r\nAccept: */*\r\nConnection: close\r\n", .{agent});
    if (body) |b| try w.print("Content-Type: application/json\r\nContent-Length: {d}\r\n", .{b.len});
    try w.writeAll("\r\n");
    if (body) |b| try w.writeAll(b);
}

fn once(u: Url, body: ?[]const u8, deadline: i64, agent: []const u8) Fault!Head {
    var proxy_room: [max_target]u8 = undefined;
    const proxy = try proxyFor(u, &proxy_room);
    var wire: Wire = .{ .fd = try dial(proxy orelse u, deadline), .deadline = deadline };
    defer _ = c.close(wire.fd);
    var room: [2 * max_target]u8 = undefined;
    var out: Io.Writer = .fixed(&room);
    if (!u.secure) {
        putRequest(&out, u, body, proxy != null, agent) catch return error.BadUrl;
        return exchange(&wire, out.buffered(), false);
    }
    if (proxy != null) {
        for ([_][]const u8{ "CONNECT ", " HTTP/1.1\r\nHost: " }) |part| {
            out.writeAll(part) catch return error.BadUrl;
            u.putEndpoint(&out) catch return error.BadUrl;
        }
        out.writeAll("\r\n\r\n") catch return error.BadUrl;
        const reply = try exchange(&wire, out.buffered(), true);
        if (reply.status < 200 or reply.status >= 300) return error.BadProxy;
        out.end = 0;
    }
    putRequest(&out, u, body, false, agent) catch return error.BadUrl;
    var secure: Secure = .{ .wire = &wire };
    try secure.open(u.host);
    return exchange(&secure, out.buffered(), false);
}

pub fn post(url: []const u8, body: []const u8, limit_ms: u64, agent: []const u8) Fault!u16 {
    const head = try once(try Url.parse(url), body, nowMs() +| @as(i64, @intCast(@min(limit_ms, std.math.maxInt(i32)))), agent);
    return head.status;
}

pub fn check(url: []const u8, limit_ms: u64, agent: []const u8) Fault!u16 {
    const deadline = nowMs() +| @as(i64, @intCast(@min(limit_ms, std.math.maxInt(i32))));
    var rooms: [2][max_target]u8 = undefined;
    var at = try Url.parse(url);
    for (0..max_hops) |hop| {
        const head = try once(at, null, deadline, agent);
        switch (head.status) {
            301, 302, 303, 307, 308 => {},
            else => return head.status,
        }
        if (head.location.len == 0) return head.status;
        var out: Io.Writer = .fixed(&rooms[hop % 2]);
        at.putNext(&out, head.location) catch return error.BadUrl;
        at = try Url.parse(out.buffered());
        at.path = withoutDots(&rooms[hop % 2], at.path);
    }
    return error.TooManyRedirects;
}
