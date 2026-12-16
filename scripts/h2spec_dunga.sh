#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 4 ]; then
    echo "usage: $0 <path-to-dunga-h2-bin> <path-to-dunga-tls-bin> <server-pem> <server-key-pem> [h2c-port] [tls-port]" >&2
    exit 2
fi

H2_BIN="$1"
TLS_BIN="$2"
SERVER_PEM="$3"
SERVER_KEY_PEM="$4"
H2C_PORT="${5:-18082}"
TLS_PORT="${6:-18444}"

H2SPEC_BIN="${H2SPEC_BIN:-}"
if [ -z "$H2SPEC_BIN" ]; then
    if command -v h2spec >/dev/null 2>&1; then
        H2SPEC_BIN="$(command -v h2spec)"
    elif [ -x "${XDG_CACHE_HOME:-$HOME/.cache}/dunga/h2spec/v2.6.0/h2spec" ]; then
        H2SPEC_BIN="${XDG_CACHE_HOME:-$HOME/.cache}/dunga/h2spec/v2.6.0/h2spec"
    else
        echo "error: h2spec not found in PATH or ~/.cache/dunga/h2spec/v2.6.0/h2spec (set H2SPEC_BIN)" >&2
        exit 1
    fi
fi

echo "==> Tool versions"
echo "h2spec: $("$H2SPEC_BIN" --version | head -n 1)"
echo "curl:   $(curl -V | head -n 1)"
echo "nghttp: $(nghttp --version)"

H2C_LOG="$(mktemp)"
TLS_LOG="$(mktemp)"
H2C_OUT="$(mktemp)"
TLS_OUT="$(mktemp)"
SERVER_PID=""

cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -f "$H2C_LOG" "$TLS_LOG" "$H2C_OUT" "$TLS_OUT"
}
trap cleanup EXIT

wait_for_log() {
    local pid="$1"
    local log="$2"
    local pattern="$3"
    for _ in $(seq 1 100); do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "error: server exited before becoming ready" >&2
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

# 1. h2spec --strict against loopback prior-knowledge h2c listener (dunga-h2)
echo "==> Running h2spec --strict against dunga-h2 (h2c://127.0.0.1:${H2C_PORT})"
"$H2_BIN" "$H2C_PORT" >"$H2C_LOG" 2>&1 &
SERVER_PID="$!"
wait_for_log "$SERVER_PID" "$H2C_LOG" "listening on h2c://127.0.0.1:${H2C_PORT}"

H2C_RC=0
"$H2SPEC_BIN" -h 127.0.0.1 -p "$H2C_PORT" --strict --timeout 2 >"$H2C_OUT" 2>&1 || H2C_RC=$?
tail -n 10 "$H2C_OUT"

kill -TERM "$SERVER_PID"
wait "$SERVER_PID"
H2C_EXIT=$?
SERVER_PID=""
cat "$H2C_LOG"

if [ "$H2C_RC" -ne 0 ]; then
    echo "error: h2spec failed against dunga-h2 (exit ${H2C_RC})" >&2
    grep -A 15 "Failures:" "$H2C_OUT" >&2 || true
    exit 1
fi
if [ "$H2C_EXIT" -ne 0 ]; then
    echo "error: dunga-h2 exited with non-zero status ${H2C_EXIT}" >&2
    exit 1
fi
if ! grep -Fq "shutdown complete: active=0 handlers_active=0 streams_active=0" "$H2C_LOG"; then
    echo "error: expected clean shutdown summary on dunga-h2" >&2
    exit 1
fi

# 2. h2spec --strict against TLS/ALPN listener (dunga-tls --allow-tls12)
# Note: h2spec v2.6.0's Go TLS client negotiates TLS 1.2; --allow-tls12 opts in
# to TLS 1.2 (ECDHE+AEAD) for h2spec while default dunga-tls remains TLS 1.3.
echo "==> Running h2spec --strict against dunga-tls (https://127.0.0.1:${TLS_PORT}, --allow-tls12)"
"$TLS_BIN" --port "$TLS_PORT" --cert "$SERVER_PEM" --key "$SERVER_KEY_PEM" --allow-tls12 >"$TLS_LOG" 2>&1 &
SERVER_PID="$!"
wait_for_log "$SERVER_PID" "$TLS_LOG" "listening on https://127.0.0.1:${TLS_PORT}"

TLS_RC=0
"$H2SPEC_BIN" -h 127.0.0.1 -p "$TLS_PORT" -t -k --strict --timeout 2 >"$TLS_OUT" 2>&1 || TLS_RC=$?
tail -n 10 "$TLS_OUT"

kill -TERM "$SERVER_PID"
wait "$SERVER_PID"
TLS_EXIT=$?
SERVER_PID=""
cat "$TLS_LOG"

if [ "$TLS_RC" -ne 0 ]; then
    echo "error: h2spec failed against dunga-tls (exit ${TLS_RC})" >&2
    grep -A 15 "Failures:" "$TLS_OUT" >&2 || true
    exit 1
fi
if [ "$TLS_EXIT" -ne 0 ]; then
    echo "error: dunga-tls exited with non-zero status ${TLS_EXIT}" >&2
    exit 1
fi
if ! grep -Fq "shutdown complete: active=0 handlers_active=0 streams_active=0" "$TLS_LOG"; then
    echo "error: expected clean shutdown summary on dunga-tls" >&2
    exit 1
fi

echo "==> h2spec --strict passed on both h2c (147/147) and TLS h2 (147/147)!"
