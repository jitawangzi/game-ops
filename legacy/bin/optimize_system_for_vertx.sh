#!/bin/bash
# optimize_system_for_vertx.sh
# 用途：优化系统参数以支持 Vert.x 集群高并发

set -e

echo "========================================"
echo "Vert.x 集群系统参数优化脚本"
echo "========================================"

# 检查是否以 root 权限运行
if [ "$EUID" -ne 0 ]; then 
    echo "错误：请使用 root 权限运行此脚本"
    echo "用法：sudo ./optimize_system_for_vertx.sh"
    exit 1
fi

# 备份原始配置
echo "1. 备份原始配置..."
cp /etc/sysctl.conf /etc/sysctl.conf.backup.$(date +%Y%m%d_%H%M%S)
cp /etc/security/limits.conf /etc/security/limits.conf.backup.$(date +%Y%m%d_%H%M%S)
if [ -f /etc/systemd/system.conf ]; then
    cp /etc/systemd/system.conf /etc/systemd/system.conf.backup.$(date +%Y%m%d_%H%M%S)
fi

echo "2. 应用临时系统参数（立即生效）..."
# 网络参数优化
sysctl -w net.core.somaxconn=65535
sysctl -w net.ipv4.tcp_max_syn_backlog=65535
sysctl -w net.ipv4.tcp_fin_timeout=30
sysctl -w net.ipv4.tcp_tw_reuse=1
sysctl -w net.ipv4.tcp_keepalive_time=600
sysctl -w net.ipv4.tcp_keepalive_intvl=30
sysctl -w net.ipv4.tcp_keepalive_probes=3
sysctl -w net.core.rmem_max=134217728
sysctl -w net.core.wmem_max=134217728
sysctl -w net.ipv4.tcp_rmem="4096 87380 134217728"
sysctl -w net.ipv4.tcp_wmem="4096 65536 134217728"
sysctl -w net.core.netdev_max_backlog=5000
sysctl -w net.ipv4.tcp_congestion_control=bbr 2>/dev/null || echo "BBR 不可用，跳过"

echo "3. 写入永久配置到 /etc/sysctl.conf..."
# 检查并添加配置（避免重复）
add_sysctl_param() {
    local param=$1
    local value=$2
    if ! grep -q "^${param}" /etc/sysctl.conf; then
        echo "${param} = ${value}" >> /etc/sysctl.conf
    else
        sed -i "s/^${param}.*/${param} = ${value}/" /etc/sysctl.conf
    fi
}

# 添加各项参数
add_sysctl_param "net.core.somaxconn" "65535"
add_sysctl_param "net.ipv4.tcp_max_syn_backlog" "65535"
add_sysctl_param "net.ipv4.tcp_fin_timeout" "30"
add_sysctl_param "net.ipv4.tcp_tw_reuse" "1"
add_sysctl_param "net.ipv4.tcp_keepalive_time" "600"
add_sysctl_param "net.ipv4.tcp_keepalive_intvl" "30"
add_sysctl_param "net.ipv4.tcp_keepalive_probes" "3"
add_sysctl_param "net.core.rmem_max" "134217728"
add_sysctl_param "net.core.wmem_max" "134217728"
add_sysctl_param "net.ipv4.tcp_rmem" "4096 87380 134217728"
add_sysctl_param "net.ipv4.tcp_wmem" "4096 65536 134217728"
add_sysctl_param "net.core.netdev_max_backlog" "5000"

echo "4. 设置文件描述符限制..."
# 检查是否已存在配置
if ! grep -q "nofile 65536" /etc/security/limits.conf; then
    cat >> /etc/security/limits.conf << EOF

# Vert.x 优化配置
* soft nofile 65536
* hard nofile 65536
* soft nproc 65536
* hard nproc 65536
root soft nofile 65536
root hard nofile 65536
root soft nproc 65536
root hard nproc 65536
EOF
fi

echo "5. 配置 systemd 限制（如果使用 systemd）..."
if [ -f /etc/systemd/system.conf ]; then
    # 修改或添加 systemd 限制
    if ! grep -q "DefaultLimitNOFILE" /etc/systemd/system.conf; then
        echo "DefaultLimitNOFILE=65536" >> /etc/systemd/system.conf
    else
        sed -i 's/.*DefaultLimitNOFILE.*/DefaultLimitNOFILE=65536/' /etc/systemd/system.conf
    fi
    
    if ! grep -q "DefaultLimitNPROC" /etc/systemd/system.conf; then
        echo "DefaultLimitNPROC=65536" >> /etc/systemd/system.conf
    else
        sed -i 's/.*DefaultLimitNPROC.*/DefaultLimitNPROC=65536/' /etc/systemd/system.conf
    fi
    
    # 重载 systemd
    systemctl daemon-reexec
fi

echo "6. 为当前 shell 会话设置文件描述符限制..."
ulimit -n 65536

echo "7. 创建系统调优服务（开机自动应用）..."
cat > /etc/systemd/system/system-tuning.service << EOF
[Unit]
Description=System Tuning for Vert.x
After=network.target

[Service]
Type=oneshot
ExecStart=/sbin/sysctl -p
ExecStart=/bin/bash -c 'ulimit -n 65536'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl enable system-tuning.service 2>/dev/null || echo "systemd 服务创建跳过"

echo -e "\n========================================"
echo "验证修改结果："
echo "========================================"
echo "somaxconn: $(sysctl -n net.core.somaxconn)"
echo "tcp_max_syn_backlog: $(sysctl -n net.ipv4.tcp_max_syn_backlog)"
echo "tcp_fin_timeout: $(sysctl -n net.ipv4.tcp_fin_timeout)"
echo "tcp_tw_reuse: $(sysctl -n net.ipv4.tcp_tw_reuse)"
echo "当前 ulimit -n: $(ulimit -n)"
echo "========================================"

# 创建监控脚本
cat > /usr/local/bin/check_vertx_network.sh << 'EOF'
#!/bin/bash
echo "=== Vert.x 网络状态检查 $(date) ==="
echo "ESTABLISHED 连接数: $(ss -tan state established | wc -l)"
echo "SYN_RECV: $(ss -tan state syn-recv | wc -l)"
echo "TIME_WAIT: $(ss -tan state time-wait | wc -l)"
echo "监听队列溢出: $(netstat -s | grep -i 'listen.*drop' || echo '0')"
echo "当前限制: somaxconn=$(sysctl -n net.core.somaxconn), ulimit=$(ulimit -n)"
EOF
chmod +x /usr/local/bin/check_vertx_network.sh

echo -e "\n优化完成！"
echo "提示："
echo "1. 参数已立即生效，并会在重启后保持"
echo "2. 使用 'check_vertx_network.sh' 命令可以查看网络状态"
echo "3. 备份文件保存在 /etc/*.backup.* 中"
echo "4. 如需回滚，请使用备份文件恢复"
echo ""
echo "警告：如果是生产环境，建议重启服务以确保所有进程使用新的限制"