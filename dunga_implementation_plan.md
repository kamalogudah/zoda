# Dunga integration plan for Zoda

**Decision proposed** — Keep Zoda’s HTTP/1.x listener as the default. Ship Dunga HTTP/2 behind an explicit opt-in, starting with a loopback example. Evaluate HTTP/3 separately. Changing the default requires a later release decision.

**First deliverable** — A clean checkout can reproduce the existing bridge tests against a known Dunga commit. The next deliverable serves a Zoda route to an independent HTTP/2 client over TCP.

## Baseline and evidence

| Item | Verified baseline |
| --- | --- |
| Zoda | [PR #120](https://github.com/kamalogudah/zoda/pull/120) merged at [c86c121](https://github.com/kamalogudah/zoda/commit/c86c1219dd632f7d0420cc05550bb81da730c532) |
| Dunga | [4b14cc8](https://github.com/kamalogudah/dunga/tree/4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f) using Zig 0.17.1 |
| Local results recorded in #120 | 394 existing tests and 2 bridge tests passed. The normal CI job passed separately. |
| Test boundary | [src/dunga_http.zig](src/dunga_http.zig) drives two Dunga engines in memory, one byte at a time. GET, HEAD and a 404 use successive streams on one connection. Rejection tests cover requests requiring more input, conflicting authority and host, and header limits. |
| Build boundary | [build.zig](build.zig) exposes `zoda_dunga` and `test-dunga` with `-Ddunga-path`, importing `src/root.zig` directly without TLS dependencies. [dunga-pin.json](dunga-pin.json) records the pinned revision, and `-Ddunga-verify-pin=true` enforces `HEAD` equality (omitting it preserves local override for joint development). |

The tests exercise real framing, HPACK, query decoding, header conversion and `App.dispatch`. They do not establish interoperability, simultaneous stream handling, live socket behavior or production capacity. Dunga capabilities count as integrated only when exercised through Zoda. The results above are historical. Record fresh results for every candidate revision.

### Reproduce the baseline

From Zoda’s root, with access to Dunga and a free sibling directory, follow [DUNGA.md](DUNGA.md).

```sh
zig version
git clone https://github.com/kamalogudah/dunga.git ../dunga
git -C ../dunga switch --detach 4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f
git -C ../dunga rev-parse HEAD
zig build test-dunga -Ddunga-path=../dunga --summary all
zig build test --summary all
```

Use a separate checkout if the sibling directory contains work. Keep HTTP/1.x builds usable without Dunga credentials, a TLS toolchain or a network fetch.

## Architecture and ownership

| Owner | Responsibility | Integration point |
| --- | --- | --- |
| Zoda runtime | Accept connections, limit admission, schedule work, enforce deadlines, track statistics and drain on shutdown | [src/server.zig](src/server.zig), `server.serve`, `server.Config` |
| Zoda HTTP/1.x | Preserve the existing parser, buffering, header rules and response writer | [src/transport.zig](src/transport.zig), `transport.serveConnection` |
| Dunga | Manage protocol state, HPACK or QPACK, stream IDs, framing, flow control and protocol errors | [Engine contract](https://github.com/kamalogudah/dunga/blob/4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f/src/engine/types.zig) and [protocol adapters](https://github.com/kamalogudah/dunga/blob/4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f/src/http/adapters.zig) |
| Zoda bridge | Convert validated fields to owned requests, enforce application policy, dispatch once and translate responses | Extend `src/dunga_http.zig`. Keep socket and scheduling code in a separate proposed driver. |
| Application | Keep routes, middleware, plugins and response helpers independent of wire protocol | [src/app.zig](src/app.zig), [src/request.zig](src/request.zig), [src/response.zig](src/response.zig) |

### Proposed developer interface

Start with a separate entry point in the optional module. Reuse the existing listener and configuration shape. The following is design pseudocode. Only the ordinary `zoda.server.serve` call exists today.

```zig
// Existing HTTP/1.x call
try zoda.server.serve(App, allocator, io, &listener, &app, config);

// Proposed opt-in TCP entry point after TLS support lands
try zoda_dunga.serve(App, allocator, io, &listener, &app, .{
    .server = config,
    .tls = tls_config,
    .protocols = .{ .http2 = true, .http1_fallback = true },
});
```

The caller binds the listener. A future HTTP/3 entry point needs a UDP endpoint and QUIC configuration. Reject unsupported combinations at startup. Preserve the existing call and configuration defaults for applications that never import Dunga.

### Connection and stream lifecycle

1. Give one driver exclusive ownership of each engine. Feed input, drain events, flush output and schedule the next monotonic deadline. Retain every unconsumed input suffix. If progress stops, wait for the relevant event.
2. Copy borrowed fields and DATA before the next mutating engine call. Bound concurrent streams, header bytes, buffered bodies, pending responses and total connection memory. Check limits before allocating.
3. Track request state by stream ID. Validate authority and Host, parse the origin form, apply body rules and collect allowlisted trailers separately. Dispatch once when the request is complete and its sink has finished. Return receive credit for processed flow-controlled bytes, including padding.
4. Handlers can run concurrently within a bounded budget. Return owned results to the connection owner. Never pass borrowed engine slices to worker tasks. Ignore late results for cancelled streams and release them exactly once.
5. Store the response, header-sent flag, body offset and pending chunk until completion. Advance only by accepted bytes. On `WouldBlock`, resume after output space or credit returns. Never redispatch a route, duplicate headers or pull another chunk while bytes remain pending.
6. On reset, timeout or disconnect, cancel pending work, abort unfinished sinks, close stream sources and release request and response storage exactly once. Keep storage alive until workers stop using it. On shutdown, stop admission, send GOAWAY where supported and drain until the configured grace period expires.

Today the bridge can fail after sending headers or part of a body. Until resumable output lands, abort the affected stream or close the connection on error. Do not retry application work.

## Delivery sequence

Each unchecked milestone is proposed work. Use a separate PR per independently testable change. Link the implementation PR and test evidence before checking a box.

### 1. Experimental bridge · complete

- [x] Merge #120, keep the default build unchanged and document the in-memory test command.

### 2. Reproducible dependency and CI · P0 · complete (#122, `f87faeb`, `38a8edc`)

- [x] Record the full Dunga SHA in a single machine-readable pin. Keep the local path override for joint development. Evaluate a lazy Zig package dependency with a verified package hash when access and package contents permit it. Confirm TLS dependencies and exported modules before replacing the source import.
- [x] Add a dedicated job to [.github/workflows/ci.yml](.github/workflows/ci.yml) using Zig 0.17.1. Check out the pin, verify HEAD, print both revisions and run `test-dunga`. Use read-only access for private dependencies. Never run untrusted PR code with privileged checkout credentials. Report unavailable coverage explicitly.
- [x] Require a pin change PR to include the upstream diff, updated compatibility results and the previous working revision.

**Exit gate** — A clean default build succeeds without Dunga. The integration job passes on the pin and fails on a deliberate revision mismatch. The job result is visible separately from normal CI.

### 3. Live HTTP/2 over TCP · P0, depends on 2 · complete (#123, `61a3f84`)

- [x] Add a loopback-only prior-knowledge example using the Zoda app, the Dunga engine and a proposed `run-dunga-h2` build step. Bind to `127.0.0.1:8080`. Keep cleartext testing separate from normal listeners. Exclude HTTP/1.1 Upgrade.
- [x] Exercise partial socket reads and writes, SETTINGS exchange, EOF, idle connections and graceful shutdown. Apply admission, header and write deadlines from `server.Config`. Limit this stage to small buffered responses and requests ending in HEADERS.
- [x] Automate an independent client smoke test. Confirm HTTP/2 support with `curl -V`. The following commands target the proposed example once implemented.

```sh
curl --http2-prior-knowledge -i 'http://127.0.0.1:8080/hello?name=Zone%2001'
curl --http2-prior-knowledge -I 'http://127.0.0.1:8080/hello?name=Zone%2001'
nghttp -nv http://127.0.0.1:8080/missing
```

**Exit gate** — The client sees HTTP/2, GET returns 200 and `Zone 01`, HEAD ends without DATA and the missing route returns 404. Abrupt disconnect and shutdown leave no active handlers, connections or allocator leaks.

### 4. Bodies, multiplexing and backpressure · P0, depends on 3 · complete (#124, `1226fbd`)

- [x] Implement per-stream state, POST/PUT/PATCH bodies, length checks, end-of-stream handling, trailers, reset and cancellation. Reuse `transport.bodyLimitFor`, `BodyStreamHook`, `BodySink` and the oversized-body hook. Enforce both route and aggregate memory limits.
- [x] Implement bounded scheduling and resumable output. Track connection and stream credit separately. Ensure one stalled stream cannot starve another with available credit. Preserve response ownership until the last byte is accepted.
- [x] Test two overlapping streams with interleaved DATA, a tiny window, blocked writes, mid-body reset and a slow reader. Include a non-idempotent handler with a dispatch counter.

**Exit gate** — Exact-limit bodies succeed and oversized bodies follow Zoda’s configured policy. A blocked or cancelled stream leaves its sibling usable. Verify byte-for-byte output, one dispatch per accepted request, zero dispatches for rejected incomplete bodies and no leaks on every terminal path.

### 5. TLS, ALPN and explicit HTTP/1.1 fallback · P0, depends on 4 · complete (#125, `7ff6f36`)

- [x] Integrate Dunga’s supported TLS backend through its build module. Verify certificate loading, handshake deadlines, ALPN selection and cleanup. Use local test certificates with a trusted test CA.
- [x] Route negotiated `h2` to Dunga and explicitly enabled `http/1.1` to Zoda over the established TLS stream. Keep absent ALPN fail-closed by default. Never reinterpret malformed HTTP/2 traffic or retry dispatched requests as HTTP/1.1.
- [x] Test both protocols on the same TLS listener, unsupported ALPN, absent ALPN, invalid certificates and stalled handshakes. Confirm the negotiated protocol independently.

**Exit gate** — The protocol matrix selects only configured handlers. Failed negotiations dispatch zero requests. Existing HTTP/1.x applications pass unchanged.

### 6. Framework parity · P1, depends on 4 and 5 · complete (#126, `1a81876`)

- [x] Run the same application fixtures through HTTP/1.1 and HTTP/2. Compare decoded paths, duplicate queries, host authorization, default headers, middleware order, sessions, repeated Set-Cookie, authentication, redirects, errors and 404 handling.
- [x] Verify multipart uploads, streaming sinks, streamed responses, HEAD, 204, 205 and 304. Preserve semantic header values and omit protocol-specific framing fields. Test cleanup after middleware short circuits and response replacement.
- [x] Map header, body, idle, write and shutdown deadlines to connection or stream scope. Preserve handler budget reporting and distinguish connection counts from stream counts.

**Exit gate** — Every supported fixture agrees on status, applicable headers, body and side effects. Document intentional protocol differences in [SUPPORTED_API.md](SUPPORTED_API.md). No transport may silently bypass configured host or body policies.

### 7. Interoperability, load and rollout · P1, depends on 6 · complete (#127, `42276df`)

- [x] Run curl, nghttp and applicable h2spec cases against an isolated test listener. Record tool versions and explain any legacy cases against RFC 9113. Keep protocol-engine failures in Dunga and application mapping failures in Zoda.
- [x] Run the existing example, hardening, load and devloop jobs. Follow [Agent.md](Agent.md) and [performance_improvement.md](performance_improvement.md) for the standard benchmark. Add an HTTP/2-capable load client such as h2load. Match hardware, payload, TLS mode and total concurrency across comparisons.
- [x] Record throughput, p50/p95/p99 latency, CPU, peak memory, errors, resets, active streams and shutdown time. Repeat runs and report variation. Agree on workload budgets before collecting release results.
- [x] Canary on an explicitly enabled listener. Track negotiated protocols, timeouts, queue pressure and fallback counts. Avoid logging sensitive headers and bodies.

**Exit gate** — No unexplained conformance failures, lost or duplicated requests, unbounded growth or cleanup leaks. Meet the agreed budgets during sustained load and demonstrate a rollback. Publish the run commands and measurements. (Note: multiplexed `h2load -c4 -m8` load findings are recorded in [ADR-0004](adr_0004_dunga_default_engine.md) §3.1 and factored into retaining opt-in status.)

### 8. HTTP/3 and QUIC · P2, depends on stable HTTP/2 parity · complete (#128, `b892207`, independent gate)

- [x] Review Dunga’s [current roadmap](https://github.com/kamalogudah/dunga/blob/main/roadmap.md) before selecting a QUIC backend. Verify datagram I/O, TLS 1.3, ALPN `h3`, timers, loss recovery, congestion control, QPACK and stream cancellation with independent peers.
- [x] Reuse Zoda’s owned request, dispatch and response policies. Add a separate opt-in UDP driver. Keep early data and Alt-Svc advertisement disabled initially.
- [x] Repeat the parity matrix with an HTTP/3 client. Include packet loss, reordering, blocked QPACK streams, cancellation and UDP unavailability.

**Exit gate** — Independent clients complete concurrent requests within configured budgets. TCP service remains available when UDP is unavailable. Never automatically replay a request with uncertain side effects. Publish HTTP/3 readiness separately.

### 9. Default-engine decision · release review · complete (#129, [ADR-0004](adr_0004_dunga_default_engine.md))

- [x] Review HTTP/2 gates 2–7, compatibility evidence, deployment requirements and operator feedback in an ADR ([ADR-0004](adr_0004_dunga_default_engine.md)). Decision: retain `zoda.server.serve` (HTTP/1.x) as default and publish Dunga HTTP/2 as a supported opt-in transport; HTTP/3 remains experimental opt-in on an independent gate.
- [x] Update README, public API support, migration instructions, changelog and examples. Identify supported Zig and Dunga revisions and document the fallback policy.

**Rollback** — Stop routing new connections to the experimental listener, drain active streams within the grace period and restore the previous HTTP/1.x deployment. If the dependency regressed, restore the last tested pin and rerun both suites. Verify a known route, error rates and active connection counts before resuming traffic. Disable HTTP/3 advertisement separately if enabled.

## Evidence to attach to each implementation PR

| Record | Required detail |
| --- | --- |
| Revisions | Zoda SHA, Dunga SHA, Zig version, platform and TLS backend when used |
| Coverage | Exact commands, CI links, independent client versions and observed results |
| Resource behavior | Limits used, peak memory, cancellation and cleanup outcomes |
| Decision | Gates passed, skipped cases with reasons, remaining blockers and rollback steps |

## Protocol references

- [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110.html) and [RFC 9112](https://www.rfc-editor.org/rfc/rfc9112.html) for shared semantics and HTTP/1.1 framing.
- [RFC 9113](https://www.rfc-editor.org/rfc/rfc9113.html) and [RFC 7541](https://www.rfc-editor.org/rfc/rfc7541.html) for HTTP/2 and HPACK.
- [RFC 7301](https://www.rfc-editor.org/rfc/rfc7301.html) and [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446.html) for ALPN and TLS 1.3.
- [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000.html), [RFC 9001](https://www.rfc-editor.org/rfc/rfc9001.html) and [RFC 9002](https://www.rfc-editor.org/rfc/rfc9002.html) for QUIC transport, TLS and recovery.
- [RFC 9114](https://www.rfc-editor.org/rfc/rfc9114.html) and [RFC 9204](https://www.rfc-editor.org/rfc/rfc9204.html) for HTTP/3 and QPACK.
