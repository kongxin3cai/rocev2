#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${ROOT_DIR}/bin/dpdk_roce_file_server"

SERVER_IP="${SERVER_IP:-${1:-}}"
OUT_FILE="${OUT_FILE:-${2:-${ROOT_DIR}/data/server/received.bin}}"
PORT="${PORT:-${3:-4791}}"
MTU="${MTU:-${4:-1500}}"
DPDK_PORT_ID="${DPDK_PORT_ID:-${5:-0}}"
DPDK_EAL_ARGS="${DPDK_EAL_ARGS:---no-huge -l 0-1 -n 4}"

if [ -z "${SERVER_IP}" ]; then
  cat <<'EOF'
Usage:
  SERVER_IP=<server_ip> [OUT_FILE=/path/to/output] [PORT=4791] [MTU=1500] [DPDK_PORT_ID=0] ./server.sh
or:
  ./server.sh <server_ip> [output_file] [port] [mtu] [dpdk_port_id]

Example:
  SERVER_IP=192.168.1.243 DPDK_PORT_ID=0 ./server.sh
EOF
  exit 1
fi

mkdir -p "${ROOT_DIR}/data/server"

if [ ! -x "${BIN}" ]; then
  echo "Building DPDK binaries..."
  make -C "${ROOT_DIR}"
fi

echo "[dpdk-server] starting RoCEv2 user-space server"
echo "[dpdk-server] bind=${SERVER_IP}:${PORT}"
echo "[dpdk-server] output=${OUT_FILE}"
echo "[dpdk-server] mtu=${MTU}"
echo "[dpdk-server] dpdk_port_id=${DPDK_PORT_ID}"
echo "[dpdk-server] eal='${DPDK_EAL_ARGS}'"

exec "${BIN}" ${DPDK_EAL_ARGS} -- "${SERVER_IP}" "${OUT_FILE}" "${PORT}" "${MTU}" "${DPDK_PORT_ID}"
