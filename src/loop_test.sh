#!/usr/bin/env bash
set -euo pipefail

LOOPS="${1:-10}"
PORT="${2:-7471}"
HOST="${3:-}"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/output"
BIN_DIR="${ROOT_DIR}/bin"
SERVER_BIN="${BIN_DIR}/rdma_write_server"
CLIENT_BIN="${BIN_DIR}/rdma_write_client"

mkdir -p "${BIN_DIR}" "${OUT_DIR}"

if ! [[ "$LOOPS" =~ ^[0-9]+$ ]] || [ "$LOOPS" -lt 1 ]; then
  echo "invalid loop count: $LOOPS" >&2
  exit 1
fi

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
  echo "invalid port: $PORT" >&2
  exit 1
fi

echo "running local RDMA loop test: loops=$LOOPS port=$PORT"

if [ -z "$HOST" ]; then
  RDMA_NETDEV="$(rdma link show 2>/dev/null | sed -n 's/.*netdev \([^ ]*\).*/\1/p' | head -n1)"
  if [ -z "$RDMA_NETDEV" ]; then
    echo "no RDMA netdev found. Please configure RXE first." >&2
    exit 1
  fi

  HOST="$(ip -4 -o addr show dev "$RDMA_NETDEV" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
  if [ -z "$HOST" ]; then
    echo "no IPv4 found on RDMA netdev: $RDMA_NETDEV" >&2
    exit 1
  fi
fi

echo "using host=$HOST"

for i in $(seq 1 "$LOOPS"); do
  echo "[${i}/${LOOPS}] starting server"
  "${SERVER_BIN}" "$HOST" >"${OUT_DIR}/rdma_server_${i}.log" 2>&1 &
  server_pid=$!

  sleep 0.3

  set +e
  timeout 8s "${CLIENT_BIN}" "$HOST" "$PORT"
  client_rc=$?
  if [ "$client_rc" -ne 0 ]; then
    kill "$server_pid" 2>/dev/null || true
  fi
  wait "$server_pid"
  server_rc=$?
  set -e

  if [ "$client_rc" -ne 0 ] || [ "$server_rc" -ne 0 ]; then
    echo "loop ${i} failed: client_rc=${client_rc} server_rc=${server_rc}" >&2
    echo "server log:" >&2
    sed -n '1,120p' "${OUT_DIR}/rdma_server_${i}.log" >&2
    exit 1
  fi
done

echo "loop test passed: ${LOOPS}/${LOOPS}"
