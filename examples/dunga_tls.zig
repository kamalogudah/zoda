//! TLS TCP example using `zoda_dunga.serve` with ALPN negotiation (`h2` and
//! explicit `http/1.1` fallback) over Dunga's ztls/AWS-LC backend.
//!
//! Build and run with:
//!   zig build run-dunga-tls -Ddunga-path=../dunga -- --cert ../dunga/src/tls/testdata/server.pem --key ../dunga/src/tls/testdata/server-key.pem
//!
//! Handles SIGINT and SIGTERM with graceful shutdown and asserts zero active
//! connections, zero active handlers, and zero allocator leaks on exit.
const std = @import("std");
const builtin = @import("builtin");
const zoda = @import("zoda");
const zoda_dunga = @import("zoda_dunga");

const Io = std.Io;
const posix = std.posix;

const App = zoda.app.App(struct {});

fn route(_: *App.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isRoot() and (req.isGet() or req.method == .head)) {
        return res.text(200, "hello from zoda");
    }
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

var signal_write_fd: std.atomic.Value(posix.fd_t) = .init(-1);

fn handleSignal(_: posix.SIG) callconv(.c) void {
    const fd = signal_write_fd.swap(-1, .acq_rel);
    if (fd >= 0) {
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.close(fd);
        } else {
            posix.close(fd);
        }
    }
}

fn installSignalPipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
        if (std.os.linux.errno(rc) != .SUCCESS) return error.Unexpected;
    } else {
        return error.Unsupported;
    }
    signal_write_fd.store(fds[1], .release);
    const action: posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &action, null);
    posix.sigaction(.TERM, &action, null);
    return fds;
}

fn closeFd(fd: posix.fd_t) void {
    if (fd < 0) return;
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    } else {
        posix.close(fd);
    }
}

const ServerRunner = struct {
    fn run(
        allocator: std.mem.Allocator,
        io: Io,
        listener: *Io.net.Server,
        app: *const App,
        config: zoda_dunga.ServeConfig,
    ) !void {
        return zoda_dunga.serve(App, allocator, io, listener, app, config);
    }
};

pub fn main(init: std.process.Init) !void {
    const use_debug_alloc = comptime (builtin.mode == .debug or builtin.mode == .safe);
    var gpa: if (use_debug_alloc) std.heap.DebugAllocator(.{ .thread_safe = true }) else void =
        if (use_debug_alloc) .init else {};
    defer if (use_debug_alloc) {
        if (gpa.deinit() != .ok) {
            std.debug.print("error: allocator leak detected during dunga-tls shutdown\n", .{});
            std.process.exit(1);
        }
    };
    const allocator = if (use_debug_alloc) gpa.allocator() else std.heap.smp_allocator;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var port: u16 = 8443;
    var cert_path: []const u8 = "../dunga/src/tls/testdata/server.pem";
    var key_path: []const u8 = "../dunga/src/tls/testdata/server-key.pem";
    var http2 = true;
    var http1_fallback = true;
    var allow_tls12 = false;
    var max_connections: usize = 128;
    var max_requests_per_connection: usize = 100;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--cert") and i + 1 < args.len) {
            i += 1;
            cert_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--key") and i + 1 < args.len) {
            i += 1;
            key_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--h2-only")) {
            http2 = true;
            http1_fallback = false;
        } else if (std.mem.eql(u8, args[i], "--http1-only")) {
            http2 = false;
            http1_fallback = true;
        } else if (std.mem.eql(u8, args[i], "--allow-tls12")) {
            allow_tls12 = true;
        } else if (std.mem.eql(u8, args[i], "--max-connections") and i + 1 < args.len) {
            i += 1;
            max_connections = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--max-requests-per-connection") and i + 1 < args.len) {
            i += 1;
            max_requests_per_connection = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    var app = try App.init(allocator, .{
        .response_allocator = allocator,
        .config = .{ .name = "dunga-tls" },
        .plugins = .{},
        .route_fn = route,
    });
    defer app.deinit();

    const sig_fds = try installSignalPipe();
    defer {
        const remaining = signal_write_fd.swap(-1, .acq_rel);
        closeFd(remaining);
        closeFd(sig_fds[0]);
    }

    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    try stdout_writer.interface.print("listening on https://127.0.0.1:{d}\n", .{listener.socket.address.getPort()});
    try stdout_writer.interface.flush();

    var stats: zoda.server.Stats = .{};
    var tls_stats: zoda_dunga.TlsStats = .{};
    var h2_stats: zoda_dunga.H2Stats = .{};
    var server_future = try io.concurrent(ServerRunner.run, .{
        allocator,
        io,
        &listener,
        &app,
        zoda_dunga.ServeConfig{
            .server = .{
                .max_connections = max_connections,
                .max_requests_per_connection = max_requests_per_connection,
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(500), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .files = .{
                    .cert_path = cert_path,
                    .key_path = key_path,
                } },
                .min_version = if (allow_tls12) .tls_1_2 else .tls_1_3,
                .max_version = .tls_1_3,
            },
            .protocols = .{
                .http2 = http2,
                .http1_fallback = http1_fallback,
            },
            .driver_options = .{
                .h2_stats = &h2_stats,
            },
            .tls_stats = &tls_stats,
        },
    });

    while (true) {
        var poll_fds = [_]posix.pollfd{
            .{ .fd = sig_fds[0], .events = posix.POLL.IN, .revents = 0 },
        };
        const rc = posix.system.poll(&poll_fds, 1, -1);
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc > 0) break,
            .INTR => continue,
            else => break,
        }
    }

    const shutdown_started = Io.Clock.Timestamp.now(io, .awake);
    _ = server_future.cancel(io) catch {};
    const shutdown_elapsed_ns = shutdown_started.untilNow(io).raw.nanoseconds;
    const shutdown_ms: u64 = if (shutdown_elapsed_ns < 0) 0 else @intCast(@divTrunc(shutdown_elapsed_ns, std.time.ns_per_ms));

    const active = stats.active.load(.acquire);
    const streams_active = stats.streams_active.load(.acquire);
    const handlers_active = stats.handlers_active.load(.acquire);
    // Canary summary: strictly numeric counters — never logs headers, paths, or bodies.
    try stdout_writer.interface.print(
        "shutdown complete: active={d} handlers_active={d} streams_active={d} streams_peak={d} streams_total={d} admitted={d} rejected={d} completed={d} alpn_h2={d} alpn_http1={d} alpn_absent_rejected={d} alpn_unsupported_rejected={d} hs_ok={d} hs_err={d} hs_timeout={d} h2_timeout_hdr={d} h2_timeout_body={d} h2_timeout_write={d} h2_timeout_idle={d} h2_rst_rx={d} h2_rst_tx={d} h2_proto_err={d} h2_q_bp={d} h2_q_peak={d} h2_pending_peak={d} h2_mem_rej={d} shutdown_ms={d}\n",
        .{
            active,
            handlers_active,
            streams_active,
            stats.streams_peak.load(.acquire),
            stats.streams_total.load(.acquire),
            stats.admitted.load(.acquire),
            stats.rejected.load(.acquire),
            stats.handlers_completed.load(.acquire),
            tls_stats.alpn_h2.load(.acquire),
            tls_stats.alpn_http1.load(.acquire),
            tls_stats.alpn_absent_rejected.load(.acquire),
            tls_stats.alpn_unsupported_rejected.load(.acquire),
            tls_stats.handshakes_succeeded.load(.acquire),
            tls_stats.handshakes_failed.load(.acquire),
            tls_stats.handshakes_timed_out.load(.acquire),
            h2_stats.timeouts_header.load(.acquire),
            h2_stats.timeouts_body.load(.acquire),
            h2_stats.timeouts_write.load(.acquire),
            h2_stats.timeouts_idle.load(.acquire),
            h2_stats.stream_resets_received.load(.acquire),
            h2_stats.stream_resets_sent.load(.acquire),
            h2_stats.protocol_errors.load(.acquire),
            h2_stats.output_queue_backpressure.load(.acquire),
            h2_stats.output_queue_bytes_peak.load(.acquire),
            h2_stats.pending_responses_peak.load(.acquire),
            h2_stats.memory_limit_rejections.load(.acquire),
            shutdown_ms,
        },
    );
    try stdout_writer.interface.flush();

    if (active != 0 or handlers_active != 0 or streams_active != 0) {
        std.debug.print("error: non-zero active state on shutdown (active={d}, handlers_active={d}, streams_active={d})\n", .{ active, handlers_active, streams_active });
        std.process.exit(1);
    }
}
