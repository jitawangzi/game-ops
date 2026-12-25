#!/usr/bin/env bash
# ==============================================================================
# game-ops Linux 宿主机初始化与自检脚本
# 功能:
#   1. 创建标准 /server 目录结构（game/packages/backup/log 等）
#   2. 写入 config/current_env 标记当前宿主机环境
#   3. 维护 /server/bin -> /server/ops/bin 与 /server/config -> /server/ops/config 软链接
#   4. 修复从 Windows 拷贝过来的中间件二进制/脚本执行权限 (+x)
#   5. 幂等安装 ~/.bashrc 常用运维别名
#   6. 检查常用系统工具并输出环境诊断报告
#
# 用法:
#   init-host.sh [-e|--env <env>] [--no-aliases] [--no-symlinks]
#
# @author shuyongqiang
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"
# shellcheck source=../lib/config.sh
source "${SCRIPT_DIR}/../lib/config.sh"

usage() {
    cat <<'EOF'
用法:
  init-host.sh [-e|--env <env>] [--no-aliases] [--no-symlinks]

说明:
  初始化 Linux 宿主机 /server 目录规范、脚本软链、中间件执行权限与常用别名。
EOF
}

link_or_backup() {
    local link_path="$1"
    local target_path="$2"

    # 若 OPS_ROOT 就是 /server，无需自指软链
    if [[ "$(readlink -f "$link_path" 2>/dev/null || echo "")" == "$(readlink -f "$target_path" 2>/dev/null || echo "")" ]]; then
        log_debug "路径已指向目标: ${link_path} -> ${target_path}"
        return 0
    fi

    if [[ -L "$link_path" ]]; then
        ln -sfn "$target_path" "$link_path"
        log_info "更新软链接: ${link_path} -> ${target_path}"
    elif [[ -e "$link_path" ]]; then
        local bak="${BACKUP_BASE_DIR}/legacy_ops_$(date '+%Y%m%d_%H%M%S')"
        ensure_dir "$bak"
        mv "$link_path" "${bak}/$(basename "$link_path")"
        ln -s "$target_path" "$link_path"
        log_warn "已将旧目录备份至 ${bak}/$(basename "$link_path")，并建立软链 ${link_path} -> ${target_path}"
    else
        ln -s "$target_path" "$link_path"
        log_info "创建软链接: ${link_path} -> ${target_path}"
    fi
}

fix_middleware_permissions() {
    log_info "检查并修复中间件脚本与二进制执行权限..."

    # game-ops 自身脚本
    find "${OPS_ROOT}/bin" "${OPS_ROOT}/lib" -type f -name '*.sh' -exec chmod +x {} + 2>/dev/null || true

    # Redis（从 Windows 拷贝后常丢失 +x）
    if [[ -d "${REDIS_HOME}/bin" ]]; then
        chmod +x "${REDIS_HOME}/bin/"redis-* 2>/dev/null || true
    fi

    # ZooKeeper
    if [[ -d "${ZK_HOME}" ]]; then
        find "${ZK_HOME}" -maxdepth 3 -path '*/bin/*.sh' -type f -exec chmod +x {} + 2>/dev/null || true
    fi

    # MySQL
    if [[ -d "${MYSQL_HOME}" ]]; then
        chmod +x "${MYSQL_HOME}/"*.sh "${MYSQL_HOME}/bin/"* 2>/dev/null || true
    fi

    # Apollo
    if [[ -d "${APOLLO_HOME}" ]]; then
        find "${APOLLO_HOME}" -maxdepth 3 -path '*/scripts/*.sh' -type f -exec chmod +x {} + 2>/dev/null || true
    fi
}

install_aliases() {
    local bashrc="${HOME}/.bashrc"
    local alias_file="${OPS_ROOT}/config/common/aliases.sh"
    [[ -f "$alias_file" ]] || return 0
    touch "$bashrc"

    local marker="# >>> game-ops aliases >>>"
    if ! grep -Fq "$marker" "$bashrc"; then
        cat >> "$bashrc" <<EOF

${marker}
[ -f "${alias_file}" ] && source "${alias_file}"
# <<< game-ops aliases <<<
EOF
        log_info "已将运维别名写入 ${bashrc}（重新登录或执行 source ~/.bashrc 生效）"
    else
        log_debug "运维别名已存在于 ${bashrc}"
    fi
}

resolve_ops_user() {
    if [[ -n "${SUDO_USER:-}" ]] && id "$SUDO_USER" >/dev/null 2>&1; then
        printf '%s\n' "$SUDO_USER"
        return 0
    fi
    if [[ "$(id -u)" -eq 0 && -n "${RUN_USER:-}" ]] && id "$RUN_USER" >/dev/null 2>&1; then
        printf '%s\n' "$RUN_USER"
        return 0
    fi
    id -un
}

install_logging_logrotate() {
    local tmpl="${OPS_ROOT}/config/common/logrotate-logging.conf.tmpl"
    [[ -f "$tmpl" ]] || return 0
    if ! has_cmd logrotate; then
        log_warn "未检测到 logrotate 命令，跳过安装 /etc/logrotate.d/game-ops-logging（将由脚本兜底轮转）"
        return 0
    fi

    local vec_home vlogs_home
    vec_home="$(normalize_abs_dir "VECTOR_HOME" "${VECTOR_HOME:-/server/vector}")"
    vlogs_home="$(normalize_abs_dir "VICTORIALOGS_HOME" "${VICTORIALOGS_HOME:-/server/victorialogs}")"
    local vec_log="${vec_home}/logs/vector.log"
    local vlogs_log="${vlogs_home}/logs/victorialogs.log"
    assert_no_control_chars "VECTOR_LOG_FILE" "$vec_log"
    assert_no_control_chars "VLOGS_LOG_FILE" "$vlogs_log"
    if [[ "$vec_log" == *\"* || "$vec_log" == *\\* || "$vlogs_log" == *\"* || "$vlogs_log" == *\\* ]]; then
        die "日志路径包含非法双引号或反斜杠字符，已中止写入 logrotate 配置"
    fi
    local ops_user
    ops_user="$(resolve_ops_user)"
    local ops_group
    ops_group="$(id -gn "$ops_user")"
    local target="/etc/logrotate.d/game-ops-logging"

    local py_bin
    py_bin="$(command -v python3 || command -v python || true)"
    [[ -n "$py_bin" ]] || die "未找到 python3（用于单遍渲染 logrotate 配置模板）"
    "$py_bin" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' >/dev/null 2>&1 \
        || die "需要 Python 3（当前 ${py_bin} 版本过低）"
    local rendered
    rendered="$(_LR_VEC_LOG="$vec_log" _LR_VLOGS_LOG="$vlogs_log" _LR_USER="$ops_user" _LR_GROUP="$ops_group" \
        "$py_bin" - "$tmpl" <<'PY'
import os, re, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    content = f.read()
mapping = {
    "__VECTOR_LOG_FILE__": os.environ["_LR_VEC_LOG"],
    "__VLOGS_LOG_FILE__": os.environ["_LR_VLOGS_LOG"],
    "__OPS_USER__": os.environ["_LR_USER"],
    "__OPS_GROUP__": os.environ["_LR_GROUP"],
}
pat = re.compile("|".join(re.escape(k) for k in mapping))
sys.stdout.write(pat.sub(lambda m: mapping[m.group(0)], content))
PY
    )"

    if [[ -d "/etc/logrotate.d" ]]; then
        if [[ -w "/etc/logrotate.d" ]]; then
            (
                tmp_lr=""
                trap 'rm -f "${tmp_lr:-}"' EXIT
                tmp_lr="$(mktemp "/tmp/game-ops-logging.logrotate.XXXXXX")"
                printf '%s\n' "$rendered" > "$tmp_lr"
                chmod 644 "$tmp_lr"
                install -m 0644 "$tmp_lr" "$target"
            )
            log_info "已安装 Vector/VictoriaLogs logrotate 配置: ${target}"
        elif has_cmd sudo && sudo -n test -w /etc/logrotate.d 2>/dev/null; then
            (
                tmp_lr=""
                trap 'rm -f "${tmp_lr:-}"' EXIT
                tmp_lr="$(mktemp "/tmp/game-ops-logging.logrotate.XXXXXX")"
                printf '%s\n' "$rendered" > "$tmp_lr"
                sudo -n install -m 0644 "$tmp_lr" "$target"
            )
            log_info "已安装 Vector/VictoriaLogs logrotate 配置: ${target}"
        else
            log_warn "无权写入 ${target}，请以 root 安装以下 logrotate 配置："
            printf "sudo tee %s >/dev/null <<'EOF'\n%s\nEOF\n" "$target" "$rendered" >&2
        fi
    fi
}

check_host_tools() {
    log_info "宿主机工具与环境自检:"
    ensure_java && log_info "  java    : $(command -v java) ($("${JAVA_HOME}/bin/java" -version 2>&1 | head -n 1))" || log_warn "  java    : 未就绪"
    if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/jcmd" && -x "${JAVA_HOME}/bin/jfr" ]]; then
        log_info "  jcmd/jfr: ${JAVA_HOME}/bin/jcmd, ${JAVA_HOME}/bin/jfr"
    else
        log_warn "  jcmd/jfr: MISSING (profile.sh 将无法采样)"
    fi

    local c
    for c in tar rsync ss curl jq python3 git flock; do
        if has_cmd "$c"; then
            log_info "  $(printf '%-8s' "$c"): $(command -v "$c")"
        else
            log_warn "  $(printf '%-8s' "$c"): MISSING"
        fi
    done

    if has_cmd unzip; then
        log_info "  unzip   : $(command -v unzip)"
    elif has_cmd python3; then
        log_info "  unzip   : MISSING（将自动使用 python3 zipfile 模块解压，无需额外安装）"
    else
        log_warn "  unzip   : MISSING 且无 python3，建议安装 unzip"
    fi

    if [[ ! -f "${ENV_CONFIG_DIR}/secrets.conf" && -f "${ENV_CONFIG_DIR}/secrets.conf.example" ]]; then
        log_warn "未检测到 ${ENV_CONFIG_DIR}/secrets.conf，如需使用 execute_sql.sh / clear_data.sh 请从 secrets.conf.example 复制并填写真实密码"
    fi
}

main() {
    local env_name=""
    local do_aliases="1"
    local do_symlinks="1"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)      [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            --no-aliases)  do_aliases="0"; shift ;;
            --no-symlinks) do_symlinks="0"; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "未知选项: $1" ;;
        esac
    done

    load_ops_config "" "$env_name"
    log_info "开始初始化宿主机 (env=${OPS_ENV}, OPS_ROOT=${OPS_ROOT})..."

    # 1. 原子记录当前默认环境
    (
        tmp_env=""
        trap '[[ -n "$tmp_env" ]] && rm -f "$tmp_env"' EXIT
        tmp_env="$(mktemp "${OPS_ROOT}/config/.current_env.XXXXXX")"
        printf '%s\n' "${OPS_ENV}" > "$tmp_env"
        chmod 644 "$tmp_env"
        mv -f "$tmp_env" "${OPS_ROOT}/config/current_env"
        trap - EXIT
    )

    # 2. 创建标准目录结构
    local dirs=(
        "${APP_BASE_DIR}/gameserver"
        "${APP_BASE_DIR}/crossserver"
        "${APP_BASE_DIR}/loginserver"
        "${APP_BASE_DIR}/agent"
        "${PACKAGE_BASE_DIR}/gameserver"
        "${PACKAGE_BASE_DIR}/crossserver"
        "${PACKAGE_BASE_DIR}/loginserver"
        "${BACKUP_BASE_DIR}/gameserver"
        "${BACKUP_BASE_DIR}/crossserver"
        "${BACKUP_BASE_DIR}/loginserver"
        "${LOG_BASE_DIR}/locks"
        "${PROFILE_BASE_DIR:-${LOG_BASE_DIR}/profiles}"
        "${LOG_BASE_DIR}/apollo"
        "${LOG_BASE_DIR}/redis"
        "${LOG_BASE_DIR}/zookeeper"
        "${LOG_BASE_DIR}/zkui"
    )
    local d
    for d in "${dirs[@]}"; do
        ensure_dir "$d"
    done
    log_info "标准目录结构已就绪 (${APP_BASE_DIR}, ${PACKAGE_BASE_DIR}, ${BACKUP_BASE_DIR}, ${LOG_BASE_DIR})"

    # 2.5 确保 Apollo 客户端缓存目录 /opt/data 对目标业务运行用户可写（源码 ApolloLoader 硬编码读取 /opt/data/<appId>/config-cache/）
    local target_ops_user
    target_ops_user="$(resolve_ops_user)"
    local target_ops_group
    target_ops_group="$(id -gn "$target_ops_user")"
    if [[ ! -d "/opt/data" || ! -w "/opt/data" || ( "$(id -u)" -eq 0 && "$(stat -c '%U' /opt/data 2>/dev/null || true)" != "$target_ops_user" ) ]]; then
        if [[ "$(id -u)" -eq 0 ]]; then
            mkdir -p /opt/data && chown -R "${target_ops_user}:${target_ops_group}" /opt/data
            log_info "已初始化 Apollo 客户端缓存目录 /opt/data (owner=${target_ops_user}:${target_ops_group})"
        elif has_cmd sudo && sudo -n mkdir -p /opt/data 2>/dev/null && sudo -n chown -R "${target_ops_user}:${target_ops_group}" /opt/data 2>/dev/null; then
            log_info "已初始化 Apollo 客户端缓存目录 /opt/data (owner=${target_ops_user}:${target_ops_group})"
        else
            log_warn "/opt/data 不存在或不可写，请以 root 执行: mkdir -p /opt/data && chown -R ${target_ops_user}:${target_ops_group} /opt/data"
        fi
    fi

    # 3. 兼容软链 /server/bin 与 /server/config
    if [[ "$do_symlinks" == "1" ]]; then
        link_or_backup "${BASE_DIR}/bin" "${OPS_ROOT}/bin"
        link_or_backup "${BASE_DIR}/config" "${OPS_ROOT}/config"
    fi

    # 4. 修复执行权限
    fix_middleware_permissions

    # 5. 安装运维别名
    if [[ "$do_aliases" == "1" ]]; then
        install_aliases
    fi

    # 5.5 安装 Vector / VictoriaLogs logrotate 轮转配置（无 sudo 权限时仅输出提示）
    install_logging_logrotate

    # 6. 自检
    check_host_tools

    log_info "宿主机初始化完成！"
}

main "$@"
