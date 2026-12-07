# ADR-0005: Initial HTTP/2 deployment topology

**Status:** Accepted and implemented; production contract on `x86_64-linux-gnu`
**Date:** 2026-12-02
**Last updated:** 2026-12-07
**Relates to:** [HTTP/2 support contract](http2_support.md), issue #119, parent
issue #109

## Decision

The initial production topology is dedicated Zoda TLS listeners per protocol.
The HTTP/1 listener negotiates `http/1.1`; `http2_transport.serveTls` negotiates
`h2` only. Both may be fronted by a proxy, but the proxy must explicitly
configure its origin protocol. There is no shared Zoda TLS listener and no
mixed-protocol ALPN dispatcher.

The proxy-to-origin h2c connection is only trusted when it is confined to a
private network or protected tunnel. h2c is suitable for local testing and this
deliberately trusted hop only; it is not browser HTTP/2 support. Forwarded
protocol headers are not trusted by default and cannot select the origin
protocol.

## Public server contract

`http2_transport.serveTls(App, allocator, io, listener, app, certificate_file,
private_key_file, config)` serves a caller-owned `std.Io.net.Server`. The
caller binds the listener; the function accepts until the listener stops or the
operation is canceled. The certificate chain and matching key are loaded and
validated before accept. TLS 1.2 is the minimum; ALPN selects only `h2`, and a
missing or unsupported ALPN is closed without HTTP/1.1 fallback. Certificate
rotation requires a listener restart.

`ServerConfig` defaults: 128 admitted connections, 64 streams per connection,
1 MiB request body per stream, 4 MiB aggregate request body per connection,
4 MiB aggregate response body per connection, 64 MiB process-wide request-body,
response-body, and header budgets, 10 s TLS handshake, 10 s initial preface,
60 s frame read, 10 s response write, 30 s idle, and 10 s shutdown grace.
`ProcessLimits` default to 128 active connections and 4096 active streams. A
shared `ProcessBudget` may be passed to multiple listeners; its limits replace
`config.process_limits`.

Connection admission exhaustion closes the accepted socket without an HTTP
response. A refused stream is reset with `REFUSED_STREAM` while the connection
continues. Header/body overflows yield `431`/`413` on the stream only. An
over-budget response becomes a clean `503`. Malformed protocol input emits
`GOAWAY` and closes only that connection. Counters return to baseline on every
exit path.

On cancellation the runtime sends `GOAWAY` naming the last processed stream,
lets accepted streams finish, waits up to the grace interval, then force-closes
the remainder and joins the workers. Dispatch is synchronous; there is no hard
handler preemption. The allocator, app response allocator, and any shared
app/plugin state must be thread-safe because separate connections dispatch
concurrently.

## Request and response conversion

- `:method`, `:path`, and `:authority` are consumed; other pseudo-headers are
  not exposed. `:authority` becomes a `Host` field only when no `Host` field is
  present. `:path` is validated by Zoda's strict origin-form parser.
- Methods `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, `HEAD`, `OPTIONS`, `TRACE`,
  `CONNECT`, and `QUERY` map to `router.Method`; anything else returns `501`.
  `CONNECT` is parsed as a method only; extended CONNECT is not implemented.
- Repeated request headers are preserved. Request bodies are buffered; there is
  no request-body streaming or trailer exposure. At most one `App.dispatch`
  runs per accepted stream.
- Invalid/non-origin-form targets return `400`; over-long targets `414`;
  oversized headers `431`; oversized bodies `413`; unsupported methods `501`.
- Responses are buffered. Repeated regular headers (notably `Set-Cookie`) are
  preserved. Hop-by-hop and Connection-nominated fields are filtered. `204`,
  `205`, `304`, and HEAD bodies are suppressed. Statuses outside `200`-`599`
  become `500`. `Response.BodyStream` returns `501`. Bodies are emitted under
  nghttp2 flow control and bounded per connection and process.

## Support status and constraints

The h2-only TLS listener is the supported production listener on
`x86_64-linux-gnu`, gated on the adapter tests (Debug) and the real-client TLS
integration suite (Debug and ReleaseSafe). The one-connection probe
remains only a local smoke-test tool. There is no HTTP/1 fallback, server push,
h2c upgrade, shared-port ALPN routing, in-process certificate rotation, or hard
handler cancellation. HTTP/2 is not part of the default build or stable API.

The separately supported HTTP/1 TLS server remains unchanged and negotiates
`http/1.1` only. Deployments may put a proxy in front of the separate listeners;
Zoda does not share a TLS port between HTTP/1 and HTTP/2. The proxy must pin the
origin protocol; Zoda does not trust `X-Forwarded-Proto`, `Forwarded`, or
similar headers.

## Consequences

- HTTP/2 remains opt-in and buffered-response-only; see the support contract for
  limits, request/response conversion, and unsupported behavior.
- Proxy configuration must pin the origin protocol rather than rely on
  forwarded headers or implicit negotiation.
- Native shared-port ALPN dispatch is deferred; adding it requires a TLS
  handshake that negotiates both protocols exactly once and dispatches the
  established TLS connection to the matching server implementation.

## Verification

`zig build test-http2 -Dhttp2=true --summary all` runs 25 adapter and real-TLS
runtime tests. `tests/http2_real_client.py` drives the production TLS listener
and the h2c probe with curl, h2load, and OpenSSL. CI runs the adapter tests in
Debug and the real-client suite in both Debug and ReleaseSafe; see
`.github/workflows/ci.yml` and
[http2_support.md §8](http2_support.md#8-verification-evidence). Record the CI
run URL for the merge commit on issue #119 before closing the support contract.
