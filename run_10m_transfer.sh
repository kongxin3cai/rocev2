#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ -x "${ROOT_DIR}/bin/fix-too-many-open-files.sh" ]; then
  "${ROOT_DIR}/bin/fix-too-many-open-files.sh" temp 65535 || true
fi

"${ROOT_DIR}/src/run_10m_transfer.sh" "$@" &
child_pid=$!

HZ="$(getconf CLK_TCK 2>/dev/null || echo 100)"
echo "Monitoring rdma_file_client/rdma_file_server CPU usage (100ms interval, send phase only)..."
echo "(instant % = jiffies delta / interval; ps %%cpu is lifetime average and often rounds to 0)"
send_phase_active=0
prev_ns=""
prev_client_ticks=""
prev_server_ticks=""
while kill -0 "${child_pid}" 2>/dev/null; do
  sample="$(
    ps -eo pid=,ppid=,args= | awk -v root="${child_pid}" '
      function jiffies_sum(p,    line, rest, a, n, f) {
        f = "/proc/" p "/stat"
        if ((getline line < f) <= 0) {
          close(f)
          return 0
        }
        close(f)
        if (match(line, /\)[[:space:]]/)) {
          rest = substr(line, RSTART + RLENGTH)
          n = split(rest, a)
          if (n >= 13) {
            return a[12] + a[13]
          }
        }
        return 0
      }
      {
        pid[NR] = $1
        ppid[$1] = $2
        line = $0
        sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "", line)
        args[$1] = line
      }
      function in_tree(node) {
        while (node != "" && node != 0) {
          if (node == root) {
            return 1
          }
          node = ppid[node]
        }
        return 0
      }
      END {
        client_ticks = 0
        client_cnt = 0
        server_ticks = 0
        server_cnt = 0
        for (i = 1; i <= NR; i++) {
          if (!in_tree(pid[i])) {
            continue
          }
          if (args[pid[i]] ~ /(^|[[:space:]\/])rdma_file_client([[:space:]]|$)/) {
            client_ticks += jiffies_sum(pid[i])
            client_cnt++
          } else if (args[pid[i]] ~ /(^|[[:space:]\/])rdma_file_server([[:space:]]|$)/) {
            server_ticks += jiffies_sum(pid[i])
            server_cnt++
          }
        }
        printf "%d %d %d %d", client_cnt, client_ticks, server_cnt, server_ticks
      }
    '
  )"
  timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
  now_ns="$(date +%s%N)"
  read -r client_count client_ticks server_count server_ticks <<< "${sample}"
  client_cpu="0.0"
  server_cpu="0.0"
  if [ -n "${prev_ns}" ] && [ -n "${prev_client_ticks}" ] && [ -n "${prev_server_ticks}" ]; then
    dt_ns=$((now_ns - prev_ns))
    if [ "${dt_ns}" -gt 0 ]; then
      # % of one CPU: 100 * delta_jiffies / (HZ * seconds)
      dc=$((client_ticks - prev_client_ticks))
      ds=$((server_ticks - prev_server_ticks))
      client_cpu="$(awk -v dc="${dc}" -v hz="${HZ}" -v ns="${dt_ns}" 'BEGIN {
        sec = ns / 1e9
        if (sec <= 0) { printf "0.0"; exit }
        printf "%.1f", 100.0 * dc / hz / sec
      }')"
      server_cpu="$(awk -v ds="${ds}" -v hz="${HZ}" -v ns="${dt_ns}" 'BEGIN {
        sec = ns / 1e9
        if (sec <= 0) { printf "0.0"; exit }
        printf "%.1f", 100.0 * ds / hz / sec
      }')"
    fi
  fi
  prev_ns="${now_ns}"
  prev_client_ticks="${client_ticks}"
  prev_server_ticks="${server_ticks}"

  if [ "${client_count}" -gt 0 ] || [ "${server_count}" -gt 0 ]; then
    if [ "${send_phase_active}" -eq 0 ]; then
      echo "[${timestamp}] send phase started"
      send_phase_active=1
    fi
    echo "[${timestamp}] client CPU: ${client_cpu}% | server CPU: ${server_cpu}%"
  elif [ "${send_phase_active}" -eq 1 ]; then
    echo "[${timestamp}] send phase finished"
    send_phase_active=0
  fi
  sleep 0.1
done

wait "${child_pid}"
