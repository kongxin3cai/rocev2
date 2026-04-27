#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENT_DIR="${ROOT_DIR}/data/client"
SERVER_DIR="${ROOT_DIR}/data/server"
OUT_DIR="${ROOT_DIR}/output"
LOCK_FILE="/tmp/dpdk_softroce_1g_transfer.lock"
TRANSFER_TIMEOUT="${TRANSFER_TIMEOUT:-600}"

DPDK_SERVER_BIN="${ROOT_DIR}/dpdk/bin/dpdk_roce_file_server"
DPDK_CLIENT_BIN="${ROOT_DIR}/dpdk/bin/dpdk_roce_file_client"
DPDK_EAL_ARGS_SERVER="${DPDK_EAL_ARGS_SERVER:-}"
DPDK_EAL_ARGS_CLIENT="${DPDK_EAL_ARGS_CLIENT:-}"

SRC_FILE="${CLIENT_DIR}/movie_1g.bin"
DST_FILE="${SERVER_DIR}/movie_1g.dpdk.recv.bin"
PCAP_FILE="${OUT_DIR}/movie_1g_dpdk_softroce.pcap"
SERVER_LOG="${OUT_DIR}/movie_1g_dpdk_server.log"
CLIENT_LOG="${OUT_DIR}/movie_1g_dpdk_client.log"
TCPDUMP_LOG="${OUT_DIR}/movie_1g_dpdk_tcpdump.log"

NS1="ns1"
NS2="ns2"
VETH1="veth-ns1"
VETH2="veth-ns2"
STEP_START_TS_MS=0
STEP_TOTAL=7

ensure_root_or_reexec() {
  if [ "${EUID}" -eq 0 ]; then
    return 0
  fi

  if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    echo "auto re-exec with passwordless sudo ..."
    exec sudo -n -- "$0" "$@"
  fi

  cat >&2 <<EOF
root privilege is required.

passwordless sudo is not available in this shell, please run manually:
  sudo $0 $*
EOF
  exit 1
}

stop_process() {
  local pid="$1"
  kill -INT "${pid}" 2>/dev/null || true
  sleep 1
  kill -TERM "${pid}" 2>/dev/null || true
  sleep 1
  kill -KILL "${pid}" 2>/dev/null || true
}

step_begin() {
  local idx="$1"
  local text="$2"
  echo "[${idx}/${STEP_TOTAL}] ${text}"
  STEP_START_TS_MS="$(date +%s%3N)"
}

step_end() {
  local now_ms
  now_ms="$(date +%s%3N)"
  echo "    duration: $((now_ms - STEP_START_TS_MS))ms"
}

mkdir -p "${CLIENT_DIR}" "${SERVER_DIR}" "${OUT_DIR}"

if ! mkdir "${LOCK_FILE}" 2>/dev/null; then
  if [ -f "${LOCK_FILE}/pid" ] && kill -0 "$(cat "${LOCK_FILE}/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
    echo "another dpdk soft-roce transfer is already running" >&2
    exit 1
  fi
  rm -rf "${LOCK_FILE}" 2>/dev/null || true
  mkdir "${LOCK_FILE}"
fi
echo "$$" > "${LOCK_FILE}/pid"
trap 'rm -rf "${LOCK_FILE}" 2>/dev/null || true' EXIT

ensure_root_or_reexec "$@"

if [ ! -x "${DPDK_SERVER_BIN}" ] || [ ! -x "${DPDK_CLIENT_BIN}" ]; then
  if [ -f "${ROOT_DIR}/dpdk/Makefile" ]; then
    echo "dpdk binaries missing, building via dpdk/Makefile ..."
    make -C "${ROOT_DIR}/dpdk"
  fi
fi

if [ ! -x "${DPDK_SERVER_BIN}" ] || [ ! -x "${DPDK_CLIENT_BIN}" ]; then
  cat <<EOF
missing DPDK binaries:
  ${DPDK_SERVER_BIN}
  ${DPDK_CLIENT_BIN}

expected binary interface:
  server: dpdk_roce_file_server <bind_ip> <output_file> <port> [-- <dpdk eal args>]
  client: dpdk_roce_file_client <server_ip> <input_file> <port> <source_ip> [-- <dpdk eal args>]

set DPDK EAL args by env if needed:
  DPDK_EAL_ARGS_SERVER="..."
  DPDK_EAL_ARGS_CLIENT="..."
EOF
  exit 1
fi

if [ ! -f "${SRC_FILE}" ]; then
  echo "creating 1G source file: ${SRC_FILE}"
  dd if=/dev/zero of="${SRC_FILE}" bs=1M count=1024 status=none
fi

step_begin 1 "cleanup old processes/resources"
pkill -9 -f "${DPDK_SERVER_BIN}" 2>/dev/null || true
pkill -9 -f "${DPDK_CLIENT_BIN}" 2>/dev/null || true
pkill -9 tcpdump 2>/dev/null || true
ip netns del "${NS1}" 2>/dev/null || true
ip netns del "${NS2}" 2>/dev/null || true
ip link del "${VETH1}" 2>/dev/null || true
rdma link del rxe-ns1 2>/dev/null || true
rdma link del rxe-ns2 2>/dev/null || true
step_end

step_begin 2 "create netns + veth"
modprobe rdma_rxe
ip netns add "${NS1}"
ip netns add "${NS2}"
ip link add "${VETH1}" type veth peer name "${VETH2}"
ip link set "${VETH1}" netns "${NS1}"
ip link set "${VETH2}" netns "${NS2}"
ip -n "${NS1}" addr add 10.10.1.1/24 dev "${VETH1}"
ip -n "${NS2}" addr add 10.10.1.2/24 dev "${VETH2}"
ip -n "${NS1}" link set lo up
ip -n "${NS2}" link set lo up
ip -n "${NS1}" link set "${VETH1}" up
ip -n "${NS2}" link set "${VETH2}" up
step_end

step_begin 3 "create software RoCE links (RXE)"
ip netns exec "${NS1}" rdma link add rxe-ns1 type rxe netdev "${VETH1}"
ip netns exec "${NS2}" rdma link add rxe-ns2 type rxe netdev "${VETH2}"
step_end

step_begin 4 "prepare outputs"
rm -f "${DST_FILE}" "${PCAP_FILE}" "${SERVER_LOG}" "${CLIENT_LOG}" "${TCPDUMP_LOG}"
step_end

step_begin 5 "start capture + dpdk server"
ip netns exec "${NS1}" tcpdump -i "${VETH1}" -nn -s0 -w "${PCAP_FILE}" udp port 4791 >"${TCPDUMP_LOG}" 2>&1 &
TP=$!
sleep 1
ip netns exec "${NS1}" "${DPDK_SERVER_BIN}" 10.10.1.1 "${DST_FILE}" 4791 -- ${DPDK_EAL_ARGS_SERVER} >"${SERVER_LOG}" 2>&1 &
SP=$!
sleep 1
step_end

step_begin 6 "send 1G file with dpdk soft-roce client"
timeout -s INT "${TRANSFER_TIMEOUT}s" \
  ip netns exec "${NS2}" "${DPDK_CLIENT_BIN}" 10.10.1.1 "${SRC_FILE}" 4791 10.10.1.2 -- ${DPDK_EAL_ARGS_CLIENT} \
  >"${CLIENT_LOG}" 2>&1
step_end

step_begin 7 "finalize + report"
stop_process "${SP}"
wait "${SP}" 2>/dev/null || true
stop_process "${TP}"
wait "${TP}" 2>/dev/null || true
step_end

echo "md5:"
md5sum "${SRC_FILE}" "${DST_FILE}"
echo "roce_udp_packets:"
tshark -r "${PCAP_FILE}" -Y "udp.port == 4791" -T fields -e frame.number | wc -l
echo "done."
