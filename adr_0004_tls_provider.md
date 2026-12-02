# ADR-0004: Native TLS provider decision

**Status:** Accepted for implementation  
**Date:** 2026-12-02  
**Relates to:** [ADR-0002 §5.2](adr_0002_unsupported_capabilities.md#52-native-tls), issue #110

## 1. Context

Zoda's socket server currently owns plain TCP sockets and supplies socket-backed
`std.Io.Reader` / `std.Io.Writer` instances to the HTTP/1 adapter. Native TLS
must be a provider-backed layer beneath the protocol adapter. The project pins
Zig 0.17.1 and currently supports `x86_64-linux-gnu`; other targets are
best-effort only. `std.crypto.tls` in this toolchain does not provide a server.

The dependency gate in issue #110 requires a maintained provider, a reproducible
pin in `build.zig.zon`, explicit build/platform requirements, and an update and
vulnerability policy before certificate or handshake implementation begins.

## 2. Selected provider: OpenSSL 3.5 LTS

OpenSSL is selected as the TLS provider. Pin OpenSSL 3.5.10 LTS source in
`build.zig.zon` (release archive URL and Zig package content hash) and build
the required static libraries from that package for the supported target.
OpenSSL's download page lists 3.5.10 as the current 3.5 LTS release, with
upstream support through 2030-04-08. OpenSSL 3.x is licensed under Apache-2.0.
The source pin makes the build reproducible; security updates are handled by
deliberate pin upgrades, not floating system libraries.

| Gate | Assessment |
| --- | --- |
| Maintenance | Pass: 3.5 LTS has upstream support through 2030-04-08 and an active security-advisory process. |
| License | Pass: Apache-2.0. |
| Vulnerability/update policy | Accepted: monitor OpenSSL security advisories; update the pinned LTS source promptly for security releases, record the reviewed release/hash here, and run TLS-enabled CI before merge. |
| Zig 0.17.1 compatibility | Verified locally: the pinned provider builds on the primary target, links into Zig 0.17.1 artifacts, and a real TLS handshake plus HTTP/1.1 request passes. CI repeats these checks. |
| Native/system build requirements | Source build: OpenSSL configure/build tooling (Perl and make) is needed when generating the pinned static libraries; no host OpenSSL development package/runtime is required. |
| Platform support | Initial TLS support is only `x86_64-linux-gnu`, matching Zoda's primary supported target; other targets remain best-effort and TLS is not promised there. |
| `build.zig.zon` pin | Pass: immutable `openssl-3.5.10.tar.gz` release URL and package content hash are recorded in the manifest. |

## 3. Decision

Approve pinned OpenSSL 3.5.10 LTS source for native TLS. Keep the
OpenSSL API behind a small C adapter and provider-neutral public TLS config.
Advertise only `http/1.1` over ALPN until an HTTP/2 server transport is
available. Reverse-proxy termination remains supported.

## 4. Consequences

- The pinned OpenSSL C build is part of the TLS-enabled build; security updates
  require an explicit package-pin change and validation.
- The supported native TLS target starts at `x86_64-linux-gnu`; proxy
  termination remains a supported deployment option.
