#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/auth_config.json}"
RUN_CONFIG_FILE="${RUN_CONFIG_FILE:-$ROOT_DIR/run_config.json}"
LOCK_DIR="${LOCK_DIR:-/tmp/rocev2_retransfer.lock}"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "missing config file: $CONFIG_FILE" >&2
  exit 1
fi
if [ ! -f "$RUN_CONFIG_FILE" ]; then
  echo "missing run config file: $RUN_CONFIG_FILE" >&2
  exit 1
fi

if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  if [ -f "${LOCK_DIR}/pid" ] && kill -0 "$(cat "${LOCK_DIR}/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
    echo "another transfer script is already running (pid=$(cat "${LOCK_DIR}/pid"))" >&2
    exit 1
  fi
  rm -rf "${LOCK_DIR}" 2>/dev/null || true
  if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
    echo "another transfer script is already running" >&2
    exit 1
  fi
fi
echo "$$" > "${LOCK_DIR}/pid"
trap 'rm -rf "${LOCK_DIR}" 2>/dev/null || true' EXIT

eval "$(
python3 - "$CONFIG_FILE" <<'PY'
import json
import shlex
import sys

cfg_path = sys.argv[1]
with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

local = cfg.get("local", {})
remote = cfg.get("remote", {})

def emit(name, value, default=""):
    if value is None:
        value = default
    print(f"{name}={shlex.quote(str(value))}")

emit("LOCAL_USER", local.get("username", ""))
emit("LOCAL_PASS", local.get("password", ""))
emit("REMOTE_HOST", remote.get("host", ""))
emit("REMOTE_USER", remote.get("username", ""))
emit("REMOTE_PASS", remote.get("password", ""))
emit("CLIENT_IP", local.get("client_ip", ""))
emit("REMOTE_DIR", remote.get("project_dir", "/home/steven_xu/rocev2_rxe"))
PY
)"

eval "$(
python3 - "$RUN_CONFIG_FILE" "$ROOT_DIR" <<'PY'
import json
import os
import shlex
import sys

cfg_path = sys.argv[1]
root_dir = sys.argv[2]
with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

active = cfg.get("active_group")
groups = cfg.get("groups", {})
if not active or active not in groups:
    raise SystemExit("invalid run_config.json: active_group not found in groups")

g = groups[active]
src_rel = g.get("src_file")
dst_rel = g.get("remote_out_file")
size_mb = g.get("size_mb_if_missing", 1024)

if not src_rel or not dst_rel:
    raise SystemExit("invalid run_config.json: src_file/remote_out_file required")

src_abs = src_rel if os.path.isabs(src_rel) else os.path.join(root_dir, src_rel)
print(f"ACTIVE_GROUP={shlex.quote(active)}")
print(f"SRC_FILE_FROM_GROUP={shlex.quote(src_abs)}")
print(f"REMOTE_OUT_REL={shlex.quote(dst_rel)}")
print(f"SRC_SIZE_MB_IF_MISSING={shlex.quote(str(size_mb))}")
PY
)"

if [ -z "${REMOTE_HOST}" ] || [ -z "${REMOTE_USER}" ] || [ -z "${REMOTE_PASS}" ] || [ -z "${CLIENT_IP}" ]; then
  echo "config missing required fields in $CONFIG_FILE" >&2
  exit 1
fi

SRC_FILE="${SRC_FILE:-$SRC_FILE_FROM_GROUP}"
REMOTE_OUT="${REMOTE_OUT:-$REMOTE_DIR/${REMOTE_OUT_REL#./}}"
PORT="${PORT:-4791}"
CHUNK="${CHUNK:-1048576}"
PCAP_DIR="${PCAP_DIR:-$ROOT_DIR/output}"
PCAP_FILE="${PCAP_FILE:-$PCAP_DIR/${ACTIVE_GROUP}_$(date +%Y%m%d_%H%M%S).pcap}"
PCAP_FILTER="${PCAP_FILTER:-host ${CLIENT_IP} and udp port 4791}"
REMOTE_PCAP="${REMOTE_PCAP:-$REMOTE_DIR/output/${ACTIVE_GROUP}_remote_${REMOTE_HOST//./_}.pcap}"
REMOTE_SERVER_PID_FILE="${REMOTE_SERVER_PID_FILE:-$REMOTE_DIR/output/retransfer_server.pid}"
REMOTE_TCPDUMP_PID_FILE="${REMOTE_TCPDUMP_PID_FILE:-$REMOTE_DIR/output/retransfer_tcpdump.pid}"
REMOTE_CTL="${REMOTE_CTL:-$REMOTE_DIR/bin/retransfer_remote_ctl.sh}"
SSH_RETRIES="${SSH_RETRIES:-2}"

if [ ! -x "$ROOT_DIR/.venv/bin/python" ]; then
  python3 -m venv "$ROOT_DIR/.venv"
  "$ROOT_DIR/.venv/bin/pip" install pexpect >/dev/null
fi

mkdir -p "$ROOT_DIR/data/client"
mkdir -p "$PCAP_DIR"
if [ ! -f "$SRC_FILE" ]; then
  mkdir -p "$(dirname "$SRC_FILE")"
  dd if=/dev/zero of="$SRC_FILE" bs=1M count="${SRC_SIZE_MB_IF_MISSING}" status=none
fi

echo "active_group=${ACTIVE_GROUP}"

ssh_run() {
  local remote_cmd="$1"
  "$ROOT_DIR/.venv/bin/python" - "$REMOTE_HOST" "$REMOTE_USER" "$REMOTE_PASS" "$remote_cmd" "$SSH_RETRIES" <<'PY'
import pexpect
import shlex
import sys
import time

host, user, password, cmd, retries = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
ssh_opts = (
    "-o StrictHostKeyChecking=no "
    "-o UserKnownHostsFile=/dev/null "
    "-o ConnectTimeout=8 "
    "-o ConnectionAttempts=1 "
    "-o PreferredAuthentications=password "
    "-o PubkeyAuthentication=no "
    "-o KbdInteractiveAuthentication=no "
    "-o NumberOfPasswordPrompts=1 "
    "-o ServerAliveInterval=5 "
    "-o ServerAliveCountMax=2"
)
full = f"ssh {ssh_opts} {shlex.quote(user)}@{shlex.quote(host)} {shlex.quote(cmd)}"

last_err = None
for i in range(retries):
    child = pexpect.spawn(full, encoding="utf-8", timeout=30)
    child.logfile_read = sys.stdout
    try:
        while True:
            idx = child.expect([
                r"(?i)password.*:",
                r"yes/no",
                r"Permission denied",
                r"Connection timed out|Operation timed out|banner exchange",
                pexpect.EOF,
                pexpect.TIMEOUT,
            ])
            if idx == 0:
                child.delaybeforesend = 0.1
                child.sendline(password)
            elif idx == 1:
                child.sendline("yes")
            elif idx == 2:
                last_err = "permission denied"
                break
            elif idx == 3:
                last_err = "ssh connect timeout/banner timeout"
                break
            elif idx == 4:
                child.close(force=False)
                rc = child.exitstatus if child.exitstatus is not None else child.signalstatus
                if rc == 0:
                    sys.exit(0)
                last_err = f"ssh exit={rc}"
                break
            else:
                last_err = "ssh timeout"
                break
    finally:
        if child.isalive():
            child.close(force=True)
    time.sleep(1 + i)

print(last_err or "ssh failed", file=sys.stderr)
sys.exit(1)
PY
}

scp_fetch() {
  local remote_path="$1"
  local local_path="$2"
  "$ROOT_DIR/.venv/bin/python" - "$REMOTE_HOST" "$REMOTE_USER" "$REMOTE_PASS" "$remote_path" "$local_path" "$SSH_RETRIES" <<'PY'
import pexpect
import shlex
import sys
import time

host, user, password, rpath, lpath, retries = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], int(sys.argv[6])
scp_opts = (
    "-o StrictHostKeyChecking=no "
    "-o UserKnownHostsFile=/dev/null "
    "-o ConnectTimeout=8 "
    "-o ConnectionAttempts=1 "
    "-o PreferredAuthentications=password "
    "-o PubkeyAuthentication=no "
    "-o KbdInteractiveAuthentication=no "
    "-o NumberOfPasswordPrompts=1 "
    "-o ServerAliveInterval=5 "
    "-o ServerAliveCountMax=2"
)
full = f"scp {scp_opts} {shlex.quote(user)}@{shlex.quote(host)}:{shlex.quote(rpath)} {shlex.quote(lpath)}"

last_err = None
for i in range(retries):
    child = pexpect.spawn(full, encoding="utf-8", timeout=60)
    child.logfile_read = sys.stdout
    try:
        while True:
            idx = child.expect([
                r"(?i)password.*:",
                r"yes/no",
                r"Permission denied",
                r"Connection timed out|Operation timed out|banner exchange",
                pexpect.EOF,
                pexpect.TIMEOUT,
            ])
            if idx == 0:
                child.delaybeforesend = 0.1
                child.sendline(password)
            elif idx == 1:
                child.sendline("yes")
            elif idx == 2:
                last_err = "permission denied"
                break
            elif idx == 3:
                last_err = "scp connect timeout/banner timeout"
                break
            elif idx == 4:
                child.close(force=False)
                rc = child.exitstatus if child.exitstatus is not None else child.signalstatus
                if rc == 0:
                    sys.exit(0)
                last_err = f"scp exit={rc}"
                break
            else:
                last_err = "scp timeout"
                break
    finally:
        if child.isalive():
            child.close(force=True)
    time.sleep(1 + i)

print(last_err or "scp failed", file=sys.stderr)
sys.exit(1)
PY
}

install_remote_ctl() {
  ssh_run "mkdir -p '${REMOTE_DIR}/bin' '${REMOTE_DIR}/output'"
  ssh_run "cat > '${REMOTE_CTL}' <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
action=\"\${1:-}\"
case \"\${action}\" in
  prepare)
    modprobe rdma_rxe
    rdma link show | grep -q 'netdev ens33' || rdma link add rxe0 type rxe netdev ens33
    # Clean stale server instances that may hold CM port 4791.
    pkill -f rdma_file_server 2>/dev/null || true
    sleep 1
    ;;
  stop_by_pidfile)
    pidfile=\"\${2:?pidfile required}\"
    if [ -f \"\${pidfile}\" ]; then
      pid=\"\$(cat \"\${pidfile}\" 2>/dev/null || true)\"
      if [ -n \"\${pid}\" ] && kill -0 \"\${pid}\" 2>/dev/null; then
        kill -INT \"\${pid}\" 2>/dev/null || true
      fi
      rm -f \"\${pidfile}\" 2>/dev/null || true
    fi
    ;;
  clean_files)
    rm -f \"\${2:-}\" \"\${3:-}\" 2>/dev/null || true
    ;;
  start_server)
    root_dir=\"\${2:?root_dir required}\"
    bind_ip=\"\${3:?bind_ip required}\"
    out_file=\"\${4:?out_file required}\"
    port=\"\${5:?port required}\"
    chunk=\"\${6:?chunk required}\"
    pid_file=\"\${7:?pid_file required}\"
    log_file=\"\${8:?log_file required}\"
    cd \"\${root_dir}\"
    nohup sh -c \"echo \\\$\$ > '\${pid_file}'; exec ./server.sh '\${bind_ip}' '\${out_file}' '\${port}' '\${chunk}'\" >\"\${log_file}\" 2>&1 </dev/null &
    ;;
  start_capture)
    pcap_file=\"\${2:?pcap_file required}\"
    filter_expr=\"\${3:?filter required}\"
    pid_file=\"\${4:?pid_file required}\"
    log_file=\"\${5:?log_file required}\"
    iface=\"\${6:-ens33}\"
    tcpdump_bin=\"\$(command -v tcpdump || true)\"
    if [ -z \"\${tcpdump_bin}\" ]; then
      for cand in /usr/sbin/tcpdump /sbin/tcpdump /usr/bin/tcpdump; do
        if [ -x \"\${cand}\" ]; then
          tcpdump_bin=\"\${cand}\"
          break
        fi
      done
    fi
    if [ -z \"\${tcpdump_bin}\" ]; then
      echo \"tcpdump not found\" >&2
      exit 3
    fi
    nohup sh -c \"echo \\\$\$ > '\${pid_file}'; exec '\${tcpdump_bin}' -i '\${iface}' -nn -s 0 -w '\${pcap_file}' \${filter_expr}\" >\"\${log_file}\" 2>&1 </dev/null &
    ;;
  state)
    pgrep -af '[r]dma_file_server' || true
    pgrep -af '[t]cpdump' || true
    sed -n '1,20p' /tmp/retransfer_server.log 2>/dev/null || true
    ;;
  *)
    echo \"unknown action: \${action}\" >&2
    exit 2
    ;;
esac
EOF
chmod +x '${REMOTE_CTL}'"
}

echo "[0/5] baseline network checks (no internet config change)"
LOCAL_DEFAULT_ROUTE_BEFORE="$(ip route show default || true)"
if [ -z "${LOCAL_DEFAULT_ROUTE_BEFORE}" ]; then
  echo "local default route missing; abort to avoid risky state" >&2
  exit 1
fi

if ! ping -c 1 -W 1 "${REMOTE_HOST}" >/dev/null 2>&1; then
  echo "remote host not reachable by ping before run; abort" >&2
  exit 1
fi

echo "[1/5] prepare remote rxe + server"
REMOTE_DEFAULT_ROUTE_BEFORE="$(ssh_run "ip route show default || true")"
if [ -z "${REMOTE_DEFAULT_ROUTE_BEFORE}" ]; then
  echo "remote default route missing or unreadable; abort" >&2
  exit 1
fi
REMOTE_NET_STATE_BEFORE="$(ssh_run "ip -4 -o addr show scope global | sed -E 's/ valid_lft [^ ]+//g; s/ preferred_lft [^ ]+//g'; echo '---'; sha256sum /etc/resolv.conf 2>/dev/null || true; echo '---'; ip route get 223.5.5.5 | sed -n '1p'")"

install_remote_ctl
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' prepare"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' stop_by_pidfile '${REMOTE_SERVER_PID_FILE}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' stop_by_pidfile '${REMOTE_TCPDUMP_PID_FILE}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' clean_files '${REMOTE_OUT}' '${REMOTE_PCAP}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' start_server '${REMOTE_DIR}' '${REMOTE_HOST}' '${REMOTE_OUT}' '${PORT}' '${CHUNK}' '${REMOTE_SERVER_PID_FILE}' '/tmp/retransfer_server.log'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' start_capture '${REMOTE_PCAP}' '${PCAP_FILTER}' '${REMOTE_TCPDUMP_PID_FILE}' '/tmp/retransfer_tcpdump.log' 'ens33'"
ssh_run "sleep 1; echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' state"

echo "[2/5] run local client transfer (group=${ACTIVE_GROUP})"
echo "dataplane_start_ns=$(date +%s%N)"
timeout -s INT 600s env SERVER_IP="$REMOTE_HOST" CLIENT_IP="$CLIENT_IP" IN_FILE="$SRC_FILE" "$ROOT_DIR/client.sh"
echo "dataplane_end_ns=$(date +%s%N)"

echo "[3/5] fetch remote pcap"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' stop_by_pidfile '${REMOTE_TCPDUMP_PID_FILE}'; ls -lh '${REMOTE_PCAP}'"
scp_fetch "${REMOTE_PCAP}" "${PCAP_FILE}"
echo "pcap_saved=${PCAP_FILE}"
echo "pcap_size=$(stat -c '%s' "${PCAP_FILE}")"

echo "[4/5] verify local checksum"
LOCAL_MD5="$(md5sum "$SRC_FILE" | awk '{print $1}')"
LOCAL_SIZE="$(stat -c '%s' "$SRC_FILE")"
echo "local_size=${LOCAL_SIZE}"
echo "local_md5=${LOCAL_MD5}"

echo "[5/5] verify remote checksum"
ssh_run "stat -c '%s' ${REMOTE_OUT}; md5sum ${REMOTE_OUT}"

LOCAL_DEFAULT_ROUTE_AFTER="$(ip route show default || true)"
REMOTE_DEFAULT_ROUTE_AFTER="$(ssh_run "ip route show default || true")"
REMOTE_NET_STATE_AFTER="$(ssh_run "ip -4 -o addr show scope global | sed -E 's/ valid_lft [^ ]+//g; s/ preferred_lft [^ ]+//g'; echo '---'; sha256sum /etc/resolv.conf 2>/dev/null || true; echo '---'; ip route get 223.5.5.5 | sed -n '1p'")"

if [ "${LOCAL_DEFAULT_ROUTE_BEFORE}" != "${LOCAL_DEFAULT_ROUTE_AFTER}" ]; then
  echo "local default route changed unexpectedly" >&2
  echo "before: ${LOCAL_DEFAULT_ROUTE_BEFORE}" >&2
  echo "after : ${LOCAL_DEFAULT_ROUTE_AFTER}" >&2
  exit 1
fi

if [ "${REMOTE_DEFAULT_ROUTE_BEFORE}" != "${REMOTE_DEFAULT_ROUTE_AFTER}" ]; then
  echo "remote default route changed unexpectedly" >&2
  echo "before: ${REMOTE_DEFAULT_ROUTE_BEFORE}" >&2
  echo "after : ${REMOTE_DEFAULT_ROUTE_AFTER}" >&2
  exit 1
fi

if [ "${REMOTE_NET_STATE_BEFORE}" != "${REMOTE_NET_STATE_AFTER}" ]; then
  echo "remote network state changed unexpectedly (IP/DNS/egress path)" >&2
  echo "before:" >&2
  echo "${REMOTE_NET_STATE_BEFORE}" >&2
  echo "after :" >&2
  echo "${REMOTE_NET_STATE_AFTER}" >&2
  exit 1
fi

if ! ping -c 1 -W 1 "${REMOTE_HOST}" >/dev/null 2>&1; then
  echo "remote host ping failed after run; abort" >&2
  exit 1
fi

echo "network_integrity=ok (remote IP/DNS/route unchanged)"
