#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${ROOT_DIR}/bin/dpdk_roce_file_client"

SERVER_IP="${SERVER_IP:-${1:-}}"
IN_FILE="${IN_FILE:-${2:-${ROOT_DIR}/data/client/input.bin}}"
PORT="${PORT:-${3:-4791}}"
CLIENT_IP="${CLIENT_IP:-${4:-}}"
BANDWIDTH_MBPS="${BANDWIDTH_MBPS:-${5:-0}}"
DPDK_PORT_ID="${DPDK_PORT_ID:-${6:-0}}"
DPDK_DST_MAC="${DPDK_DST_MAC:-${7:-}}"
DPDK_EAL_ARGS="${DPDK_EAL_ARGS:---no-huge -l 0-1 -n 4}"

if [ -z "${SERVER_IP}" ] || [ -z "${CLIENT_IP}" ] || [ -z "${DPDK_DST_MAC}" ]; then
  cat <<'EOF'
Usage:
  SERVER_IP=<server_ip> CLIENT_IP=<client_ip> DPDK_DST_MAC=<dst_mac> [IN_FILE=/path/to/input] [PORT=4791] [BANDWIDTH_MBPS=0] [DPDK_PORT_ID=0] ./client.sh
or:
  ./client.sh <server_ip> [input_file] [port] <client_ip> [bandwidth_mbps] [dpdk_port_id] <dpdk_dst_mac>

Example:
  SERVER_IP=192.168.1.243 CLIENT_IP=192.168.1.24 DPDK_DST_MAC=00:11:22:33:44:55 ./client.sh
EOF
  exit 1
fi

mkdir -p "${ROOT_DIR}/data/client"

if [ ! -f "${IN_FILE}" ]; then
  echo "[dpdk-client] input file not found: ${IN_FILE}" >&2
  exit 1
fi

if [ ! -x "${BIN}" ]; then
  echo "Building DPDK binaries..."
  make -C "${ROOT_DIR}"
fi

echo "[dpdk-client] starting RoCEv2 user-space client"
echo "[dpdk-client] server=${SERVER_IP}:${PORT}"
echo "[dpdk-client] source_ip=${CLIENT_IP}"
echo "[dpdk-client] input=${IN_FILE}"
echo "[dpdk-client] bandwidth_mbps=${BANDWIDTH_MBPS}"
echo "[dpdk-client] dpdk_port_id=${DPDK_PORT_ID}"
echo "[dpdk-client] dst_mac=${DPDK_DST_MAC}"
echo "[dpdk-client] eal='${DPDK_EAL_ARGS}'"

exec "${BIN}" ${DPDK_EAL_ARGS} -- "${SERVER_IP}" "${IN_FILE}" "${PORT}" "${CLIENT_IP}" "${BANDWIDTH_MBPS}" "${DPDK_PORT_ID}" "${DPDK_DST_MAC}"
