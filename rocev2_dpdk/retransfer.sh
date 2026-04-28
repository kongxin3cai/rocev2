#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/auth_config.json}"
RUN_CONFIG_FILE="${RUN_CONFIG_FILE:-$ROOT_DIR/run_config.json}"
LOCK_DIR="${LOCK_DIR:-/tmp/rocev2_dpdk_retransfer.lock}"

if [ ! -f "$CONFIG_FILE" ] || [ ! -f "$RUN_CONFIG_FILE" ]; then
  echo "missing auth_config.json or run_config.json" >&2
  exit 1
fi

if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  if [ -f "${LOCK_DIR}/pid" ] && kill -0 "$(cat "${LOCK_DIR}/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
    echo "another dpdk transfer is already running (pid=$(cat "${LOCK_DIR}/pid"))" >&2
    exit 1
  fi
  rm -rf "${LOCK_DIR}" 2>/dev/null || true
  mkdir "${LOCK_DIR}" 2>/dev/null || { echo "another dpdk transfer is already running" >&2; exit 1; }
fi
echo "$$" > "${LOCK_DIR}/pid"
trap 'rm -rf "${LOCK_DIR}" 2>/dev/null || true' EXIT

if [ ! -x "$ROOT_DIR/.venv/bin/python" ]; then
  python3 -m venv "$ROOT_DIR/.venv"
  "$ROOT_DIR/.venv/bin/pip" install pexpect >/dev/null
fi

eval "$(
python3 - "$CONFIG_FILE" "$RUN_CONFIG_FILE" "$ROOT_DIR" <<'PY'
import json, os, shlex, sys
auth_p, run_p, root = sys.argv[1:]
auth = json.load(open(auth_p, "r", encoding="utf-8"))
run = json.load(open(run_p, "r", encoding="utf-8"))
active = run["active_group"]
grp = run["groups"][active]
src = grp["src_file"]
dst_rel = grp["remote_out_file"]
if not os.path.isabs(src):
    src = os.path.join(root, src)
print(f"ACTIVE_GROUP={shlex.quote(active)}")
print(f"SRC_FILE={shlex.quote(src)}")
print(f"SRC_SIZE_MB={shlex.quote(str(grp.get('size_mb_if_missing', 10)))}")
print(f"REMOTE_OUT={shlex.quote(os.path.join(auth['remote']['project_dir'], dst_rel))}")
print(f"REMOTE_HOST={shlex.quote(str(auth['remote']['host']))}")
print(f"REMOTE_USER={shlex.quote(str(auth['remote']['username']))}")
print(f"REMOTE_PASS={shlex.quote(str(auth['remote']['password']))}")
print(f"REMOTE_DIR={shlex.quote(str(auth['remote']['project_dir']))}")
print(f"CLIENT_IP={shlex.quote(str(auth['local']['client_ip']))}")
print(f"DPDK_DST_MAC={shlex.quote(str(auth['local'].get('dpdk_dst_mac','')))}")
PY
)"

PORT="${PORT:-4791}"
PCAP_DIR="${PCAP_DIR:-$ROOT_DIR/output}"
PCAP_FILE="${PCAP_FILE:-$PCAP_DIR/${ACTIVE_GROUP}_dpdk_$(date +%Y%m%d_%H%M%S).pcap}"
PCAP_FILTER="${PCAP_FILTER:-host ${CLIENT_IP} and udp port ${PORT}}"
REMOTE_PCAP="${REMOTE_PCAP:-$REMOTE_DIR/output/${ACTIVE_GROUP}_dpdk_remote_${REMOTE_HOST//./_}.pcap}"
REMOTE_SERVER_PID_FILE="${REMOTE_SERVER_PID_FILE:-$REMOTE_DIR/output/retransfer_dpdk_server.pid}"
REMOTE_TCPDUMP_PID_FILE="${REMOTE_TCPDUMP_PID_FILE:-$REMOTE_DIR/output/retransfer_dpdk_tcpdump.pid}"
REMOTE_CTL="${REMOTE_CTL:-$REMOTE_DIR/bin/retransfer_dpdk_remote_ctl.sh}"
SSH_RETRIES="${SSH_RETRIES:-2}"
LOCAL_IFACE="${LOCAL_IFACE:-$(ip route get "${REMOTE_HOST}" | awk '/ dev / {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')}"
REMOTE_IFACE="${REMOTE_IFACE:-ens33}"
DPDK_REMOTE_PREFIX="${DPDK_REMOTE_PREFIX:-/home/steven_xu/rdma/dpdk-afpkt-install}"
DPDK_REMOTE_AF_PACKET_DRIVER="${DPDK_REMOTE_AF_PACKET_DRIVER:-${DPDK_REMOTE_PREFIX}/lib64/librte_net_af_packet.so}"

if [ -z "${DPDK_DST_MAC}" ]; then
  echo "missing local.dpdk_dst_mac in ${CONFIG_FILE}" >&2
  exit 1
fi

mkdir -p "$ROOT_DIR/data/client" "$PCAP_DIR"
if [ ! -f "$SRC_FILE" ]; then
  mkdir -p "$(dirname "$SRC_FILE")"
  dd if=/dev/zero of="$SRC_FILE" bs=1M count="${SRC_SIZE_MB}" status=none
fi

ssh_run() {
  local remote_cmd="$1"
  "$ROOT_DIR/.venv/bin/python" - "$REMOTE_HOST" "$REMOTE_USER" "$REMOTE_PASS" "$remote_cmd" "$SSH_RETRIES" <<'PY'
import pexpect, shlex, sys, time
h,u,p,cmd,retries = sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4],int(sys.argv[5])
full = ("ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
        "-o ConnectTimeout=8 -o ConnectionAttempts=1 "
        "-o PreferredAuthentications=password -o PubkeyAuthentication=no "
        f"{shlex.quote(u)}@{shlex.quote(h)} {shlex.quote(cmd)}")
last = "ssh failed"
for i in range(retries):
    c = pexpect.spawn(full, encoding="utf-8", timeout=30)
    try:
        while True:
            idx = c.expect([r"(?i)password.*:", r"yes/no", pexpect.EOF, pexpect.TIMEOUT])
            if idx == 0:
                c.sendline(p)
            elif idx == 1:
                c.sendline("yes")
            elif idx == 2:
                c.close(force=False)
                rc = c.exitstatus if c.exitstatus is not None else 1
                if rc == 0:
                    sys.exit(0)
                last = f"ssh exit={rc}"
                break
            else:
                last = "ssh timeout"
                break
    finally:
        if c.isalive():
            c.close(force=True)
    time.sleep(1 + i)
print(last, file=sys.stderr)
sys.exit(1)
PY
}

scp_fetch() {
  local remote_path="$1"
  local local_path="$2"
  "$ROOT_DIR/.venv/bin/python" - "$REMOTE_HOST" "$REMOTE_USER" "$REMOTE_PASS" "$remote_path" "$local_path" "$SSH_RETRIES" <<'PY'
import pexpect, shlex, sys, time
h,u,p,rpath,lpath,retries = sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4],sys.argv[5],int(sys.argv[6])
full = ("scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
        "-o ConnectTimeout=8 -o ConnectionAttempts=1 "
        "-o PreferredAuthentications=password -o PubkeyAuthentication=no "
        f"{shlex.quote(u)}@{shlex.quote(h)}:{shlex.quote(rpath)} {shlex.quote(lpath)}")
last = "scp failed"
for i in range(retries):
    c = pexpect.spawn(full, encoding="utf-8", timeout=90)
    try:
        while True:
            idx = c.expect([r"(?i)password.*:", r"yes/no", pexpect.EOF, pexpect.TIMEOUT])
            if idx == 0:
                c.sendline(p)
            elif idx == 1:
                c.sendline("yes")
            elif idx == 2:
                c.close(force=False)
                rc = c.exitstatus if c.exitstatus is not None else 1
                if rc == 0:
                    sys.exit(0)
                last = f"scp exit={rc}"
                break
            else:
                last = "scp timeout"
                break
    finally:
        if c.isalive():
            c.close(force=True)
    time.sleep(1 + i)
print(last, file=sys.stderr)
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
  stop_by_pidfile)
    pidfile=\"\${2:?pidfile required}\"
    if [ -f \"\${pidfile}\" ]; then
      pid=\"\$(cat \"\${pidfile}\" 2>/dev/null || true)\"
      [ -n \"\${pid}\" ] && kill -0 \"\${pid}\" 2>/dev/null && kill -INT \"\${pid}\" 2>/dev/null || true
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
    pid_file=\"\${6:?pid_file required}\"
    log_file=\"\${7:?log_file required}\"
    iface=\"\${8:?iface required}\"
    cd \"\${root_dir}\"
    nohup sh -c \"echo \\\$\$ > '\${pid_file}'; LD_LIBRARY_PATH='${DPDK_REMOTE_PREFIX}/lib64:\${LD_LIBRARY_PATH:-}' DPDK_EAL_ARGS='--no-huge --no-pci -d ${DPDK_REMOTE_AF_PACKET_DRIVER} --vdev=eth_af_packet0,iface=\${iface} -l 0-1 -n 4' exec ./server.sh '\${bind_ip}' '\${out_file}' '\${port}' 1500\" >\"\${log_file}\" 2>&1 </dev/null &
    ;;
  start_capture)
    pcap_file=\"\${2:?pcap_file required}\"
    filter_expr=\"\${3:?filter required}\"
    pid_file=\"\${4:?pid_file required}\"
    log_file=\"\${5:?log_file required}\"
    iface=\"\${6:-ens33}\"
    tcpdump_bin=\"\$(command -v tcpdump || true)\"
    [ -z \"\${tcpdump_bin}\" ] && tcpdump_bin=/sbin/tcpdump
    nohup sh -c \"echo \\\$\$ > '\${pid_file}'; exec '\${tcpdump_bin}' -i '\${iface}' -nn -s 0 -w '\${pcap_file}' \${filter_expr}\" >\"\${log_file}\" 2>&1 </dev/null &
    ;;
  state)
    pgrep -af '[d]pdk_roce_file_server' || true
    pgrep -af '[t]cpdump' || true
    ;;
  *)
    echo \"unknown action: \${action}\" >&2
    exit 2
    ;;
esac
EOF
chmod +x '${REMOTE_CTL}'"
}

echo "active_group=${ACTIVE_GROUP}"
echo "[0/5] baseline network checks"
LOCAL_DEFAULT_ROUTE_BEFORE="$(ip route show default || true)"
[ -z "$LOCAL_DEFAULT_ROUTE_BEFORE" ] && { echo "local default route missing" >&2; exit 1; }
ping -c 1 -W 1 "$REMOTE_HOST" >/dev/null
REMOTE_DEFAULT_ROUTE_BEFORE="$(ssh_run "ip route show default || true")"
REMOTE_NET_STATE_BEFORE="$(ssh_run "ip -4 -o addr show scope global | sed -E 's/ valid_lft [^ ]+//g; s/ preferred_lft [^ ]+//g'; echo '---'; sha256sum /etc/resolv.conf 2>/dev/null || true; echo '---'; ip route get 223.5.5.5 | sed -n '1p'")"
if [ -z "${LOCAL_IFACE}" ] || [ -z "${REMOTE_IFACE}" ]; then
  echo "failed to resolve local/remote egress interfaces for af_packet mode" >&2
  exit 1
fi

echo "[1/5] prepare remote dpdk server + capture"
install_remote_ctl
ssh_run "echo '${REMOTE_PASS}' | sudo -S pkill -f '[d]pdk_roce_file_server' || true"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' stop_by_pidfile '${REMOTE_SERVER_PID_FILE}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' stop_by_pidfile '${REMOTE_TCPDUMP_PID_FILE}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' clean_files '${REMOTE_OUT}' '${REMOTE_PCAP}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' start_server '${REMOTE_DIR}' '${REMOTE_HOST}' '${REMOTE_OUT}' '${PORT}' '${REMOTE_SERVER_PID_FILE}' '/tmp/retransfer_dpdk_server.log' '${REMOTE_IFACE}'"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' start_capture '${REMOTE_PCAP}' '${PCAP_FILTER}' '${REMOTE_TCPDUMP_PID_FILE}' '/tmp/retransfer_dpdk_tcpdump.log' 'ens33'"
ssh_run "sleep 1; echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' state"

echo "[2/5] run local dpdk client transfer (group=${ACTIVE_GROUP})"
echo "dataplane_start_ns=$(date +%s%N)"
SERVER_IP="$REMOTE_HOST" CLIENT_IP="$CLIENT_IP" IN_FILE="$SRC_FILE" PORT="$PORT" \
  DPDK_PORT_ID="${DPDK_PORT_ID:-0}" DPDK_DST_MAC="${DPDK_DST_MAC}" \
  DPDK_EAL_ARGS="${DPDK_EAL_ARGS:---no-huge --no-pci --vdev=eth_af_packet0,iface=${LOCAL_IFACE} -l 0-1 -n 4}" "$ROOT_DIR/client.sh"
echo "dataplane_end_ns=$(date +%s%N)"

echo "[3/5] fetch remote pcap"
ssh_run "echo '${REMOTE_PASS}' | sudo -S '${REMOTE_CTL}' stop_by_pidfile '${REMOTE_TCPDUMP_PID_FILE}'; ls -lh '${REMOTE_PCAP}'"
scp_fetch "${REMOTE_PCAP}" "${PCAP_FILE}"
echo "pcap_saved=${PCAP_FILE}"
echo "pcap_size=$(stat -c '%s' "${PCAP_FILE}")"

echo "[4/5] verify local checksum"
LOCAL_SIZE="$(stat -c '%s' "$SRC_FILE")"
LOCAL_MD5="$(md5sum "$SRC_FILE" | awk '{print $1}')"
echo "local_size=${LOCAL_SIZE}"
echo "local_md5=${LOCAL_MD5}"

echo "[5/5] verify remote checksum"
REMOTE_VERIFY_COPY="${PCAP_DIR}/${ACTIVE_GROUP}_remote_verify_$(date +%Y%m%d_%H%M%S).bin"
scp_fetch "${REMOTE_OUT}" "${REMOTE_VERIFY_COPY}"
REMOTE_SIZE="$(stat -c '%s' "${REMOTE_VERIFY_COPY}")"
REMOTE_MD5="$(md5sum "${REMOTE_VERIFY_COPY}" | awk '{print $1}')"
echo "remote_size=${REMOTE_SIZE}"
echo "remote_md5=${REMOTE_MD5}"
if [ "${REMOTE_SIZE}" != "${LOCAL_SIZE}" ] || [ "${REMOTE_MD5}" != "${LOCAL_MD5}" ]; then
  echo "transfer verification failed: local and remote file mismatch" >&2
  exit 1
fi

LOCAL_DEFAULT_ROUTE_AFTER="$(ip route show default || true)"
REMOTE_DEFAULT_ROUTE_AFTER="$(ssh_run "ip route show default || true")"
REMOTE_NET_STATE_AFTER="$(ssh_run "ip -4 -o addr show scope global | sed -E 's/ valid_lft [^ ]+//g; s/ preferred_lft [^ ]+//g'; echo '---'; sha256sum /etc/resolv.conf 2>/dev/null || true; echo '---'; ip route get 223.5.5.5 | sed -n '1p'")"

[ "$LOCAL_DEFAULT_ROUTE_BEFORE" = "$LOCAL_DEFAULT_ROUTE_AFTER" ] || { echo "local default route changed unexpectedly" >&2; exit 1; }
[ "$REMOTE_DEFAULT_ROUTE_BEFORE" = "$REMOTE_DEFAULT_ROUTE_AFTER" ] || { echo "remote default route changed unexpectedly" >&2; exit 1; }
[ "$REMOTE_NET_STATE_BEFORE" = "$REMOTE_NET_STATE_AFTER" ] || { echo "remote network state changed unexpectedly (IP/DNS/egress path)" >&2; exit 1; }
ping -c 1 -W 1 "$REMOTE_HOST" >/dev/null || { echo "remote host ping failed after run" >&2; exit 1; }
echo "network_integrity=ok (remote IP/DNS/route unchanged)"
