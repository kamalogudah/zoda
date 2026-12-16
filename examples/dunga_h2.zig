//! Loopback-only prior-knowledge HTTP/2 (h2c) example using Zoda and Dunga.
//!
//! Build and run with:
//!   zig build run-dunga-h2 -Ddunga-path=../dunga
//!
//! Binds strictly to 127.0.0.1:8080 (or an optional loopback port argument).
//! Excludes HTTP/1.1 Upgrade and stays separate from Zoda's HTTP/1.x listener.
//! Handles SIGINT and SIGTERM with graceful GOAWAY + drain shutdown and checks
//! for zero active handlers, connections, and allocator leaks on exit.
const std = @import("std");
const builtin = @import("builtin");
const zoda = @import("zoda");
const zoda_dunga = @import("zoda_dunga");

const Io = std.Io;
const posix = std.posix;

const App = zoda.app.App(struct {});

fn route(_: *App.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isLiteral("hello") and (req.isGet() or req.method == .head)) {
        const name = (try req.getOne("name")) orelse "world";
        try res.setHeader("X-Route", "hello");
        return res.text(200, name);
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
        config: zoda.server.Config,
        options: zoda_dunga.driver.DriverOptions,
    ) !void {
        return zoda_dunga.driver.serveWithOptions(App, allocator, io, listener, app, config, options);
    }
};

pub fn main(init: std.process.Init) !void {
    const use_debug_alloc = comptime (builtin.mode == .debug or builtin.mode == .safe);
    var gpa: if (use_debug_alloc) std.heap.DebugAllocator(.{ .thread_safe = true }) else void =
        if (use_debug_alloc) .init else {};
    defer if (use_debug_alloc) {
        if (gpa.deinit() != .ok) {
            std.debug.print("error: allocator leak detected during dunga-h2 shutdown\n", .{});
            std.process.exit(1);
        }
    };
    const allocator = if (use_debug_alloc) gpa.allocator() else std.heap.smp_allocator;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var port: u16 = 8080;
    var max_connections: usize = 128;
    var max_requests_per_connection: usize = 100;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--max-connections") and i + 1 < args.len) {
            i += 1;
            max_connections = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--max-requests-per-connection") and i + 1 < args.len) {
            i += 1;
            max_requests_per_connection = try std.fmt.parseInt(usize, args[i], 10);
        } else if (i == 1) {
            port = try std.fmt.parseInt(u16, args[i], 10);
        }
    }

    var app = try App.init(allocator, .{
        .response_allocator = allocator,
        .config = .{ .name = "dunga-h2" },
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
    try stdout_writer.interface.print("listening on h2c://127.0.0.1:{d}\n", .{listener.socket.address.getPort()});
    try stdout_writer.interface.flush();

    var stats: zoda.server.Stats = .{};
    var h2_stats: zoda_dunga.H2Stats = .{};
    var server_future = try io.concurrent(ServerRunner.run, .{
        allocator,
        io,
        &listener,
        &app,
        zoda.server.Config{
            .max_connections = max_connections,
            .max_requests_per_connection = max_requests_per_connection,
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(500), .clock = .awake },
        },
        zoda_dunga.driver.DriverOptions{
            .h2_stats = &h2_stats,
        },
    });

    // Block until SIGINT or SIGTERM closes the write end of the signal pipe.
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
    try stdout_writer.interface.print(
        "shutdown complete: active={d} handlers_active={d} streams_active={d} streams_peak={d} streams_total={d} admitted={d} rejected={d} completed={d} h2_timeout_hdr={d} h2_timeout_body={d} h2_timeout_write={d} h2_timeout_idle={d} h2_rst_rx={d} h2_rst_tx={d} h2_proto_err={d} h2_q_bp={d} h2_q_peak={d} h2_pending_peak={d} h2_mem_rej={d} shutdown_ms={d}\n",
        .{
            active,
            handlers_active,
            streams_active,
            stats.streams_peak.load(.acquire),
            stats.streams_total.load(.acquire),
            stats.admitted.load(.acquire),
            stats.rejected.load(.acquire),
            stats.handlers_completed.load(.acquire),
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
