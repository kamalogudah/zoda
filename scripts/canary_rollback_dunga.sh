#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 5 ]; then
    echo "usage: $0 <path-to-dunga-tls-bin> <path-to-zoda-bin> <ca-pem> <server-pem> <server-key-pem> [port]" >&2
    exit 2
fi

TLS_BIN="$1"
ZODA_BIN="$2"
CA_PEM="$3"
SERVER_PEM="$4"
SERVER_KEY_PEM="$5"
PORT="${6:-18445}"

CANARY_LOG="$(mktemp)"
FALLBACK_LOG="$(mktemp)"
SERVER_PID=""

cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -f "$CANARY_LOG" "$FALLBACK_LOG"
}
trap cleanup EXIT

wait_for_port() {
    local pid="$1"
    local log="$2"
    local pattern="$3"
    for _ in $(seq 1 100); do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "error: process exited before ready" >&2
            cat "$log" >&2
            exit 1
        fi
        if grep -Fq "$pattern" "$log"; then
            return 0
        fi
        sleep 0.05
    done
    echo "error: timed out waiting for '$pattern'" >&2
    cat "$log" >&2
    exit 1
}

SECRET_TOKEN="Bearer super-secret-canary-token-12345"
SECRET_COOKIE="session=top-secret-canary-cookie-99999"
SECRET_BODY="sensitive-canary-body-payload-xyzzy"

echo "==> Phase 1: Start explicitly enabled canary listener (h2 + explicit http/1.1 fallback)"
"$TLS_BIN" --port "$PORT" --cert "$SERVER_PEM" --key "$SERVER_KEY_PEM" >"$CANARY_LOG" 2>&1 &
SERVER_PID="$!"
wait_for_port "$SERVER_PID" "$CANARY_LOG" "listening on https://127.0.0.1:${PORT}"

echo "==> Sending canary traffic (HTTP/2, HTTP/1.1 fallback, absent ALPN, sensitive headers/body)"
H2_RESP="$(curl --silent --show-error --cacert "$CA_PEM" --http2 \
    -H "Authorization: ${SECRET_TOKEN}" \
    -H "Cookie: ${SECRET_COOKIE}" \
    -X POST --data "${SECRET_BODY}" \
    "https://127.0.0.1:${PORT}/echo")"
if [ "$H2_RESP" != "$SECRET_BODY" ]; then
    echo "error: unexpected HTTP/2 echo response" >&2
    exit 1
fi

H1_RESP="$(curl --silent --show-error --cacert "$CA_PEM" --http1.1 \
    -H "Authorization: ${SECRET_TOKEN}" \
    -H "Cookie: ${SECRET_COOKIE}" \
    -X POST --data "${SECRET_BODY}" \
    "https://127.0.0.1:${PORT}/echo")"
if [ "$H1_RESP" != "$SECRET_BODY" ]; then
    echo "error: unexpected HTTP/1.1 fallback echo response" >&2
    exit 1
fi

if curl --silent --show-error --cacert "$CA_PEM" --no-alpn --max-time 3 \
    "https://127.0.0.1:${PORT}/hello" >/dev/null 2>&1; then
    echo "error: expected absent ALPN to fail closed" >&2
    exit 1
fi

echo "==> Phase 2: Stop canary listener (graceful GOAWAY + drain) and verify observability"
kill -TERM "$SERVER_PID"
wait "$SERVER_PID"
CANARY_EXIT=$?
SERVER_PID=""
cat "$CANARY_LOG"

if [ "$CANARY_EXIT" -ne 0 ]; then
    echo "error: canary listener exited with status ${CANARY_EXIT}" >&2
    exit 1
fi
if ! grep -Fq "shutdown complete: active=0 handlers_active=0 streams_active=0" "$CANARY_LOG"; then
    echo "error: canary did not drain cleanly to zero active state" >&2
    exit 1
fi
if ! grep -Eq "alpn_h2=1 .*alpn_http1=1 .*alpn_absent_rejected=1" "$CANARY_LOG"; then
    echo "error: canary metrics missing expected negotiated protocol / fallback / rejection counts" >&2
    exit 1
fi

# Verify NO sensitive headers or bodies leaked into canary logs
for needle in "$SECRET_TOKEN" "$SECRET_COOKIE" "$SECRET_BODY" "super-secret" "top-secret" "xyzzy"; do
    if grep -Fq "$needle" "$CANARY_LOG"; then
        echo "error: sensitive data leaked into canary log: $needle" >&2
        exit 1
    fi
done
echo "Verified: zero sensitive headers or bodies in canary logs."

echo "==> Phase 3: Rollback to default HTTP/1.x listener (zoda serve ${PORT})"
"$ZODA_BIN" serve "$PORT" >"$FALLBACK_LOG" 2>&1 &
SERVER_PID="$!"

ready=0
for _ in $(seq 1 100); do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "error: rollback HTTP/1.x server exited unexpectedly" >&2
        cat "$FALLBACK_LOG" >&2
        exit 1
    fi
    if curl --silent --max-time 1 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 0.05
done
if [ "$ready" -ne 1 ]; then
    echo "error: rollback HTTP/1.x server did not become ready on port ${PORT}" >&2
    exit 1
fi

ROLLBACK_OUT="$(curl --silent --show-error --http1.1 -i "http://127.0.0.1:${PORT}/")"
if ! printf '%s\n' "$ROLLBACK_OUT" | grep -Eq '^HTTP/1\.1 200 OK\b'; then
    echo "error: rollback HTTP/1.x route check failed" >&2
    printf '%s\n' "$ROLLBACK_OUT" >&2
    exit 1
fi
echo "Rollback HTTP/1.1 listener verified: HTTP/1.1 200 OK on /"

kill -TERM "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

echo "==> Canary observability and rollback verification passed!"
