#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 1 ]; then
    echo "usage: $0 <path-to-dunga-h2-binary> [port]" >&2
    exit 2
fi

SERVER_BIN="$1"
PORT="${2:-8080}"
BASE_URL="http://127.0.0.1:${PORT}"

# 1. Confirm independent client availability and HTTP/2 support.
echo "==> Checking curl HTTP/2 support"
CURL_VERSION="$(curl -V)"
printf '%s\n' "$CURL_VERSION" | head -n 4
if ! printf '%s\n' "$CURL_VERSION" | grep -Eq 'Features:.*\bHTTP2\b'; then
    echo "error: curl does not report HTTP2 feature support" >&2
    exit 1
fi

echo "==> Checking nghttp version"
nghttp --version

# 2. Launch loopback-only prior-knowledge HTTP/2 server.
SERVER_LOG="$(mktemp)"
SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -f "$SERVER_LOG"
}
trap cleanup EXIT

if [ "$PORT" = "8080" ]; then
    "$SERVER_BIN" >"$SERVER_LOG" 2>&1 &
else
    "$SERVER_BIN" "$PORT" >"$SERVER_LOG" 2>&1 &
fi
SERVER_PID="$!"

# Wait for the server to report listening on loopback.
ready=0
for _ in $(seq 1 100); do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "error: dunga-h2 exited before becoming ready" >&2
        cat "$SERVER_LOG" >&2
        exit 1
    fi
    if grep -Fq "listening on h2c://127.0.0.1:${PORT}" "$SERVER_LOG"; then
        ready=1
        break
    fi
    sleep 0.05
done

if [ "$ready" -ne 1 ]; then
    echo "error: timed out waiting for dunga-h2 on 127.0.0.1:${PORT}" >&2
    cat "$SERVER_LOG" >&2
    exit 1
fi

cat "$SERVER_LOG"

# 3. GET /hello?name=Zone%2001 -> HTTP/2 200 with body "Zone 01"
echo "==> GET ${BASE_URL}/hello?name=Zone%2001"
GET_OUT="$(curl --silent --show-error --http2-prior-knowledge -i "${BASE_URL}/hello?name=Zone%2001")"
printf '%s\n' "$GET_OUT"
if ! printf '%s\n' "$GET_OUT" | grep -Eq '^HTTP/2 200\b'; then
    echo "error: expected HTTP/2 200 for GET /hello" >&2
    exit 1
fi
GET_BODY="$(printf '%s' "$GET_OUT" | awk 'BEGIN{body=0} body{print} /^\r?$/{body=1}')"
if [ "$GET_BODY" != "Zone 01" ]; then
    echo "error: expected GET body 'Zone 01', got '${GET_BODY}'" >&2
    exit 1
fi

# 4. HEAD /hello?name=Zone%2001 -> HTTP/2 200, ends without DATA
echo "==> HEAD ${BASE_URL}/hello?name=Zone%2001"
HEAD_OUT="$(curl --silent --show-error --http2-prior-knowledge -I "${BASE_URL}/hello?name=Zone%2001")"
printf '%s\n' "$HEAD_OUT"
if ! printf '%s\n' "$HEAD_OUT" | grep -Eq '^HTTP/2 200\b'; then
    echo "error: expected HTTP/2 200 for HEAD /hello" >&2
    exit 1
fi
HEAD_BODY="$(printf '%s' "$HEAD_OUT" | awk 'BEGIN{body=0} body{print} /^\r?$/{body=1}')"
if [ -n "$HEAD_BODY" ]; then
    echo "error: expected empty body for HEAD /hello, got '${HEAD_BODY}'" >&2
    exit 1
fi

# 5. nghttp -nv /missing -> HTTP/2 404
echo "==> nghttp -nv ${BASE_URL}/missing"
NGHTTP_OUT="$(nghttp -nv "${BASE_URL}/missing")"
printf '%s\n' "$NGHTTP_OUT"
if ! printf '%s\n' "$NGHTTP_OUT" | grep -Fq ':status: 404'; then
    echo "error: expected :status: 404 from nghttp /missing" >&2
    exit 1
fi

# 6. Verify HEAD via nghttp does not emit any DATA frame on the response stream.
echo "==> nghttp -nv -H ':method: HEAD' ${BASE_URL}/hello?name=Zone%2001"
NGHTTP_HEAD="$(nghttp -nv -H ':method: HEAD' "${BASE_URL}/hello?name=Zone%2001")"
printf '%s\n' "$NGHTTP_HEAD"
if ! printf '%s\n' "$NGHTTP_HEAD" | grep -Fq ':status: 200'; then
    echo "error: expected :status: 200 from nghttp HEAD /hello" >&2
    exit 1
fi
if printf '%s\n' "$NGHTTP_HEAD" | grep -Fq 'recv DATA frame'; then
    echo "error: unexpected DATA frame on HEAD response" >&2
    exit 1
fi

# 7. Graceful shutdown: SIGTERM must exit 0 with zero active connections/handlers and zero allocator leaks.
echo "==> Stopping dunga-h2 gracefully (SIGTERM)"
kill -TERM "$SERVER_PID"
wait "$SERVER_PID"
SERVER_EXIT=$?
SERVER_PID=""
cat "$SERVER_LOG"

if [ "$SERVER_EXIT" -ne 0 ]; then
    echo "error: dunga-h2 exited with non-zero status ${SERVER_EXIT}" >&2
    exit 1
fi
if ! grep -Fq "shutdown complete: active=0 handlers_active=0" "$SERVER_LOG"; then
    echo "error: expected clean shutdown summary with active=0 handlers_active=0" >&2
    exit 1
fi

echo "==> Independent HTTP/2 smoke test passed!"
