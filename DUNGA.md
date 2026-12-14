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
zig build test
```

For local joint development against an existing or modified Dunga checkout, omit
`-Ddunga-verify-pin=true` and pass `-Ddunga-path=../dunga` directly. That uses
the source at that path without enforcing the pinned `HEAD`. The build imports
Dunga’s source root (`src/root.zig`) directly for the HTTP/2 engine, without
building TLS dependencies. The ordinary Zoda build (`zig build`, `zig build
test`) and HTTP/1.x listener are unchanged and require no Dunga credentials, TLS
toolchain, or network fetch.

The test passes one byte at a time between Dunga client and server engines.
After the HTTP/2 handshake, three streams exercise GET, HEAD and Zoda’s
default 404. The client checks the decoded response and stream completion.
The rejection tests cover incomplete requests, conflicting Host and
authority, and Zoda header limits.

## Driver contract

With the option enabled, the build exposes the experimental module
`zoda_dunga`. Use its `dunga.http2.Engine` to avoid duplicate module types.
Pass each complete request HEADERS event to
`handle(allocator, &app, &server, headers, limits)` before polling again.
The bridge validates fields, converts authority to Host, parses the target
and calls `App.dispatch`. Dunga owns HPACK and frame encoding. The caller
owns connection setup, engine lifetime and output draining.

This is an in-memory experiment. It bypasses the standard listener and
its transport policies. Keep it off public sockets. It supports origin-form
requests ending in HEADERS and small buffered responses only. Request DATA,
trailers, CONNECT, streaming responses, HTTP/3 and TLS are outside this test.
On any error, reset the stream or close the connection. A partial send or
WouldBlock may follow application side effects or queued headers. Never
retry dispatch. A live driver would need resumable writes, body flow control,
cancellation, deadlines and equivalent host and request protections.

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
