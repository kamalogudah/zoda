# HTTP/2 support contract

**Status:** Supported opt-in production listener on `x86_64-linux-gnu`; not part
of the default build or stable API. Production support is gated on the
real-runtime integration suite in `tests/http2_real_client.py` passing for the
merge commit. The one-connection cleartext probe is a smoke-test utility, never
a production deployment.
**Scope:** Add HTTP/2 as an additional Zoda server transport while retaining the
existing HTTP/1.x transport.
**Protocol implementation:** [nghttp2](https://nghttp2.org/) through a narrow C
adapter.
**Dependency:** nghttp2 commit `5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1`
(version 1.68.1), archive hash `N-V-__8AAHFQVgBhLrNKt3oni7RohxjsZw5rjtE1fOyEWx-l`,
MIT license, fetched lazily only for `-Dhttp2=true`.

## Contract at a glance

| Item | Contract |
| --- | --- |
| Production entrypoint | `http2_transport.serveTls(App, allocator, io, listener, app, cert_file, key_file, config)` |
| Transport | HTTP/2 over TLS only, ALPN `h2` |
| Platform | `x86_64-linux-gnu` only (the primary Zoda target) |
| Zig | `0.17.1` exact pin |
| TLS provider | Pinned OpenSSL 3.5.10 LTS (TLS 1.2 minimum) |
| HTTP/1.1 on the same port | Not supported; run separate listeners or a proxy |
| Missing/unsupported ALPN | TLS connection is closed; no HTTP/1.1 fallback |
| Request bodies | Buffered up to the configured limits; no request-body streaming |
| Response bodies | Buffered only; `Response.BodyStream` maps to `501` |
| Server push / h2c upgrade | Not supported |
| Cleartext h2c | Local/trusted prior-knowledge only; not a browser substitute |
| Build | Opt-in with `-Dhttp2=true`; dependency is lazy |
| Support gate | Adapter tests (Debug) plus the real-client TLS integration suite (Debug and ReleaseSafe) |

## 1. Dependency pin, platform matrix, and build

### 1.1 Exact pin

| Field | Value |
| --- | --- |
| Project | nghttp2 |
| Upstream commit | `5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1` |
| Version | 1.68.1 |
| Archive URL | `https://github.com/nghttp2/nghttp2/archive/5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1.tar.gz` |
| Zig package hash | `N-V-__8AAHFQVgBhLrNKt3oni7RohxjsZw5rjtE1fOyEWx-l` |
| License | MIT (`COPYING` in the pinned source) |
| Fetch policy | `.lazy = true` in `build.zig.zon`; not fetched by the default HTTP/1 build |
| TLS provider | Pinned OpenSSL 3.5.10 LTS, Apache-2.0 |

The pin is immutable: a URL change or hash mismatch fails the build. The
committed source tree is the only nghttp2 source compiled; the build does not
use a host-installed `libnghttp2`.

### 1.2 Platform and compiler matrix

| Dimension | Supported | Notes |
| --- | --- | --- |
| Zig | `0.17.1` | Exact pin; `build.zig.zon` `minimum_zig_version` is a floor, not a pin |
| OS/ABI | `x86_64-linux-gnu` | The build panics on other targets because native TLS is restricted to the primary target |
| TLS | OpenSSL 3.5.10 LTS | Built from the pinned source; TLS 1.2 minimum |
| HTTP/2 transport | nghttp2 1.68.1 | Built from the pinned source with the C toolchain |
| Other targets | Not supported | No CI coverage; do not claim HTTP/2 support there |

### 1.3 Build prerequisites

- Zig `0.17.1` on `PATH` (`zig version` must print exactly `0.17.1`).
- A C compiler, `make`, and Perl on the build host. The build compiles the
  pinned OpenSSL and nghttp2 C sources from source.
- Network access on the first opt-in build so Zig can fetch the lazy nghttp2
  package. Subsequent builds use the local package cache.
- No system OpenSSL or nghttp2 development packages are required or used.

### 1.4 Opt-in build and test commands

```sh
zig build test-http2 -Dhttp2=true --summary all
zig build build-http2-probe build-http2-server -Dhttp2=true --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
zig build build-http2-probe build-http2-server -Dhttp2=true -Doptimize=ReleaseSafe --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
```

`zig build test-http2 -Dhttp2=true` compiles the adapter and its 25 tests.
`build-http2-server` builds the bounded multi-connection TLS listener.
`build-http2-probe` builds the one-connection smoke-test probe. The real-client
suite requires `curl`, `h2load` (from `nghttp2-client`), and `openssl` on
`PATH`; it prints an actionable error when a tool is missing.

The default `zig build` and `zig build test` do not fetch, compile, or link
nghttp2.

### 1.5 Dependency update and security-review process

Before changing the nghttp2 pin:

1. Select an immutable upstream commit or release and record its Zig package
   hash in `build.zig.zon`.
2. Verify the exact source builds with Zig `0.17.1` on `x86_64-linux-gnu`.
3. Review the upstream license, build requirements, lifecycle contract, and
   supported platforms.
4. Run `zig build test-http2 -Dhttp2=true --summary all` and the real-client
   suite in Debug and ReleaseSafe.
5. Review upstream security advisories and the pinned source's rate-limit and
   frame-handling code (`nghttp2_option.c`, `nghttp2_session.c`). Update this
   document and the ADRs when the pin or the reviewed advisory set changes.

Reviewed advisories: CVE-2026-27135 / GHSA-6933-cjhr-5qg6 (fixed by this pin;
the previous 1.68.0 pin was affected), CVE-2023-44487 / GHSA-vx74-f528-fxqg
(fixed in 1.57.0), CVE-2024-28182 / GHSA-x6x3-gv8h-m57q (fixed in 1.61.0), and
CVE-2023-35945 / GHSA-6pcr-v3hg-752p (fixed in 1.55.1). The current pin is
newer than every fixed version. Rate limits are not a substitute for the
patched dependency.

## 2. Production server API and configuration

### 2.1 Entrypoint and listener ownership

```zig
pub fn serveTls(
    comptime App: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    listener: *std.Io.net.Server,
    app: *const App,
    certificate_file: []const u8,
    private_key_file: []const u8,
    config: ServerConfig,
) !void
```

The caller creates and owns the listening socket. The example uses:

```zig
const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
var listener = try address.listen(init.io, .{ .reuse_address = true });
defer listener.deinit(init.io);
try h2.serveTls(Demo, allocator, init.io, &listener, &app, "cert.pem", "key.pem", .{});
```

`serveTls` accepts connections until the listener stops (accept returns
`error.SocketNotListening`) or the caller cancels the `Io` operation
(`error.Canceled`). It does not bind, daemonize, or reload the listener. Bind
the intended interface yourself; bind loopback only for local tests or when a
local proxy owns the public interface.

The TLS context is created and validated before the accept loop starts.
Certificate-chain or private-key load/validation failure returns
`error.InvalidTlsConfiguration` and no connection is accepted. The path slices
are copied only for the lifetime of `serveTls`.

### 2.2 Configuration defaults

`ServerConfig` fields and defaults:

| Field | Default | Meaning |
| --- | --- | --- |
| `limits` | `Limits.default` | Per-connection stream, header, body, response, and reset limits |
| `max_connections` | `128` | Maximum simultaneously admitted TLS sockets for this listener |
| `process_limits` | `ProcessLimits{}` | Process-wide limits when no shared `process_budget` is supplied |
| `process_budget` | `null` | Optional shared `*ProcessBudget` for multiple listeners |
| `handshake_timeout` | `10 s` | Absolute deadline for the TLS handshake |
| `initial_connection_timeout` | `10 s` | Absolute deadline for the 24-byte client connection preface |
| `frame_read_timeout` | `60 s` | Absolute deadline from the first byte of an HTTP/2 frame through its payload |
| `response_write_timeout` | `10 s` | One absolute deadline for a complete nghttp2 output flush |
| `idle_timeout` | `30 s` | Maximum silence between inbound TLS application-data reads |
| `shutdown_grace_period` | `10 s` | Maximum wait for active connections to drain after GOAWAY |
| `stats` | `null` | Optional `*ServerStats` for this listener |

`Limits.default`:

| Field | Default | Meaning |
| --- | --- | --- |
| `request` | `request.Limits.default` | 8 KiB target, 100 headers / 32 KiB header bytes, 128 path segments, 256 query pairs, 1 MiB body |
| `max_concurrent_streams` | `64` | Streams admitted per connection |
| `max_connection_body_bytes` | `4 MiB` | Aggregate retained request bodies per connection; must be `>= request.max_body_bytes` |
| `max_response_bytes` | `4 MiB` | Aggregate retained response bodies per connection |
| `rapid_reset_burst` | `1000` | nghttp2 stream-reset and glitch token-bucket burst |
| `rapid_reset_rate` | `33` | Sustained reset/glitch rate |

`ProcessLimits` defaults: `active_connections = 128`, `active_streams = 4096`,
`request_body_bytes = 64 MiB`, `response_body_bytes = 64 MiB`, and
`header_bytes = 64 MiB`.

If `process_budget` is set, its `ProcessBudget.limits` replace
`config.process_limits`; the per-connection `config.limits` still apply. When a
process runs multiple HTTP/2 listeners, pass the same initialized
`ProcessBudget` to each `ServerConfig.process_budget` and keep the budget and
its `ProcessStats` alive until every listener has stopped. Without a shared
budget, each listener has an independently bounded process budget.

The per-connection header aggregate is derived as
`max_concurrent_streams * request.header_bytes` (2 MiB by default); it is not a
separate configuration field.

### 2.3 Admission, overload, and narrowest-scope rejection

- Connection admission is checked against `max_connections` and the
  process-wide `active_connections`. If either budget is exhausted, the
  accepted socket is closed immediately. This is an overload signal at the
  transport level, not an HTTP status response. `ServerStats.rejected`
  increments.
- A stream refused by the process-wide stream budget is reset with
  `REFUSED_STREAM`; the connection keeps serving its other streams.
- Per-stream or connection-aggregate header overflow yields `431` on that
  stream. Per-stream or aggregate request-body overflow yields `413` on that
  stream. Neither tears down the connection.
- A response that cannot fit the retained response or header budgets is
  replaced by a clean headerless `503`; no stale status, headers, or truncated
  body is sent. Reservations for the dropped response are released
  immediately.
- Connection-wide protocol errors (malformed frames, CONTINUATION floods,
  reset-rate exhaustion) emit `GOAWAY` and terminate only that connection.
- Every rejection, reset, cancellation, and teardown path returns the active
  connection/stream/byte counters to baseline. Cumulative reset and rejection
  counters only increase.

### 2.4 Deadlines, cancellation, and graceful shutdown

All deadlines are absolute `CLOCK_MONOTONIC` deadlines. The OpenSSL adapter
switches accepted descriptors to nonblocking mode and drives `SSL_accept`,
`SSL_read`, and `SSL_write` through `poll(2)`. WANT_READ/WANT_WRITE are handled
in either direction.

- The handshake deadline is absolute.
- The initial-preface deadline is absolute.
- The frame deadline starts on the first byte of a frame and remains fixed
  through the payload; a slow-drip frame cannot refresh its frame budget.
- Idle time measures silence between received TLS application data. Whichever
  of idle or the current-frame deadline expires first closes the connection.
- A response flush, including partial writes, shares one total write deadline.
- The shutdown flag is polled at most 25 ms between checks, so an idle or
  handshaking connection notices cancellation promptly.

On listener cancellation, admission stops and the runtime signals every active
connection to begin graceful shutdown. Each connection sends `GOAWAY` naming its
last processed stream: accepted streams may finish, while nghttp2 ignores
HEADERS that would open a newer stream and the adapter resets any such late
stream with `REFUSED_STREAM`. The runtime waits *up to* `shutdown_grace_period`
for the active-connection count to reach zero, then force-closes the remainder
with `shutdown(2)` and joins the worker group. A connection still in the TLS
handshake is closed without GOAWAY.

`App.dispatch` executes synchronously on a connection worker. Closing its socket
cannot preempt a handler already running. Shutdown waits for transport workers,
but the grace duration is not a hard upper bound if application code does not
return. There is no cooperative handler-cancellation API, and Zoda makes no
claim of hard handler cancellation. Streams still in progress at forced
shutdown are interrupted; clients must treat them as interrupted and retry only
when safe.

### 2.5 Stats

`ServerStats` (optional per listener) has atomic counters:

| Field | Meaning |
| --- | --- |
| `active` | Currently admitted connections |
| `peak` | Maximum `active` observed |
| `admitted` | Connections admitted by the local `max_connections` check |
| `rejected` | Connections refused by local or process admission |
| `finished` | Connection workers that completed |
| `failed` | Adapter init or serve failures |

`ProcessStats` (behind a shared or per-listener `ProcessBudget`) exposes
`active_connections`, `active_streams`, `request_body_bytes`,
`response_body_bytes`, `header_bytes`, `resets`, and `limit_rejections`.
`ProcessStats.snapshot()` returns a thread-safe `ProcessStatsSnapshot`.
`Adapter.sessionStats()` (backed by `zoda_http2_session_get_stats`) returns the
connection-local `active_streams`, `active_request_body_bytes`,
`active_response_body_bytes`, `active_header_bytes`, `resets`, and
`limit_rejections`.

Counters cover retained HTTP fields and bodies, not application allocations.
They exclude nghttp2/OpenSSL session state, allocator metadata, decoded request
copies while dispatch runs, and the transient drained-output copy described
below.

### 2.6 Allocator and thread-safety obligations

- The `allocator` passed to `serveTls` must be thread-safe. Connection tasks
  run concurrently and allocate connection/task/adapter state from it.
- The app's response allocator (for example `std.heap.smp_allocator` in
  `examples/http2_server.zig`) must be thread-safe.
- The adapter uses one nghttp2 session per connection and a per-connection
  scratch arena for request dispatch. Dispatch callbacks execute synchronously
  in that connection's event loop; separate connections may dispatch
  concurrently.
- App and plugin shared mutable state must be thread-safe. There is no global
  dispatch lock.
- The C adapter uses libc allocation; the HTTP/2 module links libc.

## 3. TLS, ALPN, and deployment topology

### 3.1 Selected topology

The supported initial production topology is **dedicated TLS listeners per
protocol**:

- `http2_transport.serveTls` serves an `h2`-only listener.
- The existing `server.serve` with `server.Config.tls` remains HTTP/1.1-only and
  negotiates `http/1.1` ALPN.
- There is no shared Zoda TLS listener and no mixed-protocol ALPN dispatcher.
  HTTP/1.1 and HTTP/2 do not share a port in Zoda.
- Deployments may put a proxy in front of the separate listeners. The proxy
  must explicitly configure its origin protocol; it cannot rely on forwarded
  headers or implicit negotiation.

### 3.2 Certificate setup and rotation

- `certificate_file` is a PEM certificate chain; `private_key_file` is the
  matching PEM private key.
- OpenSSL loads and validates the chain, key, and key match before the accept
  loop starts. A mismatch or unreadable file fails startup with
  `error.InvalidTlsConfiguration`.
- TLS 1.2 is the minimum protocol version; TLS 1.3 is available through
  OpenSSL.
- The TLS context is shared by all connections for the lifetime of `serveTls`.
  Certificate rotation requires a listener restart. There is no in-process
  reload or hot rotation.
- Keep private-key files readable only by the service account.

### 3.3 ALPN behavior

The server selects only ALPN `h2` through `nghttp2_select_alpn`. After the
handshake it verifies that the selected protocol is exactly `h2`. Clients offering no ALPN or only unsupported
protocols (for example `http/1.1`) are closed without an HTTP response and
without falling back to HTTP/1.1. There is no h2c upgrade path on this listener.

### 3.4 Proxy trust boundary and origin protocol

A TLS-terminating proxy may forward to Zoda using either:

- HTTP/1.1 to the existing `server.serve` listener, or
- HTTP/2 prior-knowledge cleartext (h2c) to a Zoda cleartext adapter
  (`http2_transport.serve`) that you place on that trusted hop. The shipped
  production entrypoint is `serveTls`.

The proxy-to-origin hop must be private, trusted, or tunnel-protected. Do not
infer the origin protocol from `X-Forwarded-Proto`, `Forwarded`, or any other
request header; Zoda does not trust such headers by default. Configure the
origin protocol explicitly in the proxy and in Zoda.

The HTTP/2 adapter does not enforce a Host/authority allow-list. `:authority`
is converted to a `Host` field only when no `Host` field is present. Use the
`host_authorization` plugin or application checks when an allow-list is
required; forwarded host fields are ignored by that plugin.

### 3.5 Browser HTTPS HTTP/2 versus h2c

Browser and public HTTPS HTTP/2 use TLS with ALPN `h2` on the dedicated TLS
listener. Cleartext prior-knowledge h2c is a separate local/test facility. It is
not a browser substitute, is not negotiated by browsers, and should only be
used on loopback or a deliberately trusted cleartext link unless the deployment
security model explicitly provides otherwise. The h2c probe accepts one
connection and is not a production server.

## 4. Request conversion behavior

For each accepted HTTP/2 stream the adapter:

1. Extracts `:method`, `:path`, and `:authority`.
2. Filters pseudo-headers out of `Request.headers`. `:scheme` and other
   pseudo-headers are ignored and never exposed to applications. `:scheme` is
   not used to select TLS or the origin protocol.
3. Converts `:authority` into a regular `Host` field only if no `host` field is
   already present. Both fields are otherwise preserved as received. The
   synthesized `Host` counts against header and process budgets.
4. Parses `:path` with `request.parseOriginForm`; the query string is preserved
   and the existing strict origin-form rules apply. Absolute-form,
   authority-form, empty, fragment-bearing, whitespace-bearing, malformed
   percent-escape, dot-segment, and decoded slash/backslash/NUL targets are
   rejected.
5. Copies regular fields in order, preserving repeats (for example multiple
   `x-*` fields).
6. Buffers the request body under the configured limits.
7. Dispatches at most once per accepted stream when END_STREAM is received.

Method mapping is explicit:

| HTTP/2 `:method` | Zoda method |
| --- | --- |
| `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, `HEAD`, `OPTIONS`, `TRACE`, `CONNECT`, `QUERY` | Matching `router.Method` |
| Anything else | `501` from the adapter; `App.dispatch` is not called |

`CONNECT` is parsed as a method only; HTTP/2 extended CONNECT / WebSocket
tunneling is not implemented. There is no automatic HEAD-to-GET routing
fallback; a route must opt in with `Request.isGetOrHead()`. HEAD response bodies
are suppressed after dispatch.

Request limit and error mapping:

| Condition | Result |
| --- | --- |
| Invalid or non-origin-form `:path` | `400` |
| Target longer than `request.target_bytes` | `414` |
| Header count or header bytes over the per-stream or connection aggregate budget | `431` |
| Request body over the per-stream or aggregate budget | `413` |
| Missing method or path | `400` |
| Unsupported method | `501` |
| Process stream budget exhausted | `REFUSED_STREAM`; connection continues |
| Malformed frames / CONTINUATION flood / reset-rate exhaustion | `GOAWAY`; connection closes |

Header and body limits are applied per stream and at the connection and process
aggregates described in §2.2. Limit rejections are answered without invoking
`App.dispatch`. There is no request-body streaming or trailer storage in the
HTTP/2 adapter; trailers are not exposed to applications.

## 5. Response conversion behavior

- `:status` is generated from `response.status_code`. Only final `2xx`-`5xx`
  statuses are supported; a value outside `200`-`599` becomes `500`. `1xx` is
  not supported.
- Regular response headers are copied in order and repeated fields are
  preserved (notably `Set-Cookie`). Response header names are lowercased.
- `content-type` is added from `response.content_type` when the handler did not
  already set one.
- Hop-by-hop and connection-specific fields are filtered: `connection`,
  `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`, and `te`,
  plus any field named in a `Connection` value. Pseudo-headers, invalid header
  names/values, and fields that do not pass nghttp2 validation are dropped.
  `Content-Length` is forwarded as a regular field; HTTP/2 framing and flow
  control are owned by nghttp2.
- Bodies are buffered. For `204`, `205`, `304`, and HEAD responses the body is
  suppressed before sizing and budget reservation.
- Body bytes are emitted through nghttp2's data provider under HTTP/2 flow
  control. Retained response bytes are bounded per connection and process-wide.
  A response that exceeds those budgets becomes a clean `503` and releases its
  reservation. A client that stops reading is closed on the response-write
  deadline rather than retaining or flushing an unbounded response.
- `Response.BodyStream` (streamed response bodies) is not supported over
  HTTP/2. A streamed response is closed and answered with `501`.
- A handler error, a nonzero dispatch result, or an unrepresentable response
  becomes a clean `500`; the adapter does not leak allocations or send a
  partially written response.

## 6. Production and local examples

### 6.1 Production listener

The production example is `examples/http2_server.zig`. It is a bounded,
multi-connection TLS listener, not the one-connection probe:

```sh
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout key.pem -out cert.pem -days 1 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost

zig build http2-server -Dhttp2=true -- cert.pem key.pem 18443
```

The argument order is `cert.pem key.pem port [max-connections
[handshake-ms initial-ms frame-ms write-ms idle-ms shutdown-ms]]`. The example
binds loopback for safety; bind the intended interface in your own entrypoint or
place it behind a proxy.

Verify with curl and h2load:

```sh
curl --http2 --cacert cert.pem https://localhost:18443/
curl --http2 --cacert cert.pem --data-binary @body.bin https://localhost:18443/echo
h2load -n 128 -c 8 -m 16 https://localhost:18443/
```

`h2load -c 8 -m 16` exercises simultaneous TCP clients and multiplexed streams.
Use `--http1.1` to confirm the h2-only listener rejects HTTP/1.1; it must not
return a successful HTTP response.

### 6.2 Local cleartext h2c smoke test

The one-connection probe is for local adapter checks only:

```sh
zig build http2-probe -Dhttp2=true -- 18972
curl --http2-prior-knowledge http://127.0.0.1:18972/
```

The probe accepts exactly one connection and exits. Its default mode is
cleartext prior-knowledge h2c; it also has a local `--tls` mode. It is not a
production deployment and does not provide h2c upgrade.

## 7. Unsupported features and operational caveats

- No HTTP/1.1 fallback, shared-port ALPN routing, or automatic protocol
  detection.
- No HTTP/2 server push.
- No h2c upgrade (`Upgrade: h2c` / `HTTP2-Settings`) and no automatic
  cleartext negotiation. Only prior-knowledge h2c or the probe's local
  one-connection TLS mode on a trusted/local hop.
- No streamed `Response.BodyStream`; responses are buffered and streamed
  responses return `501`.
- No request-body streaming or trailer exposure; request bodies are buffered.
- No in-process certificate rotation; restart the listener.
- No hard application-handler cancellation. A synchronous handler that does not
  return delays shutdown beyond the grace interval until it returns.
- No automatic Host/authority allow-list; configure `host_authorization` or app
  checks.
- `CONNECT` is parsed as a method but extended CONNECT tunneling is not
  implemented.
- `1xx` responses are not supported.
- The listener does not bind or daemonize; the caller owns the socket and
  process lifecycle.
- HTTP/2 support is limited to the primary `x86_64-linux-gnu` target.

## 8. Verification evidence

### 8.1 Adapter and runtime tests

`zig build test-http2 -Dhttp2=true` runs 25 tests. The suite drives raw HTTP/2
frames and the real `serveTls` path over loopback with a TLS `h2` client. It
covers:

- method/target conversion, pseudo-header exclusion, repeated request headers,
  malformed targets, unsupported methods, and one dispatch per stream;
- response status, repeated headers, hop-by-hop filtering, body/status
  suppression, response limits, and `BodyStream` -> `501`;
- rapid reset/reset bursts, stream flood/process stream budget, oversized
  headers/body, aggregate request/response exhaustion, CONTINUATION floods,
  peer GOAWAY, malformed frames, output backpressure, induced allocation
  failures, and accounting recovery;
- slow handshake, partial preface, trickled frame, idle peer, blocked reader,
  peer reset, graceful drain, and forced shutdown, each returning admission and
  retained-byte counters and the testing allocator to baseline.

### 8.2 Real-client integration suite

`tests/http2_real_client.py` uses the production TLS server and the h2c probe
through real clients rather than adapter callbacks. It checks:

- successful route, `404`, request body echo, oversized body `413`, and repeated
  response headers;
- certificate/key mismatch rejection, malformed TLS handshake recovery,
  concurrent TLS requests, connection admission and slot recovery, handshake
  and preface/frame/idle deadlines, and overload shedding;
- missing/unsupported ALPN rejection and h2-only rejection of HTTP/1.1;
- multiplexed h2load (`-c 1 -m 16`), simultaneous TCP clients (`-c 8 -m 1`),
  backpressure closure, and a bounded RSS envelope under sustained load;
- cleartext prior-knowledge h2c against the probe.

### 8.3 Exact commands and CI

```sh
# CI Debug step
zig build test-http2 build-http2-probe build-http2-server -Dhttp2=true --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe

# CI ReleaseSafe step
zig build build-http2-probe build-http2-server -Dhttp2=true -Doptimize=ReleaseSafe --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
```

The local equivalent may run the Debug adapter test and builds as separate
invocations. CI runs these in `.github/workflows/ci.yml` under the "Build and
test" job: "Install HTTP/2 client tools", "Build and test opt-in nghttp2 HTTP/2
transport", and "HTTP/2 runtime boundary checks (ReleaseSafe)". Local
verification on 2026-12-07 with Zig `0.17.1`, curl `8.23.0` (nghttp2 `1.71.0`),
h2load `1.71.0`, and OpenSSL `4.1.0` reported 25/25 adapter tests passing in
Debug and "HTTP/2 real-client checks passed" in both Debug and ReleaseSafe.

The production-support label applies only to the h2-only TLS listener on the
primary target and only when these commands pass for the merge commit. Attach
the CI run URL for that commit to issue #119 before closing the support
contract. The one-connection probe is never covered by that label.

## 9. Historical implementation notes and decisions

- Dedicated h2-only TLS listener per protocol; no mixed ALPN on a shared Zoda
  socket. See [ADR-0005](adr_0005_http2_deployment.md).
- nghttp2 remains the pinned framing/HPACK implementation; the listener owns
  TLS, bounded connection admission, socket timeouts, and shutdown.
- Buffered responses are supported; Zoda `BodyStream` responses map to `501`.
- nghttp2 was selected over the work-in-progress `http2.zig` candidate because
  it is a mature C implementation with a stable dispatch API and an MIT
  license.
- The adapter owns one nghttp2 session per connection. Streams are multiplexed
  and independently bounded, but dispatch callbacks execute synchronously in
  the connection's nghttp2 event loop; separate connections may be served
  concurrently by the caller runtime.
- nghttp2 is configured with max concurrent streams, maximum header list size,
  maximum CONTINUATION count (8), stream-reset and glitch rate limits,
  a 32-frame outbound ACK cap, 16 settings entries per frame, a send-header-block
  cap equal to the configured header byte limit, and a 4 KiB deflate dynamic
  table. Rapid-reset mitigation relies on the configured rate limiter and
  Zoda's concurrency cap; CVE-2023-44487 is not considered mitigated merely by
  the version number or defaults.
- The generic reader/writer adapter (`http2_transport.serve`) caps each drained
  output batch at the connection response-body budget plus its stream header
  budget and 1 MiB of frame/control overhead. Exceeding that cap fails the
  connection. This transient output copy is additional memory outside retained
  body counters and must be included when sizing the process memory envelope.
