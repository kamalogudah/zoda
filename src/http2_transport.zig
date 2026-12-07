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
    max_response_bytes: usize,
    max_process_streams: usize,
    max_process_body_bytes: usize,
    max_process_response_bytes: usize,
    max_process_header_bytes: usize,
    budget: BudgetFn,
    budget_context: ?*anyopaque,
    reset_burst: u64,
    reset_rate: u64,
) ?*CSession;
extern "c" fn zoda_http2_session_del(session: ?*CSession) void;
const CSessionStats = extern struct {
    active_streams: usize,
    active_request_body_bytes: usize,
    active_response_body_bytes: usize,
    active_header_bytes: usize,
    resets: usize,
    limit_rejections: usize,
};
extern "c" fn zoda_http2_session_get_stats(session: *const CSession, stats: *CSessionStats) void;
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
    max_response_bytes: usize,
    max_process_streams: usize,
    max_process_body_bytes: usize,
    max_process_response_bytes: usize,
    max_process_header_bytes: usize,
    budget: BudgetFn,
    budget_context: ?*anyopaque,
    reset_burst: u64,
    reset_rate: u64,
    handshake_timeout_ns: u64,
    initial_connection_timeout_ns: u64,
    frame_read_timeout_ns: u64,
    response_write_timeout_ns: u64,
    idle_timeout_ns: u64,
    shutdown_flag: ?*c_int,
) c_int;

extern "c" fn zoda_http2_test_client_connect(socket_fd: c_int) ?*anyopaque;
extern "c" fn zoda_http2_test_client_write(client: *anyopaque, buffer: [*]const u8, length: usize) c_int;
extern "c" fn zoda_http2_test_client_read(client: *anyopaque, buffer: [*]u8, length: usize) c_int;
extern "c" fn zoda_http2_test_client_selected_h2(client: *anyopaque) c_int;
extern "c" fn zoda_http2_test_client_destroy(client: *anyopaque) void;

const BudgetFn = *const fn (?*anyopaque, c_uint, usize, c_int) callconv(.c) c_int;

pub const ProcessStats = struct {
    active_connections: std.atomic.Value(usize) = .init(0),
    active_streams: std.atomic.Value(usize) = .init(0),
    request_body_bytes: std.atomic.Value(usize) = .init(0),
    response_body_bytes: std.atomic.Value(usize) = .init(0),
    header_bytes: std.atomic.Value(usize) = .init(0),
    resets: std.atomic.Value(usize) = .init(0),
    limit_rejections: std.atomic.Value(usize) = .init(0),

    pub fn snapshot(self: *const ProcessStats) ProcessStatsSnapshot {
        return .{ .active_connections = self.active_connections.load(.acquire), .active_streams = self.active_streams.load(.acquire), .request_body_bytes = self.request_body_bytes.load(.acquire), .response_body_bytes = self.response_body_bytes.load(.acquire), .header_bytes = self.header_bytes.load(.acquire), .resets = self.resets.load(.acquire), .limit_rejections = self.limit_rejections.load(.acquire) };
    }
};

pub const ProcessStatsSnapshot = struct {
    active_connections: usize,
    active_streams: usize,
    request_body_bytes: usize,
    response_body_bytes: usize,
    header_bytes: usize,
    resets: usize,
    limit_rejections: usize,
};

pub const ProcessBudget = struct {
    limits: ProcessLimits,
    stats: *ProcessStats,

    pub fn init(limits: ProcessLimits, stats: *ProcessStats) ProcessBudget {
        return .{ .limits = limits, .stats = stats };
    }

    fn reserve(counter: *std.atomic.Value(usize), max: usize, amount: usize, acquiring: bool) bool {
        var value = counter.load(.acquire);
        if (!acquiring) {
            while (true) {
                if (amount > value) return false;
                const next = value - amount;
                if (counter.cmpxchgWeak(value, next, .acq_rel, .acquire)) |observed| value = observed else return true;
            }
        }
        while (value <= max and amount <= max - value) {
            if (counter.cmpxchgWeak(value, value + amount, .acq_rel, .acquire)) |observed| value = observed else return true;
        }
        return false;
    }

    fn callback(raw: ?*anyopaque, kind: c_uint, amount: usize, reserve_budget: c_int) callconv(.c) c_int {
        const self: *ProcessBudget = @ptrCast(@alignCast(raw.?));
        const acquiring = reserve_budget != 0;
        const ok = switch (kind) {
            0 => reserve(&self.stats.active_streams, self.limits.active_streams, amount, acquiring),
            1 => reserve(&self.stats.request_body_bytes, self.limits.request_body_bytes, amount, acquiring),
            2 => reserve(&self.stats.response_body_bytes, self.limits.response_body_bytes, amount, acquiring),
            3 => reserve(&self.stats.header_bytes, self.limits.header_bytes, amount, acquiring),
            4 => blk: {
                if (acquiring) _ = self.stats.resets.fetchAdd(amount, .monotonic);
                break :blk true;
            },
            5 => reserve(&self.stats.active_connections, self.limits.active_connections, amount, acquiring),
            6 => blk: {
                if (acquiring) _ = self.stats.limit_rejections.fetchAdd(amount, .monotonic);
                break :blk true;
            },
            else => false,
        };
        return @intFromBool(ok);
    }
};

pub const ProcessLimits = struct {
    active_connections: usize = 128,
    active_streams: usize = 4096,
    request_body_bytes: usize = 64 * 1024 * 1024,
    response_body_bytes: usize = 64 * 1024 * 1024,
    header_bytes: usize = 64 * 1024 * 1024,
};

/// Production h2-only TLS listener settings. It bounds simultaneous accepted
/// sockets; the nghttp2 per-connection limits are supplied separately.
pub const ServerConfig = struct {
    limits: Limits = .default,
    max_connections: usize = 128,
    process_limits: ProcessLimits = .{},
    /// Share this budget across listener instances for process-wide limits.
    process_budget: ?*ProcessBudget = null,
    /// Absolute CLOCK_MONOTONIC deadline for the TLS handshake.
    handshake_timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake },
    /// Absolute deadline for receiving the 24-byte client connection preface.
    initial_connection_timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake },
    /// Absolute deadline from the first byte of an HTTP/2 frame through payload.
    frame_read_timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(60), .clock = .awake },
    /// One absolute deadline for a complete nghttp2 output flush.
    response_write_timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake },
    /// Maximum silence between inbound TLS application-data reads.
    idle_timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(30), .clock = .awake },
    /// Graceful shutdown sends GOAWAY and drains accepted streams. The runtime
    /// waits up to this interval for workers to finish, then force-closes the
    /// remaining sockets. It is not a hard bound on a synchronous handler.
    shutdown_grace_period: Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake },
    stats: ?*ServerStats = null,
};

pub const ServerStats = struct {
    active: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),
    admitted: std.atomic.Value(usize) = .init(0),
    rejected: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
};

const H2Connection = struct {
    stream: net.Stream,
    next: ?*H2Connection = null,
    /// Set by the runtime to request graceful shutdown (GOAWAY + drain). The
    /// C serve loop polls it; written/read atomically across threads.
    shutdown_flag: c_int = 0,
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

    /// Signals every registered connection to begin graceful shutdown. The C
    /// serve loop responds by sending GOAWAY and draining accepted streams.
    fn signalDrainAll(self: *H2Registry, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var cursor = self.first;
        while (cursor) |connection| : (cursor = connection.next) {
            @atomicStore(c_int, &connection.shutdown_flag, 1, .release);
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

/// Stops admission (the caller has already left the accept loop), signals every
/// active connection to GOAWAY and drain, waits *up to* `grace` for the active
/// count to reach zero, then force-closes any remaining sockets and joins the
/// worker group. A synchronous `App.dispatch` cannot be preempted; if one is
/// still running when grace expires its socket is force-closed and the worker
/// is joined once the handler returns (no hard handler cancellation).
fn shutdownH2(group: *Io.Group, registry: *H2Registry, stats: *ServerStats, io: Io, grace: Io.Clock.Duration) void {
    if (stats.active.load(.acquire) != 0) {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        registry.signalDrainAll(io);
        const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(grace);
        while (stats.active.load(.acquire) != 0) {
            if (deadline.durationFromNow(io).raw.nanoseconds <= 0) break;
            Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        if (stats.active.load(.acquire) != 0) registry.shutdownAll(io);
    }
    group.cancel(io);
    std.debug.assert(stats.active.load(.acquire) == 0);
}

fn sentinelPath(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidTlsConfiguration;
    const copy = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(copy, path);
    return copy;
}

fn timeoutNs(duration: Io.Clock.Duration) u64 {
    return @intCast(@min(@max(duration.raw.nanoseconds, 1_000), std.math.maxInt(u64)));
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
    const budget_limits = if (config.process_budget) |shared| shared.limits else config.process_limits;
    if (config.max_connections == 0 or !validLimits(config.limits) or !validProcessLimits(budget_limits)) return error.InvalidServerConfiguration;
    const certificate = try sentinelPath(allocator, certificate_file);
    defer allocator.free(certificate);
    const private_key = try sentinelPath(allocator, private_key_file);
    defer allocator.free(private_key);
    const tls_context = zoda_http2_tls_context_new(certificate.ptr, private_key.ptr) orelse
        return error.InvalidTlsConfiguration;
    defer zoda_http2_tls_context_del(tls_context);

    var local_stats: ServerStats = .{};
    const stats = config.stats orelse &local_stats;
    var local_process_stats: ProcessStats = .{};
    var local_budget = ProcessBudget.init(budget_limits, &local_process_stats);
    const budget = config.process_budget orelse &local_budget;
    var group: Io.Group = .init;
    var registry: H2Registry = .{};
    errdefer {
        registry.shutdownAll(io);
        group.cancel(io);
        std.debug.assert(stats.active.load(.acquire) == 0);
    }

    const Task = struct {
        allocator: std.mem.Allocator,
        io: Io,
        stream: *H2Connection,
        registry: *H2Registry,
        active: *std.atomic.Value(usize),
        stats: *ServerStats,
        tls_context: *TlsContext,
        app: *const App,
        config: ServerConfig,
        budget: *ProcessBudget,

        fn run(task: *@This()) Io.Cancelable!void {
            // Defers run in reverse order: unregister and close the socket,
            // release budgets and counters, and only then free the connection
            // and task. Destroying the task first would dangle every later
            // `task.*` access (the admission counter lives behind task.active).
            defer task.allocator.destroy(task);
            defer task.allocator.destroy(task.stream);
            defer _ = task.stats.finished.fetchAdd(1, .monotonic);
            defer _ = task.active.fetchSub(1, .acq_rel);
            defer _ = ProcessBudget.callback(task.budget, 5, 1, 0);
            defer task.stream.stream.close(task.io);
            defer task.registry.remove(task.stream, task.io);

            var adapter = Adapter(App).initWithBudget(task.allocator, task.app, task.config.limits, task.budget) catch {
                _ = task.stats.failed.fetchAdd(1, .monotonic);
                return;
            };
            defer adapter.deinit();
            adapter.serveTlsContext(task.stream.stream.socket.handle, task.tls_context, task.config, &task.stream.shutdown_flag) catch {
                _ = task.stats.failed.fetchAdd(1, .monotonic);
            };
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
        const local_reserved = reserveH2(stats, config.max_connections);
        const process_reserved = local_reserved and ProcessBudget.callback(budget, 5, 1, 1) != 0;
        if (!process_reserved) {
            _ = stats.rejected.fetchAdd(1, .monotonic);
            if (local_reserved) _ = stats.active.fetchSub(1, .acq_rel);
            stream.close(io);
            continue;
        }
        const connection = allocator.create(H2Connection) catch |err| {
            _ = ProcessBudget.callback(budget, 5, 1, 0);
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
            _ = ProcessBudget.callback(budget, 5, 1, 0);
            return err;
        };
        task.* = .{
            .allocator = allocator,
            .io = io,
            .stream = connection,
            .registry = &registry,
            .active = &stats.active,
            .stats = stats,
            .tls_context = tls_context,
            .app = app,
            .config = config,
            .budget = budget,
        };
        group.concurrent(io, Task.run, .{task}) catch |err| {
            registry.remove(connection, io);
            connection.stream.close(io);
            allocator.destroy(connection);
            allocator.destroy(task);
            _ = stats.active.fetchSub(1, .acq_rel);
            _ = ProcessBudget.callback(budget, 5, 1, 0);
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
    /// Aggregate response body bytes retained by one connection.
    max_response_bytes: usize = 4 * 1024 * 1024,
    rapid_reset_burst: u64 = 1000,
    rapid_reset_rate: u64 = 33,

    pub const default: Limits = .{};
};

fn validProcessLimits(limits: ProcessLimits) bool {
    return limits.active_connections > 0 and limits.active_streams > 0 and
        limits.request_body_bytes > 0 and limits.response_body_bytes > 0 and
        limits.header_bytes > 0;
}

fn validLimits(limits: Limits) bool {
    return limits.max_concurrent_streams > 0 and limits.max_concurrent_streams <= std.math.maxInt(u32) and
        limits.request.max_headers > 0 and limits.request.header_bytes > 0 and
        limits.request.max_body_bytes > 0 and limits.max_connection_body_bytes >= limits.request.max_body_bytes and
        limits.max_response_bytes > 0 and limits.max_connection_body_bytes <= std.math.maxInt(i32) and
        limits.rapid_reset_burst > 0 and limits.rapid_reset_rate > 0 and
        limits.request.header_bytes <= std.math.maxInt(u32) and
        limits.max_concurrent_streams <= std.math.maxInt(usize) / limits.request.header_bytes;
}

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
            local_stats: ProcessStats,
            local_budget: ProcessBudget,
            budget: *ProcessBudget,
        };

        allocator: std.mem.Allocator,
        context: *Context,
        inner: *CSession,

        pub fn init(allocator: std.mem.Allocator, app: *const App, limits: Limits) !Self {
            if (!validLimits(limits)) return error.InvalidHttp2Limits;
            return initWithBudget(allocator, app, limits, null);
        }

        fn initWithBudget(allocator: std.mem.Allocator, app: *const App, limits: Limits, shared_budget: ?*ProcessBudget) !Self {
            const local_limits: ProcessLimits = .{
                .active_streams = limits.max_concurrent_streams,
                .request_body_bytes = limits.max_connection_body_bytes,
                .response_body_bytes = limits.max_response_bytes,
                .header_bytes = limits.max_concurrent_streams * limits.request.header_bytes,
            };
            const context = try allocator.create(Context);
            errdefer allocator.destroy(context);
            context.* = .{
                .allocator = allocator,
                .app = app,
                .limits = limits,
                .scratch = std.heap.ArenaAllocator.init(allocator),
                .local_stats = .{},
                .local_budget = undefined,
                .budget = undefined,
            };
            context.local_budget = .{ .limits = local_limits, .stats = &context.local_stats };
            context.budget = shared_budget orelse &context.local_budget;
            errdefer context.scratch.deinit();
            const inner = zoda_http2_session_new(
                context,
                dispatch,
                limits.max_concurrent_streams,
                limits.request.max_headers,
                limits.request.header_bytes,
                limits.request.max_body_bytes,
                limits.max_connection_body_bytes,
                limits.max_response_bytes,
                context.budget.limits.active_streams,
                context.budget.limits.request_body_bytes,
                context.budget.limits.response_body_bytes,
                context.budget.limits.header_bytes,
                ProcessBudget.callback,
                context.budget,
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

        /// Connection-local retained-byte and reset/rejection counters. These
        /// return to zero once every stream on the connection has closed.
        pub fn sessionStats(self: *const Self) CSessionStats {
            var stats: CSessionStats = undefined;
            zoda_http2_session_get_stats(self.inner, &stats);
            return stats;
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
            const response_headers = self.context.limits.request.header_bytes * self.context.limits.max_concurrent_streams;
            const body_and_headers = std.math.add(usize, self.context.limits.max_response_bytes, response_headers) catch return error.Http2OutputLimitExceeded;
            const output_limit = std.math.add(usize, body_and_headers, 1024 * 1024) catch return error.Http2OutputLimitExceeded;
            while (true) {
                var data: ?[*]const u8 = null;
                const len = zoda_http2_session_next_output(self.inner, &data);
                if (len < 0) return error.Http2SendError;
                if (len == 0) break;
                const n: usize = @intCast(len);
                if (output.items.len > output_limit or n > output_limit - output.items.len)
                    return error.Http2OutputLimitExceeded;
                try output.appendSlice(self.allocator, data.?[0..n]);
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
            try self.serveTlsContext(socket_fd, tls_context, .{}, null);
        }

        fn serveTlsContext(self: *Self, socket_fd: c_int, tls_context: *TlsContext, config: ServerConfig, shutdown_flag: ?*c_int) !void {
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
                self.context.limits.max_response_bytes,
                self.context.budget.limits.active_streams,
                self.context.budget.limits.request_body_bytes,
                self.context.budget.limits.response_body_bytes,
                self.context.budget.limits.header_bytes,
                ProcessBudget.callback,
                self.context.budget,
                self.context.limits.rapid_reset_burst,
                self.context.limits.rapid_reset_rate,
                timeoutNs(config.handshake_timeout),
                timeoutNs(config.initial_connection_timeout),
                timeoutNs(config.frame_read_timeout),
                timeoutNs(config.response_write_timeout),
                timeoutNs(config.idle_timeout),
                shutdown_flag,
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
            _ = context.scratch.reset(.free_all);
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

            var response_header_bytes: usize = 0;
            var oversized_response = response.body.len > context.limits.max_response_bytes or
                response.header_count > context.limits.request.max_headers;
            for (response.headers[0..response.header_count]) |header| {
                const field_bytes = std.math.add(usize, header.name.len, header.value.len) catch {
                    oversized_response = true;
                    break;
                };
                response_header_bytes = std.math.add(usize, response_header_bytes, field_bytes) catch {
                    oversized_response = true;
                    break;
                };
                if (response_header_bytes > context.limits.request.header_bytes) {
                    oversized_response = true;
                    break;
                }
            }
            if (oversized_response) {
                setPlain(allocator, out, 503, "response exceeds HTTP/2 resource limits") catch return -1;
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

    var response_bounded = try Bridge.init(std.testing.allocator, &app, .{ .max_response_bytes = 4 });
    defer response_bounded.deinit();
    try std.testing.expectEqual(@as(c_int, 0), Bridge.dispatch(
        response_bounded.context,
        "POST",
        4,
        "/echo",
        5,
        null,
        0,
        "payload",
        7,
        &response,
    ));
    try std.testing.expectEqual(@as(u16, 503), response.status);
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

test "process HTTP/2 budgets reject overage and recover accounting" {
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{
        .active_connections = 1,
        .active_streams = 2,
        .request_body_bytes = 5,
        .response_body_bytes = 7,
        .header_bytes = 9,
    }, &stats);
    const reserve = ProcessBudget.callback;
    try std.testing.expectEqual(@as(c_int, 1), reserve(&budget, 0, 1, 1));
    try std.testing.expectEqual(@as(c_int, 1), reserve(&budget, 0, 1, 1));
    try std.testing.expectEqual(@as(c_int, 0), reserve(&budget, 0, 1, 1));
    _ = reserve(&budget, 6, 1, 1);
    _ = reserve(&budget, 6, 1, 1);
    try std.testing.expectEqual(@as(c_int, 1), reserve(&budget, 1, 5, 1));
    try std.testing.expectEqual(@as(c_int, 0), reserve(&budget, 1, 1, 1));
    try std.testing.expectEqual(@as(c_int, 1), reserve(&budget, 2, 7, 1));
    try std.testing.expectEqual(@as(c_int, 1), reserve(&budget, 3, 9, 1));
    _ = reserve(&budget, 0, 2, 0);
    _ = reserve(&budget, 1, 5, 0);
    _ = reserve(&budget, 2, 7, 0);
    _ = reserve(&budget, 3, 9, 0);
    try std.testing.expectEqual(@as(usize, 0), stats.active_streams.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.request_body_bytes.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.response_body_bytes.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.header_bytes.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), stats.limit_rejections.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), stats.snapshot().limit_rejections);
}

test "HTTP/2 rejects zero process budget limits" {
    try std.testing.expect(!validProcessLimits(.{ .active_connections = 0 }));
    try std.testing.expect(!validProcessLimits(.{ .active_streams = 0 }));
    try std.testing.expect(!validProcessLimits(.{ .response_body_bytes = 0 }));
    try std.testing.expect(validProcessLimits(.{}));
}

test "HTTP/2 rejects zero and inconsistent per-connection limits" {
    try std.testing.expect(!validLimits(.{ .max_concurrent_streams = 0 }));
    try std.testing.expect(!validLimits(.{ .request = .{ .max_body_bytes = 0 } }));
    try std.testing.expect(!validLimits(.{ .request = .{ .header_bytes = 0 } }));
    try std.testing.expect(!validLimits(.{ .max_response_bytes = 0 }));
    try std.testing.expect(!validLimits(.{ .rapid_reset_burst = 0 }));
    try std.testing.expect(!validLimits(.{ .rapid_reset_rate = 0 }));
    try std.testing.expect(!validLimits(.{
        .request = .{ .max_body_bytes = 10 },
        .max_connection_body_bytes = 5,
    }));
    try std.testing.expect(validLimits(.default));
}

fn h2Frame(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ftype: u8, flags: u8, stream_id: u32, payload: []const u8) !void {
    try out.append(allocator, @intCast(payload.len >> 16));
    try out.append(allocator, @intCast((payload.len >> 8) & 0xff));
    try out.append(allocator, @intCast(payload.len & 0xff));
    try out.append(allocator, ftype);
    try out.append(allocator, flags);
    try out.append(allocator, @intCast((stream_id >> 24) & 0x7f));
    try out.append(allocator, @intCast((stream_id >> 16) & 0xff));
    try out.append(allocator, @intCast((stream_id >> 8) & 0xff));
    try out.append(allocator, @intCast(stream_id & 0xff));
    try out.appendSlice(allocator, payload);
}

fn hpackField(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
    try out.append(allocator, 0x00);
    try out.append(allocator, @intCast(name.len));
    try out.appendSlice(allocator, name);
    try out.append(allocator, @intCast(value.len));
    try out.appendSlice(allocator, value);
}

fn h2GetHeaders(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try h2RequestHeaders(out, allocator, "GET");
}

fn h2RequestHeaders(out: *std.ArrayList(u8), allocator: std.mem.Allocator, method: []const u8) !void {
    try hpackField(out, allocator, ":method", method);
    try hpackField(out, allocator, ":scheme", "https");
    try hpackField(out, allocator, ":path", "/");
    try hpackField(out, allocator, ":authority", "localhost");
}

fn h2Rst(out: *std.ArrayList(u8), allocator: std.mem.Allocator, stream_id: u32, error_code: u32) !void {
    var payload: [4]u8 = .{
        @intCast(error_code >> 24),         @intCast((error_code >> 16) & 0xff),
        @intCast((error_code >> 8) & 0xff), @intCast(error_code & 0xff),
    };
    try h2Frame(out, allocator, 0x03, 0x00, stream_id, &payload);
}

fn expectH2Baseline(stats: *const ProcessStats) !void {
    try std.testing.expectEqual(@as(usize, 0), stats.active_connections.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.active_streams.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.request_body_bytes.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.response_body_bytes.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), stats.header_bytes.load(.acquire));
}

fn h2HasFrame(bytes: []const u8, ftype: u8, stream_id: u32) bool {
    var offset: usize = 0;
    while (offset + 9 <= bytes.len) {
        const len = (@as(usize, bytes[offset]) << 16) | (@as(usize, bytes[offset + 1]) << 8) | bytes[offset + 2];
        const sid = (@as(u32, bytes[offset + 5] & 0x7f) << 24) | (@as(u32, bytes[offset + 6]) << 16) |
            (@as(u32, bytes[offset + 7]) << 8) | bytes[offset + 8];
        if (bytes[offset + 3] == ftype and sid == stream_id) return true;
        offset += 9 + len;
    }
    return false;
}

test "HTTP/2 process stream-budget refusal resets only the refused stream" {
    const allocator = std.testing.allocator;
    const TestApp = struct {
        fn dispatch(_: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            _ = req;
            var response = zoda.response.Response.init(std.testing.allocator);
            try response.text(200, "ok");
            return response;
        }
    };
    const app = TestApp{};
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{
        .active_connections = 4,
        .active_streams = 1,
        .request_body_bytes = 1024,
        .response_body_bytes = 1024,
        .header_bytes = 4096,
    }, &stats);
    var adapter = try Adapter(TestApp).initWithBudget(allocator, &app, .default, &budget);
    defer adapter.deinit();

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try wire.appendSlice(allocator, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    try h2Frame(&wire, allocator, 0x04, 0x00, 0, &.{});
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    const first = try adapter.receive(wire.items);
    allocator.free(first);
    try std.testing.expectEqual(@as(usize, 1), stats.active_streams.load(.acquire));

    var refused_wire: std.ArrayList(u8) = .empty;
    defer refused_wire.deinit(allocator);
    try h2Frame(&refused_wire, allocator, 0x01, 0x05, 3, headers.items);
    const refused = try adapter.receive(refused_wire.items);
    defer allocator.free(refused);
    try std.testing.expect(h2HasFrame(refused, 0x03, 3));
    try std.testing.expectEqual(@as(usize, 1), stats.active_streams.load(.acquire));
    try std.testing.expect(stats.limit_rejections.load(.acquire) >= 1);

    var finish: std.ArrayList(u8) = .empty;
    defer finish.deinit(allocator);
    try h2Frame(&finish, allocator, 0x00, 0x01, 1, &.{});
    const done = try adapter.receive(finish.items);
    defer allocator.free(done);
    try std.testing.expectEqual(@as(usize, 0), stats.active_streams.load(.acquire));
}

const EchoApp = struct {
    calls: *usize,
    fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
        self.calls.* += 1;
        var response = zoda.response.Response.init(std.testing.allocator);
        try response.text(200, req.body);
        return response;
    }
};

fn h2PrefaceAndSettings(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try out.appendSlice(allocator, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    try h2Frame(out, allocator, 0x04, 0x00, 0, &.{});
}

test "HTTP/2 rapid reset bursts trigger GOAWAY and recover accounting" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .{ .rapid_reset_burst = 3, .rapid_reset_rate = 1 }, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    var stream_id: u32 = 1;
    for (0..8) |_| {
        try h2Frame(&wire, allocator, 0x01, 0x04, stream_id, headers.items);
        try h2Rst(&wire, allocator, stream_id, 0x8);
        stream_id += 2;
    }
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expect(h2HasFrame(output, 0x07, 0));
    try std.testing.expect(stats.resets.load(.acquire) >= 3);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 oversized request headers are rejected and recover accounting" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .{ .request = .{ .header_bytes = 20 } }, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x05, 1, headers.items);
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(stats.limit_rejections.load(.acquire) >= 1);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 oversized request body is rejected and recovers accounting" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .{ .request = .{ .max_body_bytes = 8 } }, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2RequestHeaders(&headers, allocator, "POST");
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    try h2Frame(&wire, allocator, 0x00, 0x01, 1, "0123456789abcdef");
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(stats.limit_rejections.load(.acquire) >= 1);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 aggregate request-body budget rejects only excess streams and recovers" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .{
        .request = .{ .max_body_bytes = 8 },
        .max_connection_body_bytes = 10,
    }, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2RequestHeaders(&headers, allocator, "POST");
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    try h2Frame(&wire, allocator, 0x00, 0x01, 1, "01234567");
    try h2Frame(&wire, allocator, 0x01, 0x04, 3, headers.items);
    try h2Frame(&wire, allocator, 0x00, 0x01, 3, "01234567");
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(stats.limit_rejections.load(.acquire) >= 1);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 CONTINUATION flood is bounded and recovers accounting" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .default, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x00, 1, headers.items);
    for (0..9) |_| try h2Frame(&wire, allocator, 0x09, 0x00, 1, &.{0x00});
    try std.testing.expectError(error.Http2ProtocolError, adapter.receive(wire.items));
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 process response budget yields bounded rejection and recovers" {
    const allocator = std.testing.allocator;
    const FixedApp = struct {
        calls: *usize,
        fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            _ = req;
            self.calls.* += 1;
            var response = zoda.response.Response.init(std.testing.allocator);
            try response.text(200, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
            return response;
        }
    };
    var calls: usize = 0;
    const app = FixedApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{ .response_body_bytes = 50 }, &stats);
    var adapter = try Adapter(FixedApp).initWithBudget(allocator, &app, .default, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x05, 1, headers.items);
    try h2Frame(&wire, allocator, 0x01, 0x05, 3, headers.items);
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expect(stats.limit_rejections.load(.acquire) >= 1);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 peer GOAWAY finishes admitted streams and recovers accounting" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .default, &budget);

    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x05, 1, headers.items);
    var goaway: [8]u8 = .{ 0, 0, 0, 1, 0, 0, 0, 0 };
    try h2Frame(&wire, allocator, 0x07, 0x00, 0, &goaway);
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expectEqual(@as(usize, 1), calls);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 malformed frame raises a GOAWAY connection error and recovers accounting" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var stats: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &stats);
    var adapter = try Adapter(EchoApp).initWithBudget(allocator, &app, .default, &budget);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x00, 0x00, 0, "data-on-stream-zero");
    const output = try adapter.receive(wire.items);
    defer allocator.free(output);
    try std.testing.expect(h2HasFrame(output, 0x07, 0));
    try std.testing.expectEqual(@as(usize, 0), calls);
    adapter.deinit();
    try expectH2Baseline(&stats);
}

test "HTTP/2 adapter survives induced allocation failures without leaking" {
    const allocator = std.testing.allocator;
    var calls: usize = 0;
    const app = EchoApp{ .calls = &calls };
    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2RequestHeaders(&headers, allocator, "POST");
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    try h2Frame(&wire, allocator, 0x00, 0x01, 1, "payload");

    var fail_index: usize = 0;
    while (fail_index < 40) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const fa = failing.allocator();
        var adapter = Adapter(EchoApp).init(fa, &app, .default) catch continue;
        const output = adapter.receive(wire.items) catch {
            adapter.deinit();
            continue;
        };
        fa.free(output);
        adapter.deinit();
    }
}

test "HTTP/2 forced shutdown wakes and reaps an idle connection worker" {
    const io = std.testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const client = try net.IpAddress.connect(&listener.socket.address, io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer client.close(io);
    var connection: H2Connection = .{ .stream = try listener.accept(io) };
    var registry: H2Registry = .{};
    registry.add(&connection, io);
    var stats: ServerStats = .{};
    stats.active.store(1, .release);
    var started: std.atomic.Value(bool) = .init(false);
    var group: Io.Group = .init;

    const Worker = struct {
        fn run(
            stream: *H2Connection,
            worker_registry: *H2Registry,
            worker_stats: *ServerStats,
            did_start: *std.atomic.Value(bool),
            worker_io: Io,
        ) Io.Cancelable!void {
            defer _ = worker_stats.active.fetchSub(1, .acq_rel);
            defer stream.stream.close(worker_io);
            defer worker_registry.remove(stream, worker_io);
            did_start.store(true, .release);
            var buffer: [1]u8 = undefined;
            var reader = stream.stream.reader(worker_io, &buffer);
            _ = reader.interface.readSliceShort(&buffer) catch return;
        }
    };

    try group.concurrent(io, Worker.run, .{ &connection, &registry, &stats, &started, io });
    const start_deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromSeconds(1), .clock = .awake });
    while (!started.load(.acquire)) {
        if (start_deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.WorkerDidNotStart;
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    shutdownH2(&group, &registry, &stats, io, .{ .raw = .fromMilliseconds(20), .clock = .awake });
    try std.testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try std.testing.expect(registry.first == null);
}

// --- Real-TLS deadline, cancellation, and graceful-shutdown tests (#118) ---
//
// These drive the actual `serveTls` path over loopback with a TLS h2 client and
// assert that every exit path returns the admission count, the process-wide
// retained-byte counters, and the testing allocator to baseline. They never
// claim to preempt a running application handler.

const H2TlsApp = struct {
    calls: *usize,
    response_bytes: usize = 0,

    fn dispatch(self: *const @This(), _: *zoda.router.Request) !zoda.response.Response {
        self.calls.* += 1;
        var response = zoda.response.Response.init(std.testing.allocator);
        errdefer response.deinit();
        if (self.response_bytes > 0) {
            const body = try std.testing.allocator.alloc(u8, self.response_bytes);
            defer std.testing.allocator.free(body);
            @memset(body, 'x');
            try response.text(200, body);
        } else {
            try response.text(200, "ok");
        }
        return response;
    }
};

const H2TlsRunner = struct {
    fn run(allocator: std.mem.Allocator, run_io: Io, listener: *net.Server, app: *const H2TlsApp, config: ServerConfig) !void {
        const options = @import("tls_test_options");
        return serveTls(H2TlsApp, allocator, run_io, listener, app, options.certificate_file, options.private_key_file, config);
    }
};

fn h2Ms(value: i64) Io.Clock.Duration {
    return .{ .raw = .fromMilliseconds(value), .clock = .awake };
}

fn h2TlsBaseConfig(stats: *ServerStats, budget: *ProcessBudget) ServerConfig {
    return .{
        .max_connections = 4,
        .stats = stats,
        .process_budget = budget,
        .handshake_timeout = h2Ms(80),
        .initial_connection_timeout = h2Ms(80),
        .frame_read_timeout = h2Ms(80),
        .response_write_timeout = h2Ms(80),
        .idle_timeout = h2Ms(80),
        .shutdown_grace_period = h2Ms(200),
    };
}

fn h2AwaitActive(io: Io, stats: *const ServerStats, want: usize, timeout_ms: i64) !void {
    const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(h2Ms(timeout_ms));
    while (stats.active.load(.acquire) != want) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.ConnectionStateTimeout;
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

fn h2AwaitStreams(io: Io, process: *const ProcessStats, want: usize, timeout_ms: i64) !void {
    const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(h2Ms(timeout_ms));
    while (process.active_streams.load(.acquire) != want) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.StreamStateTimeout;
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

fn h2Connect(io: Io, listener: *net.Server) !net.Stream {
    return net.IpAddress.connect(&listener.socket.address, io, .{ .mode = .stream, .protocol = .tcp });
}

fn h2ClientTimeout(fd: c_int, ms: u64) !void {
    const tv = std.posix.timeval{
        .sec = @intCast(ms / 1000),
        .usec = @intCast((ms % 1000) * 1000),
    };
    const bytes = std.mem.asBytes(&tv);
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes);
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes);
}

fn h2ClientWriteAll(client: *anyopaque, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = zoda_http2_test_client_write(client, bytes[offset..].ptr, bytes.len - offset);
        if (n <= 0) return error.ClientWriteFailed;
        offset += @intCast(n);
    }
}

fn h2DrainClient(client: *anyopaque, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) void {
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = zoda_http2_test_client_read(client, &buffer, buffer.len);
        if (n <= 0) break;
        out.appendSlice(allocator, buffer[0..@intCast(n)]) catch break;
    }
}

fn h2GetWire(allocator: std.mem.Allocator) ![]u8 {
    var wire: std.ArrayList(u8) = .empty;
    errdefer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x05, 1, headers.items);
    return wire.toOwnedSlice(allocator);
}

fn h2ExpectBaseline(stats: *const ServerStats, process: *const ProcessStats) !void {
    try std.testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try expectH2Baseline(process);
}

test "HTTP/2 TLS slow handshake is reclaimed and returns to baseline" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.handshake_timeout = h2Ms(50);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const client = try h2Connect(io, &listener);
    defer client.close(io);
    try h2AwaitActive(io, &stats, 1, 2000);
    try h2AwaitActive(io, &stats, 0, 2000);
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 0), calls);
    _ = future.cancel(io) catch {};
    try h2ExpectBaseline(&stats, &process);
}

test "HTTP/2 TLS partial preface times out and returns to baseline" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.initial_connection_timeout = h2Ms(50);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    try h2ClientTimeout(stream.socket.handle, 500);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    try std.testing.expect(zoda_http2_test_client_selected_h2(client) == 1);
    try h2ClientWriteAll(client, "P");
    try h2AwaitActive(io, &stats, 0, 2000);
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 0), calls);
    _ = future.cancel(io) catch {};
    try h2ExpectBaseline(&stats, &process);
}

test "HTTP/2 TLS trickled frame header cannot refresh its budget" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.frame_read_timeout = h2Ms(40);
    config.idle_timeout = h2Ms(400);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    try h2ClientTimeout(stream.socket.handle, 500);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try wire.appendSlice(allocator, &.{ 0x00, 0x00 });
    try h2ClientWriteAll(client, wire.items);
    try h2AwaitActive(io, &stats, 0, 2000);
    try h2ExpectBaseline(&stats, &process);
    _ = future.cancel(io) catch {};
    try h2ExpectBaseline(&stats, &process);
}

test "HTTP/2 TLS idle peer is closed on the idle budget" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.idle_timeout = h2Ms(50);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    try h2ClientTimeout(stream.socket.handle, 500);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    try h2ClientWriteAll(client, wire.items);
    try h2AwaitActive(io, &stats, 0, 2000);
    try h2ExpectBaseline(&stats, &process);
    _ = future.cancel(io) catch {};
    try h2ExpectBaseline(&stats, &process);
}

test "HTTP/2 TLS blocked reader is reclaimed without flushing the full body" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls, .response_bytes = 1024 * 1024 };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.response_write_timeout = h2Ms(60);
    config.idle_timeout = h2Ms(60);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    const rcvbuf: c_int = 4096;
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&rcvbuf));
    try h2ClientTimeout(stream.socket.handle, 500);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    const wire = try h2GetWire(allocator);
    defer allocator.free(wire);
    try h2ClientWriteAll(client, wire);
    // Stop reading: the echoed 1 MiB response must not be fully flushed.
    try h2AwaitActive(io, &stats, 0, 2000);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(allocator);
    h2DrainClient(client, allocator, &received);
    try std.testing.expect(received.items.len < 1024 * 1024);
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 1), calls);
    _ = future.cancel(io) catch {};
    try h2ExpectBaseline(&stats, &process);
}

test "HTTP/2 TLS peer reset with an open stream recovers accounting" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    const config = h2TlsBaseConfig(&stats, &budget);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    try h2ClientTimeout(stream.socket.handle, 500);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse {
        stream.close(io);
        return error.TestTlsHandshakeFailed;
    };
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    try h2ClientWriteAll(client, wire.items);
    try h2AwaitActive(io, &stats, 1, 2000);
    // Force a TCP RST while stream 1 is still open (no END_STREAM sent).
    const linger = std.posix.linger{ .onoff = 1, .linger = 0 };
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&linger));
    zoda_http2_test_client_destroy(client);
    stream.close(io);
    try h2AwaitActive(io, &stats, 0, 2000);
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 0), calls);
    _ = future.cancel(io) catch {};
    try h2ExpectBaseline(&stats, &process);
}

test "HTTP/2 graceful shutdown sends GOAWAY and drains an idle connection early" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.shutdown_grace_period = h2Ms(1000);
    config.idle_timeout = h2Ms(5000);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    try h2ClientTimeout(stream.socket.handle, 250);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    const wire = try h2GetWire(allocator);
    defer allocator.free(wire);
    try h2ClientWriteAll(client, wire);
    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(allocator);
    h2DrainClient(client, allocator, &response);
    try std.testing.expect(h2HasFrame(response.items, 0x01, 1));
    try h2AwaitActive(io, &stats, 1, 2000);

    const started = Io.Clock.Timestamp.now(io, .awake);
    _ = future.cancel(io) catch {};
    const elapsed = started.untilNow(io).raw.nanoseconds;
    var farewell: std.ArrayList(u8) = .empty;
    defer farewell.deinit(allocator);
    h2DrainClient(client, allocator, &farewell);
    try std.testing.expect(h2HasFrame(farewell.items, 0x07, 0));
    // An idle connection drains well before the full grace interval.
    try std.testing.expect(elapsed < 500 * std.time.ns_per_ms);
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "HTTP/2 graceful shutdown drains an in-flight accepted stream" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.shutdown_grace_period = h2Ms(1000);
    config.idle_timeout = h2Ms(5000);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    try h2ClientTimeout(stream.socket.handle, 400);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    try h2ClientWriteAll(client, wire.items);
    try h2AwaitActive(io, &stats, 1, 2000);
    try h2AwaitStreams(io, &process, 1, 2000);

    const started = Io.Clock.Timestamp.now(io, .awake);
    const CancelCtx = struct {
        future: *@TypeOf(future),
        cancel_io: Io,
        fn run(self: *@This()) void {
            _ = self.future.cancel(self.cancel_io) catch {};
        }
    };
    var cancel_ctx = CancelCtx{ .future = &future, .cancel_io = io };
    var cancel_task = try io.concurrent(CancelCtx.run, .{&cancel_ctx});
    try Io.sleep(io, .fromMilliseconds(20), .awake);
    var finish: std.ArrayList(u8) = .empty;
    defer finish.deinit(allocator);
    try h2Frame(&finish, allocator, 0x00, 0x01, 1, &.{});
    try h2ClientWriteAll(client, finish.items);
    _ = cancel_task.await(io);
    const elapsed = started.untilNow(io).raw.nanoseconds;
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(elapsed < 700 * std.time.ns_per_ms);
}

test "HTTP/2 forced shutdown reclaims a stalled connection after grace" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var calls: usize = 0;
    const app = H2TlsApp{ .calls = &calls };
    var stats: ServerStats = .{};
    var process: ProcessStats = .{};
    var budget = ProcessBudget.init(.{}, &process);
    var config = h2TlsBaseConfig(&stats, &budget);
    config.shutdown_grace_period = h2Ms(80);
    config.idle_timeout = h2Ms(5000);
    var future = try io.concurrent(H2TlsRunner.run, .{ allocator, io, &listener, &app, config });

    const stream = try h2Connect(io, &listener);
    defer stream.close(io);
    try h2ClientTimeout(stream.socket.handle, 400);
    const client = zoda_http2_test_client_connect(stream.socket.handle) orelse return error.TestTlsHandshakeFailed;
    defer zoda_http2_test_client_destroy(client);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try h2PrefaceAndSettings(&wire, allocator);
    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(allocator);
    try h2GetHeaders(&headers, allocator);
    try h2Frame(&wire, allocator, 0x01, 0x04, 1, headers.items);
    try h2ClientWriteAll(client, wire.items);
    try h2AwaitActive(io, &stats, 1, 2000);
    try h2AwaitStreams(io, &process, 1, 2000);

    const started = Io.Clock.Timestamp.now(io, .awake);
    _ = future.cancel(io) catch {};
    const elapsed = started.untilNow(io).raw.nanoseconds;
    // The stream never completes, so shutdown must wait out grace then force.
    try std.testing.expect(elapsed >= 60 * std.time.ns_per_ms);
    try h2ExpectBaseline(&stats, &process);
    try std.testing.expectEqual(@as(usize, 0), calls);
}
