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
            -e|--env)  [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            --keep)    [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; keep_count="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *)         die "未知选项: $1" ;;
        esac
    done

    local service
    service="$(normalize_service_name "$raw_service")"
    [[ "$service" == "all" ]] && die "backup.sh 请逐个指定具体服务（gameserver / crossserver / loginserver）"
    load_ops_config "$service" "$env_name"

    [[ -d "$GAME_DIR" ]] || die "服务目录不存在，无法备份: ${GAME_DIR}"
    ensure_dir "$BACKUP_DIR"
    acquire_service_lock "${LOCK_DIR}/${SERVER_NAME}.backup.lock" 30 || exit 1

    local keep="${keep_count:-${BACKUP_RETENTION_COUNT:-10}}"
    if [[ ! "$keep" =~ ^[0-9]+$ ]] || (( 10#$keep < 1 )); then
        die "无效的备份保留份数 --keep / BACKUP_RETENTION_COUNT: ${keep}（必须是正整数）"
    fi
    keep="$((10#$keep))"
    local ts
    ts="$(date '+%Y%m%d_%H%M%S')"
    local archive="${BACKUP_DIR}/${SERVER_NAME}_${ts}.tar.gz"
    if [[ -e "$archive" ]]; then
        archive="${BACKUP_DIR}/${SERVER_NAME}_${ts}_$$.tar.gz"
    fi

    log_info "正在备份 ${GAME_DIR} -> ${archive} ..."
    (
        tmp_archive=""
        trap 'rm -f "${tmp_archive:-}"' EXIT
        trap 'rm -f "${tmp_archive:-}"; exit 130' INT
        trap 'rm -f "${tmp_archive:-}"; exit 143' TERM
        tmp_archive="$(mktemp "${BACKUP_DIR}/.${SERVER_NAME}_${ts}.XXXXXX.tmp")"
        tar -czf "$tmp_archive" \
            --exclude="./logs" \
            --exclude="./*.pid" \
            --exclude="./*.hprof" \
            --exclude="./*.dump" \
            -C "$GAME_DIR" .
        mv -f "$tmp_archive" "$archive"
        tmp_archive=""
        trap - EXIT INT TERM
    )

    local size_h
    size_h="$(du -h "$archive" | awk '{print $1}')"
    log_info "备份成功: ${archive} (${size_h})"

    # 轮转清理旧备份
    if [[ "$keep" =~ ^[0-9]+$ && "$keep" -gt 0 ]]; then
        local old_files=()
        local idx=0 entry path
        while IFS= read -r -d '' entry; do
            idx=$((idx + 1))
            if (( idx > keep )); then
                path="${entry#*$'\t'}"
                old_files+=("$path")
            fi
        done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "${SERVER_NAME}_*.tar.gz" -printf '%T@\t%p\0' 2>/dev/null | sort -z -t $'\t' -k1,1rn)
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
