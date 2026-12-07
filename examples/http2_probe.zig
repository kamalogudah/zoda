//! One-connection HTTP/2 smoke server for the opt-in nghttp2 adapter.
//! Not a production server: it accepts exactly one connection and exits.
//! Cleartext: `zig build http2-probe -Dhttp2=true -- 18972` and
//! `curl --http2-prior-knowledge http://127.0.0.1:18972/`.
//! TLS: `zig build http2-probe -Dhttp2=true -- --tls cert.pem key.pem 18973`;
//! curl with `--http2 --cacert cert.pem https://localhost:18973/`.
//! Use `build-http2-server`/`http2-server` for the bounded production listener.
const std = @import("std");
const zoda = @import("zoda");
const h2 = @import("zoda-http2");

const Plugins = struct {};
const Demo = zoda.app.App(Plugins);

fn route(_: *Demo.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isRoot() and req.method == .get) {
        try res.text(200, "zoda nghttp2 adapter");
        try res.setHeader("Set-Cookie", "first=1");
        try res.setHeader("Set-Cookie", "second=2");
        try res.setHeader("Connection", "close, X-Internal");
        try res.setHeader("X-Internal", "must-not-leak");
        return;
    }
    if (req.isLiteral("echo") and req.method == .post) return res.text(200, req.body);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const use_tls = args.len > 1 and std.mem.eql(u8, args[1], "--tls");
    if (use_tls and args.len < 4) return error.Usage;
    const port_arg: ?[]const u8 = if (use_tls)
        (if (args.len > 4) args[4] else null)
    else if (args.len > 1)
        args[1]
    else
        null;
    const port: u16 = if (port_arg) |arg| try std.fmt.parseInt(u16, arg, 10) else 18972;
    const allocator = std.heap.smp_allocator;
    const app = Demo{
        .response_allocator = allocator,
        .config = .{ .name = "http2-probe" },
        .plugins = .{},
        .route_fn = route,
    };

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const stream = try listener.accept(io);
    defer stream.close(io);

    var input: [8192]u8 = undefined;
    var output: [8192]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    if (use_tls) {
        var adapter = try h2.Adapter(Demo).init(allocator, &app, .default);
        defer adapter.deinit();
        const certificate = try std.mem.concatWithSentinel(allocator, u8, &.{args[2]}, 0);
        defer allocator.free(certificate);
        const private_key = try std.mem.concatWithSentinel(allocator, u8, &.{args[3]}, 0);
        defer allocator.free(private_key);
        try adapter.serveTlsFd(@intCast(stream.socket.handle), certificate, private_key);
    } else {
        try h2.serve(Demo, allocator, &reader.interface, &writer.interface, &app, .default);
    }
}
