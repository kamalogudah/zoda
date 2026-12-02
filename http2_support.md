# HTTP/2 support plan

**Status:** Proposal  
**Scope:** Add HTTP/2 as an additional Zoda server transport while retaining the existing HTTP/1.x transport.  
**Candidate protocol implementation:** [`hendriknielaender/http2.zig`](https://github.com/hendriknielaender/http2.zig)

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

Add an optional HTTP/2 adapter module (provisionally `src/http2_transport.zig`)
that binds the upstream `http2.zig` request dispatcher to Zoda's app API. Keep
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

**Current status:** issue #110 adds native OpenSSL TLS to the existing HTTP/1
server on `x86_64-linux-gnu`. The endpoint negotiates `http/1.1` only; this
HTTP/2 proposal still needs an explicit h2-capable TLS routing integration.

The upstream HTTP/2 core is transport-neutral and its documented TLS support is
provided by an external adapter. HTTP/2 over TLS requires a TLS endpoint that
negotiates ALPN `h2`. HTTP/1.1 and HTTP/2 on the same public TLS port therefore
need a TLS/ALPN layer that can route a negotiated connection to the correct
protocol implementation.

Initial implementation should choose and document one supported deployment
mode:

- **Separate listeners:** HTTP/1 and HTTP/2 use different addresses/ports;
  HTTP/2 may initially be cleartext for local/testing use, with TLS terminated
  by a proxy in production.
- **TLS front end:** a proxy terminates TLS/ALPN and forwards HTTP/1 to the
  existing Zoda server or HTTP/2 to Zoda's HTTP/2 listener. Do not assume the
  proxy's origin protocol without configuring it explicitly.
- **Native TLS:** the HTTP/1 server now provides this through the pinned
  OpenSSL provider, with certificate configuration, deadlines, cleanup, and
  `http/1.1` ALPN. It does not select or route `h2`.

The first implementation should not claim native HTTPS support unless the
native TLS path is actually implemented and tested.

## Dependency compatibility gate

The inspected upstream `http2.zig` README currently labels the project work in
progress and advertises Zig 0.17.0. Zoda pins Zig 0.17.1. The upstream `main`
HEAD inspected for this proposal is `35a55d0b689d5a479e6d8c274ad25b9630232758`;
this is an inspection reference, not an approved dependency pin.

Before adding the dependency:

1. Select an immutable upstream commit or release and record its package hash.
2. Verify that exact source builds with Zoda's pinned Zig compiler, including
   required platform backends.
3. Review the upstream license, build dependencies, static allocator lifecycle,
   startup/shutdown contract, and the HTTP/2 server's documented platform
   support.
4. Keep the dependency optional/lazy if the build system permits it, so users
   of HTTP/1-only Zoda builds are not forced to adopt it.

If compatibility or maintenance is not acceptable, stop before adding a
dependency and reconsider the protocol implementation separately.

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
- Native TLS and ALPN integration.
- h2c upgrade handling or automatic negotiation on a cleartext socket.
- HTTP/2-specific server push or APIs that change route/application semantics.

## Correctness and concurrency requirements

- HTTP/2 concurrent streams may dispatch concurrently. Verify that Zoda plugin
  instances, application state, and response/request allocators are safe for
  concurrent use, or isolate mutable state per stream. A `const` app pointer
  alone does not make plugin state thread-safe.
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
- If a TLS/ALPN mode is included, test negotiation of both `h2` and `http/1.1`
  and confirm the selected protocol reaches the matching server implementation.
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
6. **Streaming/TLS follow-ups:** add only after their API and ownership
   boundaries are designed and tested.

## Decisions required before implementation

- Is the first supported HTTP/2 mode cleartext behind a TLS-terminating proxy,
  a separate cleartext listener, or native TLS with ALPN?
- Should HTTP/1 and HTTP/2 listeners run in one process, or can deployment
  provide separate processes/front-end routing?
- Is the external `http2.zig` dependency acceptable given its current
  work-in-progress status and Zig-version mismatch, subject to the compatibility
  gate above?
- Is buffered-only HTTP/2 an acceptable first release, with Zoda streamed
  responses explicitly deferred?
