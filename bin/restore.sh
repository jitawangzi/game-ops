#!/usr/bin/env bash
# ==============================================================================
# game-ops 服务代码回滚/恢复脚本
# 安全特性: 自动先停服 -> 保留 logs -> 原子切换并保留预恢复快照 -> 失败自动回滚
#
# 用法:
#   restore.sh <gameserver|crossserver|loginserver> [options]
#
# 选项:
#   -e, --env <env>      指定环境
#   -f, --file <archive> 指定要恢复的备份 tar.gz（默认取最新一份）
#   -l, --list           仅列出可用备份文件
#   -y, --yes            非交互模式（自动确认，适合远程部署工具调用）
#   --start              恢复完成后自动启动服务
#   -h, --help           显示帮助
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
  restore.sh <service> [options]

选项:
  -e, --env <env>      指定环境
  -f, --file <archive> 指定备份文件（默认最新一份）
  -l, --list           列出所有历史备份
  -y, --yes            免交互确认
  --start              恢复完成后自动启动服务
  -h, --help           显示帮助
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
    local backup_file=""
    local list_only="0"
    local auto_yes="0"
    local auto_start="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)   [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            -f|--file)  [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; backup_file="$2"; shift 2 ;;
            -l|--list)  list_only="1"; shift ;;
            -y|--yes)   auto_yes="1"; shift ;;
            --start)    auto_start="1"; shift ;;
            -h|--help)  usage; exit 0 ;;
            *)          die "未知选项: $1" ;;
        esac
    done

    local service
    service="$(normalize_service_name "$raw_service")"
    [[ "$service" == "all" ]] && die "restore.sh 请逐个指定具体服务（gameserver / crossserver / loginserver）"
    load_ops_config "$service" "$env_name"

    [[ -d "$BACKUP_DIR" ]] || die "备份目录不存在: ${BACKUP_DIR}"

    if [[ "$list_only" == "1" ]]; then
        log_info "${SERVER_NAME} 可用备份 (${BACKUP_DIR}):"
        ls -lh -t "${BACKUP_DIR}/${SERVER_NAME}"_*.tar.gz 2>/dev/null || log_warn "暂无备份文件"
        exit 0
    fi

    if [[ -z "$backup_file" ]]; then
        backup_file="$(ls -1t "${BACKUP_DIR}/${SERVER_NAME}"_*.tar.gz 2>/dev/null | head -n 1 || true)"
    fi

    [[ -n "$backup_file" && -f "$backup_file" ]] || die "未找到可用备份文件: ${backup_file:-<none>}"
    verify_archive "$backup_file" || die "备份归档损坏: ${backup_file}"

    log_info "即将回滚服务: ${PROCESS_NAME} (${SERVER_NAME})"
    log_info "备份归档:     ${backup_file}"
    log_info "目标目录:     ${GAME_DIR}"

    if [[ "$auto_yes" != "1" ]]; then
        read -r -p "确认执行回滚？(yes/no): " confirm
        [[ "$confirm" == "yes" || "$confirm" == "y" ]] || { log_info "已取消回滚"; exit 0; }
    fi

    acquire_service_lock "$LOCK_FILE" 30 || exit 1

    # 先停止服务
    GAME_OPS_LOCK_HELD=1 "${SCRIPT_DIR}/serverctl.sh" "$service" stop --env "$OPS_ENV" 9>&-

    local ts
    ts="$(date '+%Y%m%d_%H%M%S')"
    local staging_dir
    staging_dir="$(mktemp -d "${GAME_DIR}.restore_staging_${ts}.XXXXXX")"
    _RESTORE_STAGING_DIR="$staging_dir"
    _RESTORE_KEEP_STAGING=0
    _cleanup_restore_staging() {
        local rc=$?
        trap - EXIT INT TERM
        if [[ "${_RESTORE_KEEP_STAGING:-0}" != "1" && -n "${_RESTORE_STAGING_DIR:-}" && -d "${_RESTORE_STAGING_DIR}" ]]; then
            rm -rf "${_RESTORE_STAGING_DIR}" || true
        fi
        if declare -F _cleanup_fallback_locks >/dev/null 2>&1; then
            _cleanup_fallback_locks "$rc" || true
        fi
        exit "$rc"
    }
    trap '_cleanup_restore_staging' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    local prev_dir="${GAME_DIR}.pre_restore_${ts}_$$"
    local prev_seq=1
    while [[ -e "$prev_dir" ]]; do
        prev_dir="${GAME_DIR}.pre_restore_${ts}_$$_${prev_seq}"
        prev_seq=$((prev_seq + 1))
    done

    log_info "正在解压到临时暂存目录: ${staging_dir} ..."
    if ! tar -xzf "$backup_file" -C "$staging_dir"; then
        rm -rf "$staging_dir"
        die "解压备份失败，未改动现网目录"
    fi

    # 保留现有 logs 目录
    local moved_logs="0"
    if [[ -d "${GAME_DIR}/logs" ]]; then
        if ! rm -rf "${staging_dir}/logs" || ! mv "${GAME_DIR}/logs" "${staging_dir}/logs"; then
            rm -rf "$staging_dir"
            die "迁移现有 logs 目录失败，未改动现网目录"
        fi
        moved_logs="1"
    else
        mkdir -p "${staging_dir}/logs"
    fi

    # 原子切换目录
    if [[ -d "$GAME_DIR" ]]; then
        if ! mv "$GAME_DIR" "$prev_dir"; then
            log_error "移出原目录失败，正在还原 logs 目录..."
            if [[ "$moved_logs" == "1" && -d "${staging_dir}/logs" ]]; then
                if ! mv "${staging_dir}/logs" "${GAME_DIR}/logs"; then
                    _RESTORE_KEEP_STAGING=1
                    log_error "还原 logs 目录失败: ${staging_dir}/logs -> ${GAME_DIR}/logs（保留暂存目录供人工恢复）"
                    exit 1
                fi
            fi
            rm -rf "$staging_dir"
            exit 1
        fi
    fi

    if ! mv "$staging_dir" "$GAME_DIR"; then
        log_error "目录切换失败，正在回滚至原目录..."
        if [[ -d "$prev_dir" ]]; then
            if ! mv "$prev_dir" "$GAME_DIR"; then
                _RESTORE_KEEP_STAGING=1
                log_error "回滚恢复原目录失败: ${prev_dir} -> ${GAME_DIR}（保留暂存目录 ${staging_dir} 与原目录备份 ${prev_dir} 供人工恢复）"
                exit 1
            elif [[ "$moved_logs" == "1" && -d "${staging_dir}/logs" ]]; then
                if ! mv "${staging_dir}/logs" "${GAME_DIR}/logs"; then
                    _RESTORE_KEEP_STAGING=1
                    log_error "回滚还原 logs 目录失败: ${staging_dir}/logs -> ${GAME_DIR}/logs（保留暂存目录供人工恢复）"
                    exit 1
                fi
            fi
        fi
        rm -rf "$staging_dir"
        exit 1
    fi

    log_info "回滚完成！旧目录暂存于: ${prev_dir}（确认无误后可手动清理）"

    if [[ "$auto_start" == "1" ]]; then
        GAME_OPS_LOCK_HELD=1 "${SCRIPT_DIR}/serverctl.sh" "$service" start --env "$OPS_ENV" 9>&-
    fi
}

main "$@"
