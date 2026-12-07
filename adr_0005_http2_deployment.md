# ADR-0005: Initial HTTP/2 deployment topology

**Status:** Accepted and implemented as an initial deployment contract  
**Date:** 2026-12-02  
**Relates to:** HTTP/2 support plan, issue #114, parent issue #109

## Decision

The initial production topology is dedicated Zoda TLS listeners per protocol.
The HTTP/1 listener negotiates `http/1.1`; `http2_transport.serveTls`
negotiates `h2` only. Both may be fronted by a proxy, but the proxy must
explicitly configure its origin protocol. There is no shared Zoda TLS listener
and no mixed-protocol ALPN dispatcher.

The proxy-to-origin h2c connection is only trusted when it is confined to a
private network or protected tunnel. h2c is suitable for local testing and this
deliberately trusted hop only; it is not browser HTTP/2 support. Forwarded
protocol headers are not trusted by default and cannot select the origin
protocol.

## Support status and constraints

`serveTls` provides bounded concurrent admission, startup certificate and key
validation, socket read/write timeouts (including the TLS handshake), and
GOAWAY-based graceful drain (up to a configured grace interval) followed by
forced socket shutdown. The one-connection probe remains only a smoke-test
tool. The production listener is h2-only, has no HTTP/1 fallback,
and closes connections that fail TLS or do not negotiate `h2`. Certificate
rotation requires listener restart.

The separately supported HTTP/1 TLS server remains unchanged and negotiates
`http/1.1` only. Deployments may put a proxy in front of the separate listeners;
Zoda does not share a TLS port between HTTP/1 and HTTP/2.

## Consequences

- HTTP/2 remains opt-in and buffered-response-only; see the support notes for
  limits and unsupported behavior.
- Proxy configuration must pin the origin protocol rather than rely on
  forwarded headers or implicit negotiation.
- Native shared-port ALPN dispatch is deferred; adding it requires a TLS
  handshake that negotiates both protocols exactly once and dispatches the
  established TLS connection to the matching server implementation.
