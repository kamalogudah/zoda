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
    ) !void {
        return zoda_dunga.driver.serve(App, allocator, io, listener, app, config);
    }
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
    defer {
        if (gpa.deinit() != .ok) {
            std.debug.print("error: allocator leak detected during dunga-h2 shutdown\n", .{});
            std.process.exit(1);
        }
    }
    const allocator = gpa.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port: u16 = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else 8080;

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
    var server_future = try io.concurrent(ServerRunner.run, .{
        allocator,
        io,
        &listener,
        &app,
        zoda.server.Config{
            .stats = &stats,
            .shutdown_grace_period = .{ .raw = .fromMilliseconds(500), .clock = .awake },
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

    _ = server_future.cancel(io) catch {};

    const active = stats.active.load(.acquire);
    const handlers_active = stats.handlers_active.load(.acquire);
    try stdout_writer.interface.print(
        "shutdown complete: active={d} handlers_active={d} admitted={d} completed={d}\n",
        .{
            active,
            handlers_active,
            stats.admitted.load(.acquire),
            stats.handlers_completed.load(.acquire),
        },
    );
    try stdout_writer.interface.flush();

    if (active != 0 or handlers_active != 0) {
        std.debug.print("error: non-zero active state on shutdown (active={d}, handlers_active={d})\n", .{ active, handlers_active });
        std.process.exit(1);
    }
}
