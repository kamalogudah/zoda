//! Experimental HTTP/2 adapter using nghttp2 for protocol framing/HPACK.
//!
//! This module is opt-in (`zig build test-http2 -Dhttp2=true`) and intentionally
//! separate from the HTTP/1 wire adapter. nghttp2's native library is required
//! at build and run time. Responses are buffered; Zoda BodyStream is closed
//! without sending and answered with 501.
const std = @import("std");
const zoda = @import("zoda");
const Io = std.Io;
const net = Io.net;

const CField = extern struct {
    name: [*]const u8,
    name_len: usize,
    value: [*]const u8,
    value_len: usize,
};

const CResponse = extern struct {
    status: u16,
    headers: ?[*]const CField,
    header_count: usize,
    body: ?[*]const u8,
    body_len: usize,
};

const CSession = opaque {};
const DispatchFn = *const fn (
    context: ?*anyopaque,
    method: [*]const u8,
    method_len: usize,
    target: [*]const u8,
    target_len: usize,
    headers: ?[*]const CField,
    header_count: usize,
    body: ?[*]const u8,
    body_len: usize,
    response: *CResponse,
) callconv(.c) c_int;

extern "c" fn zoda_http2_session_new(
    context: ?*anyopaque,
    dispatch: DispatchFn,
    max_concurrent_streams: usize,
    max_headers: usize,
    max_header_bytes: usize,
    max_body_bytes: usize,
    max_connection_body_bytes: usize,
    reset_burst: u64,
    reset_rate: u64,
) ?*CSession;
extern "c" fn zoda_http2_session_del(session: ?*CSession) void;
extern "c" fn zoda_http2_session_feed(
    session: *CSession,
    data: [*]const u8,
    len: usize,
    consumed: *usize,
) c_int;
extern "c" fn zoda_http2_session_next_output(
    session: *CSession,
    data: *?[*]const u8,
) isize;
const TlsContext = opaque {};
extern "c" fn zoda_http2_tls_context_new(
    certificate_file: [*:0]const u8,
    private_key_file: [*:0]const u8,
) ?*TlsContext;
extern "c" fn zoda_http2_tls_context_del(context: *TlsContext) void;
extern "c" fn zoda_http2_serve_tls(
    tls_context: *TlsContext,
    socket_fd: c_int,
    context: ?*anyopaque,
    dispatch: DispatchFn,
    max_concurrent_streams: usize,
    max_headers: usize,
    max_header_bytes: usize,
    max_body_bytes: usize,
    max_connection_body_bytes: usize,
    reset_burst: u64,
    reset_rate: u64,
) c_int;

/// Production h2-only TLS listener settings. It bounds simultaneous accepted
/// sockets; the nghttp2 per-connection limits are supplied separately.
pub const ServerConfig = struct {
    limits: Limits = .default,
    max_connections: usize = 128,
    io_timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake },
    shutdown_grace_period: Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake },
    stats: ?*ServerStats = null,
};

pub const ServerStats = struct {
    active: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),
    admitted: std.atomic.Value(usize) = .init(0),
    rejected: std.atomic.Value(usize) = .init(0),
};

const H2Connection = struct {
    stream: net.Stream,
    next: ?*H2Connection = null,
};

const H2Registry = struct {
    mutex: Io.Mutex = .init,
    first: ?*H2Connection = null,

    fn add(self: *H2Registry, connection: *H2Connection, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        connection.next = self.first;
        self.first = connection;
    }

    fn remove(self: *H2Registry, connection: *H2Connection, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var cursor = &self.first;
        while (cursor.*) |current| {
            if (current == connection) {
                cursor.* = current.next;
                return;
            }
            cursor = &current.next;
        }
    }

    fn shutdownAll(self: *H2Registry, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var cursor = self.first;
        while (cursor) |connection| : (cursor = connection.next) {
            connection.stream.shutdown(io, .both) catch {};
        }
    }
};

fn reserveH2(stats: *ServerStats, limit: usize) bool {
    var active = stats.active.load(.acquire);
    while (active < limit) {
        if (stats.active.cmpxchgWeak(active, active + 1, .acq_rel, .acquire)) |observed| {
            active = observed;
        } else {
            _ = stats.admitted.fetchAdd(1, .monotonic);
            _ = stats.peak.fetchMax(active + 1, .monotonic);
            return true;
        }
    }
    return false;
}

fn shutdownH2(group: *Io.Group, registry: *H2Registry, stats: *ServerStats, io: Io, grace: Io.Clock.Duration) void {
    if (stats.active.load(.acquire) != 0) {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        grace.sleep(io) catch {};
        registry.shutdownAll(io);
    }
    group.cancel(io);
}

fn sentinelPath(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidTlsConfiguration;
    const copy = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(copy, path);
    return copy;
}

fn setTimeout(socket: net.Socket.Handle, duration: Io.Clock.Duration) !void {
    if (comptime @import("builtin").os.tag == .windows) return error.UnsupportedPlatform;
    const nanos = @max(duration.raw.nanoseconds, 1_000);
    const timeout = std.posix.timeval{
        .sec = @intCast(@divFloor(nanos, std.time.ns_per_s)),
        .usec = @intCast(@divFloor(@mod(nanos, std.time.ns_per_s), std.time.ns_per_us)),
    };
    const bytes = std.mem.asBytes(&timeout);
    try std.posix.setsockopt(socket, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes);
    try std.posix.setsockopt(socket, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes);
}

/// Serves HTTP/2 over a dedicated TLS listener. The TLS context (certificate
/// chain and matching key) is validated before accepting. TLS offers h2 only;
/// HTTP/1.1 and absent ALPN are closed without protocol fallback. The caller
/// owns the listener and must use a thread-safe allocator.
pub fn serveTls(
    comptime App: type,
    allocator: std.mem.Allocator,
    io: Io,
    listener: *net.Server,
    app: *const App,
    certificate_file: []const u8,
    private_key_file: []const u8,
    config: ServerConfig,
) !void {
    if (config.max_connections == 0) return error.InvalidServerConfiguration;
    const certificate = try sentinelPath(allocator, certificate_file);
    defer allocator.free(certificate);
    const private_key = try sentinelPath(allocator, private_key_file);
    defer allocator.free(private_key);
    const tls_context = zoda_http2_tls_context_new(certificate.ptr, private_key.ptr) orelse
        return error.InvalidTlsConfiguration;
    defer zoda_http2_tls_context_del(tls_context);

    var local_stats: ServerStats = .{};
    const stats = config.stats orelse &local_stats;
    var group: Io.Group = .init;
    var registry: H2Registry = .{};
    errdefer {
        registry.shutdownAll(io);
        group.cancel(io);
    }

    const Task = struct {
        allocator: std.mem.Allocator,
        io: Io,
        stream: *H2Connection,
        registry: *H2Registry,
        active: *std.atomic.Value(usize),
        tls_context: *TlsContext,
        app: *const App,
        config: ServerConfig,

        fn run(task: *@This()) Io.Cancelable!void {
            defer _ = task.active.fetchSub(1, .acq_rel);
            defer task.allocator.destroy(task);
            defer task.allocator.destroy(task.stream);
            defer task.stream.stream.close(task.io);
            defer task.registry.remove(task.stream, task.io);

            setTimeout(task.stream.stream.socket.handle, task.config.io_timeout) catch return;
            var adapter = Adapter(App).init(task.allocator, task.app, task.config.limits) catch return;
            defer adapter.deinit();
            adapter.serveTlsContext(task.stream.stream.socket.handle, task.tls_context) catch {};
        }
    };

    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.SocketNotListening => break,
            error.Canceled => {
                shutdownH2(&group, &registry, stats, io, config.shutdown_grace_period);
                return error.Canceled;
            },
            else => return err,
        };
        if (!reserveH2(stats, config.max_connections)) {
            _ = stats.rejected.fetchAdd(1, .monotonic);
            stream.close(io);
            continue;
        }
        const connection = allocator.create(H2Connection) catch |err| {
            _ = stats.active.fetchSub(1, .acq_rel);
            stream.close(io);
            return err;
        };
        connection.* = .{ .stream = stream };
        registry.add(connection, io);
        const task = allocator.create(Task) catch |err| {
            registry.remove(connection, io);
            connection.stream.close(io);
            allocator.destroy(connection);
            _ = stats.active.fetchSub(1, .acq_rel);
            return err;
        };
        task.* = .{
            .allocator = allocator,
            .io = io,
            .stream = connection,
            .registry = &registry,
            .active = &stats.active,
            .tls_context = tls_context,
            .app = app,
            .config = config,
        };
        group.concurrent(io, Task.run, .{task}) catch |err| {
            registry.remove(connection, io);
            connection.stream.close(io);
            allocator.destroy(connection);
            allocator.destroy(task);
            _ = stats.active.fetchSub(1, .acq_rel);
            return err;
        };
    }

    shutdownH2(&group, &registry, stats, io, config.shutdown_grace_period);
}

pub const Limits = struct {
    request: zoda.request.Limits = .default,
    max_concurrent_streams: usize = 64,
    /// Aggregate buffered request bodies retained by one connection.
    max_connection_body_bytes: usize = 4 * 1024 * 1024,
    rapid_reset_burst: u64 = 1000,
    rapid_reset_rate: u64 = 33,

    pub const default: Limits = .{};
};

/// Runs one HTTP/2 connection over caller-owned Zig I/O interfaces. The caller
/// owns TLS, deadlines, connection admission, and socket shutdown; this adapter
/// owns only nghttp2 session/stream protocol state.
pub fn serve(
    comptime App: type,
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    app: *const App,
    limits: Limits,
) !void {
    var adapter = try Adapter(App).init(allocator, app, limits);
    defer adapter.deinit();

    const preface = try adapter.drainOutput();
    defer allocator.free(preface);
    try writer.writeAll(preface);
    try writer.flush();

    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        var vectors: [1][]u8 = .{&buffer};
        const n = reader.readVec(&vectors) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0) return;
        const output = try adapter.receive(buffer[0..n]);
        defer allocator.free(output);
        if (output.len == 0) continue;
        try writer.writeAll(output);
        try writer.flush();
    }
}

pub fn Adapter(comptime App: type) type {
    return struct {
        const Self = @This();

        const Context = struct {
            allocator: std.mem.Allocator,
            app: *const App,
            limits: Limits,
            scratch: std.heap.ArenaAllocator,
        };

        allocator: std.mem.Allocator,
        context: *Context,
        inner: *CSession,

        pub fn init(allocator: std.mem.Allocator, app: *const App, limits: Limits) !Self {
            const context = try allocator.create(Context);
            errdefer allocator.destroy(context);
            context.* = .{
                .allocator = allocator,
                .app = app,
                .limits = limits,
                .scratch = std.heap.ArenaAllocator.init(allocator),
            };
            errdefer context.scratch.deinit();
            const inner = zoda_http2_session_new(
                context,
                dispatch,
                limits.max_concurrent_streams,
                limits.request.max_headers,
                limits.request.header_bytes,
                limits.request.max_body_bytes,
                limits.max_connection_body_bytes,
                limits.rapid_reset_burst,
                limits.rapid_reset_rate,
            ) orelse return error.Http2SessionInitFailed;
            return .{ .allocator = allocator, .context = context, .inner = inner };
        }

        pub fn deinit(self: *Self) void {
            zoda_http2_session_del(self.inner);
            self.context.scratch.deinit();
            self.allocator.destroy(self.context);
        }

        /// Feeds received HTTP/2 bytes and returns an owned slice of response
        /// frames ready to write to the connection. Callers must write all
        /// bytes before reusing or freeing the result.
        pub fn receive(self: *Self, bytes: []const u8) ![]u8 {
            var offset: usize = 0;
            while (offset < bytes.len) {
                var consumed: usize = 0;
                const rv = zoda_http2_session_feed(self.inner, bytes[offset..].ptr, bytes.len - offset, &consumed);
                if (rv != 0 or consumed == 0) return error.Http2ProtocolError;
                offset += consumed;
            }

            return self.drainOutput();
        }

        /// Returns pending server preface/response frames. Drain and send this
        /// once after accepting a connection, before waiting for client bytes.
        pub fn drainOutput(self: *Self) ![]u8 {
            var output: std.ArrayList(u8) = .empty;
            errdefer output.deinit(self.allocator);
            while (true) {
                var data: ?[*]const u8 = null;
                const len = zoda_http2_session_next_output(self.inner, &data);
                if (len < 0) return error.Http2SendError;
                if (len == 0) break;
                try output.appendSlice(self.allocator, data.?[0..@intCast(len)]);
            }
            return output.toOwnedSlice(self.allocator);
        }

        /// Serves one accepted TCP descriptor after a TLS handshake that must
        /// negotiate ALPN `h2`. This experimental OpenSSL path does not offer
        /// HTTP/1.1 fallback; applications that need mixed ALPN should route
        /// the HTTP/1 protocol to its separate existing server listener.
        pub fn serveTlsFd(
            self: *Self,
            socket_fd: c_int,
            certificate_file: [:0]const u8,
            private_key_file: [:0]const u8,
        ) !void {
            const tls_context = zoda_http2_tls_context_new(certificate_file.ptr, private_key_file.ptr) orelse
                return error.InvalidTlsConfiguration;
            defer zoda_http2_tls_context_del(tls_context);
            try self.serveTlsContext(socket_fd, tls_context);
        }

        fn serveTlsContext(self: *Self, socket_fd: c_int, tls_context: *TlsContext) !void {
            const rv = zoda_http2_serve_tls(
                tls_context,
                socket_fd,
                self.context,
                dispatch,
                self.context.limits.max_concurrent_streams,
                self.context.limits.request.max_headers,
                self.context.limits.request.header_bytes,
                self.context.limits.request.max_body_bytes,
                self.context.limits.max_connection_body_bytes,
                self.context.limits.rapid_reset_burst,
                self.context.limits.rapid_reset_rate,
            );
            if (rv != 0) return error.Http2TlsFailed;
        }

        fn dispatch(
            raw: ?*anyopaque,
            method_ptr: [*]const u8,
            method_len: usize,
            target_ptr: [*]const u8,
            target_len: usize,
            headers_ptr: ?[*]const CField,
            header_count: usize,
            body_ptr: ?[*]const u8,
            body_len: usize,
            out: *CResponse,
        ) callconv(.c) c_int {
            const context: *Context = @ptrCast(@alignCast(raw.?));
            _ = context.scratch.reset(.retain_capacity);
            const allocator = context.scratch.allocator();
            const method_bytes = method_ptr[0..method_len];
            const target = target_ptr[0..target_len];
            const method = parseMethod(method_bytes) orelse {
                setPlain(allocator, out, 501, "method not supported") catch return -1;
                return 0;
            };

            var arena = zoda.request.parseOriginForm(allocator, context.limits.request, target) catch |err| {
                const status: u16 = if (err == error.TargetTooLong) 414 else 400;
                setPlain(allocator, out, status, "invalid request target") catch return -1;
                return 0;
            };
            defer arena.deinit();

            const headers = allocator.alloc(zoda.router.Header, header_count) catch return -1;
            if (header_count > 0) {
                const incoming = headers_ptr orelse return -1;
                for (incoming[0..header_count], 0..) |header, i| {
                    headers[i] = .{
                        .name = header.name[0..header.name_len],
                        .value = header.value[0..header.value_len],
                    };
                }
            }
            arena.copyHeaders(headers) catch |err| {
                const status: u16 = switch (err) {
                    error.TooManyHeaders, error.HeaderBytesExceeded => 431,
                    else => return -1,
                };
                setPlain(allocator, out, status, "request headers too large") catch return -1;
                return 0;
            };
            const body = if (body_len == 0) &.{} else body_ptr.?[0..body_len];
            arena.copyBody(body) catch |err| {
                if (err == error.BodyTooLarge) {
                    setPlain(allocator, out, 413, "request body too large") catch return -1;
                    return 0;
                }
                return -1;
            };

            var request = arena.requestView(method);
            var response = context.app.dispatch(&request) catch {
                setPlain(allocator, out, 500, "internal server error") catch return -1;
                return 0;
            };
            defer response.deinit();
            if (response.stream != null) {
                setPlain(allocator, out, 501, "streaming responses are unsupported over HTTP/2") catch return -1;
                return 0;
            }

            var count: usize = response.header_count;
            var content_type_exists = false;
            for (response.headers[0..response.header_count]) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "content-type")) content_type_exists = true;
            }
            if (response.content_type.len > 0 and !content_type_exists) count += 1;
            const output_headers = allocator.alloc(CField, count) catch return -1;
            var i: usize = 0;
            for (response.headers[0..response.header_count]) |header| {
                const name_copy = allocator.dupe(u8, header.name) catch return -1;
                _ = std.ascii.lowerString(name_copy, name_copy);
                const value_copy = allocator.dupe(u8, header.value) catch return -1;
                output_headers[i] = .{
                    .name = name_copy.ptr,
                    .name_len = name_copy.len,
                    .value = value_copy.ptr,
                    .value_len = value_copy.len,
                };
                i += 1;
            }
            if (response.content_type.len > 0 and !content_type_exists) {
                const value_copy = allocator.dupe(u8, response.content_type) catch return -1;
                output_headers[i] = .{
                    .name = "content-type".ptr,
                    .name_len = "content-type".len,
                    .value = value_copy.ptr,
                    .value_len = value_copy.len,
                };
            }
            const body_copy = allocator.dupe(u8, response.body) catch return -1;
            out.* = .{
                .status = response.status_code,
                .headers = output_headers.ptr,
                .header_count = count,
                .body = body_copy.ptr,
                .body_len = body_copy.len,
            };
            return 0;
        }
    };
}

fn setPlain(allocator: std.mem.Allocator, out: *CResponse, status: u16, text: []const u8) !void {
    const body = try allocator.dupe(u8, text);
    out.* = .{ .status = status, .headers = null, .header_count = 0, .body = body.ptr, .body_len = body.len };
}

fn parseMethod(method: []const u8) ?zoda.router.Method {
    const known = .{
        .{ "GET", zoda.router.Method.get },         .{ "POST", zoda.router.Method.post },
        .{ "PUT", zoda.router.Method.put },         .{ "DELETE", zoda.router.Method.delete },
        .{ "PATCH", zoda.router.Method.patch },     .{ "HEAD", zoda.router.Method.head },
        .{ "OPTIONS", zoda.router.Method.options }, .{ "TRACE", zoda.router.Method.trace },
        .{ "CONNECT", zoda.router.Method.connect }, .{ "QUERY", zoda.router.Method.query },
    };
    inline for (known) |entry| if (std.mem.eql(u8, method, entry[0])) return entry[1];
    return null;
}

test "nghttp2 adapter dispatches bounded origin-form requests and filters response fields" {
    const TestApp = struct {
        calls: *usize,
        repeated_headers: *usize,
        fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.calls.* += 1;
            var repeated = req.getAllHeaders("x-test");
            while (repeated.next()) |_| self.repeated_headers.* += 1;
            var response = zoda.response.Response.init(std.testing.allocator);
            try response.text(200, req.body);
            try response.setHeader("Set-Cookie", "one=1");
            try response.setHeader("Set-Cookie", "two=2");
            try response.setHeader("Connection", "close, X-Internal");
            try response.setHeader("X-Internal", "must-not-leak");
            try response.setHeader("Content-Length", "7");
            return response;
        }
    };
    const Bridge = Adapter(TestApp);
    var calls: usize = 0;
    var repeated_headers: usize = 0;
    const app = TestApp{ .calls = &calls, .repeated_headers = &repeated_headers };
    var adapter = try Bridge.init(std.testing.allocator, &app, .default);
    defer adapter.deinit();

    var response: CResponse = undefined;
    const headers = [_]CField{
        .{ .name = "x-test", .name_len = 6, .value = "a", .value_len = 1 },
        .{ .name = "x-test", .name_len = 6, .value = "b", .value_len = 1 },
    };
    try std.testing.expectEqual(@as(c_int, 0), Bridge.dispatch(
        adapter.context,
        "POST",
        4,
        "/echo?q=1",
        9,
        &headers,
        headers.len,
        "payload",
        7,
        &response,
    ));
    try std.testing.expectEqual(@as(u16, 200), response.status);
    try std.testing.expectEqualStrings("payload", response.body.?[0..response.body_len]);
    try std.testing.expectEqual(@as(usize, 6), response.header_count);
    try std.testing.expectEqual(@as(usize, 2), repeated_headers);
    try std.testing.expectEqualStrings("set-cookie", response.headers.?[0].name[0..response.headers.?[0].name_len]);
    try std.testing.expectEqualStrings("set-cookie", response.headers.?[1].name[0..response.headers.?[1].name_len]);
    try std.testing.expectEqualStrings("content-length", response.headers.?[4].name[0..response.headers.?[4].name_len]);
    try std.testing.expectEqual(@as(usize, 1), calls);

    try std.testing.expectEqual(@as(c_int, 0), Bridge.dispatch(
        adapter.context,
        "GET",
        3,
        "/../bad",
        7,
        null,
        0,
        null,
        0,
        &response,
    ));
    try std.testing.expectEqual(@as(u16, 400), response.status);
    try std.testing.expectEqual(@as(usize, 1), calls);

    try std.testing.expectEqual(@as(c_int, 0), Bridge.dispatch(
        adapter.context,
        "BREW",
        4,
        "/",
        1,
        null,
        0,
        null,
        0,
        &response,
    ));
    try std.testing.expectEqual(@as(u16, 501), response.status);
    try std.testing.expectEqual(@as(usize, 1), calls);

    var bounded = try Bridge.init(std.testing.allocator, &app, .{ .request = .{ .max_body_bytes = 3 } });
    defer bounded.deinit();
    try std.testing.expectEqual(@as(c_int, 0), Bridge.dispatch(
        bounded.context,
        "POST",
        4,
        "/echo",
        5,
        null,
        0,
        "four",
        4,
        &response,
    ));
    try std.testing.expectEqual(@as(u16, 413), response.status);
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "HTTP/2 runtime admission remains within its configured connection limit" {
    var stats: ServerStats = .{};
    try std.testing.expect(reserveH2(&stats, 2));
    try std.testing.expect(reserveH2(&stats, 2));
    try std.testing.expect(!reserveH2(&stats, 2));
    try std.testing.expectEqual(@as(usize, 2), stats.active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), stats.peak.load(.acquire));
    _ = stats.active.fetchSub(1, .acq_rel);
    try std.testing.expect(reserveH2(&stats, 2));
    try std.testing.expectEqual(@as(usize, 3), stats.admitted.load(.acquire));
}
