#!/usr/bin/env bash
# ==============================================================================
# game-ops Vert.x / Netty Linux 内核与文件描述符优化脚本
# 需以 root 权限执行（例如 sudo /server/bin/tools/optimize_system.sh）
#
# @author shuyongqiang
# ==============================================================================

set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "[ERROR] 请使用 root 或 sudo 权限运行本脚本" >&2
    exit 1
fi

SYSCTL_FILE="/etc/sysctl.d/99-game-vertx.conf"
LIMITS_FILE="/etc/security/limits.d/99-game-vertx.conf"

TMP_SYSCTL=""
TMP_LIMITS=""
trap 'rm -f "${TMP_SYSCTL:-}" "${TMP_LIMITS:-}"' EXIT

echo "[INFO] 写入内核参数: ${SYSCTL_FILE}"
TMP_SYSCTL="$(mktemp)"
cat > "$TMP_SYSCTL" <<'EOF'
# Vert.x / Netty 高并发游戏服务器内核调优
net.core.somaxconn = 32768
net.core.netdev_max_backlog = 32768
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.ip_local_port_range = 10000 65000
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
fs.file-max = 1048576
vm.swappiness = 10
EOF
install -m 0644 "$TMP_SYSCTL" "$SYSCTL_FILE"

sysctl -p "$SYSCTL_FILE"

echo "[INFO] 写入进程打开文件数上限: ${LIMITS_FILE}"
TMP_LIMITS="$(mktemp)"
cat > "$TMP_LIMITS" <<'EOF'
* soft nofile 1048576
* hard nofile 1048576
* soft nproc  131072
* hard nproc  131072
EOF
install -m 0644 "$TMP_LIMITS" "$LIMITS_FILE"

echo "[INFO] 优化完成（limits.d 配置需重新登录 shell 后对新进程生效）"
