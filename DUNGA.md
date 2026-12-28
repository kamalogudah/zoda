# Dunga Transport Guide (Opt-in HTTP/2 & Experimental HTTP/3)

Zoda's default listener (`zoda.server.serve`) remains a zero-dependency HTTP/1.x
server. Per [ADR-0004](adr_0004_dunga_default_engine.md), Dunga HTTP/2 is
published as a **supported opt-in transport** (`zoda_dunga.serve` over TLS/ALPN
with explicit HTTP/1.1 fallback, plus loopback-only `h2c` for local testing),
and HTTP/3 over QUIC/UDP (`zoda_dunga.serveHttp3`) is **experimental opt-in**
under an independent readiness gate.

## Supported revision matrix

| Component | Supported revision | Source of truth |
| --- | --- | --- |
| **Zig** | `0.17.1` (exact pin) | [`build.zig.zon`](build.zig.zon), [`PLATFORM.md`](PLATFORM.md) |
| **Zoda** | `main` (`v0.17.1` line) | Primary target `x86_64-linux-gnu` |
| **Dunga** | `b34fcd0571e3f81d1af006dc9484a737fdb2d36b` | [`dunga-pin.json`](dunga-pin.json) |
| **TLS / QUIC (`ztls`)** | `v0.3.0` (`4acfdd9f4669d81bce21a6928ce47049fbab15d0`, AWS-LC `libssl`) | Lazy dependency in [`build.zig.zon`](build.zig.zon) |
| **Protobuf (`zig-protobuf`)** | `7.0.0` (`9ffb6acc7685d202435a8737930b57dcf0954687`) | Lazy dependency in [`build.zig.zon`](build.zig.zon) (exported via `dunga.rpc.grpc`) |

When `-Ddunga-path` is passed, `build.zig` wires Dunga's pinned `ztls` (`v0.3.0`,
AWS-LC `libssl`) and `protobuf` (`zig-protobuf` `7.0.0`) dependencies via lazy
`build.zig.zon` entries. The ordinary
Zoda build (`zig build`, `zig build test`) and default HTTP/1.x listener
(`zoda.server.serve`) are unchanged and require no Dunga credentials, TLS
toolchain, or network fetch.

## Quick start and verification commands

From the Zoda root, with a sibling checkout of Dunga at the pinned revision
(read access to both repositories required):

```sh
DUNGA_REV="$(jq -r .revision dunga-pin.json)"
git clone https://github.com/kamalogudah/dunga.git ../dunga
git -C ../dunga switch --detach "$DUNGA_REV"

zig build test                                                                   # default HTTP/1.x suite (no Dunga)
zig build test-dunga -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all # H2 + parity + H3/QUIC tests
zig build test-dunga-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-tls-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-h2spec -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-canary -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-h3-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

For local joint development against a modified Dunga checkout, omit
`-Ddunga-verify-pin=true` and pass `-Ddunga-path=../dunga` directly.

## Migrating from `zoda.server.serve` (HTTP/1.x) to `zoda_dunga.serve` (TLS + HTTP/2)

Application routes, middleware, plugins, `App`, `Request`, `Response`, and
`zoda.server.Config` stay unchanged. Only the build wiring and listener call
change:

1. **Build with `-Ddunga-path=<path>`** and import `zoda_dunga` alongside `zoda`
   in your executable's `build.zig` (see `dunga_tls_exe` in [`build.zig`](build.zig)).
2. **Replace `zoda.server.serve` with `zoda_dunga.serve`** and provide TLS
   certificates and explicit protocol flags:

```zig
// Before: default cleartext HTTP/1.x
try zoda.server.serve(App, allocator, io, &listener, &app, config);

// After: opt-in TLS 1.3 with ALPN h2 + explicit HTTP/1.1 fallback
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

3. **Observe connection and stream counters separately:** `server.Stats` reports
   TCP connections (`active`, `peak`, `admitted`, `rejected`) separately from
   multiplexed HTTP/2 streams (`streams_active`, `streams_peak`,
   `streams_total`). Pass optional `tls_stats: *zoda_dunga.TlsStats` and
   `driver_options.h2_stats: *zoda_dunga.H2Stats` for ALPN, handshake, timeout,
   reset, and backpressure counters (see [`examples/dunga_tls.zig`](examples/dunga_tls.zig)).
4. **Review intentional protocol differences** in
   [`SUPPORTED_API.md`](SUPPORTED_API.md#opt-in-http2-dunga-parity-and-intentional-protocol-differences)
   (lowercase header names, omitted HTTP/1.1 framing headers, stream-scoped
   `body_read_timeout` and error isolation, and rejection of `1xx` final
   statuses and `CONNECT`).

## Opt-in TLS, ALPN, and fallback policy (`zoda_dunga.serve`)

The opt-in TLS TCP entry point lives in
[`src/dunga_tls_server.zig`](src/dunga_tls_server.zig) and is exported as
`zoda_dunga.serve`.

- **TLS backend**: Uses Dunga's supported `ztls` (`v0.3.0` / AWS-LC `libssl`)
  backend with TLS 1.3 by default (TLS 1.2 with ECDHE+AEAD suites opt-in via
  `.min_version = .tls_1_2`; TLS 1.0/1.1 rejected at startup) and enforces
  `handshake_timeout` (defaulting to `server.header_timeout`).
- **Fallback policy & ALPN protocol matrix**:
  - Negotiated `h2` (when `protocols.http2 == true`) routes to Dunga's
    multiplexed HTTP/2 driver (`dunga_h2_driver.serveH2Stream`) over the
    established TLS stream.
  - Negotiated `http/1.1` (when `protocols.http1_fallback == true`) routes to
    Zoda's existing HTTP/1.x transport (`zoda.transport.serveConnection`) over
    the established TLS stream.
  - **Fail-closed absent ALPN**: Absent ALPN is rejected by default
    (`allow_absent_alpn_http1 == false`), closing the connection with zero
    requests dispatched.
  - **Fail-closed unsupported ALPN**: Unsupported ALPN offers are rejected
    during the TLS handshake with `no_application_protocol` and zero requests
    dispatched.
  - **No protocol downgrade or replay**: Malformed HTTP/2 traffic is rejected by
    Dunga and never reinterpreted or retried as HTTP/1.1. Dispatched or
    partially written requests are never replayed.
  - **Startup validation**: Unsupported protocol, TLS version, or certificate
    combinations are rejected at startup.

Run the TLS/ALPN example ([`examples/dunga_tls.zig`](examples/dunga_tls.zig)) or
its independent `curl`/`nghttp` smoke test:

```sh
zig build run-dunga-tls -Ddunga-path=../dunga
zig build test-dunga-tls-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

## Operational rollback procedure

Follow these steps to roll back from a Dunga HTTP/2 listener to the default
HTTP/1.x deployment (verified end-to-end by `zig build test-dunga-canary` /
[`scripts/canary_rollback_dunga.sh`](scripts/canary_rollback_dunga.sh)):

1. **Stop routing new connections to the Dunga listener:** Shift upstream
   load-balancer or reverse-proxy traffic back to the HTTP/1.x backend pool.
2. **Drain active HTTP/2 streams gracefully:** Send `SIGTERM` to the Dunga
   process. `zoda_dunga.serve` sends `GOAWAY(NO_ERROR)` and drains active
   streams up to `server.shutdown_grace_period`. Confirm the shutdown summary
   reports `active=0`, `streams_active=0`, and `handlers_active=0` (and zero
   sensitive headers or bodies in logs).
3. **Restore the HTTP/1.x deployment:** Start or re-enable the previous
   `zoda.server.serve` service binary.
4. **Revert a regressed Dunga pin (if applicable):** Restore the previous
   working 40-character SHA in [`dunga-pin.json`](dunga-pin.json) (recorded in
   every pin-change PR description) and re-run both suites:
   ```sh
   zig build test
   zig build test-dunga -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
   ```
5. **Verify before resuming full traffic:** Confirm a known health route returns
   `HTTP/1.1 200 OK`, error rates are at baseline, and active connection counts
   are healthy.
6. **HTTP/3 (independent):** If experimental HTTP/3 (`zoda_dunga.serveHttp3`)
   was enabled separately, stop the UDP listener and remove any external
   `Alt-Svc` header advertisement independently of the TCP rollback.

## Loopback prior-knowledge (h2c) example and driver

The live TCP HTTP/2 driver lives in
[`src/dunga_h2_driver.zig`](src/dunga_h2_driver.zig) (exported as
`zoda_dunga.driver`), keeping [`src/dunga_http.zig`](src/dunga_http.zig) focused
on request/response bridging and keeping cleartext HTTP/2 testing strictly
separate from Zoda's default HTTP/1.x listener (`src/server.zig`).

- **Loopback-only prior-knowledge (`h2c`)**: `driver.serve` rejects non-loopback
  listeners (`error.LoopbackRequired`) and excludes HTTP/1.1 `Upgrade`
  (connections must begin with the RFC 9113 HTTP/2 client connection preface).
- **Exclusive engine ownership & backpressure**: Each connection owns one
  `dunga.http2.Engine`, retains every unconsumed input suffix across partial
  reads/writes, tracks connection and stream flow-control credit separately,
  and supports resumable output and interleaved multiplexed streams.
- **Runtime policies from `zoda.server.Config`**: Enforces `max_connections`
  admission, `server.Stats` (including separate `streams_*` and handler budget
  counters), `header_timeout`, stream-scoped `body_read_timeout`,
  `keep_alive_idle_timeout`, `write_timeout`, `max_requests_per_connection`,
  `body_limit_rules`, `BodySink`, `on_body_too_large`, `Response.streamBody`,
  and graceful `GOAWAY` + drain within `shutdown_grace_period`.

Run the loopback example ([`examples/dunga_h2.zig`](examples/dunga_h2.zig)) on
`127.0.0.1:8080`:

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

Or run the automated smoke and conformance suites:

```sh
zig build test-dunga-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
zig build test-dunga-h2spec -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

To run the matched TLS 1.3 HTTP/1.1 vs HTTP/2 load comparison (`h2load`):

```sh
zig build test-dunga-canary -Doptimize=ReleaseFast -Ddunga-path=../dunga -Ddunga-verify-pin=true
BIN="$(find .zig-cache/o -name dunga-tls -type f -printf '%T@ %p\n' | sort -n | tail -n 1 | cut -d' ' -f2-)"
bash scripts/bench_dunga_h2.sh "$BIN" ../dunga/src/tls/testdata/server.pem ../dunga/src/tls/testdata/server-key.pem
```

## Experimental HTTP/3 and QUIC over UDP (`zoda_dunga.serveHttp3`)

HTTP/3 readiness is evaluated and published **separately from HTTP/2** (see
[ADR-0004](adr_0004_dunga_default_engine.md) §2).

### Roadmap review and QUIC backend selection

Per Dunga's roadmap at pinned revision `b34fcd0` (`roadmap.md` §§6–8), Dunga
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

Run the HTTP/3 example ([`examples/dunga_h3.zig`](examples/dunga_h3.zig)) and
independent `curl --http3-only` smoke test:

```sh
zig build run-dunga-h3 -Ddunga-path=../dunga
zig build test-dunga-h3-smoke -Ddunga-path=../dunga -Ddunga-verify-pin=true --summary all
```

## Dependency pin and `build.zig.zon` status

[`dunga-pin.json`](dunga-pin.json) is the single machine-readable pin for the
Dunga revision. A lazy Zig package dependency for Dunga in `build.zig.zon`
remains deferred because `kamalogudah/dunga` is currently a private repository
(so unauthenticated `zig fetch` cannot succeed in public builds or fork PRs).
Dunga's TLS/QUIC backend (`ztls` v0.3.0 / AWS-LC) is pinned as a lazy dependency
with a verified hash in [`build.zig.zon`](build.zig.zon) and is fetched only
when `-Ddunga-path` is passed.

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
  Dunga `HEAD`, prints both Zoda and Dunga SHAs, and runs `test-dunga`,
  `test-dunga-smoke`, `test-dunga-tls-smoke`, and (when runner `curl` supports
  HTTP/3) `test-dunga-h3-smoke`.

## Updating the Dunga pin

Every pull request that changes the `revision` in `dunga-pin.json` must include
all three items in the PR description (enforced by CI on `pull_request` events):

1. **Previous working revision**: the full 40-character SHA from the base
   branch's `dunga-pin.json` (for rollback).
2. **Upstream diff**: a compare link
   (`https://github.com/kamalogudah/dunga/compare/<old>...<new>`) or explicit
   `Upstream diff` summary.
3. **Updated compatibility results**: fresh `zig build test-dunga` and
   `zig build test` results for the candidate revision.
