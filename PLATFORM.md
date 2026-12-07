# Zoda — Platform and Toolchain

**Status:** Adopted  
**Date:** 2026-09-17  
**Relates to:** [ADR-0001: Zoda](zoda_plan.md), Phase A (§4, §6)

This file pins the exact toolchain and documents the supported platform,
installation steps, clean-checkout validation commands, and the allocator and
threading assumptions the project is built on. Phase A of ADR-0001 requires an
exact, reproducible compiler pin; the `minimum_zig_version` field in
`build.zig.zon` expresses a floor, not a pin, so the pin lives here and is
enforced by CI.

## 1. Pinned compiler

The exact compiler version Zoda is developed and tested against:

| | |
|---|---|
| **Zig version** | `0.17.1` |
| **Release date** | 2026-11-02 |
| **Notes** | [ziglang.org release notes](https://ziglang.org/download/0.17.1/) |

This is an exact, reproducible pin. Toolchain upgrades are deliberate
decisions: update this file and the CI workflow, and validate that a clean
checkout still passes before merging an upgrade. The build.zig.zon
`minimum_zig_version = "0.17.1"` remains the compatibility floor and must never
exceed the pinned version.

## 2. Supported platform

**Primary supported target:** `x86_64-linux-gnu`.

The reference development and CI environment is Ubuntu 24.04 LTS
(`x86_64-linux-gnu`, glibc 2.39+). CI runs the pinned compiler on
`ubuntu-latest`; see `.github/workflows/ci.yml`.

Other targets are best-effort only and are not CI-covered: no guarantees are
made for macOS, Windows, other architectures, or musl builds until a later
ADR extends the support matrix.

### Native TLS build

The TLS provider is OpenSSL 3.5.10 LTS, fetched from its immutable release
archive and content-hash pinned in `build.zig.zon`. The normal build compiles
the pinned source into static `libssl.a` and `libcrypto.a`; it does not use
host-installed OpenSSL libraries. Building requires Perl, `make`, and a C
compiler. TLS is supported only on the primary `x86_64-linux-gnu` target. The
TLS integration and handshake tests run in CI on that target.

OpenSSL upstream security advisories are monitored. Update the pinned release
and package hash promptly when a security fix is published, record the reviewed
release in [ADR-0004](adr_0004_tls_provider.md), and require the full TLS-enabled
CI run before merging the update. OpenSSL 3.5 is an LTS branch currently
supported upstream through 2030-04-08.

### HTTP/2 build and runtime

HTTP/2 is an opt-in production listener on `x86_64-linux-gnu`; it is not part
of the default build or stable API. Build and test it with
`zig build test-http2 -Dhttp2=true`. It uses nghttp2 commit
`5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1` (nghttp2 1.68.1, MIT license) with
Zig package hash `N-V-__8AAHFQVgBhLrNKt3oni7RohxjsZw5rjtE1fOyEWx-l`. The
dependency is lazy (`.lazy = true`); the normal HTTP/1 build does not fetch or
link it. The opt-in build compiles the pinned nghttp2 protocol sources and
OpenSSL sources from source and requires the same C build prerequisites: a C
compiler, `make`, and Perl, plus Zig `0.17.1`. No system nghttp2 or OpenSSL
development packages are used.

| Dimension | Supported |
| --- | --- |
| Zig | `0.17.1` exact |
| Target | `x86_64-linux-gnu` |
| TLS | Pinned OpenSSL 3.5.10 LTS, TLS 1.2 minimum, ALPN `h2` only |
| HTTP/2 | nghttp2 1.68.1, lazy opt-in dependency |
| Response bodies | Buffered only; `BodyStream` returns `501` |
| HTTP/1.1 on the same port | Not supported |

The one-connection probe supports cleartext prior-knowledge h2c, plus an
optional one-connection TLS mode, for local adapter checks. It is not a browser
substitute and not a production server.
Production runtime coverage uses `examples/http2_server.zig`, the bounded
multi-connection TLS listener negotiating ALPN `h2`; there is no HTTP/1.1
fallback. Buffered responses only are supported; streamed Zoda responses
receive `501`. Callbacks dispatch synchronously within a connection and separate
connections run concurrently. The allocator, app response allocator, and shared
app/plugin state must be safe across connections.

Defaults: 128 admitted connections, 64 streams per connection, 1 MiB request
body per stream, 4 MiB aggregate request body per connection, 4 MiB aggregate
response body per connection, 64 MiB process-wide request-body/response-body/
header budgets, 10 s TLS handshake, 10 s initial preface, 60 s frame read, 10 s
response write, 30 s idle, and 10 s shutdown grace. Certificate rotation requires
a listener restart. Admission exhaustion closes the socket without an HTTP
response; a refused stream is reset with `REFUSED_STREAM`; header/body overflows
yield `431`/`413`; an over-budget response becomes `503`; malformed protocol
input emits `GOAWAY`.

Resource use is bounded at per-stream, per-connection, and process-wide scopes
(`http2_transport.Limits` and `ProcessLimits`/`ProcessBudget`); share one
`ProcessBudget` across listeners for a single process-wide envelope.
Rapid-reset, CONTINUATION-flood, aggregate-exhaustion, allocation-failure, and
accounting-recovery behavior are covered by the adapter tests. The real-client
suite covers oversized bodies, backpressure, deadlines, admission, and bounded
RSS. The memory envelope, narrowest-scope rejection contract, request/response
conversion, TLS topology, and the nghttp2 advisory review are recorded in
`http2_support.md`. HTTP/1 resource behavior is independent and unchanged.

To reproduce the real-client integration suite with the pinned compiler from
the repository root, install `curl`, `openssl`, and `nghttp2-client` (provides
`h2load`), then run:

```sh
zig build test-http2 -Dhttp2=true --summary all
zig build build-http2-probe build-http2-server -Dhttp2=true --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
zig build build-http2-probe build-http2-server -Dhttp2=true -Doptimize=ReleaseSafe --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
```

The harness uses the production TLS server for ALPN, connection admission,
recovery, multiplexing (`h2load -c 1 -m 16`), and simultaneous TCP clients
(`h2load -c 8 -m 1`). It uses the one-connection h2c probe only for the
adapter-specific cleartext checks. CI records client versions and runs both
optimization modes; the suite gives an actionable prerequisite message when
`h2load` is missing. Production support is gated on these commands passing for
the merge commit, including the real-client suite in both Debug and ReleaseSafe.
Record the CI run URL on issue #119 before closing the support contract.

**Static-file confinement** (`zoda.static`, ADR-0001 §4.2.11) requires Linux
5.6 or later for `openat2(2)` with `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS |
RESOLVE_NO_MAGICLINKS`. CI's `ubuntu-latest` kernels qualify. On every other
target, and on Linux where `openat2` returns `ENOSYS`, `EPERM` (seccomp), or
`EINVAL`/`E2BIG` (unsupported resolve flags), static requests fail closed
with `error.ConfinementUnavailable`; there is no unconfined fallback. The
pinned std's `Io.Dir.OpenOptions.resolve_beneath` is not a substitute: on
Linux it is silently ignored.

## 3. Installing the pinned compiler

Download tarballs are published at
[ziglang.org/download/0.17.1](https://ziglang.org/download/0.17.1/).

**Primary method — official tarball (`x86_64-linux`):**

```sh
curl -fL -o zig.tar.xz \
  https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
echo "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a  zig.tar.xz" | sha256sum -c
tar -xf zig.tar.xz
export PATH="$PWD/zig-x86_64-linux-0.17.1:$PATH"
```

**Alternative methods** (must still report `zig version` → `0.17.1`):

- Snap: `sudo snap install zig --channel=0.17/beta` (classic confinement)
- Homebrew (on Linux): `brew install zig@0.17.1`

Verify before use:

```sh
zig version   # must print exactly: 0.17.1
```

## 4. Clean-checkout validation

From a fresh clone with the pinned compiler on the primary platform, the
following must all pass:

```sh
zig version                 # 0.17.1
zig fmt --check build.zig src
zig build                   # compiles the library, executable, and tests
zig build openssl            # builds the pinned TLS provider
zig build test              # runs library + executable test suites
./zig-out/bin/zoda          # smoke-run the demo executable
```

Guidance:

- Run `zig build` from the repository root; `zig build test` builds and runs
  both the library (`src/root.zig`) and executable (`src/main.zig`) test
  suites.
- `zig fmt --check` is the formatter gate enforced by CI. Use `zig fmt` to
  format before committing.
- `.zig-cache/` and `zig-out/` are local build output and must not be
  committed (see `.gitignore`).

### 4.1 How implementation and acceptance tests join CI

The workflow in `.github/workflows/ci.yml` runs on every push to `main` and
on every pull request, so ordinary Phase 0–5 work joins CI automatically:

- **Formatting.** `zig fmt --check build.zig src` gates `build.zig` and every
  file under `src/`. New implementation files are format-checked with no
  workflow edits.
- **Build.** `zig build` compiles the library (`src/root.zig`) and the `zoda`
  executable (`src/main.zig`) and installs `zig-out/bin/zoda`.
- **Unit and acceptance tests.** `zig build test` compiles and runs every
  `test` block reachable from `src/root.zig` and `src/main.zig`, including
  files those roots `@import`. Add tests as `test` blocks in `src/` and they
  run on the next push with no workflow change.

When a phase introduces a verification command that is not one of the above —
real-socket integration tests (Phase 2), repeatable load tests (Phase 2b), or
another bespoke acceptance harness — add the exact command to
`.github/workflows/ci.yml`, record it in §4, and record the passing run in §7
before marking that phase complete (ADR §6). Keep the pinned version in
`ci.yml`, `build.zig.zon`, and §1 in sync whenever the toolchain moves.

## 5. Allocator assumptions

Allocation behavior is a public contract, not an implementation detail:

- **Request arena.** Each request owns its storage arena. The caller keeps the
  request alive until `dispatch` returns, and returned capture slices never
  outlive the request (ADR §3.4). Allocation failures during request
  construction propagate as errors, never as "no route matched" (§3.1).
- **Response allocator.** The response owns its body and header copies and is
  allocated from an explicitly supplied response allocator. That allocator
  must outlive the response, must support concurrent use when the application
  serves concurrent requests (or be isolated per request), and the caller calls
  `res.deinit()` after sending (§3.4).
- **Request state.** Per-request plugin state is initialized in declaration
  order and cleaned up in reverse order, including on partial-init failure.
  Cleanup is infallible and never writes a response (§3.2).
- **No hidden allocation.** Zoda follows Zig's no-hidden-allocation principle;
  every allocation is explicit and owned by a documented allocator.

## 6. Threading assumptions

- **Connection model.** Serving uses bounded concurrent connection
  tasks/workers, capped at 128. Each connection processes requests
  sequentially with independent request storage; the accept loop must not
  block on any client finishing a request (ADR Phase 2).
- **Immutable plugins.** Plugin instances are immutable during dispatch; the
  app owns them and their configuration for its lifetime. Any external shared
  mutable resource must provide its own synchronization — a `const` pointer
  does not imply thread safety (§3.2).
- **Middleware frames.** A `Next` continuation frame must not escape or run
  concurrently. Copies of `Next` share one `called` flag; a second call returns
  `error.NextAlreadyCalled`. This lifetime is a caller obligation; Zig does not
  enforce it statically (§3.6).
- **Testing.** Tests use `std.testing.allocator`, which detects leaks and
  double-frees, and the fuzz example uses `std.testing.fuzz`/`std.testing.Smith`
  provided by the pinned compiler.

- **Handler execution.** `app.dispatch` runs synchronously on its connection
  task and is not bounded by any framework deadline; socket timeouts do not
  cancel it. Applications must bound their own handler time (see README
  "Handler execution budgets"). Handler duration is observable through
  `server.Stats`.

## 7. Validation evidence

Recorded for Phase A on the primary platform:

- Compiler: `zig version` → `0.16.0` (installed via snap, revision 16117).
- Host: Ubuntu 24.04.4 LTS, kernel 7.0.0-30-generic, `x86_64`.
- `zig build` → success.
- `zig build test` → all tests pass (library + executable suites, including the
  `std.testing.fuzz` example).
- `zig fmt --check build.zig src` → clean.
- `./zig-out/bin/zoda` → exits 0, prints the demo output.
- CI: the CI workflow commit itself passes both jobs ("Format check" and
  "Build and test") on the pinned compiler — run
  [35214468944](https://github.com/kamalogudah/zoda/actions/runs/35214468944)
  for commit `70e8583`, and run
  [35213342849](https://github.com/kamalogudah/zoda/actions/runs/35213342849)
  for the original Phase A setup at commit `801886b`; also revalidated locally
  on a fresh clone.

Recorded for Phase 1 on the primary platform:

- Compiler: `zig version` → `0.16.0`.
- Host: Ubuntu 24.04.4 LTS, `x86_64-linux-gnu`.
- `zig build` → success.
- `zig build test` → all tests pass (library + executable suites).
- `zig fmt --check build.zig src` → clean.
- `./zig-out/bin/zoda` → exits 0 and prints the registered-JSON route demo:
  `GET /` → 200 text, `GET /users/42` → 200 JSON, and `GET /users`,
  `GET /users/42/extra`, `GET /users/42/`, `POST /users/42` → 404.
- Implementation: `src/plugins/json.zig` (stateless `Json` plugin with empty
  `State` and request hooks), `src/app.zig` (`App(Plugins)` dispatch and
  per-request state), and `src/main.zig` (compiling route demo).
- Validation command summary:
  ```sh
  zig version                 # 0.16.0
  zig fmt --check build.zig src
  zig build
  zig build test
  ./zig-out/bin/zoda
  ```
- CI: passing run recorded on the next push after this change; see
  `.github/workflows/ci.yml` for the exact commands.

Recorded for Phase 1 verification (issue #11) on the primary platform:

- Compiler: `zig version` → `0.16.0`.
- Host: Ubuntu 24.04.4 LTS, `x86_64-linux-gnu`.
- `zig build` → success.
- `zig build test` → success (76/76 tests: 73 library + 3 executable).
- `zig fmt --check build.zig src` → clean.
- `./zig-out/bin/zoda` → exits 0 and prints the six §5.3 route outcomes.
- Added/strengthened tests in `src/app.zig`: full status/content-type/body
  assertions across the whole §5.3 route matrix, a new sequential-request test
  proving distinct per-request state with a configured stateful test plugin,
  and a handler-failure test that writes a partial response before failing so
  response cleanup is verified alongside request-state cleanup. Evidence in
  `zoda_plan.md` §4.0.8.
- Validation command summary:
  ```sh
  zig version                 # 0.16.0
  zig fmt --check build.zig src
  zig build
  zig build test
  ./zig-out/bin/zoda
  ```
- CI: both jobs ("Format check" and "Build and test") pass on the pinned
  compiler at commit `0780726` — run
  [35260529918](https://github.com/kamalogudah/zoda/actions/runs/35260529918);
  see `zoda_plan.md` §4.0.8 for the full evidence.

Recorded locally for the Phase 2 bounded framing adapter (issue #12):

- Compiler: `zig version` → `0.16.0`; target `x86_64-linux-gnu`.
- Concrete pinned APIs: `std.http.Server.init/receiveHead`,
  `std.http.Server.Request.iterateHeaders/respond`, and
  `std.http.Reader.bodyReader` over caller-owned `std.Io.Reader` and
  `std.Io.Writer` instances.
- `src/transport.zig` owns sequential HTTP/1.x framing for a connection and
  dispatches a complete arena-owned request. `src/server.zig` adds socket
  acceptance with `std.Io.net.Server.accept`, bounded `std.Io.Group.concurrent`
  tasks, atomic admission, and absolute POSIX socket budgets. Shutdown grace
  remains a separate unchecked item.
- Zig 0.16.0's body reader supplies Content-Length and decoded chunked reads.
  Zoda rejects content codings and `Expect` rather than emitting output before
  dispatch, and closes on every protocol/limit/dispatch rejection.
- Validation commands and detailed coverage are recorded in `zoda_plan.md`
  §4.2.1. Hosted CI passed with this prerequisite commit in
  [run 36151521763](https://github.com/kamalogudah/zoda/actions/runs/36151521763).

Recorded locally for Phase 2b adversarial HTTP/1.1 tests (issue #16):

- Compiler: `zig version` → `0.16.0`; target `x86_64-linux-gnu`.
- `src/hardening.zig` exercises `zoda.server` over real loopback sockets. It
  covers concurrent keep-alive, pipelining, malformed or ambiguous framing,
  oversized bodies, slow trickles, a slow reader, disconnects, admission above
  the 128 cap, and shutdown during active requests. Each scenario checks that
  connections and allocations return to baseline.
- The suite found pinned-std behavior that Zoda now works around:
  `std.http.ChunkParser` is lenient, so Zoda decodes chunked bodies itself.
  `Io.Threaded.netWrite` panics on `EAGAIN` from `SO_SNDTIMEO`, so POSIX
  writes use `sendmsg`. `posix.setsockopt` panics on `EBADF`, so forced
  shutdown uses `shutdown(2)` instead of `close(2)`. `Head.parse` accepts
  colonless fields, `parseInt` accepts a signed Content-Length, and
  `respond` emits `100 Continue`; the transport rejects the first two and
  suppresses the third on rejection. Details are in `zoda_plan.md` §4.2.3.
- Validation commands:
  ```sh
  zig version                 # 0.16.0
  zig fmt --check build.zig src
  zig build
  zig build test              # 89/89
  zig build test-hardening -Doptimize=ReleaseSafe
  ./zig-out/bin/zoda
  ```
- CI: hosted run passed with this prerequisite commit in
  [run 36151521763](https://github.com/kamalogudah/zoda/actions/runs/36151521763).

Recorded locally for Phase 2b load and overload measurements (issue #17):

- Zig `0.16.0`, native `x86_64-linux-gnu`, `ReleaseSafe`; Intel Core i5-8365U
  (4 cores / 8 threads), 15 GiB RAM, Ubuntu 24.04.1 / Linux 7.0.0-31-generic.
- `zig build test-load -Doptimize=ReleaseSafe --summary all` runs 64 persistent
  loopback keep-alive clients for at least 60 seconds and then holds 128
  connections while probing 32 above-cap clients. It checks responses,
  client errors, admission counters, and allocation/connection recovery.
- Local run: 384,921 successful requests in 60.011 s (6,414/s), zero client
  errors, p50 latency ≤16.383 ms, p95/p99 ≤32.767 ms, peak 64 connections,
  zero rejections. Overload rejected 32/32, peaked at exactly 128, and
  returned to zero active connections and counted allocations. The latency
  percentiles are histogram bucket upper bounds. Full methods and numbers are
  in `zoda_plan.md` §4.2.4. Hosted CI passed on Zig 0.16.0 in
  [run 36153064159](https://github.com/kamalogudah/zoda/actions/runs/36153064159).

Recorded locally for the Phase 2d development loop (issue #20):

- Zig `0.16.0`, native `x86_64-linux-gnu`, Debug; Intel Core i5-8365U
  (4 cores / 8 threads), 15 GiB RAM, Ubuntu 24.04.4 / Linux 7.0.0-38-generic.
- `zig build watch [-- serve <port>]` runs `src/watch.zig`. It polls `src/`,
  `build.zig`, and `build.zig.zon`, runs `zig build`, and restarts
  `zig-out/bin/zoda serve`. A failed build prints its diagnostics and keeps
  the last working process. A successful build stops the previous process
  (SIGTERM, then SIGKILL after 5 s) and reaps it before starting the new one.
  The watcher is Linux-only because it uses `waitid` to detect exit without
  reaping.
- `zig build test` now also runs the 6 watcher tests: 96/96 passed in 3
  consecutive runs. Measured edit-to-response latency was 1.5–1.8 s, against
  a 2 s target, and a broken build recovered on the next valid edit. Details
  are in `zoda_plan.md` §4.2.6.
- Hosted CI passed on Zig 0.16.0 in
  [run 40121239653](https://github.com/kamalogudah/zoda/actions/runs/40121239653)
  (`main` at `3938940`, which includes the watcher commit `2c70385`).

Recorded locally for Phase 2d recovery and latency (issue #21):

- Zig `0.16.0`, native `x86_64-linux-gnu`, demo built in Debug; same machine
  as issue #20 (Intel Core i5-8365U, 15 GiB RAM, Ubuntu 24.04.4 / Linux
  7.0.0-38-generic).
- `zig build test-devloop --summary all` runs the watcher against a temporary
  copy of the demo with the real `zig build`. It asserts rebuild and restart
  on 5 edits, and it checks that a compile failure leaves the last good
  server answering. The next valid edit must recover, and stopping the
  watcher must release the demo and its port. CI runs this step too.
- Three consecutive runs: edit-to-response latency of 1,390–1,890 ms over 18
  timed edits (median valid edit 1,534 ms), against a 2 s target that is
  reported, not asserted. Details are in `zoda_plan.md` §4.2.7.

CI (`zig fmt --check`, `zig build`, `zig build test`, plus the real-socket shutdown acceptance test via `zig build test` and the `zoda` demo
smoke-run and an exact-version assertion) enforces this on every push and pull
request. See `.github/workflows/ci.yml`.
