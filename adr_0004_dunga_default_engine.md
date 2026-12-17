# ADR-0004: Default-Engine Decision for Dunga HTTP/2

**Status:** Accepted  
**Author:** Paul Oguda  
**Date:** 2026-12-17  
**Relates to:** [Dunga integration plan](dunga_implementation_plan.md) (Milestone 9), [ADR-0001](zoda_plan.md) §4.2.6, [ADR-0002](adr_0002_unsupported_capabilities.md) §5.2–§5.3, issues #122–#129

## 1. Context

Zoda's default listener (`zoda.server.serve`) serves cleartext HTTP/1.0 and HTTP/1.1 using only the Zig standard library, with zero external dependencies. Across Milestones 1–7 (#120, #122–#127), Zoda integrated [Dunga](https://github.com/kamalogudah/dunga) behind an optional build flag (`-Ddunga-path=<path>`) exposing the `zoda_dunga` module:

- Live TCP loopback prior-knowledge HTTP/2 (`zoda_dunga.driver.serve`, `h2c`).
- Full request body streaming/buffering, stream multiplexing, flow control, and backpressure.
- TLS 1.3 / ALPN negotiation and explicit HTTP/1.1 fallback (`zoda_dunga.serve`) over Dunga's `ztls` v0.3.0 (AWS-LC `libssl`) backend.
- Full Zoda framework parity between HTTP/1.1 and HTTP/2, connection/stream deadline mapping, and runtime statistics.
- Interoperability (`h2spec`, `curl`, `nghttp`), matched TLS 1.3 `h2load` benchmarking, and canary observability/rollback verification.

Milestone 8 (#128) separately added an experimental opt-in HTTP/3 over QUIC/UDP driver (`zoda_dunga.serveHttp3`) with its own independent readiness gate.

Milestone 9 (#129) requires a release review of HTTP/2 gates 2–7, compatibility evidence, deployment requirements, and operator feedback to decide whether Dunga HTTP/2 remains opt-in or replaces `zoda.server.serve` as the default listener in a versioned release.

## 2. Decision

1. **Retain `zoda.server.serve` (HTTP/1.x) as Zoda's default listener.** Default builds (`zig build`, `zig build test`) continue to require no Dunga checkout, no git credentials, no C/C++ TLS toolchain, and no network fetch.
2. **Publish Dunga HTTP/2 (`zoda_dunga.serve` and `zoda_dunga.driver.serve`) as a supported opt-in transport** built with `-Ddunga-path=<path>`, backed by the pinned revisions in [`dunga-pin.json`](dunga-pin.json) and [`build.zig.zon`](build.zig.zon).
3. **Keep HTTP/3 over QUIC/UDP (`zoda_dunga.serveHttp3`, #128) as experimental opt-in** under an independent readiness gate, with early data (0-RTT) and `Alt-Svc` advertisement disabled.

## 3. Release Review of HTTP/2 Gates 2–7

All evidence below was verified on `x86_64-linux-gnu` (Ubuntu 24.04, Linux `7.0.0-44-generic`, 8 threads) with Zig `0.17.1`, Zoda `b892207`, pinned Dunga `4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f`, and `ztls` `v0.3.0` (AWS-LC `libssl`, `4acfdd9f4669d81bce21a6928ce47049fbab15d0`).

| Gate | Issue / Commits | Scope & Verification | Status |
| --- | --- | --- | --- |
| **M2** Pin & CI | #122 (`f87faeb`, `38a8edc`) | `dunga-pin.json` records full 40-char SHA; `-Ddunga-verify-pin=true` (`src/verify_dunga_pin.zig`) enforces exact `HEAD`; dedicated `dunga` job in `.github/workflows/ci.yml` uses read-only `DUNGA_READ_TOKEN` (withheld on fork PRs) and enforces pin-change PR metadata. Default `zig build` and `zig build test` succeed without Dunga. | **Passed** |
| **M3** Live h2c | #123 (`61a3f84`) | Loopback-only `zoda_dunga.driver.serve` (`src/dunga_h2_driver.zig`), `examples/dunga_h2.zig`, `zig build test-dunga-smoke` (`curl 8.23.0` + `nghttp 1.71.0`). Verified GET 200, HEAD without DATA, 404, graceful `GOAWAY` + drain, zero active connections/handlers/streams/leaks. | **Passed** |
| **M4** Bodies & Multiplexing | #124 (`1226fbd`) | Per-stream state, POST/PUT/PATCH bodies, `transport.bodyLimitFor`, `BodyStreamHook`/`BodySink`, `on_body_too_large`, allowlisted trailers, bounded scheduling, resumable output with separate connection/stream flow-control credit, interleaved stream isolation, single-dispatch guarantee. | **Passed** |
| **M5** TLS & ALPN | #125 (`7ff6f36`) | `zoda_dunga.serve` (`src/dunga_tls_server.zig`) over lazy `ztls` v0.3.0 (AWS-LC). TLS 1.3 default (TLS 1.2 ECDHE+AEAD opt-in; TLS 1.0/1.1 rejected at startup). Negotiated `h2` → Dunga, explicit `http/1.1` → Zoda HTTP/1.x, absent ALPN fail-closed by default, unsupported ALPN rejected with `no_application_protocol`. Verified via `zig build test-dunga-tls-smoke` (`examples/dunga_tls.zig`). | **Passed** |
| **M6** Parity & Stats | #126 (`1a81876`) | `src/dunga_parity_test.zig` verifies HTTP/1.1 vs HTTP/2 parity across routing, query duplicates, host authorization, default headers, middleware order, sessions, repeated `Set-Cookie`, BearerToken, CSRF, `route_table`, redirects, status/error handlers, 404, multipart, `BodySink`, `Response.streamBody`, HEAD/204/205/304, cleanup. Deadlines mapped to connection/stream scope; `server.Stats` separates TCP connections from `streams_*`. Intentional differences recorded in `SUPPORTED_API.md`. | **Passed** |
| **M7** Interop, Load, Canary | #127 (`42276df`) | **Interop:** `zig build test-dunga-h2spec` (`h2spec v2.6.0 --strict`) passed **147/147** on `dunga-h2` (`h2c`) and **147/147** on `dunga-tls` (TLS `h2`, `--allow-tls12`), 0 skipped, 0 failed, clean shutdown (`active=0 handlers_active=0 streams_active=0`).<br>**Canary & rollback:** `zig build test-dunga-canary` verified `h2`, `http/1.1` fallback, absent-ALPN fail-closed rejection, zero sensitive headers/bodies in logs, clean `GOAWAY` drain, and rollback to `zoda serve` (`HTTP/1.1 200 OK`).<br>**Load (`h2load`):** See §3.1 below — `tls13_h2_c32_m1` passed budgets; multiplexed `tls13_h2_c4_m8` failed the M7 budget (`BUDGET_STATUS=FAILED`). | **Partial** (interop & canary passed; multiplexed load below budget) |

*Note on M8 (#128, `b892207`):* Opt-in HTTP/3 over QUIC/UDP (`zoda_dunga.serveHttp3`, `examples/dunga_h3.zig`) passed in-process parity/loss tests (`src/dunga_h3_test.zig`) and `zig build test-dunga-h3-smoke` (`curl 8.23.0 --http3-only`), and remains evaluated on an independent readiness gate.

### 3.1 Matched TLS 1.3 Load Measurement (`scripts/bench_dunga_h2.sh`)

Run on 2026-12-17 with `dunga-tls` built in `ReleaseFast`, server pinned to CPUs `0,1,4,5`, `h2load nghttp2/1.71.0` pinned to CPUs `2,3,6,7`, 3 alternating rounds of 5 s each against `https://127.0.0.1:18446/` (matching `max_connections=256`, `max_requests_per_connection=1000000`):

| Mode | Throughput (min / med / max req/s) | p50 / p95 / p99 (ms) | Median CPU (s) | Peak RSS (MiB) | Fails | Resets / Proto Errs | Max Shutdown (ms) | Budget |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `tls13_h1_c32_m1` (`--h1 -t4 -c32 -m1`) | 29,740.2 / **33,601.0** / 33,854.6 | 0.875 / 1.469 / 2.797 | 16.68 | 15.86 | 0 | 0 | 0 | Pass |
| `tls13_h2_c32_m1` (`--alpn-list=h2 -t4 -c32 -m1`) | 11,315.6 / **11,427.4** / 11,578.4 | 1.804 / 6.838 / 9.867 | 18.09 | 36.89 | 0 | 0 | 0 | Pass |
| `tls13_h2_c4_m8` (`--alpn-list=h2 -t4 -c4 -m8`) | 3,197.4 / **3,197.8** / 3,198.2 | 1.386 / 3.084 / 4.512 | 2.81 | 16.20 | 166 | 9 | 0 | **Fail** |

Findings from this measurement:

- Single-stream-per-connection HTTP/2 (`tls13_h2_c32_m1`) completed all ~171k requests across 3 rounds with zero errors, zero resets, and zero leaks, meeting the M7 budget (≥5,000 req/s, p99 ≤50 ms, RSS ≤64 MiB, shutdown ≤500 ms), at roughly one-third the throughput and 2.3x the RSS of HTTP/1.1 over the same TLS 1.3 listener.
- Multiplexed HTTP/2 (`tls13_h2_c4_m8`) hit ~3,198 req/s (below the 5,000 req/s budget) and recorded 27–29 client errors and 2–4 `RST_STREAM` frames per 5 s round (`BUDGET_STATUS=FAILED`), while still draining cleanly to `active=0 streams_active=0`. Investigating and eliminating this multiplexed-load bottleneck/reset behavior is required before promoting HTTP/2 to default.

## 4. Rationale for Retaining Opt-In Status

Five factors independently support keeping `zoda.server.serve` (HTTP/1.x) as the default:

1. **Dependency availability and supply-chain boundary:** `kamalogudah/dunga` is currently a private repository integrated via `-Ddunga-path=<path>` rather than a publicly fetchable `build.zig.zon` dependency with a verified package hash. Making Dunga the default would break unauthenticated clean checkouts, downstream `zig fetch` users, and untrusted fork PR CI (where `DUNGA_READ_TOKEN` is intentionally withheld).
2. **Zero-dependency pure-Zig default:** Default Zoda compiles in pure Zig with no C/C++ build step. Enabling Dunga pulls in `ztls` v0.3.0 and compiles AWS-LC (`libcrypto` + `libssl`). Many deployments terminate TLS and HTTP/2 at a reverse proxy (Nginx, Caddy, Envoy, cloud load balancer) and specifically want a small, zero-dependency HTTP/1.1 backend.
3. **Operational TLS prerequisites:** Production HTTP/2 requires TLS certificates, private key management, rotation, and ALPN negotiation (`zoda_dunga.serve`). Replacing the cleartext `zoda.server.serve` default would be a breaking API and deployment contract change.
4. **Measured multiplexed-load gap (§3.1):** Under `h2load -t4 -c4 -m8`, multiplexed HTTP/2 failed the agreed M7 load budget (`3,197.8 req/s`, client errors and `RST_STREAM`s), whereas HTTP/1.1 over the same TLS 1.3 listener sustained `33,601.0 req/s` with zero errors.
5. **Operator soak maturity:** Only automated loopback canary/rollback verification (`scripts/canary_rollback_dunga.sh`) has been executed so far; no sustained staging or production soak with real internet clients has been completed yet.

## 5. Supported Revisions, Fallback Policy, and Rollback

### 5.1 Supported Revision Matrix

| Component | Supported Revision | Notes |
| --- | --- | --- |
| **Zig** | `0.17.1` (exact pin) | Enforced by `build.zig.zon` (`minimum_zig_version`) and CI. |
| **Zoda** | `main` (v0.17.1 line) | Primary platform `x86_64-linux-gnu` (Linux 5.6+ for `zoda.static`). |
| **Dunga** | `4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f` | Recorded in [`dunga-pin.json`](dunga-pin.json); verified by `-Ddunga-verify-pin=true`. |
| **TLS/QUIC backend (`ztls`)** | `v0.3.0` (`4acfdd9f4669d81bce21a6928ce47049fbab15d0`, AWS-LC `libssl`) | Lazy dependency in [`build.zig.zon`](build.zig.zon); fetched only when `-Ddunga-path` is passed. |

### 5.2 Fallback Policy

- **Explicit configuration only:** `zoda_dunga.serve` selects protocols exclusively from TLS ALPN negotiation according to `ServeConfig.protocols`:
  - `h2` (when `http2 = true`) → Dunga HTTP/2 driver (`dunga_h2_driver.serveH2Stream`).
  - `http/1.1` (when `http1_fallback = true`) → Zoda HTTP/1.x transport (`zoda.transport.serveConnection`) over the established TLS stream.
- **Fail-closed on absent or unsupported ALPN:** Absent ALPN is rejected by default (`allow_absent_alpn_http1 = false`) with zero requests dispatched. Unsupported ALPN offers fail during the TLS handshake with `no_application_protocol`.
- **No protocol downgrade or request replay:** Malformed HTTP/2 traffic is rejected by Dunga and never reinterpreted as HTTP/1.1. Dispatched or partially written requests are never retried across transports.
- **No h2c Upgrade:** HTTP/1.1 `Upgrade: h2c` is excluded; cleartext prior-knowledge `h2c` (`zoda_dunga.driver.serve`) is loopback-only (`error.LoopbackRequired`) and strictly separate from production listeners.

### 5.3 Operational Rollback Procedure

The full operator runbook is published in [`DUNGA.md`](DUNGA.md#operational-rollback-procedure):

1. Stop routing new connections to the Dunga TLS/HTTP/2 listener (shift load-balancer or reverse-proxy traffic back to the HTTP/1.x backend).
2. Send `SIGTERM` to the Dunga listener so it sends `GOAWAY(NO_ERROR)` and drains active streams within `shutdown_grace_period`, confirming `active=0`, `streams_active=0`, and `handlers_active=0`.
3. Restore the previous `zoda.server.serve` (HTTP/1.x) deployment.
4. If a Dunga revision upgrade caused the regression, restore the previous working SHA in `dunga-pin.json` (recorded in every pin-change PR description) and re-run both `zig build test` and `zig build test-dunga -Ddunga-path=<path> -Ddunga-verify-pin=true`.
5. Verify a known health route (`HTTP/1.1 200 OK`), error rates, and active connection counts before resuming full traffic.
6. If experimental HTTP/3 (`zoda_dunga.serveHttp3`) was separately enabled, stop the UDP listener and disable any external `Alt-Svc` advertisement independently.

## 6. Reopening Criteria for a Future Default-Engine Decision

A future versioned-release ADR may reconsider changing the default listener only when all of the following are met:

1. **Public package distribution:** `kamalogudah/dunga` is publicly fetchable via a verified `build.zig.zon` package hash so clean checkouts, `zig fetch` consumers, and fork PR CI work without private credentials.
2. **Multiplexed load budget:** `scripts/bench_dunga_h2.sh` passes `BUDGET_STATUS=PASSED` across all profiles (`tls13_h1_c32_m1`, `tls13_h2_c32_m1`, and `tls13_h2_c4_m8`) with zero client errors and zero unexpected resets across repeated rounds.
3. **Production/staging soak:** Sustained canary operation on real client traffic with documented latency, memory, reset, and fallback telemetry.
4. **Versioned API & build-profile plan:** A clear migration path for applications that still require a zero-dependency cleartext HTTP/1.x backend behind a reverse proxy.

## 7. Consequences

- `zoda.server.serve` remains the default, zero-dependency HTTP/1.x listener.
- `README.md`, `SUPPORTED_API.md`, `DUNGA.md`, `CHANGELOG.md`, and `dunga_implementation_plan.md` are updated to document opt-in Dunga HTTP/2, the supported Zig/Dunga revision matrix, migration from HTTP/1.1, the fallback policy, and the operational rollback procedure.
- `examples/dunga_tls.zig`, `examples/dunga_h2.zig`, and `examples/dunga_h3.zig` serve as the compiling, tested reference entry points for TLS/ALPN (`h2` + `http/1.1`), loopback `h2c`, and experimental HTTP/3 respectively.
- ADR-0001 §4.2.6 ("HTTP/1.0 and HTTP/1.1 only in the default build") remains intact for the default build, while opt-in HTTP/2 and native TLS are now available via `zoda_dunga`.
