//! Cross-protocol HTTP/1.1 and HTTP/2 framework parity, deadline scope, and
//! runtime stats verification suite (Dunga Milestone 6).
//!
//! Runs the exact same Zoda `App` fixtures through both Zoda's HTTP/1.1 socket
//! server (`zoda.server.serve`) and Dunga's HTTP/2 socket driver
//! (`dunga_h2_driver.serveWithOptions`), asserting identical status codes,
//! applicable semantic headers (preserving order and repeated `Set-Cookie`),
//! response bodies, and application side effects.
const std = @import("std");
const zoda = @import("zoda");
const dunga = @import("dunga");
const driver = @import("dunga_h2_driver.zig");

const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const testing = std.testing;
const Engine = dunga.http2.Engine;
const Field = dunga.engine.Field;

// ============================================================================
// Dual-protocol (HTTP/1.1 + HTTP/2) response capture & comparison harness
// ============================================================================

const HeaderPair = struct {
    name: []const u8,
    value: []const u8,
};

const OwnedHeader = struct {
    name: []u8,
    value: []u8,

    fn deinit(self: *OwnedHeader, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

const CapturedResponse = struct {
    status: u16 = 0,
    headers: std.ArrayList(OwnedHeader) = .empty,
    body: std.ArrayList(u8) = .empty,

    fn deinit(self: *CapturedResponse, allocator: std.mem.Allocator) void {
        for (self.headers.items) |*h| h.deinit(allocator);
        self.headers.deinit(allocator);
        self.body.deinit(allocator);
    }

    fn appendHeader(self: *CapturedResponse, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        const lower = try std.ascii.allocLowerString(allocator, std.mem.trim(u8, name, " \t"));
        errdefer allocator.free(lower);
        const val = try allocator.dupe(u8, std.mem.trim(u8, value, " \t"));
        errdefer allocator.free(val);
        try self.headers.append(allocator, .{ .name = lower, .value = val });
    }

    fn getFirst(self: *const CapturedResponse, lower_name: []const u8) ?[]const u8 {
        for (self.headers.items) |h| {
            if (std.mem.eql(u8, h.name, lower_name)) return h.value;
        }
        return null;
    }

    fn countHeader(self: *const CapturedResponse, lower_name: []const u8) usize {
        var n: usize = 0;
        for (self.headers.items) |h| {
            if (std.mem.eql(u8, h.name, lower_name)) n += 1;
        }
        return n;
    }
};

const RequestSpec = struct {
    method: []const u8 = "GET",
    path: []const u8 = "/",
    authority: []const u8 = "example.com",
    headers: []const HeaderPair = &.{},
    body: []const u8 = &.{},
    /// When true, omits Content-Length on HTTP/1.1 (uses chunked) and omits
    /// content-length on HTTP/2 so streaming/unsized body paths are exercised.
    chunked_or_unsized: bool = false,
};

fn isProtocolFramingHeader(lower_name: []const u8) bool {
    const framing = [_][]const u8{
        "content-length",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "proxy-connection",
        "te",
        "upgrade",
    };
    for (framing) |name| {
        if (std.mem.eql(u8, lower_name, name)) return true;
    }
    return false;
}

fn expectSemanticParity(h1: *const CapturedResponse, h2: *const CapturedResponse) !void {
    try testing.expectEqual(h1.status, h2.status);
    try testing.expectEqualStrings(h1.body.items, h2.body.items);

    // HTTP/2 responses must never emit protocol-specific framing/connection fields.
    for (h2.headers.items) |h| {
        if (isProtocolFramingHeader(h.name)) {
            std.debug.print("unexpected HTTP/2 framing header: {s}: {s}\n", .{ h.name, h.value });
            return error.UnexpectedHttp2FramingHeader;
        }
    }

    // Compare applicable semantic headers in order (preserving repeated Set-Cookie).
    var h1_idx: usize = 0;
    var h2_idx: usize = 0;
    while (true) {
        while (h1_idx < h1.headers.items.len and isProtocolFramingHeader(h1.headers.items[h1_idx].name)) {
            h1_idx += 1;
        }
        if (h1_idx == h1.headers.items.len and h2_idx == h2.headers.items.len) break;
        try testing.expect(h1_idx < h1.headers.items.len);
        try testing.expect(h2_idx < h2.headers.items.len);
        try testing.expectEqualStrings(h1.headers.items[h1_idx].name, h2.headers.items[h2_idx].name);
        try testing.expectEqualStrings(h1.headers.items[h1_idx].value, h2.headers.items[h2_idx].value);
        h1_idx += 1;
        h2_idx += 1;
    }
}

fn sendHttp1(allocator: std.mem.Allocator, io: Io, address: *const net.IpAddress, spec: RequestSpec) !CapturedResponse {
    const stream = try net.IpAddress.connect(address, io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.print("{s} {s} HTTP/1.1\r\n", .{ spec.method, spec.path });
    if (spec.authority.len > 0) {
        try writer.interface.print("Host: {s}\r\n", .{spec.authority});
    }
    for (spec.headers) |h| {
        try writer.interface.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (spec.body.len > 0) {
        if (spec.chunked_or_unsized) {
            try writer.interface.writeAll("Transfer-Encoding: chunked\r\n");
        } else {
            try writer.interface.print("Content-Length: {d}\r\n", .{spec.body.len});
        }
    }
    try writer.interface.writeAll("Connection: close\r\n\r\n");
    if (spec.body.len > 0) {
        if (spec.chunked_or_unsized) {
            try writer.interface.print("{x}\r\n", .{spec.body.len});
            try writer.interface.writeAll(spec.body);
            try writer.interface.writeAll("\r\n0\r\n\r\n");
        } else {
            try writer.interface.writeAll(spec.body);
        }
    }
    try writer.interface.flush();

    var read_buf: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var res: CapturedResponse = .{};
    errdefer res.deinit(allocator);

    const status_line = std.mem.trim(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
    // Format: "HTTP/1.1 200 OK"
    var parts = std.mem.splitScalar(u8, status_line, ' ');
    _ = parts.next() orelse return error.InvalidStatusLine;
    const code_str = parts.next() orelse return error.InvalidStatusLine;
    res.status = try std.fmt.parseInt(u16, code_str, 10);

    var content_length: ?usize = null;
    var chunked = false;
    while (true) {
        const line = std.mem.trim(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeaderLine;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        try res.appendHeader(allocator, name, value);
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = try std.fmt.parseInt(usize, value, 10);
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.ascii.eqlIgnoreCase(value, "chunked")) {
            chunked = true;
        }
    }

    const bodyless = std.mem.eql(u8, spec.method, "HEAD") or
        res.status == 204 or res.status == 205 or res.status == 304;
    if (!bodyless) {
        if (chunked) {
            while (true) {
                const size_line = std.mem.trim(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
                const chunk_len = try std.fmt.parseInt(usize, size_line, 16);
                if (chunk_len == 0) {
                    _ = try reader.interface.takeDelimiterInclusive('\n');
                    break;
                }
                const start = res.body.items.len;
                try res.body.resize(allocator, start + chunk_len);
                try reader.interface.readSliceAll(res.body.items[start..]);
                _ = try reader.interface.takeArray(2); // CRLF
            }
        } else if (content_length) |cl| {
            try res.body.resize(allocator, cl);
            try reader.interface.readSliceAll(res.body.items);
        } else {
            var tmp: [1024]u8 = undefined;
            while (true) {
                const n = reader.interface.readSliceShort(&tmp) catch break;
                if (n == 0) break;
                try res.body.appendSlice(allocator, tmp[0..n]);
            }
        }
    }
    return res;
}

fn pollOne(fd: posix.fd_t, events: i16, timeout_ms: i32) !usize {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const rc = posix.system.poll(&fds, 1, timeout_ms);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.PollFailed,
        }
    }
}

const StreamCapture = struct {
    stream_id: dunga.engine.StreamId,
    response: CapturedResponse = .{},
    ended: bool = false,
    reset: bool = false,

    fn deinit(self: *StreamCapture, allocator: std.mem.Allocator) void {
        self.response.deinit(allocator);
    }
};

const H2TestClient = struct {
    allocator: std.mem.Allocator,
    io: Io,
    stream: net.Stream,
    engine: Engine,
    in_buf: [8192]u8 = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    captures: std.ArrayList(StreamCapture) = .empty,

    fn connect(allocator: std.mem.Allocator, io: Io, address: *const net.IpAddress) !H2TestClient {
        const stream = try net.IpAddress.connect(address, io, .{ .mode = .stream, .protocol = .tcp });
        errdefer stream.close(io);
        var engine = try Engine.init(allocator, .{ .role = .client });
        errdefer engine.deinit();
        var client: H2TestClient = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .engine = engine,
        };
        try client.flush();
        return client;
    }

    fn deinit(self: *H2TestClient) void {
        for (self.captures.items) |*c| c.deinit(self.allocator);
        self.captures.deinit(self.allocator);
        self.engine.deinit();
        self.stream.close(self.io);
    }

    fn getOrCreateCapture(self: *H2TestClient, stream_id: dunga.engine.StreamId) !*StreamCapture {
        for (self.captures.items) |*c| {
            if (c.stream_id == stream_id) return c;
        }
        try self.captures.append(self.allocator, .{ .stream_id = stream_id });
        return &self.captures.items[self.captures.items.len - 1];
    }

    fn findCapture(self: *H2TestClient, stream_id: dunga.engine.StreamId) ?*StreamCapture {
        for (self.captures.items) |*c| {
            if (c.stream_id == stream_id) return c;
        }
        return null;
    }

    fn flush(self: *H2TestClient) !void {
        var wire: [4096]u8 = undefined;
        while (self.engine.hasPendingOutput()) {
            const out = try self.engine.pollOutput(&wire);
            if (out.written == 0) break;
            var off: usize = 0;
            while (off < out.written) {
                const ready = try pollOne(self.stream.socket.handle, posix.POLL.OUT, 2000);
                if (ready == 0) return error.Timeout;
                const rc = posix.system.sendto(
                    self.stream.socket.handle,
                    wire[off..out.written].ptr,
                    out.written - off,
                    posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL,
                    null,
                    0,
                );
                switch (posix.errno(rc)) {
                    .SUCCESS => off += @intCast(rc),
                    .INTR, .AGAIN => continue,
                    else => return error.ConnectionClosed,
                }
            }
        }
    }

    fn readStep(self: *H2TestClient, timeout_ms: i32) !bool {
        if (self.in_start < self.in_end) {
            const res = try self.engine.receive(self.in_buf[self.in_start..self.in_end]);
            self.in_start += res.consumed;
            if (self.in_start == self.in_end) {
                self.in_start = 0;
                self.in_end = 0;
            }
            if (res.consumed > 0) return true;
        }
        const ready = try pollOne(self.stream.socket.handle, posix.POLL.IN, timeout_ms);
        if (ready == 0) return false;
        const rc = posix.system.recvfrom(
            self.stream.socket.handle,
            self.in_buf[self.in_end..].ptr,
            self.in_buf.len - self.in_end,
            posix.MSG.DONTWAIT,
            null,
            null,
        );
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return false;
                self.in_end += n;
                const res = try self.engine.receive(self.in_buf[self.in_start..self.in_end]);
                self.in_start += res.consumed;
                if (self.in_start == self.in_end) {
                    self.in_start = 0;
                    self.in_end = 0;
                }
                return true;
            },
            .INTR, .AGAIN => return true,
            else => return false,
        }
    }

    fn sendRequest(self: *H2TestClient, spec: RequestSpec) !dunga.engine.StreamId {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const al = arena.allocator();

        var fields: std.ArrayList(Field) = .empty;
        try fields.append(al, .{ .name = ":method", .value = spec.method });
        try fields.append(al, .{ .name = ":scheme", .value = "https" });
        try fields.append(al, .{ .name = ":path", .value = spec.path });
        if (spec.authority.len > 0) {
            try fields.append(al, .{ .name = ":authority", .value = spec.authority });
        }
        if (spec.body.len > 0 and !spec.chunked_or_unsized) {
            try fields.append(al, .{
                .name = "content-length",
                .value = try std.fmt.allocPrint(al, "{d}", .{spec.body.len}),
            });
        }
        for (spec.headers) |h| {
            const lower = try std.ascii.allocLowerString(al, h.name);
            try fields.append(al, .{ .name = lower, .value = h.value });
        }

        const sid = try self.engine.openStream();
        _ = try self.engine.send(.{ .send_headers = .{
            .stream_id = sid,
            .fields = fields.items,
            .end_stream = spec.body.len == 0,
        } });
        try self.flush();

        if (spec.body.len > 0) {
            var off: usize = 0;
            while (off < spec.body.len) {
                const sent = self.engine.send(.{ .send_data = .{
                    .stream_id = sid,
                    .data = spec.body[off..],
                    .end_stream = true,
                } }) catch |err| switch (err) {
                    error.WouldBlock => {
                        try self.flush();
                        _ = try self.readStep(200);
                        continue;
                    },
                    else => return err,
                };
                off += sent.accepted_bytes;
                try self.flush();
            }
        }
        return sid;
    }

    fn receiveResponse(self: *H2TestClient, stream_id: dunga.engine.StreamId) !CapturedResponse {
        var attempts: usize = 0;
        while (attempts < 200) : (attempts += 1) {
            try self.flush();
            while (self.engine.pollEvent()) |event| {
                switch (event) {
                    .headers => |h| {
                        const cap = try self.getOrCreateCapture(h.stream_id);
                        for (h.fields) |f| {
                            if (std.mem.eql(u8, f.name, ":status")) {
                                cap.response.status = try std.fmt.parseInt(u16, f.value, 10);
                            } else if (f.name.len > 0 and f.name[0] != ':') {
                                try cap.response.appendHeader(self.allocator, f.name, f.value);
                            }
                        }
                        if (h.end_stream) cap.ended = true;
                    },
                    .data => |d| {
                        const cap = try self.getOrCreateCapture(d.stream_id);
                        try cap.response.body.appendSlice(self.allocator, d.bytes);
                        if (d.flow_bytes > 0) {
                            _ = self.engine.send(.{ .consume_data = .{
                                .stream_id = if (d.end_stream) 0 else d.stream_id,
                                .bytes = @intCast(d.flow_bytes),
                            } }) catch {};
                        }
                        if (d.end_stream) cap.ended = true;
                    },
                    .stream_reset => |r| {
                        const cap = try self.getOrCreateCapture(r.stream_id);
                        cap.reset = true;
                    },
                    .ready, .peer_settings_applied, .window_update, .goaway, .timeout, .closed => {},
                }
            }
            if (self.findCapture(stream_id)) |cap| {
                if (cap.reset) return error.StreamReset;
                if (cap.ended) {
                    const out = cap.response;
                    cap.response = .{};
                    return out;
                }
            }
            if (!try self.readStep(500)) break;
        }
        return error.IncompleteResponse;
    }
};

fn sendHttp2(allocator: std.mem.Allocator, io: Io, address: *const net.IpAddress, spec: RequestSpec) !CapturedResponse {
    var client = try H2TestClient.connect(allocator, io, address);
    defer client.deinit();
    const sid = try client.sendRequest(spec);
    return client.receiveResponse(sid);
}

fn waitUntilZero(counter: *const std.atomic.Value(usize), io: Io) !void {
    var waited: usize = 0;
    while (counter.load(.acquire) != 0) : (waited += 1) {
        try testing.expect(waited < 500);
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

fn cookieNameValue(set_cookie_header: []const u8) []const u8 {
    const semi = std.mem.indexOfScalar(u8, set_cookie_header, ';') orelse set_cookie_header.len;
    return set_cookie_header[0..semi];
}

// ============================================================================
// Test 1: Core Zoda framework parity (routing, query, host auth, default
// headers, middleware order, sessions, repeated Set-Cookie, bearer_token,
// CSRF, route_table, redirects, error_handler, status_handler, 404)
// ============================================================================

const parity_session_key: [32]u8 = @splat('k');

fn parityNowSeconds() i64 {
    return 1_700_000_000;
}

fn parityValidateBearer(token: []const u8) bool {
    return std.mem.eql(u8, token, "valid-token-123");
}

const CleanupTrackerPlugin = struct {
    inits: *std.atomic.Value(usize),
    deinits: *std.atomic.Value(usize),

    pub const State = struct {
        trace_buf: [128]u8 = undefined,
        trace_len: usize = 0,

        pub fn record(self: *State, step: []const u8) void {
            if (self.trace_len > 0 and self.trace_len < self.trace_buf.len) {
                self.trace_buf[self.trace_len] = ',';
                self.trace_len += 1;
            }
            const n = @min(step.len, self.trace_buf.len - self.trace_len);
            @memcpy(self.trace_buf[self.trace_len..][0..n], step[0..n]);
            self.trace_len += n;
        }

        pub fn slice(self: *const State) []const u8 {
            return self.trace_buf[0..self.trace_len];
        }
    };

    pub fn initRequest(self: *const CleanupTrackerPlugin, _: *const zoda.router.Request) !State {
        _ = self.inits.fetchAdd(1, .acq_rel);
        return .{};
    }

    pub fn deinitRequest(self: *const CleanupTrackerPlugin, _: *State) void {
        _ = self.deinits.fetchAdd(1, .acq_rel);
    }
};

const ParityPlugins = struct {
    sessions: zoda.Sessions,
    bearer: zoda.BearerToken,
    tracker: CleanupTrackerPlugin,
};

const ParityApp = zoda.app.App(ParityPlugins);

var parity_route_calls: std.atomic.Value(usize) = .init(0);
var parity_protected_actions: std.atomic.Value(usize) = .init(0);
var parity_test_io: Io = undefined;

const ParityTable = zoda.route_table.Table(ParityApp, .{
    .authenticate = zoda.route_table.bearerAuth(ParityApp, "bearer"),
    .challenge = zoda.plugins.bearer_token.challenge,
    .csrf_sessions = "sessions",
});

fn tablePublic(_: *ParityApp.Context, _: *zoda.router.Request, res: *zoda.response.Response, _: zoda.route_table.Params) anyerror!void {
    try res.text(200, "public-api");
}

fn tableProtected(_: *ParityApp.Context, _: *zoda.router.Request, res: *zoda.response.Response, _: zoda.route_table.Params) anyerror!void {
    try res.text(200, "secret-api");
}

fn tableProtectedAction(_: *ParityApp.Context, _: *zoda.router.Request, res: *zoda.response.Response, _: zoda.route_table.Params) anyerror!void {
    _ = parity_protected_actions.fetchAdd(1, .acq_rel);
    try res.text(200, "action-ok");
}

const parity_table_routes = [_]ParityTable.Route{
    .{ .method = .get, .path = "/api/public", .access = .public, .handler = tablePublic },
    .{ .method = .get, .path = "/api/protected", .access = .protected, .handler = tableProtected },
    .{ .method = .post, .path = "/api/action", .access = .protected, .csrf = .required, .handler = tableProtectedAction },
};

fn parityOuterMiddleware(
    _: *const anyopaque,
    ctx: *ParityApp.Context,
    req: *zoda.router.Request,
    res: *zoda.response.Response,
    next: ParityApp.Next,
) anyerror!void {
    ctx.state.tracker.record("outer-in");
    try next.call(ctx, req, res);
    ctx.state.tracker.record("outer-out");
    try res.setHeader("X-Order", ctx.state.tracker.slice());
}

fn parityInnerMiddleware(
    _: *const anyopaque,
    ctx: *ParityApp.Context,
    req: *zoda.router.Request,
    res: *zoda.response.Response,
    next: ParityApp.Next,
) anyerror!void {
    ctx.state.tracker.record("inner-in");
    if (req.segments.len == 1 and std.mem.eql(u8, req.segments[0], "short-circuit")) {
        ctx.state.tracker.record("short");
        return res.text(418, "short-circuited");
    }
    try next.call(ctx, req, res);
    ctx.state.tracker.record("inner-out");
}

fn parityErrorHandler(
    _: *ParityApp.Context,
    _: *zoda.router.Request,
    res: *zoda.response.Response,
    err: anyerror,
) anyerror!void {
    if (err == error.RouteBoom) {
        try res.setHeader("X-Recovered", "yes");
        return res.text(503, "recovered:RouteBoom");
    }
    // Leave unhandled so error_handler emits generated 500 for status_handler.
}

fn parityStatus404(_: *ParityApp.Context, _: *zoda.router.Request, res: *zoda.response.Response) anyerror!void {
    try res.setHeader("X-Status-Handler", "404");
    return res.text(404, "custom-404");
}

fn parityStatus500(_: *ParityApp.Context, _: *zoda.router.Request, res: *zoda.response.Response) anyerror!void {
    try res.setHeader("X-Status-Handler", "500");
    return res.text(500, "custom-500");
}

fn parityRoute(ctx: *ParityApp.Context, req: *zoda.router.Request, res: *zoda.response.Response) anyerror!void {
    _ = parity_route_calls.fetchAdd(1, .acq_rel);
    ctx.state.tracker.record("route");

    try ParityTable.route(&parity_table_routes)(ctx, req, res);
    if (res.handled) return;

    if (req.onLiteral("items")) {
        const s1 = req.onSegment() orelse return;
        const s2 = req.onSegment() orelse return;
        if (!req.isRoot() or !req.isGet()) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try out.appendSlice(testing.allocator, s1);
        try out.append(testing.allocator, '|');
        try out.appendSlice(testing.allocator, s2);
        var tags = req.getAll("tag");
        while (tags.next()) |t| {
            try out.append(testing.allocator, '|');
            try out.appendSlice(testing.allocator, t);
        }
        // Override one default header to verify route header wins.
        try res.setHeader("X-Frame-Options", "SAMEORIGIN");
        return res.text(200, out.items);
    }

    if (req.segments.len == 3 and
        std.mem.eql(u8, req.segments[0], "double") and
        std.mem.eql(u8, req.segments[1], "") and
        std.mem.eql(u8, req.segments[2], "slash") and req.isGet())
    {
        return res.text(200, "distinct-empty-segment");
    }

    if (req.isLiteral("login") and req.method == .post) {
        try ctx.state.sessions.set("user=alice");
        const tok = try zoda.plugins.csrf.token(parity_test_io, &ctx.state.sessions);
        try res.setHeader("Set-Cookie", "prefs=dark; Path=/");
        try zoda.plugins.csrf.setXsrfCookie(res, tok);
        try ctx.plugins.sessions.save(&ctx.state.sessions, res);
        return res.text(200, tok);
    }

    if (req.isLiteral("session-read") and req.isGet()) {
        return res.text(200, ctx.state.sessions.value());
    }

    if (req.onLiteral("redirect")) {
        if (req.isLiteral("302") and req.isGet()) return res.redirectPath(.found, "/dest?a=1");
        if (req.isLiteral("307") and req.method == .post) return res.redirectPath(.temporary_redirect, "/dest-post");
        if (req.isLiteral("308") and req.isGet()) return res.redirectPath(.permanent_redirect, "/dest-perm");
        return;
    }

    if (req.isLiteral("boom-handled") and req.isGet()) {
        try res.setHeader("X-Partial", "must-be-cleared");
        try res.text(200, "partial-body");
        return error.RouteBoom;
    }

    if (req.isLiteral("boom-generic") and req.isGet()) {
        return error.GenericBoom;
    }

    if (req.isLiteral("route-404") and req.isGet()) {
        return res.text(404, "route-owned-404");
    }
}

test "M6: HTTP/1.1 and HTTP/2 parity across routing, queries, host auth, default headers, middleware order, sessions, Set-Cookie, auth, CSRF, route_table, redirects, errors, and 404" {
    const io = testing.io;
    parity_test_io = io;
    parity_route_calls.store(0, .release);
    parity_protected_actions.store(0, .release);

    var plugin_inits: std.atomic.Value(usize) = .init(0);
    var plugin_deinits: std.atomic.Value(usize) = .init(0);

    const defaults_cfg: zoda.default_headers.Config = .{
        .headers = &.{
            .{ .name = "X-Frame-Options", .value = "DENY" },
            .{ .name = "X-Content-Type-Options", .value = "nosniff" },
        },
    };
    const host_cfg: zoda.host_authorization.Config = .{
        .allowed_hosts = &.{ "example.com", "example.com:8080" },
    };
    const err_cfg: zoda.plugins.error_handler.Config(ParityApp) = .{
        .handler = parityErrorHandler,
    };
    const status_cfg: zoda.plugins.status_handler.Config(ParityApp) = .{
        .handlers = &.{
            .{ .status = 404, .run = parityStatus404 },
            .{ .status = 500, .run = parityStatus500 },
        },
    };
    const dummy_ctx: u8 = 0;

    var app = try ParityApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{
            .sessions = .{
                .keys = &.{.{ .id = 1, .secret = &parity_session_key }},
                .lifetime_seconds = 3600,
                .now_seconds = parityNowSeconds,
            },
            .bearer = .{ .validate = parityValidateBearer },
            .tracker = .{ .inits = &plugin_inits, .deinits = &plugin_deinits },
        },
        .route_fn = parityRoute,
        .middleware = &.{
            try zoda.default_headers.middleware(ParityApp, &defaults_cfg),
            try zoda.host_authorization.middleware(ParityApp, &host_cfg),
            .{ .config = &dummy_ctx, .invoke = parityOuterMiddleware },
            try zoda.plugins.status_handler.middleware(ParityApp, &status_cfg),
            zoda.plugins.error_handler.middleware(ParityApp, &err_cfg),
            .{ .config = &dummy_ctx, .invoke = parityInnerMiddleware },
        },
    });
    defer app.deinit();

    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var h1_listener = try loopback.listen(io, .{ .reuse_address = true });
    defer h1_listener.deinit(io);
    var h2_listener = try loopback.listen(io, .{ .reuse_address = true });
    defer h2_listener.deinit(io);

    var h1_stats: zoda.server.Stats = .{};
    var h2_stats: zoda.server.Stats = .{};

    const Runners = struct {
        fn runH1(alloc: std.mem.Allocator, run_io: Io, l: *net.Server, a: *const ParityApp, cfg: zoda.server.Config) !void {
            return zoda.server.serve(ParityApp, alloc, run_io, l, a, cfg);
        }
        fn runH2(alloc: std.mem.Allocator, run_io: Io, l: *net.Server, a: *const ParityApp, cfg: zoda.server.Config) !void {
            return driver.serveWithOptions(ParityApp, alloc, run_io, l, a, cfg, .{});
        }
    };

    var h1_future = try io.concurrent(Runners.runH1, .{
        testing.allocator,
        io,
        &h1_listener,
        &app,
        zoda.server.Config{
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(25), .clock = .awake },
            .stats = &h1_stats,
        },
    });
    defer _ = h1_future.cancel(io) catch {};

    var h2_future = try io.concurrent(Runners.runH2, .{
        testing.allocator,
        io,
        &h2_listener,
        &app,
        zoda.server.Config{
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(25), .clock = .awake },
            .stats = &h2_stats,
        },
    });
    defer _ = h2_future.cancel(io) catch {};

    // 1. Decoded paths, duplicate query params, default headers & override, middleware order.
    {
        const spec: RequestSpec = .{
            .method = "GET",
            .path = "/items/hello%20world/zone%2D01?tag=one&tag=two+three&tag=four",
            .authority = "example.com",
        };
        var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, spec);
        defer r1.deinit(testing.allocator);
        var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, spec);
        defer r2.deinit(testing.allocator);
        try expectSemanticParity(&r1, &r2);
        try testing.expectEqual(@as(u16, 200), r2.status);
        try testing.expectEqualStrings("hello world|zone-01|one|two three|four", r2.body.items);
        try testing.expectEqualStrings("SAMEORIGIN", r2.getFirst("x-frame-options").?);
        try testing.expectEqualStrings("nosniff", r2.getFirst("x-content-type-options").?);
        try testing.expectEqualStrings("outer-in,inner-in,route,inner-out,outer-out", r2.getFirst("x-order").?);
    }

    // 2. Repeated slash segment preservation.
    {
        const spec: RequestSpec = .{ .method = "GET", .path = "/double//slash", .authority = "EXAMPLE.COM" };
        var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, spec);
        defer r1.deinit(testing.allocator);
        var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, spec);
        defer r2.deinit(testing.allocator);
        try expectSemanticParity(&r1, &r2);
        try testing.expectEqual(@as(u16, 200), r2.status);
        try testing.expectEqualStrings("distinct-empty-segment", r2.body.items);
    }

    // 3. Host authorization: allowed with port, disallowed, wrong port, X-Forwarded-Host ignored.
    {
        const allowed_port: RequestSpec = .{ .method = "GET", .path = "/api/public", .authority = "example.com:8080" };
        var ok1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, allowed_port);
        defer ok1.deinit(testing.allocator);
        var ok2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, allowed_port);
        defer ok2.deinit(testing.allocator);
        try expectSemanticParity(&ok1, &ok2);
        try testing.expectEqual(@as(u16, 200), ok2.status);

        const calls_before = parity_route_calls.load(.acquire);
        const bad_hosts = [_]RequestSpec{
            .{ .method = "GET", .path = "/api/public", .authority = "evil.test" },
            .{ .method = "GET", .path = "/api/public", .authority = "example.com:80" },
            .{
                .method = "GET",
                .path = "/api/public",
                .authority = "evil.test",
                .headers = &.{.{ .name = "X-Forwarded-Host", .value = "example.com" }},
            },
        };
        for (bad_hosts) |bad| {
            var b1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, bad);
            defer b1.deinit(testing.allocator);
            var b2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, bad);
            defer b2.deinit(testing.allocator);
            try expectSemanticParity(&b1, &b2);
            try testing.expectEqual(@as(u16, 403), b2.status);
            try testing.expectEqualStrings("Forbidden", b2.body.items);
            try testing.expectEqualStrings("DENY", b2.getFirst("x-frame-options").?);
        }
        // Host authorization must short-circuit before route dispatch on both protocols.
        try testing.expectEqual(calls_before, parity_route_calls.load(.acquire));
    }

    // 4. Sessions, repeated Set-Cookie headers, CSRF, bearer_token, and route_table.
    {
        const login_spec: RequestSpec = .{ .method = "POST", .path = "/login", .authority = "example.com" };
        var l1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, login_spec);
        defer l1.deinit(testing.allocator);
        var l2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, login_spec);
        defer l2.deinit(testing.allocator);

        // Both issue 3 Set-Cookie headers in identical order: prefs, XSRF-TOKEN, __Host-zoda_session.
        try testing.expectEqual(@as(u16, 200), l1.status);
        try testing.expectEqual(@as(u16, 200), l2.status);
        try testing.expectEqual(@as(usize, 3), l1.countHeader("set-cookie"));
        try testing.expectEqual(@as(usize, 3), l2.countHeader("set-cookie"));

        var h1_session_cookie: []const u8 = "";
        var h2_session_cookie: []const u8 = "";
        var idx1: usize = 0;
        for (l1.headers.items) |h| {
            if (!std.mem.eql(u8, h.name, "set-cookie")) continue;
            if (idx1 == 0) try testing.expectEqualStrings("prefs=dark; Path=/", h.value);
            if (idx1 == 1) try testing.expect(std.mem.startsWith(u8, h.value, "XSRF-TOKEN="));
            if (idx1 == 2) h1_session_cookie = cookieNameValue(h.value);
            idx1 += 1;
        }
        var idx2: usize = 0;
        for (l2.headers.items) |h| {
            if (!std.mem.eql(u8, h.name, "set-cookie")) continue;
            if (idx2 == 0) try testing.expectEqualStrings("prefs=dark; Path=/", h.value);
            if (idx2 == 1) try testing.expect(std.mem.startsWith(u8, h.value, "XSRF-TOKEN="));
            if (idx2 == 2) h2_session_cookie = cookieNameValue(h.value);
            idx2 += 1;
        }

        // Read back sessions on both protocols (using split Cookie headers on HTTP/2 too!).
        const read1_spec: RequestSpec = .{
            .method = "GET",
            .path = "/session-read",
            .headers = &.{
                .{ .name = "Cookie", .value = "prefs=dark" },
                .{ .name = "Cookie", .value = h1_session_cookie },
            },
        };
        const read2_spec: RequestSpec = .{
            .method = "GET",
            .path = "/session-read",
            .headers = &.{
                .{ .name = "Cookie", .value = "prefs=dark" },
                .{ .name = "Cookie", .value = h2_session_cookie },
            },
        };
        var s1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, read1_spec);
        defer s1.deinit(testing.allocator);
        var s2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, read2_spec);
        defer s2.deinit(testing.allocator);
        try expectSemanticParity(&s1, &s2);
        try testing.expectEqualStrings("user=alice", s2.body.items);

        // Protected route without bearer -> 401 + WWW-Authenticate: Bearer.
        const unauth: RequestSpec = .{ .method = "GET", .path = "/api/protected" };
        var unauth1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, unauth);
        defer unauth1.deinit(testing.allocator);
        var unauth2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, unauth);
        defer unauth2.deinit(testing.allocator);
        try expectSemanticParity(&unauth1, &unauth2);
        try testing.expectEqual(@as(u16, 401), unauth2.status);
        try testing.expectEqualStrings("Bearer", unauth2.getFirst("www-authenticate").?);

        // Protected route with valid bearer -> 200.
        const auth_get: RequestSpec = .{
            .method = "GET",
            .path = "/api/protected",
            .headers = &.{.{ .name = "Authorization", .value = "Bearer valid-token-123" }},
        };
        var ag1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, auth_get);
        defer ag1.deinit(testing.allocator);
        var ag2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, auth_get);
        defer ag2.deinit(testing.allocator);
        try expectSemanticParity(&ag1, &ag2);
        try testing.expectEqual(@as(u16, 200), ag2.status);
        try testing.expectEqualStrings("secret-api", ag2.body.items);

        // Protected POST without CSRF -> 403, zero side effects.
        const actions_before = parity_protected_actions.load(.acquire);
        const no_csrf: RequestSpec = .{
            .method = "POST",
            .path = "/api/action",
            .headers = &.{.{ .name = "Authorization", .value = "Bearer valid-token-123" }},
        };
        var nc1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, no_csrf);
        defer nc1.deinit(testing.allocator);
        var nc2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, no_csrf);
        defer nc2.deinit(testing.allocator);
        try expectSemanticParity(&nc1, &nc2);
        try testing.expectEqual(@as(u16, 403), nc2.status);
        try testing.expectEqual(actions_before, parity_protected_actions.load(.acquire));

        // Protected POST with valid Bearer + session Cookie + X-CSRF-Token -> 200, side effect once per protocol.
        var ok_act1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, .{
            .method = "POST",
            .path = "/api/action",
            .headers = &.{
                .{ .name = "Authorization", .value = "Bearer valid-token-123" },
                .{ .name = "Cookie", .value = h1_session_cookie },
                .{ .name = "X-CSRF-Token", .value = l1.body.items },
            },
        });
        defer ok_act1.deinit(testing.allocator);
        var ok_act2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, .{
            .method = "POST",
            .path = "/api/action",
            .headers = &.{
                .{ .name = "Authorization", .value = "Bearer valid-token-123" },
                .{ .name = "Cookie", .value = h2_session_cookie },
                .{ .name = "X-CSRF-Token", .value = l2.body.items },
            },
        });
        defer ok_act2.deinit(testing.allocator);
        try expectSemanticParity(&ok_act1, &ok_act2);
        try testing.expectEqual(@as(u16, 200), ok_act2.status);
        try testing.expectEqualStrings("action-ok", ok_act2.body.items);
        try testing.expectEqual(actions_before + 2, parity_protected_actions.load(.acquire));
    }

    // 5. Redirects (302, 307, 308), error_handler, status_handler, 404, and middleware short-circuit.
    const cases = [_]struct { spec: RequestSpec, status: u16, body: []const u8 }{
        .{ .spec = .{ .method = "GET", .path = "/redirect/302" }, .status = 302, .body = "" },
        .{ .spec = .{ .method = "POST", .path = "/redirect/307" }, .status = 307, .body = "" },
        .{ .spec = .{ .method = "GET", .path = "/redirect/308" }, .status = 308, .body = "" },
        .{ .spec = .{ .method = "GET", .path = "/boom-handled" }, .status = 503, .body = "recovered:RouteBoom" },
        .{ .spec = .{ .method = "GET", .path = "/boom-generic" }, .status = 500, .body = "custom-500" },
        .{ .spec = .{ .method = "GET", .path = "/route-404" }, .status = 404, .body = "route-owned-404" },
        .{ .spec = .{ .method = "GET", .path = "/missing" }, .status = 404, .body = "custom-404" },
        .{ .spec = .{ .method = "GET", .path = "/short-circuit" }, .status = 418, .body = "short-circuited" },
    };
    for (cases) |c| {
        var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, c.spec);
        defer r1.deinit(testing.allocator);
        var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, c.spec);
        defer r2.deinit(testing.allocator);
        try expectSemanticParity(&r1, &r2);
        try testing.expectEqual(c.status, r2.status);
        try testing.expectEqualStrings(c.body, r2.body.items);
    }

    // Verify every per-request plugin init was matched by a cleanup deinit.
    try testing.expect(plugin_inits.load(.acquire) > 0);
    try testing.expectEqual(plugin_inits.load(.acquire), plugin_deinits.load(.acquire));

    _ = h1_future.cancel(io) catch {};
    _ = h2_future.cancel(io) catch {};
    try waitUntilZero(&h1_stats.active, io);
    try waitUntilZero(&h2_stats.active, io);
    try testing.expectEqual(@as(usize, 0), h2_stats.streams_active.load(.acquire));
}

// ============================================================================
// Test 2: Multipart uploads, BodySink, res.stream, HEAD/204/205/304, framing
// header omission, and cleanup after middleware short-circuits & replacement
// ============================================================================

const StreamParityApp = zoda.app.App(struct {});

const CountingSource = struct {
    data: []const u8,
    offset: usize = 0,
    reads: *std.atomic.Value(usize),
    closes: *std.atomic.Value(usize),
    allocator: std.mem.Allocator,

    fn create(
        allocator: std.mem.Allocator,
        data: []const u8,
        known_length: bool,
        reads: *std.atomic.Value(usize),
        closes: *std.atomic.Value(usize),
    ) !zoda.response.BodyStream {
        const self = try allocator.create(CountingSource);
        self.* = .{
            .data = data,
            .reads = reads,
            .closes = closes,
            .allocator = allocator,
        };
        return .{
            .context = self,
            .length = if (known_length) data.len else null,
            .read = readFn,
            .close = closeFn,
        };
    }

    fn readFn(ctx: ?*anyopaque, buf: []u8) anyerror!usize {
        const self: *CountingSource = @ptrCast(@alignCast(ctx.?));
        _ = self.reads.fetchAdd(1, .acq_rel);
        if (self.offset >= self.data.len) return 0;
        const step = @min(@as(usize, 7), @min(buf.len, self.data.len - self.offset));
        @memcpy(buf[0..step], self.data[self.offset..][0..step]);
        self.offset += step;
        return step;
    }

    fn closeFn(ctx: ?*anyopaque) void {
        const self: *CountingSource = @ptrCast(@alignCast(ctx.?));
        _ = self.closes.fetchAdd(1, .acq_rel);
        self.allocator.destroy(self);
    }
};

const ParitySinkTracker = struct {
    opened: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(usize) = .init(0),
    aborted: std.atomic.Value(usize) = .init(0),

    const State = struct {
        tracker: *ParitySinkTracker,
        bytes: usize = 0,
        checksum: u32 = 0,
    };

    fn openFn(raw: *anyopaque, head: *zoda.router.Request, arena_al: std.mem.Allocator, _: usize) anyerror!?zoda.transport.BodySink {
        const self: *ParitySinkTracker = @ptrCast(@alignCast(raw));
        if (head.segments.len == 1 and std.mem.eql(u8, head.segments[0], "sink")) {
            _ = self.opened.fetchAdd(1, .acq_rel);
            const st = try arena_al.create(State);
            st.* = .{ .tracker = self };
            return .{
                .context = st,
                .write = writeFn,
                .finish = finishFn,
                .abort = abortFn,
            };
        }
        return null;
    }

    fn writeFn(raw: *anyopaque, chunk: []const u8) anyerror!void {
        const st: *State = @ptrCast(@alignCast(raw));
        st.bytes += chunk.len;
        for (chunk) |b| st.checksum +%= b;
    }

    fn finishFn(raw: *anyopaque) anyerror!void {
        const st: *State = @ptrCast(@alignCast(raw));
        _ = st.tracker.finished.fetchAdd(1, .acq_rel);
    }

    fn abortFn(raw: *anyopaque) void {
        const st: *State = @ptrCast(@alignCast(raw));
        _ = st.tracker.aborted.fetchAdd(1, .acq_rel);
    }
};

var stream_reads_count: std.atomic.Value(usize) = .init(0);
var stream_closes_count: std.atomic.Value(usize) = .init(0);
var sink_route_dispatches: std.atomic.Value(usize) = .init(0);

fn replaceStreamMiddleware(
    _: *const anyopaque,
    ctx: *StreamParityApp.Context,
    req: *zoda.router.Request,
    res: *zoda.response.Response,
    next: StreamParityApp.Next,
) anyerror!void {
    try next.call(ctx, req, res);
    if (req.segments.len == 1 and std.mem.eql(u8, req.segments[0], "replace-stream")) {
        // Replacing a streamed response must close the original BodyStream once.
        try res.text(202, "replaced-body");
    }
}

fn streamErrorHandler(
    _: *StreamParityApp.Context,
    _: *zoda.router.Request,
    res: *zoda.response.Response,
    _: anyerror,
) anyerror!void {
    return res.text(500, "cleared-stream");
}

fn streamParityRoute(_: *StreamParityApp.Context, req: *zoda.router.Request, res: *zoda.response.Response) anyerror!void {
    if (req.isLiteral("multipart") and req.method == .post) {
        const ct = (try req.getHeaderOne("content-type")) orelse return res.text(400, "missing-ct");
        var form = try zoda.multipart.parse(testing.allocator, ct, req.body);
        defer form.deinit();
        const note = form.get("note") orelse return res.text(400, "missing-note");
        const file = form.get("upload") orelse return res.text(400, "missing-file");
        const summary = try std.fmt.allocPrint(
            testing.allocator,
            "parts={d}|note={s}|file={s}:{s}:{s}",
            .{ form.parts.len, note.data, file.filename orelse "", file.content_type orelse "", file.data },
        );
        defer testing.allocator.free(summary);
        return res.text(200, summary);
    }

    if (req.isLiteral("sink") and req.method == .post) {
        _ = sink_route_dispatches.fetchAdd(1, .acq_rel);
        try testing.expect(req.body_streamed);
        try testing.expectEqual(@as(usize, 0), req.body.len);
        const st: *ParitySinkTracker.State = @ptrCast(@alignCast(req.body_sink.?));
        const msg = try std.fmt.allocPrint(testing.allocator, "sink={d}:{d}", .{ st.bytes, st.checksum });
        defer testing.allocator.free(msg);
        return res.text(200, msg);
    }

    if (req.isLiteral("stream-known") and (req.isGet() or req.method == .head)) {
        const bs = try CountingSource.create(testing.allocator, "known-length-streamed-payload", true, &stream_reads_count, &stream_closes_count);
        return res.streamBody(200, "text/plain", bs);
    }

    if (req.isLiteral("stream-unknown") and (req.isGet() or req.method == .head)) {
        const bs = try CountingSource.create(testing.allocator, "unknown-length-streamed-payload", false, &stream_reads_count, &stream_closes_count);
        return res.streamBody(200, "application/octet-stream", bs);
    }

    if (req.isLiteral("buffered") and (req.isGet() or req.method == .head)) {
        return res.text(200, "buffered-body");
    }

    if (req.isLiteral("status-204") and req.isGet()) {
        try res.setHeader("X-Notice", "empty-204");
        try res.setHeader("Content-Length", "999");
        try res.setHeader("Transfer-Encoding", "chunked");
        try res.text(204, "must-not-be-sent");
        return;
    }

    if (req.isLiteral("status-205") and req.isGet()) {
        try res.setHeader("X-Notice", "reset-205");
        try res.text(205, "must-not-be-sent");
        return;
    }

    if (req.isLiteral("status-304") and req.isGet()) {
        try res.text(200, "fresh-content");
        try zoda.plugins.http_cache.setETag(res, .strong("v1"));
        _ = try zoda.plugins.http_cache.evaluate(req, res);
        return;
    }

    if (req.isLiteral("framing-headers") and req.isGet()) {
        try res.setHeader("X-Semantic", "keep-me");
        try res.setHeader("Connection", "keep-alive");
        try res.setHeader("Keep-Alive", "timeout=5");
        try res.setHeader("Transfer-Encoding", "chunked");
        try res.setHeader("Content-Length", "9999");
        return res.text(200, "clean-body");
    }

    if (req.isLiteral("replace-stream") and req.isGet()) {
        const bs = try CountingSource.create(testing.allocator, "never-sent", true, &stream_reads_count, &stream_closes_count);
        return res.streamBody(200, "text/plain", bs);
    }

    if (req.isLiteral("error-after-stream") and req.isGet()) {
        const bs = try CountingSource.create(testing.allocator, "never-sent-err", true, &stream_reads_count, &stream_closes_count);
        try res.streamBody(200, "text/plain", bs);
        return error.StreamBoom;
    }
}

fn renderTooLargeParity(_: *anyopaque, head: *zoda.router.Request, limit: usize) anyerror!zoda.response.Response {
    var res = zoda.response.Response.init(testing.allocator);
    errdefer res.deinit();
    try res.setHeader("X-Policy", "body-limit");
    const msg = try std.fmt.allocPrint(testing.allocator, "over-limit:{s}:{d}", .{ head.target, limit });
    defer testing.allocator.free(msg);
    try res.text(413, msg);
    return res;
}

test "M6: HTTP/1.1 and HTTP/2 parity for multipart, BodySink, res.stream, HEAD/204/205/304, framing omission, and cleanup" {
    const io = testing.io;
    stream_reads_count.store(0, .release);
    stream_closes_count.store(0, .release);
    sink_route_dispatches.store(0, .release);

    const err_cfg: zoda.plugins.error_handler.Config(StreamParityApp) = .{
        .handler = streamErrorHandler,
    };
    const dummy_ctx: u8 = 0;

    var app = try StreamParityApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = streamParityRoute,
        .middleware = &.{
            zoda.plugins.error_handler.middleware(StreamParityApp, &err_cfg),
            .{ .config = &dummy_ctx, .invoke = replaceStreamMiddleware },
        },
    });
    defer app.deinit();

    var sink_tracker: ParitySinkTracker = .{};
    var hook_dummy: u8 = 0;
    const body_rules = [_]zoda.transport.BodyLimitRule{
        .{ .prefix = "/sink", .max_body_bytes = 32 },
    };

    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var h1_listener = try loopback.listen(io, .{ .reuse_address = true });
    defer h1_listener.deinit(io);
    var h2_listener = try loopback.listen(io, .{ .reuse_address = true });
    defer h2_listener.deinit(io);

    var h1_stats: zoda.server.Stats = .{};
    var h2_stats: zoda.server.Stats = .{};

    const base_cfg = zoda.server.Config{
        .body_limit_rules = &body_rules,
        .on_body_too_large = .{ .context = &hook_dummy, .render = renderTooLargeParity },
        .body_stream = .{ .context = &sink_tracker, .open = ParitySinkTracker.openFn },
        .shutdown_grace_period = .{ .raw = .fromMilliseconds(25), .clock = .awake },
    };
    var h1_cfg = base_cfg;
    h1_cfg.stats = &h1_stats;
    var h2_cfg = base_cfg;
    h2_cfg.stats = &h2_stats;

    const Runners = struct {
        fn runH1(alloc: std.mem.Allocator, run_io: Io, l: *net.Server, a: *const StreamParityApp, cfg: zoda.server.Config) !void {
            return zoda.server.serve(StreamParityApp, alloc, run_io, l, a, cfg);
        }
        fn runH2(alloc: std.mem.Allocator, run_io: Io, l: *net.Server, a: *const StreamParityApp, cfg: zoda.server.Config) !void {
            return driver.serveWithOptions(StreamParityApp, alloc, run_io, l, a, cfg, .{
                .response_stream_chunk_bytes = 8,
            });
        }
    };

    var h1_future = try io.concurrent(Runners.runH1, .{ testing.allocator, io, &h1_listener, &app, h1_cfg });
    defer _ = h1_future.cancel(io) catch {};
    var h2_future = try io.concurrent(Runners.runH2, .{ testing.allocator, io, &h2_listener, &app, h2_cfg });
    defer _ = h2_future.cancel(io) catch {};

    // 1. Multipart upload parity.
    {
        const mp_body =
            "--zoda-boundary\r\n" ++
            "Content-Disposition: form-data; name=\"note\"\r\n\r\n" ++
            "hello-mp\r\n" ++
            "--zoda-boundary\r\n" ++
            "Content-Disposition: form-data; name=\"upload\"; filename=\"doc.txt\"\r\n" ++
            "Content-Type: text/plain\r\n\r\n" ++
            "file-bytes-123\r\n" ++
            "--zoda-boundary--\r\n";
        const spec: RequestSpec = .{
            .method = "POST",
            .path = "/multipart",
            .headers = &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=zoda-boundary" }},
            .body = mp_body,
        };
        var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, spec);
        defer r1.deinit(testing.allocator);
        var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, spec);
        defer r2.deinit(testing.allocator);
        try expectSemanticParity(&r1, &r2);
        try testing.expectEqual(@as(u16, 200), r2.status);
        try testing.expectEqualStrings("parts=2|note=hello-mp|file=doc.txt:text/plain:file-bytes-123", r2.body.items);
    }

    // 2. BodySink exact limit (32 bytes) + over limit (40 bytes, chunked/unsized so abort runs).
    {
        const exact_spec: RequestSpec = .{
            .method = "POST",
            .path = "/sink",
            .body = "0123456789abcdef0123456789abcdef",
            .chunked_or_unsized = true,
        };
        var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, exact_spec);
        defer r1.deinit(testing.allocator);
        var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, exact_spec);
        defer r2.deinit(testing.allocator);
        try expectSemanticParity(&r1, &r2);
        try testing.expectEqual(@as(u16, 200), r2.status);
        try testing.expectEqual(@as(usize, 2), sink_tracker.finished.load(.acquire));
        try testing.expectEqual(@as(usize, 0), sink_tracker.aborted.load(.acquire));
        try testing.expectEqual(@as(usize, 2), sink_route_dispatches.load(.acquire));

        const over_spec: RequestSpec = .{
            .method = "POST",
            .path = "/sink",
            .body = "0123456789abcdef0123456789abcdef01234567",
            .chunked_or_unsized = true,
        };
        var o1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, over_spec);
        defer o1.deinit(testing.allocator);
        var o2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, over_spec);
        defer o2.deinit(testing.allocator);
        try expectSemanticParity(&o1, &o2);
        try testing.expectEqual(@as(u16, 413), o2.status);
        try testing.expectEqualStrings("over-limit:/sink:32", o2.body.items);
        try testing.expectEqualStrings("body-limit", o2.getFirst("x-policy").?);
        try testing.expectEqual(@as(usize, 2), sink_tracker.aborted.load(.acquire));
        try testing.expectEqual(@as(usize, 2), sink_route_dispatches.load(.acquire));
    }

    // 3. Streamed responses (known & unknown length), HEAD (buffered & streamed), 204, 205, 304.
    {
        for ([_]struct { spec: RequestSpec, status: u16, body: []const u8, has_ct: bool }{
            .{ .spec = .{ .method = "GET", .path = "/stream-known" }, .status = 200, .body = "known-length-streamed-payload", .has_ct = true },
            .{ .spec = .{ .method = "GET", .path = "/stream-unknown" }, .status = 200, .body = "unknown-length-streamed-payload", .has_ct = true },
            .{ .spec = .{ .method = "HEAD", .path = "/buffered" }, .status = 200, .body = "", .has_ct = true },
            .{ .spec = .{ .method = "GET", .path = "/status-204" }, .status = 204, .body = "", .has_ct = false },
            .{ .spec = .{ .method = "GET", .path = "/status-205" }, .status = 205, .body = "", .has_ct = false },
            .{
                .spec = .{
                    .method = "GET",
                    .path = "/status-304",
                    .headers = &.{.{ .name = "If-None-Match", .value = "\"v1\"" }},
                },
                .status = 304,
                .body = "",
                .has_ct = false,
            },
        }) |c| {
            var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, c.spec);
            defer r1.deinit(testing.allocator);
            var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, c.spec);
            defer r2.deinit(testing.allocator);
            try expectSemanticParity(&r1, &r2);
            try testing.expectEqual(c.status, r2.status);
            try testing.expectEqualStrings(c.body, r2.body.items);
            try testing.expectEqual(c.has_ct, r2.getFirst("content-type") != null);
        }

        // HEAD on a streamed response must close the stream without ever reading it.
        const reads_before_head = stream_reads_count.load(.acquire);
        const closes_before_head = stream_closes_count.load(.acquire);
        var rh1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, .{ .method = "HEAD", .path = "/stream-known" });
        defer rh1.deinit(testing.allocator);
        var rh2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, .{ .method = "HEAD", .path = "/stream-known" });
        defer rh2.deinit(testing.allocator);
        try expectSemanticParity(&rh1, &rh2);
        try testing.expectEqual(@as(u16, 200), rh2.status);
        try testing.expectEqualStrings("", rh2.body.items);
        try testing.expectEqualStrings("text/plain", rh2.getFirst("content-type").?);
        try testing.expectEqual(reads_before_head, stream_reads_count.load(.acquire));
        try testing.expectEqual(closes_before_head + 2, stream_closes_count.load(.acquire));
    }

    // 4. Semantic header preservation and protocol-specific framing field omission.
    {
        const spec: RequestSpec = .{ .method = "GET", .path = "/framing-headers" };
        var r1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, spec);
        defer r1.deinit(testing.allocator);
        var r2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, spec);
        defer r2.deinit(testing.allocator);
        try expectSemanticParity(&r1, &r2);
        try testing.expectEqual(@as(u16, 200), r2.status);
        try testing.expectEqualStrings("keep-me", r2.getFirst("x-semantic").?);
        try testing.expectEqualStrings("clean-body", r2.body.items);
    }

    // 5. Cleanup after middleware response replacement and error_handler res.clear() on res.stream.
    {
        const reads_before = stream_reads_count.load(.acquire);
        const closes_before = stream_closes_count.load(.acquire);

        var rep1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, .{ .method = "GET", .path = "/replace-stream" });
        defer rep1.deinit(testing.allocator);
        var rep2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, .{ .method = "GET", .path = "/replace-stream" });
        defer rep2.deinit(testing.allocator);
        try expectSemanticParity(&rep1, &rep2);
        try testing.expectEqual(@as(u16, 202), rep2.status);
        try testing.expectEqualStrings("replaced-body", rep2.body.items);

        var err1 = try sendHttp1(testing.allocator, io, &h1_listener.socket.address, .{ .method = "GET", .path = "/error-after-stream" });
        defer err1.deinit(testing.allocator);
        var err2 = try sendHttp2(testing.allocator, io, &h2_listener.socket.address, .{ .method = "GET", .path = "/error-after-stream" });
        defer err2.deinit(testing.allocator);
        try expectSemanticParity(&err1, &err2);
        try testing.expectEqual(@as(u16, 500), err2.status);
        try testing.expectEqualStrings("cleared-stream", err2.body.items);

        // Zero reads, 4 closes (2 protocols x 2 routes).
        try testing.expectEqual(reads_before, stream_reads_count.load(.acquire));
        try testing.expectEqual(closes_before + 4, stream_closes_count.load(.acquire));
    }

    _ = h1_future.cancel(io) catch {};
    _ = h2_future.cancel(io) catch {};
    try waitUntilZero(&h1_stats.active, io);
    try waitUntilZero(&h2_stats.active, io);
    try testing.expectEqual(@as(usize, 0), h2_stats.streams_active.load(.acquire));
}

// ============================================================================
// Test 3: Deadline scope mapping, handler budget reporting, and connection vs
// stream stats distinction
// ============================================================================

test "M6: HTTP/2 deadline scopes, handler budget reporting, and connection vs stream stats" {
    const io = testing.io;
    var release_slow: std.atomic.Value(bool) = .init(false);

    const StatsApp = struct {
        allocator: std.mem.Allocator,
        io: Io,
        release: *std.atomic.Value(bool),

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            if (req.isLiteral("slow")) {
                while (!self.release.load(.acquire)) {
                    try Io.sleep(self.io, .fromMilliseconds(2), .awake);
                }
            }
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            try res.text(200, "ok");
            return res;
        }
    };

    const Runner = struct {
        fn run(alloc: std.mem.Allocator, run_io: Io, l: *net.Server, a: *const StatsApp, cfg: zoda.server.Config) !void {
            return driver.serveWithOptions(StatsApp, alloc, run_io, l, a, cfg, .{
                .max_concurrent_handlers = 4,
            });
        }
    };

    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var stats: zoda.server.Stats = .{};
    const app: StatsApp = .{
        .allocator = testing.allocator,
        .io = io,
        .release = &release_slow,
    };

    // Note: keep_alive_idle_timeout (120ms) is intentionally SHORTER than the
    // slow handler duration (~160ms) to prove idle timeout only applies when
    // the connection is actually idle, never while streams/handlers are active.
    var server_future = try io.concurrent(Runner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        zoda.server.Config{
            .header_timeout = .{ .raw = .fromSeconds(2), .clock = .awake },
            .body_read_timeout = .{ .raw = .fromMilliseconds(40), .clock = .awake },
            .keep_alive_idle_timeout = .{ .raw = .fromMilliseconds(120), .clock = .awake },
            .write_timeout = .{ .raw = .fromSeconds(2), .clock = .awake },
            .handler_budget = .{ .raw = .fromMilliseconds(20), .clock = .awake },
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(100), .clock = .awake },
            .stats = &stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    // 1. Open ONE HTTP/2 connection with TWO concurrent slow streams.
    {
        var client = try H2TestClient.connect(testing.allocator, io, &listener.socket.address);
        defer client.deinit();

        const s1 = try client.sendRequest(.{ .method = "GET", .path = "/slow" });
        const s3 = try client.sendRequest(.{ .method = "GET", .path = "/slow" });

        // Wait until both handlers are executing concurrently.
        var waited: usize = 0;
        while (stats.handlers_active.load(.acquire) < 2) : (waited += 1) {
            try testing.expect(waited < 500);
            try Io.sleep(io, .fromMilliseconds(2), .awake);
        }

        // Distinguish active connection count (1) from active stream count (2)!
        try testing.expectEqual(@as(usize, 1), stats.active.load(.acquire));
        try testing.expectEqual(@as(usize, 2), stats.streams_active.load(.acquire));
        try testing.expectEqual(@as(usize, 2), stats.handlers_active.load(.acquire));

        // Hold past both handler_budget (20ms) and keep_alive_idle_timeout (120ms).
        try Io.sleep(io, .fromMilliseconds(160), .awake);
        release_slow.store(true, .release);

        var r1 = try client.receiveResponse(s1);
        defer r1.deinit(testing.allocator);
        var r3 = try client.receiveResponse(s3);
        defer r3.deinit(testing.allocator);
        try testing.expectEqual(@as(u16, 200), r1.status);
        try testing.expectEqual(@as(u16, 200), r3.status);

        try testing.expectEqual(@as(usize, 1), stats.peak.load(.acquire));
        try testing.expectEqual(@as(usize, 2), stats.streams_peak.load(.acquire));
        try testing.expectEqual(@as(usize, 2), stats.streams_total.load(.acquire));
        try testing.expectEqual(@as(usize, 0), stats.streams_active.load(.acquire));
        try testing.expectEqual(@as(usize, 2), stats.handlers_completed.load(.acquire));
        try testing.expectEqual(@as(usize, 2), stats.handlers_over_budget.load(.acquire));
        try testing.expect(stats.handler_nanoseconds_total.load(.acquire) > 0);
        try testing.expect(stats.handler_nanoseconds_max.load(.acquire) > 0);

        // 2. Per-stream body_read_timeout: stalled stream 5 resets while sibling stream 7 succeeds!
        const s5 = try client.engine.openStream();
        _ = try client.engine.send(.{ .send_headers = .{
            .stream_id = s5,
            .end_stream = false,
            .fields = &.{
                .{ .name = ":method", .value = "POST" },
                .{ .name = ":scheme", .value = "https" },
                .{ .name = ":path", .value = "/fast" },
                .{ .name = ":authority", .value = "example.com" },
            },
        } });
        try client.flush();

        // Sibling stream 7 completes immediately while stream 5 is stalled.
        const s7 = try client.sendRequest(.{ .method = "GET", .path = "/fast" });
        var r7 = try client.receiveResponse(s7);
        defer r7.deinit(testing.allocator);
        try testing.expectEqual(@as(u16, 200), r7.status);

        // Wait past body_read_timeout (40ms): server sends RST_STREAM(CANCEL)
        // for stream 5 without disturbing the connection.
        try Io.sleep(io, .fromMilliseconds(60), .awake);
        _ = try client.readStep(200);
        try testing.expectError(
            error.StreamClosed,
            client.engine.conn.stream_registry.?.getStream(@intCast(s5)),
        );

        // Stream 9 still works on the same connection after stream 5 timed out!
        const s9 = try client.sendRequest(.{ .method = "GET", .path = "/fast" });
        var r9 = try client.receiveResponse(s9);
        defer r9.deinit(testing.allocator);
        try testing.expectEqual(@as(u16, 200), r9.status);

        // 3. Connection-scoped keep_alive_idle_timeout: now that all streams are done,
        // sitting idle past 120ms closes the connection cleanly.
        try waitUntilZero(&stats.active, io);
        try testing.expectEqual(@as(usize, 0), stats.streams_active.load(.acquire));
        try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
    }

    _ = server_future.cancel(io) catch {};
    try waitUntilZero(&stats.active, io);
    try testing.expectEqual(@as(usize, 0), stats.streams_active.load(.acquire));
}
