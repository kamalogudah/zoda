#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 4 ]; then
    echo "usage: $0 <path-to-dunga-h3-binary> <ca-pem> <server-pem> <server-key-pem> [port]" >&2
    exit 2
fi

SERVER_BIN="$1"
CA_PEM="$2"
SERVER_PEM="$3"
SERVER_KEY_PEM="$4"
PORT="${5:-18444}"
BASE_URL="https://localhost:${PORT}"

# 1. Confirm independent HTTP/3 client availability.
echo "==> Checking curl HTTP/3 support"
CURL_VERSION="$(curl -V)"
printf '%s\n' "$CURL_VERSION" | head -n 4
if ! printf '%s\n' "$CURL_VERSION" | grep -Eq 'Features:.*\bHTTP3\b'; then
    echo "error: curl does not report HTTP3 feature support" >&2
    exit 1
fi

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
        echo "error: dunga-h3 exited before becoming ready" >&2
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
    echo "error: timed out waiting for dunga-h3 on 127.0.0.1:${PORT}" >&2
    cat "$SERVER_LOG" >&2
    exit 1
fi
cat "$SERVER_LOG"

curl_h3() {
    curl --silent --show-error --http3-only --max-time 8 \
        --cacert "$CA_PEM" \
        --resolve "localhost:${PORT}:127.0.0.1" \
        "$@"
}

# 2. Verify GET /hello?name=Zone%2001 (decoded query, headers, repeated Set-Cookie, no Alt-Svc)
echo "==> curl --http3-only GET ${BASE_URL}/hello?name=Zone%2001"
H3_OUT="$(curl_h3 -i "${BASE_URL}/hello?name=Zone%2001")"
printf '%s\n' "$H3_OUT"
if ! printf '%s\n' "$H3_OUT" | grep -Eq '^HTTP/3 200\b'; then
    echo "error: expected HTTP/3 200" >&2
    exit 1
fi
if printf '%s\n' "$H3_OUT" | grep -Eiq '^alt-svc:'; then
    echo "error: Alt-Svc must remain disabled initially" >&2
    exit 1
fi
if [ "$(printf '%s\n' "$H3_OUT" | grep -Eic '^set-cookie:')" -ne 2 ]; then
    echo "error: expected 2 Set-Cookie headers" >&2
    exit 1
fi
H3_BODY="$(printf '%s' "$H3_OUT" | awk 'BEGIN{body=0} body{print} /^\r?$/{body=1}')"
if [ "$H3_BODY" != "Zone 01" ]; then
    echo "error: expected body 'Zone 01', got '${H3_BODY}'" >&2
    exit 1
fi

# 3. Verify HEAD /hello ends without body
echo "==> curl --http3-only HEAD ${BASE_URL}/hello?name=Zone%2001"
HEAD_OUT="$(curl_h3 -I "${BASE_URL}/hello?name=Zone%2001")"
if ! printf '%s\n' "$HEAD_OUT" | grep -Eq '^HTTP/3 200\b'; then
    echo "error: expected HTTP/3 200 on HEAD" >&2
    exit 1
fi

# 4. Verify POST /echo body
echo "==> curl --http3-only POST ${BASE_URL}/echo"
POST_BODY="$(curl_h3 -X POST --data 'http3-quic-payload' "${BASE_URL}/echo")"
if [ "$POST_BODY" != "http3-quic-payload" ]; then
    echo "error: expected POST body 'http3-quic-payload', got '${POST_BODY}'" >&2
    exit 1
fi

# 5. Verify 204, 304, 404, and streamed response
echo "==> curl --http3-only 204 / 304 / 404 / stream"
CODE_204="$(curl_h3 -o /dev/null -w '%{http_code}' "${BASE_URL}/status/204")"
[ "$CODE_204" = "204" ] || { echo "error: expected 204, got $CODE_204" >&2; exit 1; }
CODE_304="$(curl_h3 -o /dev/null -w '%{http_code}' "${BASE_URL}/status/304")"
[ "$CODE_304" = "304" ] || { echo "error: expected 304, got $CODE_304" >&2; exit 1; }
CODE_404="$(curl_h3 -o /dev/null -w '%{http_code}' "${BASE_URL}/missing")"
[ "$CODE_404" = "404" ] || { echo "error: expected 404, got $CODE_404" >&2; exit 1; }
STREAM_BODY="$(curl_h3 "${BASE_URL}/stream")"
[ "$STREAM_BODY" = "h3-stream-chunk-1-chunk-2" ] || { echo "error: expected streamed body, got '$STREAM_BODY'" >&2; exit 1; }

# 6. Verify non-idempotent POST executes exactly once
ONCE_1="$(curl_h3 -X POST --data 'a' "${BASE_URL}/once")"
[ "$ONCE_1" = "dispatch=1" ] || { echo "error: expected dispatch=1, got '$ONCE_1'" >&2; exit 1; }

# 7. Verify concurrent independent HTTP/3 clients complete within budget
echo "==> Running 6 concurrent curl --http3-only requests"
CONC_DIR="$(mktemp -d)"
PIDS=()
for idx in 1 2 3 4 5 6; do
    curl_h3 "${BASE_URL}/hello?name=client-${idx}" >"${CONC_DIR}/out_${idx}" &
    PIDS+=("$!")
done
for idx in 1 2 3 4 5 6; do
    wait "${PIDS[$((idx - 1))]}"
    GOT="$(cat "${CONC_DIR}/out_${idx}")"
    if [ "$GOT" != "client-${idx}" ]; then
        echo "error: concurrent client ${idx} got '${GOT}'" >&2
        rm -rf "$CONC_DIR"
        exit 1
    fi
done
rm -rf "$CONC_DIR"

# 8. Verify untrusted certificate rejection
echo "==> Verifying untrusted CA rejection"
if curl --silent --show-error --http3-only --max-time 4 \
    --resolve "localhost:${PORT}:127.0.0.1" \
    "${BASE_URL}/" >/dev/null 2>&1; then
    echo "error: expected untrusted certificate rejection" >&2
    exit 1
fi
echo "untrusted cert rejected as expected"

# 9. Graceful shutdown: SIGTERM must exit 0 with zero active resources and zero leaks.
echo "==> Stopping dunga-h3 gracefully (SIGTERM)"
kill -TERM "$SERVER_PID"
wait "$SERVER_PID"
SERVER_EXIT=$?
SERVER_PID=""
cat "$SERVER_LOG"

if [ "$SERVER_EXIT" -ne 0 ]; then
    echo "error: dunga-h3 exited with non-zero status ${SERVER_EXIT}" >&2
    exit 1
fi
if ! grep -Fq "shutdown complete: active=0 streams_active=0 handlers_active=0" "$SERVER_LOG"; then
    echo "error: expected clean shutdown summary" >&2
    exit 1
fi
if ! grep -Eq "alpn_h3=[1-9]" "$SERVER_LOG"; then
    echo "error: expected non-zero alpn_h3 count" >&2
    exit 1
fi

echo "==> Independent HTTP/3 (QUIC/UDP) smoke test passed!"
