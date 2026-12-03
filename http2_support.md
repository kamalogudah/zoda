# HTTP/2 support plan

**Status:** Experimental opt-in production listener available on the primary target
**Scope:** Add HTTP/2 as an additional Zoda server transport while retaining the existing HTTP/1.x transport.  
**Protocol implementation:** [nghttp2](https://nghttp2.org/) through a narrow C adapter
**Dependency:** nghttp2 commit `534b74b72524e962c18c7146470914632ca7eb2d`, archive hash `N-V-__8AALVKVgA4Oqi8X-xkP7HDKLUlpKn8i_yzavFifn0W` (lazy, opt-in)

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
bounds concurrent sockets; `io_timeout` bounds blocking TLS I/O, and shutdown
waits for the grace interval before shutting down active sockets. TLS material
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
limits, and an aggregate buffered-body cap are configured.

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
