//! Provider-neutral TLS server configuration with an OpenSSL-backed runtime.
const std = @import("std");

pub const Config = struct {
    certificate_file: []const u8,
    private_key_file: []const u8,
};

pub const Context = struct {
    handle: *anyopaque,

    pub fn init(allocator: std.mem.Allocator, config: Config) !Context {
        if (config.certificate_file.len == 0 or config.private_key_file.len == 0)
            return error.InvalidTlsConfiguration;
        const certificate = try allocator.allocSentinel(u8, config.certificate_file.len, 0);
        defer allocator.free(certificate);
        @memcpy(certificate, config.certificate_file);
        const private_key = try allocator.allocSentinel(u8, config.private_key_file.len, 0);
        defer allocator.free(private_key);
        @memcpy(private_key, config.private_key_file);
        if (std.mem.indexOfScalar(u8, config.certificate_file, 0) != null or
            std.mem.indexOfScalar(u8, config.private_key_file, 0) != null)
            return error.InvalidTlsConfiguration;
        const handle = zoda_tls_context_create(certificate.ptr, private_key.ptr) orelse
            return error.InvalidTlsConfiguration;
        return .{ .handle = handle };
    }

    pub fn deinit(self: *Context) void {
        zoda_tls_context_destroy(self.handle);
        self.* = undefined;
    }

    pub fn connection(self: Context, socket_fd: c_int) !Connection {
        const handle = zoda_tls_connection_create(self.handle, socket_fd) orelse
            return error.TlsFailure;
        return .{ .handle = handle };
    }
};

pub const Connection = struct {
    handle: *anyopaque,

    pub fn handshake(self: Connection, socket_fd: c_int, timeout_ns: u64) !void {
        if (zoda_tls_handshake(self.handle, socket_fd, timeout_ns) != 0)
            return error.TlsHandshakeFailed;
    }

    pub fn read(self: Connection, socket_fd: c_int, buffer: []u8, timeout_ns: u64) !usize {
        const count = zoda_tls_read(self.handle, socket_fd, buffer.ptr, buffer.len, timeout_ns);
        if (count < 0) return error.TlsFailure;
        return @intCast(count);
    }

    pub fn write(self: Connection, socket_fd: c_int, buffer: []const u8, timeout_ns: u64) !usize {
        const count = zoda_tls_write(self.handle, socket_fd, buffer.ptr, buffer.len, timeout_ns);
        if (count < 0) return error.TlsFailure;
        return @intCast(count);
    }

    pub fn deinit(self: *Connection) void {
        zoda_tls_connection_destroy(self.handle);
        self.* = undefined;
    }
};

extern "c" fn zoda_tls_context_create(certificate: [*:0]const u8, private_key: [*:0]const u8) ?*anyopaque;
extern "c" fn zoda_tls_context_destroy(context: *anyopaque) void;
extern "c" fn zoda_tls_connection_create(context: *anyopaque, socket_fd: c_int) ?*anyopaque;
extern "c" fn zoda_tls_handshake(connection: *anyopaque, socket_fd: c_int, timeout_ns: u64) c_int;
extern "c" fn zoda_tls_read(connection: *anyopaque, socket_fd: c_int, buffer: [*]u8, length: usize, timeout_ns: u64) c_int;
extern "c" fn zoda_tls_write(connection: *anyopaque, socket_fd: c_int, buffer: [*]const u8, length: usize, timeout_ns: u64) c_int;
extern "c" fn zoda_tls_connection_destroy(connection: *anyopaque) void;

test "TLS config rejects empty and NUL-containing certificate paths" {
    try std.testing.expectError(error.InvalidTlsConfiguration, Context.init(std.testing.allocator, .{
        .certificate_file = "",
        .private_key_file = "key.pem",
    }));
    try std.testing.expectError(error.InvalidTlsConfiguration, Context.init(std.testing.allocator, .{
        .certificate_file = "cert\x00.pem",
        .private_key_file = "key.pem",
    }));
}

test "TLS context loads a matching certificate and rejects a mismatched private key" {
    const options = @import("tls_test_options");
    var context = try Context.init(std.testing.allocator, .{
        .certificate_file = options.certificate_file,
        .private_key_file = options.private_key_file,
    });
    context.deinit();

    try std.testing.expectError(error.InvalidTlsConfiguration, Context.init(std.testing.allocator, .{
        .certificate_file = options.certificate_file,
        .private_key_file = options.mismatched_key_file,
    }));
}
