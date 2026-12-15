//! Experimental bridge for complete, headers-only HTTP/2 requests.
const std = @import("std");
const zoda = @import("zoda");
pub const dunga = @import("dunga");
pub const driver = @import("dunga_h2_driver.zig");
const Engine = dunga.http2.Engine;
const Field = dunga.engine.Field;
const message = dunga.http.message;
const eql = std.mem.eql;

pub const HandleOptions = struct {
    limits: zoda.request.Limits = .default,
    handler_hooks: ?zoda.transport.HandlerHooks = null,
};

fn methodOf(raw: []const u8) !zoda.request.Method {
    inline for (@typeInfo(zoda.request.Method).@"enum".field_names) |field| {
        var buf: [field.len]u8 = undefined;
        if (eql(u8, raw, std.ascii.upperString(&buf, field))) return @field(zoda.request.Method, field);
    }
    return error.UnsupportedMethod;
}

/// Handle a borrowed HEADERS event before polling again. On error the driver
/// must reset the stream or close the connection. Never replay the route.
pub fn handle(allocator: std.mem.Allocator, app: anytype, server: *Engine, event: dunga.engine.HeadersEvent, limits: zoda.request.Limits) !void {
    return handleWithOptions(allocator, app, server, event, .{ .limits = limits });
}

/// Same as `handle`, with optional handler lifecycle hooks for runtime stats.
pub fn handleWithOptions(allocator: std.mem.Allocator, app: anytype, server: *Engine, event: dunga.engine.HeadersEvent, options: HandleOptions) !void {
    const limits = options.limits;
    if (!event.end_stream or event.is_trailers) return error.UnsupportedRequest;
    const head = try message.validateRequestFields(event.fields);
    if (head.is_connect or (head.content_length orelse 0) != 0) return error.UnsupportedRequest;
    const method = try methodOf(head.method);
    var storage = try zoda.request.parseOriginForm(allocator, limits, head.path orelse return error.InvalidMessage);
    defer storage.deinit();
    const arena = storage.allocator();
    const headers = try arena.alloc(zoda.request.Header, @min(limits.max_headers, event.fields.len));
    var count: usize = 0;
    var host = head.authority;
    for (event.fields) |field| {
        if (field.name[0] == ':') continue;
        if (eql(u8, field.name, "host")) {
            host = field.value;
            continue;
        }
        if (count == headers.len) return error.TooManyHeaders;
        headers[count] = .{ .name = field.name, .value = field.value };
        count += 1;
    }
    if (count == headers.len) return error.TooManyHeaders;
    headers[count] = .{ .name = "host", .value = host orelse return error.MissingHost };
    try storage.copyHeaders(headers[0 .. count + 1]);
    var req = storage.requestView(method);
    var res = blk: {
        if (options.handler_hooks) |hooks| {
            hooks.begin(hooks.context);
            defer hooks.end(hooks.context);
            break :blk try app.dispatch(&req);
        }
        break :blk try app.dispatch(&req);
    };
    defer res.deinit();
    if (res.stream != null or res.status_code < 200) return error.UnsupportedResponse;

    var fields: std.ArrayList(Field) = .empty;
    try fields.append(arena, .{ .name = ":status", .value = try std.fmt.allocPrint(arena, "{d}", .{res.status_code}) });
    var has_type = false;
    for (res.headers[0..res.header_count]) |h| {
        const name = try std.ascii.allocLowerString(arena, h.name);
        if (message.isConnectionSpecificHeader(name) or eql(u8, name, "content-length") or eql(u8, name, "te")) return error.UnsupportedResponse;
        if (eql(u8, name, "content-type")) has_type = true;
        try fields.append(arena, .{ .name = name, .value = h.value });
    }
    if (!has_type and res.content_type.len != 0) try fields.append(arena, .{ .name = "content-type", .value = res.content_type });
    _ = try message.validateResponseFields(fields.items);
    const done = message.responseHasNoContent(res.status_code, head.is_head) or res.status_code == 205 or res.body.len == 0;
    _ = try server.send(.{ .send_headers = .{ .stream_id = event.stream_id, .fields = fields.items, .end_stream = done } });
    if (!done) {
        const sent = try server.send(.{ .send_data = .{ .stream_id = event.stream_id, .data = res.body, .end_stream = true } });
        if (sent.accepted_bytes != res.body.len) return error.PartialResponse;
    }
}

const testing = std.testing;
const App = zoda.app.App(struct {});

fn route(_: *App.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.segments.len != 1 or !eql(u8, req.segments[0], "hello")) return;
    try testing.expectEqualStrings("example.com", (try req.getHeaderOne("host")).?);
    try testing.expectEqualStrings("test", (try req.getHeaderOne("x-client")).?);
    try res.setHeader("X-Route", "hello");
    try res.text(200, req.query[0].value);
}

// Use one byte per read so each borrowed event is handled before the next read.
fn transfer(src: *Engine, dst: *Engine, app: ?*const App, expected: ?u16, id: u62, body: []const u8) !void {
    var wire: [1]u8 = undefined;
    var got_headers = false;
    var ended = false;
    var offset: usize = 0;
    while (src.hasPendingOutput()) {
        try testing.expectEqual(1, (try src.pollOutput(&wire)).written);
        try testing.expectEqual(1, (try dst.receive(&wire)).consumed);
        while (dst.pollEvent()) |event| switch (event) {
            .headers => |h| {
                try testing.expectEqual(id, h.stream_id);
                if (app) |a| {
                    try handle(testing.allocator, a, dst, h, .default);
                } else {
                    const response = try message.validateResponseFields(h.fields);
                    try testing.expectEqual(expected.?, response.status);
                    if (response.status == 200) {
                        for (h.fields) |f| {
                            if (eql(u8, f.name, "x-route") and eql(u8, f.value, "hello")) break;
                        } else return error.MissingRouteHeader;
                    }
                    got_headers = true;
                    ended = h.end_stream;
                }
            },
            .data => |d| {
                try testing.expect(got_headers and !ended);
                try testing.expectEqual(id, d.stream_id);
                try testing.expect(offset + d.bytes.len <= body.len);
                try testing.expectEqualStrings(body[offset..][0..d.bytes.len], d.bytes);
                offset += d.bytes.len;
                ended = d.end_stream;
            },
            .ready, .peer_settings_applied => {},
            else => return error.UnexpectedEvent,
        };
    }
    if (expected != null) {
        try testing.expect(got_headers and ended);
        try testing.expectEqual(body.len, offset);
    }
}

test "Dunga HTTP/2 round trip through Zoda on successive streams" {
    var app = try App.init(testing.allocator, .{ .response_allocator = testing.allocator, .plugins = .{}, .route_fn = route });
    defer app.deinit();
    var clock = dunga.engine.FakeClock.init(1000);
    var client = try Engine.init(testing.allocator, .{ .role = .client, .clock = clock.clock() });
    defer client.deinit();
    var server = try Engine.init(testing.allocator, .{ .role = .server, .clock = clock.clock() });
    defer server.deinit();
    try transfer(&client, &server, null, null, 0, "");
    try transfer(&server, &client, null, null, 0, "");
    try transfer(&client, &server, null, null, 0, "");
    const Case = struct { method: []const u8, path: []const u8, status: u16, body: []const u8 };
    for ([_]Case{
        .{ .method = "GET", .path = "/hello?name=Zone%2001", .status = 200, .body = "Zone 01" },
        .{ .method = "HEAD", .path = "/hello?name=Zone%2001", .status = 200, .body = "" },
        .{ .method = "GET", .path = "/missing", .status = 404, .body = "Not Found" },
    }) |case| {
        const id = try client.openStream();
        _ = try client.send(.{ .send_headers = .{ .stream_id = id, .end_stream = true, .fields = &.{
            .{ .name = ":method", .value = case.method },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = case.path },
            .{ .name = ":authority", .value = "example.com" },
            .{ .name = "x-client", .value = "test" },
        } } });
        try transfer(&client, &server, &app, null, id, "");
        try transfer(&server, &client, null, case.status, id, case.body);
    }
}

test "reject incomplete or ambiguous requests before dispatch" {
    var app = try App.init(testing.allocator, .{ .response_allocator = testing.allocator, .plugins = .{}, .route_fn = route });
    defer app.deinit();
    var clock = dunga.engine.FakeClock.init(1000);
    var server = try Engine.init(testing.allocator, .{ .role = .server, .clock = clock.clock() });
    defer server.deinit();
    var event = dunga.engine.HeadersEvent{ .stream_id = 1, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/" },
        .{ .name = ":authority", .value = "example.com" },
        .{ .name = "host", .value = "other.example" },
    } };
    try testing.expectError(error.UnsupportedRequest, handle(testing.allocator, &app, &server, event, .default));
    event.end_stream = true;
    try testing.expectError(error.InvalidMessage, handle(testing.allocator, &app, &server, event, .default));
    event.fields = event.fields[0..4];
    try testing.expectError(error.TooManyHeaders, handle(testing.allocator, &app, &server, event, .{ .max_headers = 0 }));
    try testing.expectError(error.HeaderBytesExceeded, handle(testing.allocator, &app, &server, event, .{ .header_bytes = 3 }));
}

test {
    _ = driver;
}
