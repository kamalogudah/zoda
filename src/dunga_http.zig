//! HTTP/2 bridge between Dunga's Sans-I/O `http2.Engine` and Zoda's `App`.
//!
//! Provides:
//! - `Session`: per-connection multiplexed stream state table tracking request
//!   headers, bodies (buffered or streamed via `BodyStreamHook`/`BodySink`),
//!   allowlisted trailers, `BodyLimitRule`/`BodyTooLargeHook` policy, aggregate
//!   connection memory bounds, receive flow-control credit (including padding),
//!   owned `PreparedDispatch` handoff for bounded concurrent handler execution,
//!   and fair round-robin resumable output (buffered and `BodyStream`) that
//!   tracks connection and stream send windows separately.
//! - `handle` / `handleWithOptions`: convenience wrapper for single complete,
//!   headers-only requests (retained for compatibility with M1 callers).
const std = @import("std");
const zoda = @import("zoda");
pub const dunga = @import("dunga");
pub const driver = @import("dunga_h2_driver.zig");
pub const tls_server = @import("dunga_tls_server.zig");
pub const h3_driver = @import("dunga_h3_driver.zig");
pub const serve = tls_server.serve;
pub const serveHttp3 = h3_driver.serve;
pub const UdpEndpoint = h3_driver.UdpEndpoint;
pub const QuicConfig = h3_driver.QuicConfig;
pub const H3CertificateSource = h3_driver.H3CertificateSource;
pub const H3ServeConfig = h3_driver.H3ServeConfig;
pub const H3Stats = h3_driver.H3Stats;
pub const H3StartupError = h3_driver.H3StartupError;
pub const ServeConfig = tls_server.ServeConfig;
pub const TlsConfig = tls_server.TlsConfig;
pub const CertificateSource = tls_server.CertificateSource;
pub const ProtocolConfig = tls_server.ProtocolConfig;
pub const TlsStats = tls_server.TlsStats;
pub const H2Stats = driver.H2Stats;
pub const StartupError = tls_server.StartupError;

const Engine = dunga.http2.Engine;
const Field = dunga.engine.Field;
const StreamId = dunga.engine.StreamId;
const message = dunga.http.message;
const eql = std.mem.eql;

pub const HandleOptions = struct {
    limits: zoda.request.Limits = .default,
    handler_hooks: ?zoda.transport.HandlerHooks = null,
};

/// Configuration for a multiplexed HTTP/2 `Session`.
pub const SessionConfig = struct {
    request_limits: zoda.request.Limits = .default,
    body_limit_rules: []const zoda.transport.BodyLimitRule = &.{},
    on_body_too_large: ?zoda.transport.BodyTooLargeHook = null,
    body_stream: ?zoda.transport.BodyStreamHook = null,
    handler_hooks: ?zoda.transport.HandlerHooks = null,
    /// Maximum active streams tracked concurrently on one connection.
    max_concurrent_streams: u32 = 100,
    /// Maximum responses queued/sending concurrently on one connection.
    max_pending_responses: usize = 100,
    /// Aggregate byte budget across active request arenas (headers/bodies/trailers)
    /// and pending responses (buffered bodies/headers + stream chunk buffers).
    max_connection_memory_bytes: usize = 4 * 1024 * 1024,
    /// Pull buffer size per streamed response (`response.BodyStream`).
    response_stream_chunk_bytes: usize = 16 * 1024,
    /// Optional runtime stats for tracking active/peak/total HTTP/2 streams
    /// separately from connection counts.
    stats: ?*zoda.server.Stats = null,
};

/// Owned, self-contained request package safe to move to a worker task.
/// Contains zero borrowed engine slices. The caller must call `deinit` once
/// `app.dispatch` returns (even on error or stream cancellation).
pub const PreparedDispatch = struct {
    stream_id: StreamId,
    method: zoda.request.Method,
    is_head: bool,
    arena: *zoda.request.RequestArena,
    body_streamed: bool,
    body_sink: ?*anyopaque,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PreparedDispatch) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
    }

    pub fn requestView(self: *const PreparedDispatch) zoda.router.Request {
        var req = self.arena.requestView(self.method);
        req.body_streamed = self.body_streamed;
        req.body_sink = self.body_sink;
        return req;
    }
};

/// Result returned to `Session.completeDispatch` by the connection owner after
/// `app.dispatch` finishes (inline or on a bounded worker task).
pub const DispatchOutcome = union(enum) {
    response: zoda.response.Response,
    failed,
};

const PendingResponse = struct {
    response: zoda.response.Response,
    is_head: bool,
    headers_sent: bool = false,
    body_offset: usize = 0,
    stream_chunk_buf: ?[]u8 = null,
    stream_chunk_len: usize = 0,
    stream_chunk_offset: usize = 0,
    stream_eof: bool = false,
    stream_total_sent: u64 = 0,

    fn deinit(self: *PendingResponse, allocator: std.mem.Allocator) void {
        if (self.stream_chunk_buf) |buf| {
            allocator.free(buf);
            self.stream_chunk_buf = null;
        }
        self.response.deinit();
    }
};

const StreamPhase = enum {
    receiving_body,
    ready_to_dispatch,
    dispatching,
    sending_response,
    rejected_sending,
};

const StreamState = struct {
    id: StreamId,
    phase: StreamPhase,
    method: zoda.request.Method = .get,
    is_head: bool = false,
    remote_end_stream: bool = false,
    expected_content_length: ?u64 = null,
    received_body_bytes: u64 = 0,
    max_body_bytes: usize = 0,
    arena: ?*zoda.request.RequestArena = null,
    body_buffer: ?zoda.buffering.BoundedAccumulator = null,
    sink: ?zoda.transport.BodySink = null,
    body_streamed: bool = false,
    body_sink_ctx: ?*anyopaque = null,
    pending_response: ?PendingResponse = null,
    pending_consume_bytes: u64 = 0,
    request_memory_bytes: usize = 0,
    response_memory_bytes: usize = 0,
    body_deadline_ns: ?dunga.engine.Instant = null,
};

const PendingCancel = struct {
    stream_id: StreamId,
    error_code: u62,
};

pub const PumpResult = struct {
    made_progress: bool = false,
    completed_streams: usize = 0,
};

/// Per-connection multiplexed HTTP/2 bridge session.
pub const Session = SessionFor(dunga.http2.Engine);

/// Per-connection multiplexed HTTP/3 bridge session reusing Zoda's owned
/// request, dispatch, and response policies.
pub const H3Session = SessionFor(dunga.http3.Engine);

/// Generic per-connection multiplexed bridge session parameterized over a Dunga
/// Sans-I/O protocol engine (`dunga.http2.Engine` or `dunga.http3.Engine`).
///
/// Single-owner (the connection driver). All borrowed engine slices from
/// `HeadersEvent` and `DataEvent` are copied before `onEvent` returns.
pub fn SessionFor(comptime EngineType: type) type {
    return struct {
        const Self = @This();
        const is_http3 = EngineType == dunga.http3.Engine;

        fn mapCancelCode(h2_code: u62) u62 {
            if (!is_http3) return h2_code;
            return switch (h2_code) {
                0x0 => @backingInt(dunga.http3.errors.Code.h3_no_error),
                0x1 => @backingInt(dunga.http3.errors.Code.h3_message_error),
                0x2 => @backingInt(dunga.http3.errors.Code.h3_internal_error),
                0x7 => @backingInt(dunga.http3.errors.Code.h3_request_rejected),
                0x8 => @backingInt(dunga.http3.errors.Code.h3_request_cancelled),
                0xb => @backingInt(dunga.http3.errors.Code.h3_excessive_load),
                else => h2_code,
            };
        }
        allocator: std.mem.Allocator,
        config: SessionConfig,
        streams: std.ArrayList(StreamState) = .empty,
        pending_cancels: std.ArrayList(PendingCancel) = .empty,
        conn_pending_consume_bytes: u64 = 0,
        rr_cursor: usize = 0,
        memory_used: usize = 0,
        peak_memory_bytes: usize = 0,
        pending_response_count: usize = 0,
        pending_responses_peak: usize = 0,
        total_dispatched: usize = 0,
        total_completed: usize = 0,
        total_reset: usize = 0,
        resets_sent: usize = 0,
        memory_limit_rejections: usize = 0,

        pub fn init(allocator: std.mem.Allocator, config: SessionConfig) Self {
            return .{
                .allocator = allocator,
                .config = config,
            };
        }

        /// Cancels and releases all active streams, aborting unfinished sinks,
        /// closing response stream sources, and freeing all request/response storage
        /// exactly once.
        pub fn deinit(self: *Self) void {
            if (self.config.stats) |stats| {
                if (self.streams.items.len > 0) {
                    _ = stats.streams_active.fetchSub(self.streams.items.len, .acq_rel);
                }
            }
            for (self.streams.items) |*stream| {
                self.releaseStreamStorage(stream);
            }
            self.streams.deinit(self.allocator);
            self.pending_cancels.deinit(self.allocator);
            self.pending_response_count = 0;
            self.memory_used = 0;
        }

        pub fn activeStreamCount(self: *const Self) usize {
            return self.streams.items.len;
        }

        pub fn hasReadyDispatch(self: *const Self) bool {
            for (self.streams.items) |*s| {
                if (s.phase == .ready_to_dispatch) return true;
            }
            return false;
        }

        pub fn hasPendingOutputWork(self: *const Self) bool {
            if (self.conn_pending_consume_bytes > 0 or self.pending_cancels.items.len > 0) return true;
            for (self.streams.items) |*s| {
                if (s.pending_consume_bytes > 0) return true;
                if (s.phase == .sending_response or s.phase == .rejected_sending) return true;
            }
            return false;
        }

        pub fn earliestBodyDeadline(self: *const Self) ?dunga.engine.Instant {
            var earliest: ?dunga.engine.Instant = null;
            for (self.streams.items) |*s| {
                if (s.phase == .receiving_body) {
                    earliest = dunga.engine.earliestDeadline(earliest, s.body_deadline_ns);
                }
            }
            return earliest;
        }

        /// Expires any stream whose body-read deadline has passed, aborting its
        /// sink, releasing storage, and queuing `RST_STREAM(CANCEL)` without
        /// disturbing healthy sibling streams.
        pub fn expireBodyDeadlines(self: *Self, now_ns: dunga.engine.Instant) bool {
            var expired_any = false;
            var i: usize = 0;
            while (i < self.streams.items.len) {
                const s = &self.streams.items[i];
                if (s.phase == .receiving_body) {
                    if (s.body_deadline_ns) |deadline| {
                        if (now_ns >= deadline) {
                            const id = s.id;
                            self.cancelAndRemoveAt(i, 0x8); // CANCEL
                            _ = id;
                            expired_any = true;
                            continue;
                        }
                    }
                }
                i += 1;
            }
            return expired_any;
        }

        /// Aborts any streams still in `receiving_body` when the peer closes its
        /// write half (EOF) before sending END_STREAM. Leaves streams that are
        /// already dispatching or sending responses intact.
        pub fn abortIncompleteBodies(self: *Self) void {
            var i: usize = 0;
            while (i < self.streams.items.len) {
                if (self.streams.items[i].phase == .receiving_body) {
                    self.removeStreamOnResetAt(i);
                    continue;
                }
                i += 1;
            }
        }

        /// Reconciles active streams against Dunga's stream registry to detect
        /// peer-initiated `RST_STREAM` frames immediately after `engine.receive`.
        pub fn reconcileClosedStreams(self: *Self, engine: *EngineType) bool {
            if (comptime is_http3) return false;
            const registry = if (engine.conn.stream_registry) |*r| r else return false;
            var removed_any = false;
            var i: usize = 0;
            while (i < self.streams.items.len) {
                const id: u31 = @intCast(self.streams.items[i].id);
                const still_open = if (registry.getStream(id)) |_| true else |_| false;
                if (!still_open) {
                    self.removeStreamOnResetAt(i);
                    removed_any = true;
                    continue;
                }
                i += 1;
            }
            return removed_any;
        }

        /// Processes a single borrowed engine event. Copies all needed bytes before
        /// returning so the caller may safely invoke the engine again.
        pub fn onEvent(
            self: *Self,
            engine: *EngineType,
            event: dunga.engine.Event,
            body_deadline_ns: ?dunga.engine.Instant,
        ) void {
            switch (event) {
                .headers => |h| {
                    if (h.is_trailers) {
                        self.onTrailers(h);
                    } else {
                        self.onRequestHeaders(h, body_deadline_ns);
                    }
                },
                .data => |d| self.onData(d),
                .stream_reset => |r| self.onStreamReset(r.stream_id),
                .ready, .peer_settings_applied, .window_update, .goaway, .timeout, .closed => {},
            }
            // Best-effort reconcile if engine closed any stream during event handling.
            _ = engine;
        }

        /// Pops the next stream in `ready_to_dispatch` state and transfers
        /// ownership of its `RequestArena` into a `PreparedDispatch`.
        /// Transitions the stream to `.dispatching` so it can never be dispatched twice.
        pub fn takeReadyDispatch(self: *Self) ?PreparedDispatch {
            for (self.streams.items) |*s| {
                if (s.phase != .ready_to_dispatch) continue;
                const arena = s.arena orelse continue;
                s.arena = null;
                s.phase = .dispatching;
                self.total_dispatched += 1;
                return .{
                    .stream_id = s.id,
                    .method = s.method,
                    .is_head = s.is_head,
                    .arena = arena,
                    .body_streamed = s.body_streamed,
                    .body_sink = s.body_sink_ctx,
                    .allocator = self.allocator,
                };
            }
            return null;
        }

        /// Attaches the owned dispatch result for `stream_id` to the connection's
        /// resumable output table. If the stream was reset/cancelled while the
        /// handler was running, the late response is ignored and released exactly once.
        pub fn completeDispatch(self: *Self, stream_id: StreamId, outcome: DispatchOutcome) void {
            const idx = self.findIndex(stream_id) orelse {
                // Stream was cancelled/reset while worker ran: release late result once.
                switch (outcome) {
                    .response => |res| {
                        var owned = res;
                        owned.deinit();
                    },
                    .failed => {},
                }
                return;
            };
            const s = &self.streams.items[idx];
            if (s.phase != .dispatching) {
                switch (outcome) {
                    .response => |res| {
                        var owned = res;
                        owned.deinit();
                    },
                    .failed => {},
                }
                return;
            }
            // Request arena was already destroyed by the worker/caller when dispatch finished.
            self.releaseRequestMemory(s);

            switch (outcome) {
                .response => |res| {
                    var owned = res;
                    if (owned.status_code < 200 or owned.status_code > 599) {
                        owned.deinit();
                        self.attachBareErrorOrCancel(idx, 500, .sending_response);
                        return;
                    }
                    self.attachResponseOrCancel(idx, owned, .sending_response);
                },
                .failed => {
                    self.attachBareErrorOrCancel(idx, 500, .sending_response);
                },
            }
        }

        /// Convenience synchronous dispatcher for single-threaded / in-memory drivers:
        /// dispatches all ready streams inline once each.
        pub fn dispatchReadyInline(self: *Self, app: anytype) usize {
            var count: usize = 0;
            while (self.takeReadyDispatch()) |prepared_val| {
                var prepared = prepared_val;
                var req = prepared.requestView();
                const outcome: DispatchOutcome = blk: {
                    const res = if (self.config.handler_hooks) |hooks| inner: {
                        hooks.begin(hooks.context);
                        defer hooks.end(hooks.context);
                        break :inner app.dispatch(&req);
                    } else app.dispatch(&req);
                    break :blk if (res) |r| .{ .response = r } else |_| .failed;
                };
                const sid = prepared.stream_id;
                prepared.deinit();
                self.completeDispatch(sid, outcome);
                count += 1;
            }
            return count;
        }

        /// Advances receive-credit WINDOW_UPDATEs, pending stream cancellations,
        /// and resumable response output across all streams in fair round-robin order.
        ///
        /// Tracks connection send window and per-stream send window separately so
        /// one stalled stream cannot starve sibling streams with available credit.
        pub fn pumpOutput(self: *Self, engine: *EngineType) PumpResult {
            var result: PumpResult = .{};
            if (engine.state() == .closed or engine.state() == .canceled) return result;

            // 1. Return receive flow-control credit (connection-level first, then per-stream).
            if (self.flushConsumeCredits(engine)) {
                result.made_progress = true;
            }

            // 2. Flush any deferred RST_STREAM cancellations.
            if (self.flushPendingCancels(engine)) {
                result.made_progress = true;
            }

            // 3. Fair round-robin across streams with pending responses.
            const n = self.streams.items.len;
            if (n == 0) return result;
            if (self.rr_cursor >= n) self.rr_cursor = 0;

            var visited: usize = 0;
            var idx = self.rr_cursor;
            while (visited < self.streams.items.len and self.streams.items.len > 0) {
                if (idx >= self.streams.items.len) idx = 0;
                const s = &self.streams.items[idx];
                if (s.phase != .sending_response and s.phase != .rejected_sending) {
                    idx = (idx + 1) % self.streams.items.len;
                    visited += 1;
                    continue;
                }

                switch (self.pumpStreamResponse(engine, idx)) {
                    .completed => {
                        result.made_progress = true;
                        result.completed_streams += 1;
                        // Stream at `idx` was removed; keep `idx` at next element.
                        if (self.streams.items.len > 0) {
                            self.rr_cursor = idx % self.streams.items.len;
                        } else {
                            self.rr_cursor = 0;
                        }
                        // Do not increment `visited` since list shrank, or cap safely.
                        continue;
                    },
                    .progressed => {
                        result.made_progress = true;
                        // Advance cursor past this stream so sibling streams get fair turns.
                        idx = (idx + 1) % self.streams.items.len;
                        self.rr_cursor = idx;
                        visited += 1;
                    },
                    .blocked_stream_window => {
                        // This stream's own send window is 0; skip it so siblings with credit proceed!
                        idx = (idx + 1) % self.streams.items.len;
                        visited += 1;
                    },
                    .blocked_conn_window => {
                        // Connection send window is 0: other streams still needing HEADERS
                        // or 0-byte END_STREAM may still make progress, so continue scanning.
                        idx = (idx + 1) % self.streams.items.len;
                        visited += 1;
                    },
                    .blocked_output => {
                        // Engine output queue is full: stop until caller polls output.
                        self.rr_cursor = idx;
                        break;
                    },
                }
            }

            return result;
        }

        // ========================================================================
        // Inbound event handlers
        // ========================================================================

        fn onRequestHeaders(
            self: *Self,
            event: dunga.engine.HeadersEvent,
            body_deadline_ns: ?dunga.engine.Instant,
        ) void {
            if (self.findIndex(event.stream_id) != null) {
                self.queueCancel(event.stream_id, 0x1); // PROTOCOL_ERROR
                return;
            }
            if (self.streams.items.len >= self.config.max_concurrent_streams) {
                self.queueCancel(event.stream_id, 0x7); // REFUSED_STREAM
                return;
            }

            const limits = self.config.request_limits;
            const head = message.validateRequestFields(event.fields) catch {
                self.queueCancel(event.stream_id, 0x1); // PROTOCOL_ERROR
                return;
            };
            if (head.is_connect) {
                self.queueCancel(event.stream_id, 0x1);
                return;
            }
            const method = methodOf(head.method) catch {
                self.queueCancel(event.stream_id, 0x1);
                return;
            };
            const path = head.path orelse {
                self.queueCancel(event.stream_id, 0x1);
                return;
            };

            // Check header count, header bytes, and host presence BEFORE allocating.
            var host: ?[]const u8 = head.authority;
            var header_count: usize = 0;
            var header_bytes: usize = 0;
            for (event.fields) |field| {
                if (field.name[0] == ':') continue;
                if (eql(u8, field.name, "host")) {
                    host = field.value;
                    continue;
                }
                header_count += 1;
                const field_len = std.math.add(usize, field.name.len, field.value.len) catch {
                    self.rejectBeforeStream(event.stream_id, event.end_stream, 431);
                    return;
                };
                header_bytes = std.math.add(usize, header_bytes, field_len) catch {
                    self.rejectBeforeStream(event.stream_id, event.end_stream, 431);
                    return;
                };
            }
            const resolved_host = host orelse {
                self.rejectBeforeStream(event.stream_id, event.end_stream, 400);
                return;
            };
            header_count += 1;
            header_bytes = std.math.add(usize, header_bytes, "host".len + resolved_host.len) catch {
                self.rejectBeforeStream(event.stream_id, event.end_stream, 431);
                return;
            };
            if (header_count > limits.max_headers or header_bytes > limits.header_bytes) {
                self.rejectBeforeStream(event.stream_id, event.end_stream, 431);
                return;
            }

            // Check aggregate connection memory budget BEFORE allocating RequestArena.
            const est_head_bytes = std.math.add(usize, path.len, header_bytes) catch {
                self.queueCancel(event.stream_id, 0xb); // ENHANCE_YOUR_CALM
                return;
            };
            if (!self.canReserveMemory(est_head_bytes)) {
                self.queueCancel(event.stream_id, 0xb); // ENHANCE_YOUR_CALM
                return;
            }

            // Allocate RequestArena on the heap so it has a stable address for PreparedDispatch.
            const arena = self.allocator.create(zoda.request.RequestArena) catch {
                self.queueCancel(event.stream_id, 0x2); // INTERNAL_ERROR
                return;
            };
            arena.* = zoda.request.parseOriginForm(self.allocator, limits, path) catch |err| {
                self.allocator.destroy(arena);
                self.rejectBeforeStream(event.stream_id, event.end_stream, zoda.buffering.parseErrorStatus(err));
                return;
            };
            var arena_owned = true;
            errdefer if (arena_owned) {
                arena.deinit();
                self.allocator.destroy(arena);
            };

            // Copy headers into arena (borrowing event.fields only during this call).
            const hdr_al = arena.allocator();
            const tmp_headers = hdr_al.alloc(zoda.request.Header, header_count) catch {
                arena.deinit();
                self.allocator.destroy(arena);
                self.rejectBeforeStream(event.stream_id, event.end_stream, 500);
                return;
            };
            var idx: usize = 0;
            for (event.fields) |field| {
                if (field.name[0] == ':') continue;
                if (eql(u8, field.name, "host")) continue;
                tmp_headers[idx] = .{ .name = field.name, .value = field.value };
                idx += 1;
            }
            tmp_headers[idx] = .{ .name = "host", .value = resolved_host };
            arena.copyHeaders(tmp_headers) catch |err| {
                arena.deinit();
                self.allocator.destroy(arena);
                self.rejectBeforeStream(event.stream_id, event.end_stream, zoda.buffering.requestHeaderStatus(err));
                return;
            };

            // Effective per-route body limit decided from decoded segments before reading body.
            const max_body = zoda.transport.bodyLimitFor(
                self.config.body_limit_rules,
                arena.segments,
                limits.max_body_bytes,
            );

            // Content-Length consistency check if END_STREAM is already set.
            if (event.end_stream) {
                if (head.content_length) |cl| {
                    if (cl != 0) {
                        arena.deinit();
                        self.allocator.destroy(arena);
                        self.rejectBeforeStream(event.stream_id, true, 400);
                        return;
                    }
                }
            }

            // Check declared Content-Length against effective body limit BEFORE reading any DATA.
            if (head.content_length) |cl| {
                if (cl > max_body) {
                    var head_view = arena.requestView(method);
                    const resp = self.renderBodyTooLarge(&head_view, max_body);
                    arena.deinit();
                    self.allocator.destroy(arena);
                    self.createRejectedStream(event.stream_id, head.is_head, event.end_stream, resp);
                    return;
                }
            }

            // Open BodySink if configured and the request may carry a body.
            var sink_open: ?zoda.transport.BodySink = null;
            var body_streamed = false;
            var body_sink_ctx: ?*anyopaque = null;
            const may_have_body = !event.end_stream or (head.content_length != null and head.content_length.? != 0);
            if (may_have_body) {
                if (self.config.body_stream) |hook| {
                    var head_view = arena.requestView(method);
                    const opened = hook.open(hook.context, &head_view, arena.allocator(), max_body) catch {
                        arena.deinit();
                        self.allocator.destroy(arena);
                        self.rejectBeforeStream(event.stream_id, event.end_stream, 500);
                        return;
                    };
                    if (opened) |sink| {
                        sink_open = sink;
                        body_streamed = true;
                        body_sink_ctx = sink.context;
                    }
                }
            }

            var body_buf: ?zoda.buffering.BoundedAccumulator = null;
            if (!event.end_stream and !body_streamed) {
                body_buf = zoda.buffering.BoundedAccumulator.init(arena.allocator(), max_body);
            }

            self.streams.append(self.allocator, .{
                .id = event.stream_id,
                .phase = if (event.end_stream) .ready_to_dispatch else .receiving_body,
                .method = method,
                .is_head = head.is_head,
                .remote_end_stream = event.end_stream,
                .expected_content_length = head.content_length,
                .received_body_bytes = 0,
                .max_body_bytes = max_body,
                .arena = arena,
                .body_buffer = body_buf,
                .sink = sink_open,
                .body_streamed = body_streamed,
                .body_sink_ctx = body_sink_ctx,
                .request_memory_bytes = est_head_bytes,
                .body_deadline_ns = if (event.end_stream) null else body_deadline_ns,
            }) catch {
                if (sink_open) |sink| sink.abort(sink.context);
                arena.deinit();
                self.allocator.destroy(arena);
                self.queueCancel(event.stream_id, 0x2);
                return;
            };
            arena_owned = false;
            self.recordStreamOpened();
            self.addMemory(est_head_bytes);
        }

        fn onData(self: *Self, event: dunga.engine.DataEvent) void {
            const idx = self.findIndex(event.stream_id) orelse {
                // Unknown or already-removed stream: still return connection flow-control credit!
                if (event.flow_bytes > 0) self.conn_pending_consume_bytes += event.flow_bytes;
                return;
            };

            const s = &self.streams.items[idx];
            if (event.end_stream) s.remote_end_stream = true;

            // Account for receive flow-control credit (including padding).
            if (event.flow_bytes > 0) {
                if (!event.end_stream and s.phase == .receiving_body) {
                    s.pending_consume_bytes += event.flow_bytes;
                } else {
                    self.conn_pending_consume_bytes += event.flow_bytes;
                }
            }

            if (s.phase != .receiving_body) {
                // Already rejected (e.g. 413 on HEADERS): discard DATA, never dispatch.
                return;
            }

            const new_total = std.math.add(u64, s.received_body_bytes, event.bytes.len) catch {
                self.rejectActiveBody(idx, 413, true);
                return;
            };

            // Check declared Content-Length before accepting bytes.
            if (s.expected_content_length) |cl| {
                if (new_total > cl) {
                    self.rejectActiveBody(idx, 400, false);
                    return;
                }
            }

            // Check effective per-route body limit before allocating/writing.
            if (new_total > s.max_body_bytes) {
                self.rejectActiveBody(idx, 413, true);
                return;
            }

            if (event.bytes.len > 0) {
                if (s.sink) |sink| {
                    sink.write(sink.context, event.bytes) catch |err| {
                        const status: u16 = if (err == error.InvalidBody) 400 else 500;
                        self.rejectActiveBody(idx, status, false);
                        return;
                    };
                } else {
                    // Check aggregate connection memory bound BEFORE copying DATA.
                    if (!self.canReserveMemory(event.bytes.len)) {
                        self.cancelAndRemoveAt(idx, 0xb); // ENHANCE_YOUR_CALM
                        return;
                    }
                    s.body_buffer.?.append(event.bytes) catch |err| switch (err) {
                        error.BodyTooLarge => {
                            self.rejectActiveBody(idx, 413, true);
                            return;
                        },
                        error.OutOfMemory => {
                            self.rejectActiveBody(idx, 500, false);
                            return;
                        },
                    };
                    s.request_memory_bytes += event.bytes.len;
                    self.addMemory(event.bytes.len);
                }
                s.received_body_bytes = new_total;
            }

            if (event.end_stream) {
                self.finalizeRequestBody(idx);
            }
        }

        fn onTrailers(self: *Self, event: dunga.engine.HeadersEvent) void {
            const idx = self.findIndex(event.stream_id) orelse return;
            const s = &self.streams.items[idx];
            if (event.end_stream) s.remote_end_stream = true;

            if (s.phase != .receiving_body) return;
            if (!event.end_stream) {
                self.rejectActiveBody(idx, 400, false);
                return;
            }

            const limits = self.config.request_limits;

            // Validate trailers strictly and check limits BEFORE allocating.
            if (event.fields.len > limits.max_trailers) {
                self.rejectActiveBody(idx, 431, false);
                return;
            }
            var total_trailer_bytes: usize = 0;
            for (event.fields, 0..) |f, fi| {
                if (f.name.len == 0 or f.name[0] == ':') {
                    self.rejectActiveBody(idx, 400, false);
                    return;
                }
                if (!message.isFieldNameValid(f.name) or !message.isFieldValueValid(f.value)) {
                    self.rejectActiveBody(idx, 400, false);
                    return;
                }
                if (!zoda.transport.trailerAllowed(f.name)) {
                    self.rejectActiveBody(idx, 400, false);
                    return;
                }
                // Reject duplicate trailer names (case-insensitive).
                for (event.fields[0..fi]) |prev| {
                    if (std.ascii.eqlIgnoreCase(prev.name, f.name)) {
                        self.rejectActiveBody(idx, 400, false);
                        return;
                    }
                }
                const flen = std.math.add(usize, f.name.len, f.value.len) catch {
                    self.rejectActiveBody(idx, 431, false);
                    return;
                };
                total_trailer_bytes = std.math.add(usize, total_trailer_bytes, flen) catch {
                    self.rejectActiveBody(idx, 431, false);
                    return;
                };
            }
            if (total_trailer_bytes > limits.trailer_bytes) {
                self.rejectActiveBody(idx, 431, false);
                return;
            }
            if (!self.canReserveMemory(total_trailer_bytes)) {
                self.cancelAndRemoveAt(idx, 0xb); // ENHANCE_YOUR_CALM
                return;
            }

            // Copy allowlisted trailers into RequestArena.trailers (separate from headers).
            const arena = s.arena.?;
            const al = arena.allocator();
            const copied = al.alloc(zoda.request.Trailer, event.fields.len) catch {
                self.rejectActiveBody(idx, 500, false);
                return;
            };
            for (event.fields, 0..) |f, fi| {
                copied[fi] = .{
                    .name = al.dupe(u8, f.name) catch {
                        self.rejectActiveBody(idx, 500, false);
                        return;
                    },
                    .value = al.dupe(u8, f.value) catch {
                        self.rejectActiveBody(idx, 500, false);
                        return;
                    },
                };
            }
            arena.trailers = copied;
            s.request_memory_bytes += total_trailer_bytes;
            self.addMemory(total_trailer_bytes);

            self.finalizeRequestBody(idx);
        }

        fn finalizeRequestBody(self: *Self, idx: usize) void {
            const s = &self.streams.items[idx];
            // Verify Content-Length exact match.
            if (s.expected_content_length) |cl| {
                if (s.received_body_bytes != cl) {
                    self.rejectActiveBody(idx, 400, false);
                    return;
                }
            }
            // Finalize buffered body or finish BodySink.
            if (s.sink) |sink| {
                // Clear sink before calling finish: per BodySink contract, do not
                // abort after finish even if finish fails.
                s.sink = null;
                sink.finish(sink.context) catch |err| {
                    const status: u16 = if (err == error.InvalidBody) 400 else 500;
                    self.rejectActiveBody(idx, status, false);
                    return;
                };
            } else if (s.body_buffer) |*buf| {
                s.arena.?.body = buf.toOwnedSlice() catch {
                    self.rejectActiveBody(idx, 500, false);
                    return;
                };
                s.body_buffer = null;
            }

            // Transfer any stream-level unconsumed credit to connection-level now that
            // the remote side has closed its write half.
            if (s.pending_consume_bytes > 0) {
                self.conn_pending_consume_bytes += s.pending_consume_bytes;
                s.pending_consume_bytes = 0;
            }
            s.body_deadline_ns = null;
            s.phase = .ready_to_dispatch;
        }

        fn onStreamReset(self: *Self, stream_id: StreamId) void {
            const idx = self.findIndex(stream_id) orelse return;
            self.removeStreamOnResetAt(idx);
        }

        // ========================================================================
        // Rejection & cleanup helpers
        // ========================================================================

        fn renderBodyTooLarge(
            self: *Self,
            head_view: *zoda.router.Request,
            limit: usize,
        ) zoda.response.Response {
            if (self.config.on_body_too_large) |hook| render: {
                var res = hook.render(hook.context, head_view, limit) catch break :render;
                if (res.status_code < 200 or res.status_code > 599) {
                    res.deinit();
                    break :render;
                }
                return res;
            }
            var bare = zoda.response.Response.init(self.allocator);
            bare.status_code = 413;
            bare.handled = true;
            return bare;
        }

        fn rejectBeforeStream(self: *Self, stream_id: StreamId, remote_end_stream: bool, status_code: u16) void {
            var bare = zoda.response.Response.init(self.allocator);
            bare.status_code = status_code;
            bare.handled = true;
            self.createRejectedStream(stream_id, false, remote_end_stream, bare);
        }

        fn createRejectedStream(
            self: *Self,
            stream_id: StreamId,
            is_head: bool,
            remote_end_stream: bool,
            res: zoda.response.Response,
        ) void {
            var owned = res;
            const resp_bytes = responseMemoryBytes(&owned);
            if (self.pending_response_count >= self.config.max_pending_responses or !self.canReserveMemory(resp_bytes)) {
                self.memory_limit_rejections += 1;
                owned.deinit();
                self.queueCancel(stream_id, 0xb); // ENHANCE_YOUR_CALM
                return;
            }
            self.streams.append(self.allocator, .{
                .id = stream_id,
                .phase = .rejected_sending,
                .is_head = is_head,
                .remote_end_stream = remote_end_stream,
                .pending_response = .{
                    .response = owned,
                    .is_head = is_head,
                },
                .response_memory_bytes = resp_bytes,
            }) catch {
                owned.deinit();
                self.queueCancel(stream_id, 0x2);
                return;
            };
            self.recordStreamOpened();
            self.pending_response_count += 1;
            if (self.pending_response_count > self.pending_responses_peak) {
                self.pending_responses_peak = self.pending_response_count;
            }
            self.addMemory(resp_bytes);
        }

        fn rejectActiveBody(self: *Self, idx: usize, status_code: u16, use_too_large_hook: bool) void {
            const s = &self.streams.items[idx];
            // Abort any unfinished sink immediately.
            if (s.sink) |sink| {
                s.sink = null;
                sink.abort(sink.context);
            }
            // Transfer any stream credit to connection level.
            if (s.pending_consume_bytes > 0) {
                self.conn_pending_consume_bytes += s.pending_consume_bytes;
                s.pending_consume_bytes = 0;
            }
            // Build rejection response (running on_body_too_large with head view before destroying arena).
            const resp: zoda.response.Response = if (use_too_large_hook) blk: {
                var head_view = s.arena.?.requestView(s.method);
                head_view.body = &.{};
                break :blk self.renderBodyTooLarge(&head_view, s.max_body_bytes);
            } else blk: {
                var bare = zoda.response.Response.init(self.allocator);
                bare.status_code = status_code;
                bare.handled = true;
                break :blk bare;
            };
            // Release request storage immediately.
            self.releaseRequestStorage(s);
            self.attachResponseOrCancel(idx, resp, .rejected_sending);
        }

        fn attachBareErrorOrCancel(self: *Self, idx: usize, status_code: u16, phase: StreamPhase) void {
            var bare = zoda.response.Response.init(self.allocator);
            bare.status_code = status_code;
            bare.handled = true;
            self.attachResponseOrCancel(idx, bare, phase);
        }

        fn attachResponseOrCancel(
            self: *Self,
            idx: usize,
            res: zoda.response.Response,
            phase: StreamPhase,
        ) void {
            var owned = res;
            const resp_bytes = responseMemoryBytes(&owned);
            if (self.pending_response_count >= self.config.max_pending_responses or !self.canReserveMemory(resp_bytes)) {
                self.memory_limit_rejections += 1;
                owned.deinit();
                self.cancelAndRemoveAt(idx, 0xb); // ENHANCE_YOUR_CALM
                return;
            }
            const s = &self.streams.items[idx];
            s.phase = phase;
            s.pending_response = .{
                .response = owned,
                .is_head = s.is_head,
            };
            s.response_memory_bytes = resp_bytes;
            self.pending_response_count += 1;
            if (self.pending_response_count > self.pending_responses_peak) {
                self.pending_responses_peak = self.pending_response_count;
            }
            self.addMemory(resp_bytes);
        }

        fn cancelAndRemoveAt(self: *Self, idx: usize, error_code: u62) void {
            const id = self.streams.items[idx].id;
            self.removeStreamAt(idx);
            self.queueCancel(id, error_code);
        }

        fn removeStreamOnResetAt(self: *Self, idx: usize) void {
            self.total_reset += 1;
            self.removeStreamAt(idx);
        }

        fn removeStreamAt(self: *Self, idx: usize) void {
            var s = self.streams.orderedRemove(idx);
            if (self.config.stats) |stats| {
                _ = stats.streams_active.fetchSub(1, .acq_rel);
            }
            if (s.pending_consume_bytes > 0) {
                self.conn_pending_consume_bytes += s.pending_consume_bytes;
                s.pending_consume_bytes = 0;
            }
            if (s.pending_response != null) {
                self.pending_response_count -= 1;
            }
            self.releaseStreamStorage(&s);
        }

        fn recordStreamOpened(self: *const Self) void {
            if (self.config.stats) |stats| {
                const prev = stats.streams_active.fetchAdd(1, .acq_rel);
                _ = stats.streams_peak.fetchMax(prev + 1, .monotonic);
                _ = stats.streams_total.fetchAdd(1, .monotonic);
            }
        }

        fn releaseStreamStorage(self: *Self, s: *StreamState) void {
            self.releaseRequestStorage(s);
            if (s.pending_response) |*resp| {
                resp.deinit(self.allocator);
                s.pending_response = null;
            }
            self.subMemory(s.response_memory_bytes);
            s.response_memory_bytes = 0;
        }

        fn releaseRequestStorage(self: *Self, s: *StreamState) void {
            if (s.sink) |sink| {
                s.sink = null;
                sink.abort(sink.context);
            }
            // body_buffer uses arena's allocator, so just clear reference before destroying arena.
            s.body_buffer = null;
            if (s.arena) |arena| {
                s.arena = null;
                arena.deinit();
                self.allocator.destroy(arena);
            }
            self.releaseRequestMemory(s);
        }

        fn releaseRequestMemory(self: *Self, s: *StreamState) void {
            self.subMemory(s.request_memory_bytes);
            s.request_memory_bytes = 0;
        }

        fn queueCancel(self: *Self, stream_id: StreamId, error_code: u62) void {
            for (self.pending_cancels.items) |c| {
                if (c.stream_id == stream_id) return;
            }
            self.resets_sent += 1;
            self.pending_cancels.append(self.allocator, .{
                .stream_id = stream_id,
                .error_code = mapCancelCode(error_code),
            }) catch {};
        }

        // ========================================================================
        // Outbound pumping (credits, cancels, resumable responses)
        // ========================================================================

        fn flushConsumeCredits(self: *Self, engine: *EngineType) bool {
            if (comptime is_http3) {
                self.conn_pending_consume_bytes = 0;
                for (self.streams.items) |*s| {
                    s.pending_consume_bytes = 0;
                }
                return false;
            }
            var progressed = false;

            // Connection-level credit first.
            while (self.conn_pending_consume_bytes > 0) {
                const chunk: u32 = @intCast(@min(self.conn_pending_consume_bytes, @as(u64, std.math.maxInt(u31))));
                _ = engine.send(.{ .consume_data = .{ .stream_id = 0, .bytes = chunk } }) catch |err| switch (err) {
                    error.WouldBlock => return progressed,
                    else => {
                        self.conn_pending_consume_bytes = 0;
                        break;
                    },
                };
                self.conn_pending_consume_bytes -= chunk;
                progressed = true;
            }

            // Per-stream credit for streams still receiving DATA.
            for (self.streams.items) |*s| {
                while (s.pending_consume_bytes > 0) {
                    const chunk: u32 = @intCast(@min(s.pending_consume_bytes, @as(u64, std.math.maxInt(u31))));
                    const target_stream: StreamId = if (s.remote_end_stream or s.phase != .receiving_body) 0 else s.id;
                    _ = engine.send(.{ .consume_data = .{ .stream_id = target_stream, .bytes = chunk } }) catch |err| switch (err) {
                        error.WouldBlock => return progressed,
                        error.InvalidState => {
                            // Stream closed in engine; fall back to connection-level credit.
                            self.conn_pending_consume_bytes += s.pending_consume_bytes;
                            s.pending_consume_bytes = 0;
                            break;
                        },
                        else => {
                            s.pending_consume_bytes = 0;
                            break;
                        },
                    };
                    s.pending_consume_bytes -= chunk;
                    progressed = true;
                }
            }
            return progressed;
        }

        fn flushPendingCancels(self: *Self, engine: *EngineType) bool {
            var progressed = false;
            while (self.pending_cancels.items.len > 0) {
                const item = self.pending_cancels.items[0];
                _ = engine.send(.{ .cancel_stream = .{
                    .stream_id = item.stream_id,
                    .error_code = item.error_code,
                } }) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => {
                        _ = self.pending_cancels.orderedRemove(0);
                        continue;
                    },
                };
                _ = self.pending_cancels.orderedRemove(0);
                progressed = true;
            }
            return progressed;
        }

        const StreamPumpOutcome = enum {
            completed,
            progressed,
            blocked_stream_window,
            blocked_conn_window,
            blocked_output,
        };

        fn pumpStreamResponse(self: *Self, engine: *EngineType, idx: usize) StreamPumpOutcome {
            const s = &self.streams.items[idx];
            const resp = &(s.pending_response orelse {
                self.removeStreamAt(idx);
                return .completed;
            });
            const res = &resp.response;
            const no_body = message.responseHasNoContent(res.status_code, resp.is_head) or
                res.status_code == 205 or
                (res.stream == null and res.body.len == 0);

            // Step A: Send response HEADERS once.
            if (!resp.headers_sent) {
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                const al = scratch.allocator();

                const fields = buildResponseFields(al, res, no_body) catch {
                    self.cancelAndRemoveAt(idx, 0x2); // INTERNAL_ERROR
                    return .completed;
                };
                _ = engine.send(.{ .send_headers = .{
                    .stream_id = s.id,
                    .fields = fields,
                    .end_stream = no_body,
                } }) catch |err| switch (err) {
                    error.WouldBlock => return .blocked_output,
                    else => {
                        self.removeStreamAt(idx);
                        return .completed;
                    },
                };
                resp.headers_sent = true;
                if (no_body) {
                    self.finishResponseStream(idx);
                    return .completed;
                }
                return .progressed;
            }

            // Step B: Send buffered body with resumable offset.
            if (res.stream == null) {
                const remaining = res.body[resp.body_offset..];
                if (remaining.len > 0) {
                    if (self.checkSendWindowBlock(engine, s.id)) |block| return block;
                }
                const sent = engine.send(.{ .send_data = .{
                    .stream_id = s.id,
                    .data = remaining,
                    .end_stream = true,
                } }) catch |err| switch (err) {
                    error.WouldBlock => return self.checkSendWindowBlock(engine, s.id) orelse .blocked_output,
                    else => {
                        self.removeStreamAt(idx);
                        return .completed;
                    },
                };
                resp.body_offset += sent.accepted_bytes;
                if (resp.body_offset == res.body.len) {
                    self.finishResponseStream(idx);
                    return .completed;
                }
                return .progressed;
            }

            // Step C: Send streamed response (`response.BodyStream`) without ever
            // pulling another chunk while pending bytes remain.
            const body_stream = res.stream.?;
            if (resp.stream_chunk_offset < resp.stream_chunk_len) {
                if (self.checkSendWindowBlock(engine, s.id)) |block| return block;
                const pending = resp.stream_chunk_buf.?[resp.stream_chunk_offset..resp.stream_chunk_len];
                const sent = engine.send(.{ .send_data = .{
                    .stream_id = s.id,
                    .data = pending,
                    .end_stream = false,
                } }) catch |err| switch (err) {
                    error.WouldBlock => return self.checkSendWindowBlock(engine, s.id) orelse .blocked_output,
                    else => {
                        self.removeStreamAt(idx);
                        return .completed;
                    },
                };
                resp.stream_chunk_offset += sent.accepted_bytes;
                return .progressed;
            }

            if (resp.stream_eof) {
                _ = engine.send(.{ .send_data = .{
                    .stream_id = s.id,
                    .data = &.{},
                    .end_stream = true,
                } }) catch |err| switch (err) {
                    error.WouldBlock => return .blocked_output,
                    else => {
                        self.removeStreamAt(idx);
                        return .completed;
                    },
                };
                self.finishResponseStream(idx);
                return .completed;
            }

            // Only pull a new chunk when we have flow-control credit and output space,
            // so we don't allocate/buffer chunks prematurely for a stalled stream.
            if (self.checkSendWindowBlock(engine, s.id)) |block| return block;
            if (comptime !is_http3) {
                if (engine.output.freeSpace() <= 9) return .blocked_output;
            }

            if (resp.stream_chunk_buf == null) {
                const chunk_size = @max(@as(usize, 1), self.config.response_stream_chunk_bytes);
                if (!self.canReserveMemory(chunk_size)) {
                    self.cancelAndRemoveAt(idx, 0xb); // ENHANCE_YOUR_CALM
                    return .completed;
                }
                resp.stream_chunk_buf = self.allocator.alloc(u8, chunk_size) catch {
                    self.cancelAndRemoveAt(idx, 0x2);
                    return .completed;
                };
                s.response_memory_bytes += chunk_size;
                self.addMemory(chunk_size);
            }

            const buf = resp.stream_chunk_buf.?;
            const n = body_stream.read(body_stream.context, buf) catch {
                self.cancelAndRemoveAt(idx, 0x2); // INTERNAL_ERROR
                return .completed;
            };
            if (n == 0) {
                if (body_stream.length) |expected_len| {
                    if (resp.stream_total_sent != expected_len) {
                        self.cancelAndRemoveAt(idx, 0x2);
                        return .completed;
                    }
                }
                resp.stream_eof = true;
                _ = engine.send(.{ .send_data = .{
                    .stream_id = s.id,
                    .data = &.{},
                    .end_stream = true,
                } }) catch |err| switch (err) {
                    error.WouldBlock => return .blocked_output,
                    else => {
                        self.removeStreamAt(idx);
                        return .completed;
                    },
                };
                self.finishResponseStream(idx);
                return .completed;
            }

            if (body_stream.length) |expected_len| {
                if (n > expected_len - resp.stream_total_sent) {
                    self.cancelAndRemoveAt(idx, 0x2);
                    return .completed;
                }
            }
            resp.stream_total_sent += n;
            resp.stream_chunk_len = n;
            resp.stream_chunk_offset = 0;

            const sent = engine.send(.{ .send_data = .{
                .stream_id = s.id,
                .data = buf[0..n],
                .end_stream = false,
            } }) catch |err| switch (err) {
                error.WouldBlock => return self.checkSendWindowBlock(engine, s.id) orelse .blocked_output,
                else => {
                    self.removeStreamAt(idx);
                    return .completed;
                },
            };
            resp.stream_chunk_offset += sent.accepted_bytes;
            return .progressed;
        }

        fn checkSendWindowBlock(self: *const Self, engine: *EngineType, stream_id: StreamId) ?StreamPumpOutcome {
            _ = self;
            if (comptime is_http3) return null;
            const conn_win = engine.conn.send_window.available();
            if (conn_win == 0) return .blocked_conn_window;
            if (engine.conn.stream_registry) |*registry| {
                const st = registry.getStream(@intCast(stream_id)) catch return null;
                if (st.send_window.available() == 0) return .blocked_stream_window;
            }
            return null;
        }

        fn finishResponseStream(self: *Self, idx: usize) void {
            const s = &self.streams.items[idx];
            const id = s.id;
            const needs_rst_no_error = !s.remote_end_stream;
            self.total_completed += 1;
            self.removeStreamAt(idx);
            // RFC 9113 §8.1: if we finished sending a response (e.g. 413 rejection)
            // before receiving the peer's END_STREAM, send RST_STREAM(NO_ERROR).
            // On HTTP/3 (RFC 9114 §4.1), do NOT reset the send half after queuing
            // a response; QUIC's receive half is closed independently.
            if (comptime !is_http3) {
                if (needs_rst_no_error) {
                    self.queueCancel(id, 0x0); // NO_ERROR
                }
            }
        }

        // ========================================================================
        // Memory & lookup helpers
        // ========================================================================

        fn findIndex(self: *const Self, stream_id: StreamId) ?usize {
            for (self.streams.items, 0..) |*s, i| {
                if (s.id == stream_id) return i;
            }
            return null;
        }

        fn canReserveMemory(self: *const Self, extra: usize) bool {
            const next = std.math.add(usize, self.memory_used, extra) catch return false;
            return next <= self.config.max_connection_memory_bytes;
        }

        fn addMemory(self: *Self, bytes: usize) void {
            self.memory_used += bytes;
            if (self.memory_used > self.peak_memory_bytes) {
                self.peak_memory_bytes = self.memory_used;
            }
        }

        fn subMemory(self: *Self, bytes: usize) void {
            self.memory_used -|= bytes;
        }
    };
}

fn responseMemoryBytes(res: *const zoda.response.Response) usize {
    return res.body.len + res.header_bytes_used + res.content_type.len;
}

fn buildResponseFields(
    arena: std.mem.Allocator,
    res: *const zoda.response.Response,
    no_body: bool,
) ![]const Field {
    _ = no_body;
    var fields: std.ArrayList(Field) = .empty;
    try fields.append(arena, .{
        .name = ":status",
        .value = try std.fmt.allocPrint(arena, "{d}", .{res.status_code}),
    });
    var has_type = false;
    const bodyless_status = res.status_code == 204 or res.status_code == 205 or res.status_code == 304;
    for (res.headers[0..res.header_count]) |h| {
        const name = try std.ascii.allocLowerString(arena, h.name);
        // Omit protocol-specific connection and framing fields per RFC 9113 §8.2.2
        // and Zoda's transport-owned framing contract (matching src/transport.zig).
        if (message.isConnectionSpecificHeader(name) or eql(u8, name, "content-length") or eql(u8, name, "te")) {
            continue;
        }
        if (eql(u8, name, "content-type")) {
            if (bodyless_status) continue;
            has_type = true;
        }
        try fields.append(arena, .{ .name = name, .value = std.mem.trim(u8, h.value, " \t") });
    }
    if (!bodyless_status and !has_type and res.content_type.len != 0) {
        try fields.append(arena, .{ .name = "content-type", .value = std.mem.trim(u8, res.content_type, " \t") });
    }
    _ = try message.validateResponseFields(fields.items);
    return fields.items;
}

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

    const done = message.responseHasNoContent(res.status_code, head.is_head) or res.status_code == 205 or res.body.len == 0;
    const fields = try buildResponseFields(arena, &res, done);
    _ = try server.send(.{ .send_headers = .{ .stream_id = event.stream_id, .fields = fields, .end_stream = done } });
    if (!done) {
        const sent = try server.send(.{ .send_data = .{ .stream_id = event.stream_id, .data = res.body, .end_stream = true } });
        if (sent.accepted_bytes != res.body.len) return error.PartialResponse;
    }
}

// ============================================================================
// Tests (M1 baseline + M4 bodies, multiplexing, backpressure, flow control)
// ============================================================================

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
            .ready, .peer_settings_applied, .window_update => {},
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

// ============================================================================
// M4 Tests: bodies, trailers, sinks, multiplexing, flow control, backpressure
// ============================================================================

const ClientStreamCapture = struct {
    stream_id: StreamId,
    headers_count: usize = 0,
    status: u16 = 0,
    body: std.ArrayList(u8) = .empty,
    ended: bool = false,
    reset: bool = false,

    fn deinit(self: *ClientStreamCapture, allocator: std.mem.Allocator) void {
        self.body.deinit(allocator);
    }
};

const Harness = struct {
    allocator: std.mem.Allocator,
    clock: dunga.engine.FakeClock,
    client: Engine,
    server: Engine,
    session: Session,
    captures: std.ArrayList(ClientStreamCapture) = .empty,

    fn init(
        allocator: std.mem.Allocator,
        server_limits: dunga.engine.Limits,
        session_config: SessionConfig,
    ) !Harness {
        var clock = dunga.engine.FakeClock.init(1_000);
        var client = try Engine.init(allocator, .{ .role = .client, .clock = clock.clock() });
        errdefer client.deinit();
        var server = try Engine.init(allocator, .{ .role = .server, .clock = clock.clock(), .limits = server_limits });
        errdefer server.deinit();
        return .{
            .allocator = allocator,
            .clock = clock,
            .client = client,
            .server = server,
            .session = Session.init(allocator, session_config),
        };
    }

    fn deinit(self: *Harness) void {
        for (self.captures.items) |*c| c.deinit(self.allocator);
        self.captures.deinit(self.allocator);
        self.session.deinit();
        self.server.deinit();
        self.client.deinit();
    }

    fn getOrCreateCapture(self: *Harness, id: StreamId) !*ClientStreamCapture {
        for (self.captures.items) |*c| {
            if (c.stream_id == id) return c;
        }
        try self.captures.append(self.allocator, .{ .stream_id = id });
        return &self.captures.items[self.captures.items.len - 1];
    }

    fn capture(self: *Harness, id: StreamId) ?*ClientStreamCapture {
        for (self.captures.items) |*c| {
            if (c.stream_id == id) return c;
        }
        return null;
    }

    /// Pumps both directions in `wire_chunk`-byte steps until quiescent.
    fn pump(self: *Harness, app: anytype, wire_chunk: usize, auto_client_consume: bool) !void {
        var wire: [1024]u8 = undefined;
        const step = @min(@max(wire_chunk, 1), wire.len);
        var guard: usize = 0;
        while (guard < 20_000) : (guard += 1) {
            var progressed = false;

            // Client -> Server
            if (self.client.hasPendingOutput()) {
                const out = try self.client.pollOutput(wire[0..step]);
                if (out.written > 0) {
                    progressed = true;
                    var off: usize = 0;
                    while (off < out.written) {
                        const r = try self.server.receive(wire[off..out.written]);
                        off += r.consumed;
                        if (self.session.reconcileClosedStreams(&self.server)) progressed = true;
                        while (self.server.pollEvent()) |ev| {
                            self.session.onEvent(&self.server, ev, null);
                            progressed = true;
                        }
                        if (self.session.reconcileClosedStreams(&self.server)) progressed = true;
                        if (r.consumed == 0) {
                            // Drain server output if inbound is backpressured on output queue.
                            _ = self.session.pumpOutput(&self.server);
                            if (self.server.hasPendingOutput()) {
                                var swire: [1024]u8 = undefined;
                                const sout = try self.server.pollOutput(swire[0..step]);
                                try self.feedClient(swire[0..sout.written], auto_client_consume);
                            } else break;
                        }
                    }
                }
            }

            // Server dispatch + output pumping
            if (self.session.dispatchReadyInline(app) > 0) progressed = true;
            if (self.session.pumpOutput(&self.server).made_progress) progressed = true;

            // Server -> Client
            if (self.server.hasPendingOutput()) {
                const out = try self.server.pollOutput(wire[0..step]);
                if (out.written > 0) {
                    progressed = true;
                    try self.feedClient(wire[0..out.written], auto_client_consume);
                }
            }

            if (!progressed) break;
        }
    }

    fn feedClient(self: *Harness, bytes: []const u8, auto_consume: bool) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            const r = try self.client.receive(bytes[off..]);
            off += r.consumed;
            while (self.client.pollEvent()) |ev| {
                switch (ev) {
                    .headers => |h| {
                        const cap = try self.getOrCreateCapture(h.stream_id);
                        if (!h.is_trailers) {
                            const v = try message.validateResponseFields(h.fields);
                            cap.headers_count += 1;
                            cap.status = v.status;
                        }
                        if (h.end_stream) cap.ended = true;
                    },
                    .data => |d| {
                        const cap = try self.getOrCreateCapture(d.stream_id);
                        try cap.body.appendSlice(self.allocator, d.bytes);
                        if (d.end_stream) cap.ended = true;
                        if (auto_consume and d.flow_bytes > 0) {
                            const sid: StreamId = if (d.end_stream) 0 else d.stream_id;
                            _ = self.client.send(.{ .consume_data = .{ .stream_id = sid, .bytes = d.flow_bytes } }) catch {};
                        }
                    },
                    .stream_reset => |sr| {
                        const cap = try self.getOrCreateCapture(sr.stream_id);
                        cap.reset = true;
                    },
                    .ready, .peer_settings_applied, .window_update, .goaway, .timeout, .closed => {},
                }
            }
            if (r.consumed == 0) break;
        }
    }

    fn handshake(self: *Harness, app: anytype) !void {
        try self.pump(app, 64, true);
        try testing.expectEqual(dunga.engine.LifecycleState.ready, self.client.state());
        try testing.expectEqual(dunga.engine.LifecycleState.ready, self.server.state());
    }
};

test "M4: POST/PUT/PATCH bodies, exact-limit, oversized policies, Content-Length, and >64KiB receive credit" {
    const TestApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const prefix: []const u8 = switch (req.method) {
                .post => "POST:",
                .put => "PUT:",
                .patch => "PATCH:",
                else => "OTHER:",
            };
            const out = try std.mem.concat(self.allocator, u8, &.{ prefix, req.body });
            defer self.allocator.free(out);
            try res.text(200, out);
            return res;
        }
    };

    const TooLargeCtx = struct {
        allocator: std.mem.Allocator,
        called: usize = 0,

        fn render(ctx: *anyopaque, head: *zoda.router.Request, limit: usize) anyerror!zoda.response.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called += 1;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const msg = try std.fmt.allocPrint(self.allocator, "too-large:{s}:{d}", .{ head.target, limit });
            defer self.allocator.free(msg);
            try res.text(413, msg);
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: TestApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    const rules = [_]zoda.transport.BodyLimitRule{
        .{ .prefix = "/small", .max_body_bytes = 8 },
        .{ .prefix = "/big", .max_body_bytes = 80 * 1024 },
    };

    // 1. Bare 413 policy + exact-limit + POST/PUT/PATCH + Content-Length mismatch + >64KiB body.
    {
        var h = try Harness.init(testing.allocator, .{}, .{
            .request_limits = .{ .max_body_bytes = 64 },
            .body_limit_rules = &rules,
        });
        defer h.deinit();
        try h.handshake(&app);

        // POST /small with exact 8-byte body -> succeeds
        const s1 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/small" },
            .{ .name = ":authority", .value = "example.com" },
            .{ .name = "content-length", .value = "8" },
        } } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "1234", .end_stream = false } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "5678", .end_stream = true } });

        // PUT /echo with 5-byte body -> succeeds
        const s2 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s2, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "PUT" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/echo" },
            .{ .name = ":authority", .value = "example.com" },
        } } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s2, .data = "hello", .end_stream = true } });

        // PATCH /echo with 3-byte body -> succeeds
        const s3 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "PATCH" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/echo" },
            .{ .name = ":authority", .value = "example.com" },
        } } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s3, .data = "abc", .end_stream = true } });

        // POST /small with 9 bytes (no Content-Length) -> bare 413, 0 dispatches!
        const s4 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s4, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/small" },
            .{ .name = ":authority", .value = "example.com" },
        } } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s4, .data = "123456789", .end_stream = true } });

        // POST /echo with declared Content-Length: 10 but only 3 bytes -> 400, 0 dispatches!
        const s5 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s5, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/echo" },
            .{ .name = ":authority", .value = "example.com" },
            .{ .name = "content-length", .value = "10" },
        } } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s5, .data = "abc", .end_stream = true } });

        try h.pump(&app, 64, true);

        try testing.expectEqual(@as(u16, 200), h.capture(s1).?.status);
        try testing.expectEqualStrings("POST:12345678", h.capture(s1).?.body.items);
        try testing.expectEqual(@as(u16, 200), h.capture(s2).?.status);
        try testing.expectEqualStrings("PUT:hello", h.capture(s2).?.body.items);
        try testing.expectEqual(@as(u16, 200), h.capture(s3).?.status);
        try testing.expectEqualStrings("PATCH:abc", h.capture(s3).?.body.items);
        try testing.expectEqual(@as(u16, 413), h.capture(s4).?.status);
        try testing.expectEqualStrings("", h.capture(s4).?.body.items);
        // Content-Length mismatch is rejected before dispatch (either 400 or Dunga RST_STREAM).
        if (h.capture(s5)) |cap5| {
            if (!cap5.reset) {
                try testing.expectEqual(@as(u16, 400), cap5.status);
            }
        } else {
            try testing.expectError(error.StreamClosed, h.client.conn.stream_registry.?.getStream(@intCast(s5)));
        }
        try testing.expectEqual(@as(usize, 3), dispatches);

        // POST /big with 72 KiB (> 64 KiB initial HTTP/2 window) proves receive credit is returned!
        const big_payload = try testing.allocator.alloc(u8, 72 * 1024);
        defer testing.allocator.free(big_payload);
        @memset(big_payload, 'B');
        const s6 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s6, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/big" },
            .{ .name = ":authority", .value = "example.com" },
        } } });
        var sent_off: usize = 0;
        while (sent_off < big_payload.len) {
            const sr = h.client.send(.{ .send_data = .{
                .stream_id = s6,
                .data = big_payload[sent_off..],
                .end_stream = true,
            } }) catch |err| switch (err) {
                error.WouldBlock => {
                    try h.pump(&app, 1024, true);
                    continue;
                },
                else => return err,
            };
            sent_off += sr.accepted_bytes;
            try h.pump(&app, 1024, true);
        }
        try h.pump(&app, 1024, true);
        try testing.expectEqual(@as(u16, 200), h.capture(s6).?.status);
        try testing.expectEqual(5 + big_payload.len, h.capture(s6).?.body.items.len);
        try testing.expectEqualStrings("POST:", h.capture(s6).?.body.items[0..5]);
        try testing.expectEqualStrings(big_payload, h.capture(s6).?.body.items[5..]);
        try testing.expectEqual(@as(usize, 4), dispatches);
        try testing.expectEqual(@as(usize, 0), h.session.memory_used);
    }

    // 2. Custom on_body_too_large hook policy (both Content-Length > limit and mid-body overflow).
    {
        var hook_ctx: TooLargeCtx = .{ .allocator = testing.allocator };
        dispatches = 0;
        var h = try Harness.init(testing.allocator, .{}, .{
            .request_limits = .{ .max_body_bytes = 64 },
            .body_limit_rules = &rules,
            .on_body_too_large = .{ .context = &hook_ctx, .render = TooLargeCtx.render },
        });
        defer h.deinit();
        try h.handshake(&app);

        // Declared Content-Length: 99 on /small (limit 8)
        const s1 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/small" },
            .{ .name = ":authority", .value = "example.com" },
            .{ .name = "content-length", .value = "99" },
        } } });
        // Mid-body overflow on /small without Content-Length
        const s2 = try h.client.openStream();
        _ = try h.client.send(.{ .send_headers = .{ .stream_id = s2, .end_stream = false, .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/small" },
            .{ .name = ":authority", .value = "example.com" },
        } } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s2, .data = "12345", .end_stream = false } });
        _ = try h.client.send(.{ .send_data = .{ .stream_id = s2, .data = "6789", .end_stream = true } });

        try h.pump(&app, 64, true);

        try testing.expectEqual(@as(u16, 413), h.capture(s1).?.status);
        try testing.expectEqualStrings("too-large:/small:8", h.capture(s1).?.body.items);
        try testing.expectEqual(@as(u16, 413), h.capture(s2).?.status);
        try testing.expectEqualStrings("too-large:/small:8", h.capture(s2).?.body.items);
        try testing.expectEqual(@as(usize, 2), hook_ctx.called);
        try testing.expectEqual(@as(usize, 0), dispatches);
        try testing.expectEqual(@as(usize, 0), h.session.memory_used);
    }
}

test "M4: allowlisted trailers collected separately and disallowed trailers rejected" {
    const TrailerApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            // Trailers must NEVER appear in req.headers!
            try testing.expect((try req.getHeaderOne("content-digest")) == null);
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const digest = if (req.trailers.len == 1) req.trailers[0].value else "none";
            const msg = try std.fmt.allocPrint(self.allocator, "{s}|{s}", .{ req.body, digest });
            defer self.allocator.free(msg);
            try res.text(200, msg);
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: TrailerApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    var h = try Harness.init(testing.allocator, .{}, .{});
    defer h.deinit();
    try h.handshake(&app);

    // Stream 1: valid allowlisted trailer
    const s1 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/upload" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "payload", .end_stream = false } });
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = true, .fields = &.{
        .{ .name = "content-digest", .value = "sha-256=:abc:" },
    } } });

    // Stream 3: disallowed trailer -> 400, 0 dispatches
    const s3 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/upload" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s3, .data = "payload", .end_stream = false } });
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = true, .fields = &.{
        .{ .name = "x-injected", .value = "evil" },
    } } });

    try h.pump(&app, 64, true);

    try testing.expectEqual(@as(u16, 200), h.capture(s1).?.status);
    try testing.expectEqualStrings("payload|sha-256=:abc:", h.capture(s1).?.body.items);
    try testing.expectEqual(@as(u16, 400), h.capture(s3).?.status);
    try testing.expectEqual(@as(usize, 1), dispatches);
    try testing.expectEqual(@as(usize, 0), h.session.memory_used);
}

test "M4: BodyStreamHook and BodySink lifecycle (finish, oversized abort, mid-body reset abort)" {
    const SinkState = struct {
        bytes: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,
        finished: *usize,
        aborted: *usize,

        fn write(ctx: *anyopaque, chunk: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.bytes.appendSlice(self.allocator, chunk);
        }
        fn finish(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.finished.* += 1;
        }
        fn abort(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.aborted.* += 1;
        }
    };

    const HookCtx = struct {
        finished: *usize,
        aborted: *usize,

        fn open(ctx: *anyopaque, _: *zoda.router.Request, allocator: std.mem.Allocator, _: usize) anyerror!?zoda.transport.BodySink {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const st = try allocator.create(SinkState);
            st.* = .{
                .allocator = allocator,
                .finished = self.finished,
                .aborted = self.aborted,
            };
            return .{
                .context = st,
                .write = SinkState.write,
                .finish = SinkState.finish,
                .abort = SinkState.abort,
            };
        }
    };

    const SinkApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            try testing.expect(req.body_streamed);
            try testing.expectEqual(@as(usize, 0), req.body.len);
            const st: *SinkState = @ptrCast(@alignCast(req.body_sink.?));
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            try res.text(200, st.bytes.items);
            return res;
        }
    };

    var dispatches: usize = 0;
    var finished: usize = 0;
    var aborted: usize = 0;
    var hook_ctx: HookCtx = .{ .finished = &finished, .aborted = &aborted };
    const app: SinkApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };

    var h = try Harness.init(testing.allocator, .{}, .{
        .request_limits = .{ .max_body_bytes = 10 },
        .body_stream = .{ .context = &hook_ctx, .open = HookCtx.open },
    });
    defer h.deinit();
    try h.handshake(&app);

    // 1. Valid streamed upload (exact 10 bytes) -> finish called once, dispatch once
    const s1 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/stream" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "01234", .end_stream = false } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "56789", .end_stream = true } });

    // 2. Oversized streamed upload (11 bytes) -> abort called once, 0 dispatches, 413
    const s3 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/stream" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s3, .data = "012345", .end_stream = false } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s3, .data = "67890", .end_stream = true } });

    // 3. Mid-body RST_STREAM -> abort called once, 0 dispatches
    const s5 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s5, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/stream" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s5, .data = "part", .end_stream = false } });
    try h.pump(&app, 32, true);
    _ = try h.client.send(.{ .cancel_stream = .{ .stream_id = s5, .error_code = 0x8 } });
    try h.pump(&app, 32, true);

    try testing.expectEqual(@as(u16, 200), h.capture(s1).?.status);
    try testing.expectEqualStrings("0123456789", h.capture(s1).?.body.items);
    try testing.expectEqual(@as(u16, 413), h.capture(s3).?.status);
    try testing.expectEqual(@as(usize, 1), dispatches);
    try testing.expectEqual(@as(usize, 1), finished);
    try testing.expectEqual(@as(usize, 2), aborted);
    try testing.expectEqual(@as(usize, 0), h.session.activeStreamCount());
    try testing.expectEqual(@as(usize, 0), h.session.memory_used);
}

test "M4: overlapping interleaved DATA, tiny flow-control window non-starvation, and mid-body reset" {
    const NonIdempotentApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            const seq = self.dispatches.* + 1;
            self.dispatches.* = seq;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            // Repeat body 32x to produce a multi-chunk response larger than a tiny 16-byte window.
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.print(self.allocator, "#{d}:", .{seq});
            for (0..32) |_| try out.appendSlice(self.allocator, req.body);
            try res.text(200, out.items);
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: NonIdempotentApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    var h = try Harness.init(testing.allocator, .{ .max_output_queue_bytes = 128 }, .{});
    defer h.deinit();
    try h.handshake(&app);

    // Open three overlapping streams:
    // - s1: interleaved DATA, will be stalled by a tiny 16-byte stream send window
    // - s3: interleaved DATA, full send window (must NOT be starved by s1!)
    // - s5: mid-body RST_STREAM (must NEVER be dispatched!)
    const s1 = try h.client.openStream();
    const s3 = try h.client.openStream();
    const s5 = try h.client.openStream();

    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/op" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "PUT" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/op" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s5, .end_stream = false, .fields = &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/op" },
        .{ .name = ":authority", .value = "example.com" },
    } } });

    // Interleave DATA across s1, s3, s5.
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "AAA-", .end_stream = false } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s5, .data = "ABORT-", .end_stream = false } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s3, .data = "BBB-", .end_stream = false } });
    try h.pump(&app, 16, true);

    // Reset s5 mid-body; starve s1's server-side stream send window down to 16 bytes!
    _ = try h.client.send(.{ .cancel_stream = .{ .stream_id = s5, .error_code = 0x8 } });
    const s1_server_stream = try h.server.conn.stream_registry.?.getStream(@intCast(s1));
    s1_server_stream.send_window.value = 16;

    // Finish interleaved bodies for s1 and s3.
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s1, .data = "1111", .end_stream = true } });
    _ = try h.client.send(.{ .send_data = .{ .stream_id = s3, .data = "3333", .end_stream = true } });

    // Pump with auto_client_consume = false so s1 stays stalled at 16 bytes!
    try h.pump(&app, 16, false);

    // s3 MUST have completed completely while s1 is stalled at 16 bytes!
    try testing.expect(h.capture(s3).?.ended);
    try testing.expectEqual(@as(u16, 200), h.capture(s3).?.status);
    try testing.expectEqual(@as(usize, 1), h.capture(s3).?.headers_count);
    try testing.expectEqual(@as(usize, 3 + 32 * 8), h.capture(s3).?.body.items.len);

    try testing.expect(!h.capture(s1).?.ended);
    try testing.expectEqual(@as(usize, 1), h.capture(s1).?.headers_count);
    try testing.expectEqual(@as(usize, 16), h.capture(s1).?.body.items.len);
    // Non-idempotent handler dispatched ONCE per accepted stream (s1 and s3), ZERO for reset s5!
    try testing.expectEqual(@as(usize, 2), dispatches);

    // Now return flow-control credit for s1 in small 20-byte increments until s1 completes!
    while (!h.capture(s1).?.ended) {
        const st = try h.server.conn.stream_registry.?.getStream(@intCast(s1));
        st.send_window.value += 20;
        try h.pump(&app, 16, false);
    }

    // Verify s1 completed byte-for-byte with ZERO duplicate headers and ZERO redispatch!
    try testing.expectEqual(@as(u16, 200), h.capture(s1).?.status);
    try testing.expectEqual(@as(usize, 1), h.capture(s1).?.headers_count);
    try testing.expectEqual(@as(usize, 2), dispatches);
    var expected_s1: std.ArrayList(u8) = .empty;
    defer expected_s1.deinit(testing.allocator);
    try expected_s1.appendSlice(testing.allocator, "#1:");
    for (0..32) |_| try expected_s1.appendSlice(testing.allocator, "AAA-1111");
    try testing.expectEqualStrings(expected_s1.items, h.capture(s1).?.body.items);

    try testing.expectEqual(@as(usize, 0), h.session.activeStreamCount());
    try testing.expectEqual(@as(usize, 0), h.session.memory_used);
}

test "M4: streamed response (BodyStream) with blocked writes, late-result cancellation, and memory cap" {
    const ChunkSource = struct {
        remaining: usize,
        reads: *usize,
        closed: *usize,
        allocator: std.mem.Allocator,

        fn read(ctx: ?*anyopaque, buf: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.remaining == 0) return 0;
            self.reads.* += 1;
            const n = @min(self.remaining, buf.len);
            @memset(buf[0..n], 'S');
            self.remaining -= n;
            return n;
        }
        fn close(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.closed.* += 1;
            self.allocator.destroy(self);
        }
    };

    const StreamRespApp = struct {
        allocator: std.mem.Allocator,
        reads: *usize,
        closed: *usize,

        pub fn dispatch(self: *const @This(), _: *zoda.router.Request) !zoda.response.Response {
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const src = try self.allocator.create(ChunkSource);
            src.* = .{
                .remaining = 300,
                .reads = self.reads,
                .closed = self.closed,
                .allocator = self.allocator,
            };
            errdefer self.allocator.destroy(src);
            try res.streamBody(200, "application/octet-stream", .{
                .context = src,
                .length = 300,
                .read = ChunkSource.read,
                .close = ChunkSource.close,
            });
            return res;
        }
    };

    var reads: usize = 0;
    var closed: usize = 0;
    const app: StreamRespApp = .{ .allocator = testing.allocator, .reads = &reads, .closed = &closed };

    // Tiny 64-byte engine output queue + 64-byte response chunk size forces many WouldBlock resumes.
    var h = try Harness.init(testing.allocator, .{ .max_output_queue_bytes = 64 }, .{
        .response_stream_chunk_bytes = 64,
        .max_connection_memory_bytes = 2048,
    });
    defer h.deinit();
    try h.handshake(&app);

    const s1 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s1, .end_stream = true, .fields = &.{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/stream" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    try h.pump(&app, 8, true);

    try testing.expect(h.capture(s1).?.ended);
    try testing.expectEqual(@as(u16, 200), h.capture(s1).?.status);
    try testing.expectEqual(@as(usize, 1), h.capture(s1).?.headers_count);
    const expected: [300]u8 = @splat('S');
    try testing.expectEqualStrings(&expected, h.capture(s1).?.body.items);
    try testing.expectEqual(@as(usize, 1), closed);
    try testing.expectEqual(@as(usize, 0), h.session.memory_used);

    // Late handler result for a cancelled stream must be ignored and freed cleanly (zero leaks).
    const s3 = try h.client.openStream();
    _ = try h.client.send(.{ .send_headers = .{ .stream_id = s3, .end_stream = true, .fields = &.{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/late" },
        .{ .name = ":authority", .value = "example.com" },
    } } });
    // Feed client headers to server without dispatching yet.
    var wire: [256]u8 = undefined;
    const out = try h.client.pollOutput(&wire);
    _ = try h.server.receive(wire[0..out.written]);
    while (h.server.pollEvent()) |ev| h.session.onEvent(&h.server, ev, null);

    var prepared = h.session.takeReadyDispatch().?;
    // Simulate peer RST_STREAM while worker is running!
    h.session.onEvent(&h.server, .{ .stream_reset = .{ .stream_id = s3, .error_code = 0x8 } }, null);
    var req = prepared.requestView();
    const late_res = try app.dispatch(&req);
    prepared.deinit();
    // Completing dispatch on already-reset stream must drop & close BodyStream cleanly!
    h.session.completeDispatch(s3, .{ .response = late_res });
    try testing.expectEqual(@as(usize, 2), closed);
    try testing.expectEqual(@as(usize, 0), h.session.activeStreamCount());
    try testing.expectEqual(@as(usize, 0), h.session.memory_used);
}

test {
    _ = driver;
    _ = tls_server;
    _ = h3_driver;
    _ = @import("dunga_parity_test.zig");
    _ = @import("dunga_h3_test.zig");
}
