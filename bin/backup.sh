#!/usr/bin/env bash
# ==============================================================================
# game-ops 服务代码目录备份脚本（含自动保留份数轮转）
#
# 用法:
#   backup.sh <gameserver|crossserver|loginserver> [-e|--env <env>] [--keep <N>]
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
  backup.sh <service> [-e|--env <env>] [--keep <N>]

说明:
  打包指定服务的运行目录（排除 logs、*.pid、*.hprof、*.dump），保存到 ${BACKUP_DIR}，
  并按保留策略自动清理最早的历史备份（默认保留最近 10 份）。
EOF
}

main() {
    if [[ $# -lt 1 ]]; then
        usage
        exit 1
    fi

    local raw_service="$1"
    shift

    local env_name=""
    local keep_count=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)  env_name="$2"; shift 2 ;;
            --keep)    keep_count="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *)         die "未知选项: $1" ;;
        esac
    done

    local service
    service="$(normalize_service_name "$raw_service")"
    load_ops_config "$service" "$env_name"

    [[ -d "$GAME_DIR" ]] || die "服务目录不存在，无法备份: ${GAME_DIR}"
    ensure_dir "$BACKUP_DIR"

    local keep="${keep_count:-${BACKUP_RETENTION_COUNT:-10}}"
    local ts
    ts="$(date '+%Y%m%d_%H%M%S')"
    local archive="${BACKUP_DIR}/${SERVER_NAME}_${ts}.tar.gz"

    log_info "正在备份 ${GAME_DIR} -> ${archive} ..."
    tar -czf "$archive" \
        --exclude="./logs" \
        --exclude="./*.pid" \
        --exclude="./*.hprof" \
        --exclude="./*.dump" \
        -C "$GAME_DIR" .

    local size_h
    size_h="$(du -h "$archive" | awk '{print $1}')"
    log_info "备份成功: ${archive} (${size_h})"

    # 轮转清理旧备份
    if [[ "$keep" =~ ^[0-9]+$ && "$keep" -gt 0 ]]; then
        local old_files=()
        mapfile -t old_files < <(ls -1t "${BACKUP_DIR}/${SERVER_NAME}"_*.tar.gz 2>/dev/null | tail -n +"$((keep + 1))")
        if [[ ${#old_files[@]} -gt 0 ]]; then
            local f
            for f in "${old_files[@]}"; do
                rm -f -- "$f"
                log_debug "已清理过期备份: $f"
            done
            log_info "已按保留策略 (keep=${keep}) 清理 ${#old_files[@]} 份旧备份"
        fi
    fi
}

main "$@"
