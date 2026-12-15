#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 4 ]; then
    echo "usage: $0 <path-to-dunga-tls-binary> <ca-pem> <server-pem> <server-key-pem> [port]" >&2
    exit 2
fi

SERVER_BIN="$1"
CA_PEM="$2"
SERVER_PEM="$3"
SERVER_KEY_PEM="$4"
PORT="${5:-18443}"
BASE_URL="https://127.0.0.1:${PORT}"

# 1. Confirm independent client availability and TLS/HTTP2 support.
echo "==> Checking curl TLS and HTTP/2 support"
CURL_VERSION="$(curl -V)"
printf '%s\n' "$CURL_VERSION" | head -n 4
if ! printf '%s\n' "$CURL_VERSION" | grep -Eq 'Features:.*\bHTTP2\b'; then
    echo "error: curl does not report HTTP2 feature support" >&2
    exit 1
fi
if ! printf '%s\n' "$CURL_VERSION" | grep -Eq 'Features:.*\bSSL\b'; then
    echo "error: curl does not report SSL feature support" >&2
    exit 1
fi

echo "==> Checking nghttp version"
nghttp --version

# 2. Launch TLS server with both h2 and explicit http/1.1 fallback enabled.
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

"$SERVER_BIN" --port "$PORT" --cert "$SERVER_PEM" --key "$SERVER_KEY_PEM" >"$SERVER_LOG" 2>&1 &
SERVER_PID="$!"

ready=0
for _ in $(seq 1 100); do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "error: dunga-tls exited before becoming ready" >&2
        cat "$SERVER_LOG" >&2
        exit 1
    fi
    if grep -Fq "listening on https://127.0.0.1:${PORT}" "$SERVER_LOG"; then
        ready=1
        break
    fi
    sleep 0.05
done

if [ "$ready" -ne 1 ]; then
    echo "error: timed out waiting for dunga-tls on 127.0.0.1:${PORT}" >&2
    cat "$SERVER_LOG" >&2
    exit 1
fi

cat "$SERVER_LOG"

# 3. Verify HTTP/2 over TLS via curl --cacert --http2
echo "==> curl --http2 GET ${BASE_URL}/hello?name=Zone%2001"
H2_OUT="$(curl --silent --show-error --cacert "$CA_PEM" --http2 -i "${BASE_URL}/hello?name=Zone%2001")"
printf '%s\n' "$H2_OUT"
if ! printf '%s\n' "$H2_OUT" | grep -Eq '^HTTP/2 200\b'; then
    echo "error: expected HTTP/2 200 over TLS" >&2
    exit 1
fi
H2_BODY="$(printf '%s' "$H2_OUT" | awk 'BEGIN{body=0} body{print} /^\r?$/{body=1}')"
if [ "$H2_BODY" != "Zone 01" ]; then
    echo "error: expected H2 body 'Zone 01', got '${H2_BODY}'" >&2
    exit 1
fi

# 4. Verify HTTP/1.1 fallback on the SAME TLS listener via curl --cacert --http1.1
echo "==> curl --http1.1 GET ${BASE_URL}/hello?name=Zone%2001"
H1_OUT="$(curl --silent --show-error --cacert "$CA_PEM" --http1.1 -i "${BASE_URL}/hello?name=Zone%2001")"
printf '%s\n' "$H1_OUT"
if ! printf '%s\n' "$H1_OUT" | grep -Eq '^HTTP/1\.1 200 OK\b'; then
    echo "error: expected HTTP/1.1 200 OK over TLS" >&2
    exit 1
fi
H1_BODY="$(printf '%s' "$H1_OUT" | awk 'BEGIN{body=0} body{print} /^\r?$/{body=1}')"
if [ "$H1_BODY" != "Zone 01" ]; then
    echo "error: expected HTTP/1.1 body 'Zone 01', got '${H1_BODY}'" >&2
    exit 1
fi

# 5. Verify POST over both h2 and http/1.1 on the same TLS listener
echo "==> curl --http2 POST ${BASE_URL}/echo"
H2_POST="$(curl --silent --show-error --cacert "$CA_PEM" --http2 -X POST --data 'tls-h2-payload' "${BASE_URL}/echo")"
if [ "$H2_POST" != "tls-h2-payload" ]; then
    echo "error: expected H2 POST body 'tls-h2-payload', got '${H2_POST}'" >&2
    exit 1
fi

echo "==> curl --http1.1 POST ${BASE_URL}/echo"
H1_POST="$(curl --silent --show-error --cacert "$CA_PEM" --http1.1 -X POST --data 'tls-h1-payload' "${BASE_URL}/echo")"
if [ "$H1_POST" != "tls-h1-payload" ]; then
    echo "error: expected HTTP/1.1 POST body 'tls-h1-payload', got '${H1_POST}'" >&2
    exit 1
fi

# 6. Verify absent ALPN fails closed by default (curl --no-alpn)
echo "==> curl --no-alpn GET ${BASE_URL}/hello (must fail closed)"
if curl --silent --show-error --cacert "$CA_PEM" --no-alpn --max-time 5 "${BASE_URL}/hello" >/dev/null 2>&1; then
    echo "error: expected curl --no-alpn to fail closed, but it succeeded" >&2
    exit 1
fi
echo "absent ALPN rejected as expected"

# 7. Verify nghttp over TLS negotiates h2 and sees :status: 404 on /missing
echo "==> nghttp -nv ${BASE_URL}/missing"
NGHTTP_OUT="$(nghttp -nv "${BASE_URL}/missing")"
printf '%s\n' "$NGHTTP_OUT"
if ! printf '%s\n' "$NGHTTP_OUT" | grep -Fq "The negotiated protocol: h2"; then
    echo "error: expected nghttp to report negotiated protocol h2" >&2
    exit 1
fi
if ! printf '%s\n' "$NGHTTP_OUT" | grep -Fq ':status: 404'; then
    echo "error: expected :status: 404 from nghttp /missing" >&2
    exit 1
fi

# 8. Graceful shutdown: SIGTERM must exit 0 with zero active connections/handlers and zero leaks.
echo "==> Stopping dunga-tls gracefully (SIGTERM)"
kill -TERM "$SERVER_PID"
wait "$SERVER_PID"
SERVER_EXIT=$?
SERVER_PID=""
cat "$SERVER_LOG"

if [ "$SERVER_EXIT" -ne 0 ]; then
    echo "error: dunga-tls exited with non-zero status ${SERVER_EXIT}" >&2
    exit 1
fi
if ! grep -Fq "shutdown complete: active=0 handlers_active=0" "$SERVER_LOG"; then
    echo "error: expected clean shutdown summary with active=0 handlers_active=0" >&2
    exit 1
fi
if ! grep -Eq "alpn_h2=[1-9].*alpn_http1=[1-9].*alpn_absent_rejected=[1-9]" "$SERVER_LOG"; then
    echo "error: expected non-zero alpn_h2, alpn_http1, and alpn_absent_rejected counts" >&2
    exit 1
fi

echo "==> Independent TLS/ALPN smoke test passed!"
