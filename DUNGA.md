# Testing Dunga as Zoda’s HTTP/2 layer

Use Zig 0.17.1. From the Zoda root, with a fresh sibling checkout of Dunga,
run the following commands. The clone requires access to both repositories.

```sh
git clone https://github.com/kamalogudah/dunga.git ../dunga
git -C ../dunga switch --detach 4b14cc8c8abc2128959efb3a9c9f8ccd762cef3f
zig build test-dunga -Ddunga-path=../dunga --summary all
zig build test
```

For an existing checkout, pass its directory directly. The build uses the
source at that path and does not enforce the revision. It imports Dunga’s
source root directly for the HTTP/2 engine, without building TLS dependencies.
The ordinary Zoda build and HTTP/1.x listener are unchanged.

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
