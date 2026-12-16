#!/usr/bin/env bash
set -euo pipefail

# Matched HTTP/1.1 vs HTTP/2 TLS 1.3 load comparison using h2load.
# Pins server to cores 0,1,4,5 and h2load to cores 2,3,6,7 (matching Environment D
# in performance_improvement.md), runs repeated rounds, and measures throughput,
# p50/p95/p99 latency, server CPU, peak RSS (VmHWM), resets, active streams, and
# graceful shutdown time.

if [ "$#" -lt 3 ]; then
    echo "usage: $0 <path-to-dunga-tls-releasefast-bin> <server-pem> <server-key-pem> [rounds] [duration-secs] [port]" >&2
    exit 2
fi

TLS_BIN="$1"
SERVER_PEM="$2"
SERVER_KEY_PEM="$3"
ROUNDS="${4:-3}"
DURATION="${5:-10}"
PORT="${6:-18446}"
URL="https://127.0.0.1:${PORT}/"

SERVER_CPUS="${SERVER_CPUS:-0,1,4,5}"
CLIENT_CPUS="${CLIENT_CPUS:-2,3,6,7}"

if ss -ltn | grep -Eq ":${PORT}[[:space:]]"; then
    echo "error: port ${PORT} is already in use" >&2
    exit 1
fi

echo "==> Benchmark environment"
echo "h2load:      $(h2load --version)"
echo "server_bin:  $TLS_BIN"
echo "rounds:      $ROUNDS"
echo "duration:    ${DURATION}s"
echo "server_cpus: $SERVER_CPUS"
echo "client_cpus: $CLIENT_CPUS"
echo "url:         $URL"

WORKDIR="$(mktemp -d)"
SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

run_case() {
    local mode="$1"
    local round="$2"
    shift 2
    local h2load_args=("$@")

    local srv_log="${WORKDIR}/${mode}_r${round}_srv.log"
    local h2_out="${WORKDIR}/${mode}_r${round}_h2load.out"
    local h2_log="${WORKDIR}/${mode}_r${round}_samples.tsv"

    taskset -c "$SERVER_CPUS" "$TLS_BIN" \
        --port "$PORT" \
        --cert "$SERVER_PEM" \
        --key "$SERVER_KEY_PEM" \
        --max-connections 256 \
        --max-requests-per-connection 1000000 \
        >"$srv_log" 2>&1 &
    SERVER_PID="$!"

    local ready=0
    for _ in $(seq 1 100); do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            echo "error: dunga-tls exited before ready" >&2
            cat "$srv_log" >&2
            exit 1
        fi
        if grep -Fq "listening on https://127.0.0.1:${PORT}" "$srv_log"; then
            ready=1
            break
        fi
        sleep 0.05
    done
    if [ "$ready" -ne 1 ]; then
        echo "error: timed out waiting for dunga-tls" >&2
        exit 1
    fi

    # Snapshot CPU before run
    local stat_before
    stat_before="$(cat "/proc/${SERVER_PID}/stat")"

    taskset -c "$CLIENT_CPUS" h2load \
        "${h2load_args[@]}" \
        --duration="${DURATION}s" \
        --log-file="$h2_log" \
        "$URL" >"$h2_out" 2>&1

    # Snapshot CPU and VmHWM before shutdown
    local stat_after vmhwm_kb
    stat_after="$(cat "/proc/${SERVER_PID}/stat")"
    vmhwm_kb="$(awk '/^VmHWM:/ {print $2}' "/proc/${SERVER_PID}/status")"

    kill -TERM "$SERVER_PID"
    wait "$SERVER_PID"
    local srv_exit=$?
    SERVER_PID=""

    if [ "$srv_exit" -ne 0 ]; then
        echo "error: dunga-tls exited with status $srv_exit" >&2
        cat "$srv_log" >&2
        exit 1
    fi

    local srv_summary
    srv_summary="$(grep -F "shutdown complete:" "$srv_log" || true)"

    python3 - "$mode" "$round" "$h2_out" "$h2_log" "$stat_before" "$stat_after" "$vmhwm_kb" "$srv_summary" <<'PY'
import re, sys, os

mode, round_no, h2_out_path, h2_log_path, stat_before, stat_after, vmhwm_kb, srv_summary = sys.argv[1:]

with open(h2_out_path) as f:
    out = f.read()

m_rps = re.search(r"finished in [^,]+,\s*([0-9.]+)\s*req/s", out)
rps = float(m_rps.group(1)) if m_rps else 0.0

m_req = re.search(r"requests:\s*(\d+)\s*total,\s*(\d+)\s*started,\s*(\d+)\s*done,\s*(\d+)\s*succeeded,\s*(\d+)\s*failed,\s*(\d+)\s*errored,\s*(\d+)\s*timeout", out)
succeeded = int(m_req.group(4)) if m_req else 0
failed = int(m_req.group(5)) if m_req else -1
errored = int(m_req.group(6)) if m_req else -1
timeout = int(m_req.group(7)) if m_req else -1

latencies_us = []
with open(h2_log_path) as f:
    for line in f:
        parts = line.split("\t")
        if len(parts) >= 3:
            try:
                latencies_us.append(int(parts[2]))
            except ValueError:
                pass
latencies_us.sort()
n = len(latencies_us)
def pct(p):
    if n == 0:
        return 0.0
    idx = min(n - 1, int((p / 100.0) * n))
    return latencies_us[idx] / 1000.0

p50 = pct(50)
p95 = pct(95)
p99 = pct(99)

clk_tck = os.sysconf("SC_CLK_TCK")
def parse_cpu(s):
    after_comm = s.rsplit(")", 1)[1].split()
    utime = int(after_comm[11])
    stime = int(after_comm[12])
    return utime / clk_tck, stime / clk_tck

u0, s0 = parse_cpu(stat_before)
u1, s1 = parse_cpu(stat_after)
cpu_user = u1 - u0
cpu_sys = s1 - s0
vmhwm_mb = int(vmhwm_kb) / 1024.0

kv = dict(re.findall(r"([a-z0-9_]+)=(\d+)", srv_summary))

print(
    f"RESULT mode={mode} round={round_no} rps={rps:.1f} ok={succeeded} fail={failed} err={errored} to={timeout} "
    f"p50_ms={p50:.3f} p95_ms={p95:.3f} p99_ms={p99:.3f} "
    f"cpu_user_s={cpu_user:.2f} cpu_sys_s={cpu_sys:.2f} peak_rss_mb={vmhwm_mb:.2f} "
    f"streams_peak={kv.get('streams_peak', '?')} streams_active={kv.get('streams_active', '?')} "
    f"active={kv.get('active', '?')} rst_rx={kv.get('h2_rst_rx', '?')} rst_tx={kv.get('h2_rst_tx', '?')} "
    f"proto_err={kv.get('h2_proto_err', '?')} q_bp={kv.get('h2_q_bp', '?')} shutdown_ms={kv.get('shutdown_ms', '?')}"
)
PY
}

RESULTS_FILE="${WORKDIR}/results.txt"
: > "$RESULTS_FILE"

for r in $(seq 1 "$ROUNDS"); do
    echo "==> Round ${r}/${ROUNDS}"
    if (( r % 2 == 1 )); then
        run_case "tls13_h1_c32_m1" "$r" --h1 -t4 -c32 -m1 | tee -a "$RESULTS_FILE"
        run_case "tls13_h2_c32_m1" "$r" --alpn-list=h2 -t4 -c32 -m1 | tee -a "$RESULTS_FILE"
        run_case "tls13_h2_c4_m8"  "$r" --alpn-list=h2 -t4 -c4 -m8  | tee -a "$RESULTS_FILE"
    else
        run_case "tls13_h2_c4_m8"  "$r" --alpn-list=h2 -t4 -c4 -m8  | tee -a "$RESULTS_FILE"
        run_case "tls13_h2_c32_m1" "$r" --alpn-list=h2 -t4 -c32 -m1 | tee -a "$RESULTS_FILE"
        run_case "tls13_h1_c32_m1" "$r" --h1 -t4 -c32 -m1 | tee -a "$RESULTS_FILE"
    fi
done

echo "==> Summary across ${ROUNDS} rounds (min / median / max)"
python3 - "$RESULTS_FILE" <<'PY'
import re, sys, statistics
from collections import defaultdict

by_mode = defaultdict(list)
with open(sys.argv[1]) as f:
    for line in f:
        if not line.startswith("RESULT "):
            continue
        kv = dict(re.findall(r"([a-z0-9_]+)=([^\s]+)", line))
        by_mode[kv["mode"]].append(kv)

budget_ok = True
for mode in ["tls13_h1_c32_m1", "tls13_h2_c32_m1", "tls13_h2_c4_m8"]:
    rows = by_mode.get(mode, [])
    if not rows:
        continue
    rps = [float(r["rps"]) for r in rows]
    p50 = [float(r["p50_ms"]) for r in rows]
    p95 = [float(r["p95_ms"]) for r in rows]
    p99 = [float(r["p99_ms"]) for r in rows]
    rss = [float(r["peak_rss_mb"]) for r in rows]
    cpu = [float(r["cpu_user_s"]) + float(r["cpu_sys_s"]) for r in rows]
    shd = [int(r["shutdown_ms"]) for r in rows]
    fails = sum(int(r["fail"]) + int(r["err"]) + int(r["to"]) for r in rows)
    rsts = sum(int(r["rst_rx"]) + int(r["rst_tx"]) + int(r["proto_err"]) for r in rows)
    active_end = sum(int(r["active"]) + int(r["streams_active"]) for r in rows)
    print(
        f"SUMMARY {mode}: "
        f"rps={min(rps):.1f}/{statistics.median(rps):.1f}/{max(rps):.1f} "
        f"p50_ms={statistics.median(p50):.3f} p95_ms={statistics.median(p95):.3f} p99_ms={min(p99):.3f}/{statistics.median(p99):.3f}/{max(p99):.3f} "
        f"cpu_s={statistics.median(cpu):.2f} peak_rss_mb={max(rss):.2f} "
        f"shutdown_ms_max={max(shd)} fails={fails} rsts={rsts} active_end={active_end}"
    )
    if fails != 0 or rsts != 0 or active_end != 0 or max(rss) > 64.0 or max(shd) > 500:
        budget_ok = False
    if mode.startswith("tls13_h2_"):
        if statistics.median(rps) < 5000.0 or statistics.median(p99) > 50.0:
            budget_ok = False

if not budget_ok:
    print("BUDGET_STATUS=FAILED")
    sys.exit(1)
print("BUDGET_STATUS=PASSED")
PY
