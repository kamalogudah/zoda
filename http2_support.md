# HTTP/2 support plan

**Status:** Experimental opt-in production listener available on the primary target
**Scope:** Add HTTP/2 as an additional Zoda server transport while retaining the existing HTTP/1.x transport.  
**Protocol implementation:** [nghttp2](https://nghttp2.org/) through a narrow C adapter
**Dependency:** nghttp2 commit `5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1`, archive hash `N-V-__8AAHFQVgBhLrNKt3oni7RohxjsZw5rjtE1fOyEWx-l` (1.68.1; lazy, opt-in)

## Goal

Zoda applications should be able to serve the same routes, middleware, and
plugins over HTTP/1.x and HTTP/2. HTTP/1.x remains supported and independently
usable. The HTTP/2 protocol implementation belongs behind a transport adapter;
applications continue to use Zoda's `App.dispatch` and should not need to
rewrite their route functions.

## Current Zoda boundary

- `src/app.zig` exposes `App.dispatch(*router.Request) !response.Response`.
- `src/request.zig` owns origin-form target parsing, decoded path/query data,
  repeated headers, and bounded request-body storage.
- `src/response.zig` owns the response status, headers, buffered body, and an
  optional pull-based body stream.
- `src/transport.zig` implements HTTP/1 framing and calls `App.dispatch`.
- `src/server.zig` provides the bounded concurrent socket runtime used by the
  HTTP/1 server.
- `src/root.zig` currently exports the HTTP/1 `transport` and `server` modules.

The existing HTTP/1 socket server does not negotiate HTTP/2. HTTP/2 must have
its own protocol transport and runtime integration; sending HTTP/2 bytes to
`std.http.Server` is not a viable adaptation.

## Proposed architecture

Add an optional HTTP/2 adapter module (`src/http2_transport.zig`) that binds
nghttp2's request dispatcher to Zoda's app API. Keep
the HTTP/1 transport and its public APIs intact.

For each HTTP/2 stream, the adapter should:

1. Convert the HTTP/2 method and request target into Zoda's `router.Method` and
   origin-form target. Preserve the query string so `request.parseOriginForm`
   applies Zoda's existing path and query validation.
2. Convert regular HTTP/2 fields into Zoda request headers. Do not expose
   pseudo-headers as ordinary application headers. Reject or handle malformed
   targets, unsupported methods, excessive headers, and oversized bodies using
   explicit, tested mappings.
3. Construct a request arena under Zoda's request limits, attach the body, and
   dispatch through the same `App.dispatch` used by HTTP/1.
4. Convert the returned Zoda response into the upstream HTTP/2 response,
   preserving supported status, regular headers, repeated fields, and body.
   Remove or reject HTTP/1-only framing headers such as `Transfer-Encoding`;
   HTTP/2 owns stream framing and flow control.
5. Release request and response-owned data only after the HTTP/2 implementation
   has finished using it. Confirm whether the upstream response API copies or
   takes ownership of header/body bytes before choosing the allocator/lifetime
   strategy.

Expose an explicit HTTP/2 server entrypoint/configuration rather than silently
changing the behavior of `server.serve`. Document how an application starts the
two transports. Whether one Zoda process runs both listeners concurrently or
deployments run one transport behind a proxy should be settled during the
runtime design stage.

## TLS and protocol negotiation

**Current mode:** `http2_transport.serveTls` runs a bounded concurrent listener
and negotiates `h2` only using the pinned OpenSSL provider. It validates the
certificate chain and matching private key before accepting, applies socket
read/write timeouts, tracks admitted connections, and drains then shuts down
connections during listener shutdown. The HTTP/1 production listener remains
independently available and negotiates `http/1.1` only. Neither listener
provides shared-port ALPN routing.

#### Deadline and shutdown contract

`ServerConfig` has independent 10-second TLS handshake, 10-second initial
preface, 60-second frame-read, 10-second response-write, 30-second idle, and
10-second shutdown-grace defaults. These are HTTP/2-specific and do not inherit
HTTP/1 settings. The OpenSSL adapter switches accepted descriptors to
nonblocking mode and drives `SSL_accept`, `SSL_read`, and `SSL_write` through
`poll(2)` against `CLOCK_MONOTONIC` absolute deadlines. WANT_READ/WANT_WRITE
are handled in either direction; a response flush, including partial writes,
shares one total write deadline. The initial preface deadline is absolute, and
the frame deadline starts on the first byte and remains fixed through the
frame payload. Idle time measures silence between received TLS application
data; whichever of idle or current-frame deadline expires first closes the
connection. A slow-drip frame therefore cannot refresh its frame budget.

On listener cancellation, admission stops and the runtime signals every active
connection to begin graceful shutdown. Each signaled connection sends GOAWAY
naming its last processed stream: already accepted streams may finish, while
nghttp2 ignores HEADERS that would open a newer stream and the adapter resets
any such late stream with `REFUSED_STREAM`. The runtime then waits *up to*
`shutdown_grace_period` for the active-connection count to reach zero, polling
as workers drain; it does not sleep the full interval when connections finish
early. Whatever remains after grace is force-closed with `shutdown(2)`, and the
connection task group is canceled/joined. Streams still in progress at forced
shutdown are interrupted; clients must treat them as interrupted and retry only
when safe. The task group is joined before TLS context teardown and the
active-connection count is asserted back at zero.

The shutdown signal is a per-connection flag polled by the OpenSSL adapter's
`poll(2)` waits (at most 25 ms between checks), so an idle or handshaking
connection notices cancellation promptly rather than only at its next I/O
deadline. Once a connection is draining, its reads use the ordinary I/O
deadlines again and the caller's grace expiry force-closes the socket if the
peer never finishes. A connection still in the TLS handshake when shutdown
arrives is closed without GOAWAY (it never became an HTTP/2 connection).

`App.dispatch` executes synchronously on a connection worker. Closing its
socket cannot preempt a handler already running. Shutdown waits for transport
workers, but the grace duration is not a hard upper bound if application code
does not return. There is no cooperative handler-cancellation API, and Zoda
makes no claim of hard handler cancellation. HTTP/1 deadline and shutdown
behavior remain separate and unchanged.

The upstream HTTP/2 core is transport-neutral and its documented TLS support is
provided by an external adapter. HTTP/2 over TLS requires a TLS endpoint that
negotiates ALPN `h2`. HTTP/1.1 and HTTP/2 on the same public TLS port therefore
need a TLS/ALPN layer that can route a negotiated connection to the correct
protocol implementation.

### Initial deployment contract (support decision for #114)

The supported initial production topology is **(a), dedicated TLS listeners
per protocol**. `http2_transport.serveTls` serves the h2-only listener and the
existing `server.serve` remains HTTP/1.1-only. There is no shared-port ALPN
dispatcher. Clients offering no ALPN or only unsupported protocols are closed
without falling back to HTTP/1.1. The h2 listener's `ServerConfig.max_connections`
bounds concurrent sockets; the phase-specific budgets above bound TLS and
protocol I/O, and shutdown waits for the grace interval before shutting down
active sockets. TLS material
is validated before accept; rotation requires listener restart.

A TLS-terminating proxy may still be used, with the origin protocol explicitly
configured as HTTP/1.1 or HTTP/2 prior-knowledge cleartext. That cleartext hop
must be private/trusted or tunnel-protected. Do not infer origin protocol from
`X-Forwarded-Proto`, `Forwarded`, or any other request header; Zoda does not
trust such headers by default.

The probe also supports cleartext prior-knowledge h2c for local tests. h2c is
only appropriate on loopback or a deliberately trusted cleartext hop; it is not
a browser-facing substitute for HTTPS/ALPN. This opt-in implementation is
limited to `x86_64-linux-gnu`.

Historical implementation notes:

- Separate listeners do not imply support for a shared address/port.
- **TLS front end:** a proxy terminates TLS/ALPN and forwards HTTP/1 to the
  existing Zoda server or HTTP/2 to the h2 origin using explicitly configured
  origin protocol settings.
- **Native TLS:** the HTTP/1 server now provides this through the pinned
  OpenSSL provider, with certificate configuration, deadlines, cleanup, and
  `http/1.1` ALPN. It does not select or route `h2`.

The probe remains a one-connection local smoke-test utility. Use
`zig build http2-server -Dhttp2=true -- cert.pem key.pem 18443` for the bounded
TLS listener.

## Dependency compatibility gate

Zoda selected nghttp2 instead of the work-in-progress `http2.zig` candidate.
The dependency is pinned to the immutable upstream commit and Zig package
content hash above, and is fetched lazily only for `-Dhttp2=true`. nghttp2 is a
mature C implementation under the MIT license; the adapter compiles its
protocol sources with the existing C toolchain. The adapter owns one nghttp2
session per connection. Streams are multiplexed and independently bounded, but
dispatch callbacks execute synchronously in the connection's nghttp2 event
loop; separate connections may be served concurrently by the caller runtime.
Rapid-reset rate limits, a concurrent-stream cap, per-stream header/body
limits, and an aggregate buffered-body cap are configured. The adapter also
limits retained response bodies to 4 MiB per connection by default; exceeding
that budget produces a bounded 503 response. This prevents completed responses
on flow-control-stalled streams from accumulating without bound. Response
bodies are released on stream close/cancel.

### HTTP/2 resource/security bounds (#117)

`ServerConfig.max_connections` (default 128) bounds admitted TLS sessions per
listener. `ProcessLimits.active_connections` (default 128) and the other
`ProcessLimits` fields enforce shared process-wide limits for that listener.
When a process runs multiple HTTP/2 listeners, pass the same initialized
`ProcessBudget` to each `ServerConfig.process_budget`; keep that budget and its
`ProcessStats` alive until all listeners have stopped. Without a shared budget,
each listener has an independently bounded budget.
`Limits.max_concurrent_streams` (64) bounds streams per connection;
`request.max_body_bytes` (1 MiB) and `max_connection_body_bytes` (4 MiB) bound
request bodies; `request.max_headers` (100) and `request.header_bytes` (32 KiB)
bound each stream's decoded header storage; `max_response_bytes` (4 MiB) bounds
response bodies awaiting nghttp2 transmission per connection. The defaults
therefore cap retained request bodies, response bodies, and decoded header
storage to 64 MiB each across a shared budget, with at most 4096 active streams
and 128 active connections. Per-connection caps remain stricter where
applicable. The adapter holds additional bounded allocator metadata, decoded
request copies while dispatch runs, and nghttp2/OpenSSL session state; the byte
counters specifically cover retained HTTP fields and bodies, not application
allocations. `ProcessStats.snapshot()` provides a thread-safe snapshot of active
connections/streams, retained byte counts, stream resets, and budget rejections;
`Adapter.sessionStats()` (backed by `zoda_http2_session_get_stats`) exposes the
same retained-byte and reset/rejection counters for one connection. The generic
reader/writer adapter additionally caps each drained output batch at the
connection response-body budget plus its stream header budget and 1 MiB of
frame/control overhead. Exceeding that cap fails the connection. This temporary
output copy is additional memory outside retained-body counters and must be
included when sizing the process memory envelope.

Rejections act at the narrowest appropriate scope. A stream refused by the
process-wide stream budget is reset with `REFUSED_STREAM` while the connection
keeps serving its other streams; it is not torn down. Per-stream header/body
overflows yield 431/413 on that stream only. A response that cannot fit the
retained-response budgets is replaced by a clean headerless 503 (never a stale
status/headers with a truncated body), and the budgets reserved for the dropped
response are released immediately. Connection-wide protocol errors (malformed
frames, CONTINUATION floods, reset-rate exhaustion) emit GOAWAY and terminate
only that connection. Every rejection, reset, cancellation, and teardown path
returns the active connection/stream/byte counters to baseline; cumulative
reset/rejection counters only increase.

The pinned revision is nghttp2 `5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1`
(version 1.68.1). This is the upstream fix commit for **CVE-2026-27135 /
GHSA-6933-cjhr-5qg6**; the previous 1.68.0 pin was in its affected range
(`<= 1.68.0`). The advisory describes an assertion failure after session
termination followed by a malformed frame and has no workaround, so rate limits
are not a substitute for the patched dependency.

Related upstream advisories reviewed: CVE-2023-44487 / GHSA-vx74-f528-fxqg
(fixed in 1.57.0), CVE-2024-28182 / GHSA-x6x3-gv8h-m57q (fixed in 1.61.0),
and CVE-2023-35945 / GHSA-6pcr-v3hg-752p (fixed in 1.55.1). The current pin is
newer than each fixed version. Zoda explicitly sets max concurrent streams, maximum header
list size, maximum CONTINUATION count (8), stream-reset and glitch rate limits,
plus adapter-side per-stream, connection-local, and shared process-wide
body/header/response limits. nghttp2 is additionally configured with a 32-frame
outbound ACK cap, 16 settings entries per frame, a send-header-block cap equal
to the configured header byte limit, and a 4 KiB deflate dynamic table.
Rapid-reset mitigation relies on nghttp2's configured stream-reset rate limiter
and Zoda's concurrency cap; CVE-2023-44487 is not considered mitigated merely
by the version number or defaults. The pinned source's rate-limit options are
reviewed in `nghttp2_option.c` and the session frame handling in
`nghttp2_session.c`; update the immutable pin and repeat this review whenever
upstream security advisories affect nghttp2. HTTP/1 limits and runtime are
independent and unchanged.

### Adversarial verification (#117)

The adapter is exercised with raw HTTP/2 frames (not only library defaults) in
`zig build test-http2 -Dhttp2=true`, and over real TLS with curl/h2load/OpenSSL in
`tests/http2_real_client.py`. Covered behaviors:

- **Rapid reset / reset bursts:** a configured low reset-rate burst emits GOAWAY
  after the token bucket drains, and active counters recover (CVE-2023-44487).
- **Stream flood / process stream budget:** a refused stream is reset with
  `REFUSED_STREAM` while the connection continues serving other streams.
- **Oversized headers / body:** per-stream overflows yield 431 / 413 and release
  their retained bytes.
- **Aggregate request-body exhaustion across streams:** only the streams that
  exceed the connection/process body budget are rejected; earlier streams succeed.
- **Aggregate response-body exhaustion:** an over-budget response becomes a clean
  503 and releases its reservation.
- **Excessive CONTINUATION frames:** more than the configured cap fails the
  connection (CVE-2024-28182) and recovers accounting.
- **Peer GOAWAY:** admitted streams finish; accounting recovers.
- **Malformed frames:** a connection error emits GOAWAY and recovers accounting.
- **Output backpressure:** a TLS client that stops reading is closed on the
  response-write deadline rather than retaining/flushing an unbounded response.
- **Allocation failure:** induced Zig allocator failures across init/dispatch are
  handled without leaks (C `malloc`/`realloc` failure paths release their budget
  reservations and fail the narrowest scope).
- **Accounting recovery:** after every rejection/error/cancellation path the
  active connection/stream/byte counters return to zero and the testing allocator
  reports no leaks.
- **Bounded memory / overload:** sustained multiplexed h2load load stays within a
  calculable RSS envelope and the listener keeps serving; over-limit connections
  are shed deterministically and slots recover.

The process-wide budget is the authoritative worst-case bound: with a shared
`ProcessBudget`, retained request bodies, response bodies, and decoded headers are
each capped at the configured `ProcessLimits` (64 MiB defaults) regardless of how
many connections or listeners exist. Without a shared budget, multiply the
per-listener envelope by the number of listeners. Add the transient drained-output
copy, nghttp2/OpenSSL session state, and allocator metadata when sizing RSS.

### Deadline, cancellation, and shutdown verification (#118)

`zig build test-http2 -Dhttp2=true` also drives the real `serveTls` path over
loopback with a TLS `h2` client and asserts that every exit path returns the
admission count, the process-wide retained-byte counters, and the testing
allocator to baseline:

- **Slow handshake:** an accepted peer that sends no ClientHello is closed on
  the absolute handshake budget.
- **Partial preface / trickled frame / idle peer:** each is closed on its own
  absolute budget; a slow-drip frame cannot refresh its frame deadline.
- **Blocked reader:** a client that stops reading is reclaimed without the full
  response being flushed.
- **Peer reset:** a TCP RST with an open stream releases its retained bytes.
- **Graceful shutdown:** an idle connection receives GOAWAY and drains well
  before the full grace interval; an in-flight accepted stream finishes during
  grace.
- **Forced shutdown:** a connection that cannot drain is force-closed after the
  grace interval and its worker is reaped.

No test claims application-handler preemption; the synchronous `App.dispatch`
contract above is unchanged. The HTTP/1 deadline and shutdown tests are
unmodified and remain green.

Before adding the dependency:

1. Select an immutable upstream commit or release and record its package hash.
2. Verify that exact source builds with Zoda's pinned Zig compiler and the
   primary supported platform.
3. Review the upstream license, build requirements, lifecycle contract, and
   supported platforms before expanding beyond the current opt-in probe.
4. Keep the dependency optional/lazy so HTTP/1-only builds do not fetch it.

The commit-pinned nghttp2 sources compile with Zig 0.17.1 on
`x86_64-linux-gnu`; the adapter unit test and HTTP/2 probe compile locally. The
real-client harness uses curl and h2load in CI. Maintenance and security
updates remain an explicit dependency-review responsibility; the pin is not a
claim that vulnerabilities cannot exist in the protocol library.

## Initial scope

The first useful slice should support ordinary HTTP/2 requests and buffered
responses through the existing Zoda app API, with explicit request/response
limits and correct HTTP/2 framing behavior.

Treat these as follow-up work unless the upstream APIs make them straightforward
without weakening ownership or bounds:

- Bridging Zoda's arbitrary pull-based `Response.BodyStream` to the upstream
  HTTP/2 streaming response API. The upstream streaming API requires an inline,
  self-contained source and rejects reference-bearing state; Zoda's current
  stream source uses a context pointer and callbacks. Do not force this into an
  unsafe or lifetime-ambiguous adapter.
- h2c upgrade handling or automatic negotiation on a cleartext socket.
- HTTP/2-specific server push or APIs that change route/application semantics.

## Correctness and concurrency requirements

- Each connection has independent nghttp2/session and request adapter state.
  Handlers on one connection are dispatched synchronously by nghttp2; separate
  connection tasks may dispatch concurrently. App/plugin shared mutable state
  must be thread-safe, and the runtime allocator must be thread-safe.
- Keep Zoda's strict origin-form path/query parsing and request size limits;
  protocol parsing must not bypass them.
- Do not copy HTTP/2 pseudo-headers into `Request.headers`.
- Filter HTTP/1 connection-specific fields from HTTP/2 responses and let the
  HTTP/2 transport generate framing.
- Preserve repeated ordinary headers (notably `Set-Cookie`) if supported by
  both APIs; otherwise document and test any limitation.
- Map Zoda's numeric status range to the HTTP/2 library's status representation
  explicitly. Determine behavior for codes not represented by that API before
  release.
- Define what happens when a Zoda handler errors or returns a response that
  cannot be represented by the HTTP/2 API; do not silently leak allocations or
  return a partially written response.
- Keep transport-specific request/response conversions in the adapter rather
  than adding HTTP/2 branching throughout the router, plugins, and app layer.

## Test plan

### Adapter-level tests

- Method and target conversion, including query strings and malformed targets.
- Request headers: duplicate fields, pseudo-header exclusion, limits, and
  forbidden/unsupported fields.
- Body transfer and body-limit rejection.
- Response status, content type, repeated headers, body, and removal of
  HTTP/1-only framing headers.
- Response/body ownership and cleanup on both successful dispatch and errors.
- Unsupported methods/statuses and dispatch failure behavior.

### HTTP/2 integration tests

- Exercise the real upstream HTTP/2 connection/server path with at least a
  successful route, a 404, a request body, repeated response headers, and
  concurrent streams.
- Verify the HTTP/1 test suite remains unchanged and passes.
- TLS real-client tests validate the certificate, `h2` request handling,
  rejection of HTTP/1.1-only ALPN, absent ALPN, malformed handshakes, startup
  key mismatch, concurrent connections, admission bounds, and teardown.
- Add the relevant checks to CI only after local compatibility and integration
  behavior are established.

## Suggested implementation sequence

1. **Dependency spike:** pin a candidate revision locally, inspect its exact
   dispatcher/context/response APIs and build configuration, and verify
   compiler/platform compatibility. No public API changes yet.
2. **Adapter:** implement request conversion, `App.dispatch` invocation, and
   response conversion with focused tests. Initially support buffered bodies.
3. **HTTP/2 server entrypoint:** configure the upstream server/runtime, limits,
   allocator ownership, and shutdown behavior. Keep HTTP/1 independently usable.
4. **Real protocol tests:** cover multiple streams, cleanup, limits, and
   existing HTTP/1 regression behavior.
5. **Documentation and support contract:** update README, platform/support
   documentation, and CI only after the supported deployment mode is decided.
6. **Streaming follow-up:** add only after its API and ownership boundaries are
   designed and tested.

## Decisions recorded

- Dedicated h2-only TLS listener per protocol; no mixed ALPN on a shared Zoda
  socket. See [ADR-0005](adr_0005_http2_deployment.md).
- nghttp2 remains the pinned framing/HPACK implementation; the listener owns
  TLS, bounded connection admission, socket timeouts, and shutdown.
- Buffered responses are supported; Zoda `BodyStream` responses map to 501.
