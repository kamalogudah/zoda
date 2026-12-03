//! Dedicated bounded HTTP/2 TLS server example.
//! `zig build http2-server -Dhttp2=true -- cert.pem key.pem 18443 [max-connections]`
const std = @import("std");
const zoda = @import("zoda");
const h2 = @import("zoda-http2");

const Demo = zoda.app.App(struct {});

fn route(_: *Demo.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isRoot() and req.method == .get) return res.text(200, "zoda production http2 listener");
    if (req.isLiteral("echo") and req.method == .post) return res.text(200, req.body);
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4 or args.len > 5) return error.Usage;
    const port = try std.fmt.parseInt(u16, args[3], 10);
    const max_connections = if (args.len == 5) try std.fmt.parseInt(usize, args[4], 10) else 128;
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
        .{ .max_connections = max_connections },
    );
}
