#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${ROOT_DIR}/bin/rdma_file_server"

SERVER_IP="${SERVER_IP:-${1:-}}"
OUT_FILE="${OUT_FILE:-${2:-${ROOT_DIR}/data/server/received.bin}}"
PORT="${PORT:-${3:-4791}}"
MTU="${MTU:-${4:-1500}}"

if [ -z "${SERVER_IP}" ]; then
  cat <<'EOF'
Usage:
  SERVER_IP=<server_ip> [OUT_FILE=/path/to/output] [PORT=4791] [MTU=1500] ./server.sh
or:
  ./server.sh <server_ip> [output_file] [port] [mtu]

Example:
  SERVER_IP=192.168.1.10 OUT_FILE=/tmp/recv.bin MTU=1500 ./server.sh
EOF
  exit 1
fi

mkdir -p "${ROOT_DIR}/data/server"

if [ ! -x "${BIN}" ]; then
  echo "Building binaries..."
  make -C "${ROOT_DIR}"
fi

echo "[server] starting RoCEv2 file server"
echo "[server] bind=${SERVER_IP}:${PORT}"
echo "[server] output=${OUT_FILE}"
echo "[server] mtu=${MTU}"
exec "${BIN}" "${SERVER_IP}" "${OUT_FILE}" "${PORT}" "${MTU}"
