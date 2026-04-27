#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${ROOT_DIR}/bin/rdma_file_client"

SERVER_IP="${SERVER_IP:-${1:-}}"
IN_FILE="${IN_FILE:-${2:-${ROOT_DIR}/data/client/input.bin}}"
PORT="${PORT:-${3:-4791}}"
CLIENT_IP="${CLIENT_IP:-${4:-}}"
BANDWIDTH_MBPS="${BANDWIDTH_MBPS:-${5:-0}}"
QP_COUNT="${QP_COUNT:-${6:-1}}"

if [ -z "${SERVER_IP}" ] || [ -z "${CLIENT_IP}" ]; then
  cat <<'EOF'
Usage:
  SERVER_IP=<server_ip> CLIENT_IP=<client_ip> [IN_FILE=/path/to/input] [PORT=4791] [BANDWIDTH_MBPS=0] [QP_COUNT=1] ./client.sh
or:
  ./client.sh <server_ip> [input_file] [port] <client_ip> [bandwidth_mbps] [qp_count]

Examples:
  SERVER_IP=192.168.1.10 CLIENT_IP=192.168.1.20 IN_FILE=/tmp/data.bin BANDWIDTH_MBPS=500 ./client.sh
  ./client.sh 192.168.1.10 /tmp/data.bin 4791 192.168.1.20 500 1
EOF
  exit 1
fi

mkdir -p "${ROOT_DIR}/data/client"

if [ ! -f "${IN_FILE}" ]; then
  echo "[client] input file not found: ${IN_FILE}" >&2
  exit 1
fi

if [ ! -x "${BIN}" ]; then
  echo "Building binaries..."
  make -C "${ROOT_DIR}"
fi

echo "[client] starting RoCEv2 file client"
echo "[client] server=${SERVER_IP}:${PORT}"
echo "[client] source_ip=${CLIENT_IP}"
echo "[client] input=${IN_FILE}"
echo "[client] bandwidth_mbps=${BANDWIDTH_MBPS}"
echo "[client] qp_count=${QP_COUNT}"
exec "${BIN}" "${SERVER_IP}" "${IN_FILE}" "${PORT}" "${CLIENT_IP}" "${BANDWIDTH_MBPS}" "${QP_COUNT}"
