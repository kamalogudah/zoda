//! Opt-in HTTP/3 and QUIC v1 over UDP driver (`zoda_dunga.serveHttp3`).
//!
//! Uses Dunga's native Sans-I/O QUIC v1 stack (`dunga.quic`, AWS-LC
//! `SSL_QUIC_METHOD` via `dunga.tls.quic`) and `dunga.http3.Engine` + QPACK
//! (`dunga.qpack`), reusing Zoda's owned request, dispatch, and response
//! policies (`dunga_http.H3Session`).
//!
//! Design boundaries (Milestone 8):
//! - Separate opt-in UDP driver; Zoda's default HTTP/1.x listener and opt-in
//!   TCP TLS/HTTP/2 listener (`zoda_dunga.serve`) remain completely independent
//!   and available even when UDP is unavailable.
//! - Early data (0-RTT) and `Alt-Svc` advertisement are explicitly disabled
//!   initially (`enable_early_data == false`, `advertise_alt_svc == false`).
//! - Requests with uncertain side effects are never automatically replayed.
//! - Strict TLS 1.3 + ALPN `h3` enforcement via AWS-LC `SSL_QUIC_METHOD`.
const std = @import("std");
const builtin = @import("builtin");
const zoda = @import("zoda");
const dunga = @import("dunga");
const bridge = @import("dunga_http.zig");

const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const server = zoda.server;
const quic = dunga.quic;
const http3 = dunga.http3;
const aws_lc = dunga.tls.aws_lc;

const local_scid_len: usize = 8;

/// Source of the server's X.509 certificate chain (leaf first) and private key
/// in PEM format for QUIC TLS 1.3 (`SSL_QUIC_METHOD`).
pub const H3CertificateSource = union(enum) {
    /// Load PEM certificate chain and private key from files at startup.
    files: struct {
        cert_path: []const u8,
        key_path: []const u8,
        dir: Io.Dir = .cwd(),
    },
    /// Use caller-provided PEM slices directly.
    pem: struct {
        cert_pem: []const u8,
        key_pem: []const u8,
    },
};

/// Explicit QUIC v1 and HTTP/3 transport configuration.
pub const QuicConfig = struct {
    /// Server certificate chain and private key (TLS 1.3 required).
    certificate: H3CertificateSource,
    /// Early data (0-RTT) MUST remain disabled initially. Setting this to `true`
    /// fails startup with `error.EarlyDataUnsupported`.
    enable_early_data: bool = false,
    /// `Alt-Svc` advertisement MUST remain disabled initially. Setting this to
    /// `true` fails startup with `error.AltSvcUnsupported`.
    advertise_alt_svc: bool = false,
    /// Maximum duration allowed for the QUIC/TLS 1.3 handshake to complete.
    /// Defaults to `server.header_timeout`.
    handshake_timeout: ?Io.Clock.Duration = null,
    /// QUIC idle timeout advertised in transport parameters (milliseconds).
    max_idle_timeout_ms: u62 = 30_000,
    /// Connection-level initial receive window (bytes).
    initial_max_data: u62 = 1024 * 1024,
    /// Per-stream initial receive window for locally-initiated bidi streams.
    initial_max_stream_data_bidi_local: u62 = 256 * 1024,
    /// Per-stream initial receive window for peer-initiated bidi request streams.
    initial_max_stream_data_bidi_remote: u62 = 256 * 1024,
    /// Per-stream initial receive window for unidirectional control/QPACK streams.
    initial_max_stream_data_uni: u62 = 64 * 1024,
    /// Maximum concurrent peer-initiated bidirectional request streams.
    initial_max_streams_bidi: u62 = 100,
    /// Maximum concurrent peer-initiated unidirectional streams.
    initial_max_streams_uni: u62 = 16,
    /// Maximum UDP payload size advertised in transport parameters (1200..65527).
    max_udp_payload_size: u62 = 1452,
    /// QPACK dynamic table capacity advertised in HTTP/3 SETTINGS.
    qpack_max_table_capacity: u62 = 4096,
    /// Maximum QPACK blocked streams advertised in HTTP/3 SETTINGS.
    qpack_blocked_streams: u62 = 16,
    /// Maximum concurrent QUIC connections on this UDP endpoint.
    max_concurrent_connections: usize = 64,
    /// Per-connection aggregate memory budget across request arenas & responses.
    max_connection_memory_bytes: usize = 4 * 1024 * 1024,
    /// Maximum responses queued/sending concurrently per connection.
    max_pending_responses: usize = 100,
    /// Pull buffer size per streamed response (`response.BodyStream`).
    response_stream_chunk_bytes: usize = 16 * 1024,
    /// Optional external stop flag checked by the event loop for graceful shutdown.
    stop_flag: ?*const std.atomic.Value(bool) = null,
};

/// Optional numeric observability counters for HTTP/3 and QUIC over UDP.
/// Never logs headers, paths, bodies, or secrets.
pub const H3Stats = struct {
    datagrams_received: std.atomic.Value(usize) = .init(0),
    datagrams_sent: std.atomic.Value(usize) = .init(0),
    datagrams_discarded: std.atomic.Value(usize) = .init(0),
    connections_admitted: std.atomic.Value(usize) = .init(0),
    connections_rejected: std.atomic.Value(usize) = .init(0),
    connections_closed: std.atomic.Value(usize) = .init(0),
    handshakes_succeeded: std.atomic.Value(usize) = .init(0),
    handshakes_failed: std.atomic.Value(usize) = .init(0),
    handshakes_timed_out: std.atomic.Value(usize) = .init(0),
    alpn_h3: std.atomic.Value(usize) = .init(0),
    alpn_rejected: std.atomic.Value(usize) = .init(0),
    packets_retransmitted: std.atomic.Value(usize) = .init(0),
    pto_timeouts: std.atomic.Value(usize) = .init(0),
    streams_reset: std.atomic.Value(usize) = .init(0),
};

/// Configuration for `zoda_dunga.serveHttp3`.
pub const H3ServeConfig = struct {
    server: server.Config = .{},
    quic: QuicConfig,
    h3_stats: ?*H3Stats = null,
};

pub const H3StartupError = error{
    EarlyDataUnsupported,
    AltSvcUnsupported,
    InvalidQuicConfig,
    InvalidHandshakeTimeout,
    InvalidCertificate,
    InvalidPrivateKey,
    UdpBindFailed,
    InvalidArgument,
};

/// Caller-bound non-blocking UDP endpoint for QUIC / HTTP/3.
pub const UdpEndpoint = struct {
    fd: posix.fd_t,
    address: net.IpAddress,

    /// Binds a non-blocking UDP socket to `address` (supporting port 0 for
    /// ephemeral port assignment). Returns `error.UdpBindFailed` if UDP is
    /// unavailable or the address/port cannot be bound.
    pub fn bind(address: net.IpAddress) H3StartupError!UdpEndpoint {
        const family: u32 = switch (address) {
            .ip4 => posix.AF.INET,
            .ip6 => posix.AF.INET6,
        };
        const sock_type: u32 = posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC;
        const fd = std.c.socket(family, sock_type, posix.IPPROTO.UDP);
        if (fd < 0) return error.UdpBindFailed;
        errdefer _ = std.c.close(fd);

        const one: i32 = 1;
        _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &one, @sizeOf(i32));

        switch (address) {
            .ip4 => |ip4| {
                var sa: posix.sockaddr.in = .{
                    .family = posix.AF.INET,
                    .port = std.mem.nativeToBig(u16, ip4.port),
                    .addr = @bitCast(ip4.bytes),
                };
                if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(posix.sockaddr.in)) != 0) return error.UdpBindFailed;
                var bound: posix.sockaddr.in = undefined;
                var bound_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
                if (std.c.getsockname(fd, @ptrCast(&bound), &bound_len) != 0) return error.UdpBindFailed;
                return .{
                    .fd = fd,
                    .address = .{ .ip4 = .{
                        .bytes = @bitCast(bound.addr),
                        .port = std.mem.bigToNative(u16, bound.port),
                    } },
                };
            },
            .ip6 => |ip6| {
                var sa: posix.sockaddr.in6 = .{
                    .family = posix.AF.INET6,
                    .port = std.mem.nativeToBig(u16, ip6.port),
                    .flowinfo = ip6.flow,
                    .addr = ip6.bytes,
                    .scope_id = ip6.interface.index,
                };
                if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(posix.sockaddr.in6)) != 0) return error.UdpBindFailed;
                var bound: posix.sockaddr.in6 = undefined;
                var bound_len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
                if (std.c.getsockname(fd, @ptrCast(&bound), &bound_len) != 0) return error.UdpBindFailed;
                return .{
                    .fd = fd,
                    .address = .{ .ip6 = .{
                        .bytes = bound.addr,
                        .port = std.mem.bigToNative(u16, bound.port),
                        .flow = bound.flowinfo,
                        .interface = .{ .index = bound.scope_id },
                    } },
                };
            },
        }
    }

    pub fn deinit(self: *UdpEndpoint) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn port(self: *const UdpEndpoint) u16 {
        return switch (self.address) {
            .ip4 => |ip4| ip4.port,
            .ip6 => |ip6| ip6.port,
        };
    }
};

const LoadedPem = struct {
    cert_pem: []const u8,
    key_pem: []const u8,
    owned: bool,

    fn deinit(self: *LoadedPem, allocator: std.mem.Allocator) void {
        if (self.owned) {
            allocator.free(self.cert_pem);
            allocator.free(self.key_pem);
        }
    }
};

fn loadCertificatePem(allocator: std.mem.Allocator, io: Io, src: H3CertificateSource) !LoadedPem {
    switch (src) {
        .pem => |p| {
            if (p.cert_pem.len == 0) return error.InvalidCertificate;
            if (p.key_pem.len == 0) return error.InvalidPrivateKey;
            return .{ .cert_pem = p.cert_pem, .key_pem = p.key_pem, .owned = false };
        },
        .files => |f| {
            const cert_bytes = f.dir.readFileAlloc(io, f.cert_path, allocator, .limited(256 * 1024)) catch
                return error.InvalidCertificate;
            errdefer allocator.free(cert_bytes);
            const key_bytes = f.dir.readFileAlloc(io, f.key_path, allocator, .limited(256 * 1024)) catch
                return error.InvalidPrivateKey;
            errdefer allocator.free(key_bytes);
            if (cert_bytes.len == 0) return error.InvalidCertificate;
            if (key_bytes.len == 0) return error.InvalidPrivateKey;
            return .{ .cert_pem = cert_bytes, .key_pem = key_bytes, .owned = true };
        },
    }
}

pub fn validateConfig(config: H3ServeConfig) H3StartupError!void {
    if (config.quic.enable_early_data) return error.EarlyDataUnsupported;
    if (config.quic.advertise_alt_svc) return error.AltSvcUnsupported;
    if (config.quic.max_udp_payload_size < quic.datagram.min_initial_datagram_bytes or
        config.quic.max_udp_payload_size > quic.datagram.absolute_max_udp_payload_size)
    {
        return error.InvalidQuicConfig;
    }
    if (config.quic.initial_max_streams_bidi == 0 or config.quic.initial_max_streams_uni < 3) {
        return error.InvalidQuicConfig;
    }
    if (config.quic.max_concurrent_connections == 0 or
        config.quic.max_pending_responses == 0 or
        config.quic.response_stream_chunk_bytes == 0)
    {
        return error.InvalidQuicConfig;
    }
    if (config.quic.handshake_timeout) |t| {
        if (t.raw.nanoseconds <= 0) return error.InvalidHandshakeTimeout;
    }
}

fn validateTlsCredentials(cert_pem: []const u8, key_pem: []const u8) H3StartupError!void {
    var tp_buf: [256]u8 = undefined;
    const tp: quic.transport_params.TransportParameters = .{};
    const tp_len = tp.encode(.server, &tp_buf) catch return error.InvalidQuicConfig;
    var probe = dunga.tls.quic.Session.initServer(.{
        .cert_chain_pem = cert_pem,
        .private_key_pem = key_pem,
        .alpn_protocols = &.{"h3"},
        .local_transport_params = tp_buf[0..tp_len],
    }) catch |err| return switch (err) {
        error.InvalidCertificate => error.InvalidCertificate,
        error.InvalidPrivateKey => error.InvalidPrivateKey,
        else => error.InvalidQuicConfig,
    };
    probe.deinit();
}

/// Serves HTTP/3 over QUIC v1 on the caller-bound UDP `endpoint`.
///
/// Validates configuration and TLS credentials at startup before processing
/// any datagram. Runs until `io` is canceled or `config.quic.stop_flag` is set,
/// then sends HTTP/3 `GOAWAY` + QUIC `CONNECTION_CLOSE` and drains within
/// `config.server.shutdown_grace_period`.
pub fn serve(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    io: Io,
    endpoint: *UdpEndpoint,
    app: *const AppType,
    config: H3ServeConfig,
) !void {
    try validateConfig(config);
    var pem = try loadCertificatePem(allocator, io, config.quic.certificate);
    defer pem.deinit(allocator);
    try validateTlsCredentials(pem.cert_pem, pem.key_pem);

    var local_stats: server.Stats = .{};
    const stats = config.server.stats orelse &local_stats;
    const max_conns = @min(config.quic.max_concurrent_connections, config.server.max_connections);

    var server_state = ServerState(AppType){
        .allocator = allocator,
        .io = io,
        .fd = endpoint.fd,
        .local_addr = endpoint.address,
        .app = app,
        .config = config,
        .cert_pem = pem.cert_pem,
        .key_pem = pem.key_pem,
        .stats = stats,
        .h3_stats = config.h3_stats,
        .max_conns = @max(@as(usize, 1), max_conns),
    };
    defer server_state.deinit();

    var rx_buf: [4096]u8 = undefined;
    var shutting_down = false;
    var shutdown_deadline_ns: ?u64 = null;

    while (true) {
        const now_ns = monotonicNowNs(io);

        if (!shutting_down) {
            if (isStopRequested(io, config.quic.stop_flag)) {
                shutting_down = true;
                const grace_ns: u64 = if (config.server.shutdown_grace_period.raw.nanoseconds > 0)
                    @intCast(config.server.shutdown_grace_period.raw.nanoseconds)
                else
                    0;
                shutdown_deadline_ns = now_ns +| grace_ns;
                server_state.beginGracefulShutdown(now_ns);
            }
        }

        if (shutting_down) {
            if (server_state.conns.items.len == 0) break;
            if (shutdown_deadline_ns) |dl| {
                if (now_ns >= dl) {
                    server_state.forceCloseAll(now_ns);
                    break;
                }
            }
        }

        // Compute poll timeout from earliest connection/QUIC/HTTP3/shutdown deadline.
        const poll_ms = server_state.computePollTimeoutMs(now_ns, shutdown_deadline_ns);

        var pfd = [1]posix.pollfd{.{
            .fd = endpoint.fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        _ = posix.poll(&pfd, poll_ms) catch {};

        const tick_ns = monotonicNowNs(io);

        // Drain all available inbound UDP datagrams without blocking.
        if ((pfd[0].revents & posix.POLL.IN) != 0) {
            var rx_guard: usize = 0;
            while (rx_guard < 128) : (rx_guard += 1) {
                var src_addr: posix.sockaddr.storage = std.mem.zeroes(posix.sockaddr.storage);
                var src_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
                const rc = std.c.recvfrom(
                    endpoint.fd,
                    &rx_buf,
                    rx_buf.len,
                    0,
                    @ptrCast(&src_addr),
                    &src_len,
                );
                if (rc <= 0) break;
                const dgram = rx_buf[0..@intCast(rc)];
                if (server_state.h3_stats) |hs| _ = hs.datagrams_received.fetchAdd(1, .monotonic);
                server_state.handleDatagram(dgram, src_addr, src_len, tick_ns, shutting_down);
            }
        }

        // Drive timeouts, HTTP/3 dispatch, and outbound packet flushing on all connections.
        server_state.stepAll(tick_ns);
    }

    if (io.checkCancel()) |_| {} else |_| return error.Canceled;
}

/// Sans-I/O single-connection HTTP/3 + QUIC v1 server harness used both by the
/// live UDP driver and by deterministic adverse-network / QPACK / parity tests.
pub fn ServerConnection(comptime AppType: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        quic_conn: quic.connection.Connection,
        h3_engine: http3.Engine,
        h3_session: bridge.H3Session,
        local_scid: [local_scid_len]u8,
        original_dcid: quic.transport_params.ConnectionId,
        peer_scid: quic.transport_params.ConnectionId,
        peer_addr: posix.sockaddr.storage,
        peer_addr_len: posix.socklen_t,
        path_tuple: quic.connection.PathTuple,
        h3_uni_opened: bool = false,
        handshake_recorded: bool = false,
        handshake_confirmed: bool = false,
        handshake_deadline_ns: ?u64 = null,
        body_timeout_ns: ?u64 = null,
        draining: bool = false,
        closed_counted: bool = false,
        // Pending HTTP/3 stream output chunk waiting for QUIC stream send buffer space.
        pending_out_stream_id: ?u62 = null,
        pending_out_buf: [4096]u8 = undefined,
        pending_out_offset: usize = 0,
        pending_out_len: usize = 0,
        pending_out_fin: bool = false,
        // Track streams whose peer RESET_STREAM, STOP_SENDING, or FIN has been forwarded to h3_engine.
        notified_resets: std.AutoHashMapUnmanaged(u62, void) = .empty,
        notified_stops: std.AutoHashMapUnmanaged(u62, void) = .empty,
        finished_recv_streams: std.AutoHashMapUnmanaged(u62, void) = .empty,
        stats: ?*server.Stats = null,
        h3_stats: ?*H3Stats = null,
        handler_budget: ?Io.Clock.Duration = null,
        io: ?Io = null,

        pub fn init(
            allocator: std.mem.Allocator,
            initial_dcid: []const u8,
            peer_scid_bytes: []const u8,
            peer_addr: posix.sockaddr.storage,
            peer_addr_len: posix.socklen_t,
            path_tuple: quic.connection.PathTuple,
            cert_pem: []const u8,
            key_pem: []const u8,
            config: H3ServeConfig,
            stats: ?*server.Stats,
            h3_stats: ?*H3Stats,
            io: ?Io,
            now_ns: u64,
        ) !Self {
            var local_scid: [local_scid_len]u8 = undefined;
            aws_lc.randomBytes(&local_scid) catch return error.CryptoFailed;

            const orig_dcid = quic.transport_params.ConnectionId.init(initial_dcid) catch
                return error.InvalidArgument;
            const peer_scid = quic.transport_params.ConnectionId.init(peer_scid_bytes) catch
                return error.InvalidArgument;
            const local_cid = quic.transport_params.ConnectionId.init(&local_scid) catch unreachable;

            var idle_ms = config.quic.max_idle_timeout_ms;
            if (config.server.keep_alive_idle_timeout.raw.nanoseconds > 0) {
                const cfg_ms: u62 = @intCast(@max(
                    @as(i96, 1),
                    @divTrunc(config.server.keep_alive_idle_timeout.raw.nanoseconds, std.time.ns_per_ms),
                ));
                idle_ms = @min(idle_ms, cfg_ms);
            }

            const local_params: quic.transport_params.TransportParameters = .{
                .original_destination_connection_id = orig_dcid,
                .initial_source_connection_id = local_cid,
                .max_idle_timeout_ms = idle_ms,
                .max_udp_payload_size = config.quic.max_udp_payload_size,
                .initial_max_data = config.quic.initial_max_data,
                .initial_max_stream_data_bidi_local = config.quic.initial_max_stream_data_bidi_local,
                .initial_max_stream_data_bidi_remote = config.quic.initial_max_stream_data_bidi_remote,
                .initial_max_stream_data_uni = config.quic.initial_max_stream_data_uni,
                .initial_max_streams_bidi = config.quic.initial_max_streams_bidi,
                .initial_max_streams_uni = config.quic.initial_max_streams_uni,
            };

            var quic_conn = try quic.connection.Connection.init(allocator, .{
                .role = .server,
                .local_params = local_params,
                .local_initial_cid = local_cid,
                .peer_initial_cid = peer_scid,
                .initial_path = path_tuple,
                .max_active_streams = @intCast(@min(
                    config.quic.initial_max_streams_bidi + config.quic.initial_max_streams_uni + 8,
                    512,
                )),
                .max_connection_recv_buffer_bytes = @intCast(@min(config.quic.initial_max_data, 2 * 1024 * 1024)),
                .max_connection_send_buffer_bytes = @intCast(@min(config.quic.initial_max_data, 2 * 1024 * 1024)),
                .max_stream_recv_buffer_bytes = @intCast(@min(config.quic.initial_max_stream_data_bidi_remote, 512 * 1024)),
                .max_stream_send_buffer_bytes = @intCast(@min(config.quic.initial_max_stream_data_bidi_local, 512 * 1024)),
            });
            errdefer quic_conn.deinit();

            try quic_conn.initTlsServer(.{
                .initial_dcid = initial_dcid,
                .cert_chain_pem = cert_pem,
                .private_key_pem = key_pem,
                .alpn_protocols = &.{"h3"},
            });

            const h3_limits: dunga.engine.Limits = .{
                .max_concurrent_streams = @intCast(@min(config.quic.initial_max_streams_bidi, std.math.maxInt(u32))),
                .max_header_list_bytes = @intCast(@min(config.server.request_limits.header_bytes, std.math.maxInt(u32))),
                .max_output_queue_bytes = 64 * 1024,
                .max_pending_events = 64,
            };
            const max_req_slots: usize = @intCast(@min(config.quic.initial_max_streams_bidi, 64));
            var h3_engine = try http3.Engine.init(allocator, .{
                .role = .server,
                .limits = h3_limits,
                .local_settings = .{
                    .qpack_max_table_capacity = config.quic.qpack_max_table_capacity,
                    .qpack_blocked_streams = config.quic.qpack_blocked_streams,
                    .max_field_section_size = @intCast(@min(config.server.request_limits.header_bytes, std.math.maxInt(u62))),
                },
                .max_request_streams = @max(@as(usize, 1), max_req_slots),
                .now_ns = now_ns,
            });
            errdefer h3_engine.deinit();

            const hs_dur = config.quic.handshake_timeout orelse config.server.header_timeout;
            const hs_deadline: ?u64 = if (hs_dur.raw.nanoseconds > 0)
                now_ns +| @as(u64, @intCast(hs_dur.raw.nanoseconds))
            else
                null;
            const body_timeout_ns: ?u64 = if (config.server.body_read_timeout.raw.nanoseconds > 0)
                @intCast(config.server.body_read_timeout.raw.nanoseconds)
            else
                null;

            const h3_session = bridge.H3Session.init(allocator, .{
                .request_limits = config.server.request_limits,
                .body_limit_rules = config.server.body_limit_rules,
                .on_body_too_large = config.server.on_body_too_large,
                .body_stream = config.server.body_stream,
                .handler_hooks = null,
                .max_concurrent_streams = @intCast(@min(config.quic.initial_max_streams_bidi, std.math.maxInt(u32))),
                .max_pending_responses = config.quic.max_pending_responses,
                .max_connection_memory_bytes = config.quic.max_connection_memory_bytes,
                .response_stream_chunk_bytes = config.quic.response_stream_chunk_bytes,
                .stats = stats,
            });

            return .{
                .allocator = allocator,
                .quic_conn = quic_conn,
                .h3_engine = h3_engine,
                .h3_session = h3_session,
                .local_scid = local_scid,
                .original_dcid = orig_dcid,
                .peer_scid = peer_scid,
                .peer_addr = peer_addr,
                .peer_addr_len = peer_addr_len,
                .path_tuple = path_tuple,
                .handshake_deadline_ns = hs_deadline,
                .body_timeout_ns = body_timeout_ns,
                .stats = stats,
                .h3_stats = h3_stats,
                .handler_budget = config.server.handler_budget,
                .io = io,
            };
        }

        pub fn deinit(self: *Self) void {
            self.h3_session.deinit();
            self.h3_engine.deinit();
            self.quic_conn.deinit();
            self.notified_resets.deinit(self.allocator);
            self.notified_stops.deinit(self.allocator);
            self.finished_recv_streams.deinit(self.allocator);
        }

        pub fn matchesDcid(self: *const Self, dcid: []const u8) bool {
            if (std.mem.eql(u8, &self.local_scid, dcid)) return true;
            if (!self.handshake_confirmed and self.original_dcid.eqlBytes(dcid)) return true;
            return false;
        }

        pub fn isClosed(self: *const Self) bool {
            return self.quic_conn.isClosed();
        }

        /// Processes a raw inbound UDP datagram (potentially containing coalesced
        /// QUIC packets) and feeds decrypted frames into QUIC + HTTP/3.
        pub fn onDatagram(
            self: *Self,
            datagram_bytes: []const u8,
            tuple: quic.connection.PathTuple,
            now_ns: u64,
        ) void {
            const outcome = self.quic_conn.onDatagramReceived(tuple, datagram_bytes, false, now_ns) catch {
                if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                return;
            };
            if (outcome.discarded or outcome.stateless_reset) {
                if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                return;
            }
            if (self.quic_conn.isClosingOrDraining()) return;

            const tls_engine = self.quic_conn.tlsEngine() orelse return;

            var it = quic.packet.DatagramIterator.init(datagram_bytes, .{
                .short_dcid_len = local_scid_len,
                .header_protected = true,
                .require_fixed_bit = true,
            });
            var pkt_offset: usize = 0;
            var pkt_guard: usize = 0;
            while (pkt_guard < 16) : (pkt_guard += 1) {
                const pkt = (it.next() catch break) orelse break;
                const pkt_len = pkt.totalLen();
                if (pkt_offset + pkt_len > datagram_bytes.len) break;
                var pkt_copy: [2048]u8 = undefined;
                if (pkt_len > pkt_copy.len) {
                    pkt_offset += pkt_len;
                    continue;
                }
                @memcpy(pkt_copy[0..pkt_len], datagram_bytes[pkt_offset .. pkt_offset + pkt_len]);
                pkt_offset += pkt_len;

                const level = pkt.encryptionLevel() orelse continue;
                // 0-RTT is explicitly disabled; ignore any 0-RTT packets.
                if (level == .zero_rtt) continue;
                if (!tls_engine.keys.hasReadKeys(level)) continue;

                const pn_offset: usize = switch (pkt) {
                    .initial => |p| blk: {
                        if (p.scid.len <= quic.packet.max_cid_len) {
                            self.peer_scid = quic.transport_params.ConnectionId.init(p.scid) catch self.peer_scid;
                        }
                        break :blk p.pn_offset;
                    },
                    .handshake => |p| p.pn_offset,
                    .short => |p| p.pn_offset,
                    else => continue,
                };

                var pt_buf: [2048]u8 = undefined;
                const unprot = tls_engine.unprotectPacket(
                    level,
                    pkt_copy[0..pkt_len],
                    pn_offset,
                    &pt_buf,
                ) catch continue;

                if (level == .handshake) {
                    // RFC 9000 §8.1: Receiving a valid Handshake packet validates peer address
                    // and allows discarding Initial keys (RFC 9001 §4.9.1).
                    self.quic_conn.markAddressValidated(now_ns);
                    tls_engine.onHandshakePacketReceived();
                    self.quic_conn.discardPacketNumberSpace(.initial, now_ns);
                }

                const space = level.packetNumberSpace();
                var ack_eliciting = false;
                var frames_buf: [128]quic.frame.Frame = undefined;
                var frame_count: usize = 0;

                var f_off: usize = 0;
                var f_guard: usize = 0;
                while (f_off < unprot.plaintext_len and f_guard < 128) : (f_guard += 1) {
                    const dec = quic.frame.decodeAtLevel(pt_buf[f_off..unprot.plaintext_len], level, .{}) catch {
                        self.quic_conn.close(.frame_encoding_error, null, "frame decode error", now_ns);
                        return;
                    };
                    f_off += dec.consumed;
                    switch (dec.frame) {
                        .padding, .ack, .connection_close => {},
                        else => ack_eliciting = true,
                    }
                    if (frame_count < frames_buf.len) {
                        frames_buf[frame_count] = dec.frame;
                        frame_count += 1;
                    }
                }

                const is_new = self.quic_conn.onPacketReceived(space, unprot.packet_number, ack_eliciting, now_ns) catch {
                    self.quic_conn.close(.protocol_violation, null, "packet recv error", now_ns);
                    return;
                };
                if (!is_new) continue;

                for (frames_buf[0..frame_count]) |f| {
                    switch (f) {
                        .padding, .ping => {},
                        .ack => |ack_f| {
                            if (level == .one_rtt) {
                                tls_engine.keys.onAppPacketAcked(ack_f.largest_acknowledged);
                            }
                            _ = self.quic_conn.onAckFrame(space, ack_f, now_ns) catch {
                                self.quic_conn.close(.protocol_violation, null, "invalid ack", now_ns);
                                return;
                            };
                        },
                        .crypto => |cf| {
                            self.quic_conn.onCryptoFrame(level, cf) catch |err| {
                                if (self.h3_stats) |hs| {
                                    _ = hs.handshakes_failed.fetchAdd(1, .monotonic);
                                    if (err == error.AlpnNegotiationFailed) {
                                        _ = hs.alpn_rejected.fetchAdd(1, .monotonic);
                                    }
                                }
                                const terr = self.quic_conn.lastTlsTransportError() orelse
                                    quic.connection.transportErrorFromConnectionError(err) orelse
                                    quic.errors.cryptoError(40);
                                self.quic_conn.close(terr, null, "tls handshake failed", now_ns);
                                return;
                            };
                            self.checkHandshakeComplete(now_ns);
                        },
                        else => {
                            self.quic_conn.onFrame(f) catch |err| {
                                const terr = quic.connection.transportErrorFromConnectionError(err) orelse
                                    .protocol_violation;
                                self.quic_conn.close(terr, null, "frame error", now_ns);
                                return;
                            };
                        },
                    }
                }
            }
        }

        fn checkHandshakeComplete(self: *Self, now_ns: u64) void {
            const tls_engine = self.quic_conn.tlsEngine() orelse return;
            if (!tls_engine.handshake_complete) return;

            if (!self.handshake_recorded) {
                self.handshake_recorded = true;
                self.handshake_deadline_ns = null;
                const alpn = tls_engine.negotiatedAlpn();
                if (alpn == null or !std.mem.eql(u8, alpn.?, "h3")) {
                    if (self.h3_stats) |hs| {
                        _ = hs.alpn_rejected.fetchAdd(1, .monotonic);
                        _ = hs.handshakes_failed.fetchAdd(1, .monotonic);
                    }
                    self.quic_conn.close(quic.errors.cryptoError(120), null, "alpn h3 required", now_ns);
                    return;
                }
                if (self.h3_stats) |hs| {
                    _ = hs.handshakes_succeeded.fetchAdd(1, .monotonic);
                    _ = hs.alpn_h3.fetchAdd(1, .monotonic);
                }
            }

            if (!self.handshake_confirmed) {
                self.handshake_confirmed = true;
                self.quic_conn.setHandshakeConfirmed(true, now_ns);
                self.quic_conn.discardPacketNumberSpace(.handshake, now_ns);
            }

            if (!self.h3_uni_opened) {
                // Open server unidirectional HTTP/3 control (3), QPACK encoder (7),
                // and QPACK decoder (11) streams.
                _ = self.quic_conn.openStream(.uni) catch return;
                _ = self.quic_conn.openStream(.uni) catch return;
                _ = self.quic_conn.openStream(.uni) catch return;
                self.h3_uni_opened = true;
            }
        }

        /// Pumps QUIC streams -> HTTP/3 engine -> Zoda `App` -> HTTP/3 engine -> QUIC streams.
        pub fn driveApplication(self: *Self, app: *const AppType, now_ns: u64) void {
            if (self.quic_conn.isClosingOrDraining()) return;

            // Check handshake timeout.
            if (self.handshake_deadline_ns) |dl| {
                if (now_ns >= dl) {
                    self.handshake_deadline_ns = null;
                    if (self.h3_stats) |hs| _ = hs.handshakes_timed_out.fetchAdd(1, .monotonic);
                    self.quic_conn.close(.no_error, null, "handshake timeout", now_ns);
                    return;
                }
            }

            // Check per-stream body deadlines.
            _ = self.h3_session.expireBodyDeadlines(now_ns);

            if (!self.handshake_confirmed) return;

            // 1. Read incoming QUIC stream data and peer reset/stop notifications into h3_engine.
            var progress = true;
            var loop_guard: usize = 0;
            while (progress and loop_guard < 32) : (loop_guard += 1) {
                progress = false;

                if (self.pumpQuicToH3(now_ns)) progress = true;
                if (self.drainH3Events(now_ns)) progress = true;

                // Dispatch any ready requests through Zoda's App (owned RequestArena, never replayed).
                var dispatched: usize = 0;
                while (self.h3_session.takeReadyDispatch()) |prepared_val| {
                    var prepared = prepared_val;
                    const stream_id = prepared.stream_id;
                    const started = if (self.io) |io_ctx| Io.Clock.Timestamp.now(io_ctx, .awake) else null;
                    if (self.stats) |st| _ = st.handlers_active.fetchAdd(1, .acq_rel);
                    const outcome: bridge.DispatchOutcome = blk: {
                        defer if (self.stats) |st| recordHandlerStats(self.io, st, self.handler_budget, started);
                        defer prepared.deinit();
                        var req = prepared.requestView();
                        const res = app.dispatch(&req);
                        break :blk if (res) |r| .{ .response = r } else |_| .failed;
                    };
                    self.h3_session.completeDispatch(stream_id, outcome);
                    dispatched += 1;
                }
                if (dispatched > 0) progress = true;

                // Pump Zoda session responses & cancels into h3_engine.
                const pump_res = self.h3_session.pumpOutput(&self.h3_engine);
                if (pump_res.made_progress or pump_res.completed_streams > 0) progress = true;

                // Apply any QUIC-level transport actions emitted by h3_engine (RESET_STREAM / STOP_SENDING / CLOSE).
                if (self.drainH3TransportActions(now_ns)) progress = true;

                // Pump h3_engine output streams into QUIC streams.
                if (self.pumpH3ToQuic()) progress = true;
            }

            _ = self.quic_conn.reapClosedStreams();
        }

        fn pumpQuicToH3(self: *Self, now_ns: u64) bool {
            var progressed = false;
            var stream_ids: [128]u62 = undefined;
            var id_count: usize = 0;
            const keys = self.quic_conn.streams.keys();
            for (keys) |sid| {
                if (id_count < stream_ids.len) {
                    stream_ids[id_count] = sid;
                    id_count += 1;
                }
            }

            var buf: [4096]u8 = undefined;
            for (stream_ids[0..id_count]) |sid| {
                const st = self.quic_conn.getStream(sid) orelse continue;

                // Propagate peer RESET_STREAM to HTTP/3 once.
                if (st.peer_reset_error_code) |code| {
                    if (!self.notified_resets.contains(sid)) {
                        self.notified_resets.put(self.allocator, sid, {}) catch {};
                        self.h3_engine.onPeerStreamReset(sid, code) catch {};
                        if (self.h3_stats) |hs| _ = hs.streams_reset.fetchAdd(1, .monotonic);
                        progressed = true;
                    }
                }

                // Propagate peer STOP_SENDING to HTTP/3 once.
                if (st.peer_stop_sending_error_code) |code| {
                    if (!self.notified_stops.contains(sid)) {
                        self.notified_stops.put(self.allocator, sid, {}) catch {};
                        self.h3_engine.onPeerStopSending(sid, code) catch {};
                        if (self.h3_stats) |hs| _ = hs.streams_reset.fetchAdd(1, .monotonic);
                        progressed = true;
                    }
                }

                if (!quic.stream.StreamId.canReceive(sid, .server)) continue;
                if (self.finished_recv_streams.contains(sid)) continue;

                // Drain readable bytes from QUIC stream into h3_engine.
                var read_guard: usize = 0;
                while (read_guard < 16) : (read_guard += 1) {
                    const rd = self.quic_conn.readStream(sid, &buf) catch break;
                    if (rd.bytes_read == 0 and !rd.fin) break;

                    var offset: usize = 0;
                    var feed_guard: usize = 0;
                    while (feed_guard < 32) : (feed_guard += 1) {
                        const rem = buf[offset..rd.bytes_read];
                        const rec = self.h3_engine.receiveStream(sid, rem, rd.fin) catch {
                            _ = self.drainH3TransportActions(now_ns);
                            if (rd.fin) self.finished_recv_streams.put(self.allocator, sid, {}) catch {};
                            return true;
                        };
                        offset += rec.consumed;
                        if (rec.consumed > 0 or rd.fin) progressed = true;
                        if (rec.events_ready > 0) {
                            _ = self.drainH3Events(now_ns);
                        }
                        if (offset >= rd.bytes_read) {
                            if (rd.fin) self.finished_recv_streams.put(self.allocator, sid, {}) catch {};
                            break;
                        }
                        if (rec.consumed == 0) break;
                    }
                    if (rd.fin) break;
                }
            }
            return progressed;
        }

        fn drainH3Events(self: *Self, now_ns: u64) bool {
            var progressed = false;
            const body_dl: ?dunga.engine.Instant = if (self.body_timeout_ns) |dur| now_ns +| dur else null;
            while (self.h3_engine.pollEvent()) |ev| {
                progressed = true;
                self.h3_session.onEvent(&self.h3_engine, ev, body_dl);
            }
            return progressed;
        }

        fn drainH3TransportActions(self: *Self, now_ns: u64) bool {
            var progressed = false;
            while (self.h3_engine.pollTransportAction() catch null) |act| {
                progressed = true;
                switch (act) {
                    .reset_stream => |r| {
                        self.quic_conn.resetStream(r.stream_id, r.error_code) catch {};
                        if (self.h3_stats) |hs| _ = hs.streams_reset.fetchAdd(1, .monotonic);
                    },
                    .stop_sending => |s| {
                        self.quic_conn.stopSending(s.stream_id, s.error_code) catch {};
                    },
                    .close_connection => |c| {
                        self.quic_conn.closeApplication(c.error_code, "h3 connection error", now_ns);
                    },
                }
            }
            return progressed;
        }

        fn pumpH3ToQuic(self: *Self) bool {
            var progressed = false;
            var guard: usize = 0;
            while (guard < 64) : (guard += 1) {
                // Flush any held pending chunk first.
                if (self.pending_out_stream_id) |sid| {
                    const slice = self.pending_out_buf[self.pending_out_offset..self.pending_out_len];
                    const wr = self.quic_conn.writeStream(sid, slice, self.pending_out_fin) catch |err| switch (err) {
                        error.BufferLimitExceeded, error.BudgetExceeded => break,
                        else => {
                            self.pending_out_stream_id = null;
                            self.pending_out_offset = 0;
                            self.pending_out_len = 0;
                            self.pending_out_fin = false;
                            continue;
                        },
                    };
                    self.pending_out_offset += wr.written;
                    if (wr.written > 0 or wr.fin_queued) progressed = true;
                    if (self.pending_out_offset >= self.pending_out_len and (!self.pending_out_fin or wr.fin_queued)) {
                        self.pending_out_stream_id = null;
                        self.pending_out_offset = 0;
                        self.pending_out_len = 0;
                        self.pending_out_fin = false;
                    } else {
                        break;
                    }
                }

                const out = self.h3_engine.pollOutput(&self.pending_out_buf) catch break;
                const sid = out.stream_id orelse break;
                if (out.written == 0 and !out.fin) break;

                self.pending_out_stream_id = sid;
                self.pending_out_offset = 0;
                self.pending_out_len = out.written;
                self.pending_out_fin = out.fin;

                const wr = self.quic_conn.writeStream(sid, self.pending_out_buf[0..out.written], out.fin) catch |err| switch (err) {
                    error.BufferLimitExceeded, error.BudgetExceeded => break,
                    else => {
                        self.pending_out_stream_id = null;
                        self.pending_out_offset = 0;
                        self.pending_out_len = 0;
                        self.pending_out_fin = false;
                        continue;
                    },
                };
                self.pending_out_offset += wr.written;
                if (wr.written > 0 or wr.fin_queued) progressed = true;
                if (self.pending_out_offset >= self.pending_out_len and (!self.pending_out_fin or wr.fin_queued)) {
                    self.pending_out_stream_id = null;
                    self.pending_out_offset = 0;
                    self.pending_out_len = 0;
                    self.pending_out_fin = false;
                } else {
                    break;
                }
            }
            return progressed;
        }

        /// Drives QUIC loss-detection/PTO/idle/closing timers and HTTP/3 timeouts.
        pub fn onTimeout(self: *Self, now_ns: u64) void {
            const out = self.quic_conn.onTimeout(now_ns) catch return;
            if (out.kind == .pto_timeout) {
                if (self.h3_stats) |hs| _ = hs.pto_timeouts.fetchAdd(1, .monotonic);
            }
            if (out.lost_packets > 0) {
                if (self.h3_stats) |hs| _ = hs.packets_retransmitted.fetchAdd(out.lost_packets, .monotonic);
            }
        }

        /// Initiates graceful HTTP/3 GOAWAY drain on this connection.
        pub fn beginDrain(self: *Self) void {
            if (self.draining) return;
            self.draining = true;
            _ = self.h3_engine.send(.{ .goaway = .{ .last_stream_id = 0 } }) catch {};
        }

        /// Returns the earliest monotonic deadline for this connection.
        pub fn nextDeadline(self: *const Self) ?u64 {
            var earliest: ?u64 = self.quic_conn.nextTimeout();
            earliest = dunga.engine.earliestDeadline(earliest, self.handshake_deadline_ns);
            earliest = dunga.engine.earliestDeadline(earliest, self.h3_session.earliestBodyDeadline());
            return earliest;
        }

        /// Emits the next protected UDP datagram for this connection into `out_buf`,
        /// or returns `null` if no packets are ready or congestion/anti-amplification
        /// blocks transmission.
        pub fn pollTransmitDatagram(self: *Self, out_buf: []u8, now_ns: u64) ?usize {
            if (self.quic_conn.isClosed() or self.quic_conn.lifecycleState() == .draining) return null;
            const tls_engine = self.quic_conn.tlsEngine() orelse return null;

            const max_dgram = @min(out_buf.len, @as(usize, @intCast(@min(
                self.quic_conn.config.local_params.max_udp_payload_size,
                1452,
            ))));
            if (max_dgram < 64) return null;

            // Emit packets in encryption-level order: Initial, Handshake, 1-RTT.
            // Coalesce Initial + Handshake when both fit in one datagram.
            var dgram_len: usize = 0;
            var any_ack_eliciting = false;
            const levels = [_]quic.packet.EncryptionLevel{ .initial, .handshake, .one_rtt };

            for (levels) |level| {
                if (!tls_engine.keys.hasWriteKeys(level)) continue;
                const space = level.packetNumberSpace();
                const remaining = max_dgram - dgram_len;
                if (remaining < 64) break;

                // Check anti-amplification & congestion control (allow probe or closing).
                const pto_probes = self.quic_conn.recovery.pto_probes_pending[space.index()];
                const is_closing = self.quic_conn.lifecycleState() == .closing;
                if (!is_closing and pto_probes == 0 and !self.quic_conn.canSendBytes(64, now_ns)) {
                    continue;
                }

                const max_payload = @min(remaining - 48, 1180);
                var payload: [1200]u8 = undefined;
                var pos: usize = 0;
                var sent_pkt: quic.recovery.SentPacket = .{
                    .packet_number = 0,
                    .time_sent_ns = now_ns,
                    .sent_bytes = 0,
                    .ack_eliciting = false,
                    .in_flight = false,
                    .is_probe = pto_probes > 0,
                };

                // 1. ACK frame if due in this space (not when closing).
                if (!is_closing) {
                    if (self.quic_conn.pollAckFrame(space, now_ns, payload[pos..max_payload]) catch null) |ack| {
                        pos += ack.bytes_written;
                        sent_pkt.addFrame(.{ .ack = .{ .largest_acknowledged = ack.largest_acknowledged } }) catch {};
                    }
                }

                // 2. CRYPTO frames at this encryption level.
                if (!is_closing and pos + 16 < max_payload) {
                    var crypto_buf: [1024]u8 = undefined;
                    const cmax = @min(crypto_buf.len, max_payload - pos - 16);
                    if (self.quic_conn.pollCryptoFrame(level, crypto_buf[0..cmax])) |cf| {
                        const enc = quic.frame.encode(.{ .crypto = cf }, payload[pos..max_payload]) catch 0;
                        if (enc > 0) {
                            pos += enc;
                            sent_pkt.ack_eliciting = true;
                            sent_pkt.in_flight = true;
                            sent_pkt.addFrame(.{ .crypto = .{
                                .level = level,
                                .offset = cf.offset,
                                .len = @intCast(cf.data.len),
                            } }) catch {};
                        }
                    }
                }

                // 3. Control & STREAM frames (1-RTT, or CONNECTION_CLOSE in any available space).
                if (level == .one_rtt or is_closing) {
                    var ctrl_guard: usize = 0;
                    while (ctrl_guard < 8 and pos + 32 < max_payload) : (ctrl_guard += 1) {
                        const cf = self.quic_conn.pollControlFrame() orelse break;
                        const enc = quic.frame.encode(cf, payload[pos..max_payload]) catch break;
                        pos += enc;
                        switch (cf) {
                            .connection_close => {},
                            .handshake_done => {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                                sent_pkt.addFrame(.handshake_done) catch {};
                            },
                            .max_data => |v| {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                                sent_pkt.addFrame(.{ .max_data = v }) catch {};
                            },
                            .max_stream_data => |m| {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                                sent_pkt.addFrame(.{ .max_stream_data = .{
                                    .stream_id = m.stream_id,
                                    .maximum_stream_data = m.maximum_stream_data,
                                } }) catch {};
                            },
                            .max_streams => |m| {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                                sent_pkt.addFrame(.{ .max_streams = .{
                                    .kind = m.kind,
                                    .maximum_streams = m.maximum_streams,
                                } }) catch {};
                            },
                            .reset_stream => |r| {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                                sent_pkt.addFrame(.{ .reset_stream = .{
                                    .stream_id = r.stream_id,
                                    .error_code = r.application_error_code,
                                    .final_size = r.final_size,
                                } }) catch {};
                            },
                            .stop_sending => |s| {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                                sent_pkt.addFrame(.{ .stop_sending = .{
                                    .stream_id = s.stream_id,
                                    .error_code = s.application_error_code,
                                } }) catch {};
                            },
                            else => {
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                            },
                        }
                    }

                    // Path frames (PATH_RESPONSE / PATH_CHALLENGE) in 1-RTT.
                    if (level == .one_rtt and !is_closing and pos + 16 < max_payload) {
                        if (self.quic_conn.pollPathFrame()) |pf| {
                            const enc = quic.frame.encode(pf.frame, payload[pos..max_payload]) catch 0;
                            if (enc > 0) {
                                pos += enc;
                                sent_pkt.ack_eliciting = true;
                                sent_pkt.in_flight = true;
                            }
                        }
                    }

                    // STREAM frames in 1-RTT.
                    if (level == .one_rtt and !is_closing) {
                        var stream_guard: usize = 0;
                        while (stream_guard < 4 and pos + 24 < max_payload) : (stream_guard += 1) {
                            var sbuf: [1100]u8 = undefined;
                            const smax = @min(sbuf.len, max_payload - pos - 24);
                            const sf = self.quic_conn.pollStreamFrame(sbuf[0..smax]) orelse break;
                            const enc = quic.frame.encode(.{ .stream = sf }, payload[pos..max_payload]) catch break;
                            pos += enc;
                            sent_pkt.ack_eliciting = true;
                            sent_pkt.in_flight = true;
                            sent_pkt.addFrame(.{ .stream = .{
                                .stream_id = sf.stream_id,
                                .offset = sf.offset,
                                .len = @intCast(sf.data.len),
                                .fin = sf.fin,
                            } }) catch {};
                        }
                    }
                }

                // RFC 9002 §6.2.4: PTO probes MUST be ack-eliciting; append PING if
                // only non-ack-eliciting frames (e.g. ACK) were queued so far.
                if (!sent_pkt.ack_eliciting and pto_probes > 0 and !is_closing and pos < max_payload) {
                    const enc = quic.frame.encode(.ping, payload[pos..max_payload]) catch 0;
                    if (enc > 0) {
                        pos += enc;
                        sent_pkt.ack_eliciting = true;
                        sent_pkt.in_flight = true;
                        sent_pkt.addFrame(.ping) catch {};
                    }
                }

                if (pos == 0) continue;

                // Protect and append packet into out_buf[dgram_len..].
                const pn = tls_engine.keys.allocatePacketNumber(level) catch break;
                const pn_len: u3 = 2;
                const padded_payload_len = @max(pos, 4);
                const encrypted_payload_len = padded_payload_len + quic.crypto.aead_tag_len;
                const pkt_slice = out_buf[dgram_len..max_dgram];

                const header_len = switch (level) {
                    .initial => quic.packet.encodeLongHeader(.{
                        .packet_type = .initial,
                        .dcid = self.peer_scid.slice(),
                        .scid = &self.local_scid,
                        .token = &.{},
                        .payload_len = encrypted_payload_len,
                        .packet_number = pn,
                        .packet_number_len = pn_len,
                    }, pkt_slice) catch break,
                    .handshake => quic.packet.encodeLongHeader(.{
                        .packet_type = .handshake,
                        .dcid = self.peer_scid.slice(),
                        .scid = &self.local_scid,
                        .payload_len = encrypted_payload_len,
                        .packet_number = pn,
                        .packet_number_len = pn_len,
                    }, pkt_slice) catch break,
                    .one_rtt => quic.packet.encodeShortHeader(.{
                        .dcid = self.peer_scid.slice(),
                        .key_phase = tls_engine.keys.key_phase,
                        .packet_number = pn,
                        .packet_number_len = pn_len,
                    }, pkt_slice) catch break,
                    .zero_rtt => unreachable,
                };

                if (header_len + encrypted_payload_len > pkt_slice.len) break;
                @memset(pkt_slice[header_len .. header_len + padded_payload_len], 0);
                @memcpy(pkt_slice[header_len .. header_len + pos], payload[0..pos]);

                const pn_offset = header_len - pn_len;
                const total_pkt_len = tls_engine.protectPacket(
                    level,
                    pkt_slice,
                    pn_offset,
                    pn_len,
                    pn,
                    padded_payload_len,
                ) catch break;

                if (level == .handshake) {
                    tls_engine.onHandshakePacketSent();
                }

                sent_pkt.packet_number = pn;
                sent_pkt.sent_bytes = total_pkt_len;
                self.quic_conn.onPacketSent(space, sent_pkt) catch {};
                if (sent_pkt.ack_eliciting) any_ack_eliciting = true;
                dgram_len += total_pkt_len;

                // Short Header packets cannot be followed by further coalesced packets.
                if (level == .one_rtt) break;
            }

            if (dgram_len == 0) return null;
            self.quic_conn.onDatagramSent(self.path_tuple, dgram_len, any_ack_eliciting, now_ns) catch {};
            return dgram_len;
        }
    };
}

fn ServerState(comptime AppType: type) type {
    return struct {
        const Self = @This();
        const Conn = ServerConnection(AppType);

        allocator: std.mem.Allocator,
        io: Io,
        fd: posix.fd_t,
        local_addr: net.IpAddress,
        app: *const AppType,
        config: H3ServeConfig,
        cert_pem: []const u8,
        key_pem: []const u8,
        stats: *server.Stats,
        h3_stats: ?*H3Stats,
        max_conns: usize,
        conns: std.ArrayList(*Conn) = .empty,

        fn deinit(self: *Self) void {
            for (self.conns.items) |c| {
                self.releaseConnStats(c);
                c.deinit();
                self.allocator.destroy(c);
            }
            self.conns.deinit(self.allocator);
        }

        fn releaseConnStats(self: *Self, c: *Conn) void {
            if (c.closed_counted) return;
            c.closed_counted = true;
            _ = self.stats.active.fetchSub(1, .acq_rel);
            if (self.h3_stats) |hs| _ = hs.connections_closed.fetchAdd(1, .monotonic);
        }

        fn findConn(self: *Self, dcid: []const u8) ?*Conn {
            for (self.conns.items) |c| {
                if (c.matchesDcid(dcid)) return c;
            }
            return null;
        }

        fn handleDatagram(
            self: *Self,
            dgram: []const u8,
            src_addr: posix.sockaddr.storage,
            src_len: posix.socklen_t,
            now_ns: u64,
            shutting_down: bool,
        ) void {
            const dcid = quic.packet.extractDcid(dgram, local_scid_len) catch {
                if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                return;
            };
            const tuple = makePathTuple(self.local_addr, &src_addr);

            if (self.findConn(dcid)) |conn| {
                conn.peer_addr = src_addr;
                conn.peer_addr_len = src_len;
                conn.path_tuple = tuple;
                conn.onDatagram(dgram, tuple, now_ns);
                conn.driveApplication(self.app, now_ns);
                self.flushConn(conn, now_ns);
                return;
            }

            if (shutting_down) {
                if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                return;
            }

            // New connection must begin with a valid QUIC v1 Initial packet (>= 1200 bytes).
            if (dgram.len < quic.datagram.min_initial_datagram_bytes) {
                if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                return;
            }
            var it = quic.packet.DatagramIterator.init(dgram, .{
                .short_dcid_len = local_scid_len,
                .header_protected = true,
                .require_fixed_bit = true,
            });
            const first_pkt = (it.next() catch {
                if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                return;
            }) orelse return;
            const init_pkt = switch (first_pkt) {
                .initial => |p| p,
                else => {
                    if (self.h3_stats) |hs| _ = hs.datagrams_discarded.fetchAdd(1, .monotonic);
                    return;
                },
            };

            if (self.conns.items.len >= self.max_conns or !reserveConnection(self.stats, self.max_conns)) {
                _ = self.stats.rejected.fetchAdd(1, .monotonic);
                if (self.h3_stats) |hs| _ = hs.connections_rejected.fetchAdd(1, .monotonic);
                return;
            }

            const conn = self.allocator.create(Conn) catch {
                _ = self.stats.active.fetchSub(1, .acq_rel);
                return;
            };
            conn.* = Conn.init(
                self.allocator,
                init_pkt.dcid,
                init_pkt.scid,
                src_addr,
                src_len,
                tuple,
                self.cert_pem,
                self.key_pem,
                self.config,
                self.stats,
                self.h3_stats,
                self.io,
                now_ns,
            ) catch {
                self.allocator.destroy(conn);
                _ = self.stats.active.fetchSub(1, .acq_rel);
                if (self.h3_stats) |hs| _ = hs.handshakes_failed.fetchAdd(1, .monotonic);
                return;
            };

            self.conns.append(self.allocator, conn) catch {
                conn.deinit();
                self.allocator.destroy(conn);
                _ = self.stats.active.fetchSub(1, .acq_rel);
                return;
            };
            if (self.h3_stats) |hs| _ = hs.connections_admitted.fetchAdd(1, .monotonic);

            conn.onDatagram(dgram, tuple, now_ns);
            conn.driveApplication(self.app, now_ns);
            self.flushConn(conn, now_ns);
        }

        fn flushConn(self: *Self, conn: *Conn, now_ns: u64) void {
            var tx_buf: [1500]u8 = undefined;
            var guard: usize = 0;
            while (guard < 32) : (guard += 1) {
                const n = conn.pollTransmitDatagram(&tx_buf, now_ns) orelse break;
                const rc = std.c.sendto(
                    self.fd,
                    &tx_buf,
                    n,
                    0,
                    @ptrCast(&conn.peer_addr),
                    conn.peer_addr_len,
                );
                if (rc > 0) {
                    if (self.h3_stats) |hs| _ = hs.datagrams_sent.fetchAdd(1, .monotonic);
                } else {
                    break;
                }
            }
        }

        fn stepAll(self: *Self, now_ns: u64) void {
            var i: usize = 0;
            while (i < self.conns.items.len) {
                const c = self.conns.items[i];
                c.onTimeout(now_ns);
                c.driveApplication(self.app, now_ns);
                self.flushConn(c, now_ns);
                if (c.isClosed()) {
                    self.releaseConnStats(c);
                    c.deinit();
                    self.allocator.destroy(c);
                    _ = self.conns.swapRemove(i);
                    continue;
                }
                i += 1;
            }
        }

        fn beginGracefulShutdown(self: *Self, now_ns: u64) void {
            for (self.conns.items) |c| {
                c.beginDrain();
                c.driveApplication(self.app, now_ns);
                if (c.h3_session.activeStreamCount() == 0) {
                    c.quic_conn.closeApplication(
                        @backingInt(http3.errors.Code.h3_no_error),
                        "server shutdown",
                        now_ns,
                    );
                }
                self.flushConn(c, now_ns);
            }
        }

        fn forceCloseAll(self: *Self, now_ns: u64) void {
            for (self.conns.items) |c| {
                c.quic_conn.closeApplication(
                    @backingInt(http3.errors.Code.h3_no_error),
                    "server shutdown",
                    now_ns,
                );
                self.flushConn(c, now_ns);
            }
        }

        fn computePollTimeoutMs(self: *const Self, now_ns: u64, shutdown_deadline_ns: ?u64) i32 {
            var earliest: ?u64 = shutdown_deadline_ns;
            for (self.conns.items) |c| {
                earliest = dunga.engine.earliestDeadline(earliest, c.nextDeadline());
            }
            const max_wait_ms: i32 = 20;
            const dl = earliest orelse return max_wait_ms;
            if (dl <= now_ns) return 1;
            const diff_ms = (dl - now_ns) / std.time.ns_per_ms;
            if (diff_ms == 0) return 1;
            return @intCast(@min(diff_ms, @as(u64, max_wait_ms)));
        }
    };
}

fn recordHandlerStats(
    io: ?Io,
    stats: *server.Stats,
    budget: ?Io.Clock.Duration,
    started: ?Io.Clock.Timestamp,
) void {
    const elapsed: i96 = if (io != null and started != null)
        started.?.untilNow(io.?).raw.nanoseconds
    else
        0;
    const ns: u64 = if (elapsed < 0) 0 else @intCast(@min(elapsed, std.math.maxInt(u64)));
    _ = stats.handler_nanoseconds_total.fetchAdd(ns, .monotonic);
    _ = stats.handler_nanoseconds_max.fetchMax(ns, .monotonic);
    if (budget) |b| {
        if (elapsed > b.raw.nanoseconds) _ = stats.handlers_over_budget.fetchAdd(1, .monotonic);
    }
    _ = stats.handlers_completed.fetchAdd(1, .monotonic);
    _ = stats.handlers_active.fetchSub(1, .acq_rel);
}

fn reserveConnection(stats: *server.Stats, max_connections: usize) bool {
    var current = stats.active.load(.acquire);
    while (true) {
        if (current >= max_connections) return false;
        if (stats.active.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
            current = observed;
        } else {
            _ = stats.admitted.fetchAdd(1, .monotonic);
            var peak = stats.peak.load(.acquire);
            while (current + 1 > peak) {
                if (stats.peak.cmpxchgWeak(peak, current + 1, .acq_rel, .acquire)) |obs| {
                    peak = obs;
                } else break;
            }
            return true;
        }
    }
}

fn monotonicNowNs(io: Io) u64 {
    const raw = Io.Clock.awake.now(io).nanoseconds;
    return if (raw > 0) @intCast(raw) else 0;
}

fn isStopRequested(io: Io, stop_flag: ?*const std.atomic.Value(bool)) bool {
    if (io.checkCancel()) |_| {} else |_| return true;
    if (stop_flag) |f| {
        if (f.load(.acquire)) return true;
    }
    return false;
}

fn makePathTuple(local: net.IpAddress, remote_storage: *const posix.sockaddr.storage) quic.connection.PathTuple {
    const local_quic: quic.connection.Address = switch (local) {
        .ip4 => |ip4| quic.connection.Address.ipv4(ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3], ip4.port),
        .ip6 => |ip6| quic.connection.Address.ipv6(ip6.bytes, ip6.port),
    };
    const family: u16 = remote_storage.family;
    const remote_quic: quic.connection.Address = if (family == posix.AF.INET) blk: {
        const sa: *const posix.sockaddr.in = @ptrCast(@alignCast(remote_storage));
        const octets: [4]u8 = @bitCast(sa.addr);
        break :blk quic.connection.Address.ipv4(octets[0], octets[1], octets[2], octets[3], std.mem.bigToNative(u16, sa.port));
    } else if (family == posix.AF.INET6) blk: {
        const sa: *const posix.sockaddr.in6 = @ptrCast(@alignCast(remote_storage));
        break :blk quic.connection.Address.ipv6(sa.addr, std.mem.bigToNative(u16, sa.port));
    } else quic.connection.Address.ipv4(127, 0, 0, 1, 0);
    return .{ .local = local_quic, .remote = remote_quic };
}
