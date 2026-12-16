//! Milestone 8 HTTP/3 and QUIC over UDP verification suite.
//!
//! Covers:
//! - Opt-in startup validation (early data / 0-RTT disabled, Alt-Svc disabled,
//!   QUIC config & TLS 1.3 credential validation)
//! - Strict TLS 1.3 + ALPN `h3` enforcement and handshake timeout
//! - Framework parity matrix over HTTP/3 (decoded paths, duplicate queries,
//!   host authorization, default headers, middleware order, sessions, repeated
//!   Set-Cookie, BearerToken auth, redirects, status/error handlers, 404,
//!   multipart uploads, BodySink streaming uploads, BodyLimitRule / 413,
//!   Response.streamBody, HEAD, 204, 205, 304, no framing/Alt-Svc headers)
//! - Adverse network: packet loss, packet reordering, PTO loss recovery, and
//!   non-idempotent single-dispatch guarantee (no automatic replay)
//! - Blocked QPACK streams (dynamic table delivery after HEADERS, and
//!   cancellation of a blocked QPACK stream with zero leaks)
//! - Stream cancellation (`RESET_STREAM`) isolation between sibling streams
//! - UDP unavailability: Zoda TCP service remains available when UDP bind fails
//! - Live UDP `serveHttp3` concurrent requests, stats/budget mapping, and
//!   graceful shutdown with zero leaks
const std = @import("std");
const zoda = @import("zoda");
const dunga = @import("dunga");
const bridge = @import("dunga_http.zig");
const h3_driver = @import("dunga_h3_driver.zig");

const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const testing = std.testing;
const quic = dunga.quic;
const http3 = dunga.http3;

const test_ca_pem: []const u8 = @embedFile("dunga_test_ca_pem");
const test_server_pem: []const u8 = @embedFile("dunga_test_server_pem");
const test_server_key_pem: []const u8 = @embedFile("dunga_test_server_key_pem");

// ============================================================================
// Sans-I/O QUIC v1 + HTTP/3 client helper for deterministic tests
// ============================================================================

const CapturedHeader = struct {
    name: []u8,
    value: []u8,

    fn deinit(self: *CapturedHeader, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

const CapturedH3Response = struct {
    stream_id: u62,
    status: u16 = 0,
    headers: std.ArrayList(CapturedHeader) = .empty,
    body: std.ArrayList(u8) = .empty,
    ended: bool = false,
    reset_code: ?u62 = null,

    fn deinit(self: *CapturedH3Response, allocator: std.mem.Allocator) void {
        for (self.headers.items) |*h| h.deinit(allocator);
        self.headers.deinit(allocator);
        self.body.deinit(allocator);
    }

    fn getFirst(self: *const CapturedH3Response, lower_name: []const u8) ?[]const u8 {
        for (self.headers.items) |h| {
            if (std.mem.eql(u8, h.name, lower_name)) return h.value;
        }
        return null;
    }

    fn countHeader(self: *const CapturedH3Response, lower_name: []const u8) usize {
        var n: usize = 0;
        for (self.headers.items) |h| {
            if (std.mem.eql(u8, h.name, lower_name)) n += 1;
        }
        return n;
    }
};

fn isForbiddenH3ResponseHeader(lower_name: []const u8) bool {
    const forbidden = [_][]const u8{
        "content-length",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "proxy-connection",
        "te",
        "upgrade",
        "alt-svc",
    };
    for (forbidden) |f| {
        if (std.mem.eql(u8, lower_name, f)) return true;
    }
    return false;
}

const QuicH3Client = struct {
    const client_scid_bytes = [_]u8{ 0xc1, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 };
    const initial_dcid_bytes = [_]u8{ 0xd1, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18 };

    allocator: std.mem.Allocator,
    quic_conn: quic.connection.Connection,
    h3_engine: http3.Engine,
    peer_scid: quic.transport_params.ConnectionId,
    path_tuple: quic.connection.PathTuple,
    uni_opened: bool = false,
    handshake_complete: bool = false,
    responses: std.ArrayList(CapturedH3Response) = .empty,
    finished_recv: std.AutoHashMapUnmanaged(u62, void) = .empty,
    pending_out_sid: ?u62 = null,
    pending_out_buf: [4096]u8 = undefined,
    pending_out_off: usize = 0,
    pending_out_len: usize = 0,
    pending_out_fin: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        alpn_protocols: []const []const u8,
        qpack_max_table_capacity: u62,
        now_ns: u64,
    ) !QuicH3Client {
        const local_cid = try quic.transport_params.ConnectionId.init(&client_scid_bytes);
        const peer_cid = try quic.transport_params.ConnectionId.init(&initial_dcid_bytes);
        const path_tuple: quic.connection.PathTuple = .{
            .local = quic.connection.Address.ipv4(127, 0, 0, 1, 41234),
            .remote = quic.connection.Address.ipv4(127, 0, 0, 1, 8443),
        };

        var quic_conn = try quic.connection.Connection.init(allocator, .{
            .role = .client,
            .local_params = .{
                .initial_source_connection_id = local_cid,
                .max_idle_timeout_ms = 30_000,
                .max_udp_payload_size = 1452,
                .initial_max_data = 1024 * 1024,
                .initial_max_stream_data_bidi_local = 256 * 1024,
                .initial_max_stream_data_bidi_remote = 256 * 1024,
                .initial_max_stream_data_uni = 64 * 1024,
                .initial_max_streams_bidi = 100,
                .initial_max_streams_uni = 16,
            },
            .local_initial_cid = local_cid,
            .peer_initial_cid = peer_cid,
            .initial_path = path_tuple,
            .max_active_streams = 128,
            .max_connection_recv_buffer_bytes = 1024 * 1024,
            .max_connection_send_buffer_bytes = 1024 * 1024,
            .max_stream_recv_buffer_bytes = 256 * 1024,
            .max_stream_send_buffer_bytes = 256 * 1024,
        });
        errdefer quic_conn.deinit();

        try quic_conn.initTlsClient(.{
            .initial_dcid = &initial_dcid_bytes,
            .server_name = "localhost",
            .alpn_protocols = alpn_protocols,
            .trust_ca_pem = test_ca_pem,
        });

        var h3_engine = try http3.Engine.init(allocator, .{
            .role = .client,
            .limits = .{
                .max_concurrent_streams = 64,
                .max_header_list_bytes = 64 * 1024,
                .max_output_queue_bytes = 64 * 1024,
                .max_pending_events = 64,
            },
            .local_settings = .{
                .qpack_max_table_capacity = qpack_max_table_capacity,
                .qpack_blocked_streams = 16,
            },
            .max_request_streams = 64,
            .now_ns = now_ns,
        });
        errdefer h3_engine.deinit();

        return .{
            .allocator = allocator,
            .quic_conn = quic_conn,
            .h3_engine = h3_engine,
            .peer_scid = peer_cid,
            .path_tuple = path_tuple,
        };
    }

    fn deinit(self: *QuicH3Client) void {
        for (self.responses.items) |*r| r.deinit(self.allocator);
        self.responses.deinit(self.allocator);
        self.finished_recv.deinit(self.allocator);
        self.h3_engine.deinit();
        self.quic_conn.deinit();
    }

    fn findOrCreateResponse(self: *QuicH3Client, stream_id: u62) !*CapturedH3Response {
        for (self.responses.items) |*r| {
            if (r.stream_id == stream_id) return r;
        }
        try self.responses.append(self.allocator, .{ .stream_id = stream_id });
        return &self.responses.items[self.responses.items.len - 1];
    }

    fn getResponse(self: *const QuicH3Client, stream_id: u62) ?*const CapturedH3Response {
        for (self.responses.items) |*r| {
            if (r.stream_id == stream_id) return r;
        }
        return null;
    }

    fn openRequestStream(self: *QuicH3Client) !u62 {
        const sid = try self.quic_conn.openStream(.bidi);
        _ = try self.h3_engine.openStream();
        return sid;
    }

    fn sendRequest(
        self: *QuicH3Client,
        method: []const u8,
        path: []const u8,
        authority: []const u8,
        extra_headers: []const dunga.engine.Field,
        body: []const u8,
    ) !u62 {
        const sid = try self.openRequestStream();
        var fields: std.ArrayList(dunga.engine.Field) = .empty;
        defer fields.deinit(self.allocator);
        try fields.append(self.allocator, .{ .name = ":method", .value = method });
        try fields.append(self.allocator, .{ .name = ":scheme", .value = "https" });
        try fields.append(self.allocator, .{ .name = ":path", .value = path });
        try fields.append(self.allocator, .{ .name = ":authority", .value = authority });
        for (extra_headers) |h| try fields.append(self.allocator, h);

        _ = try self.h3_engine.send(.{ .send_headers = .{
            .stream_id = sid,
            .end_stream = body.len == 0,
            .fields = fields.items,
        } });
        if (body.len > 0) {
            var off: usize = 0;
            while (off < body.len) {
                const sr = try self.h3_engine.send(.{ .send_data = .{
                    .stream_id = sid,
                    .data = body[off..],
                    .end_stream = true,
                } });
                off += sr.accepted_bytes;
                if (sr.accepted_bytes == 0) break;
            }
        }
        self.pumpH3ToQuic();
        return sid;
    }

    fn onDatagram(self: *QuicH3Client, datagram_bytes: []const u8, now_ns: u64) void {
        const outcome = self.quic_conn.onDatagramReceived(self.path_tuple, datagram_bytes, false, now_ns) catch return;
        if (outcome.discarded or outcome.stateless_reset) return;
        if (self.quic_conn.isClosingOrDraining()) return;
        const tls_engine = self.quic_conn.tlsEngine() orelse return;

        var it = quic.packet.DatagramIterator.init(datagram_bytes, .{
            .short_dcid_len = client_scid_bytes.len,
            .header_protected = true,
            .require_fixed_bit = true,
        });
        var pkt_off: usize = 0;
        var pkt_guard: usize = 0;
        while (pkt_guard < 16) : (pkt_guard += 1) {
            const pkt = (it.next() catch break) orelse break;
            const pkt_len = pkt.totalLen();
            if (pkt_off + pkt_len > datagram_bytes.len) break;
            var pkt_copy: [2048]u8 = undefined;
            if (pkt_len > pkt_copy.len) {
                pkt_off += pkt_len;
                continue;
            }
            @memcpy(pkt_copy[0..pkt_len], datagram_bytes[pkt_off .. pkt_off + pkt_len]);
            pkt_off += pkt_len;

            const level = pkt.encryptionLevel() orelse continue;
            if (!tls_engine.keys.hasReadKeys(level)) continue;

            const pn_offset: usize = switch (pkt) {
                .initial => |p| blk: {
                    if (p.scid.len <= quic.packet.max_cid_len) {
                        self.peer_scid = quic.transport_params.ConnectionId.init(p.scid) catch self.peer_scid;
                    }
                    break :blk p.pn_offset;
                },
                .handshake => |p| p.pn_offset,
                .short => |p| p.pn_offset,
                else => continue,
            };

            var pt_buf: [2048]u8 = undefined;
            const unprot = tls_engine.unprotectPacket(level, pkt_copy[0..pkt_len], pn_offset, &pt_buf) catch continue;
            if (level == .handshake) {
                tls_engine.onHandshakePacketReceived();
                self.quic_conn.discardPacketNumberSpace(.initial, now_ns);
            }
            const space = level.packetNumberSpace();
            var ack_eliciting = false;
            var frames_buf: [128]quic.frame.Frame = undefined;
            var frame_count: usize = 0;
            var f_off: usize = 0;
            var f_guard: usize = 0;
            while (f_off < unprot.plaintext_len and f_guard < 128) : (f_guard += 1) {
                const dec = quic.frame.decodeAtLevel(pt_buf[f_off..unprot.plaintext_len], level, .{}) catch return;
                f_off += dec.consumed;
                switch (dec.frame) {
                    .padding, .ack, .connection_close => {},
                    else => ack_eliciting = true,
                }
                if (frame_count < frames_buf.len) {
                    frames_buf[frame_count] = dec.frame;
                    frame_count += 1;
                }
            }

            const is_new = self.quic_conn.onPacketReceived(space, unprot.packet_number, ack_eliciting, now_ns) catch return;
            if (!is_new) continue;

            for (frames_buf[0..frame_count]) |f| {
                switch (f) {
                    .padding, .ping => {},
                    .ack => |ack_f| {
                        if (level == .one_rtt) tls_engine.keys.onAppPacketAcked(ack_f.largest_acknowledged);
                        _ = self.quic_conn.onAckFrame(space, ack_f, now_ns) catch return;
                    },
                    .crypto => |cf| {
                        self.quic_conn.onCryptoFrame(level, cf) catch {
                            self.quic_conn.close(quic.errors.cryptoError(40), null, "client tls err", now_ns);
                            return;
                        };
                        if (tls_engine.handshake_complete) {
                            self.handshake_complete = true;
                            if (!self.uni_opened) {
                                _ = self.quic_conn.openStream(.uni) catch {};
                                _ = self.quic_conn.openStream(.uni) catch {};
                                _ = self.quic_conn.openStream(.uni) catch {};
                                self.uni_opened = true;
                            }
                        }
                    },
                    .handshake_done => {
                        self.quic_conn.onFrame(f) catch return;
                        self.quic_conn.setHandshakeConfirmed(true, now_ns);
                        self.quic_conn.discardPacketNumberSpace(.handshake, now_ns);
                    },
                    else => {
                        self.quic_conn.onFrame(f) catch return;
                    },
                }
            }
        }
    }

    fn pumpH3(self: *QuicH3Client) void {
        if (!self.handshake_complete) return;
        self.pumpH3ToQuic();
        self.pumpQuicToH3();
        self.drainEvents();
    }

    fn pumpQuicToH3(self: *QuicH3Client) void {
        var sids: [128]u62 = undefined;
        var count: usize = 0;
        for (self.quic_conn.streams.keys()) |sid| {
            if (count < sids.len) {
                sids[count] = sid;
                count += 1;
            }
        }
        var buf: [4096]u8 = undefined;
        for (sids[0..count]) |sid| {
            const st = self.quic_conn.getStream(sid) orelse continue;
            if (st.peer_reset_error_code) |code| {
                if (self.findOrCreateResponse(sid)) |r| {
                    r.reset_code = code;
                    r.ended = true;
                } else |_| {}
            }
            if (!quic.stream.StreamId.canReceive(sid, .client)) continue;
            if (self.finished_recv.contains(sid)) continue;
            var rd_guard: usize = 0;
            while (rd_guard < 16) : (rd_guard += 1) {
                const rd = self.quic_conn.readStream(sid, &buf) catch break;
                if (rd.bytes_read == 0 and !rd.fin) break;
                var off: usize = 0;
                var fg: usize = 0;
                while (fg < 32) : (fg += 1) {
                    const rec = self.h3_engine.receiveStream(sid, buf[off..rd.bytes_read], rd.fin) catch break;
                    off += rec.consumed;
                    if (rec.events_ready > 0) self.drainEvents();
                    if (off >= rd.bytes_read) {
                        if (rd.fin) self.finished_recv.put(self.allocator, sid, {}) catch {};
                        break;
                    }
                    if (rec.consumed == 0) break;
                }
                if (rd.fin) break;
            }
        }
    }

    fn drainEvents(self: *QuicH3Client) void {
        while (self.h3_engine.pollEvent()) |ev| {
            switch (ev) {
                .headers => |h| {
                    const r = self.findOrCreateResponse(h.stream_id) catch continue;
                    for (h.fields) |f| {
                        if (std.mem.eql(u8, f.name, ":status")) {
                            r.status = std.fmt.parseInt(u16, f.value, 10) catch 0;
                        } else if (!std.mem.startsWith(u8, f.name, ":")) {
                            const n = self.allocator.dupe(u8, f.name) catch continue;
                            const v = self.allocator.dupe(u8, f.value) catch {
                                self.allocator.free(n);
                                continue;
                            };
                            r.headers.append(self.allocator, .{ .name = n, .value = v }) catch {
                                self.allocator.free(n);
                                self.allocator.free(v);
                            };
                        }
                    }
                    if (h.end_stream) r.ended = true;
                },
                .data => |d| {
                    const r = self.findOrCreateResponse(d.stream_id) catch continue;
                    r.body.appendSlice(self.allocator, d.bytes) catch {};
                    if (d.end_stream) r.ended = true;
                },
                .stream_reset => |rs| {
                    const r = self.findOrCreateResponse(rs.stream_id) catch continue;
                    r.reset_code = rs.error_code;
                    r.ended = true;
                },
                else => {},
            }
        }
    }

    fn pumpH3ToQuic(self: *QuicH3Client) void {
        var guard: usize = 0;
        while (guard < 64) : (guard += 1) {
            if (self.pending_out_sid) |sid| {
                const wr = self.quic_conn.writeStream(
                    sid,
                    self.pending_out_buf[self.pending_out_off..self.pending_out_len],
                    self.pending_out_fin,
                ) catch break;
                self.pending_out_off += wr.written;
                if (self.pending_out_off >= self.pending_out_len and (!self.pending_out_fin or wr.fin_queued)) {
                    self.pending_out_sid = null;
                } else break;
            }
            const out = self.h3_engine.pollOutput(&self.pending_out_buf) catch break;
            const sid = out.stream_id orelse break;
            if (out.written == 0 and !out.fin) break;
            self.pending_out_sid = sid;
            self.pending_out_off = 0;
            self.pending_out_len = out.written;
            self.pending_out_fin = out.fin;
        }
    }

    fn pollTransmitDatagram(self: *QuicH3Client, out_buf: []u8, now_ns: u64) ?usize {
        if (self.quic_conn.isClosed()) return null;
        const tls_engine = self.quic_conn.tlsEngine() orelse return null;
        const max_dgram = @min(out_buf.len, 1452);
        var dgram_len: usize = 0;
        var any_ack_eliciting = false;
        const levels = [_]quic.packet.EncryptionLevel{ .initial, .handshake, .one_rtt };

        for (levels) |level| {
            if (!tls_engine.keys.hasWriteKeys(level)) continue;
            const space = level.packetNumberSpace();
            const remaining = max_dgram - dgram_len;
            if (remaining < 64) break;
            const pto_probes = self.quic_conn.recovery.pto_probes_pending[space.index()];
            const max_payload = @min(remaining - 48, 1180);
            var payload: [1200]u8 = undefined;
            var pos: usize = 0;
            var sent_pkt: quic.recovery.SentPacket = .{
                .packet_number = 0,
                .time_sent_ns = now_ns,
                .sent_bytes = 0,
                .ack_eliciting = false,
                .in_flight = false,
                .is_probe = pto_probes > 0,
            };

            if (self.quic_conn.pollAckFrame(space, now_ns, payload[pos..max_payload]) catch null) |ack| {
                pos += ack.bytes_written;
                sent_pkt.addFrame(.{ .ack = .{ .largest_acknowledged = ack.largest_acknowledged } }) catch {};
            }
            if (pos + 16 < max_payload) {
                var cbuf: [1024]u8 = undefined;
                if (self.quic_conn.pollCryptoFrame(level, cbuf[0..@min(cbuf.len, max_payload - pos - 16)])) |cf| {
                    const enc = quic.frame.encode(.{ .crypto = cf }, payload[pos..max_payload]) catch 0;
                    if (enc > 0) {
                        pos += enc;
                        sent_pkt.ack_eliciting = true;
                        sent_pkt.in_flight = true;
                        sent_pkt.addFrame(.{ .crypto = .{ .level = level, .offset = cf.offset, .len = @intCast(cf.data.len) } }) catch {};
                    }
                }
            }
            if (level == .one_rtt) {
                var cg: usize = 0;
                while (cg < 8 and pos + 32 < max_payload) : (cg += 1) {
                    const cf = self.quic_conn.pollControlFrame() orelse break;
                    const enc = quic.frame.encode(cf, payload[pos..max_payload]) catch break;
                    pos += enc;
                    sent_pkt.ack_eliciting = true;
                    sent_pkt.in_flight = true;
                }
                var sg: usize = 0;
                while (sg < 4 and pos + 24 < max_payload) : (sg += 1) {
                    var sbuf: [1100]u8 = undefined;
                    const sf = self.quic_conn.pollStreamFrame(sbuf[0..@min(sbuf.len, max_payload - pos - 24)]) orelse break;
                    const enc = quic.frame.encode(.{ .stream = sf }, payload[pos..max_payload]) catch break;
                    pos += enc;
                    sent_pkt.ack_eliciting = true;
                    sent_pkt.in_flight = true;
                    sent_pkt.addFrame(.{ .stream = .{ .stream_id = sf.stream_id, .offset = sf.offset, .len = @intCast(sf.data.len), .fin = sf.fin } }) catch {};
                }
            }
            if (!sent_pkt.ack_eliciting and pto_probes > 0 and pos < max_payload) {
                const enc = quic.frame.encode(.ping, payload[pos..max_payload]) catch 0;
                if (enc > 0) {
                    pos += enc;
                    sent_pkt.ack_eliciting = true;
                    sent_pkt.in_flight = true;
                    sent_pkt.addFrame(.ping) catch {};
                }
            }
            if (pos == 0) continue;

            const pn = tls_engine.keys.allocatePacketNumber(level) catch break;
            const pn_len: u3 = 2;
            const padded_payload_len: usize = if (level == .initial and dgram_len == 0)
                @max(pos, 1180)
            else
                @max(pos, 4);
            const enc_len = padded_payload_len + quic.crypto.aead_tag_len;
            const pkt_slice = out_buf[dgram_len..max_dgram];

            const header_len = switch (level) {
                .initial => quic.packet.encodeLongHeader(.{
                    .packet_type = .initial,
                    .dcid = self.peer_scid.slice(),
                    .scid = &client_scid_bytes,
                    .token = &.{},
                    .payload_len = enc_len,
                    .packet_number = pn,
                    .packet_number_len = pn_len,
                }, pkt_slice) catch break,
                .handshake => quic.packet.encodeLongHeader(.{
                    .packet_type = .handshake,
                    .dcid = self.peer_scid.slice(),
                    .scid = &client_scid_bytes,
                    .payload_len = enc_len,
                    .packet_number = pn,
                    .packet_number_len = pn_len,
                }, pkt_slice) catch break,
                .one_rtt => quic.packet.encodeShortHeader(.{
                    .dcid = self.peer_scid.slice(),
                    .key_phase = tls_engine.keys.key_phase,
                    .packet_number = pn,
                    .packet_number_len = pn_len,
                }, pkt_slice) catch break,
                .zero_rtt => unreachable,
            };
            if (header_len + enc_len > pkt_slice.len) break;
            @memset(pkt_slice[header_len .. header_len + padded_payload_len], 0);
            @memcpy(pkt_slice[header_len .. header_len + pos], payload[0..pos]);
            const total_len = tls_engine.protectPacket(level, pkt_slice, header_len - pn_len, pn_len, pn, padded_payload_len) catch break;
            sent_pkt.packet_number = pn;
            sent_pkt.sent_bytes = total_len;
            self.quic_conn.onPacketSent(space, sent_pkt) catch {};
            if (sent_pkt.ack_eliciting) any_ack_eliciting = true;
            dgram_len += total_len;
            if (level == .one_rtt) break;
        }
        if (dgram_len == 0) return null;
        self.quic_conn.onDatagramSent(self.path_tuple, dgram_len, any_ack_eliciting, now_ns) catch {};
        return dgram_len;
    }
};

fn pumpPair(
    comptime AppType: type,
    client: *QuicH3Client,
    srv: *h3_driver.ServerConnection(AppType),
    app: *const AppType,
    now_ns: *u64,
    rounds: usize,
) void {
    var buf: [1500]u8 = undefined;
    const srv_tuple: quic.connection.PathTuple = .{
        .local = client.path_tuple.remote,
        .remote = client.path_tuple.local,
    };
    for (0..rounds) |_| {
        client.pumpH3();
        var tx_c: usize = 0;
        while (tx_c < 16) : (tx_c += 1) {
            const n = client.pollTransmitDatagram(&buf, now_ns.*) orelse break;
            srv.onDatagram(buf[0..n], srv_tuple, now_ns.*);
            srv.driveApplication(app, now_ns.*);
        }
        srv.driveApplication(app, now_ns.*);
        var tx_s: usize = 0;
        while (tx_s < 16) : (tx_s += 1) {
            const n = srv.pollTransmitDatagram(&buf, now_ns.*) orelse break;
            client.onDatagram(buf[0..n], now_ns.*);
            client.pumpH3();
        }
        now_ns.* += 5 * std.time.ns_per_ms;
        _ = client.quic_conn.onTimeout(now_ns.*) catch {};
        srv.onTimeout(now_ns.*);
    }
}

fn makeServerConn(
    comptime AppType: type,
    allocator: std.mem.Allocator,
    config: h3_driver.H3ServeConfig,
    stats: *zoda.server.Stats,
    h3_stats: *h3_driver.H3Stats,
    now_ns: u64,
) !h3_driver.ServerConnection(AppType) {
    const peer_addr: posix.sockaddr.storage = std.mem.zeroes(posix.sockaddr.storage);
    const srv_tuple: quic.connection.PathTuple = .{
        .local = quic.connection.Address.ipv4(127, 0, 0, 1, 8443),
        .remote = quic.connection.Address.ipv4(127, 0, 0, 1, 41234),
    };
    return h3_driver.ServerConnection(AppType).init(
        allocator,
        &QuicH3Client.initial_dcid_bytes,
        &QuicH3Client.client_scid_bytes,
        peer_addr,
        @sizeOf(posix.sockaddr.in),
        srv_tuple,
        test_server_pem,
        test_server_key_pem,
        config,
        stats,
        h3_stats,
        null,
        now_ns,
    );
}

// ============================================================================
// 1. Startup validation (0-RTT disabled, Alt-Svc disabled, config & TLS checks)
// ============================================================================

test "M8 HTTP/3 startup rejects 0-RTT, Alt-Svc, invalid QUIC config, and invalid certs" {
    const EmptyApp = zoda.app.App(struct {});
    var app = try EmptyApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "h3-startup" },
        .plugins = .{},
        .route_fn = struct {
            fn r(_: *EmptyApp.Context, _: *zoda.router.Request, _: *zoda.response.Response) !void {}
        }.r,
    });
    defer app.deinit();

    var ep = try h3_driver.UdpEndpoint.bind(.{ .ip4 = .loopback(0) });
    defer ep.deinit();

    const valid_pem: h3_driver.H3CertificateSource = .{ .pem = .{
        .cert_pem = test_server_pem,
        .key_pem = test_server_key_pem,
    } };

    // Early data (0-RTT) must be rejected initially.
    try testing.expectError(error.EarlyDataUnsupported, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{ .certificate = valid_pem, .enable_early_data = true } },
    ));

    // Alt-Svc advertisement must be rejected initially.
    try testing.expectError(error.AltSvcUnsupported, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{ .certificate = valid_pem, .advertise_alt_svc = true } },
    ));

    // Invalid UDP payload size (< 1200).
    try testing.expectError(error.InvalidQuicConfig, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{ .certificate = valid_pem, .max_udp_payload_size = 512 } },
    ));

    // Too few uni streams (< 3 needed for control + QPACK enc/dec).
    try testing.expectError(error.InvalidQuicConfig, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{ .certificate = valid_pem, .initial_max_streams_uni = 2 } },
    ));

    // Invalid handshake timeout.
    try testing.expectError(error.InvalidHandshakeTimeout, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{
            .certificate = valid_pem,
            .handshake_timeout = .{ .clock = .awake, .raw = .fromMilliseconds(0) },
        } },
    ));

    // Invalid certificate / private key PEM.
    try testing.expectError(error.InvalidCertificate, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{ .certificate = .{ .pem = .{ .cert_pem = "not-a-cert", .key_pem = test_server_key_pem } } } },
    ));
    try testing.expectError(error.InvalidPrivateKey, h3_driver.serve(
        EmptyApp,
        testing.allocator,
        testing.io,
        &ep,
        &app,
        .{ .quic = .{ .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = "not-a-key" } } } },
    ));
}

// ============================================================================
// 2. ALPN h3 enforcement & handshake timeout
// ============================================================================

test "M8 HTTP/3 rejects non-h3 ALPN and enforces handshake timeout with zero dispatches" {
    const CountingApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), _: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            var res = zoda.response.Response.init(self.allocator);
            try res.text(200, "ok");
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: CountingApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    const cfg: h3_driver.H3ServeConfig = .{
        .quic = .{
            .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = test_server_key_pem } },
            .handshake_timeout = .{ .clock = .awake, .raw = .fromMilliseconds(50) },
        },
    };

    // Case A: Non-h3 ALPN ("h2") must fail handshake with zero dispatches.
    {
        var now_ns: u64 = 1_000_000;
        var stats: zoda.server.Stats = .{};
        var h3_stats: h3_driver.H3Stats = .{};
        var srv = try makeServerConn(CountingApp, testing.allocator, cfg, &stats, &h3_stats, now_ns);
        defer srv.deinit();

        var client = try QuicH3Client.init(testing.allocator, &.{"h2"}, 0, now_ns);
        defer client.deinit();

        pumpPair(CountingApp, &client, &srv, &app, &now_ns, 10);
        try testing.expect(!srv.handshake_confirmed);
        try testing.expectEqual(@as(usize, 0), h3_stats.alpn_h3.load(.acquire));
        try testing.expect(h3_stats.handshakes_failed.load(.acquire) >= 1);
        try testing.expectEqual(@as(usize, 0), dispatches);
    }

    // Case B: Stalled handshake expires after handshake_timeout with zero dispatches.
    {
        var now_ns: u64 = 1_000_000;
        var stats: zoda.server.Stats = .{};
        var h3_stats: h3_driver.H3Stats = .{};
        var srv = try makeServerConn(CountingApp, testing.allocator, cfg, &stats, &h3_stats, now_ns);
        defer srv.deinit();

        now_ns += 100 * std.time.ns_per_ms;
        srv.driveApplication(&app, now_ns);
        try testing.expect(srv.quic_conn.isClosingOrDraining());
        try testing.expectEqual(@as(usize, 1), h3_stats.handshakes_timed_out.load(.acquire));
        try testing.expectEqual(@as(usize, 0), dispatches);
    }
}

// ============================================================================
// 3. Framework parity matrix over HTTP/3
// ============================================================================

test "M8 HTTP/3 framework parity matrix: paths, queries, host auth, headers, middleware, sessions, auth, redirects, errors, multipart, BodySink, BodyStream, HEAD/204/205/304" {
    const Plugins = struct {
        bearer: zoda.BearerToken,
        sessions: zoda.Sessions,
    };
    const App = zoda.app.App(Plugins);

    const StreamSource = struct {
        allocator: std.mem.Allocator,
        step: usize = 0,
        closed: *usize,

        fn read(ctx: ?*anyopaque, buf: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const parts = [_][]const u8{ "part1-", "part2-", "part3" };
            if (self.step >= parts.len) return 0;
            const p = parts[self.step];
            self.step += 1;
            @memcpy(buf[0..p.len], p);
            return p.len;
        }
        fn close(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.closed.* += 1;
            self.allocator.destroy(self);
        }
    };

    const SinkState = struct {
        bytes: usize = 0,
        finished: bool = false,
        aborted: bool = false,
    };
    var sink_state: SinkState = .{};
    var stream_closed: usize = 0;
    var post_dispatches: usize = 0;

    const StateCtx = struct {
        var stream_closed_ptr: *usize = undefined;
        var post_dispatches_ptr: *usize = undefined;
        var sink_ptr: *SinkState = undefined;
    };
    StateCtx.stream_closed_ptr = &stream_closed;
    StateCtx.post_dispatches_ptr = &post_dispatches;
    StateCtx.sink_ptr = &sink_state;

    const host_cfg: zoda.host_authorization.Config = .{
        .allowed_hosts = &.{"localhost"},
    };
    const default_hdr_cfg: zoda.default_headers.Config = .{
        .headers = &.{
            .{ .name = "X-Frame-Options", .value = "DENY" },
        },
    };
    const status_cfg: zoda.plugins.status_handler.Config(App) = .{
        .handlers = &.{
            .{
                .status = 404,
                .run = struct {
                    fn h(_: *App.Context, _: *zoda.router.Request, res: *zoda.response.Response) !void {
                        try res.text(404, "custom-404");
                    }
                }.h,
            },
        },
    };
    const err_cfg: zoda.plugins.error_handler.Config(App) = .{
        .handler = struct {
            fn h(_: *App.Context, _: *zoda.router.Request, res: *zoda.response.Response, _: anyerror) !void {
                try res.text(500, "handled-boom");
            }
        }.h,
    };

    const session_key: [32]u8 = @splat(0x42);
    const session_keys = [_]zoda.plugins.sessions.Key{.{ .id = 1, .secret = &session_key }};
    var app = try App.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "h3-parity" },
        .plugins = .{
            .bearer = .{
                .validate = struct {
                    fn ok(tok: []const u8) bool {
                        return std.mem.eql(u8, tok, "secret-token");
                    }
                }.ok,
            },
            .sessions = .{
                .keys = &session_keys,
                .lifetime_seconds = 3600,
                .now_seconds = struct {
                    fn now() i64 {
                        return 1_700_000_000;
                    }
                }.now,
            },
        },
        .middleware = &.{
            try zoda.host_authorization.middleware(App, &host_cfg),
            try zoda.default_headers.middleware(App, &default_hdr_cfg),
            try zoda.plugins.status_handler.middleware(App, &status_cfg),
            zoda.plugins.error_handler.middleware(App, &err_cfg),
        },
        .route_fn = struct {
            fn route(ctx: *App.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
                if (req.onLiteral("items") and (req.isGet() or req.method == .head)) {
                    const seg = req.onSegment() orelse return;
                    if (!req.isRoot()) return;
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(res.allocator);
                    try out.appendSlice(res.allocator, seg);
                    var it = req.getAll("tag");
                    while (it.next()) |v| {
                        try out.append(res.allocator, '|');
                        try out.appendSlice(res.allocator, v);
                    }
                    try res.setHeader("Set-Cookie", "c1=v1; Path=/");
                    try res.setHeader("Set-Cookie", "c2=v2; Path=/");
                    return res.text(200, out.items);
                }
                if (req.isLiteral("auth") and req.isGet()) {
                    const tok = ctx.plugins.bearer.token(req) catch return res.text(401, "bad-auth");
                    if (tok) |t| {
                        if (std.mem.eql(u8, t, "secret-token")) return res.text(200, "authed");
                    }
                    return res.text(401, "unauthed");
                }
                if (req.isLiteral("session") and req.isGet()) {
                    try ctx.state.sessions.set("user=alice");
                    try ctx.plugins.sessions.save(&ctx.state.sessions, res);
                    return res.text(200, "session-set");
                }
                if (req.isLiteral("redir") and req.isGet()) {
                    return res.redirectPath(.see_other, "/target");
                }
                if (req.isLiteral("boom") and req.isGet()) {
                    return error.SimulatedFailure;
                }
                if (req.isLiteral("multipart") and req.method == .post) {
                    const ct = (try req.getHeaderOne("content-type")) orelse return res.text(400, "no-ct");
                    var form = try zoda.multipart.parse(res.allocator, ct, req.body);
                    defer form.deinit();
                    const field = form.get("greeting") orelse return res.text(400, "no-field");
                    return res.text(200, field.data);
                }
                if (req.isLiteral("upload-sink") and req.method == .post) {
                    StateCtx.post_dispatches_ptr.* += 1;
                    var buf: [64]u8 = undefined;
                    const s = try std.fmt.bufPrint(&buf, "streamed={any},bytes={d}", .{ req.body_streamed, StateCtx.sink_ptr.bytes });
                    return res.text(200, s);
                }
                if (req.isLiteral("stream") and req.isGet()) {
                    const st = try res.allocator.create(StreamSource);
                    st.* = .{ .allocator = res.allocator, .closed = StateCtx.stream_closed_ptr };
                    return res.streamBody(200, "text/plain", .{
                        .context = st,
                        .read = StreamSource.read,
                        .close = StreamSource.close,
                    });
                }
                if (req.onLiteral("status") and req.isGet()) {
                    if (req.isLiteral("204")) {
                        res.status_code = 204;
                        res.handled = true;
                        return;
                    }
                    if (req.isLiteral("205")) {
                        res.status_code = 205;
                        res.handled = true;
                        return;
                    }
                    if (req.isLiteral("304")) {
                        res.notModified();
                        return;
                    }
                }
            }
        }.route,
    });
    defer app.deinit();

    const body_rules = [_]zoda.transport.BodyLimitRule{
        .{ .prefix = "/small", .max_body_bytes = 8 },
    };
    const cfg: h3_driver.H3ServeConfig = .{
        .server = .{
            .body_limit_rules = &body_rules,
            .body_stream = .{
                .context = &sink_state,
                .open = struct {
                    fn open(ctx_ptr: *anyopaque, head: *zoda.router.Request, _: std.mem.Allocator, _: usize) anyerror!?zoda.transport.BodySink {
                        if (!head.isLiteral("upload-sink")) return null;
                        return .{
                            .context = ctx_ptr,
                            .write = struct {
                                fn w(ctx: *anyopaque, chunk: []const u8) anyerror!void {
                                    const st: *SinkState = @ptrCast(@alignCast(ctx));
                                    st.bytes += chunk.len;
                                }
                            }.w,
                            .finish = struct {
                                fn f(ctx: *anyopaque) anyerror!void {
                                    const st: *SinkState = @ptrCast(@alignCast(ctx));
                                    st.finished = true;
                                }
                            }.f,
                            .abort = struct {
                                fn a(ctx: *anyopaque) void {
                                    const st: *SinkState = @ptrCast(@alignCast(ctx));
                                    st.aborted = true;
                                }
                            }.a,
                        };
                    }
                }.open,
            },
        },
        .quic = .{
            .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = test_server_key_pem } },
        },
    };

    var now_ns: u64 = 1_000_000;
    var stats: zoda.server.Stats = .{};
    var h3_stats: h3_driver.H3Stats = .{};
    var srv = try makeServerConn(App, testing.allocator, cfg, &stats, &h3_stats, now_ns);
    defer srv.deinit();

    var client = try QuicH3Client.init(testing.allocator, &.{"h3"}, 4096, now_ns);
    defer client.deinit();

    pumpPair(App, &client, &srv, &app, &now_ns, 8);
    try testing.expect(srv.handshake_confirmed);
    try testing.expectEqual(@as(usize, 1), h3_stats.alpn_h3.load(.acquire));

    // 1. Decoded path + duplicate query params + repeated Set-Cookie + default headers.
    const s_items = try client.sendRequest("GET", "/items/hello%20world?tag=a&tag=b", "localhost", &.{}, "");
    // 2. HEAD must omit body.
    const s_head = try client.sendRequest("HEAD", "/items/hello%20world?tag=x", "localhost", &.{}, "");
    // 3. Host authorization rejects disallowed authority (and ignores X-Forwarded-Host).
    const s_bad_host = try client.sendRequest("GET", "/items/ok", "evil.example", &.{
        .{ .name = "x-forwarded-host", .value = "localhost" },
    }, "");
    // 4. BearerToken auth valid & invalid.
    const s_auth_ok = try client.sendRequest("GET", "/auth", "localhost", &.{
        .{ .name = "authorization", .value = "Bearer secret-token" },
    }, "");
    const s_auth_no = try client.sendRequest("GET", "/auth", "localhost", &.{}, "");
    // 5. Session cookie emission.
    const s_sess = try client.sendRequest("GET", "/session", "localhost", &.{}, "");
    // 6. Redirect 303.
    const s_redir = try client.sendRequest("GET", "/redir", "localhost", &.{}, "");
    // 7. Error handler (500) & custom 404 status handler.
    const s_boom = try client.sendRequest("GET", "/boom", "localhost", &.{}, "");
    const s_404 = try client.sendRequest("GET", "/no-such-route", "localhost", &.{}, "");
    // 8. Multipart upload.
    const mp_body = "--b1\r\nContent-Disposition: form-data; name=\"greeting\"\r\n\r\nhello-h3\r\n--b1--\r\n";
    const s_mp = try client.sendRequest("POST", "/multipart", "localhost", &.{
        .{ .name = "content-type", .value = "multipart/form-data; boundary=b1" },
    }, mp_body);
    // 9. BodySink streaming upload.
    const s_sink = try client.sendRequest("POST", "/upload-sink", "localhost", &.{}, "0123456789abcdef");
    // 10. BodyLimitRule 413 rejection.
    const s_413 = try client.sendRequest("POST", "/small", "localhost", &.{}, "0123456789-too-large");
    // 11. Response.streamBody.
    const s_stream = try client.sendRequest("GET", "/stream", "localhost", &.{}, "");
    // 12. 204 / 205 / 304.
    const s_204 = try client.sendRequest("GET", "/status/204", "localhost", &.{}, "");
    const s_205 = try client.sendRequest("GET", "/status/205", "localhost", &.{}, "");
    const s_304 = try client.sendRequest("GET", "/status/304", "localhost", &.{}, "");

    pumpPair(App, &client, &srv, &app, &now_ns, 24);

    // Verify all responses have zero forbidden framing or Alt-Svc headers.
    for (client.responses.items) |*r| {
        try testing.expect(r.ended);
        for (r.headers.items) |h| {
            try testing.expect(!isForbiddenH3ResponseHeader(h.name));
        }
    }

    const r_items = client.getResponse(s_items).?;
    try testing.expectEqual(@as(u16, 200), r_items.status);
    try testing.expectEqualStrings("hello world|a|b", r_items.body.items);
    try testing.expectEqualStrings("DENY", r_items.getFirst("x-frame-options").?);
    try testing.expectEqual(@as(usize, 2), r_items.countHeader("set-cookie"));

    const r_head = client.getResponse(s_head).?;
    try testing.expectEqual(@as(u16, 200), r_head.status);
    try testing.expectEqual(@as(usize, 0), r_head.body.items.len);

    try testing.expectEqual(@as(u16, 403), client.getResponse(s_bad_host).?.status);
    try testing.expectEqual(@as(u16, 200), client.getResponse(s_auth_ok).?.status);
    try testing.expectEqualStrings("authed", client.getResponse(s_auth_ok).?.body.items);
    try testing.expectEqual(@as(u16, 401), client.getResponse(s_auth_no).?.status);

    const r_sess = client.getResponse(s_sess).?;
    try testing.expectEqual(@as(u16, 200), r_sess.status);
    try testing.expectEqual(@as(usize, 1), r_sess.countHeader("set-cookie"));

    const r_redir = client.getResponse(s_redir).?;
    try testing.expectEqual(@as(u16, 303), r_redir.status);
    try testing.expectEqualStrings("/target", r_redir.getFirst("location").?);

    try testing.expectEqual(@as(u16, 500), client.getResponse(s_boom).?.status);
    try testing.expectEqualStrings("handled-boom", client.getResponse(s_boom).?.body.items);
    try testing.expectEqual(@as(u16, 404), client.getResponse(s_404).?.status);
    try testing.expectEqualStrings("custom-404", client.getResponse(s_404).?.body.items);

    try testing.expectEqual(@as(u16, 200), client.getResponse(s_mp).?.status);
    try testing.expectEqualStrings("hello-h3", client.getResponse(s_mp).?.body.items);

    try testing.expectEqual(@as(u16, 200), client.getResponse(s_sink).?.status);
    try testing.expectEqualStrings("streamed=true,bytes=16", client.getResponse(s_sink).?.body.items);
    try testing.expect(sink_state.finished and !sink_state.aborted);
    try testing.expectEqual(@as(usize, 1), post_dispatches);

    try testing.expectEqual(@as(u16, 413), client.getResponse(s_413).?.status);

    try testing.expectEqual(@as(u16, 200), client.getResponse(s_stream).?.status);
    try testing.expectEqualStrings("part1-part2-part3", client.getResponse(s_stream).?.body.items);
    try testing.expectEqual(@as(usize, 1), stream_closed);

    try testing.expectEqual(@as(u16, 204), client.getResponse(s_204).?.status);
    try testing.expectEqual(@as(usize, 0), client.getResponse(s_204).?.body.items.len);
    try testing.expectEqual(@as(u16, 205), client.getResponse(s_205).?.status);
    try testing.expectEqual(@as(usize, 0), client.getResponse(s_205).?.body.items.len);
    try testing.expectEqual(@as(u16, 304), client.getResponse(s_304).?.status);
    try testing.expectEqual(@as(usize, 0), client.getResponse(s_304).?.body.items.len);

    // Stats & cleanup invariants.
    try testing.expectEqual(@as(usize, 0), stats.streams_active.load(.acquire));
    try testing.expect(stats.streams_peak.load(.acquire) >= 1);
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
    try testing.expect(stats.handlers_completed.load(.acquire) >= 15);
    try testing.expectEqual(@as(usize, 0), srv.h3_session.memory_used);
}

// ============================================================================
// 4. Adverse network: packet loss, reordering, PTO recovery, zero replay
// ============================================================================

test "M8 HTTP/3 recovers from packet loss and reordering with PTO and never replays non-idempotent POST" {
    const OnceApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            var buf: [64]u8 = undefined;
            const out = try std.fmt.bufPrint(&buf, "once={d}:{s}", .{ self.dispatches.*, req.body });
            try res.text(200, out);
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: OnceApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    const cfg: h3_driver.H3ServeConfig = .{
        .quic = .{ .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = test_server_key_pem } } },
    };

    var now_ns: u64 = 1_000_000;
    var stats: zoda.server.Stats = .{};
    var h3_stats: h3_driver.H3Stats = .{};
    var srv = try makeServerConn(OnceApp, testing.allocator, cfg, &stats, &h3_stats, now_ns);
    defer srv.deinit();

    var client = try QuicH3Client.init(testing.allocator, &.{"h3"}, 0, now_ns);
    defer client.deinit();

    // Complete handshake cleanly first.
    pumpPair(OnceApp, &client, &srv, &app, &now_ns, 8);
    try testing.expect(srv.handshake_confirmed);

    // Send 3 concurrent requests (one non-idempotent POST + two GETs).
    const s_post = try client.sendRequest("POST", "/charge", "localhost", &.{}, "txn-99");
    const s_get1 = try client.sendRequest("GET", "/a", "localhost", &.{}, "");
    const s_get2 = try client.sendRequest("GET", "/b", "localhost", &.{}, "");

    // Adverse network simulator: drop the first 1-RTT client datagram, drop the
    // first 1-RTT server response datagram, and reorder buffered datagrams.
    var dropped_c2s = false;
    var dropped_s2c = false;
    const QueuedDgram = struct {
        len: usize,
        data: [1500]u8,
    };
    var c2s_q: std.ArrayList(QueuedDgram) = .empty;
    defer c2s_q.deinit(testing.allocator);
    var s2c_q: std.ArrayList(QueuedDgram) = .empty;
    defer s2c_q.deinit(testing.allocator);

    const srv_tuple: quic.connection.PathTuple = .{
        .local = client.path_tuple.remote,
        .remote = client.path_tuple.local,
    };

    var round: usize = 0;
    while (round < 80) : (round += 1) {
        client.pumpH3();
        var buf: [1500]u8 = undefined;
        while (client.pollTransmitDatagram(&buf, now_ns)) |n| {
            if (!dropped_c2s) {
                dropped_c2s = true;
                continue; // Simulate packet loss!
            }
            var q: QueuedDgram = .{ .len = n, .data = undefined };
            @memcpy(q.data[0..n], buf[0..n]);
            try c2s_q.append(testing.allocator, q);
        }

        // Deliver c2s in REVERSE order to simulate packet reordering!
        while (c2s_q.items.len > 0) {
            const q = c2s_q.pop().?;
            srv.onDatagram(q.data[0..q.len], srv_tuple, now_ns);
            srv.driveApplication(&app, now_ns);
        }

        srv.driveApplication(&app, now_ns);
        while (srv.pollTransmitDatagram(&buf, now_ns)) |n| {
            if (!dropped_s2c) {
                dropped_s2c = true;
                continue; // Simulate server response packet loss!
            }
            var q: QueuedDgram = .{ .len = n, .data = undefined };
            @memcpy(q.data[0..n], buf[0..n]);
            try s2c_q.append(testing.allocator, q);
        }

        // Deliver s2c in REVERSE order to simulate packet reordering!
        while (s2c_q.items.len > 0) {
            const q = s2c_q.pop().?;
            client.onDatagram(q.data[0..q.len], now_ns);
            client.pumpH3();
        }

        const r_p = client.getResponse(s_post);
        const r_1 = client.getResponse(s_get1);
        const r_2 = client.getResponse(s_get2);
        if (r_p != null and r_p.?.ended and r_1 != null and r_1.?.ended and r_2 != null and r_2.?.ended) break;

        // Advance time to trigger QUIC loss detection / PTO timers on both sides.
        now_ns += 50 * std.time.ns_per_ms;
        _ = client.quic_conn.onTimeout(now_ns) catch {};
        srv.onTimeout(now_ns);
    }

    try testing.expect(dropped_c2s and dropped_s2c);
    try testing.expect(client.getResponse(s_post).?.ended);
    try testing.expect(client.getResponse(s_get1).?.ended);
    try testing.expect(client.getResponse(s_get2).?.ended);
    try testing.expectEqual(@as(u16, 200), client.getResponse(s_post).?.status);
    try testing.expect(std.mem.endsWith(u8, client.getResponse(s_post).?.body.items, ":txn-99"));
    // Exactly 3 requests dispatched — NEVER replayed despite packet loss & reordering!
    try testing.expectEqual(@as(usize, 3), dispatches);
    try testing.expect(
        h3_stats.pto_timeouts.load(.acquire) > 0 or h3_stats.packets_retransmitted.load(.acquire) > 0,
    );
}

// ============================================================================
// 5. Blocked QPACK streams (RFC 9204) & blocked stream cancellation
// ============================================================================

test "M8 HTTP/3 handles blocked QPACK streams and cancels blocked streams with zero leaks" {
    const EchoHeaderApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            const hdr = (try req.getHeaderOne("x-qpack-dyn")) orelse "missing";
            try res.text(200, hdr);
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: EchoHeaderApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };

    // Use H3Session + dunga.http3.Engine directly to control exact uni/bidi stream delivery order!
    var server_h3 = try http3.Engine.init(testing.allocator, .{
        .role = .server,
        .limits = .{ .max_concurrent_streams = 16, .max_header_list_bytes = 16 * 1024, .max_output_queue_bytes = 16 * 1024 },
        .local_settings = .{ .qpack_max_table_capacity = 4096, .qpack_blocked_streams = 16 },
        .max_request_streams = 16,
    });
    defer server_h3.deinit();

    var client_h3 = try http3.Engine.init(testing.allocator, .{
        .role = .client,
        .limits = .{ .max_concurrent_streams = 16, .max_header_list_bytes = 16 * 1024, .max_output_queue_bytes = 16 * 1024 },
        .local_settings = .{ .qpack_max_table_capacity = 4096, .qpack_blocked_streams = 16 },
        .max_request_streams = 16,
    });
    defer client_h3.deinit();

    var session = bridge.H3Session.init(testing.allocator, .{});
    defer session.deinit();

    // Exchange SETTINGS over control streams (client uni=2, server uni=3) only.
    var buf: [4096]u8 = undefined;
    for (0..8) |_| {
        const so = try server_h3.pollOutput(&buf);
        if (so.stream_id) |sid| {
            _ = try client_h3.receiveStream(sid, buf[0..so.written], so.fin);
        }
        const co = try client_h3.pollOutput(&buf);
        if (co.stream_id) |sid| {
            // Only forward client control stream (2); we deliver QPACK encoder stream (6) explicitly below.
            if (sid == 2) {
                _ = try server_h3.receiveStream(sid, buf[0..co.written], co.fin);
            }
        }
    }

    // Encode a QPACK field section using dynamic table indexing (RIC >= 1).
    var qpack_enc = dunga.qpack.Encoder.init(testing.allocator, .{});
    defer qpack_enc.deinit();
    qpack_enc.configurePeerLimits(4096, 16);
    try qpack_enc.setCapacity(4096);

    var header_block: [512]u8 = undefined;
    const fields = [_]dunga.engine.Field{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/qpack" },
        .{ .name = ":authority", .value = "localhost" },
        .{ .name = "x-qpack-dyn", .value = "dynamic-value" },
    };
    const block_len = try qpack_enc.encodeSection(0, &fields, .{}, &header_block);
    const enc_inst_bytes = qpack_enc.pendingEncoderStream();
    try testing.expect(enc_inst_bytes.len > 0);

    // Client QPACK encoder stream is uni stream 6 (type 0x02) + encoder instructions.
    var enc_stream_buf: [512]u8 = undefined;
    enc_stream_buf[0] = 0x02;
    @memcpy(enc_stream_buf[1 .. 1 + enc_inst_bytes.len], enc_inst_bytes);
    const enc_len: usize = 1 + enc_inst_bytes.len;

    // Frame the field section as an HTTP/3 HEADERS frame (type 0x01).
    var h3_frame: [540]u8 = undefined;
    var frame_len: usize = 0;
    frame_len += try http3.frame.encodeHeader(.headers, @intCast(block_len), h3_frame[0..]);
    @memcpy(h3_frame[frame_len .. frame_len + block_len], header_block[0..block_len]);
    frame_len += block_len;

    // 1. Deliver HEADERS on stream 0 AND stream 4 BEFORE delivering QPACK encoder stream 6!
    _ = try server_h3.receiveStream(0, h3_frame[0..frame_len], true);
    _ = try server_h3.receiveStream(4, h3_frame[0..frame_len], true);
    while (server_h3.pollEvent()) |ev| session.onEvent(&server_h3, ev, null);
    try testing.expectEqual(@as(usize, 0), session.dispatchReadyInline(&app));
    try testing.expectEqual(@as(usize, 0), dispatches); // Both streams are QPACK-blocked!

    // 2. Cancel blocked stream 4 BEFORE the QPACK encoder instruction arrives!
    try server_h3.onPeerStreamReset(4, @backingInt(http3.errors.Code.h3_request_cancelled));
    while (server_h3.pollEvent()) |ev| session.onEvent(&server_h3, ev, null);

    // 3. Now deliver QPACK encoder stream 6 -> stream 0 unblocks and dispatches; cancelled stream 4 does NOT!
    _ = try server_h3.receiveStream(6, enc_stream_buf[0..enc_len], false);
    while (server_h3.pollEvent()) |ev| session.onEvent(&server_h3, ev, null);
    try testing.expectEqual(@as(usize, 1), session.dispatchReadyInline(&app));
    try testing.expectEqual(@as(usize, 1), dispatches);

    while (session.pumpOutput(&server_h3).made_progress) {}
    // Drain server_h3 response on stream 0 and verify 200 "dynamic-value".
    var got_resp = false;
    for (0..8) |_| {
        const so = try server_h3.pollOutput(&buf);
        const sid = so.stream_id orelse break;
        if (sid == 0 and so.written > 0) got_resp = true;
    }
    try testing.expect(got_resp);
    try testing.expectEqual(@as(usize, 0), session.activeStreamCount());
    try testing.expectEqual(@as(usize, 0), session.memory_used);
}

// ============================================================================
// 6. Stream cancellation (RESET_STREAM) leaves sibling streams healthy
// ============================================================================

test "M8 HTTP/3 mid-body RESET_STREAM cancels only affected stream and leaves sibling healthy" {
    const EchoApp = struct {
        allocator: std.mem.Allocator,
        dispatches: *usize,

        pub fn dispatch(self: *const @This(), req: *zoda.router.Request) !zoda.response.Response {
            self.dispatches.* += 1;
            var res = zoda.response.Response.init(self.allocator);
            errdefer res.deinit();
            try res.text(200, req.body);
            return res;
        }
    };

    var dispatches: usize = 0;
    const app: EchoApp = .{ .allocator = testing.allocator, .dispatches = &dispatches };
    const cfg: h3_driver.H3ServeConfig = .{
        .quic = .{ .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = test_server_key_pem } } },
    };

    var now_ns: u64 = 1_000_000;
    var stats: zoda.server.Stats = .{};
    var h3_stats: h3_driver.H3Stats = .{};
    var srv = try makeServerConn(EchoApp, testing.allocator, cfg, &stats, &h3_stats, now_ns);
    defer srv.deinit();

    var client = try QuicH3Client.init(testing.allocator, &.{"h3"}, 0, now_ns);
    defer client.deinit();

    pumpPair(EchoApp, &client, &srv, &app, &now_ns, 8);
    try testing.expect(srv.handshake_confirmed);

    // Stream A (cancelled mid-body): send HEADERS + partial DATA (end_stream=false).
    const s_cancel = try client.openRequestStream();
    _ = try client.h3_engine.send(.{ .send_headers = .{
        .stream_id = s_cancel,
        .end_stream = false,
        .fields = &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/cancel" },
            .{ .name = ":authority", .value = "localhost" },
        },
    } });
    _ = try client.h3_engine.send(.{ .send_data = .{
        .stream_id = s_cancel,
        .data = "partial-",
        .end_stream = false,
    } });

    // Stream B (healthy sibling): complete POST request.
    const s_ok = try client.sendRequest("POST", "/ok", "localhost", &.{}, "healthy-sibling");

    pumpPair(EchoApp, &client, &srv, &app, &now_ns, 6);

    // Client cancels stream A via QUIC RESET_STREAM(H3_REQUEST_CANCELLED).
    try client.quic_conn.resetStream(s_cancel, @backingInt(http3.errors.Code.h3_request_cancelled));
    pumpPair(EchoApp, &client, &srv, &app, &now_ns, 10);

    try testing.expectEqual(@as(usize, 1), dispatches);
    try testing.expect(client.getResponse(s_ok).?.ended);
    try testing.expectEqual(@as(u16, 200), client.getResponse(s_ok).?.status);
    try testing.expectEqualStrings("healthy-sibling", client.getResponse(s_ok).?.body.items);
    try testing.expect(h3_stats.streams_reset.load(.acquire) >= 1);
    try testing.expectEqual(@as(usize, 0), srv.h3_session.activeStreamCount());
    try testing.expectEqual(@as(usize, 0), srv.h3_session.memory_used);
}

// ============================================================================
// 7. UDP unavailability: TCP service remains available
// ============================================================================

test "M8 UDP unavailability fails UDP bind cleanly while Zoda TCP HTTP/1.1 remains available" {
    const TcpApp = zoda.app.App(struct {});
    var app = try TcpApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "tcp-fallback" },
        .plugins = .{},
        .route_fn = struct {
            fn route(_: *TcpApp.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
                if (req.isLiteral("ping") and req.isGet()) {
                    return res.text(200, "tcp-alive");
                }
            }
        }.route,
    });
    defer app.deinit();

    // Simulate UDP unavailability: bind an unassignable non-local IPv4 address -> error.UdpBindFailed.
    const unavailable_udp: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 198, 51, 100, 1 }, .port = 8443 } };
    try testing.expectError(error.UdpBindFailed, h3_driver.UdpEndpoint.bind(unavailable_udp));

    // Zoda's TCP HTTP/1.1 listener starts and serves requests unaffected.
    const io = testing.io;
    var tcp_listener = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer tcp_listener.deinit(io);
    const tcp_port = tcp_listener.socket.address.getPort();

    var tcp_stats: zoda.server.Stats = .{};
    const Runner = struct {
        fn run(alloc: std.mem.Allocator, io_ctx: Io, ln: *net.Server, a: *const TcpApp, st: *zoda.server.Stats) void {
            zoda.server.serve(TcpApp, alloc, io_ctx, ln, a, .{ .stats = st }) catch {};
        }
    };
    var srv_future = try io.concurrent(Runner.run, .{ testing.allocator, io, &tcp_listener, &app, &tcp_stats });

    // Send a raw HTTP/1.1 GET /ping request over TCP.
    const stream = try (net.IpAddress{ .ip4 = .loopback(tcp_port) }).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll("GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();

    var rbuf: [512]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    const resp = try reader.interface.allocRemaining(testing.allocator, .limited(4096));
    defer testing.allocator.free(resp);

    try testing.expect(std.mem.indexOf(u8, resp, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.endsWith(u8, resp, "tcp-alive"));

    _ = srv_future.cancel(io);
    try testing.expectEqual(@as(usize, 0), tcp_stats.active.load(.acquire));
}

// ============================================================================
// 8. Live UDP serveHttp3 concurrent requests & graceful shutdown
// ============================================================================

test "M8 live UDP serveHttp3 completes concurrent requests and drains cleanly on shutdown" {
    const LiveApp = zoda.app.App(struct {});
    var app = try LiveApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .config = .{ .name = "h3-live-udp" },
        .plugins = .{},
        .route_fn = struct {
            fn route(_: *LiveApp.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
                if (req.isLiteral("echo") and req.method == .post) {
                    return res.text(200, req.body);
                }
            }
        }.route,
    });
    defer app.deinit();

    var ep = try h3_driver.UdpEndpoint.bind(.{ .ip4 = .loopback(0) });
    defer ep.deinit();
    const port = ep.port();

    var stop_flag: std.atomic.Value(bool) = .init(false);
    var stats: zoda.server.Stats = .{};
    var h3_stats: h3_driver.H3Stats = .{};

    const ServerThread = struct {
        fn run(
            alloc: std.mem.Allocator,
            io_ctx: Io,
            endpoint: *h3_driver.UdpEndpoint,
            a: *const LiveApp,
            st: *zoda.server.Stats,
            hs: *h3_driver.H3Stats,
            stop: *const std.atomic.Value(bool),
        ) void {
            h3_driver.serve(LiveApp, alloc, io_ctx, endpoint, a, .{
                .server = .{
                    .max_connections = 8,
                    .shutdown_grace_period = .{ .clock = .awake, .raw = .fromMilliseconds(200) },
                    .stats = st,
                },
                .quic = .{
                    .certificate = .{ .pem = .{ .cert_pem = test_server_pem, .key_pem = test_server_key_pem } },
                    .stop_flag = stop,
                },
                .h3_stats = hs,
            }) catch {};
        }
    };

    const io = testing.io;
    var srv_future = try io.concurrent(ServerThread.run, .{
        testing.allocator,
        io,
        &ep,
        &app,
        &stats,
        &h3_stats,
        &stop_flag,
    });

    // Open a real non-blocking UDP client socket and drive QuicH3Client against live serveHttp3!
    const cfd = std.c.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    try testing.expect(cfd >= 0);
    defer _ = std.c.close(cfd);

    var dst: posix.sockaddr.in = .{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
    };

    var now_ns: u64 = 1_000_000;
    var client = try QuicH3Client.init(testing.allocator, &.{"h3"}, 0, now_ns);
    defer client.deinit();

    var tx_buf: [1500]u8 = undefined;
    var rx_buf: [2048]u8 = undefined;
    var s1: ?u62 = null;
    var s2: ?u62 = null;

    var step: usize = 0;
    while (step < 400) : (step += 1) {
        if (client.handshake_complete and s1 == null) {
            s1 = try client.sendRequest("POST", "/echo", "localhost", &.{}, "live-1");
            s2 = try client.sendRequest("POST", "/echo", "localhost", &.{}, "live-2");
        }
        client.pumpH3();
        while (client.pollTransmitDatagram(&tx_buf, now_ns)) |n| {
            _ = std.c.sendto(cfd, &tx_buf, n, 0, @ptrCast(&dst), @sizeOf(posix.sockaddr.in));
        }

        var pfd = [1]posix.pollfd{.{ .fd = cfd, .events = posix.POLL.IN, .revents = 0 }};
        _ = posix.poll(&pfd, 5) catch {};
        while (true) {
            const rc = std.c.recvfrom(cfd, &rx_buf, rx_buf.len, 0, null, null);
            if (rc <= 0) break;
            client.onDatagram(rx_buf[0..@intCast(rc)], now_ns);
            client.pumpH3();
        }

        if (s1 != null and s2 != null) {
            const r1 = client.getResponse(s1.?);
            const r2 = client.getResponse(s2.?);
            if (r1 != null and r1.?.ended and r2 != null and r2.?.ended) break;
        }
        now_ns += 5 * std.time.ns_per_ms;
        _ = client.quic_conn.onTimeout(now_ns) catch {};
    }

    try testing.expect(s1 != null and s2 != null);
    try testing.expectEqualStrings("live-1", client.getResponse(s1.?).?.body.items);
    try testing.expectEqualStrings("live-2", client.getResponse(s2.?).?.body.items);

    // Signal graceful shutdown and wait for server to drain cleanly.
    stop_flag.store(true, .release);
    srv_future.await(io);

    try testing.expectEqual(@as(usize, 0), stats.active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.streams_active.load(.acquire));
    try testing.expectEqual(@as(usize, 0), stats.handlers_active.load(.acquire));
    try testing.expectEqual(@as(usize, 2), stats.handlers_completed.load(.acquire));
    try testing.expectEqual(@as(usize, 1), h3_stats.alpn_h3.load(.acquire));
    try testing.expect(h3_stats.datagrams_received.load(.acquire) > 0);
    try testing.expect(h3_stats.datagrams_sent.load(.acquire) > 0);
}
