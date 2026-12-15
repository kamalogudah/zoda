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

/// Tuning knobs for the socket driver. Defaults match normal buffered I/O;
/// tests override chunk and queue sizes to exercise partial reads/writes and
/// output backpressure deterministically over loopback TCP.
pub const DriverOptions = struct {
    max_read_chunk: usize = 8192,
    max_write_chunk: usize = 8192,
    max_output_queue_bytes: usize = 64 * 1024,
};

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
            switch (posix.errno(rc)) {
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

const HandlerTimer = struct {
    io: Io,
    stats: *server.Stats,
    budget: ?Io.Clock.Duration,
    started: Io.Clock.Timestamp = undefined,

    fn begin(context: *anyopaque) void {
        const self: *HandlerTimer = @ptrCast(@alignCast(context));
        self.started = Io.Clock.Timestamp.now(self.io, .awake);
        _ = self.stats.handlers_active.fetchAdd(1, .acq_rel);
    }

    fn end(context: *anyopaque) void {
        const self: *HandlerTimer = @ptrCast(@alignCast(context));
        const elapsed = self.started.untilNow(self.io).raw.nanoseconds;
        const ns: u64 = if (elapsed < 0) 0 else @intCast(@min(elapsed, std.math.maxInt(u64)));
        _ = self.stats.handler_nanoseconds_total.fetchAdd(ns, .monotonic);
        _ = self.stats.handler_nanoseconds_max.fetchMax(ns, .monotonic);
        if (self.budget) |budget| {
            if (elapsed > budget.raw.nanoseconds) _ = self.stats.handlers_over_budget.fetchAdd(1, .monotonic);
        }
        _ = self.stats.handlers_completed.fetchAdd(1, .monotonic);
        _ = self.stats.handlers_active.fetchSub(1, .acq_rel);
    }

    fn hooks(self: *HandlerTimer) zoda.transport.HandlerHooks {
        return .{
            .context = self,
            .begin = begin,
            .end = end,
        };
    }
};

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
    const fd = connection.stream.socket.handle;
    var mono = MonotonicClock.init(io);
    const header_timeout_ns = durationToNs(config.header_timeout);
    const idle_timeout_ns = durationToNs(config.keep_alive_idle_timeout);
    const write_timeout_ns = durationToNs(config.write_timeout);

    var engine = try Engine.init(allocator, .{
        .role = .server,
        .clock = mono.clock(),
        .limits = .{
            .max_header_list_bytes = @intCast(@max(@as(usize, 1), @min(config.request_limits.header_bytes, std.math.maxInt(u32)))),
            .max_output_queue_bytes = options.max_output_queue_bytes,
            .handshake_timeout_ns = header_timeout_ns,
            .idle_timeout_ns = idle_timeout_ns,
        },
    });
    defer engine.deinit();

    var handler_timer: HandlerTimer = .{
        .io = io,
        .stats = stats,
        .budget = config.handler_budget,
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
    var last_peer_stream_id: dunga.engine.StreamId = 0;
    var requests_handled: usize = 0;
    var header_deadline_ns: ?dunga.engine.Instant = null;
    var write_deadline_ns: ?dunga.engine.Instant = null;

    while (true) {
        try io.checkCancel();
        var made_progress = false;

        // 1. Initiate graceful GOAWAY on server shutdown.
        if (connection.draining.load(.acquire) and !goaway_sent and !closing) {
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
                        closing = true;
                        made_progress = true;
                    }
                },
                else => {
                    goaway_sent = true;
                    closing = true;
                },
            }
        }

        // 2. Pull pending engine output into out_buf and flush non-blocking.
        if (fillOutBuf(&engine, &out_buf, &out_start, &out_end, options.max_write_chunk)) {
            made_progress = true;
        }

        var write_blocked = false;
        if (out_start < out_end) {
            if (write_deadline_ns == null) {
                if (write_timeout_ns) |dur| {
                    write_deadline_ns = dunga.engine.addDuration(mono.now(), dur);
                }
            }
            const to_write = @min(options.max_write_chunk, out_end - out_start);
            switch (tryWriteNonBlocking(fd, out_buf[out_start..][0..to_write])) {
                .written => |n| {
                    out_start += n;
                    if (out_start == out_end) {
                        out_start = 0;
                        out_end = 0;
                    }
                    made_progress = true;
                    _ = fillOutBuf(&engine, &out_buf, &out_start, &out_end, options.max_write_chunk);
                    if (out_start == out_end and !engine.hasPendingOutput()) {
                        write_deadline_ns = null;
                    }
                },
                .would_block => {
                    write_blocked = true;
                },
                .closed => return,
            }
        } else if (!engine.hasPendingOutput()) {
            write_deadline_ns = null;
        }

        // 3. If closing or engine reached terminal state, finish flushing output then exit.
        if (closing or engine.state() == .closed or engine.state() == .canceled) {
            if (out_start == out_end and !engine.hasPendingOutput()) return;
            if (made_progress) continue;
        }

        // 4. Feed any retained unconsumed input suffix into the engine.
        if (!closing and engine.state() != .closed and engine.state() != .canceled and in_start < in_end) {
            const res = engine.receive(in_buf[in_start..in_end]) catch {
                // Dunga queues GOAWAY on connection-level protocol errors and marks
                // the engine closed; flush that output before closing.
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
            }
        }

        // 5. Drain queued engine events; handle borrowed HEADERS immediately.
        while (engine.pollEvent()) |event| {
            made_progress = true;
            switch (event) {
                .ready, .peer_settings_applied => {},
                .headers => |h| {
                    header_deadline_ns = null;
                    if (h.stream_id > last_peer_stream_id) {
                        last_peer_stream_id = h.stream_id;
                    }
                    bridge.handleWithOptions(allocator, app, &engine, h, .{
                        .limits = config.request_limits,
                        .handler_hooks = handler_timer.hooks(),
                    }) catch |err| {
                        // On error, abort the stream or close the connection without
                        // ever replaying application work.
                        const error_code: u62 = switch (err) {
                            error.UnsupportedRequest,
                            error.InvalidMessage,
                            error.UnsupportedMethod,
                            error.MissingHost,
                            error.TooManyHeaders,
                            error.HeaderBytesExceeded,
                            => 0x1, // PROTOCOL_ERROR
                            else => 0x2, // INTERNAL_ERROR
                        };
                        const fatal_output = switch (err) {
                            error.PartialResponse,
                            error.WouldBlock,
                            error.BufferTooSmall,
                            error.Closed,
                            error.Canceled,
                            => true,
                            else => false,
                        };
                        _ = engine.send(.{ .cancel_stream = .{
                            .stream_id = h.stream_id,
                            .error_code = error_code,
                        } }) catch {
                            closing = true;
                            break;
                        };
                        if (fatal_output) {
                            closing = true;
                            break;
                        }
                        continue;
                    };
                    requests_handled += 1;
                    if (config.max_requests_per_connection > 0 and requests_handled >= config.max_requests_per_connection) {
                        _ = engine.send(.{ .goaway = .{
                            .last_stream_id = last_peer_stream_id,
                            .error_code = 0,
                        } }) catch {};
                        goaway_sent = true;
                        closing = true;
                        break;
                    }
                },
                .data => |d| {
                    // M3 scope: requests ending in HEADERS only. Reject unexpected DATA.
                    _ = engine.send(.{
                        .cancel_stream = .{
                            .stream_id = d.stream_id,
                            .error_code = 0x1, // PROTOCOL_ERROR
                        },
                    }) catch {
                        closing = true;
                        break;
                    };
                },
                .stream_reset => {},
                .goaway => {},
                .timeout, .closed => {
                    closing = true;
                },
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

        // 6. On peer EOF with no unconsumed input or pending events, drain output and exit.
        if (peer_eof and in_start == in_end and engine.pendingEventCount() == 0) {
            closing = true;
            if (out_start == out_end and !engine.hasPendingOutput()) return;
        }

        // Keep pumping while progress is being made (e.g. draining unconsumed suffix or output).
        if (made_progress) continue;

        // 7. Evaluate deadlines before blocking in poll().
        const now = mono.now();
        if (write_deadline_ns) |wd| {
            if (now >= wd) return;
        }
        if (!closing) {
            if (header_deadline_ns) |hd| {
                if (now >= hd) {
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
                    _ = engine.onTimeout(now) catch return;
                    continue;
                }
            }
        }

        // 8. Progress stopped: wait for the relevant socket/shutdown/deadline event.
        if (in_start > 0 and in_end == in_buf.len) {
            const len = in_end - in_start;
            std.mem.copyForwards(u8, in_buf[0..len], in_buf[in_start..in_end]);
            in_start = 0;
            in_end = len;
        }

        const want_write = write_blocked or out_start < out_end or engine.hasPendingOutput();
        const input_stalled_on_output = (in_start < in_end) and engine.hasPendingOutput();
        const want_read = !closing and !peer_eof and !input_stalled_on_output and (in_end < in_buf.len);
        if (!want_read and !want_write) return;

        var earliest: ?dunga.engine.Instant = write_deadline_ns;
        if (!closing) {
            earliest = dunga.engine.earliestDeadline(earliest, header_deadline_ns);
            earliest = dunga.engine.earliestDeadline(earliest, engine.nextDeadline());
        }
        const timeout_ms: i32 = computePollTimeoutMs(now, earliest);

        var events: i16 = 0;
        if (want_read) events |= posix.POLL.IN;
        if (want_write) events |= posix.POLL.OUT;

        var fds = [_]posix.pollfd{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = wake_fd, .events = if (!goaway_sent and !closing) posix.POLL.IN else 0, .revents = 0 },
        };
        const nfds: usize = if (!goaway_sent and !closing) 2 else 1;
        const ready = pollSockets(fds[0..nfds], timeout_ms) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return,
        };
        if (ready == 0) continue;

        const sock_revents = fds[0].revents;
        if (want_read and (sock_revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            if (in_start > 0) {
                const len = in_end - in_start;
                if (len > 0) {
                    std.mem.copyForwards(u8, in_buf[0..len], in_buf[in_start..in_end]);
                }
                in_start = 0;
                in_end = len;
            }
            const to_read = @min(options.max_read_chunk, in_buf.len - in_end);
            switch (tryReadNonBlocking(fd, in_buf[in_end..][0..to_read])) {
                .bytes => |n| in_end += n,
                .eof => peer_eof = true,
                .would_block => {},
                .closed => return,
            }
        } else if ((sock_revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0 and !want_read) {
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

const ReadOutcome = union(enum) {
    bytes: usize,
    eof,
    would_block,
    closed,
};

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

const WriteOutcome = union(enum) {
    written: usize,
    would_block,
    closed,
};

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
                .ready, .peer_settings_applied => {},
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

test "output error aborts stream or closes connection without replaying handler" {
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

    // Request triggers dispatch once; output error must abort stream or close without replaying.
    const req_result = client.request(testing.allocator, "GET", "/big", 64);
    try testing.expect(std.meta.isError(req_result));

    var waited: usize = 0;
    while (stats.active.load(.acquire) != 0 and waited < 200) : (waited += 1) {
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }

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
