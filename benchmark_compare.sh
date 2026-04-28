#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
AUTH_CONFIG="${AUTH_CONFIG:-$ROOT_DIR/auth_config.json}"
RUN_CONFIG="${RUN_CONFIG:-$ROOT_DIR/run_config.json}"
BENCH_CONFIG="${BENCH_CONFIG:-$ROOT_DIR/benchmark_config.json}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/output}"

mkdir -p "$OUT_DIR"

if [ ! -f "$AUTH_CONFIG" ] || [ ! -f "$RUN_CONFIG" ] || [ ! -f "$BENCH_CONFIG" ]; then
  echo "missing config file(s): auth/run/benchmark" >&2
  exit 1
fi

if [ ! -x "$ROOT_DIR/.venv/bin/python" ]; then
  python3 -m venv "$ROOT_DIR/.venv"
  "$ROOT_DIR/.venv/bin/pip" install pexpect >/dev/null
fi

eval "$(
python3 - "$AUTH_CONFIG" "$RUN_CONFIG" "$BENCH_CONFIG" "$ROOT_DIR" <<'PY'
import json, os, shlex, sys
auth_p, run_p, bench_p, root = sys.argv[1:]
auth = json.load(open(auth_p, "r", encoding="utf-8"))
run = json.load(open(run_p, "r", encoding="utf-8"))
bench = json.load(open(bench_p, "r", encoding="utf-8"))
active = run["active_group"]
grp = run["groups"][active]
src = grp["src_file"]
if not os.path.isabs(src):
    src = os.path.join(root, src)
print(f"REMOTE_HOST={shlex.quote(str(auth['remote']['host']))}")
print(f"REMOTE_USER={shlex.quote(str(auth['remote']['username']))}")
print(f"REMOTE_PASS={shlex.quote(str(auth['remote']['password']))}")
print(f"CLIENT_IP={shlex.quote(str(auth['local']['client_ip']))}")
print(f"ACTIVE_GROUP={shlex.quote(str(active))}")
print(f"SRC_FILE={shlex.quote(str(src))}")
print(f"BENCH_NAME={shlex.quote(str(bench['name']))}")
print(f"RESULT_PREFIX={shlex.quote(str(bench['output_result_prefix']))}")
print(f"REMOTE_IF_HINT={shlex.quote(str(bench.get('remote_capture_interface','')))}")
print(f"LOCAL_IF_HINT={shlex.quote(str(bench.get('local_capture_interface','')))}")
modes = bench.get("modes", [])
valid_modes = []
for m in modes:
    n = m.get("name")
    c = m.get("transfer_command")
    if n and c:
        valid_modes.append({"name": n, "transfer_command": c})
print(f"MODES_JSON={shlex.quote(json.dumps(valid_modes, ensure_ascii=False))}")
PY
)"

if [ -z "${MODES_JSON:-}" ] || [ "${MODES_JSON}" = "[]" ]; then
  echo "benchmark_config.json has no valid modes entries" >&2
  exit 1
fi

MODES_RAW="$(
python3 - <<PY
import json
for item in json.loads('''${MODES_JSON}'''):
    print(f"{item['name']}|{item['transfer_command']}")
PY
)"

ssh_run() {
  local remote_cmd="$1"
  "$ROOT_DIR/.venv/bin/python" - "$REMOTE_HOST" "$REMOTE_USER" "$REMOTE_PASS" "$remote_cmd" <<'PY'
import pexpect, shlex, sys
h,u,p,cmd = sys.argv[1:]
for _ in range(3):
    full = (
        "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
        "-o ConnectTimeout=8 -o ConnectionAttempts=1 "
        "-o PreferredAuthentications=password -o PubkeyAuthentication=no "
        f"{shlex.quote(u)}@{shlex.quote(h)} {shlex.quote(cmd)}"
    )
    child = pexpect.spawn(full, encoding="utf-8", timeout=30)
    out = []
    while True:
        i = child.expect([r"(?i)password.*:", r"yes/no", pexpect.EOF, pexpect.TIMEOUT])
        if i == 0:
            child.sendline(p)
        elif i == 1:
            child.sendline("yes")
        elif i == 2:
            out.append(child.before or "")
            rc = child.exitstatus if child.exitstatus is not None else 1
            if rc == 0:
                sys.stdout.write("".join(out))
                sys.exit(0)
            break
        else:
            break
sys.exit(1)
PY
}

if [ ! -f "$SRC_FILE" ]; then
  echo "source file not found: $SRC_FILE" >&2
  exit 1
fi
SRC_BYTES="$(stat -c '%s' "$SRC_FILE")"

LOCAL_IF="${LOCAL_IF_HINT:-$(ip route get "$REMOTE_HOST" | awk '/ dev / {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')}"
if [ -z "$LOCAL_IF" ]; then
  echo "cannot determine local interface" >&2
  exit 1
fi
REMOTE_IF="${REMOTE_IF_HINT:-$(ssh_run "ip route get ${CLIENT_IP} | awk '/ dev / {for(i=1;i<=NF;i++) if(\$i==\"dev\"){print \$(i+1); exit}}'")}"

read_local_net() {
  local iface="$1"
  local pre="/sys/class/net/$iface/statistics"
  echo "$(cat "$pre/rx_dropped" 2>/dev/null || echo 0) $(cat "$pre/tx_dropped" 2>/dev/null || echo 0)"
}
read_remote_net() {
  local iface="$1"
  local out
  out="$(ssh_run "cat /sys/class/net/${iface}/statistics/rx_dropped 2>/dev/null || echo 0; cat /sys/class/net/${iface}/statistics/tx_dropped 2>/dev/null || echo 0" 2>/dev/null || true)"
  printf '%s\n' "$out" | tr -d '\r' | awk '/^[0-9]+$/ {vals[++n]=$1} END{print (n>=1?vals[1]:0)" "(n>=2?vals[2]:0)}'
}
read_cpu_snap() {
  awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9,$10,$11}' /proc/stat
}
read_remote_cpu_snap() {
  local out
  out="$(ssh_run "awk '/^cpu /{print \$2,\$3,\$4,\$5,\$6,\$7,\$8,\$9,\$10,\$11}' /proc/stat" 2>/dev/null || true)"
  printf '%s\n' "$out" | tr -d '\r' | awk '
      { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) vals[++n] = $i }
      END {
        if (n >= 10) {
          printf "%s %s %s %s %s %s %s %s %s %s\n", vals[1], vals[2], vals[3], vals[4], vals[5], vals[6], vals[7], vals[8], vals[9], vals[10];
        } else {
          print "0 0 0 0 0 0 0 0 0 0";
        }
      }'
}
calc_cpu_busy() {
  local before="$1" after="$2"
  python3 - "$before" "$after" <<'PY'
import sys
b = list(map(int, sys.argv[1].split()))
a = list(map(int, sys.argv[2].split()))
idle_b = b[3] + b[4]
idle_a = a[3] + a[4]
tot_b = sum(b)
tot_a = sum(a)
dt = max(tot_a - tot_b, 1)
didle = max(idle_a - idle_b, 0)
busy = (dt - didle) * 100.0 / dt
print(f"{busy:.2f}")
PY
}
parse_pcap_metrics() {
  local pcap="$1"
  local udp_port="$2"
  if [ ! -f "$pcap" ]; then
    echo "0 0 0"
    return
  fi
  local total udp retr
  total="$(tshark -r "$pcap" -q -z io,stat,0 2>/dev/null | awk '/<>'"'"'/{sum+=$3} END{print (sum+0)}')"
  udp="$(tshark -r "$pcap" -Y "udp.port == ${udp_port}" -T fields -e frame.number 2>/dev/null | wc -l | tr -d ' ')"
  retr="$(tshark -r "$pcap" -Y "tcp.analysis.retransmission" -T fields -e frame.number 2>/dev/null | wc -l | tr -d ' ')"
  echo "${total:-0} ${udp:-0} ${retr:-0}"
}

TS="$(date +%Y%m%d_%H%M%S)"
SUMMARY_JSON="$OUT_DIR/${RESULT_PREFIX}_${BENCH_NAME}_${ACTIVE_GROUP}_${TS}_summary.json"
DETAIL_LIST_FILE="$OUT_DIR/${RESULT_PREFIX}_${BENCH_NAME}_${ACTIVE_GROUP}_${TS}_details.list"
: > "$DETAIL_LIST_FILE"

run_mode() {
  local mode_name="$1"
  local transfer_command="$2"

  echo "[bench] mode=${mode_name} command=${transfer_command}"
  local local_drop_before remote_drop_before local_cpu_before remote_cpu_before
  local local_drop_after remote_drop_after local_cpu_after remote_cpu_after
  local start_ns end_ns duration_sec run_output run_rc pcap_path
  local dataplane_start_ns dataplane_end_ns dataplane_duration_sec
  local total_pkts udp_pkts tcp_retrans throughput_gbps local_cpu_busy remote_cpu_busy
  local lrxb ltxb lrxa ltxa rxb txb rxa txa

  local_drop_before="$(read_local_net "$LOCAL_IF")"
  remote_drop_before="$(read_remote_net "$REMOTE_IF")"
  local_cpu_before="$(read_cpu_snap)"
  remote_cpu_before="$(read_remote_cpu_snap)"

  start_ns="$(date +%s%N)"
  set +e
  run_output="$($transfer_command 2>&1)"
  run_rc=$?
  set -e
  end_ns="$(date +%s%N)"
  duration_sec="$(python3 - "$start_ns" "$end_ns" <<'PY'
import sys
s,e = int(sys.argv[1]), int(sys.argv[2])
print(f"{(e-s)/1e9:.6f}")
PY
)"
  dataplane_start_ns="$(printf '%s\n' "$run_output" | awk -F= '/^dataplane_start_ns=/{print $2}' | tail -n1 | tr -d '\r')"
  dataplane_end_ns="$(printf '%s\n' "$run_output" | awk -F= '/^dataplane_end_ns=/{print $2}' | tail -n1 | tr -d '\r')"
  if [[ "$dataplane_start_ns" =~ ^[0-9]+$ ]] && [[ "$dataplane_end_ns" =~ ^[0-9]+$ ]] && [ "$dataplane_end_ns" -gt "$dataplane_start_ns" ]; then
    dataplane_duration_sec="$(python3 - "$dataplane_start_ns" "$dataplane_end_ns" <<'PY'
import sys
s,e = int(sys.argv[1]), int(sys.argv[2])
print(f"{(e-s)/1e9:.6f}")
PY
)"
  else
    dataplane_duration_sec="$duration_sec"
  fi

  local_cpu_after="$(read_cpu_snap)"
  remote_cpu_after="$(read_remote_cpu_snap)"
  local_drop_after="$(read_local_net "$LOCAL_IF")"
  remote_drop_after="$(read_remote_net "$REMOTE_IF")"

  pcap_path="$(printf '%s\n' "$run_output" | awk -F= '/^pcap_saved=/{print $2}' | tail -n1)"
  if [ -z "$pcap_path" ]; then
    pcap_path="$(ls -1t "$OUT_DIR"/*.pcap 2>/dev/null | head -n1 || true)"
  fi

  read total_pkts udp_pkts tcp_retrans <<<"$(parse_pcap_metrics "$pcap_path" "4791")"
  throughput_gbps="$(python3 - "$SRC_BYTES" "$dataplane_duration_sec" <<'PY'
import sys
b = float(sys.argv[1]); d = max(float(sys.argv[2]), 1e-6)
print(f"{(b*8.0/d)/1e9:.6f}")
PY
)"
  local_cpu_busy="$(calc_cpu_busy "$local_cpu_before" "$local_cpu_after")"
  remote_cpu_busy="$(calc_cpu_busy "$remote_cpu_before" "$remote_cpu_after")"

  lrxb="$(echo "$local_drop_before" | awk '{print $1}')"; ltxb="$(echo "$local_drop_before" | awk '{print $2}')"
  lrxa="$(echo "$local_drop_after" | awk '{print $1}')"; ltxa="$(echo "$local_drop_after" | awk '{print $2}')"
  rxb="$(echo "$remote_drop_before" | awk '{print $1}')"; txb="$(echo "$remote_drop_before" | awk '{print $2}')"
  rxa="$(echo "$remote_drop_after" | awk '{print $1}')"; txa="$(echo "$remote_drop_after" | awk '{print $2}')"

  local result_json="$OUT_DIR/${RESULT_PREFIX}_${BENCH_NAME}_${mode_name}_${ACTIVE_GROUP}_${TS}.json"
  python3 - "$result_json" <<PY
import json
out = {
  "benchmark_name": "${BENCH_NAME}",
  "mode": "${mode_name}",
  "transfer_command": "${transfer_command}",
  "active_group": "${ACTIVE_GROUP}",
  "source_file": "${SRC_FILE}",
  "source_bytes": int(${SRC_BYTES}),
  "run_rc": int(${run_rc}),
  "duration_sec": float("${duration_sec}"),
  "dataplane_duration_sec": float("${dataplane_duration_sec}"),
  "throughput_gbps": float("${throughput_gbps}"),
  "cpu_busy_percent": {"local": float("${local_cpu_busy}"), "remote": float("${remote_cpu_busy}")},
  "packet_metrics": {
    "pcap_path": "${pcap_path}",
    "total_packets": int(${total_pkts}),
    "udp_4791_packets": int(${udp_pkts}),
    "tcp_retransmissions": int(${tcp_retrans})
  },
  "drop_metrics": {
    "local_rx_dropped_delta": int(${lrxa}) - int(${lrxb}),
    "local_tx_dropped_delta": int(${ltxa}) - int(${ltxb}),
    "remote_rx_dropped_delta": int(${rxa}) - int(${rxb}),
    "remote_tx_dropped_delta": int(${txa}) - int(${txb})
  }
}
with open("${result_json}", "w", encoding="utf-8") as f:
    json.dump(out, f, indent=2, ensure_ascii=False)
print(json.dumps(out, indent=2, ensure_ascii=False))
PY
  echo "$result_json" >> "$DETAIL_LIST_FILE"
  echo "[bench] mode_result_saved=${result_json}"
}

while IFS= read -r line; do
  [ -z "$line" ] && continue
  mode_name="${line%%|*}"
  transfer_command="${line#*|}"
  run_mode "$mode_name" "$transfer_command"
done <<< "$MODES_RAW"

python3 - "$SUMMARY_JSON" "$DETAIL_LIST_FILE" <<'PY'
import json, sys, pathlib
summary_path = pathlib.Path(sys.argv[1])
detail_list = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()
items = []
for p in detail_list:
    p = p.strip()
    if not p:
        continue
    items.append(json.loads(pathlib.Path(p).read_text(encoding="utf-8")))
summary = {
    "compare_count": len(items),
    "modes": items,
}
if len(items) >= 2:
    base = items[0]
    for other in items[1:]:
        key = f"{other['mode']}_vs_{base['mode']}"
        summary[key] = {
            "throughput_gbps_delta": other.get("throughput_gbps", 0.0) - base.get("throughput_gbps", 0.0),
            "duration_sec_delta": other.get("duration_sec", 0.0) - base.get("duration_sec", 0.0),
            "local_cpu_delta": other.get("cpu_busy_percent", {}).get("local", 0.0) - base.get("cpu_busy_percent", {}).get("local", 0.0),
            "remote_cpu_delta": other.get("cpu_busy_percent", {}).get("remote", 0.0) - base.get("cpu_busy_percent", {}).get("remote", 0.0)
        }
summary_path.write_text(json.dumps(summary, indent=2, ensure_ascii=False), encoding="utf-8")
print(json.dumps(summary, indent=2, ensure_ascii=False))
PY

echo "[bench] summary_saved=${SUMMARY_JSON}"
