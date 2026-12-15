//! Bounded HTTP/1.x wire adapter (ADR-0001 §3.4, Phase 2).
//!
//! The adapter deliberately leaves connection acceptance and concurrency to
//! its caller. It owns HTTP framing for one connection: every
//! request is copied into a fresh `RequestArena`, dispatched only after the
//! complete body has been decoded, and released after its buffered response is
//! sent. Protocol rejections and application failures close the connection.
//! HTTP/2 is unsupported: the pinned `std.http` parses only HTTP/1.0 and
//! HTTP/1.1, and h2c upgrades are ignored (ADR-0001 §4.2.6).
//!
//! Zig 0.16.0 APIs used here are `std.http.Server.init/receiveHead`,
//! `Request.iterateHeaders`, `std.http.Reader.bodyReader`, and
//! `Request.respond`. `bodyReader` reads Content-Length bodies. Chunked bodies
//! are decoded here instead: the pinned `std.http.ChunkParser` accepts non-hex
//! size digits (`g`-`z`), empty or signed sizes, bare LF, and unvalidated
//! extensions, each a request-smuggling ambiguity (Phase 2b, issue #16).
//! `respond` supplies exactly one Content-Length and
//! suppresses HEAD bodies; this adapter additionally suppresses bodies for
//! bodyless status codes and removes application framing headers. 1xx, 204,
//! and 304 heads are written here instead, without Content-Length,
//! Content-Type, or a body.
const std = @import("std");
const buffering = @import("buffering.zig");
const request = @import("request.zig");
const response = @import("response.zig");
const router = @import("router.zig");

pub const Config = struct {
    request_limits: request.Limits = .default,
    /// Per-path overrides of `request_limits.max_body_bytes`, decided from the
    /// request head before any body byte is read. See `BodyLimitRule`.
    body_limit_rules: []const BodyLimitRule = &.{},
    /// Sequential requests accepted before the adapter closes the connection.
    max_requests: usize = 100,
    /// Optional operation-boundary hooks used by the socket runtime.
    deadlines: ?Deadlines = null,
    /// Optional observation hooks around `app.dispatch`. They measure handler
    /// time; they cannot interrupt, cancel, or bound it.
    handler_hooks: ?HandlerHooks = null,
    /// Lets the app render the response for an over-limit request body. See
    /// `BodyTooLargeHook`. Null keeps the bare 413.
    on_body_too_large: ?BodyTooLargeHook = null,
    /// Lets the app stream selected request bodies to a sink instead of
    /// buffering them. Null buffers every body. See `BodyStreamHook`.
    body_stream: ?BodyStreamHook = null,
};

/// Receives a request body incrementally instead of the transport buffering it
/// in the request arena. Decoded bytes (chunked framing already removed) are
/// passed to `write` in order, in pieces of at most 8 KiB. Exactly one of
/// `finish` or `abort` is called:
///
/// - `finish` runs after the whole body (and any chunk trailers) was received
///   and validated, before `app.dispatch`. Failing it rejects the request
///   (400 for `error.InvalidBody`, otherwise 500) without dispatching.
/// - `abort` runs if the body is not completed: over the limit (413), malformed
///   framing or trailers, read failure or deadline, or a failed `write`.
///   It must release whatever the sink holds and must not fail.
///
/// A sink runs on the connection's thread and blocks it, like a handler; it
/// should write to a file, hash, or parse and not wait on slow dependencies.
/// The body-read deadline (`Deadlines.begin_body`) and the size limit
/// (`BodyLimitRule` / `max_body_bytes`) apply exactly as for buffered bodies.
pub const BodySink = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, chunk: []const u8) anyerror!void,
    finish: *const fn (context: *anyopaque) anyerror!void,
    abort: *const fn (context: *anyopaque) void,
};

/// Decides, from the request head, whether a body is streamed. `open` runs
/// after the head is validated and an over-limit `Content-Length` was refused,
/// and only for requests that have a body (`Content-Length` > 0 or chunked).
/// Return null to buffer the body as usual, or a `BodySink` to stream it.
/// `allocator` is the request arena: allocate the sink state there, it is
/// released after the response is written. `limit` is the effective body limit.
/// If `open` fails the request is answered 500 without reading the body.
///
/// For a streamed request `app.dispatch` runs after `finish` with an empty
/// `req.body`, `req.body_streamed == true`, and `req.body_sink` set to the
/// sink's `context`, which is how a handler finds what the sink produced.
/// Middleware that reads `req.body` (JSON parsing, ...) sees no body.
pub const BodyStreamHook = struct {
    context: *anyopaque,
    open: *const fn (context: *anyopaque, head: *router.Request, allocator: std.mem.Allocator, limit: usize) anyerror!?BodySink,
};

/// Routes decoded body bytes either to a buffer or to a `BodySink`, enforcing
/// one size limit on both.
const BodyTarget = struct {
    max_bytes: usize,
    total: usize = 0,
    buffer: ?buffering.BoundedAccumulator = null,
    sink: ?BodySink = null,
    sink_error: ?anyerror = null,

    fn remaining(self: *const BodyTarget) usize {
        return self.max_bytes - self.total;
    }

    fn append(self: *BodyTarget, chunk: []const u8) error{ BodyTooLarge, OutOfMemory, SinkFailed }!void {
        if (chunk.len > self.remaining()) return error.BodyTooLarge;
        if (self.sink) |sink| {
            sink.write(sink.context, chunk) catch |err| {
                self.sink_error = err;
                return error.SinkFailed;
            };
        } else {
            self.buffer.?.append(chunk) catch |err| return err;
        }
        self.total += chunk.len;
    }
};

/// Invoked when a request body exceeds its limit (global `max_body_bytes` or a
/// matching `BodyLimitRule`), instead of the transport's bare 413. `render`
/// receives the request head (method, target, segments, query, headers; the
/// body is empty because it was not read) and the limit that was exceeded, and
/// returns the response to send. The transport writes it, releases it with
/// `deinit`, and closes the connection: the unread body makes keep-alive
/// unusable. If `render` fails or returns an invalid status, the bare 413 is
/// sent. The hook does not run for other rejections (400, 431, ...).
pub const BodyTooLargeHook = struct {
    context: *anyopaque,
    render: *const fn (context: *anyopaque, head: *router.Request, limit: usize) anyerror!response.Response,
};

/// Overrides the body limit for requests whose decoded path starts with
/// `prefix`. `prefix` is a `/`-separated path matched on whole decoded
/// segments (`/upload` matches `/upload` and `/upload/x`, not `/uploads`).
/// The rule's limit replaces `Limits.max_body_bytes` for matching requests, so
/// it can raise it (one upload route) or lower it. The longest matching prefix
/// wins; with no match the global limit applies. A request over its limit is
/// refused with 413 before the body is buffered.
pub const BodyLimitRule = struct {
    prefix: []const u8,
    max_body_bytes: usize,
};

/// Effective body limit for a request with decoded `segments`.
pub fn bodyLimitFor(rules: []const BodyLimitRule, segments: []const []const u8, default_limit: usize) usize {
    var best_len: ?usize = null;
    var limit = default_limit;
    for (rules) |rule| {
        const matched = prefixSegments(rule.prefix, segments) orelse continue;
        if (best_len == null or matched > best_len.?) {
            best_len = matched;
            limit = rule.max_body_bytes;
        }
    }
    return limit;
}

/// Number of segments `prefix` spans if it is a segment-wise prefix of
/// `segments`, else null. Empty segments are ignored in the prefix only.
fn prefixSegments(prefix: []const u8, segments: []const []const u8) ?usize {
    var it = std.mem.tokenizeScalar(u8, prefix, '/');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n >= segments.len or !std.mem.eql(u8, segments[n], part)) return null;
    }
    return n;
}

/// Called immediately before and after every `app.dispatch` (including when it
/// fails). Purely observational: the transport never abandons a running handler.
pub const HandlerHooks = struct {
    context: *anyopaque,
    begin: *const fn (context: *anyopaque) void,
    end: *const fn (context: *anyopaque) void,
};

/// Hooks mark total header, body-read, and response-write operations. A hook
/// must set one absolute deadline; it must not refresh it for each byte.
pub const Deadlines = struct {
    context: *anyopaque,
    begin_header: *const fn (context: *anyopaque, keep_alive: bool, buffered: bool) void,
    begin_body: *const fn (context: *anyopaque) void,
    begin_write: *const fn (context: *anyopaque) void,

    fn header(self: Deadlines, keep_alive: bool, buffered: bool) void {
        self.begin_header(self.context, keep_alive, buffered);
    }

    fn body(self: Deadlines) void {
        self.begin_body(self.context);
    }

    fn write(self: Deadlines) void {
        self.begin_write(self.context);
    }
};

/// Upper bound needed for a syntactically valid request head at the configured
/// target/header limits. The caller's `std.Io.Reader` buffer can be larger or
/// smaller; the adapter clamps `std.http.Reader.max_head_len` to this value.
pub fn maxWireHeadBytes(limits: request.Limits) usize {
    const framing = std.math.mul(usize, limits.max_headers, 4) catch return std.math.maxInt(usize);
    const fields = std.math.add(usize, limits.target_bytes, limits.header_bytes) catch return std.math.maxInt(usize);
    const overhead = std.math.add(usize, framing, 32) catch return std.math.maxInt(usize);
    return std.math.add(usize, fields, overhead) catch std.math.maxInt(usize);
}

/// Processes one HTTP connection. `AppType` must provide
/// `dispatch(*router.Request) !response.Response`.
pub fn serveConnection(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    server: *std.http.Server,
    app: *const AppType,
    config: Config,
) anyerror!void {
    if (config.max_requests == 0) return;
    server.reader.max_head_len = @min(server.reader.max_head_len, maxWireHeadBytes(config.request_limits));

    var request_index: usize = 0;
    while (request_index < config.max_requests) : (request_index += 1) {
        if (config.deadlines) |deadlines| {
            deadlines.header(request_index != 0, server.reader.in.bufferedLen() != 0);
        }
        var wire_req = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            error.HttpHeadersOversize => {
                if (config.deadlines) |deadlines| deadlines.write();
                try writeRawError(server.out, .request_header_fields_too_large);
                return;
            },
            error.HttpHeadersInvalid,
            error.HttpRequestTruncated,
            => {
                if (config.deadlines) |deadlines| deadlines.write();
                try writeRawError(server.out, .bad_request);
                return;
            },
            error.ReadFailed => return error.ReadFailed,
        };

        const keep_alive = wire_req.head.keep_alive and request_index + 1 < config.max_requests;
        const outcome = try processRequest(AppType, allocator, &wire_req, app, config.request_limits, config.body_limit_rules, keep_alive, config.deadlines, config.handler_hooks, config.on_body_too_large, config.body_stream);
        if (outcome == .close) return;
    }
}

const Outcome = enum { keep_alive, close };

fn processRequest(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    wire_req: *std.http.Server.Request,
    app: *const AppType,
    limits: request.Limits,
    body_rules: []const BodyLimitRule,
    keep_alive: bool,
    deadlines: ?Deadlines,
    handler_hooks: ?HandlerHooks,
    too_large_hook: ?BodyTooLargeHook,
    stream_hook: ?BodyStreamHook,
) anyerror!Outcome {
    const version = wire_req.head.version;
    const wire_method = wire_req.head.method;
    const transfer_encoding = wire_req.head.transfer_encoding;
    const content_length = wire_req.head.content_length;

    if (content_length != null and transfer_encoding != .none) {
        try reject(wire_req, .bad_request, version, deadlines);
        return .close;
    }
    if (wire_req.head.transfer_compression != .identity or wire_req.head.expect != null) {
        try reject(wire_req, .bad_request, version, deadlines);
        return .close;
    }

    var arena = request.parseOriginForm(allocator, limits, wire_req.head.target) catch |err| {
        try reject(wire_req, statusFromCode(buffering.parseErrorStatus(err)), version, deadlines);
        return .close;
    };
    defer arena.deinit();

    // Decided from the decoded path, before any body byte is read.
    const max_body = bodyLimitFor(body_rules, arena.segments, limits.max_body_bytes);

    var headers: std.ArrayList(request.Header) = .empty;
    var trailer_list: std.ArrayList(request.Trailer) = .empty;
    var header_bytes: usize = 0;
    var saw_content_length = false;
    var saw_transfer_encoding = false;
    var header_it = wire_req.iterateHeaders();
    while (header_it.next()) |header| {
        // The pinned head parser treats a line without ':' as a name with an
        // empty value. The name is a slice of the head buffer, and every field
        // line ends in CRLF, so the byte after the name is always readable.
        if (!validHeader(header.name, header.value) or header.name.ptr[header.name.len] != ':') {
            try reject(wire_req, .bad_request, version, deadlines);
            return .close;
        }
        // `std.fmt.parseInt` accepts a sign; RFC 9110 requires `1*DIGIT`.
        if (std.ascii.eqlIgnoreCase(header.name, "content-length") and !allDigits(header.value)) {
            try reject(wire_req, .bad_request, version, deadlines);
            return .close;
        }
        if (headers.items.len >= limits.max_headers) {
            try reject(wire_req, .request_header_fields_too_large, version, deadlines);
            return .close;
        }
        const field_bytes = std.math.add(usize, header.name.len, header.value.len) catch {
            try reject(wire_req, .request_header_fields_too_large, version, deadlines);
            return .close;
        };
        header_bytes = std.math.add(usize, header_bytes, field_bytes) catch {
            try reject(wire_req, .request_header_fields_too_large, version, deadlines);
            return .close;
        };
        if (header_bytes > limits.header_bytes) {
            try reject(wire_req, .request_header_fields_too_large, version, deadlines);
            return .close;
        }
        if (std.ascii.eqlIgnoreCase(header.name, "content-length")) saw_content_length = true;
        if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) saw_transfer_encoding = true;
        const name = arena.allocator().dupe(u8, header.name) catch {
            try reject(wire_req, .internal_server_error, version, deadlines);
            return .close;
        };
        const value = arena.allocator().dupe(u8, header.value) catch {
            try reject(wire_req, .internal_server_error, version, deadlines);
            return .close;
        };
        headers.append(arena.allocator(), .{ .name = name, .value = value }) catch {
            try reject(wire_req, .internal_server_error, version, deadlines);
            return .close;
        };
    }
    // RFC 9112 §6.1: Transfer-Encoding in an HTTP/1.0 request is faulty framing.
    if (saw_transfer_encoding and (transfer_encoding != .chunked or saw_content_length or version == .@"HTTP/1.0")) {
        try reject(wire_req, .bad_request, version, deadlines);
        return .close;
    }
    // Still before any body byte is read. Done after the head fields are
    // collected so the hook can see them.
    var head_view: router.Request = .{
        .method = methodFromStd(wire_method),
        .target = arena.target,
        .segments = arena.segments,
        .query = arena.query,
        .headers = headers.items,
    };
    if (content_length) |len| {
        if (len > max_body) {
            try rejectBodyTooLarge(allocator, wire_req, version, deadlines, too_large_hook, &head_view, max_body);
            return .close;
        }
    }
    var sink_context: ?*anyopaque = null;
    var streamed = false;
    const has_body = transfer_encoding != .none or (content_length != null and content_length.? != 0);
    var sink_open: ?BodySink = null;
    // Called on every exit where an opened sink was not finished.
    defer if (sink_open) |sink| sink.abort(sink.context);
    if (has_body) {
        if (stream_hook) |hook| {
            const opened = hook.open(hook.context, &head_view, arena.allocator(), max_body) catch {
                try reject(wire_req, .internal_server_error, version, deadlines);
                return .close;
            };
            if (opened) |sink| {
                sink_open = sink;
                sink_context = sink.context;
                streamed = true;
            }
        }
    }
    if (transfer_encoding != .none or content_length != null) {
        if (deadlines) |operation_deadlines| operation_deadlines.body();
        var target: BodyTarget = .{ .max_bytes = max_body, .sink = sink_open };
        if (!streamed) target.buffer = buffering.BoundedAccumulator.init(arena.allocator(), max_body);
        defer if (target.buffer) |*b| b.deinit();
        var trailer_section: std.ArrayList(u8) = .empty;

        if (transfer_encoding == .chunked) {
            readChunked(wire_req.server.reader.in, &target, &trailer_section, arena.allocator(), limits.trailer_bytes) catch |err| {
                if (err == error.BodyTooLarge) {
                    try rejectBodyTooLarge(allocator, wire_req, version, deadlines, too_large_hook, &head_view, max_body);
                    return .close;
                }
                try reject(wire_req, switch (err) {
                    error.BodyTooLarge => unreachable,
                    error.TrailersTooLarge => .request_header_fields_too_large,
                    error.OutOfMemory => .internal_server_error,
                    error.SinkFailed => sinkStatus(target.sink_error),
                    error.Malformed, error.ReadFailed => .bad_request,
                }, version, deadlines);
                return .close;
            };
            wire_req.server.reader.state = .ready;
        } else {
            var transfer_buffer: [8192]u8 = undefined;
            var chunk: [8192]u8 = undefined;
            const body_reader = wire_req.server.reader.bodyReader(
                &transfer_buffer,
                transfer_encoding,
                content_length,
            );
            while (true) {
                const n = body_reader.readSliceShort(&chunk) catch {
                    try reject(wire_req, .bad_request, version, deadlines);
                    return .close;
                };
                if (n == 0) break;
                target.append(chunk[0..n]) catch |err| switch (err) {
                    error.BodyTooLarge => {
                        try rejectBodyTooLarge(allocator, wire_req, version, deadlines, too_large_hook, &head_view, max_body);
                        return .close;
                    },
                    error.OutOfMemory => {
                        try reject(wire_req, .internal_server_error, version, deadlines);
                        return .close;
                    },
                    error.SinkFailed => {
                        try reject(wire_req, sinkStatus(target.sink_error), version, deadlines);
                        return .close;
                    },
                };
            }
        }
        if (target.buffer) |*b| {
            arena.body = b.toOwnedSlice() catch {
                try reject(wire_req, .internal_server_error, version, deadlines);
                return .close;
            };
        }

        // Chunk trailers are parsed strictly, restricted to an allowlist, and
        // stored apart from the head fields. They never reach `arena.headers`.
        var trailers: []const u8 = trailer_section.items;
        while (trailers.len != 0) {
            const end = std.mem.indexOf(u8, trailers, "\r\n") orelse {
                try reject(wire_req, .bad_request, version, deadlines);
                return .close;
            };
            const line = trailers[0..end];
            trailers = trailers[end + 2 ..];
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
                try reject(wire_req, .bad_request, version, deadlines);
                return .close;
            };
            const trailer: request.Trailer = .{
                .name = line[0..colon],
                .value = std.mem.trim(u8, line[colon + 1 ..], " \t"),
            };
            if (!validHeader(trailer.name, trailer.value) or !trailerAllowed(trailer.name)) {
                try reject(wire_req, .bad_request, version, deadlines);
                return .close;
            }
            for (trailer_list.items) |seen| {
                if (std.ascii.eqlIgnoreCase(seen.name, trailer.name)) {
                    try reject(wire_req, .bad_request, version, deadlines);
                    return .close;
                }
            }
            if (trailer_list.items.len >= limits.max_trailers) {
                try reject(wire_req, .request_header_fields_too_large, version, deadlines);
                return .close;
            }
            const name = arena.allocator().dupe(u8, trailer.name) catch {
                try reject(wire_req, .internal_server_error, version, deadlines);
                return .close;
            };
            const value = arena.allocator().dupe(u8, trailer.value) catch {
                try reject(wire_req, .internal_server_error, version, deadlines);
                return .close;
            };
            trailer_list.append(arena.allocator(), .{ .name = name, .value = value }) catch {
                try reject(wire_req, .internal_server_error, version, deadlines);
                return .close;
            };
        }
    } else {
        // `std.http.Server.Request.readerExpectNone` treats several methods as
        // intrinsically bodyless. We use explicit framing instead and advance
        // the server state ourselves when no body framing exists.
        wire_req.server.reader.state = .ready;
    }

    arena.headers = headers.toOwnedSlice(arena.allocator()) catch {
        try reject(wire_req, .internal_server_error, version, deadlines);
        return .close;
    };
    arena.trailers = trailer_list.toOwnedSlice(arena.allocator()) catch {
        try reject(wire_req, .internal_server_error, version, deadlines);
        return .close;
    };

    if (sink_open) |sink| {
        sink.finish(sink.context) catch |err| {
            // `finish` failed: the sink must have released its own state; do
            // not also abort it.
            sink_open = null;
            try reject(wire_req, sinkStatus(err), version, deadlines);
            return .close;
        };
        sink_open = null;
    }

    var req = arena.requestView(methodFromStd(wire_method));
    req.body_streamed = streamed;
    req.body_sink = sink_context;
    if (handler_hooks) |hooks| hooks.begin(hooks.context);
    const dispatched = app.dispatch(&req);
    if (handler_hooks) |hooks| hooks.end(hooks.context);
    var res = dispatched catch {
        try reject(wire_req, .internal_server_error, version, deadlines);
        return .close;
    };
    defer res.deinit();

    return writeResponse(allocator, wire_req, &res, version, keep_alive, deadlines);
}

fn sinkStatus(err: ?anyerror) std.http.Status {
    if (err) |e| if (e == error.InvalidBody) return .bad_request;
    return .internal_server_error;
}

/// Writes `res` (status already must be valid unless it is rejected here as
/// 500). Shared by the normal dispatch path and the over-limit hook.
fn writeResponse(
    allocator: std.mem.Allocator,
    wire_req: *std.http.Server.Request,
    res: *const response.Response,
    version: std.http.Version,
    keep_alive: bool,
    deadlines: ?Deadlines,
) anyerror!Outcome {
    if (!validStatus(res.status_code)) {
        try reject(wire_req, .internal_server_error, version, deadlines);
        return .close;
    }

    // RFC 9110 §8.6: 1xx and 204 must not carry Content-Length, and a 304's
    // would claim the 200 length (§15.4.5). None has content to type.
    const bodyless = !statusAllowsBody(res.status_code);
    var extra: std.ArrayList(std.http.Header) = .empty;
    defer extra.deinit(allocator);
    var has_content_type = false;
    for (res.headers[0..res.header_count]) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-length") or
            std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
            if (bodyless) continue;
            has_content_type = true;
        }
        extra.append(allocator, .{ .name = header.name, .value = header.value }) catch {
            try reject(wire_req, .internal_server_error, version, deadlines);
            return .close;
        };
    }
    if (!bodyless and !has_content_type and res.content_type.len != 0) {
        extra.append(allocator, .{ .name = "content-type", .value = res.content_type }) catch {
            try reject(wire_req, .internal_server_error, version, deadlines);
            return .close;
        };
    }

    if (deadlines) |operation_deadlines| operation_deadlines.write();
    const status: std.http.Status = @fromBackingInt(@intCast(res.status_code));
    if (bodyless) {
        try writeBodylessHead(wire_req.server.out, version, status, keep_alive, extra.items);
        return if (keep_alive) .keep_alive else .close;
    }
    if (res.stream) |stream| {
        return writeStreamed(allocator, wire_req, stream, version, status, keep_alive, extra.items, deadlines);
    }
    try wire_req.respond(res.body, .{
        .version = version,
        .status = status,
        .keep_alive = keep_alive,
        .extra_headers = extra.items,
    });
    return if (keep_alive) .keep_alive else .close;
}

/// Bytes pulled from a `response.BodyStream` per write. Memory per streamed
/// response, and the unit of the write deadline.
pub const stream_chunk_bytes = 64 * 1024;

/// Writes a streamed body (ADR-0003). The head is sent before the source is
/// read, so after that point any failure (source error, wrong length, write
/// error or deadline) closes the connection without a second status line.
/// A known length is sent as Content-Length, an unknown one as chunked, or, for
/// an HTTP/1.0 client, delimited by closing the connection. HEAD gets the head
/// and framing headers without reading the source. The write deadline is
/// re-armed per chunk, so a slow client must accept one chunk per
/// `write_timeout`; the total is bounded by the source, not the transport.
fn writeStreamed(
    allocator: std.mem.Allocator,
    wire_req: *std.http.Server.Request,
    stream: response.BodyStream,
    version: std.http.Version,
    status: std.http.Status,
    keep_alive_requested: bool,
    extra_headers: []const std.http.Header,
    deadlines: ?Deadlines,
) anyerror!Outcome {
    const chunk = allocator.alloc(u8, stream_chunk_bytes) catch {
        try reject(wire_req, .internal_server_error, version, deadlines);
        return .close;
    };
    defer allocator.free(chunk);

    const close_delimited = stream.length == null and version == .@"HTTP/1.0";
    const keep_alive = keep_alive_requested and !close_delimited;
    var buffer: [512]u8 = undefined;
    var body = try wire_req.respondStreaming(&buffer, .{
        .content_length = stream.length,
        .respond_options = .{
            .version = version,
            .status = status,
            .keep_alive = keep_alive,
            .extra_headers = extra_headers,
            .transfer_encoding = if (close_delimited) .none else null,
        },
    });
    const out = wire_req.server.out;

    if (wire_req.head.method == .HEAD) {
        out.flush() catch return .close;
        return if (keep_alive) .keep_alive else .close;
    }

    var sent: u64 = 0;
    while (true) {
        const n = stream.read(stream.context, chunk) catch return .close;
        if (n == 0) break;
        if (stream.length) |length| {
            if (n > length - sent) return .close;
        }
        sent += n;
        if (deadlines) |operation_deadlines| operation_deadlines.write();
        body.writer.writeAll(chunk[0..n]) catch return .close;
        body.writer.flush() catch return .close;
        out.flush() catch return .close;
    }
    if (stream.length) |length| if (sent != length) return .close;
    if (deadlines) |operation_deadlines| operation_deadlines.write();
    body.end() catch return .close;
    return if (keep_alive) .keep_alive else .close;
}

/// Refuses an over-limit body. With a hook, the app's response is written
/// (connection closed); otherwise, or if the hook fails or returns an invalid
/// status, the bare 413 is sent.
fn rejectBodyTooLarge(
    allocator: std.mem.Allocator,
    wire_req: *std.http.Server.Request,
    version: std.http.Version,
    deadlines: ?Deadlines,
    hook: ?BodyTooLargeHook,
    head: *router.Request,
    limit: usize,
) !void {
    if (hook) |h| render: {
        var res = h.render(h.context, head, limit) catch break :render;
        defer res.deinit();
        if (!validStatus(res.status_code)) break :render;
        // Do not invite the body of a request being refused.
        wire_req.head.expect = null;
        _ = try writeResponse(allocator, wire_req, &res, version, false, deadlines);
        return;
    }
    try reject(wire_req, .payload_too_large, version, deadlines);
}

/// Trailer fields accepted from clients: integrity digests only. Everything
/// else, including framing, routing, authentication, cookie, origin/CSRF,
/// content-interpretation, and proxy-identity fields, is refused with 400 and
/// the connection closes. Deny-by-default because identity headers cannot be
/// enumerated.
const allowed_trailers = [_][]const u8{
    "content-digest",
    "repr-digest",
    "digest",
    "content-md5",
    "x-checksum-sha256",
    "x-checksum-crc32",
};

pub fn trailerAllowed(name: []const u8) bool {
    for (allowed_trailers) |allowed| if (std.ascii.eqlIgnoreCase(name, allowed)) return true;
    return false;
}

const ChunkedError = error{ Malformed, BodyTooLarge, TrailersTooLarge, OutOfMemory, ReadFailed, SinkFailed };

/// Longest accepted chunk-size line, extensions included.
const max_chunk_line = 1024;

/// Strict RFC 9112 §7.1 chunked decoder. Sizes are `1*HEXDIG` without
/// overflow, lines end in CRLF, extensions start with `;` and contain no
/// control bytes, and a declared size larger than the remaining body budget is
/// refused before its data is read. The raw trailer section (field lines with
/// CRLF, final empty line excluded) is copied into `trailers`, bounded by
/// `trailer_limit` bytes.
fn readChunked(
    in: *std.Io.Reader,
    body: *BodyTarget,
    trailers: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    trailer_limit: usize,
) ChunkedError!void {
    while (true) {
        const size = try parseChunkSize(try takeCrlfLine(in));
        if (size == 0) break;
        if (size > body.remaining()) return error.BodyTooLarge;
        var remaining: usize = @intCast(size);
        while (remaining != 0) {
            const available = in.peekGreedy(1) catch |err| return mapReadError(err);
            const n = @min(available.len, remaining);
            body.append(available[0..n]) catch |err| return err;
            in.toss(n);
            remaining -= n;
        }
        const crlf = in.takeArray(2) catch |err| return mapReadError(err);
        if (!std.mem.eql(u8, crlf, "\r\n")) return error.Malformed;
    }
    while (true) {
        const line = try takeCrlfLine(in);
        if (line.len == 0) return;
        if (trailers.items.len + line.len + 2 > trailer_limit) return error.TrailersTooLarge;
        try trailers.appendSlice(allocator, line);
        try trailers.appendSlice(allocator, "\r\n");
    }
}

fn takeCrlfLine(in: *std.Io.Reader) ChunkedError![]const u8 {
    const line = in.takeDelimiterInclusive('\n') catch |err| return switch (err) {
        error.ReadFailed => error.ReadFailed,
        error.EndOfStream, error.StreamTooLong => error.Malformed,
    };
    if (line.len < 2 or line.len > max_chunk_line or line[line.len - 2] != '\r') return error.Malformed;
    return line[0 .. line.len - 2];
}

fn mapReadError(err: std.Io.Reader.Error) ChunkedError {
    return switch (err) {
        error.ReadFailed => error.ReadFailed,
        error.EndOfStream => error.Malformed,
    };
}

fn parseChunkSize(line: []const u8) error{Malformed}!u64 {
    var size: u64 = 0;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const digit = std.fmt.charToDigit(line[index], 16) catch break;
        size = std.math.mul(u64, size, 16) catch return error.Malformed;
        size = std.math.add(u64, size, digit) catch return error.Malformed;
    }
    if (index == 0) return error.Malformed;
    const extensions = std.mem.trimStart(u8, line[index..], " \t");
    if (extensions.len != 0 and extensions[0] != ';') return error.Malformed;
    for (extensions) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return error.Malformed;
    return size;
}

fn allDigits(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn validStatus(code: u16) bool {
    return code >= 100 and code <= 599 and code != 100;
}

fn statusAllowsBody(code: u16) bool {
    return !(code >= 100 and code < 200) and code != 204 and code != 205 and code != 304;
}

fn statusFromCode(code: u16) std.http.Status {
    return @fromBackingInt(@intCast(code));
}

fn methodFromStd(method: std.http.Method) router.Method {
    return switch (method) {
        .GET => .get,
        .POST => .post,
        .PUT => .put,
        .DELETE => .delete,
        .PATCH => .patch,
        .HEAD => .head,
        .OPTIONS => .options,
        .TRACE => .trace,
        .CONNECT => .connect,
        .QUERY => .query,
    };
}

fn validHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| switch (c) {
        'a'...'z',
        'A'...'Z',
        '0'...'9',
        '!',
        '#',
        '$',
        '%',
        '&',
        '\'',
        '*',
        '+',
        '-',
        '.',
        '^',
        '_',
        '`',
        '|',
        '~',
        => {},
        else => return false,
    };
    for (value) |c| if (c == 0 or c == '\r' or c == '\n' or (c < 0x20 and c != '\t') or c == 0x7f) return false;
    return true;
}

fn reject(req: *std.http.Server.Request, status: std.http.Status, version: std.http.Version, deadlines: ?Deadlines) !void {
    // `respond` would otherwise emit an interim `100 Continue` first, inviting
    // the body of a request that is being refused.
    req.head.expect = null;
    if (deadlines) |operation_deadlines| operation_deadlines.write();
    try req.respond(status.phrase() orelse "Error", .{
        .version = version,
        .status = status,
        .keep_alive = false,
    });
}

/// `respond` always emits Content-Length unless chunked or `.none` framing is
/// chosen, and `.none` forces a close. Every body path has already left the
/// reader `.ready`, so the head is written here with the same connection
/// semantics and no framing fields.
fn writeBodylessHead(
    out: *std.Io.Writer,
    version: std.http.Version,
    status: std.http.Status,
    keep_alive: bool,
    headers: []const std.http.Header,
) !void {
    try out.print("{t} {d} {s}\r\n", .{ version, @backingInt(status), status.phrase() orelse "" });
    switch (version) {
        .@"HTTP/1.0" => if (keep_alive) try out.writeAll("connection: keep-alive\r\n"),
        .@"HTTP/1.1" => if (!keep_alive) try out.writeAll("connection: close\r\n"),
    }
    for (headers) |header| {
        var vecs: [4][]const u8 = .{ header.name, ": ", header.value, "\r\n" };
        try out.writeVecAll(&vecs);
    }
    try out.writeAll("\r\n");
    try out.flush();
}

fn writeRawError(out: *std.Io.Writer, status: std.http.Status) !void {
    const phrase = status.phrase() orelse "Error";
    try out.print(
        "HTTP/1.1 {d} {s}\r\nconnection: close\r\ncontent-length: {d}\r\ncontent-type: text/plain\r\n\r\n{s}",
        .{ @backingInt(status), phrase, phrase.len, phrase },
    );
    try out.flush();
}

const TestApp = struct {
    allocator: std.mem.Allocator,
    calls: *usize,
    fail: bool = false,
    bodyless: bool = false,
    not_modified: bool = false,

    fn dispatch(self: *const TestApp, req: *router.Request) !response.Response {
        self.calls.* += 1;
        if (self.fail) return error.DispatchFailed;
        var res = response.Response.init(self.allocator);
        errdefer res.deinit();
        if (self.bodyless) {
            try res.text(204, "must not be sent");
            try res.setHeader("Content-Length", "999");
            try res.setHeader("Transfer-Encoding", "chunked");
        } else if (self.not_modified and !std.mem.eql(u8, req.target, "/after")) {
            try res.text(200, "must not be sent");
            try res.setHeader("Content-Type", "text/html");
            try res.setHeader("Content-Length", "16");
            try res.setHeader("ETag", "\"v1\"");
            res.notModified();
        } else if (std.mem.eql(u8, req.target, "/probe")) {
            // Reports provenance: forbidden names via head lookup, digest via trailers.
            var leaked: usize = 0;
            for ([_][]const u8{ "authorization", "cookie", "origin", "x-csrf-token", "x-forwarded-for", "content-digest" }) |name| {
                if (try req.getHeaderOne(name) != null) leaked += 1;
            }
            const digest = (try req.getTrailerOne("Content-Digest")) orelse "none";
            const text = try std.fmt.allocPrint(self.allocator, "leaked={d} trailers={d} digest={s}", .{ leaked, req.trailers.len, digest });
            defer self.allocator.free(text);
            try res.text(200, text);
        } else if (req.body_streamed) {
            const ctx: *SinkCtx = @ptrCast(@alignCast(req.body_sink.?));
            const text = try std.fmt.allocPrint(self.allocator, "streamed={d} body={d}", .{ ctx.bytes, req.body.len });
            defer self.allocator.free(text);
            try res.text(200, text);
        } else {
            try res.text(200, req.body);
            try res.setHeader("x-target", req.target);
        }
        return res;
    }
};

fn runTest(input: []const u8, app: *const TestApp, config: Config) ![]u8 {
    var in = std.Io.Reader.fixed(input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    var server = std.http.Server.init(&in, &out.writer);
    try serveConnection(TestApp, std.testing.allocator, &server, app, config);
    return out.toOwnedSlice();
}

test "chunked body is decoded within the limit and sequential requests are isolated" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const output = try runTest(
        "POST /one HTTP/1.1\r\nHost: example\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n" ++
            "POST /two HTTP/1.1\r\nHost: example\r\nContent-Length: 2\r\nConnection: close\r\n\r\nfg",
        &app,
        .{},
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, output, "\r\n\r\nabcdeHTTP/1.1") != null);
    try std.testing.expect(std.mem.endsWith(u8, output, "\r\n\r\nfg"));
}

test "request framing and decoded body limits reject and close" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };

    const conflict = try runTest(
        "POST / HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        &app,
        .{},
    );
    defer std.testing.allocator.free(conflict);
    try std.testing.expect(std.mem.startsWith(u8, conflict, "HTTP/1.1 400"));

    const oversized = try runTest(
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        &app,
        .{ .request_limits = .{ .max_body_bytes = 2 } },
    );
    defer std.testing.allocator.free(oversized);
    try std.testing.expect(std.mem.startsWith(u8, oversized, "HTTP/1.1 413"));
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "body limit rules override the limit per path before the body is read" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const rules = [_]BodyLimitRule{
        .{ .prefix = "/upload", .max_body_bytes = 8 },
        .{ .prefix = "/upload/tiny", .max_body_bytes = 1 },
    };
    const cfg: Config = .{ .request_limits = .{ .max_body_bytes = 2 }, .body_limit_rules = &rules };

    const ok = try runTest("POST /upload HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", &app, cfg);
    defer std.testing.allocator.free(ok);
    try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));

    const encoded = try runTest("POST /%75pload HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", &app, cfg);
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.startsWith(u8, encoded, "HTTP/1.1 200"));

    const other = try runTest("POST /uploads HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", &app, cfg);
    defer std.testing.allocator.free(other);
    try std.testing.expect(std.mem.startsWith(u8, other, "HTTP/1.1 413"));

    const longest = try runTest("POST /upload/tiny HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", &app, cfg);
    defer std.testing.allocator.free(longest);
    try std.testing.expect(std.mem.startsWith(u8, longest, "HTTP/1.1 413"));

    const chunked = try runTest("POST /upload HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n9\r\n123456789\r\n0\r\n\r\n", &app, cfg);
    defer std.testing.allocator.free(chunked);
    try std.testing.expect(std.mem.startsWith(u8, chunked, "HTTP/1.1 413"));
    try std.testing.expectEqual(@as(usize, 2), calls);
}

const TooLargeCtx = struct {
    seen_limit: usize = 0,
    seen_target_len: usize = 0,
    mode: enum { json, fail, bad_status } = .json,

    fn render(context: *anyopaque, head: *router.Request, limit: usize) anyerror!response.Response {
        const self: *TooLargeCtx = @ptrCast(@alignCast(context));
        self.seen_limit = limit;
        self.seen_target_len = head.target.len;
        if (self.mode == .fail) return error.Boom;
        var res = response.Response.init(std.testing.allocator);
        errdefer res.deinit();
        try res.text(if (self.mode == .bad_status) 0 else 413, "{\"error\":\"too big\"}");
        try res.setHeader("Content-Type", "application/json");
        try res.setHeader("X-Custom", "yes");
        return res;
    }
};

test "app renders the 413 for an over-limit body and the connection closes" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    var ctx: TooLargeCtx = .{};
    const hook: BodyTooLargeHook = .{ .context = &ctx, .render = TooLargeCtx.render };
    const cfg: Config = .{ .request_limits = .{ .max_body_bytes = 2 }, .on_body_too_large = hook };

    // Content-Length path; a second pipelined request must never be served.
    const cl = try runTest("POST /up HTTP/1.1\r\nContent-Length: 5\r\n\r\nhelloGET / HTTP/1.1\r\n\r\n", &app, cfg);
    defer std.testing.allocator.free(cl);
    try std.testing.expect(std.mem.startsWith(u8, cl, "HTTP/1.1 413"));
    try std.testing.expect(std.mem.indexOf(u8, cl, "application/json") != null);
    try std.testing.expect(std.mem.indexOf(u8, cl, "x-custom: yes") != null or std.mem.indexOf(u8, cl, "X-Custom: yes") != null);
    try std.testing.expect(std.mem.endsWith(u8, cl, "{\"error\":\"too big\"}"));
    try std.testing.expect(std.mem.indexOf(u8, cl, "connection: close") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cl, "HTTP/1.1 "));
    try std.testing.expectEqual(@as(usize, 2), ctx.seen_limit);
    try std.testing.expectEqual(@as(usize, 3), ctx.seen_target_len);

    // Chunked path.
    const chunked = try runTest("POST /up HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", &app, cfg);
    defer std.testing.allocator.free(chunked);
    try std.testing.expect(std.mem.endsWith(u8, chunked, "{\"error\":\"too big\"}"));
    try std.testing.expectEqual(@as(usize, 0), calls);

    // A failing or invalid hook falls back to the bare 413.
    for ([_]@TypeOf(ctx.mode){ .fail, .bad_status }) |mode| {
        ctx.mode = mode;
        const fallback = try runTest("POST /up HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", &app, cfg);
        defer std.testing.allocator.free(fallback);
        try std.testing.expect(std.mem.startsWith(u8, fallback, "HTTP/1.1 413 Content Too Large") or std.mem.startsWith(u8, fallback, "HTTP/1.1 413"));
        try std.testing.expect(std.mem.indexOf(u8, fallback, "too big") == null);
    }

    // Within the limit the hook is not used.
    ctx.mode = .json;
    const ok = try runTest("POST /up HTTP/1.1\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi", &app, cfg);
    defer std.testing.allocator.free(ok);
    try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
}

test "target, header count, and malformed syntax map to bounded errors" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };

    const target = try runTest("GET /toolong HTTP/1.1\r\n\r\n", &app, .{ .request_limits = .{ .target_bytes = 4 } });
    defer std.testing.allocator.free(target);
    try std.testing.expect(std.mem.startsWith(u8, target, "HTTP/1.1 414"));

    const headers = try runTest(
        "GET / HTTP/1.1\r\nA: 1\r\nB: 2\r\n\r\n",
        &app,
        .{ .request_limits = .{ .max_headers = 1 } },
    );
    defer std.testing.allocator.free(headers);
    try std.testing.expect(std.mem.startsWith(u8, headers, "HTTP/1.1 431"));

    const malformed = try runTest(
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nZ\r\n",
        &app,
        .{},
    );
    defer std.testing.allocator.free(malformed);
    try std.testing.expect(std.mem.startsWith(u8, malformed, "HTTP/1.1 400"));
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "dispatch failures are generic and response framing is transport owned" {
    var calls: usize = 0;
    const failing: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls, .fail = true };
    const failed = try runTest("GET / HTTP/1.1\r\nHost: example\r\n\r\n", &failing, .{});
    defer std.testing.allocator.free(failed);
    try std.testing.expect(std.mem.startsWith(u8, failed, "HTTP/1.1 500 Internal Server Error"));
    try std.testing.expect(std.mem.indexOf(u8, failed, "DispatchFailed") == null);

    const bodyless: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls, .bodyless = true };
    const framed = try runTest("GET / HTTP/1.1\r\nHost: example\r\n\r\n", &bodyless, .{});
    defer std.testing.allocator.free(framed);
    try std.testing.expectEqualStrings("HTTP/1.1 204 No Content\r\n\r\n", framed);
    try std.testing.expect(std.mem.indexOf(u8, framed, "transfer-encoding") == null);
    try std.testing.expect(!std.mem.endsWith(u8, framed, "must not be sent"));
}

test "304 carries no framing, content type, or body and keeps the connection" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls, .not_modified = true };
    const output = try runTest(
        "GET / HTTP/1.1\r\nHost: example\r\nIf-None-Match: \"v1\"\r\n\r\n" ++
            "HEAD / HTTP/1.1\r\nHost: example\r\n\r\n" ++
            "GET /after HTTP/1.1\r\nHost: example\r\nConnection: close\r\n\r\n",
        &app,
        .{},
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 3), calls);
    const expected_304 = "HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\n\r\n";
    try std.testing.expect(std.mem.startsWith(u8, output, expected_304 ++ expected_304 ++ "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "must not be sent") == null);
    try std.testing.expect(std.mem.endsWith(u8, output, "\r\n\r\n"));

    const http10 = try runTest("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", &app, .{});
    defer std.testing.allocator.free(http10);
    try std.testing.expectEqualStrings("HTTP/1.0 304 Not Modified\r\nconnection: keep-alive\r\nETag: \"v1\"\r\n\r\n", http10);
}

test "HEAD retains representation length and emits no body" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const output = try runTest("HEAD / HTTP/1.1\r\nHost: example\r\nContent-Length: 4\r\n\r\ndata", &app, .{});
    defer std.testing.allocator.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "content-length: 4\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, output, "\r\n\r\n"));
}

test "QUERY maps to router.Method.query and its body reaches dispatch" {
    try std.testing.expectEqual(router.Method.query, methodFromStd(.QUERY));
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const output = try runTest(
        "QUERY /search HTTP/1.1\r\nHost: example\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nq=zig",
        &app,
        .{},
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(std.mem.startsWith(u8, output, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, output, "x-target: /search\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, output, "\r\n\r\nq=zig"));
}

test "chunk sizes are strict hexadecimal with optional extensions" {
    try std.testing.expectEqual(@as(u64, 0x1f), try parseChunkSize("1F"));
    try std.testing.expectEqual(@as(u64, 3), try parseChunkSize("3;name=value"));
    try std.testing.expectEqual(@as(u64, 3), try parseChunkSize("3 ; name"));
    try std.testing.expectEqual(@as(u64, 0), try parseChunkSize("000"));
    for ([_][]const u8{ "", "g", "zz", "-1", "+1", "3 x", ";ext", "3;\x00", "1ffffffffffffffff" }) |line| {
        try std.testing.expectError(error.Malformed, parseChunkSize(line));
    }
}

test "chunked framing ambiguities are rejected before dispatch" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const head = "POST / HTTP/1.1\r\nHost: example\r\nTransfer-Encoding: chunked\r\n\r\n";
    inline for (.{
        head ++ "zz\r\nab\r\n0\r\n\r\n",
        head ++ "\r\n",
        head ++ "3\nabc\r\n0\r\n\r\n",
        head ++ "3\r\nabcX\r\n0\r\n\r\n",
        head ++ "1\r\na\r\n0\r\nNoColon\r\n\r\n",
    }) |input| {
        const output = try runTest(input, &app, .{});
        defer std.testing.allocator.free(output);
        try std.testing.expect(std.mem.startsWith(u8, output, "HTTP/1.1 400"));
    }

    // A declared chunk beyond the body limit is refused before its data.
    const huge = try runTest(head ++ "40000000\r\n", &app, .{ .request_limits = .{ .max_body_bytes = 16 } });
    defer std.testing.allocator.free(huge);
    try std.testing.expect(std.mem.startsWith(u8, huge, "HTTP/1.1 413"));
    try std.testing.expectEqual(@as(usize, 0), calls);

    // Valid extensions and trailers are accepted.
    const valid = try runTest(head ++ "3;ext=1\r\nabc\r\n0\r\nContent-Digest: sha-256=:AAAA:\r\n\r\n", &app, .{});
    defer std.testing.allocator.free(valid);
    try std.testing.expect(std.mem.startsWith(u8, valid, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, valid, "\r\n\r\nabc"));
}

test "signed lengths, colonless fields, and rejected expectations" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    inline for (.{
        "POST / HTTP/1.1\r\nContent-Length: +1\r\n\r\na",
        "GET / HTTP/1.1\r\nNoColon\r\n\r\n",
        "POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    }) |input| {
        const output = try runTest(input, &app, .{});
        defer std.testing.allocator.free(output);
        try std.testing.expect(std.mem.startsWith(u8, output, "HTTP/1."));
        try std.testing.expect(std.mem.indexOf(u8, output, " 400 ") != null);
    }
    // No interim `100 Continue` precedes the rejection.
    const expect = try runTest("POST / HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\na", &app, .{});
    defer std.testing.allocator.free(expect);
    try std.testing.expect(std.mem.startsWith(u8, expect, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.indexOf(u8, expect, "100 Continue") == null);
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "HTTP/2 prior knowledge and h2c upgrade stay HTTP/1.1 only" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    // The RFC 9113 client preface has an unsupported version and is refused.
    const preface = try runTest("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", &app, .{});
    defer std.testing.allocator.free(preface);
    try std.testing.expect(std.mem.startsWith(u8, preface, "HTTP/1.1 400"));
    try std.testing.expectEqual(@as(usize, 0), calls);

    // An h2c upgrade request is served over HTTP/1.1 without switching.
    const upgrade = try runTest(
        "GET / HTTP/1.1\r\nHost: example\r\nConnection: Upgrade, HTTP2-Settings\r\n" ++
            "Upgrade: h2c\r\nHTTP2-Settings: AAMAAABkAARAAAAAAAIAAAAA\r\n\r\n",
        &app,
        .{},
    );
    defer std.testing.allocator.free(upgrade);
    try std.testing.expect(std.mem.startsWith(u8, upgrade, "HTTP/1.1 200"));
    try std.testing.expect(std.ascii.findIgnoreCase(upgrade, "upgrade") == null);
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "trailers stay out of headers and only allowlisted fields reach the trailer API" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const head = "POST /probe HTTP/1.1\r\nHost: example\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n";
    const ok = try runTest(head ++ "Content-Digest: sha-256=:AAAA:\r\n\r\n", &app, .{});
    defer std.testing.allocator.free(ok);
    try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, ok, "leaked=0 trailers=1 digest=sha-256=:AAAA:"));

    // Forbidden names are rejected, never exposed, and close the connection:
    // the pipelined follow-up request is not served.
    const followup = "GET /probe HTTP/1.1\r\nHost: example\r\n\r\n";
    inline for (.{
        "Authorization: Bearer x", "Cookie: sid=1",              "Host: evil",
        "Origin: https://evil",    "X-CSRF-Token: t",            "X-XSRF-TOKEN: t",
        "Content-Type: text/html", "X-Forwarded-For: 1.2.3.4",   "X-Remote-User: root",
        "Content-Length: 1",       "Transfer-Encoding: chunked", "X-Anything: 1",
    }) |field| {
        calls = 0;
        const out = try runTest(head ++ field ++ "\r\n\r\n" ++ followup, &app, .{});
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 400"));
        try std.testing.expectEqual(@as(usize, 0), calls);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "HTTP/1.1 "));
    }
}

test "trailer duplicates, syntax, and limits are enforced" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const head = "POST /probe HTTP/1.1\r\nHost: example\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n";
    inline for (.{
        "Content-Digest: a\r\ncontent-digest: b\r\n\r\n",
        "Content-Digest : a\r\n\r\n",
        "Content-Digest: a\x00b\r\n\r\n",
        " Content-Digest: a\r\n\r\n",
        "Bad Name: a\r\n\r\n",
        ": a\r\n\r\n",
    }) |trailers| {
        const out = try runTest(head ++ trailers, &app, .{});
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 400"));
    }
    const two = head ++ "Content-Digest: a\r\nDigest: b\r\n\r\n";
    const count = try runTest(two, &app, .{ .request_limits = .{ .max_trailers = 1 } });
    defer std.testing.allocator.free(count);
    try std.testing.expect(std.mem.startsWith(u8, count, "HTTP/1.1 431"));
    const bytes = try runTest(two, &app, .{ .request_limits = .{ .trailer_bytes = 16 } });
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "HTTP/1.1 431"));
    try std.testing.expectEqual(@as(usize, 0), calls);
}

const SinkCtx = struct {
    bytes: usize = 0,
    writes: usize = 0,
    finished: bool = false,
    aborted: bool = false,
    fail_write: ?anyerror = null,
    fail_finish: ?anyerror = null,
    open_calls: usize = 0,
    fail_open: bool = false,
    last_limit: usize = 0,

    fn open(context: *anyopaque, head: *router.Request, allocator: std.mem.Allocator, limit: usize) anyerror!?BodySink {
        _ = allocator;
        const self: *SinkCtx = @ptrCast(@alignCast(context));
        self.open_calls += 1;
        self.last_limit = limit;
        if (self.fail_open) return error.OpenFailed;
        if (!std.mem.startsWith(u8, head.target, "/upload")) return null;
        return .{ .context = self, .write = write, .finish = finish, .abort = abort };
    }

    fn write(context: *anyopaque, chunk: []const u8) anyerror!void {
        const self: *SinkCtx = @ptrCast(@alignCast(context));
        if (self.fail_write) |err| return err;
        self.bytes += chunk.len;
        self.writes += 1;
    }

    fn finish(context: *anyopaque) anyerror!void {
        const self: *SinkCtx = @ptrCast(@alignCast(context));
        if (self.fail_finish) |err| return err;
        self.finished = true;
    }

    fn abort(context: *anyopaque) void {
        const self: *SinkCtx = @ptrCast(@alignCast(context));
        self.aborted = true;
    }
};

fn sinkConfig(ctx: *SinkCtx, rules: []const BodyLimitRule) Config {
    return .{
        .request_limits = .{ .max_body_bytes = 4 },
        .body_limit_rules = rules,
        .body_stream = .{ .context = ctx, .open = SinkCtx.open },
    };
}

test "streamed body reaches the sink, not req.body, and ignores the buffer limit via rules" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const rules = [_]BodyLimitRule{.{ .prefix = "/upload", .max_body_bytes = 64 }};
    var ctx: SinkCtx = .{};
    const cfg = sinkConfig(&ctx, &rules);

    const out = try runTest("POST /upload HTTP/1.1\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world", &app, cfg);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, out, "streamed=11 body=0"));
    try std.testing.expect(ctx.finished and !ctx.aborted);
    try std.testing.expectEqual(@as(usize, 64), ctx.last_limit);

    // Chunked framing is removed before the sink sees the bytes.
    var ctx2: SinkCtx = .{};
    const chunked = try runTest("POST /upload HTTP/1.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n", &app, sinkConfig(&ctx2, &rules));
    defer std.testing.allocator.free(chunked);
    try std.testing.expect(std.mem.endsWith(u8, chunked, "streamed=5 body=0"));
    try std.testing.expect(ctx2.finished and !ctx2.aborted);
}

test "hook returning null buffers; bodyless requests never open a sink" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    var ctx: SinkCtx = .{};
    const cfg = sinkConfig(&ctx, &.{});

    const other = try runTest("POST /other HTTP/1.1\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi", &app, cfg);
    defer std.testing.allocator.free(other);
    try std.testing.expect(std.mem.endsWith(u8, other, "\r\n\r\nhi"));
    try std.testing.expectEqual(@as(usize, 1), ctx.open_calls);

    const empty = try runTest("POST /upload HTTP/1.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", &app, cfg);
    defer std.testing.allocator.free(empty);
    try std.testing.expect(std.mem.startsWith(u8, empty, "HTTP/1.1 200"));
    try std.testing.expectEqual(@as(usize, 1), ctx.open_calls);
}

test "streamed body over the limit aborts the sink with 413, before open for Content-Length" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };

    var ctx: SinkCtx = .{};
    const declared = try runTest("POST /upload HTTP/1.1\r\nContent-Length: 9\r\n\r\n123456789", &app, sinkConfig(&ctx, &.{}));
    defer std.testing.allocator.free(declared);
    try std.testing.expect(std.mem.startsWith(u8, declared, "HTTP/1.1 413"));
    try std.testing.expectEqual(@as(usize, 0), ctx.open_calls);

    var ctx2: SinkCtx = .{};
    const chunked = try runTest("POST /upload HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n", &app, sinkConfig(&ctx2, &.{}));
    defer std.testing.allocator.free(chunked);
    try std.testing.expect(std.mem.startsWith(u8, chunked, "HTTP/1.1 413"));
    try std.testing.expect(ctx2.aborted and !ctx2.finished);
    try std.testing.expectEqual(@as(usize, 3), ctx2.bytes);
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "sink failures reject without dispatch and abort once" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    const req = "POST /upload HTTP/1.1\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi";

    var write_fail: SinkCtx = .{ .fail_write = error.DiskFull };
    const a = try runTest(req, &app, sinkConfig(&write_fail, &.{}));
    defer std.testing.allocator.free(a);
    try std.testing.expect(std.mem.startsWith(u8, a, "HTTP/1.1 500"));
    try std.testing.expect(write_fail.aborted);

    var invalid: SinkCtx = .{ .fail_write = error.InvalidBody };
    const b = try runTest(req, &app, sinkConfig(&invalid, &.{}));
    defer std.testing.allocator.free(b);
    try std.testing.expect(std.mem.startsWith(u8, b, "HTTP/1.1 400"));

    var finish_fail: SinkCtx = .{ .fail_finish = error.InvalidBody };
    const c = try runTest(req, &app, sinkConfig(&finish_fail, &.{}));
    defer std.testing.allocator.free(c);
    try std.testing.expect(std.mem.startsWith(u8, c, "HTTP/1.1 400"));
    try std.testing.expect(!finish_fail.aborted);

    var open_fail: SinkCtx = .{ .fail_open = true };
    const d = try runTest(req, &app, sinkConfig(&open_fail, &.{}));
    defer std.testing.allocator.free(d);
    try std.testing.expect(std.mem.startsWith(u8, d, "HTTP/1.1 500"));
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "malformed chunked framing aborts the sink" {
    var calls: usize = 0;
    const app: TestApp = .{ .allocator = std.testing.allocator, .calls = &calls };
    var ctx: SinkCtx = .{};
    const out = try runTest("POST /upload HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcXX0\r\n\r\n", &app, sinkConfig(&ctx, &.{}));
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 400"));
    try std.testing.expect(ctx.aborted and !ctx.finished);
    try std.testing.expectEqual(@as(usize, 0), calls);
}

/// Test source over a byte slice that counts reads and closes and can fail or
/// lie about its length.
const SliceSource = struct {
    data: []const u8,
    pos: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    fail_after: ?usize = null,
    /// Bytes handed out per `read`, to force several chunks.
    step: usize = 4,

    fn read(context: ?*anyopaque, buffer: []u8) anyerror!usize {
        const self: *SliceSource = @ptrCast(@alignCast(context.?));
        self.reads += 1;
        if (self.fail_after) |limit| if (self.pos >= limit) return error.SourceFailed;
        const n = @min(@min(buffer.len, self.step), self.data.len - self.pos);
        @memcpy(buffer[0..n], self.data[self.pos..][0..n]);
        self.pos += n;
        return n;
    }

    fn close(context: ?*anyopaque) void {
        const self: *SliceSource = @ptrCast(@alignCast(context.?));
        self.closes += 1;
    }

    fn stream(self: *SliceSource, length: ?u64) response.BodyStream {
        return .{ .context = self, .length = length, .read = read, .close = close };
    }
};

/// Decodes the chunked body of a single response in `out`.
fn decodeChunked(out: []const u8) ![]u8 {
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(std.testing.allocator);
    var rest = out[std.mem.indexOf(u8, out, "\r\n\r\n").? + 4 ..];
    while (true) {
        const eol = std.mem.indexOf(u8, rest, "\r\n").?;
        const len = try std.fmt.parseInt(usize, rest[0..eol], 16);
        if (len == 0) break;
        try decoded.appendSlice(std.testing.allocator, rest[eol + 2 ..][0..len]);
        rest = rest[eol + 2 + len + 2 ..];
    }
    return decoded.toOwnedSlice(std.testing.allocator);
}

const StreamApp = struct {
    source: *SliceSource,
    length: ?u64,
    status: u16 = 200,

    fn dispatch(self: *const StreamApp, req: *router.Request) !response.Response {
        _ = req;
        var res = response.Response.init(std.testing.allocator);
        errdefer res.deinit();
        try res.setHeader("X-Kept", "yes");
        try res.setHeader("Content-Length", "999");
        try res.streamBody(self.status, "application/pdf", self.source.stream(self.length));
        return res;
    }
};

fn runStream(input: []const u8, app: *const StreamApp) ![]u8 {
    var in = std.Io.Reader.fixed(input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    var server = std.http.Server.init(&in, &out.writer);
    try serveConnection(StreamApp, std.testing.allocator, &server, app, .{});
    return out.toOwnedSlice();
}

test "streamed body with a known length uses Content-Length and keeps the connection" {
    var src: SliceSource = .{ .data = "hello world" };
    const app: StreamApp = .{ .source = &src, .length = 11 };
    const out = try runStream("GET /a HTTP/1.1\r\nHost: x\r\n\r\nGET /b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &app);
    defer std.testing.allocator.free(out);
    // The second request reuses the same source, which is already drained and
    // closed once per response; only the first response carries the body.
    try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "content-length: 11\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "content-length: 999") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "transfer-encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "X-Kept: yes\r\n") != null or std.mem.indexOf(u8, out, "x-kept: yes\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\r\n\r\nhello world") != null);
    try std.testing.expectEqual(@as(usize, 2), src.closes);
}

test "streamed body of unknown length is chunked, or close-delimited for HTTP/1.0" {
    var src: SliceSource = .{ .data = "hello world" };
    const app: StreamApp = .{ .source = &src, .length = null };
    const chunked = try runStream("GET / HTTP/1.1\r\nHost: x\r\n\r\n", &app);
    defer std.testing.allocator.free(chunked);
    try std.testing.expect(std.mem.indexOf(u8, chunked, "transfer-encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, chunked, "content-length") == null);
    try std.testing.expect(std.mem.endsWith(u8, chunked, "0\r\n\r\n"));
    const decoded_small = try decodeChunked(chunked);
    defer std.testing.allocator.free(decoded_small);
    try std.testing.expectEqualStrings("hello world", decoded_small);
    try std.testing.expectEqual(@as(usize, 1), src.closes);

    var src10: SliceSource = .{ .data = "hello world" };
    const app10: StreamApp = .{ .source = &src10, .length = null };
    const old = try runStream("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", &app10);
    defer std.testing.allocator.free(old);
    try std.testing.expect(std.mem.indexOf(u8, old, "transfer-encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, old, "content-length") == null);
    try std.testing.expect(std.mem.indexOf(u8, old, "keep-alive") == null);
    try std.testing.expect(std.mem.endsWith(u8, old, "\r\n\r\nhello world"));
    try std.testing.expectEqual(@as(usize, 1), src10.closes);
}

test "HEAD and bodyless statuses send no streamed body and still close the source" {
    var head_src: SliceSource = .{ .data = "hello world" };
    const head_app: StreamApp = .{ .source = &head_src, .length = 11 };
    const head = try runStream("HEAD / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &head_app);
    defer std.testing.allocator.free(head);
    try std.testing.expect(std.mem.indexOf(u8, head, "content-length: 11\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 0), head_src.reads);
    try std.testing.expectEqual(@as(usize, 1), head_src.closes);

    var nc_src: SliceSource = .{ .data = "hello world" };
    const nc_app: StreamApp = .{ .source = &nc_src, .length = 11, .status = 204 };
    const nc = try runStream("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &nc_app);
    defer std.testing.allocator.free(nc);
    try std.testing.expect(std.mem.startsWith(u8, nc, "HTTP/1.1 204 "));
    try std.testing.expect(std.mem.indexOf(u8, nc, "content-length") == null);
    try std.testing.expect(std.mem.endsWith(u8, nc, "\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 0), nc_src.reads);
    try std.testing.expectEqual(@as(usize, 1), nc_src.closes);
}

test "a streamed body that fails or lies about its length closes the connection" {
    const pipelined = "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n";

    var short_src: SliceSource = .{ .data = "hello" };
    const short_app: StreamApp = .{ .source = &short_src, .length = 11 };
    const short = try runStream(pipelined, &short_app);
    defer std.testing.allocator.free(short);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, short, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, short, "\r\n\r\nhello"));
    try std.testing.expectEqual(@as(usize, 1), short_src.closes);

    var long_src: SliceSource = .{ .data = "hello world!!" };
    const long_app: StreamApp = .{ .source = &long_src, .length = 5 };
    const long = try runStream(pipelined, &long_app);
    defer std.testing.allocator.free(long);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, long, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, long, "hello world") == null);
    try std.testing.expectEqual(@as(usize, 1), long_src.closes);

    var err_src: SliceSource = .{ .data = "hello world", .fail_after = 4 };
    const err_app: StreamApp = .{ .source = &err_src, .length = null };
    const failed = try runStream(pipelined, &err_app);
    defer std.testing.allocator.free(failed);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, failed, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, failed, "0\r\n\r\n") == null);
    try std.testing.expectEqual(@as(usize, 1), err_src.closes);
}

test "a client that disconnects mid-body still releases the source" {
    const data = try std.testing.allocator.alloc(u8, 3 * stream_chunk_bytes);
    defer std.testing.allocator.free(data);
    @memset(data, 'x');
    var src: SliceSource = .{ .data = data, .step = stream_chunk_bytes };
    const app: StreamApp = .{ .source = &src, .length = data.len };
    var in = std.Io.Reader.fixed("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    var sink: [stream_chunk_bytes + 1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&sink);
    var server = std.http.Server.init(&in, &out);
    try serveConnection(StreamApp, std.testing.allocator, &server, &app, .{});
    try std.testing.expect(src.pos < data.len);
    try std.testing.expectEqual(@as(usize, 1), src.closes);
}

test "a multi-chunk streamed body arrives intact" {
    const data = try std.testing.allocator.alloc(u8, 2 * stream_chunk_bytes + 123);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);
    var src: SliceSource = .{ .data = data, .step = stream_chunk_bytes };
    const app: StreamApp = .{ .source = &src, .length = null };
    const out = try runStream("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &app);
    defer std.testing.allocator.free(out);
    const decoded = try decodeChunked(out);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, data, decoded);
}
