#!/usr/bin/env bash
set -euo pipefail

# Fix "Too many open files in system" on Linux.
# - check: show current limits and top fd users
# - temp:  suggest/apply session-level ulimit increase
# - persist: write system config files and apply sysctl (requires sudo)

MODE="${1:-check}"
TARGET_LIMIT="${2:-65535}"

if ! [[ "${TARGET_LIMIT}" =~ ^[0-9]+$ ]]; then
  echo "Error: TARGET_LIMIT must be a number."
  echo "Usage: $0 [check|temp|persist] [target_limit]"
  exit 1
fi

has_cmd() { command -v "$1" >/dev/null 2>&1; }

print_header() {
  echo "========================================"
  echo "$1"
  echo "========================================"
}

check_current() {
  print_header "Current file descriptor limits"
  echo "Per-shell soft limit (ulimit -Sn): $(ulimit -Sn)"
  echo "Per-shell hard limit (ulimit -Hn): $(ulimit -Hn)"
  if has_cmd sysctl; then
    echo "System max file handles (fs.file-max): $(sysctl -n fs.file-max 2>/dev/null || echo unknown)"
  fi
  echo

  if has_cmd lsof; then
    print_header "Top processes by open file count"
    lsof -n 2>/dev/null | awk 'NR>1 {print $2}' | sort | uniq -c | sort -nr | head -20
    echo
    echo "(Columns: open_fd_count PID)"
  else
    echo "Tip: install lsof to inspect which process opens too many files."
  fi
}

apply_temp() {
  print_header "Temporary fix (current shell only)"
  current_soft="$(ulimit -Sn)"
  current_hard="$(ulimit -Hn)"

  echo "Current soft: ${current_soft}, hard: ${current_hard}, target: ${TARGET_LIMIT}"
  if [ "${TARGET_LIMIT}" -gt "${current_hard}" ]; then
    echo "Target exceeds hard limit. You can only set <= ${current_hard} in this shell."
    echo "Run with a lower target, or use '$0 persist ${TARGET_LIMIT}' with sudo."
    exit 1
  fi

  ulimit -n "${TARGET_LIMIT}"
  echo "Applied: ulimit -n ${TARGET_LIMIT}"
  echo "Now soft limit is: $(ulimit -Sn)"
}

apply_persist() {
  print_header "Persistent fix (system-level)"
  if [ "${EUID}" -ne 0 ]; then
    echo "This mode needs root."
    echo "Run: sudo $0 persist ${TARGET_LIMIT}"
    exit 1
  fi

  limits_file="/etc/security/limits.d/99-open-files.conf"
  sysctl_file="/etc/sysctl.d/99-file-max.conf"

  cat > "${limits_file}" <<EOF
* soft nofile ${TARGET_LIMIT}
* hard nofile ${TARGET_LIMIT}
root soft nofile ${TARGET_LIMIT}
root hard nofile ${TARGET_LIMIT}
EOF

  cat > "${sysctl_file}" <<EOF
fs.file-max = 2097152
EOF

  sysctl --system >/dev/null

  echo "Written: ${limits_file}"
  echo "Written: ${sysctl_file}"
  echo "Applied: sysctl --system"
  echo
  echo "Important:"
  echo "- Re-login (or reboot) to make PAM limits effective for user sessions."
  echo "- For systemd services, also set LimitNOFILE in unit files if needed."
}

case "${MODE}" in
  check)
    check_current
    ;;
  temp)
    check_current
    echo
    apply_temp
    ;;
  persist)
    check_current
    echo
    apply_persist
    ;;
  *)
    echo "Usage: $0 [check|temp|persist] [target_limit]"
    echo "Examples:"
    echo "  $0 check"
    echo "  $0 temp 65535"
    echo "  sudo $0 persist 65535"
    exit 1
    ;;
esac
