//! Loopback prior-knowledge HTTP/2 (h2c) TCP socket driver for Dunga.
//!
//! Keeps cleartext HTTP/2 testing strictly separate from Zoda's HTTP/1.x
//! listener (`src/server.zig`) and from the protocol-agnostic request/response
//! bridge (`src/dunga_http.zig`). HTTP/1.1 Upgrade is intentionally excluded:
//! connections must begin with the RFC 9113 HTTP/2 client connection preface.
//!
//! Scope (Milestone 3):
//! - Exclusive `dunga.http2.Engine` ownership per connection task.
//! - Retains every unconsumed input suffix across partial reads and engine
//!   backpressure, waiting in `poll` only for the relevant readiness/deadline.
//! - Enforces admission limits, handler stats, header/idle/write deadlines, and
//!   graceful GOAWAY + drain shutdown from `zoda.server.Config`.
//! - Small buffered responses and requests ending in HEADERS only. On output or
//!   dispatch error, aborts the affected stream or closes the connection
//!   without replaying application work.
const std = @import("std");
const builtin = @import("builtin");
const zoda = @import("zoda");
const dunga = @import("dunga");
const bridge = @import("dunga_http.zig");

const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const server = zoda.server;
const Engine = dunga.http2.Engine;

/// Optional atomic counters for observing HTTP/2 timeouts, resets, protocol
/// errors, and queue pressure on a canary or production listener.
/// Strictly numeric counters only — never logs headers, paths, or bodies.
pub const H2Stats = struct {
    timeouts_header: std.atomic.Value(usize) = .init(0),
    timeouts_body: std.atomic.Value(usize) = .init(0),
    timeouts_write: std.atomic.Value(usize) = .init(0),
    timeouts_idle: std.atomic.Value(usize) = .init(0),
    stream_resets_received: std.atomic.Value(usize) = .init(0),
    stream_resets_sent: std.atomic.Value(usize) = .init(0),
    protocol_errors: std.atomic.Value(usize) = .init(0),
    output_queue_backpressure: std.atomic.Value(usize) = .init(0),
    output_queue_bytes_peak: std.atomic.Value(usize) = .init(0),
    pending_responses_peak: std.atomic.Value(usize) = .init(0),
    memory_limit_rejections: std.atomic.Value(usize) = .init(0),
};

/// Tuning knobs for the socket driver. Defaults match normal buffered I/O;
/// tests override chunk and queue sizes to exercise partial reads/writes and
/// output backpressure deterministically over loopback TCP.
pub const DriverOptions = struct {
    max_read_chunk: usize = 8192,
    max_write_chunk: usize = 8192,
    max_output_queue_bytes: usize = 64 * 1024,
    max_concurrent_streams: u32 = 100,
    /// Optional explicit bound on Dunga's retained stream history per connection.
    /// When null, auto-sizes from `config.max_requests_per_connection + max_concurrent_streams`
    /// (clamped to `[4096, 1_048_576]`) so high request-per-connection limits are not
    /// prematurely truncated to 3,996 streams.
    max_stream_history: ?u32 = null,
    max_concurrent_handlers: usize = 8,
    max_pending_responses: usize = 100,
    max_connection_memory_bytes: usize = 4 * 1024 * 1024,
    response_stream_chunk_bytes: usize = 16 * 1024,
    /// Optional caller-owned HTTP/2 observability counters (timeouts, resets,
    /// protocol errors, and queue pressure). Null disables recording.
    h2_stats: ?*H2Stats = null,
};

/// Disables Nagle's algorithm on accepted TCP sockets so multi-frame HTTP/2
/// responses (HEADERS followed by DATA) do not incur a 40ms delayed-ACK stall.
pub fn setTcpNoDelay(fd: posix.fd_t) void {
    const one: i32 = 1;
    posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
}

/// Accepts prior-knowledge HTTP/2 (h2c) connections on a loopback listener
/// until the listener is closed or this task is canceled.
///
/// Rejects non-loopback listeners with `error.LoopbackRequired` to keep
/// cleartext HTTP/2 testing off public interfaces.
pub fn serve(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    io: Io,
    listener: *net.Server,
    app: *const AppType,
    config: server.Config,
) !void {
    return serveWithOptions(AppType, allocator, io, listener, app, config, .{});
}

/// Same as `serve`, with explicit `DriverOptions`.
pub fn serveWithOptions(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    io: Io,
    listener: *net.Server,
    app: *const AppType,
    config: server.Config,
    options: DriverOptions,
) !void {
    if (!isLoopback(listener.socket.address)) return error.LoopbackRequired;
    if (options.max_read_chunk == 0 or options.max_write_chunk == 0) return error.InvalidArgument;

    var local_stats: server.Stats = .{};
    const stats = config.stats orelse &local_stats;
    const active = &stats.active;
    var connections: Io.Group = .init;
    var registry: ConnectionRegistry = .{};
    var wake = try WakePipe.init();
    defer wake.deinit();

    errdefer {
        registry.beginDrain(io);
        wake.signal();
        registry.shutdownAll(io);
        connections.cancel(io);
    }

    const Context = struct {
        allocator: std.mem.Allocator,
        io: Io,
        connection: *Connection,
        registry: *ConnectionRegistry,
        wake_fd: posix.fd_t,
        app: *const AppType,
        config: server.Config,
        options: DriverOptions,
        active: *std.atomic.Value(usize),
        stats: *server.Stats,

        fn run(context: *@This()) Io.Cancelable!void {
            // Released last: a zero admission count implies every
            // per-connection allocation and descriptor is already freed.
            const admission = context.active;
            defer _ = admission.fetchSub(1, .acq_rel);
            defer context.allocator.destroy(context);
            defer context.allocator.destroy(context.connection);
            defer context.connection.close(context.io);
            defer context.registry.remove(context.connection, context.io);

            serveConnection(
                AppType,
                context.allocator,
                context.io,
                context.connection,
                context.wake_fd,
                context.app,
                context.config,
                context.options,
                context.stats,
            ) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
    };

    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.SocketNotListening => break,
            error.Canceled => {
                shutdown(&connections, &registry, &wake, active, io, config.shutdown_grace_period);
                return error.Canceled;
            },
            else => {
                registry.beginDrain(io);
                wake.signal();
                registry.shutdownAll(io);
                connections.cancel(io);
                return err;
            },
        };
        if (!reserve(stats, config.max_connections)) {
            _ = stats.rejected.fetchAdd(1, .monotonic);
            stream.close(io);
            continue;
        }
        setTcpNoDelay(stream.socket.handle);

        const connection = allocator.create(Connection) catch |err| {
            _ = active.fetchSub(1, .acq_rel);
            stream.close(io);
            return err;
        };
        connection.* = .{ .stream = stream };
        registry.add(connection, io);

        const context = allocator.create(Context) catch |err| {
            registry.remove(connection, io);
            connection.close(io);
            allocator.destroy(connection);
            _ = active.fetchSub(1, .acq_rel);
            return err;
        };
        context.* = .{
            .allocator = allocator,
            .io = io,
            .connection = connection,
            .registry = &registry,
            .wake_fd = wake.read_fd,
            .app = app,
            .config = config,
            .options = options,
            .active = active,
            .stats = stats,
        };
        connections.concurrent(io, Context.run, .{context}) catch |err| {
            allocator.destroy(context);
            registry.remove(connection, io);
            connection.close(io);
            allocator.destroy(connection);
            _ = active.fetchSub(1, .acq_rel);
            return err;
        };
    }

    shutdown(&connections, &registry, &wake, active, io, config.shutdown_grace_period);
}

fn isLoopback(address: net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

const WakePipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    signaled: std.atomic.Value(bool) = .init(false),

    fn init() !WakePipe {
        if (comptime builtin.os.tag == .linux) {
            var fds: [2]posix.fd_t = undefined;
            const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true });
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return .{ .read_fd = fds[0], .write_fd = fds[1] },
                else => return error.Unexpected,
            }
        }
        return error.Unsupported;
    }

    /// Broadcasts shutdown by closing the write end so every polling
    /// connection wakes immediately with POLLHUP.
    fn signal(self: *WakePipe) void {
        if (!self.signaled.swap(true, .acq_rel)) {
            _ = std.os.linux.close(self.write_fd);
        }
    }

    fn deinit(self: *WakePipe) void {
        self.signal();
        _ = std.os.linux.close(self.read_fd);
    }
};

const Connection = struct {
    stream: net.Stream,
    closed: std.atomic.Value(bool) = .init(false),
    draining: std.atomic.Value(bool) = .init(false),
    next: ?*Connection = null,

    fn close(self: *Connection, io: Io) void {
        if (!self.closed.swap(true, .acq_rel)) self.stream.close(io);
    }
};

const ConnectionRegistry = struct {
    mutex: Io.Mutex = .init,
    head: ?*Connection = null,

    fn add(self: *ConnectionRegistry, connection: *Connection, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        connection.next = self.head;
        self.head = connection;
    }

    fn remove(self: *ConnectionRegistry, connection: *Connection, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var cursor = &self.head;
        while (cursor.*) |current| {
            if (current == connection) {
                cursor.* = current.next;
                return;
            }
            cursor = &current.next;
        }
    }

    fn beginDrain(self: *ConnectionRegistry, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var cursor = self.head;
        while (cursor) |connection| : (cursor = connection.next) {
            connection.draining.store(true, .release);
        }
    }

    fn shutdownAll(self: *ConnectionRegistry, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var cursor = self.head;
        while (cursor) |connection| : (cursor = connection.next) {
            connection.stream.shutdown(io, .both) catch {};
        }
    }
};

fn shutdown(
    connections: *Io.Group,
    registry: *ConnectionRegistry,
    wake: *WakePipe,
    active: *std.atomic.Value(usize),
    io: Io,
    grace_period: Io.Clock.Duration,
) void {
    registry.beginDrain(io);
    wake.signal();

    if (active.load(.acquire) != 0) {
        const old_protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old_protection);

        const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(grace_period);
        while (active.load(.acquire) != 0) {
            const remaining = deadline.durationFromNow(io).raw.nanoseconds;
            if (remaining <= 0) break;
            const step_ns = @min(remaining, @as(i96, 5 * std.time.ns_per_ms));
            Io.sleep(io, .fromNanoseconds(step_ns), .awake) catch break;
        }
        if (active.load(.acquire) != 0) {
            registry.shutdownAll(io);
        }
    }
    connections.cancel(io);
}

fn reserve(stats: *server.Stats, limit: usize) bool {
    var current = stats.active.load(.acquire);
    while (current < limit) {
        if (stats.active.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
            current = observed;
        } else {
            _ = stats.admitted.fetchAdd(1, .monotonic);
            _ = stats.peak.fetchMax(current + 1, .monotonic);
            return true;
        }
    }
    return false;
}

const SignalPipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,

    fn init() !SignalPipe {
        if (comptime builtin.os.tag == .linux) {
            var fds: [2]posix.fd_t = undefined;
            const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true });
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return .{ .read_fd = fds[0], .write_fd = fds[1] },
                else => return error.Unexpected,
            }
        }
        return error.Unsupported;
    }

    fn notify(self: *const SignalPipe) void {
        const b = [1]u8{1};
        _ = std.os.linux.write(self.write_fd, &b, 1);
    }

    fn drain(self: *const SignalPipe) void {
        var buf: [64]u8 = undefined;
        while (true) {
            const rc = std.os.linux.read(self.read_fd, &buf, buf.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => if (rc == 0) break,
                .INTR => continue,
                else => break,
            }
        }
    }

    fn deinit(self: *SignalPipe) void {
        _ = std.os.linux.close(self.read_fd);
        _ = std.os.linux.close(self.write_fd);
    }
};

const CompletedDispatch = struct {
    stream_id: dunga.engine.StreamId,
    outcome: bridge.DispatchOutcome,
};

const CompletionQueue = struct {
    mutex: Io.Mutex = .init,
    items: std.ArrayList(CompletedDispatch) = .empty,
    pipe: SignalPipe,

    fn init() !CompletionQueue {
        return .{ .pipe = try SignalPipe.init() };
    }

    fn push(self: *CompletionQueue, io: Io, allocator: std.mem.Allocator, item: CompletedDispatch) void {
        self.mutex.lockUncancelable(io);
        self.items.append(allocator, item) catch {
            // If we cannot enqueue due to OOM, release owned response immediately
            // and push a failed sentinel if possible (or drop; caller sees in_flight).
            var dropped = item;
            switch (dropped.outcome) {
                .response => |*r| r.deinit(),
                .failed => {},
            }
        };
        self.mutex.unlock(io);
        self.pipe.notify();
    }

    fn drainInto(self: *CompletionQueue, io: Io, dst: *std.ArrayList(CompletedDispatch), allocator: std.mem.Allocator) void {
        self.pipe.drain();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == 0) return;
        for (self.items.items) |item| {
            dst.append(allocator, item) catch {
                var dropped = item;
                switch (dropped.outcome) {
                    .response => |*r| r.deinit(),
                    .failed => {},
                }
            };
        }
        self.items.clearRetainingCapacity();
    }

    fn deinit(self: *CompletionQueue, allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| {
            switch (item.outcome) {
                .response => |*r| r.deinit(),
                .failed => {},
            }
        }
        self.items.deinit(allocator);
        self.pipe.deinit();
    }
};

fn recordHandlerStats(
    io: Io,
    stats: *server.Stats,
    budget: ?Io.Clock.Duration,
    started: Io.Clock.Timestamp,
) void {
    const elapsed = started.untilNow(io).raw.nanoseconds;
    const ns: u64 = if (elapsed < 0) 0 else @intCast(@min(elapsed, std.math.maxInt(u64)));
    _ = stats.handler_nanoseconds_total.fetchAdd(ns, .monotonic);
    _ = stats.handler_nanoseconds_max.fetchMax(ns, .monotonic);
    if (budget) |b| {
        if (elapsed > b.raw.nanoseconds) _ = stats.handlers_over_budget.fetchAdd(1, .monotonic);
    }
    _ = stats.handlers_completed.fetchAdd(1, .monotonic);
    _ = stats.handlers_active.fetchSub(1, .acq_rel);
}

const MonotonicClock = struct {
    io: Io,
    origin_ns: i96,

    fn init(io: Io) MonotonicClock {
        return .{
            .io = io,
            .origin_ns = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds,
        };
    }

    fn now(self: *const MonotonicClock) dunga.engine.Instant {
        const elapsed = Io.Clock.Timestamp.now(self.io, .awake).raw.nanoseconds - self.origin_ns;
        if (elapsed <= 0) return 0;
        return @intCast(@min(elapsed, std.math.maxInt(u64)));
    }

    fn clock(self: *MonotonicClock) dunga.engine.Clock {
        return .{
            .ctx = @ptrCast(self),
            .now_fn = nowFn,
        };
    }

    fn nowFn(ctx: *anyopaque) dunga.engine.Instant {
        const self: *const MonotonicClock = @ptrCast(@alignCast(ctx));
        return self.now();
    }
};

fn durationToNs(d: Io.Clock.Duration) ?dunga.engine.Duration {
    if (d.raw.nanoseconds <= 0) return null;
    return @intCast(@min(d.raw.nanoseconds, std.math.maxInt(u64)));
}

pub const ReadOutcome = union(enum) {
    bytes: usize,
    eof,
    would_block,
    closed,
};

pub const WriteOutcome = union(enum) {
    written: usize,
    would_block,
    closed,
};

pub const FlushOutcome = enum {
    flushed,
    would_block,
    closed,
};

pub const RawSocketIo = struct {
    raw_fd: posix.fd_t,

    pub fn fd(self: *const RawSocketIo) posix.fd_t {
        return self.raw_fd;
    }

    pub fn tryRead(self: *RawSocketIo, buf: []u8) ReadOutcome {
        return tryReadNonBlocking(self.raw_fd, buf);
    }

    pub fn tryWrite(self: *RawSocketIo, buf: []const u8) WriteOutcome {
        return tryWriteNonBlocking(self.raw_fd, buf);
    }

    pub fn tryFlush(_: *RawSocketIo) FlushOutcome {
        return .flushed;
    }

    pub fn hasPendingWrite(_: *const RawSocketIo) bool {
        return false;
    }

    pub fn hasBufferedRead(_: *const RawSocketIo) bool {
        return false;
    }

    pub fn onPollReadable(_: *RawSocketIo) void {}
};

fn serveConnection(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    io: Io,
    connection: *Connection,
    wake_fd: posix.fd_t,
    app: *const AppType,
    config: server.Config,
    options: DriverOptions,
    stats: *server.Stats,
) !void {
    var raw_io: RawSocketIo = .{ .raw_fd = connection.stream.socket.handle };
    return serveH2Stream(
        AppType,
        RawSocketIo,
        allocator,
        io,
        &raw_io,
        &connection.draining,
        wake_fd,
        app,
        config,
        options,
        stats,
    );
}

const StreamLimits = struct {
    engine_stream_history: u32,
    effective_max_requests: usize,
};

fn resolveStreamLimits(max_requests_per_connection: usize, options: DriverOptions) StreamLimits {
    const default_stream_history_floor: u32 = 4096;
    const default_stream_history_cap: u32 = 1_048_576;
    const engine_stream_history: u32 = if (options.max_stream_history) |explicit|
        @max(explicit, 1)
    else if (max_requests_per_connection > 0) blk: {
        const needed = max_requests_per_connection +| @as(usize, options.max_concurrent_streams);
        const clamped = @min(@max(needed, @as(usize, default_stream_history_floor)), @as(usize, default_stream_history_cap));
        break :blk @intCast(clamped);
    } else default_stream_history_floor;
    const graceful_history_limit: usize = if (engine_stream_history > options.max_concurrent_streams)
        engine_stream_history - options.max_concurrent_streams
    else
        engine_stream_history;
    const effective_max_requests: usize = if (max_requests_per_connection > 0)
        @min(max_requests_per_connection, graceful_history_limit)
    else
        graceful_history_limit;
    return .{
        .engine_stream_history = engine_stream_history,
        .effective_max_requests = effective_max_requests,
    };
}

/// Drives one HTTP/2 connection over `stream_io` (either raw TCP for h2c or a
/// TLS stream adapter for negotiated `h2`). Owns the Dunga `http2.Engine`,
/// `bridge.Session`, bounded concurrent handler pool, and flow-control/deadline
/// loop until the connection closes or drains cleanly.
pub fn serveH2Stream(
    comptime AppType: type,
    comptime StreamIoType: type,
    allocator: std.mem.Allocator,
    io: Io,
    stream_io: *StreamIoType,
    draining: *const std.atomic.Value(bool),
    wake_fd: posix.fd_t,
    app: *const AppType,
    config: server.Config,
    options: DriverOptions,
    stats: *server.Stats,
) !void {
    const fd = stream_io.fd();
    var mono = MonotonicClock.init(io);
    const header_timeout_ns = durationToNs(config.header_timeout);
    const body_timeout_ns = durationToNs(config.body_read_timeout);
    const idle_timeout_ns = durationToNs(config.keep_alive_idle_timeout);
    const write_timeout_ns = durationToNs(config.write_timeout);

    const stream_limits = resolveStreamLimits(config.max_requests_per_connection, options);
    const engine_stream_history = stream_limits.engine_stream_history;
    const effective_max_requests = stream_limits.effective_max_requests;

    var engine = try Engine.init(allocator, .{
        .role = .server,
        .clock = mono.clock(),
        .limits = .{
            .max_concurrent_streams = options.max_concurrent_streams,
            .max_stream_history = engine_stream_history,
            .max_header_list_bytes = @intCast(@max(@as(usize, 1), @min(config.request_limits.header_bytes, std.math.maxInt(u32)))),
            .max_output_queue_bytes = options.max_output_queue_bytes,
            .handshake_timeout_ns = header_timeout_ns,
            // Idle timeout is enforced at connection scope in this driver only
            // when no streams or handlers are active (matching HTTP/1.x keep-alive).
            .idle_timeout_ns = null,
        },
    });
    defer engine.deinit();

    var session = bridge.Session.init(allocator, .{
        .request_limits = config.request_limits,
        .body_limit_rules = config.body_limit_rules,
        .on_body_too_large = config.on_body_too_large,
        .body_stream = config.body_stream,
        .max_concurrent_streams = options.max_concurrent_streams,
        .max_pending_responses = options.max_pending_responses,
        .max_connection_memory_bytes = options.max_connection_memory_bytes,
        .response_stream_chunk_bytes = options.response_stream_chunk_bytes,
        .stats = stats,
    });
    defer {
        if (options.h2_stats) |hs| {
            if (session.resets_sent > 0) _ = hs.stream_resets_sent.fetchAdd(session.resets_sent, .monotonic);
            if (session.memory_limit_rejections > 0) _ = hs.memory_limit_rejections.fetchAdd(session.memory_limit_rejections, .monotonic);
            if (session.pending_responses_peak > 0) _ = hs.pending_responses_peak.fetchMax(session.pending_responses_peak, .monotonic);
        }
        session.deinit();
    }

    var completions = try CompletionQueue.init();
    defer completions.deinit(allocator);

    var handlers: Io.Group = .init;
    // Wait for all in-flight worker tasks before tearing down CompletionQueue
    // or Session so worker tasks never touch freed state and late results are
    // released exactly once by `completions.deinit`.
    defer handlers.cancel(io);

    var drained_completions: std.ArrayList(CompletedDispatch) = .empty;
    defer {
        for (drained_completions.items) |*item| {
            switch (item.outcome) {
                .response => |*r| r.deinit(),
                .failed => {},
            }
        }
        drained_completions.deinit(allocator);
    }

    const DispatchJob = struct {
        allocator: std.mem.Allocator,
        io: Io,
        app: *const AppType,
        stats: *server.Stats,
        budget: ?Io.Clock.Duration,
        completions: *CompletionQueue,
        prepared: bridge.PreparedDispatch,

        fn run(job: *@This()) Io.Cancelable!void {
            defer job.allocator.destroy(job);
            const stream_id = job.prepared.stream_id;
            const started = Io.Clock.Timestamp.now(job.io, .awake);
            _ = job.stats.handlers_active.fetchAdd(1, .acq_rel);
            const outcome: bridge.DispatchOutcome = blk: {
                defer recordHandlerStats(job.io, job.stats, job.budget, started);
                defer job.prepared.deinit();
                var req = job.prepared.requestView();
                const res = job.app.dispatch(&req);
                break :blk if (res) |r| .{ .response = r } else |_| .failed;
            };
            job.completions.push(job.io, job.allocator, .{
                .stream_id = stream_id,
                .outcome = outcome,
            });
        }
    };

    var in_buf: [8192]u8 = undefined;
    var in_start: usize = 0;
    var in_end: usize = 0;

    var out_buf: [8192]u8 = undefined;
    var out_start: usize = 0;
    var out_end: usize = 0;

    var peer_eof = false;
    var goaway_sent = false;
    var closing = false;
    var in_flight_handlers: usize = 0;
    var last_peer_stream_id: dunga.engine.StreamId = 0;
    var requests_handled: usize = 0;
    var header_deadline_ns: ?dunga.engine.Instant = null;
    var write_deadline_ns: ?dunga.engine.Instant = null;
    var idle_deadline_ns: ?dunga.engine.Instant = null;

    while (true) {
        try io.checkCancel();
        var made_progress = false;

        // 0. Drain completed handler results back onto the connection owner.
        if (in_flight_handlers > 0) {
            completions.drainInto(io, &drained_completions, allocator);
            if (drained_completions.items.len > 0) {
                for (drained_completions.items) |item| {
                    in_flight_handlers -= 1;
                    session.completeDispatch(item.stream_id, item.outcome);
                }
                drained_completions.clearRetainingCapacity();
                made_progress = true;
            }
        }

        // 1. Initiate graceful GOAWAY on server shutdown.
        if (draining.load(.acquire) and !goaway_sent and !closing) {
            switch (engine.state()) {
                .initial, .ready => {
                    _ = engine.send(.{ .goaway = .{
                        .last_stream_id = last_peer_stream_id,
                        .error_code = 0,
                    } }) catch |err| switch (err) {
                        error.WouldBlock => {},
                        else => {
                            goaway_sent = true;
                            closing = true;
                        },
                    };
                    if (engine.state() == .draining) {
                        goaway_sent = true;
                        if (session.activeStreamCount() == 0 and in_flight_handlers == 0) {
                            closing = true;
                        }
                        made_progress = true;
                    }
                },
                else => {
                    goaway_sent = true;
                    closing = true;
                },
            }
        }
        if (goaway_sent and !closing and session.activeStreamCount() == 0 and in_flight_handlers == 0) {
            closing = true;
        }

        // 2. Pump pending receive credits, cancellations, and resumable responses.
        if (!closing and engine.state() != .closed and engine.state() != .canceled) {
            const pump = session.pumpOutput(&engine);
            if (pump.made_progress) made_progress = true;
            if (pump.completed_streams > 0) {
                requests_handled += pump.completed_streams;
                if (effective_max_requests > 0 and requests_handled >= effective_max_requests and !goaway_sent) {
                    _ = engine.send(.{ .goaway = .{
                        .last_stream_id = last_peer_stream_id,
                        .error_code = 0,
                    } }) catch |err| switch (err) {
                        error.WouldBlock => {},
                        else => {
                            goaway_sent = true;
                            closing = true;
                        },
                    };
                    if (engine.state() == .draining) {
                        goaway_sent = true;
                        if (session.activeStreamCount() == 0 and in_flight_handlers == 0) {
                            closing = true;
                        }
                    }
                }
            }
        }

        // 3. Pull pending engine output into out_buf and flush non-blocking.
        if (fillOutBuf(&engine, &out_buf, &out_start, &out_end, options.max_write_chunk)) {
            made_progress = true;
        }
        if (options.h2_stats) |hs| {
            const queued = out_end - out_start;
            if (queued > 0) _ = hs.output_queue_bytes_peak.fetchMax(queued, .monotonic);
        }

        var write_blocked = false;
        const has_output_to_send = out_start < out_end or engine.hasPendingOutput() or session.hasPendingOutputWork() or stream_io.hasPendingWrite();
        if (has_output_to_send and write_deadline_ns == null) {
            if (write_timeout_ns) |dur| {
                write_deadline_ns = dunga.engine.addDuration(mono.now(), dur);
            }
        }
        if (out_start < out_end) {
            const to_write = @min(options.max_write_chunk, out_end - out_start);
            switch (stream_io.tryWrite(out_buf[out_start..][0..to_write])) {
                .written => |n| {
                    out_start += n;
                    if (out_start == out_end) {
                        out_start = 0;
                        out_end = 0;
                    }
                    made_progress = true;
                    _ = fillOutBuf(&engine, &out_buf, &out_start, &out_end, options.max_write_chunk);
                    if (out_start == out_end and !engine.hasPendingOutput() and !session.hasPendingOutputWork() and !stream_io.hasPendingWrite()) {
                        write_deadline_ns = null;
                    } else if (write_timeout_ns) |dur| {
                        write_deadline_ns = dunga.engine.addDuration(mono.now(), dur);
                    }
                    if (stream_io.hasPendingWrite()) {
                        write_blocked = true;
                    }
                },
                .would_block => {
                    write_blocked = true;
                    if (options.h2_stats) |hs| _ = hs.output_queue_backpressure.fetchAdd(1, .monotonic);
                },
                .closed => return,
            }
        } else if (stream_io.hasPendingWrite()) {
            switch (stream_io.tryFlush()) {
                .flushed => {
                    made_progress = true;
                    if (!engine.hasPendingOutput() and !session.hasPendingOutputWork()) {
                        write_deadline_ns = null;
                    }
                },
                .would_block => {
                    write_blocked = true;
                    if (options.h2_stats) |hs| _ = hs.output_queue_backpressure.fetchAdd(1, .monotonic);
                },
                .closed => return,
            }
        } else if (!engine.hasPendingOutput() and !session.hasPendingOutputWork()) {
            write_deadline_ns = null;
        }

        // 4. If closing or engine reached terminal state, finish flushing output then exit.
        if (closing or engine.state() == .closed or engine.state() == .canceled) {
            if (out_start == out_end and !engine.hasPendingOutput() and !stream_io.hasPendingWrite()) return;
            if (made_progress) continue;
        }

        // 5. Feed any retained unconsumed input suffix into the engine.
        if (!closing and engine.state() != .closed and engine.state() != .canceled and in_start < in_end) {
            const res = engine.receive(in_buf[in_start..in_end]) catch {
                // Dunga queues GOAWAY on connection-level protocol errors and marks
                // the engine closed; flush that output before closing.
                if (options.h2_stats) |hs| _ = hs.protocol_errors.fetchAdd(1, .monotonic);
                closing = true;
                continue;
            };
            if (res.consumed > 0) {
                in_start += res.consumed;
                if (in_start == in_end) {
                    in_start = 0;
                    in_end = 0;
                }
                made_progress = true;
                if (session.reconcileClosedStreams(&engine)) {
                    made_progress = true;
                }
            }
        }

        // 6. Drain queued engine events into Session (copying borrowed slices immediately).
        while (engine.pollEvent()) |event| {
            made_progress = true;
            switch (event) {
                .ready, .peer_settings_applied, .window_update => {},
                .headers => |h| {
                    header_deadline_ns = null;
                    if (!h.is_trailers and h.stream_id > last_peer_stream_id) {
                        last_peer_stream_id = h.stream_id;
                    }
                    const body_deadline = if (body_timeout_ns) |dur|
                        dunga.engine.addDuration(mono.now(), dur)
                    else
                        null;
                    session.onEvent(&engine, event, body_deadline);
                },
                .data => {
                    session.onEvent(&engine, event, null);
                },
                .stream_reset => {
                    if (options.h2_stats) |hs| _ = hs.stream_resets_received.fetchAdd(1, .monotonic);
                    session.onEvent(&engine, event, null);
                },
                .goaway => {},
                .timeout, .closed => {
                    closing = true;
                },
            }
        }
        if (session.reconcileClosedStreams(&engine)) {
            made_progress = true;
        }

        // 7. Dispatch ready requests within the bounded concurrent handler budget.
        if (!closing and engine.state() != .closed and engine.state() != .canceled) {
            if (options.max_concurrent_handlers == 0) {
                // Inline mode when concurrency budget is explicitly 0.
                while (session.takeReadyDispatch()) |prepared_val| {
                    var prepared = prepared_val;
                    const stream_id = prepared.stream_id;
                    const started = Io.Clock.Timestamp.now(io, .awake);
                    _ = stats.handlers_active.fetchAdd(1, .acq_rel);
                    const outcome: bridge.DispatchOutcome = blk: {
                        defer recordHandlerStats(io, stats, config.handler_budget, started);
                        defer prepared.deinit();
                        var req = prepared.requestView();
                        const res = app.dispatch(&req);
                        break :blk if (res) |r| .{ .response = r } else |_| .failed;
                    };
                    session.completeDispatch(stream_id, outcome);
                    made_progress = true;
                }
            } else {
                while (in_flight_handlers < options.max_concurrent_handlers) {
                    const prepared = session.takeReadyDispatch() orelse break;
                    const stream_id = prepared.stream_id;
                    const job = allocator.create(DispatchJob) catch {
                        var dropped = prepared;
                        dropped.deinit();
                        session.completeDispatch(stream_id, .failed);
                        made_progress = true;
                        continue;
                    };
                    job.* = .{
                        .allocator = allocator,
                        .io = io,
                        .app = app,
                        .stats = stats,
                        .budget = config.handler_budget,
                        .completions = &completions,
                        .prepared = prepared,
                    };
                    handlers.concurrent(io, DispatchJob.run, .{job}) catch {
                        job.prepared.deinit();
                        allocator.destroy(job);
                        session.completeDispatch(stream_id, .failed);
                        made_progress = true;
                        continue;
                    };
                    in_flight_handlers += 1;
                    made_progress = true;
                }
            }
        }

        // Track header deadline for partial frames once past initial handshake.
        if (!closing and engine.state() == .ready) {
            if (engine.conn.input_len > 0 or engine.conn.continuation_stream != null) {
                if (header_deadline_ns == null) {
                    if (header_timeout_ns) |dur| {
                        header_deadline_ns = dunga.engine.addDuration(mono.now(), dur);
                    }
                }
            } else {
                header_deadline_ns = null;
            }
        } else {
            header_deadline_ns = null;
        }

        // Track connection-scoped keep-alive idle deadline ONLY when the
        // connection is ready and has no active streams, in-flight handlers,
        // partial headers, or pending writes. Any progress resets it.
        const is_connection_idle = !closing and
            engine.state() == .ready and
            session.activeStreamCount() == 0 and
            in_flight_handlers == 0 and
            header_deadline_ns == null and
            write_deadline_ns == null;
        if (is_connection_idle) {
            if (made_progress or idle_deadline_ns == null) {
                idle_deadline_ns = if (idle_timeout_ns) |dur|
                    dunga.engine.addDuration(mono.now(), dur)
                else
                    null;
            }
        } else {
            idle_deadline_ns = null;
        }

        // 8. On peer EOF with no unconsumed input or pending events:
        //    abort incomplete request bodies, let in-flight handlers & responses drain.
        if (peer_eof and in_start == in_end and engine.pendingEventCount() == 0) {
            session.abortIncompleteBodies();
            if (in_flight_handlers == 0 and !session.hasPendingOutputWork() and !session.hasReadyDispatch()) {
                closing = true;
                if (out_start == out_end and !engine.hasPendingOutput() and !stream_io.hasPendingWrite()) return;
            }
        }

        // Keep pumping while progress is being made (e.g. draining unconsumed suffix or output).
        if (made_progress) continue;

        // 9. Evaluate deadlines before blocking in poll().
        const now = mono.now();
        if (write_deadline_ns) |wd| {
            if (now >= wd) {
                if (options.h2_stats) |hs| _ = hs.timeouts_write.fetchAdd(1, .monotonic);
                return;
            }
        }
        if (!closing) {
            if (session.expireBodyDeadlines(now)) {
                if (options.h2_stats) |hs| _ = hs.timeouts_body.fetchAdd(1, .monotonic);
                continue;
            }
            if (header_deadline_ns) |hd| {
                if (now >= hd) {
                    if (options.h2_stats) |hs| _ = hs.timeouts_header.fetchAdd(1, .monotonic);
                    _ = engine.send(.{ .goaway = .{
                        .last_stream_id = last_peer_stream_id,
                        .error_code = 0,
                    } }) catch {};
                    goaway_sent = true;
                    closing = true;
                    continue;
                }
            }
            if (idle_deadline_ns) |id| {
                if (now >= id) {
                    if (options.h2_stats) |hs| _ = hs.timeouts_idle.fetchAdd(1, .monotonic);
                    _ = engine.send(.{ .goaway = .{
                        .last_stream_id = last_peer_stream_id,
                        .error_code = 0,
                    } }) catch {};
                    goaway_sent = true;
                    closing = true;
                    continue;
                }
            }
            if (engine.nextDeadline()) |ed| {
                if (now >= ed) {
                    if (options.h2_stats) |hs| _ = hs.timeouts_header.fetchAdd(1, .monotonic);
                    _ = engine.onTimeout(now) catch return;
                    continue;
                }
            }
        }

        // 10. Progress stopped: wait for the relevant socket/handler/shutdown/deadline event.
        if (in_start > 0 and in_end == in_buf.len) {
            const len = in_end - in_start;
            std.mem.copyForwards(u8, in_buf[0..len], in_buf[in_start..in_end]);
            in_start = 0;
            in_end = len;
        }

        const want_write = write_blocked or out_start < out_end or engine.hasPendingOutput() or stream_io.hasPendingWrite();
        const input_stalled_on_output = (in_start < in_end) and engine.hasPendingOutput();
        const want_read = !closing and !peer_eof and !input_stalled_on_output and (in_end < in_buf.len);
        const want_handler_wake = in_flight_handlers > 0;
        if (!want_read and !want_write and !want_handler_wake) return;

        if (want_read and stream_io.hasBufferedRead()) {
            if (in_start > 0) {
                const len = in_end - in_start;
                if (len > 0) {
                    std.mem.copyForwards(u8, in_buf[0..len], in_buf[in_start..in_end]);
                }
                in_start = 0;
                in_end = len;
            }
            const to_read = @min(options.max_read_chunk, in_buf.len - in_end);
            switch (stream_io.tryRead(in_buf[in_end..][0..to_read])) {
                .bytes => |n| {
                    in_end += n;
                    continue;
                },
                .eof => {
                    peer_eof = true;
                    continue;
                },
                .would_block => {},
                .closed => return,
            }
        }

        var earliest: ?dunga.engine.Instant = write_deadline_ns;
        if (!closing) {
            earliest = dunga.engine.earliestDeadline(earliest, header_deadline_ns);
            earliest = dunga.engine.earliestDeadline(earliest, idle_deadline_ns);
            earliest = dunga.engine.earliestDeadline(earliest, session.earliestBodyDeadline());
            earliest = dunga.engine.earliestDeadline(earliest, engine.nextDeadline());
        }
        const timeout_ms: i32 = computePollTimeoutMs(now, earliest);

        var events: i16 = 0;
        if (want_read) events |= posix.POLL.IN;
        if (want_write) events |= posix.POLL.OUT;

        var fds: [3]posix.pollfd = undefined;
        var nfds: usize = 0;
        fds[nfds] = .{ .fd = fd, .events = events, .revents = 0 };
        nfds += 1;
        if (want_handler_wake) {
            fds[nfds] = .{ .fd = completions.pipe.read_fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (!goaway_sent and !closing) {
            fds[nfds] = .{ .fd = wake_fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        const ready = pollSockets(fds[0..nfds], timeout_ms) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return,
        };
        if (ready == 0) continue;

        const sock_revents = fds[0].revents;
        if (want_read and (sock_revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            stream_io.onPollReadable();
            if (in_start > 0) {
                const len = in_end - in_start;
                if (len > 0) {
                    std.mem.copyForwards(u8, in_buf[0..len], in_buf[in_start..in_end]);
                }
                in_start = 0;
                in_end = len;
            }
            const to_read = @min(options.max_read_chunk, in_buf.len - in_end);
            switch (stream_io.tryRead(in_buf[in_end..][0..to_read])) {
                .bytes => |n| in_end += n,
                .eof => peer_eof = true,
                .would_block => {},
                .closed => return,
            }
        } else if ((sock_revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0 and !want_read and !want_handler_wake) {
            return;
        }
    }
}

fn fillOutBuf(
    engine: *Engine,
    out_buf: []u8,
    out_start: *usize,
    out_end: *usize,
    max_chunk: usize,
) bool {
    if (!engine.hasPendingOutput()) return false;
    if (out_start.* == out_end.*) {
        out_start.* = 0;
        out_end.* = 0;
    } else if (out_start.* > 0 and out_end.* == out_buf.len) {
        const len = out_end.* - out_start.*;
        std.mem.copyForwards(u8, out_buf[0..len], out_buf[out_start.*..out_end.*]);
        out_start.* = 0;
        out_end.* = len;
    }
    const free = out_buf.len - out_end.*;
    if (free == 0) return false;
    const step = @min(free, max_chunk);
    const out = engine.pollOutput(out_buf[out_end.*..][0..step]) catch return false;
    out_end.* += out.written;
    return out.written > 0;
}

fn computePollTimeoutMs(now: dunga.engine.Instant, deadline: ?dunga.engine.Instant) i32 {
    const d = deadline orelse return -1;
    if (d <= now) return 0;
    const rem_ns = d - now;
    const rem_ms = (rem_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
    return @intCast(@min(rem_ms, @as(u64, std.math.maxInt(i32))));
}

fn pollSockets(fds: []posix.pollfd, timeout_ms: i32) error{ Interrupted, Unexpected }!usize {
    const rc = posix.system.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    return switch (posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .INTR => error.Interrupted,
        else => error.Unexpected,
    };
}

fn tryReadNonBlocking(fd: posix.fd_t, buf: []u8) ReadOutcome {
    while (true) {
        const rc = posix.system.recvfrom(fd, buf.ptr, buf.len, posix.MSG.DONTWAIT, null, null);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return .eof;
                return .{ .bytes = n };
            },
            .INTR => continue,
            .AGAIN => return .would_block,
            else => return .closed,
        }
    }
}

fn tryWriteNonBlocking(fd: posix.fd_t, buf: []const u8) WriteOutcome {
    while (true) {
        const rc = posix.system.sendto(fd, buf.ptr, buf.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => return .{ .written = @intCast(rc) },
            .INTR => continue,
            .AGAIN => return .would_block,
            else => return .closed,
        }
    }
}

// ============================================================================
// Live loopback TCP tests
// ============================================================================

const testing = std.testing;

const TestApp = zoda.app.App(struct {});

fn testRoute(_: *TestApp.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isLiteral("hello") and (req.isGet() or req.method == .head)) {
        const name = (try req.getOne("name")) orelse "world";
        try res.setHeader("X-Route", "hello");
        return res.text(200, name);
    }
}

const TestServerRunner = struct {
    fn run(
        allocator: std.mem.Allocator,
        io: Io,
        listener: *net.Server,
        app: *const TestApp,
        config: server.Config,
        options: DriverOptions,
    ) !void {
        return serveWithOptions(TestApp, allocator, io, listener, app, config, options);
    }
};

const H2Client = struct {
    stream: net.Stream,
    io: Io,
    engine: Engine,
    in_buf: [4096]u8 = undefined,
    in_start: usize = 0,
    in_end: usize = 0,

    fn init(allocator: std.mem.Allocator, io: Io, address: *const net.IpAddress) !H2Client {
        const stream = try net.IpAddress.connect(address, io, .{
            .mode = .stream,
            .protocol = .tcp,
        });
        errdefer stream.close(io);
        var engine = try Engine.init(allocator, .{
            .role = .client,
        });
        errdefer engine.deinit();
        return .{
            .stream = stream,
            .io = io,
            .engine = engine,
        };
    }

    fn deinit(self: *H2Client) void {
        self.engine.deinit();
        self.stream.close(self.io);
    }

    fn flushOutput(self: *H2Client, chunk_limit: usize) !void {
        var wire: [1024]u8 = undefined;
        while (self.engine.hasPendingOutput()) {
            const cap = @min(chunk_limit, wire.len);
            const out = try self.engine.pollOutput(wire[0..cap]);
            if (out.written == 0) break;
            var off: usize = 0;
            while (off < out.written) {
                const n = try self.writeBlocking(wire[off..out.written]);
                off += n;
            }
        }
    }

    fn writeBlocking(self: *H2Client, bytes: []const u8) !usize {
        var fds = [_]posix.pollfd{.{ .fd = self.stream.socket.handle, .events = posix.POLL.OUT, .revents = 0 }};
        while (true) {
            const rc = try pollSockets(&fds, 2000);
            if (rc == 0) return error.Timeout;
            switch (tryWriteNonBlocking(self.stream.socket.handle, bytes)) {
                .written => |n| return n,
                .would_block => continue,
                .closed => return error.ConnectionClosed,
            }
        }
    }

    fn readStep(self: *H2Client, timeout_ms: i32) !bool {
        if (self.in_start > 0) {
            const len = self.in_end - self.in_start;
            if (len > 0) std.mem.copyForwards(u8, self.in_buf[0..len], self.in_buf[self.in_start..self.in_end]);
            self.in_start = 0;
            self.in_end = len;
        }
        var fds = [_]posix.pollfd{.{ .fd = self.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
        const rc = try pollSockets(&fds, timeout_ms);
        if (rc == 0) return error.Timeout;
        switch (tryReadNonBlocking(self.stream.socket.handle, self.in_buf[self.in_end..])) {
            .bytes => |n| {
                self.in_end += n;
                return true;
            },
            .eof => return false,
            .would_block => return true,
            .closed => return false,
        }
    }

    fn handshake(self: *H2Client, chunk_limit: usize) !void {
        try self.flushOutput(chunk_limit);
        while (self.engine.state() != .ready) {
            if (self.in_start == self.in_end) {
                if (!try self.readStep(2000)) return error.UnexpectedEof;
            }
            const res = try self.engine.receive(self.in_buf[self.in_start..self.in_end]);
            self.in_start += res.consumed;
            while (self.engine.pollEvent()) |_| {}
            try self.flushOutput(chunk_limit);
        }
    }

    const Response = struct {
        status: u16,
        body: []u8,
        got_data_frame: bool,
    };

    fn request(
        self: *H2Client,
        allocator: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        chunk_limit: usize,
    ) !Response {
        const id = try self.engine.openStream();
        _ = try self.engine.send(.{ .send_headers = .{
            .stream_id = id,
            .end_stream = true,
            .fields = &.{
                .{ .name = ":method", .value = method },
                .{ .name = ":scheme", .value = "http" },
                .{ .name = ":path", .value = path },
                .{ .name = ":authority", .value = "127.0.0.1" },
            },
        } });
        try self.flushOutput(chunk_limit);

        var status: ?u16 = null;
        var ended = false;
        var got_data = false;
        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(allocator);

        while (!ended) {
            if (self.in_start < self.in_end) {
                const res = try self.engine.receive(self.in_buf[self.in_start..self.in_end]);
                self.in_start += res.consumed;
            } else {
                if (!try self.readStep(2000)) return error.UnexpectedEof;
                continue;
            }
            while (self.engine.pollEvent()) |ev| switch (ev) {
                .headers => |h| {
                    try testing.expectEqual(id, h.stream_id);
                    const validated = try dunga.http.message.validateResponseFields(h.fields);
                    status = validated.status;
                    ended = h.end_stream;
                },
                .data => |d| {
                    try testing.expectEqual(id, d.stream_id);
                    got_data = true;
                    try body.appendSlice(allocator, d.bytes);
                    if (d.flow_bytes > 0) {
                        _ = try self.engine.send(.{ .consume_data = .{
                            .stream_id = if (d.end_stream) 0 else id,
                            .bytes = d.flow_bytes,
                        } });
                    }
                    ended = d.end_stream;
                },
                .ready, .peer_settings_applied, .window_update => {},
                else => return error.UnexpectedEvent,
            };
            try self.flushOutput(chunk_limit);
        }
        return .{
            .status = status orelse return error.MissingStatus,
            .body = try body.toOwnedSlice(allocator),
            .got_data_frame = got_data,
        };
    }

    fn waitForGoaway(self: *H2Client, timeout_ms: i32) !dunga.engine.GoawayEvent {
        while (true) {
            if (self.in_start < self.in_end) {
                const res = try self.engine.receive(self.in_buf[self.in_start..self.in_end]);
                self.in_start += res.consumed;
                while (self.engine.pollEvent()) |ev| switch (ev) {
                    .goaway => |g| return g,
                    else => {},
                };
            }
            if (!try self.readStep(timeout_ms)) return error.UnexpectedEof;
        }
    }
};

test "loopback check accepts loopback and rejects non-loopback" {
    try testing.expect(isLoopback(.{ .ip4 = .loopback(8080) }));
    try testing.expect(isLoopback(.{ .ip6 = .loopback(8080) }));
    try testing.expect(!isLoopback(.{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 8080 } }));
    try testing.expect(!isLoopback(.{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 8080 } }));
}

test "live loopback HTTP/2 round trip with 1-byte reads, 3-byte writes, and EOF" {
    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = testRoute,
    });
    defer app.deinit();

    var stats: server.Stats = .{};
    var server_future = try io.concurrent(TestServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(100), .clock = .awake },
        },
        DriverOptions{ .max_read_chunk = 1, .max_write_chunk = 3 },
    });
    defer _ = server_future.cancel(io) catch {};

    {
        var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
        defer client.deinit();

        try client.handshake(2);

        const get_res = try client.request(testing.allocator, "GET", "/hello?name=Zone%2001", 2);
        defer testing.allocator.free(get_res.body);
        try testing.expectEqual(@as(u16, 200), get_res.status);
        try testing.expectEqualStrings("Zone 01", get_res.body);
        try testing.expect(get_res.got_data_frame);

        const head_res = try client.request(testing.allocator, "HEAD", "/hello?name=Zone%2001", 2);
        defer testing.allocator.free(head_res.body);
        try testing.expectEqual(@as(u16, 200), head_res.status);
        try testing.expectEqualStrings("", head_res.body);
        try testing.expect(!head_res.got_data_frame);

        const missing_res = try client.request(testing.allocator, "GET", "/missing", 2);
        defer testing.allocator.free(missing_res.body);
        try testing.expectEqual(@as(u16, 404), missing_res.status);
        try testing.expectEqualStrings("Not Found", missing_res.body);
    }

    // Wait briefly for server task to observe EOF and release its slot.
    var waited: usize = 0;
    while (stats.active.load(.acquire) != 0 and waited < 200) : (waited += 1) {
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));

    _ = server_future.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
    try testing.expectEqual(@as(usize, 3), stats.handlers_completed.load(.acquire));
}

test "HTTP/1.1 Upgrade is rejected without dispatching any handler" {
    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = testRoute,
    });
    defer app.deinit();

    var stats: server.Stats = .{};
    var server_future = try io.concurrent(TestServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(50), .clock = .awake },
        },
        DriverOptions{},
    });
    defer _ = server_future.cancel(io) catch {};

    const client = try net.IpAddress.connect(&listener.socket.address, io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer client.close(io);

    const upgrade_req =
        "GET /hello?name=Zone%2001 HTTP/1.1\r\n" ++
        "Host: 127.0.0.1\r\n" ++
        "Connection: Upgrade, HTTP2-Settings\r\n" ++
        "Upgrade: h2c\r\n" ++
        "HTTP2-Settings: AAMAAABkAAQCAAAAAAIAAAAA\r\n\r\n";
    _ = tryWriteNonBlocking(client.socket.handle, upgrade_req);

    // Server must reject invalid preface (GOAWAY + close), never 101 or 200.
    var buf: [256]u8 = undefined;
    var saw_eof = false;
    var fds = [_]posix.pollfd{.{ .fd = client.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        const rc = try pollSockets(&fds, 500);
        if (rc == 0) break;
        switch (tryReadNonBlocking(client.socket.handle, &buf)) {
            .bytes => |n| {
                // Must not be an HTTP/1.1 response.
                try testing.expect(!std.mem.startsWith(u8, buf[0..n], "HTTP/1.1"));
            },
            .eof, .closed => {
                saw_eof = true;
                break;
            },
            .would_block => {},
        }
    }
    try testing.expect(saw_eof);

    _ = server_future.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 0), stats.handlers_completed.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}

test "admission cap rejects excess connections while serving admitted peer" {
    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = testRoute,
    });
    defer app.deinit();

    var stats: server.Stats = .{};
    var server_future = try io.concurrent(TestServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .max_connections = 1,
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(100), .clock = .awake },
        },
        DriverOptions{},
    });
    defer _ = server_future.cancel(io) catch {};

    var first = try H2Client.init(testing.allocator, io, &listener.socket.address);
    defer first.deinit();
    try first.handshake(64);

    const excess = try net.IpAddress.connect(&listener.socket.address, io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer excess.close(io);

    var waited: usize = 0;
    while (stats.rejected.load(.acquire) == 0 and waited < 200) : (waited += 1) {
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(@as(usize, 1), stats.rejected.load(.acquire));
    try testing.expectEqual(@as(usize, 1), stats.peak.load(.acquire));

    const res = try first.request(testing.allocator, "GET", "/hello?name=Cap", 64);
    defer testing.allocator.free(res.body);
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("Cap", res.body);

    _ = server_future.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
}

test "header timeout closes stalled preface and stalled partial headers" {
    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = testRoute,
    });
    defer app.deinit();

    var stats: server.Stats = .{};
    var server_future = try io.concurrent(TestServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .header_timeout = .{ .raw = .fromMilliseconds(40), .clock = .awake },
            .keep_alive_idle_timeout = .{ .raw = .fromSeconds(5), .clock = .awake },
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(50), .clock = .awake },
        },
        DriverOptions{},
    });
    defer _ = server_future.cancel(io) catch {};

    // Case 1: stalled partial preface.
    {
        const stalled = try net.IpAddress.connect(&listener.socket.address, io, .{
            .mode = .stream,
            .protocol = .tcp,
        });
        defer stalled.close(io);
        _ = tryWriteNonBlocking(stalled.socket.handle, "PRI * ");
        var waited: usize = 0;
        while (stats.active.load(.acquire) != 0 and waited < 250) : (waited += 1) {
            try Io.sleep(io, .fromMilliseconds(2), .awake);
        }
        try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    }

    // Case 2: complete handshake, then stall mid-frame (5 bytes of a HEADERS frame header).
    {
        var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
        defer client.deinit();
        try client.handshake(64);
        _ = tryWriteNonBlocking(client.stream.socket.handle, &.{ 0x00, 0x00, 0x10, 0x01, 0x05 });
        const goaway = try client.waitForGoaway(1000);
        try testing.expectEqual(@as(u62, 0), goaway.error_code);
    }

    _ = server_future.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
}

test "idle connection receives GOAWAY and closes after keep_alive_idle_timeout" {
    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = testRoute,
    });
    defer app.deinit();

    var stats: server.Stats = .{};
    var server_future = try io.concurrent(TestServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .header_timeout = .{ .raw = .fromSeconds(2), .clock = .awake },
            .keep_alive_idle_timeout = .{ .raw = .fromMilliseconds(50), .clock = .awake },
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(50), .clock = .awake },
        },
        DriverOptions{},
    });
    defer _ = server_future.cancel(io) catch {};

    var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
    defer client.deinit();
    try client.handshake(64);

    const goaway = try client.waitForGoaway(1000);
    try testing.expectEqual(@as(u62, 0), goaway.error_code);

    var waited: usize = 0;
    while (stats.active.load(.acquire) != 0 and waited < 200) : (waited += 1) {
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));

    _ = server_future.cancel(io) catch {};
}

test "abrupt disconnect and graceful shutdown send GOAWAY and leave zero leaks" {
    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = testRoute,
    });
    defer app.deinit();

    var stats: server.Stats = .{};
    var server_future = try io.concurrent(TestServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(300), .clock = .awake },
        },
        DriverOptions{},
    });
    defer _ = server_future.cancel(io) catch {};

    // Abrupt client disconnect (TCP RST via SO_LINGER = {1, 0}).
    {
        const abrupt = try net.IpAddress.connect(&listener.socket.address, io, .{
            .mode = .stream,
            .protocol = .tcp,
        });
        _ = tryWriteNonBlocking(abrupt.socket.handle, "PRI * HTTP/2.0\r\n");
        const linger = extern struct { onoff: c_int, linger: c_int }{ .onoff = 1, .linger = 0 };
        posix.setsockopt(abrupt.socket.handle, posix.SOL.SOCKET, posix.SO.LINGER, std.mem.asBytes(&linger)) catch {};
        abrupt.close(io);
    }

    // Active client completes one request and remains open when shutdown triggers.
    var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
    defer client.deinit();
    try client.handshake(64);
    const res = try client.request(testing.allocator, "GET", "/hello?name=Graceful", 64);
    defer testing.allocator.free(res.body);
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("Graceful", res.body);

    // Trigger graceful server shutdown; client must receive GOAWAY(NO_ERROR, last_stream_id=1).
    const shutdown_started = Io.Clock.Timestamp.now(io, .awake);
    _ = server_future.cancel(io) catch {};
    const shutdown_elapsed = shutdown_started.durationFromNow(io);
    try testing.expect(shutdown_elapsed.raw.nanoseconds < @as(i96, 500 * std.time.ns_per_ms));

    const goaway = try client.waitForGoaway(1000);
    try testing.expectEqual(@as(u62, 0), goaway.error_code);
    try testing.expectEqual(@as(u62, 1), goaway.last_stream_id);

    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
    try testing.expectEqual(@as(usize, 1), stats.handlers_completed.load(.acquire));
}

test "tiny output queue resumes response byte-for-byte with single dispatch" {
    const CountingApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *std.atomic.Value(usize),

        pub fn dispatch(self: *const @This(), _: *zoda.router.Request) !zoda.response.Response {
            _ = self.dispatches.fetchAdd(1, .acq_rel);
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const body: [200]u8 = @splat('x');
            try res.text(200, &body);
            return res;
        }
    };
    const Runner = struct {
        fn run(
            allocator: std.mem.Allocator,
            io: Io,
            listener: *net.Server,
            app: *const CountingApp,
            config: server.Config,
            options: DriverOptions,
        ) !void {
            return serveWithOptions(CountingApp, allocator, io, listener, app, config, options);
        }
    };

    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var dispatches: std.atomic.Value(usize) = .init(0);
    const app: CountingApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    var stats: server.Stats = .{};
    var server_future = try io.concurrent(Runner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(100), .clock = .awake },
        },
        // Tiny 64-byte output queue forces PartialResponse on a 200-byte body.
        DriverOptions{ .max_output_queue_bytes = 64 },
    });
    defer _ = server_future.cancel(io) catch {};

    var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
    defer client.deinit();
    try client.handshake(64);

    // Tiny 64-byte output queue forces multiple WouldBlock/resume cycles on a 200-byte body;
    // M4 resumable output must complete byte-for-byte with exactly one dispatch.
    const resp = try client.request(testing.allocator, "GET", "/big", 64);
    defer testing.allocator.free(resp.body);
    try testing.expectEqual(@as(u16, 200), resp.status);
    const expected: [200]u8 = @splat('x');
    try testing.expectEqualStrings(&expected, resp.body);

    _ = server_future.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 1), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
}

test "write timeout closes connection when peer stops reading" {
    const BigApp = struct {
        allocator: std.mem.Allocator,

        pub fn dispatch(self: *const @This(), _: *zoda.router.Request) !zoda.response.Response {
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const body: [12 * 1024]u8 = @splat('Z');
            try res.text(200, &body);
            return res;
        }
    };
    const Runner = struct {
        fn run(
            allocator: std.mem.Allocator,
            io: Io,
            listener: *net.Server,
            app: *const BigApp,
            config: server.Config,
            options: DriverOptions,
        ) !void {
            return serveWithOptions(BigApp, allocator, io, listener, app, config, options);
        }
    };

    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const app: BigApp = .{ .allocator = testing.allocator };
    var stats: server.Stats = .{};
    var server_future = try io.concurrent(Runner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .header_timeout = .{ .raw = .fromSeconds(2), .clock = .awake },
            .keep_alive_idle_timeout = .{ .raw = .fromSeconds(5), .clock = .awake },
            .write_timeout = .{ .raw = .fromMilliseconds(60), .clock = .awake },
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(100), .clock = .awake },
        },
        DriverOptions{},
    });
    defer _ = server_future.cancel(io) catch {};

    var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
    defer client.deinit();
    const small_buf: c_int = 4096;
    posix.setsockopt(client.stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVBUF, std.mem.asBytes(&small_buf)) catch {};
    try client.handshake(64);

    // Flood requests without reading responses so the server's socket send buffer fills
    // and write_timeout triggers cleanly.
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const id = client.engine.openStream() catch break;
        _ = client.engine.send(.{ .send_headers = .{
            .stream_id = id,
            .end_stream = true,
            .fields = &.{
                .{ .name = ":method", .value = "GET" },
                .{ .name = ":scheme", .value = "http" },
                .{ .name = ":path", .value = "/big" },
                .{ .name = ":authority", .value = "127.0.0.1" },
            },
        } }) catch break;
        client.flushOutput(1024) catch break;
    }

    var waited: usize = 0;
    while (stats.active.load(.acquire) != 0 and waited < 500) : (waited += 1) {
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
}

test "M4 live TCP: multiplexed interleaved DATA, mid-body reset, slow reader, and bounded concurrent handlers" {
    const MuxApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *std.atomic.Value(usize),

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            const seq = self.dispatches.fetchAdd(1, .acq_rel) + 1;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.print(self.allocator, "{s}:{d}:", .{ @tagName(req.method), seq });
            for (0..16) |_| try out.appendSlice(self.allocator, req.body);
            try res.text(200, out.items);
            return res;
        }
    };
    const Runner = struct {
        fn run(
            allocator: std.mem.Allocator,
            io: Io,
            listener: *net.Server,
            app: *const MuxApp,
            config: server.Config,
            options: DriverOptions,
        ) !void {
            return serveWithOptions(MuxApp, allocator, io, listener, app, config, options);
        }
    };

    const io = testing.io;
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var dispatches: std.atomic.Value(usize) = .init(0);
    const app: MuxApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    var stats: server.Stats = .{};
    var server_future = try io.concurrent(Runner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        server.Config{
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
        },
        DriverOptions{
            .max_read_chunk = 32,
            .max_write_chunk = 32,
            .max_output_queue_bytes = 128,
            .max_concurrent_handlers = 2,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    var client = try H2Client.init(testing.allocator, io, &listener.socket.address);
    defer client.deinit();
    try client.handshake(32);

    // Open 3 overlapping streams: s1 (POST), s3 (PUT), s5 (POST -> reset mid-body).
    const s1 = try client.engine.openStream();
    const s3 = try client.engine.openStream();
    const s5 = try client.engine.openStream();

    _ = try client.engine.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = "/work" },
        .{ .name = ":authority", .value = "127.0.0.1" },
    } } });
    _ = try client.engine.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "PUT" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = "/work" },
        .{ .name = ":authority", .value = "127.0.0.1" },
    } } });
    _ = try client.engine.send(.{ .send_headers = .{ .stream_id = s5, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = "/work" },
        .{ .name = ":authority", .value = "127.0.0.1" },
    } } });

    // Interleave DATA frames over live TCP.
    _ = try client.engine.send(.{ .send_data = .{ .stream_id = s1, .data = "ONE-", .end_stream = false } });
    _ = try client.engine.send(.{ .send_data = .{ .stream_id = s5, .data = "DROP-", .end_stream = false } });
    _ = try client.engine.send(.{ .send_data = .{ .stream_id = s3, .data = "TWO-", .end_stream = false } });
    try client.flushOutput(32);

    // Cancel s5 mid-body and complete s1 and s3 interleaved.
    _ = try client.engine.send(.{ .cancel_stream = .{ .stream_id = s5, .error_code = 0x8 } });
    _ = try client.engine.send(.{ .send_data = .{ .stream_id = s3, .data = "END3", .end_stream = true } });
    _ = try client.engine.send(.{ .send_data = .{ .stream_id = s1, .data = "END1", .end_stream = true } });
    try client.flushOutput(32);

    // Slow reader: read 16 bytes at a time until both s1 and s3 finish.
    var s1_status: u16 = 0;
    var s3_status: u16 = 0;
    var s1_headers: usize = 0;
    var s3_headers: usize = 0;
    var s1_ended = false;
    var s3_ended = false;
    var s1_body: std.ArrayList(u8) = .empty;
    defer s1_body.deinit(testing.allocator);
    var s3_body: std.ArrayList(u8) = .empty;
    defer s3_body.deinit(testing.allocator);

    var buf: [16]u8 = undefined;
    var guard: usize = 0;
    while ((!s1_ended or !s3_ended) and guard < 2000) : (guard += 1) {
        if (client.engine.hasPendingOutput()) try client.flushOutput(16);
        var pfd = [_]posix.pollfd{.{ .fd = client.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
        const r = try pollSockets(&pfd, 500);
        try testing.expect(r > 0);
        const n = switch (tryReadNonBlocking(client.stream.socket.handle, &buf)) {
            .bytes => |bytes| bytes,
            else => return error.UnexpectedClose,
        };
        var off: usize = 0;
        while (off < n) {
            const res = try client.engine.receive(buf[off..n]);
            off += res.consumed;
            while (client.engine.pollEvent()) |ev| {
                switch (ev) {
                    .headers => |h| {
                        const v = try dunga.http.message.validateResponseFields(h.fields);
                        if (h.stream_id == s1) {
                            s1_status = v.status;
                            s1_headers += 1;
                            if (h.end_stream) s1_ended = true;
                        } else if (h.stream_id == s3) {
                            s3_status = v.status;
                            s3_headers += 1;
                            if (h.end_stream) s3_ended = true;
                        }
                    },
                    .data => |d| {
                        if (d.stream_id == s1) {
                            try s1_body.appendSlice(testing.allocator, d.bytes);
                            if (d.end_stream) s1_ended = true;
                        } else if (d.stream_id == s3) {
                            try s3_body.appendSlice(testing.allocator, d.bytes);
                            if (d.end_stream) s3_ended = true;
                        }
                        if (d.flow_bytes > 0) {
                            const sid: dunga.engine.StreamId = if (d.end_stream) 0 else d.stream_id;
                            _ = client.engine.send(.{ .consume_data = .{ .stream_id = sid, .bytes = d.flow_bytes } }) catch {};
                        }
                    },
                    else => {},
                }
            }
            if (res.consumed == 0) break;
        }
    }

    try testing.expect(s1_ended and s3_ended);
    try testing.expectEqual(@as(u16, 200), s1_status);
    try testing.expectEqual(@as(u16, 200), s3_status);
    try testing.expectEqual(@as(usize, 1), s1_headers);
    try testing.expectEqual(@as(usize, 1), s3_headers);
    try testing.expect(std.mem.startsWith(u8, s1_body.items, "post:"));
    try testing.expect(std.mem.endsWith(u8, s1_body.items, "ONE-END1"));
    try testing.expect(std.mem.startsWith(u8, s3_body.items, "put:"));
    try testing.expect(std.mem.endsWith(u8, s3_body.items, "TWO-END3"));
    // Non-idempotent handler ran exactly once per accepted stream, zero times for reset s5!
    try testing.expectEqual(@as(usize, 2), dispatches.load(.acquire));

    _ = server_future.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
}

test "resolveStreamLimits honors high max_requests_per_connection without premature 3996 truncation" {
    const default_opts: DriverOptions = .{};

    const standard = resolveStreamLimits(100, default_opts);
    try testing.expectEqual(@as(u32, 4096), standard.engine_stream_history);
    try testing.expectEqual(@as(usize, 100), standard.effective_max_requests);

    const bench = resolveStreamLimits(1_000_000, default_opts);
    try testing.expectEqual(@as(u32, 1_000_100), bench.engine_stream_history);
    try testing.expectEqual(@as(usize, 1_000_000), bench.effective_max_requests);

    const capped = resolveStreamLimits(std.math.maxInt(usize), default_opts);
    try testing.expectEqual(@as(u32, 1_048_576), capped.engine_stream_history);
    try testing.expectEqual(@as(usize, 1_048_476), capped.effective_max_requests);

    const zero = resolveStreamLimits(0, default_opts);
    try testing.expectEqual(@as(u32, 4096), zero.engine_stream_history);
    try testing.expectEqual(@as(usize, 3996), zero.effective_max_requests);

    const explicit = resolveStreamLimits(1_000_000, .{ .max_stream_history = 512 });
    try testing.expectEqual(@as(u32, 512), explicit.engine_stream_history);
    try testing.expectEqual(@as(usize, 412), explicit.effective_max_requests);
}
