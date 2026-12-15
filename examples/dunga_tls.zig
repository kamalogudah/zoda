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
    var gpa: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
    defer {
        if (gpa.deinit() != .ok) {
            std.debug.print("error: allocator leak detected during dunga-tls shutdown\n", .{});
            std.process.exit(1);
        }
    }
    const allocator = gpa.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var port: u16 = 8443;
    var cert_path: []const u8 = "../dunga/src/tls/testdata/server.pem";
    var key_path: []const u8 = "../dunga/src/tls/testdata/server-key.pem";
    var http2 = true;
    var http1_fallback = true;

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
    var server_future = try io.concurrent(ServerRunner.run, .{
        allocator,
        io,
        &listener,
        &app,
        zoda_dunga.ServeConfig{
            .server = .{
                .stats = &stats,
                .shutdown_grace_period = .{ .raw = .fromMilliseconds(500), .clock = .awake },
            },
            .tls = .{
                .certificate = .{ .files = .{
                    .cert_path = cert_path,
                    .key_path = key_path,
                } },
            },
            .protocols = .{
                .http2 = http2,
                .http1_fallback = http1_fallback,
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

    _ = server_future.cancel(io) catch {};

    const active = stats.active.load(.acquire);
    const handlers_active = stats.handlers_active.load(.acquire);
    try stdout_writer.interface.print(
        "shutdown complete: active={d} handlers_active={d} admitted={d} completed={d} alpn_h2={d} alpn_http1={d} alpn_absent_rejected={d}\n",
        .{
            active,
            handlers_active,
            stats.admitted.load(.acquire),
            stats.handlers_completed.load(.acquire),
            tls_stats.alpn_h2.load(.acquire),
            tls_stats.alpn_http1.load(.acquire),
            tls_stats.alpn_absent_rejected.load(.acquire),
        },
    );
    try stdout_writer.interface.flush();

    if (active != 0 or handlers_active != 0) {
        std.debug.print("error: non-zero active state on shutdown (active={d}, handlers_active={d})\n", .{ active, handlers_active });
        std.process.exit(1);
    }
}
