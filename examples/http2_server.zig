//! Dedicated bounded HTTP/2 TLS server example.
//! `zig build http2-server -Dhttp2=true -- cert.pem key.pem 18443 [max-connections [handshake-ms initial-ms frame-ms write-ms idle-ms shutdown-ms]]`
//!
//! This is the production listener entrypoint: bounded concurrent connections,
//! ALPN `h2` only, no HTTP/1.1 fallback. The one-connection `http2-probe` is a
//! local smoke test (h2c by default, optional TLS), not this server.
//!
//! Local checks:
//!   curl --http2 --cacert cert.pem https://localhost:18443/
//!   h2load -n 128 -c 8 -m 16 https://localhost:18443/
const std = @import("std");
const zoda = @import("zoda");
const h2 = @import("zoda-http2");

const Demo = zoda.app.App(struct {});

fn milliseconds(value: []const u8) !std.Io.Clock.Duration {
    return .{ .raw = .fromMilliseconds(try std.fmt.parseInt(i64, value, 10)), .clock = .awake };
}

fn route(_: *Demo.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isRoot() and req.method == .get) return res.text(200, "zoda production http2 listener");
    if (req.isLiteral("echo") and req.method == .post) return res.text(200, req.body);
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4 or args.len > 11) return error.Usage;
    const port = try std.fmt.parseInt(u16, args[3], 10);
    const max_connections = if (args.len >= 5) try std.fmt.parseInt(usize, args[4], 10) else 128;
    const app = Demo{
        .response_allocator = allocator,
        .config = .{ .name = "http2-server" },
        .plugins = .{},
        .route_fn = route,
    };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(init.io, .{ .reuse_address = true });
    defer listener.deinit(init.io);
    try h2.serveTls(
        Demo,
        allocator,
        init.io,
        &listener,
        &app,
        args[1],
        args[2],
        .{
            .max_connections = max_connections,
            .handshake_timeout = if (args.len > 5) try milliseconds(args[5]) else .{ .raw = .fromSeconds(10), .clock = .awake },
            .initial_connection_timeout = if (args.len > 6) try milliseconds(args[6]) else .{ .raw = .fromSeconds(10), .clock = .awake },
            .frame_read_timeout = if (args.len > 7) try milliseconds(args[7]) else .{ .raw = .fromSeconds(60), .clock = .awake },
            .response_write_timeout = if (args.len > 8) try milliseconds(args[8]) else .{ .raw = .fromSeconds(10), .clock = .awake },
            .idle_timeout = if (args.len > 9) try milliseconds(args[9]) else .{ .raw = .fromSeconds(30), .clock = .awake },
            .shutdown_grace_period = if (args.len > 10) try milliseconds(args[10]) else .{ .raw = .fromSeconds(10), .clock = .awake },
        },
    );
}
