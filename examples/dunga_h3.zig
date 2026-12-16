//! Opt-in HTTP/3 over QUIC v1 (UDP) example using `zoda_dunga.serveHttp3`.
//!
//! Build and run with:
//!   zig build run-dunga-h3 -Ddunga-path=../dunga -- --cert ../dunga/src/tls/testdata/server.pem --key ../dunga/src/tls/testdata/server-key.pem
//!
//! Early data (0-RTT) and Alt-Svc advertisement are disabled by default.
//! Handles SIGINT and SIGTERM with graceful shutdown and asserts zero active
//! connections, zero active streams, zero active handlers, and zero allocator
//! leaks on exit.
const std = @import("std");
const builtin = @import("builtin");
const zoda = @import("zoda");
const zoda_dunga = @import("zoda_dunga");

const Io = std.Io;
const posix = std.posix;

var once_counter: std.atomic.Value(usize) = .init(0);

const App = zoda.app.App(struct {});

const ChunkedStream = struct {
    allocator: std.mem.Allocator,
    step: usize = 0,

    fn read(ctx: ?*anyopaque, buf: []u8) anyerror!usize {
        const self: *ChunkedStream = @ptrCast(@alignCast(ctx.?));
        const chunks = [_][]const u8{ "h3-stream-", "chunk-1-", "chunk-2" };
        if (self.step >= chunks.len) return 0;
        const c = chunks[self.step];
        self.step += 1;
        const n = @min(buf.len, c.len);
        @memcpy(buf[0..n], c[0..n]);
        return n;
    }

    fn close(ctx: ?*anyopaque) void {
        const self: *ChunkedStream = @ptrCast(@alignCast(ctx.?));
        self.allocator.destroy(self);
    }
};

fn route(_: *App.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isRoot() and (req.isGet() or req.method == .head)) {
        return res.text(200, "hello from zoda h3");
    }
    if (req.isLiteral("hello") and (req.isGet() or req.method == .head)) {
        const name = (try req.getOne("name")) orelse "world";
        try res.setHeader("X-Route", "hello");
        try res.setHeader("Set-Cookie", "a=1; Path=/");
        try res.setHeader("Set-Cookie", "b=2; Path=/");
        return res.text(200, name);
    }
    if (req.isLiteral("echo") and req.method == .post) {
        try res.setHeader("X-Route", "echo");
        return res.text(200, req.body);
    }
    if (req.isLiteral("once") and req.method == .post) {
        const count = once_counter.fetchAdd(1, .acq_rel) + 1;
        var buf: [64]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "dispatch={d}", .{count});
        return res.text(200, body);
    }
    if (req.onLiteral("status") and (req.isGet() or req.method == .head)) {
        if (req.isLiteral("204")) {
            res.status_code = 204;
            res.handled = true;
            return;
        }
        if (req.isLiteral("304")) {
            res.notModified();
            return;
        }
    }
    if (req.isLiteral("stream") and req.isGet()) {
        const st = try res.allocator.create(ChunkedStream);
        st.* = .{ .allocator = res.allocator };
        try res.streamBody(200, "text/plain", .{
            .context = st,
            .read = ChunkedStream.read,
            .close = ChunkedStream.close,
        });
        return;
    }
}

var stop_requested: std.atomic.Value(bool) = .init(false);

fn handleSignal(_: posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn installSignalHandlers() void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &action, null);
    posix.sigaction(.TERM, &action, null);
}

pub fn main(init: std.process.Init) !void {
    const use_debug_alloc = comptime (builtin.mode == .debug or builtin.mode == .safe);
    var gpa: if (use_debug_alloc) std.heap.DebugAllocator(.{ .thread_safe = true }) else void =
        if (use_debug_alloc) .init else {};
    defer if (use_debug_alloc) {
        if (gpa.deinit() != .ok) {
            std.debug.print("error: allocator leak detected during dunga-h3 shutdown\n", .{});
            std.process.exit(1);
        }
    };
    const allocator = if (use_debug_alloc) gpa.allocator() else std.heap.smp_allocator;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var port: u16 = 8443;
    var cert_path: []const u8 = "../dunga/src/tls/testdata/server.pem";
    var key_path: []const u8 = "../dunga/src/tls/testdata/server-key.pem";
    var max_connections: usize = 64;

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
        } else if (std.mem.eql(u8, args[i], "--max-connections") and i + 1 < args.len) {
            i += 1;
            max_connections = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    var app = try App.init(allocator, .{
        .response_allocator = allocator,
        .config = .{ .name = "dunga-h3" },
        .plugins = .{},
        .route_fn = route,
    });
    defer app.deinit();

    installSignalHandlers();

    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var endpoint = try zoda_dunga.UdpEndpoint.bind(address);
    defer endpoint.deinit();

    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    try stdout_writer.interface.print("listening on https://127.0.0.1:{d} (HTTP/3 over QUIC/UDP)\n", .{endpoint.port()});
    try stdout_writer.interface.flush();

    var stats: zoda.server.Stats = .{};
    var h3_stats: zoda_dunga.H3Stats = .{};

    zoda_dunga.serveHttp3(App, allocator, io, &endpoint, &app, .{
        .server = .{
            .max_connections = max_connections,
            .shutdown_grace_period = .{ .clock = .awake, .raw = .fromMilliseconds(250) },
            .stats = &stats,
        },
        .quic = .{
            .certificate = .{ .files = .{
                .cert_path = cert_path,
                .key_path = key_path,
            } },
            .enable_early_data = false,
            .advertise_alt_svc = false,
            .max_concurrent_connections = max_connections,
            .stop_flag = &stop_requested,
        },
        .h3_stats = &h3_stats,
    }) catch |err| switch (err) {
        error.Canceled => {},
        else => return err,
    };

    const active = stats.active.load(.acquire);
    const streams_active = stats.streams_active.load(.acquire);
    const handlers_active = stats.handlers_active.load(.acquire);
    try stdout_writer.interface.print(
        "shutdown complete: active={d} streams_active={d} handlers_active={d} alpn_h3={d} datagrams_received={d} datagrams_sent={d}\n",
        .{
            active,
            streams_active,
            handlers_active,
            h3_stats.alpn_h3.load(.acquire),
            h3_stats.datagrams_received.load(.acquire),
            h3_stats.datagrams_sent.load(.acquire),
        },
    );
    try stdout_writer.interface.flush();

    if (active != 0 or streams_active != 0 or handlers_active != 0) {
        std.debug.print("error: leaked active resources on shutdown\n", .{});
        std.process.exit(1);
    }
}
