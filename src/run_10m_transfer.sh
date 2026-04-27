#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENT_DIR="${ROOT_DIR}/data/client"
SERVER_DIR="${ROOT_DIR}/data/server"
OUT_DIR="${ROOT_DIR}/output"
LOCK_FILE="/tmp/rdma_run_10m_transfer.lock"
DIAG_MODE=0
TRANSFER_TIMEOUT="${TRANSFER_TIMEOUT:-600}"

if [ "${1:-}" = "--diagnose" ]; then
  DIAG_MODE=1
  shift
fi

if [ "$#" -gt 0 ]; then
  echo "Usage: $0 [--diagnose]" >&2
  exit 1
fi

SRC_FILE="${CLIENT_DIR}/movie_10M.bin"
DST_FILE="${SERVER_DIR}/movie_10M.recv.bin"
PCAP_FILE="${OUT_DIR}/movie_10M.pcap"
SERVER_LOG="${OUT_DIR}/movie_10M_server.log"
CLIENT_LOG="${OUT_DIR}/movie_10M_client.log"
TCPDUMP_LOG="${OUT_DIR}/movie_10M_tcpdump.log"

NS1="ns1"
NS2="ns2"
VETH1="veth-ns1"
VETH2="veth-ns2"
TP=0
SP=0

STEP_START_TS=0
step_begin() {
  local idx="$1"
  local text="$2"
  echo "[${idx}/8] ${text}"
  STEP_START_TS="$(date +%s)"
}

step_end() {
  if [ "${DIAG_MODE}" -eq 1 ]; then
    local now
    now="$(date +%s)"
    echo "    duration: $((now - STEP_START_TS))s"
  fi
}

stop_process() {
  local pid="$1"
  local name="$2"
  local grace_secs="${3:-2}"
  local i

  kill -INT "${pid}" 2>/dev/null || true
  for i in $(seq 1 "${grace_secs}"); do
    if ! kill -0 "${pid}" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done

  kill -TERM "${pid}" 2>/dev/null || true
  sleep 1
  if kill -0 "${pid}" 2>/dev/null; then
    kill -KILL "${pid}" 2>/dev/null || true
  fi

  if [ "${DIAG_MODE}" -eq 1 ]; then
    echo "    ${name}: forced stop"
  fi
}

cleanup_background() {
  if [ "${SP}" -gt 0 ]; then
    stop_process "${SP}" "server"
    wait "${SP}" 2>/dev/null || true
    SP=0
  fi
  if [ "${TP}" -gt 0 ]; then
    stop_process "${TP}" "tcpdump"
    wait "${TP}" 2>/dev/null || true
    TP=0
  fi
}

mkdir -p "${CLIENT_DIR}" "${SERVER_DIR}" "${OUT_DIR}"

# Prevent concurrent runs from fighting over the same namespaces/interfaces.
# Use a lock directory + pid file to recover from stale locks.
if ! mkdir "${LOCK_FILE}" 2>/dev/null; then
  if [ -f "${LOCK_FILE}/pid" ] && kill -0 "$(cat "${LOCK_FILE}/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
    echo "another run_10m_transfer.sh is already running" >&2
    exit 1
  fi
  rm -rf "${LOCK_FILE}" 2>/dev/null || true
  if ! mkdir "${LOCK_FILE}" 2>/dev/null; then
    echo "another run_10m_transfer.sh is already running" >&2
    exit 1
  fi
fi
echo "$$" > "${LOCK_FILE}/pid"
trap 'cleanup_background; rm -rf "${LOCK_FILE}" 2>/dev/null || true' EXIT

if [ "${EUID}" -ne 0 ]; then
  echo "please run as root: sudo $0" >&2
  exit 1
fi

if [ "${DIAG_MODE}" -eq 1 ]; then
  echo "diagnose mode: enabled"
  echo "diagnose mode: force cleanup stale transfer processes"
  pkill -9 -f "${ROOT_DIR}/bin/rdma_file_server" 2>/dev/null || true
  pkill -9 -f "${ROOT_DIR}/bin/rdma_file_client" 2>/dev/null || true
  pkill -9 -x tcpdump 2>/dev/null || true
  ip netns del "${NS1}" 2>/dev/null || true
  ip netns del "${NS2}" 2>/dev/null || true
  ip link del "${VETH1}" 2>/dev/null || true
  rdma link del siw-ns1 2>/dev/null || true
  rdma link del siw-ns2 2>/dev/null || true
  rdma link del rxe-ns1 2>/dev/null || true
  rdma link del rxe-ns2 2>/dev/null || true
  rdma link del rxe-srv 2>/dev/null || true
  rdma link del rxe-cli 2>/dev/null || true
fi

if [ ! -x "${ROOT_DIR}/bin/rdma_file_server" ] || [ ! -x "${ROOT_DIR}/bin/rdma_file_client" ]; then
  make -C "${ROOT_DIR}"
fi

if [ ! -f "${SRC_FILE}" ]; then
  echo "creating 10M source file: ${SRC_FILE}"
  dd if=/dev/zero of="${SRC_FILE}" bs=1M count=10 status=none
fi

step_begin 1 "cleanup old processes"
pkill -9 rdma_file_server 2>/dev/null || true
pkill -9 rdma_file_client 2>/dev/null || true
pkill -9 tcpdump 2>/dev/null || true
step_end

step_begin 2 "cleanup old netns resources"
ip netns del "${NS1}" 2>/dev/null || true
ip netns del "${NS2}" 2>/dev/null || true
ip link del "${VETH1}" 2>/dev/null || true
rdma link del siw-ns1 2>/dev/null || true
rdma link del siw-ns2 2>/dev/null || true
rdma link del rxe-ns1 2>/dev/null || true
rdma link del rxe-ns2 2>/dev/null || true
rdma link del rxe-srv 2>/dev/null || true
rdma link del rxe-cli 2>/dev/null || true
step_end

step_begin 3 "create netns and veth"
modprobe siw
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

step_begin 4 "create RDMA links (prefer siw, fallback to rxe)"
RDMA_LINK1="siw-ns1"
RDMA_LINK2="siw-ns2"
if ip netns exec "${NS1}" rdma link add "${RDMA_LINK1}" type siw netdev "${VETH1}" \
  && ip netns exec "${NS2}" rdma link add "${RDMA_LINK2}" type siw netdev "${VETH2}"; then
  echo "using siw links"
else
  echo "siw link creation failed, fallback to rxe"
  rdma link del "${RDMA_LINK1}" 2>/dev/null || true
  rdma link del "${RDMA_LINK2}" 2>/dev/null || true
  RDMA_LINK1="rxe-ns1"
  RDMA_LINK2="rxe-ns2"
  ip netns exec "${NS1}" rdma link add "${RDMA_LINK1}" type rxe netdev "${VETH1}"
  ip netns exec "${NS2}" rdma link add "${RDMA_LINK2}" type rxe netdev "${VETH2}"
fi
step_end

step_begin 5 "prepare output files"
rm -f "${DST_FILE}" "${PCAP_FILE}" "${SERVER_LOG}" "${CLIENT_LOG}" "${TCPDUMP_LOG}"
step_end

step_begin 6 "start capture + server"
ip netns exec "${NS1}" tcpdump -i "${VETH1}" -nn -s0 -w "${PCAP_FILE}" tcp port 7471 >"${TCPDUMP_LOG}" 2>&1 &
TP=$!
sleep 1
stdbuf -oL -eL ip netns exec "${NS1}" "${ROOT_DIR}/bin/rdma_file_server" 10.10.1.1 "${DST_FILE}" 7471 >"${SERVER_LOG}" 2>&1 &
SP=$!
sleep 1
step_end

step_begin 7 "send 10M file"
if ! stdbuf -oL -eL timeout -s INT "${TRANSFER_TIMEOUT}s" ip netns exec "${NS2}" "${ROOT_DIR}/bin/rdma_file_client" 10.10.1.1 "${SRC_FILE}" 7471 10.10.1.2 >"${CLIENT_LOG}" 2>&1; then
  echo "send 10M file timed out or failed (timeout=${TRANSFER_TIMEOUT}s)" >&2
  exit 1
fi
step_end

step_begin 8 "finalize and report"
# The server may keep running after one transfer; stop it explicitly so finalize never hangs.
cleanup_background
step_end

echo "md5:"
md5sum "${SRC_FILE}" "${DST_FILE}"
echo "rdma_write_packets:"
tshark -r "${PCAP_FILE}" -Y "iwarp_rdma.opcode == 0" -T fields -e frame.number | wc -l
echo "done."
