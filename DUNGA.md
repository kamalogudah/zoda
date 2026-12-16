# Testing Dunga as Zoda’s HTTP/2 layer

Use Zig 0.17.1. The pinned Dunga repository and full commit SHA are recorded in
[`dunga-pin.json`](dunga-pin.json). From the Zoda root, with a fresh sibling
checkout of Dunga, run the following commands. The clone requires read access to
both repositories.

```sh
DUNGA_REV="$(jq -r .revision dunga-pin.json)"
git clone https://github.com/kamalogudah/dunga.git ../dunga
git -C ../dunga switch --detach "$DUNGA_REV"
zig build test-dunga -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-tls-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test
```

For local joint development against an existing or modified Dunga checkout, omit
`-Ddunga-verify-pin=true` and pass `-Ddunga-path=../dunga` directly. That uses
the source at that path without enforcing the pinned `HEAD`. When `-Ddunga-path`
is passed, `build.zig` wires Dunga's pinned `ztls` (`v0.3.0`, AWS-LC `libssl`)
TLS backend via a lazy `build.zig.zon` dependency. The ordinary Zoda build
(`zig build`, `zig build test`) and HTTP/1.x listener (`zoda.server.serve`) are
unchanged and require no Dunga credentials, TLS toolchain, or network fetch.

## Opt-in TLS, ALPN, and explicit HTTP/1.1 fallback (`zoda_dunga.serve`)

The opt-in TLS TCP entry point lives in
[`src/dunga_tls_server.zig`](src/dunga_tls_server.zig) and is exported as
`zoda_dunga.serve`:

```zig
try zoda_dunga.serve(App, allocator, io, &listener, &app, .{
    .server = config,
    .tls = .{
        .certificate = .{ .files = .{
            .cert_path = "server.pem",
            .key_path = "server-key.pem",
        } },
    },
    .protocols = .{ .http2 = true, .http1_fallback = true },
});
```

- **TLS backend**: Uses Dunga's supported `ztls` (`v0.3.0` / AWS-LC `libssl`)
  backend with TLS 1.3 by default (TLS 1.2 with ECDHE+AEAD suites opt-in; TLS
  1.0/1.1 rejected at startup) and enforces `handshake_timeout` (defaulting to
  `server.header_timeout`).
- **Protocol matrix & ALPN routing**:
  - Negotiated `h2` (when `protocols.http2 == true`) routes to Dunga's
    multiplexed HTTP/2 driver (`dunga_h2_driver.serveH2Stream`) over the
    established TLS stream. Malformed HTTP/2 traffic is rejected by Dunga and
    never reinterpreted or retried as HTTP/1.1.
  - Negotiated `http/1.1` (when `protocols.http1_fallback == true`) routes to
    Zoda's existing HTTP/1.x transport (`zoda.transport.serveConnection`) over
    the established TLS stream.
  - Absent ALPN is fail-closed by default (`allow_absent_alpn_http1 == false`),
    closing the connection with zero requests dispatched.
  - Unsupported ALPN is rejected during the TLS handshake with
    `no_application_protocol` and zero requests dispatched.
  - Unsupported protocol/TLS/certificate combinations are rejected at startup.

Run the TLS/ALPN example or its independent `curl`/`nghttp` smoke test:

```sh
zig build run-dunga-tls -Ddunga-path=../dunga
zig build test-dunga-tls-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

## Opt-in HTTP/3 and QUIC over UDP (`zoda_dunga.serveHttp3`)

HTTP/3 readiness is evaluated and published **separately from HTTP/2**.

### Roadmap review and QUIC backend selection

Per Dunga's roadmap at pinned revision `4b14cc8` (`roadmap.md` §§6–8), Dunga
provides both a native Sans-I/O QUIC v1 stack (`src/quic/` + `src/tls/quic.zig`
over AWS-LC `SSL_QUIC_METHOD` via `ztls` v0.3.0) and a Sans-I/O HTTP/3 + QPACK
engine (`src/http3/`, `src/qpack/`). Zoda's opt-in UDP driver uses Dunga's
native QUIC v1 + AWS-LC `SSL_QUIC_METHOD` + `dunga.http3.Engine` directly,
reusing the existing lazy `ztls` dependency without requiring `libngtcp2` or
OpenSSL system libraries.

### UDP entry point and policy boundaries

The separate opt-in UDP driver lives in
[`src/dunga_h3_driver.zig`](src/dunga_h3_driver.zig) and reuses Zoda's owned
request, dispatch, and response policies (`dunga_http.H3Session = SessionFor(dunga.http3.Engine)`):

```zig
var endpoint = try zoda_dunga.UdpEndpoint.bind(.{ .ip4 = .loopback(8443) });
defer endpoint.deinit();

try zoda_dunga.serveHttp3(App, allocator, io, &endpoint, &app, .{
    .server = config,
    .quic = .{
        .certificate = .{ .files = .{
            .cert_path = "server.pem",
            .key_path = "server-key.pem",
        } },
        .enable_early_data = false, // 0-RTT disabled initially
        .advertise_alt_svc = false, // Alt-Svc disabled initially
    },
});
```

- **Strict opt-in & initial exclusions**: Early data (0-RTT) and `Alt-Svc`
  advertisement are explicitly disabled initially (`error.EarlyDataUnsupported`
  and `error.AltSvcUnsupported` at startup if enabled).
- **Strict TLS 1.3 + ALPN `h3`**: Non-`h3` ALPN offers and handshake timeouts
  close the connection with zero requests dispatched.
- **No automatic replay**: Requests with uncertain side effects are never
  automatically replayed across packet loss, reordering, or stream errors.
- **TCP independence**: `zoda.server.serve` (HTTP/1.x) and `zoda_dunga.serve`
  (TLS HTTP/2) remain completely independent and available when UDP is
  unavailable (`UdpEndpoint.bind` returns `error.UdpBindFailed`).
- **Separate readiness**: HTTP/3 over QUIC/UDP is experimental opt-in only and
  has an independent readiness gate from HTTP/2.

Run the HTTP/3 example and independent `curl --http3-only` smoke test:

```sh
zig build run-dunga-h3 -Ddunga-path=../dunga
zig build test-dunga-h3-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

## Live loopback prior-knowledge (h2c) example and driver

The live TCP driver lives in [`src/dunga_h2_driver.zig`](src/dunga_h2_driver.zig)
(exported as `zoda_dunga.driver`), keeping [`src/dunga_http.zig`](src/dunga_http.zig)
focused on request/response bridging and keeping cleartext HTTP/2 testing
strictly separate from Zoda’s default HTTP/1.x listener (`src/server.zig`).

- **Loopback-only prior-knowledge (h2c)**: `driver.serve` rejects non-loopback
  listeners (`error.LoopbackRequired`) and excludes HTTP/1.1 `Upgrade`
  (connections must begin with the RFC 9113 HTTP/2 client connection preface).
- **Exclusive engine ownership & backpressure**: Each connection owns one
  `dunga.http2.Engine`, retains every unconsumed input suffix across partial
  reads/writes, and waits in `poll` only for relevant socket readiness, shutdown
  wakeup, or deadlines.
- **Runtime policies from `zoda.server.Config`**: Enforces `max_connections`
  admission and `server.Stats` (including active/completed handler counters),
  `header_timeout`, `keep_alive_idle_timeout`, `write_timeout`,
  `max_requests_per_connection`, and graceful `GOAWAY` + drain within
  `shutdown_grace_period`.
- **Current scope (Milestone 3)**: Small buffered responses and requests ending
  in `HEADERS` only. On output or dispatch error, the driver aborts the affected
  stream or closes the connection without replaying application work.

Run the loopback example on `127.0.0.1:8080`:

```sh
zig build run-dunga-h2 -Ddunga-path=../dunga
```

Verify with independent HTTP/2 clients (confirming `HTTP2` in `curl -V`):

```sh
curl -V
curl --http2-prior-knowledge -i 'http://127.0.0.1:8080/hello?name=Zone%2001'
curl --http2-prior-knowledge -I 'http://127.0.0.1:8080/hello?name=Zone%2001'
nghttp -nv http://127.0.0.1:8080/missing
```

Or run the automated smoke test (which starts `dunga-h2`, checks `curl -V`, runs
the requests above plus a `HEAD` frame check, sends `SIGTERM`, and asserts zero
active connections, handlers, and allocator leaks):

```sh
zig build test-dunga-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

## Driver contract

With the option enabled, the build exposes the experimental module
`zoda_dunga`. Use its `dunga.http2.Engine` to avoid duplicate module types.
Pass each complete request HEADERS event to
`handle(allocator, &app, &server, headers, limits)` (or `handleWithOptions` for
handler lifecycle hooks) before polling again. The bridge validates fields,
converts authority to Host, parses the target and calls `App.dispatch`. Dunga
owns HPACK and frame encoding. The caller owns connection setup, engine lifetime
and output draining.

Request DATA, trailers, CONNECT, streaming responses, HTTP/3 and TLS remain
outside Milestone 3. On any error, reset the stream or close the connection. A
partial send or WouldBlock may follow application side effects or queued
headers. Never retry dispatch.

## Dependency pin and `build.zig.zon` evaluation

[`dunga-pin.json`](dunga-pin.json) is the single machine-readable pin for the
Dunga revision. A lazy Zig package dependency in `build.zig.zon` was evaluated
and deferred for Milestone 2 for two verified reasons:

1. `kamalogudah/dunga` is currently a private repository, so unauthenticated
   `zig fetch` / `build.zig.zon` URL fetches cannot succeed in public builds or
   without out-of-band git credentials.
2. `dunga/build.zig` unconditionally fetches `ztls` (`.impl = .libssl` / AWS-LC)
   and attaches `ztls` and `aws_lc_c` to its single exported `dunga` module. It
   does not yet export a TLS-free protocol module.

Importing `src/root.zig` directly via `-Ddunga-path` avoids pulling in TLS and
C/C++ build dependencies while Zig’s lazy analysis only compiles the HTTP/2
engine declarations used by `src/dunga_http.zig`. Re-evaluate a lazy
`build.zig.zon` dependency with a verified package hash once repository access
permits it and TLS/module boundaries are confirmed (Milestone 5).

## CI integration

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs a dedicated
`Dunga HTTP/2 integration` (`dunga`) job separate from the normal `check` and
`build` jobs:

- Reads and validates `dunga-pin.json` (repository and 40-character lowercase
  hex SHA).
- Uses a read-only `DUNGA_READ_TOKEN` repository secret (fine-grained PAT
  scoped solely to `kamalogudah/dunga` `contents: read`) with
  `persist-credentials: false`.
- Never exposes `DUNGA_READ_TOKEN` on untrusted fork pull requests. When
  credentials are unavailable (fork PRs or unconfigured secret), the job
  explicitly reports unavailable coverage via a workflow warning and job summary
  instead of claiming a pass.
- When available, checks out the pinned revision, verifies Zig `0.17.1` and
  Dunga `HEAD`, prints both Zoda and Dunga SHAs, and runs
  `zig build test-dunga -Ddunga-path=.dunga-src -Ddunga-verify-pin=true --summary all`.

## Updating the Dunga pin

Every pull request that changes the `revision` in `dunga-pin.json` must include
all three items in the PR description (enforced by CI on `pull_request` events):

1. **Previous working revision**: the full 40-character SHA from the base
   branch’s `dunga-pin.json` (for rollback).
2. **Upstream diff**: a compare link
   (`https://github.com/kamalogudah/dunga/compare/<old>...<new>`) or explicit
   `Upstream diff` summary.
3. **Updated compatibility results**: fresh `zig build test-dunga` and
   `zig build test` results for the candidate revision.
