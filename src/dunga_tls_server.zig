//! Opt-in TLS TCP server entry point (`zoda_dunga.serve`) with ALPN negotiation
//! and explicit HTTP/1.1 fallback.
//!
//! Integrates Dunga's supported TLS backend (`dunga.tls.backend` — `ztls` on
//! AWS-LC `libssl`) behind the opt-in `zoda_dunga` module without affecting
//! Zoda's default cleartext HTTP/1.x listener (`zoda.server.serve`) or default
//! builds.
//!
//! Protocol routing after TLS handshake:
//! - Negotiated `h2` (when `protocols.http2 == true`): routed to Dunga's
//!   multiplexed HTTP/2 driver (`dunga_h2_driver.serveH2Stream`) over the
//!   established TLS stream. Malformed HTTP/2 traffic is handled strictly by
//!   Dunga and closes the connection; it is never reinterpreted or retried as
//!   HTTP/1.1.
//! - Negotiated `http/1.1` (when `protocols.http1_fallback == true`): routed to
//!   Zoda's existing HTTP/1.x transport (`zoda.transport.serveConnection`) over
//!   the established TLS stream.
//! - Absent ALPN: fail-closed by default (`allow_absent_alpn_http1 == false`).
//!   Closes the TLS connection immediately with zero requests dispatched.
//! - Unsupported ALPN: rejected during the TLS handshake with
//!   `no_application_protocol` alert and zero requests dispatched.
const std = @import("std");
const builtin = @import("builtin");
const zoda = @import("zoda");
const dunga = @import("dunga");
const driver = @import("dunga_h2_driver.zig");

const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const server = zoda.server;
const transport = zoda.transport;
pub const tls_backend = dunga.tls.backend;

/// Source of the server's X.509 certificate chain (leaf first) and private key.
pub const CertificateSource = union(enum) {
    /// Caller-owned certificate/key pair kept alive for the duration of `serve`.
    pair: *const tls_backend.CertKeyPair,
    /// Load PEM certificate chain and private key from files at startup.
    files: struct {
        cert_path: []const u8,
        key_path: []const u8,
        dir: Io.Dir = .cwd(),
    },
    /// Parse PEM certificate chain and private key from in-memory slices at startup.
    pem: struct {
        cert_pem: []const u8,
        key_pem: []const u8,
    },
};

/// TLS configuration for `zoda_dunga.serve`.
pub const TlsConfig = struct {
    /// Server certificate chain and private key.
    certificate: CertificateSource,
    /// Maximum duration allowed for the TLS handshake to complete.
    /// When null, defaults to `server.header_timeout`.
    handshake_timeout: ?Io.Clock.Duration = null,
    /// Minimum TLS protocol version accepted. Defaults to `.tls_1_3`.
    /// Versions older than TLS 1.2 are rejected at startup.
    min_version: tls_backend.protocol.Version = .tls_1_3,
    /// Maximum TLS protocol version accepted. Defaults to `.tls_1_3`.
    max_version: tls_backend.protocol.Version = .tls_1_3,
    /// Require peer `close_notify` on EOF. Defaults to `false`.
    strict_close_notify: bool = false,
};

/// Application-layer protocol selection policy for `zoda_dunga.serve`.
pub const ProtocolConfig = struct {
    /// Enable HTTP/2 (`h2`) via Dunga over TLS.
    http2: bool = true,
    /// Explicitly enable HTTP/1.1 (`http/1.1`) fallback via Zoda's existing
    /// HTTP/1.x transport over the established TLS stream. Disabled by default.
    http1_fallback: bool = false,
    /// Allow clients that omit the TLS ALPN extension to fall back to HTTP/1.1.
    /// Defaults to `false` (fail-closed). Setting this to `true` requires
    /// `http1_fallback == true` or startup validation fails.
    allow_absent_alpn_http1: bool = false,
};

/// Optional counters for observing TLS handshakes and ALPN routing decisions.
pub const TlsStats = struct {
    handshakes_succeeded: std.atomic.Value(usize) = .init(0),
    handshakes_failed: std.atomic.Value(usize) = .init(0),
    handshakes_timed_out: std.atomic.Value(usize) = .init(0),
    alpn_h2: std.atomic.Value(usize) = .init(0),
    alpn_http1: std.atomic.Value(usize) = .init(0),
    alpn_absent_rejected: std.atomic.Value(usize) = .init(0),
    alpn_unsupported_rejected: std.atomic.Value(usize) = .init(0),
};

/// Configuration for `zoda_dunga.serve`.
pub const ServeConfig = struct {
    server: server.Config = .{},
    tls: TlsConfig,
    protocols: ProtocolConfig = .{},
    driver_options: driver.DriverOptions = .{},
    tls_stats: ?*TlsStats = null,
};

pub const StartupError = error{
    NoProtocolsEnabled,
    InvalidProtocolConfig,
    UnsupportedTlsVersion,
    InvalidTlsVersionRange,
    InvalidHandshakeTimeout,
    InvalidArgument,
};

const SelectedProtocol = enum { h2, http1 };

const alpn_h2_and_http1: []const []const u8 = &.{ "h2", "http/1.1" };
const alpn_h2_only: []const []const u8 = &.{"h2"};
const alpn_http1_only: []const []const u8 = &.{"http/1.1"};

fn validateConfig(config: ServeConfig) StartupError![]const []const u8 {
    if (!config.protocols.http2 and !config.protocols.http1_fallback) {
        return error.NoProtocolsEnabled;
    }
    if (config.protocols.allow_absent_alpn_http1 and !config.protocols.http1_fallback) {
        return error.InvalidProtocolConfig;
    }
    if (!isSupportedTlsVersion(config.tls.min_version) or !isSupportedTlsVersion(config.tls.max_version)) {
        return error.UnsupportedTlsVersion;
    }
    if (@backingInt(config.tls.min_version) > @backingInt(config.tls.max_version)) {
        return error.InvalidTlsVersionRange;
    }
    if (config.tls.handshake_timeout) |t| {
        if (t.raw.nanoseconds <= 0) return error.InvalidHandshakeTimeout;
    }
    if (config.driver_options.max_read_chunk == 0 or config.driver_options.max_write_chunk == 0) {
        return error.InvalidArgument;
    }

    if (config.protocols.http2 and config.protocols.http1_fallback) return alpn_h2_and_http1;
    if (config.protocols.http2) return alpn_h2_only;
    return alpn_http1_only;
}

fn isSupportedTlsVersion(v: tls_backend.protocol.Version) bool {
    return v == .tls_1_2 or v == .tls_1_3;
}

/// Accepts TLS connections on the caller-bound `listener`, performs ALPN
/// negotiation, and routes negotiated `h2` to Dunga and explicitly enabled
/// `http/1.1` to Zoda's existing HTTP/1.x transport (`transport.serveConnection`).
///
/// Rejects unsupported protocol/TLS/driver configuration combinations and
/// invalid certificates at startup before accepting any connection.
pub fn serve(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    io: Io,
    listener: *net.Server,
    app: *const AppType,
    config: ServeConfig,
) !void {
    const alpn_protocols = try validateConfig(config);

    var owned_pair: ?tls_backend.CertKeyPair = null;
    defer if (owned_pair) |*p| p.deinit(allocator);

    const cert_pair: *const tls_backend.CertKeyPair = switch (config.tls.certificate) {
        .pair => |p| p,
        .files => |f| blk: {
            owned_pair = try tls_backend.CertKeyPair.fromFilePath(allocator, io, f.dir, f.cert_path, f.key_path);
            break :blk &owned_pair.?;
        },
        .pem => |p| blk: {
            owned_pair = try tls_backend.CertKeyPair.fromSlice(allocator, p.cert_pem, p.key_pem);
            break :blk &owned_pair.?;
        },
    };

    var local_stats: server.Stats = .{};
    const stats = config.server.stats orelse &local_stats;
    var local_tls_stats: TlsStats = .{};
    const tls_stats = config.tls_stats orelse &local_tls_stats;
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
        config: ServeConfig,
        cert_pair: *const tls_backend.CertKeyPair,
        alpn_protocols: []const []const u8,
        active: *std.atomic.Value(usize),
        stats: *server.Stats,
        tls_stats: *TlsStats,

        fn run(context: *@This()) Io.Cancelable!void {
            // Released last: a zero admission count implies every
            // per-connection allocation, TLS handle, and descriptor is freed.
            const admission = context.active;
            defer _ = admission.fetchSub(1, .acq_rel);
            defer context.allocator.destroy(context);
            defer context.allocator.destroy(context.connection);
            defer context.connection.close(context.io);
            defer context.registry.remove(context.connection, context.io);

            serveTlsConnection(
                AppType,
                context.allocator,
                context.io,
                context.connection,
                context.wake_fd,
                context.app,
                context.config,
                context.cert_pair,
                context.alpn_protocols,
                context.stats,
                context.tls_stats,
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
                shutdown(&connections, &registry, &wake, active, io, config.server.shutdown_grace_period);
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

        if (!reserve(stats, config.server.max_connections)) {
            _ = stats.rejected.fetchAdd(1, .monotonic);
            stream.close(io);
            continue;
        }
        driver.setTcpNoDelay(stream.socket.handle);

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
            .cert_pair = cert_pair,
            .alpn_protocols = alpn_protocols,
            .active = active,
            .stats = stats,
            .tls_stats = tls_stats,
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

    shutdown(&connections, &registry, &wake, active, io, config.server.shutdown_grace_period);
}

fn serveTlsConnection(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    io: Io,
    connection: *Connection,
    wake_fd: posix.fd_t,
    app: *const AppType,
    config: ServeConfig,
    cert_pair: *const tls_backend.CertKeyPair,
    alpn_protocols: []const []const u8,
    stats: *server.Stats,
    tls_stats: *TlsStats,
) !void {
    const handshake_timeout = config.tls.handshake_timeout orelse config.server.header_timeout;

    var transport_in_buf: [tls_backend.input_buffer_len]u8 = undefined;
    var transport_out_buf: [tls_backend.output_buffer_len]u8 = undefined;
    var transport_io = TlsTransportIo.init(
        io,
        connection.stream,
        &transport_in_buf,
        &transport_out_buf,
        config.server,
        handshake_timeout,
    );

    var tls_conn = tls_backend.server(
        &transport_io.reader,
        &transport_io.writer,
        .{
            .io = io,
            .gpa = allocator,
            .auth = cert_pair,
            .min_version = config.tls.min_version,
            .max_version = config.tls.max_version,
            .cipher_suites = &tls_backend.config.default_cipher_suites,
            .alpn_protocols = alpn_protocols,
            .strict_close_notify = config.tls.strict_close_notify,
        },
    ) catch |err| {
        _ = tls_stats.handshakes_failed.fetchAdd(1, .monotonic);
        const timed_out = (if (transport_io.read_error) |e| e == error.Timeout else false) or
            (if (transport_io.write_error) |e| e == error.Timeout else false);
        if (timed_out) {
            _ = tls_stats.handshakes_timed_out.fetchAdd(1, .monotonic);
        } else if (err == error.TlsNoApplicationProtocol or err == error.TlsAlertNoApplicationProtocol) {
            _ = tls_stats.alpn_unsupported_rejected.fetchAdd(1, .monotonic);
        }
        if (err == error.Canceled) return error.Canceled;
        return;
    };
    defer tls_conn.deinit();
    _ = tls_stats.handshakes_succeeded.fetchAdd(1, .monotonic);

    const selected: SelectedProtocol = blk: {
        if (tls_conn.alpn_protocol) |proto| {
            if (std.mem.eql(u8, proto, "h2")) {
                if (!config.protocols.http2) {
                    _ = tls_stats.alpn_unsupported_rejected.fetchAdd(1, .monotonic);
                    closeTlsBestEffort(&tls_conn, &transport_io, config.server.write_timeout);
                    return;
                }
                _ = tls_stats.alpn_h2.fetchAdd(1, .monotonic);
                break :blk .h2;
            }
            if (std.mem.eql(u8, proto, "http/1.1")) {
                if (!config.protocols.http1_fallback) {
                    _ = tls_stats.alpn_unsupported_rejected.fetchAdd(1, .monotonic);
                    closeTlsBestEffort(&tls_conn, &transport_io, config.server.write_timeout);
                    return;
                }
                _ = tls_stats.alpn_http1.fetchAdd(1, .monotonic);
                break :blk .http1;
            }
            _ = tls_stats.alpn_unsupported_rejected.fetchAdd(1, .monotonic);
            closeTlsBestEffort(&tls_conn, &transport_io, config.server.write_timeout);
            return;
        } else {
            if (config.protocols.allow_absent_alpn_http1 and config.protocols.http1_fallback) {
                _ = tls_stats.alpn_http1.fetchAdd(1, .monotonic);
                break :blk .http1;
            }
            _ = tls_stats.alpn_absent_rejected.fetchAdd(1, .monotonic);
            closeTlsBestEffort(&tls_conn, &transport_io, config.server.write_timeout);
            return;
        }
    };

    switch (selected) {
        .h2 => {
            transport_io.nonblocking = true;
            var clear_in_buf: [16 * 1024]u8 = undefined;
            var tls_reader = tls_conn.reader(&clear_in_buf);
            var tls_writer = tls_conn.writer(&.{});
            var stream_io = TlsStreamIo.init(&tls_reader, &tls_writer, &transport_io);
            defer closeTlsBestEffort(&tls_conn, &transport_io, config.server.write_timeout);

            try driver.serveH2Stream(
                AppType,
                TlsStreamIo,
                allocator,
                io,
                &stream_io,
                &connection.draining,
                wake_fd,
                app,
                config.server,
                config.driver_options,
                stats,
            );
        },
        .http1 => {
            transport_io.nonblocking = false;
            var clear_in_buf: [8192]u8 = undefined;
            var clear_out_buf: [8192]u8 = undefined;
            var tls_reader = tls_conn.reader(&clear_in_buf);
            var tls_writer = tls_conn.writer(&clear_out_buf);
            var http_server = std.http.Server.init(&tls_reader.interface, &tls_writer.interface);
            var handler_timer: HandlerTimer = .{
                .io = io,
                .stats = stats,
                .budget = config.server.handler_budget,
            };
            defer {
                transport_io.nonblocking = false;
                transport_io.setDeadline(config.server.write_timeout);
                tls_writer.close() catch {};
            }

            transport.serveConnection(
                AppType,
                allocator,
                &http_server,
                app,
                .{
                    .request_limits = config.server.request_limits,
                    .body_limit_rules = config.server.body_limit_rules,
                    .on_body_too_large = config.server.on_body_too_large,
                    .body_stream = config.server.body_stream,
                    .max_requests = config.server.max_requests_per_connection,
                    .deadlines = transport_io.deadlineHooks(),
                    .handler_hooks = .{
                        .context = &handler_timer,
                        .begin = HandlerTimer.begin,
                        .end = HandlerTimer.end,
                    },
                },
            ) catch {};
        },
    }
}

fn closeTlsBestEffort(
    tls_conn: *tls_backend.Connection,
    transport_io: *TlsTransportIo,
    write_timeout: Io.Clock.Duration,
) void {
    transport_io.nonblocking = false;
    transport_io.setDeadline(write_timeout);
    tls_conn.close() catch {};
}

/// Adapts an established `ztls.Connection` (backed by `TlsTransportIo` in
/// non-blocking mode) to the `StreamIo` interface expected by
/// `dunga_h2_driver.serveH2Stream`.
const TlsStreamIo = struct {
    tls_reader: *tls_backend.Connection.Reader,
    tls_writer: *tls_backend.Connection.Writer,
    transport_io: *TlsTransportIo,
    pending_flush: bool = false,
    read_needs_socket: bool = false,

    fn init(
        tls_reader: *tls_backend.Connection.Reader,
        tls_writer: *tls_backend.Connection.Writer,
        transport_io: *TlsTransportIo,
    ) TlsStreamIo {
        return .{
            .tls_reader = tls_reader,
            .tls_writer = tls_writer,
            .transport_io = transport_io,
        };
    }

    pub fn fd(self: *const TlsStreamIo) posix.fd_t {
        return self.transport_io.stream.socket.handle;
    }

    pub fn hasPendingWrite(self: *const TlsStreamIo) bool {
        return self.pending_flush or self.transport_io.writer.end > 0;
    }

    pub fn hasBufferedRead(self: *const TlsStreamIo) bool {
        if (self.tls_reader.interface.bufferedLen() > 0) return true;
        // Until a non-blocking read hits EAGAIN (setting `read_needs_socket`),
        // decrypted plaintext may still be buffered inside the TLS engine
        // (e.g., remainder of a 16 KiB TLS record) or `transport_io.reader`.
        return !self.read_needs_socket;
    }

    pub fn onPollReadable(self: *TlsStreamIo) void {
        self.read_needs_socket = false;
    }

    pub fn tryRead(self: *TlsStreamIo, dst: []u8) driver.ReadOutcome {
        if (dst.len == 0) return .{ .bytes = 0 };
        if (self.tls_reader.interface.bufferedLen() > 0) {
            const avail = self.tls_reader.interface.buffered();
            const n = @min(dst.len, avail.len);
            @memcpy(dst[0..n], avail[0..n]);
            self.tls_reader.interface.toss(n);
            self.read_needs_socket = false;
            return .{ .bytes = n };
        }
        self.transport_io.read_would_block = false;
        self.tls_reader.interface.fillMore() catch |err| switch (err) {
            error.EndOfStream => return .eof,
            error.ReadFailed => {
                if (self.transport_io.read_would_block) {
                    self.read_needs_socket = true;
                    return .would_block;
                }
                return .closed;
            },
        };
        const avail = self.tls_reader.interface.buffered();
        const n = @min(dst.len, avail.len);
        @memcpy(dst[0..n], avail[0..n]);
        self.tls_reader.interface.toss(n);
        self.read_needs_socket = false;
        return .{ .bytes = n };
    }

    pub fn tryFlush(self: *TlsStreamIo) driver.FlushOutcome {
        if (!self.hasPendingWrite()) return .flushed;
        self.transport_io.write_would_block = false;
        self.tls_writer.interface.flush() catch {
            if (self.transport_io.write_would_block) {
                self.pending_flush = true;
                return .would_block;
            }
            return .closed;
        };
        self.pending_flush = false;
        return .flushed;
    }

    pub fn tryWrite(self: *TlsStreamIo, src: []const u8) driver.WriteOutcome {
        if (self.hasPendingWrite()) {
            switch (self.tryFlush()) {
                .flushed => {},
                .would_block => return .would_block,
                .closed => return .closed,
            }
        }
        if (src.len == 0) return .{ .written = 0 };
        self.transport_io.write_would_block = false;
        const n = self.tls_writer.interface.write(src) catch {
            if (self.transport_io.write_would_block) return .would_block;
            return .closed;
        };
        // Flush encrypted ciphertext non-blockingly. If the socket returns
        // EAGAIN, `n` plaintext bytes are already sealed inside ztls/transport
        // buffers, so report `.written = n` and mark `pending_flush = true`.
        self.transport_io.write_would_block = false;
        self.tls_writer.interface.flush() catch {
            if (self.transport_io.write_would_block) {
                self.pending_flush = true;
                return .{ .written = n };
            }
            return .closed;
        };
        self.pending_flush = false;
        return .{ .written = n };
    }
};

const Phase = enum { handshake, header, idle_header, body, write };

/// Underlying ciphertext socket `Io.Reader` and `Io.Writer` for `ztls`.
/// Supports blocking-with-deadline mode (for TLS handshake and HTTP/1.1) and
/// non-blocking mode (for multiplexed HTTP/2 over `poll`).
const TlsTransportIo = struct {
    io: Io,
    stream: net.Stream,
    config: server.Config,
    phase: Phase = .handshake,
    deadline: Io.Clock.Timestamp,
    nonblocking: bool = false,
    reader: Io.Reader,
    writer: Io.Writer,
    read_would_block: bool = false,
    write_would_block: bool = false,
    read_error: ?ReadError = null,
    write_error: ?WriteError = null,

    const ReadError = net.Stream.Reader.Error || Io.ConcurrentError || error{Timeout};
    const WriteError = net.Stream.Writer.Error || Io.ConcurrentError || error{Timeout};

    fn init(
        io: Io,
        stream: net.Stream,
        read_buffer: []u8,
        write_buffer: []u8,
        config: server.Config,
        initial_timeout: Io.Clock.Duration,
    ) TlsTransportIo {
        return .{
            .io = io,
            .stream = stream,
            .config = config,
            .phase = .handshake,
            .deadline = deadlineFromNow(io, initial_timeout),
            .reader = .{
                .vtable = &.{ .stream = streamRead, .readVec = readVec },
                .buffer = read_buffer,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = write_buffer,
            },
        };
    }

    fn setDeadline(self: *TlsTransportIo, duration: Io.Clock.Duration) void {
        self.deadline = deadlineFromNow(self.io, duration);
    }

    fn deadlineHooks(self: *TlsTransportIo) transport.Deadlines {
        return .{
            .context = self,
            .begin_header = beginHeader,
            .begin_body = beginBody,
            .begin_write = beginWrite,
        };
    }

    fn beginHeader(context: *anyopaque, keep_alive: bool, buffered: bool) void {
        const self: *TlsTransportIo = @ptrCast(@alignCast(context));
        if (keep_alive and !buffered) {
            self.phase = .idle_header;
            self.deadline = deadlineFromNow(self.io, self.config.keep_alive_idle_timeout);
        } else {
            self.phase = .header;
            self.deadline = deadlineFromNow(self.io, self.config.header_timeout);
        }
    }

    fn beginBody(context: *anyopaque) void {
        const self: *TlsTransportIo = @ptrCast(@alignCast(context));
        self.phase = .body;
        self.deadline = deadlineFromNow(self.io, self.config.body_read_timeout);
    }

    fn beginWrite(context: *anyopaque) void {
        const self: *TlsTransportIo = @ptrCast(@alignCast(context));
        self.phase = .write;
        self.deadline = deadlineFromNow(self.io, self.config.write_timeout);
    }

    fn streamRead(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(reader, &data);
        writer.advance(n);
        return n;
    }

    fn readVec(reader: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self: *TlsTransportIo = @alignCast(@fieldParentPtr("reader", reader));
        var vectors_buffer: [8][]u8 = undefined;
        const vector_count, const data_size = try reader.writableVector(&vectors_buffer, data);
        const vectors = vectors_buffer[0..vector_count];

        const n: usize = if (self.nonblocking) blk: {
            while (true) {
                const rc = posix.system.recvfrom(
                    self.stream.socket.handle,
                    vectors[0].ptr,
                    vectors[0].len,
                    posix.MSG.DONTWAIT,
                    null,
                    null,
                );
                switch (posix.errno(rc)) {
                    .SUCCESS => break :blk @intCast(rc),
                    .INTR => continue,
                    .AGAIN => {
                        self.read_would_block = true;
                        return error.ReadFailed;
                    },
                    else => {
                        self.read_error = error.Unexpected;
                        return error.ReadFailed;
                    },
                }
            }
        } else blk: {
            if (self.deadline.durationFromNow(self.io).raw.nanoseconds <= 0) {
                self.read_error = error.Timeout;
                return error.ReadFailed;
            }
            setSocketTimeout(self.stream.socket.handle, false, self.deadline, self.io) catch {
                self.read_error = error.Unexpected;
                return error.ReadFailed;
            };
            break :blk readSocketBlocking(self.io, self.stream, vectors) catch |err| {
                self.read_error = err;
                return error.ReadFailed;
            };
        };

        if (n == 0) return error.EndOfStream;
        if (self.phase == .idle_header) {
            self.phase = .header;
            self.deadline = deadlineFromNow(self.io, self.config.header_timeout);
        }
        if (n > data_size) {
            reader.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *TlsTransportIo = @alignCast(@fieldParentPtr("writer", writer));
        if (!self.nonblocking) {
            if (self.deadline.durationFromNow(self.io).raw.nanoseconds <= 0) {
                self.write_error = error.Timeout;
                return error.WriteFailed;
            }
            setSocketTimeout(self.stream.socket.handle, true, self.deadline, self.io) catch {
                self.write_error = error.Unexpected;
                return error.WriteFailed;
            };
        }
        const n = writeSocket(self.io, self.stream, writer.buffered(), data, splat, self.nonblocking) catch |err| {
            if (self.nonblocking and err == error.Timeout) {
                self.write_would_block = true;
            } else {
                self.write_error = err;
            }
            return error.WriteFailed;
        };
        return writer.consume(n);
    }
};

fn deadlineFromNow(io: Io, duration: Io.Clock.Duration) Io.Clock.Timestamp {
    return Io.Clock.Timestamp.now(io, .awake).addDuration(duration);
}

fn setSocketTimeout(handle: net.Socket.Handle, write: bool, deadline: Io.Clock.Timestamp, io: Io) !void {
    if (comptime builtin.os.tag == .windows) return;
    const remaining = deadline.durationFromNow(io).raw.nanoseconds;
    const nanos = @max(remaining, @as(i96, 1_000));
    const timeval = posix.timeval{
        .sec = @intCast(@divFloor(nanos, std.time.ns_per_s)),
        .usec = @intCast(@divFloor(@mod(nanos, std.time.ns_per_s), std.time.ns_per_us)),
    };
    const bytes = std.mem.asBytes(&timeval);
    try posix.setsockopt(handle, posix.SOL.SOCKET, if (write) posix.SO.SNDTIMEO else posix.SO.RCVTIMEO, bytes);
}

fn readSocketBlocking(io: Io, stream: net.Stream, vectors: [][]u8) TlsTransportIo.ReadError!usize {
    if (comptime builtin.os.tag == .windows) return io.vtable.netRead(io.userdata, stream.socket.handle, vectors);
    return posix.read(stream.socket.handle, vectors[0]) catch |err| switch (err) {
        error.WouldBlock => error.Timeout,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn writeSocket(
    io: Io,
    stream: net.Stream,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
    nonblocking: bool,
) TlsTransportIo.WriteError!usize {
    if (comptime builtin.os.tag == .windows) return io.vtable.netWrite(io.userdata, stream.socket.handle, header, data, splat);
    var iovecs: [8]posix.iovec_const = undefined;
    var count: usize = 0;
    const add = struct {
        fn add(list: []posix.iovec_const, len: *usize, bytes: []const u8) void {
            if (bytes.len == 0 or len.* == list.len) return;
            list[len.*] = .{ .base = bytes.ptr, .len = bytes.len };
            len.* += 1;
        }
    }.add;
    add(&iovecs, &count, header);
    for (data[0 .. data.len - 1]) |bytes| add(&iovecs, &count, bytes);
    for (0..splat) |_| {
        if (count == iovecs.len) break;
        add(&iovecs, &count, data[data.len - 1]);
    }
    if (count == 0) return 0;
    const msg: posix.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iovecs,
        .iovlen = @intCast(count),
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    const flags: u32 = posix.MSG.NOSIGNAL | (if (nonblocking) @as(u32, posix.MSG.DONTWAIT) else 0);
    while (true) {
        const rc = posix.system.sendmsg(stream.socket.handle, &msg, flags);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {
                if (!nonblocking) try io.checkCancel();
                continue;
            },
            .AGAIN => return error.Timeout,
            .CONNRESET => return error.ConnectionResetByPeer,
            .PIPE, .NOTCONN => return error.SocketUnconnected,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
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
};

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

// ============================================================================
// TLS, ALPN, and explicit HTTP/1.1 fallback integration tests
// ============================================================================

const testing = std.testing;
const test_ca_pem = @embedFile("dunga_test_ca_pem");
const test_server_pem = @embedFile("dunga_test_server_pem");
const test_server_key_pem = @embedFile("dunga_test_server_key_pem");
const test_selfsigned_pem = @embedFile("dunga_test_selfsigned_pem");
const test_selfsigned_key_pem = @embedFile("dunga_test_selfsigned_key_pem");

const TestApp = zoda.app.App(struct {
    dispatches: *std.atomic.Value(usize),
});

fn testTlsRoute(ctx: *TestApp.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    _ = ctx.plugins.dispatches.fetchAdd(1, .acq_rel);
    if (req.isLiteral("hello") and (req.isGet() or req.method == .head)) {
        const name = (try req.getOne("name")) orelse "world";
        try res.setHeader("X-Route", "hello");
        return res.text(200, name);
    }
    if (req.isLiteral("echo") and req.method == .post) {
        try res.setHeader("X-Route", "echo");
        return res.text(200, req.body);
    }
}

const TlsServerRunner = struct {
    fn run(
        allocator: std.mem.Allocator,
        io: Io,
        listener: *net.Server,
        app: *const TestApp,
        config: ServeConfig,
    ) !void {
        return serve(TestApp, allocator, io, listener, app, config);
    }
};

fn loadTestTrustStore() !tls_backend.TrustStore {
    var trust = try tls_backend.TrustStore.init();
    errdefer trust.deinit();
    try trust.addPem(testing.allocator, test_ca_pem);
    return trust;
}

const TestTlsClient = struct {
    io: Io,
    stream: net.Stream,
    in_buf: [tls_backend.input_buffer_len]u8 = undefined,
    out_buf: [tls_backend.output_buffer_len]u8 = undefined,
    reader: net.Stream.Reader = undefined,
    writer: net.Stream.Writer = undefined,
    tls: tls_backend.Connection = undefined,
    connected: bool = false,

    fn connect(
        self: *TestTlsClient,
        io: Io,
        addr: net.IpAddress,
        trust: *const tls_backend.TrustStore,
        alpn: []const []const u8,
    ) !void {
        self.io = io;
        self.stream = try addr.connect(io, .{ .mode = .stream });
        errdefer self.stream.close(io);
        self.reader = self.stream.reader(io, &self.in_buf);
        self.writer = self.stream.writer(io, &self.out_buf);
        self.tls = try tls_backend.client(&self.reader.interface, &self.writer.interface, .{
            .io = io,
            .gpa = testing.allocator,
            .host = "localhost",
            .root_ca = trust,
            .alpn_protocols = alpn,
            .min_version = .tls_1_2,
            .max_version = .tls_1_3,
            .cipher_suites = &tls_backend.config.default_cipher_suites,
        });
        self.connected = true;
    }

    fn deinit(self: *TestTlsClient) void {
        if (self.connected) {
            self.tls.close() catch {};
            self.tls.deinit();
            self.connected = false;
        }
        self.stream.close(self.io);
    }
};

fn sendH2RequestsOverTls(
    allocator: std.mem.Allocator,
    io: Io,
    tls_conn: *tls_backend.Connection,
) !struct { get_status: u16, get_body: []u8, post_status: u16, post_body: []u8 } {
    var clear_in: [16 * 1024]u8 = undefined;
    var clear_out: [16 * 1024]u8 = undefined;
    var tls_reader = tls_conn.reader(&clear_in);
    var tls_writer = tls_conn.writer(&clear_out);

    const ClockCtx = struct {
        io: Io,
        origin_ns: i96,
        fn nowFn(ctx: *anyopaque) dunga.engine.Instant {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const elapsed = Io.Clock.Timestamp.now(self.io, .awake).raw.nanoseconds - self.origin_ns;
            return if (elapsed <= 0) 0 else @intCast(@min(elapsed, std.math.maxInt(u64)));
        }
    };
    var clk: ClockCtx = .{ .io = io, .origin_ns = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds };
    var client_engine = try dunga.http2.Engine.init(allocator, .{
        .role = .client,
        .clock = .{ .ctx = &clk, .now_fn = ClockCtx.nowFn },
    });
    defer client_engine.deinit();

    const s_get = try client_engine.openStream();
    _ = try client_engine.send(.{ .send_headers = .{
        .stream_id = s_get,
        .end_stream = true,
        .fields = &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/hello?name=TLS%20H2" },
            .{ .name = ":authority", .value = "localhost" },
        },
    } });

    const s_post = try client_engine.openStream();
    _ = try client_engine.send(.{ .send_headers = .{
        .stream_id = s_post,
        .end_stream = false,
        .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/echo" },
            .{ .name = ":authority", .value = "localhost" },
        },
    } });
    _ = try client_engine.send(.{ .send_data = .{
        .stream_id = s_post,
        .data = "hello-h2-body",
        .end_stream = true,
    } });

    var get_status: ?u16 = null;
    var post_status: ?u16 = null;
    var get_body: std.ArrayList(u8) = .empty;
    errdefer get_body.deinit(allocator);
    var post_body: std.ArrayList(u8) = .empty;
    errdefer post_body.deinit(allocator);
    var get_done = false;
    var post_done = false;

    while (!get_done or !post_done) {
        var wire_out: [8192]u8 = undefined;
        while (client_engine.hasPendingOutput()) {
            const out = try client_engine.pollOutput(&wire_out);
            if (out.written == 0) break;
            try tls_writer.interface.writeAll(wire_out[0..out.written]);
        }
        try tls_writer.interface.flush();

        var wire_in: [4096]u8 = undefined;
        const n = try tls_reader.interface.readSliceShort(&wire_in);
        if (n == 0) return error.UnexpectedEof;

        var offset: usize = 0;
        while (offset < n) {
            const res = try client_engine.receive(wire_in[offset..n]);
            offset += res.consumed;
            while (client_engine.pollEvent()) |ev| {
                switch (ev) {
                    .headers => |h| {
                        var status_val: ?u16 = null;
                        for (h.fields) |f| {
                            if (std.mem.eql(u8, f.name, ":status")) {
                                status_val = try std.fmt.parseInt(u16, f.value, 10);
                            }
                        }
                        if (h.stream_id == s_get) {
                            if (status_val) |sv| get_status = sv;
                            if (h.end_stream) get_done = true;
                        } else if (h.stream_id == s_post) {
                            if (status_val) |sv| post_status = sv;
                            if (h.end_stream) post_done = true;
                        }
                    },
                    .data => |d| {
                        if (d.stream_id == s_get) {
                            try get_body.appendSlice(allocator, d.bytes);
                            if (d.end_stream) get_done = true;
                        } else if (d.stream_id == s_post) {
                            try post_body.appendSlice(allocator, d.bytes);
                            if (d.end_stream) post_done = true;
                        }
                    },
                    .stream_reset => return error.StreamReset,
                    .closed => return error.ConnectionClosed,
                    else => {},
                }
            }
            if (res.consumed == 0) break;
        }
    }

    return .{
        .get_status = get_status orelse return error.MissingStatus,
        .get_body = try get_body.toOwnedSlice(allocator),
        .post_status = post_status orelse return error.MissingStatus,
        .post_body = try post_body.toOwnedSlice(allocator),
    };
}

fn sendHttp1RequestOverTls(
    allocator: std.mem.Allocator,
    tls_conn: *tls_backend.Connection,
    raw_request: []const u8,
) ![]u8 {
    var clear_in: [8192]u8 = undefined;
    var clear_out: [8192]u8 = undefined;
    var tls_reader = tls_conn.reader(&clear_in);
    var tls_writer = tls_conn.writer(&clear_out);

    try tls_writer.interface.writeAll(raw_request);
    try tls_writer.interface.flush();

    var response: std.ArrayList(u8) = .empty;
    errdefer response.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = tls_reader.interface.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => break,
        };
        if (n == 0) break;
        try response.appendSlice(allocator, buf[0..n]);
        if (std.mem.indexOf(u8, response.items, "\r\n\r\n")) |hdr_end| {
            // If Content-Length is present and we have the full body, return without waiting for EOF.
            const head = response.items[0..hdr_end];
            if (findContentLength(head)) |cl| {
                const body_start = hdr_end + 4;
                if (response.items.len >= body_start + cl) {
                    return response.toOwnedSlice(allocator);
                }
            }
        }
    }
    return response.toOwnedSlice(allocator);
}

fn findContentLength(head: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const prefix = "content-length:";
        if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
            const val = std.mem.trim(u8, line[prefix.len..], " \t");
            return std.fmt.parseInt(usize, val, 10) catch null;
        }
    }
    return null;
}

fn waitUntilActiveZero(io: Io, stats: *const server.Stats) void {
    for (0..200) |_| {
        if (stats.active.load(.acquire) == 0) return;
        Io.sleep(io, .fromMilliseconds(5), .awake) catch return;
    }
}

test "zoda_dunga.serve rejects unsupported protocol, TLS version, timeout, and certificate configs at startup" {
    const io = testing.io;
    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-startup-test" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const valid_pem: CertificateSource = .{ .pem = .{
        .cert_pem = test_server_pem,
        .key_pem = test_server_key_pem,
    } };

    // Neither h2 nor http1_fallback enabled.
    try testing.expectError(error.NoProtocolsEnabled, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = valid_pem },
        .protocols = .{ .http2 = false, .http1_fallback = false },
    }));

    // allow_absent_alpn_http1 without http1_fallback.
    try testing.expectError(error.InvalidProtocolConfig, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = valid_pem },
        .protocols = .{ .http2 = true, .http1_fallback = false, .allow_absent_alpn_http1 = true },
    }));

    // Unsupported TLS versions (TLS 1.0 / 1.1) and inverted range.
    try testing.expectError(error.UnsupportedTlsVersion, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = valid_pem, .min_version = .tls_1_0 },
    }));
    try testing.expectError(error.UnsupportedTlsVersion, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = valid_pem, .min_version = .tls_1_1 },
    }));
    try testing.expectError(error.InvalidTlsVersionRange, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = valid_pem, .min_version = .tls_1_3, .max_version = .tls_1_2 },
    }));

    // Non-positive handshake timeout.
    try testing.expectError(error.InvalidHandshakeTimeout, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{
            .certificate = valid_pem,
            .handshake_timeout = .{ .raw = .fromNanoseconds(0), .clock = .awake },
        },
    }));

    // Invalid certificate PEM, mismatched key, and missing certificate file.
    try testing.expectError(error.InvalidCertificate, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = .{ .pem = .{ .cert_pem = "not a cert", .key_pem = test_server_key_pem } } },
    }));
    try testing.expectError(error.KeyMismatch, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = test_selfsigned_key_pem } } },
    }));
    try testing.expectError(error.FileNotFound, serve(TestApp, testing.allocator, io, &listener, &app, .{
        .tls = .{ .certificate = .{ .files = .{
            .cert_path = "nonexistent-cert.pem",
            .key_path = "nonexistent-key.pem",
        } } },
    }));

    try testing.expectEqual(@as(usize, 0), dispatches.load(.acquire));
}

test "zoda_dunga.serve routes both h2 and explicit http/1.1 on the same TLS listener" {
    const io = testing.io;
    var trust = try loadTestTrustStore();
    defer trust.deinit();

    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-dual-proto" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .pem = .{
                    .cert_pem = test_server_pem,
                    .key_pem = test_server_key_pem,
                } },
            },
            .protocols = .{ .http2 = true, .http1_fallback = true },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    // 1. Client offering both h2 and http/1.1 negotiates h2 (server preference)
    //    and multiplexes GET + POST over the same TLS h2 connection.
    {
        var client: TestTlsClient = undefined;
        try client.connect(io, bound_addr, &trust, &.{ "h2", "http/1.1" });
        defer client.deinit();
        try testing.expectEqualStrings("h2", client.tls.alpn_protocol.?);

        const res = try sendH2RequestsOverTls(testing.allocator, io, &client.tls);
        defer testing.allocator.free(res.get_body);
        defer testing.allocator.free(res.post_body);
        try testing.expectEqual(@as(u16, 200), res.get_status);
        try testing.expectEqualStrings("TLS H2", res.get_body);
        try testing.expectEqual(@as(u16, 200), res.post_status);
        try testing.expectEqualStrings("hello-h2-body", res.post_body);
    }

    // 2. Client offering only http/1.1 negotiates http/1.1 and hits Zoda's HTTP/1.x transport.
    {
        var client: TestTlsClient = undefined;
        try client.connect(io, bound_addr, &trust, &.{"http/1.1"});
        defer client.deinit();
        try testing.expectEqualStrings("http/1.1", client.tls.alpn_protocol.?);

        const raw_resp = try sendHttp1RequestOverTls(
            testing.allocator,
            &client.tls,
            "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 16\r\nConnection: close\r\n\r\nhello-http1-body",
        );
        defer testing.allocator.free(raw_resp);
        try testing.expect(std.mem.startsWith(u8, raw_resp, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.endsWith(u8, raw_resp, "\r\n\r\nhello-http1-body"));
    }

    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 1), tls_stats.alpn_h2.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.alpn_http1.load(.acquire));
    try testing.expectEqual(@as(usize, 3), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
}

test "zoda_dunga.serve rejects http/1.1 when fallback is disabled and rejects unsupported ALPN with zero dispatches" {
    const io = testing.io;
    var trust = try loadTestTrustStore();
    defer trust.deinit();

    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-h2-only" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .pem = .{
                    .cert_pem = test_server_pem,
                    .key_pem = test_server_key_pem,
                } },
            },
            .protocols = .{ .http2 = true, .http1_fallback = false },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    // Client requesting http/1.1 is rejected when http1_fallback is false.
    {
        var client: TestTlsClient = undefined;
        try testing.expectError(
            error.TlsAlertNoApplicationProtocol,
            client.connect(io, bound_addr, &trust, &.{"http/1.1"}),
        );
    }

    // Client requesting unsupported ALPN is rejected.
    {
        var client: TestTlsClient = undefined;
        try testing.expectError(
            error.TlsAlertNoApplicationProtocol,
            client.connect(io, bound_addr, &trust, &.{ "h3", "spdy/3" }),
        );
    }

    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 0), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 2), tls_stats.alpn_unsupported_rejected.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}

test "zoda_dunga.serve fails closed on absent ALPN by default with zero dispatches" {
    const io = testing.io;
    var trust = try loadTestTrustStore();
    defer trust.deinit();

    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-absent-alpn" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .pem = .{
                    .cert_pem = test_server_pem,
                    .key_pem = test_server_key_pem,
                } },
            },
            // Even with http1_fallback enabled, absent ALPN must fail closed by default.
            .protocols = .{ .http2 = true, .http1_fallback = true },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    {
        var client: TestTlsClient = undefined;
        try client.connect(io, bound_addr, &trust, &.{});
        defer client.deinit();
        try testing.expectEqual(@as(?[]const u8, null), client.tls.alpn_protocol);

        // Attempt to send an HTTP/1.1 request; server must close without dispatching.
        const resp = sendHttp1RequestOverTls(
            testing.allocator,
            &client.tls,
            "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n",
        ) catch &.{};
        defer if (resp.len > 0) testing.allocator.free(resp);
        try testing.expectEqual(@as(usize, 0), resp.len);
    }

    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 0), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.alpn_absent_rejected.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}

test "zoda_dunga.serve never reinterprets malformed HTTP/2 traffic as HTTP/1.1" {
    const io = testing.io;
    var trust = try loadTestTrustStore();
    defer trust.deinit();

    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-no-downgrade" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .pem = .{
                    .cert_pem = test_server_pem,
                    .key_pem = test_server_key_pem,
                } },
            },
            .protocols = .{ .http2 = true, .http1_fallback = true },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    {
        var client: TestTlsClient = undefined;
        try client.connect(io, bound_addr, &trust, &.{"h2"});
        defer client.deinit();
        try testing.expectEqualStrings("h2", client.tls.alpn_protocol.?);

        // Send a valid HTTP/1.1 request over an h2-negotiated TLS stream.
        // Dunga must reject the malformed HTTP/2 preface and close; never dispatch as HTTP/1.1.
        const resp = sendHttp1RequestOverTls(
            testing.allocator,
            &client.tls,
            "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n",
        ) catch &.{};
        defer if (resp.len > 0) testing.allocator.free(resp);
        try testing.expect(!std.mem.startsWith(u8, resp, "HTTP/1.1"));
    }

    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 0), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.alpn_h2.load(.acquire));
    try testing.expectEqual(@as(usize, 0), tls_stats.alpn_http1.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}

test "zoda_dunga.serve untrusted certificate fails client verification with zero dispatches and zero leaks" {
    const io = testing.io;
    var trust = try loadTestTrustStore();
    defer trust.deinit();

    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-untrusted-cert" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .pem = .{
                    .cert_pem = test_selfsigned_pem,
                    .key_pem = test_selfsigned_key_pem,
                } },
            },
            .protocols = .{ .http2 = true, .http1_fallback = true },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    {
        var client: TestTlsClient = undefined;
        try testing.expectError(
            error.CertificateIssuerNotFound,
            client.connect(io, bound_addr, &trust, &.{"h2"}),
        );
    }

    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 0), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}

test "zoda_dunga.serve enforces handshake deadline on stalled TCP client with zero leaks" {
    const io = testing.io;
    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-stalled-handshake" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .pem = .{
                    .cert_pem = test_server_pem,
                    .key_pem = test_server_key_pem,
                } },
                .handshake_timeout = .{ .raw = .fromMilliseconds(80), .clock = .awake },
            },
            .protocols = .{ .http2 = true, .http1_fallback = true },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    // Open a raw TCP connection and send nothing (stalled handshake).
    var raw = try bound_addr.connect(io, .{ .mode = .stream });
    defer raw.close(io);

    // Wait for the server to admit the connection, then time out its handshake.
    for (0..200) |_| {
        if (stats.admitted.load(.acquire) >= 1) break;
        Io.sleep(io, .fromMilliseconds(5), .awake) catch break;
    }
    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 0), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.handshakes_timed_out.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.handshakes_failed.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}

test "zoda_dunga.serve loads certificate and key from files and supports http/1.1-only mode" {
    const io = testing.io;
    var trust = try loadTestTrustStore();
    defer trust.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "server.pem", .data = test_server_pem });
    try tmp.dir.writeFile(io, .{ .sub_path = "server-key.pem", .data = test_server_key_pem });

    var dispatches: std.atomic.Value(usize) = .init(0);
    var app = try TestApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tls-http1-only" },
        .plugins = .{ .dispatches = &dispatches },
        .route_fn = testTlsRoute,
    });
    defer app.deinit();

    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const bound_addr = listener.socket.address;

    var stats: server.Stats = .{};
    var tls_stats: TlsStats = .{};
    var server_future = try io.concurrent(TlsServerRunner.run, .{
        testing.allocator,
        io,
        &listener,
        &app,
        ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(200), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .files = .{
                    .cert_path = "server.pem",
                    .key_path = "server-key.pem",
                    .dir = tmp.dir,
                } },
            },
            .protocols = .{ .http2 = false, .http1_fallback = true },
            .tls_stats = &tls_stats,
        },
    });
    defer _ = server_future.cancel(io) catch {};

    // Client offering only h2 is rejected in http/1.1-only mode.
    {
        var client: TestTlsClient = undefined;
        try testing.expectError(
            error.TlsAlertNoApplicationProtocol,
            client.connect(io, bound_addr, &trust, &.{"h2"}),
        );
    }

    // Client offering http/1.1 succeeds.
    {
        var client: TestTlsClient = undefined;
        try client.connect(io, bound_addr, &trust, &.{"http/1.1"});
        defer client.deinit();
        try testing.expectEqualStrings("http/1.1", client.tls.alpn_protocol.?);

        const raw_resp = try sendHttp1RequestOverTls(
            testing.allocator,
            &client.tls,
            "GET /hello?name=FileCert HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        );
        defer testing.allocator.free(raw_resp);
        try testing.expect(std.mem.startsWith(u8, raw_resp, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.endsWith(u8, raw_resp, "\r\n\r\nFileCert"));
    }

    waitUntilActiveZero(io, &stats);
    _ = server_future.cancel(io) catch {};

    try testing.expectEqual(@as(usize, 1), dispatches.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.alpn_http1.load(.acquire));
    try testing.expectEqual(@as(usize, 1), tls_stats.alpn_unsupported_rejected.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
}
