#!/usr/bin/env bash
#
# redis-snapshot.sh (compat for older bash, no 'local -n')
#
# 作用：
# - 周期性从多个 Redis 节点采集诊断数据（延迟监控、慢日志、INFO 等），将结果按天按节点落盘。
# - 可手动执行一次，也可常驻循环执行，或由 cron 定时触发。
#
# 用法：
# 1) 手动单次采集（立即执行一轮）：
#    ./redis-snapshot.sh once
#
# 2) 常驻模式（根据 --interval 周期循环采集；支持“0点紧密窗口”自动降间隔）：
#    ./redis-snapshot.sh daemon --interval 60 --tight-window "23:55-00:10" --tight-interval 10
#
# 3) cron 触发（例如每分钟采一次）：
#    * * * * * /path/to/redis-snapshot.sh once >> /var/log/redis-snapshot-cron.log 2>&1
#
# 依赖：bash、redis-cli、timeout（coreutils）
# 安全：如使用密码，注意文件权限（chmod 700 脚本与输出目录）
# ----------------------------------------------------------------------

set -euo pipefail

# ======= 可按需修改的配置 =======

REDIS_NODES=(
  "10.12.22.221:7001"
  "10.12.22.221:7002"
  "10.12.22.221:7003"
  "10.12.22.221:7004"
  "10.12.22.221:7005"
  "10.12.22.221:7006"
)

# 认证密码（无密码留空），也可通过环境变量 REDIS_PASS 传入
REDIS_PASS="${REDIS_PASS:-"<REDACTED_PASSWORD>"}"

OUT_DIR="${OUT_DIR:-/var/log/redis-snapshots}"

DEFAULT_INTERVAL="${DEFAULT_INTERVAL:-60}"
TIGHT_WINDOW="${TIGHT_WINDOW:-"23:55-00:10"}"
TIGHT_INTERVAL="${TIGHT_INTERVAL:-10}"

CMD_TIMEOUT="${CMD_TIMEOUT:-8}"

ENABLE_TUNING="${ENABLE_TUNING:-1}"
SLOWLOG_MAX_LEN="${SLOWLOG_MAX_LEN:-2048}"
SLOWLOG_SLOWER_THAN_US="${SLOWLOG_SLOWER_THAN_US:-20000}"
LATENCY_THRESHOLD_MS="${LATENCY_THRESHOLD_MS:-50}"

ENABLE_HEAVY_CMDS="${ENABLE_HEAVY_CMDS:-1}"

LATENCY_EVENTS=("command" "expire-cycle" "aof-write" "fork" "eviction-cycle" "active-defrag-cycle")

# 每轮最多同时采集的节点数；老 bash 下以简单后台任务+计数实现
CONCURRENCY="${CONCURRENCY:-6}"

# ----------------------------------------------------------------------

mkdir -p "${OUT_DIR}"

ts() { date +"%F %T%z"; }
date_ymd() { date +%F; }
hm_now() { date +%H:%M; }

# 将 HH:MM 转为分钟数
to_minutes() { awk -F: '{print $1*60 + $2}' <<<"$1"; }

in_tight_window() {
  local win="$1"
  local start="${win%%-*}"
  local end="${win##*-}"
  local now="$(hm_now)"

  local s=$(to_minutes "$start")
  local e=$(to_minutes "$end")
  local n=$(to_minutes "$now")

  if (( s <= e )); then
    (( n >= s && n <= e )) && return 0 || return 1
  else
    if (( n >= s || n <= e )); then
      return 0
    else
      return 1
    fi
  fi
}

# 统一包装 redis-cli 调用
rc() {
  local host="$1" port="$2"; shift 2
  if [[ -n "${REDIS_PASS}" ]]; then
    timeout "${CMD_TIMEOUT}" redis-cli -h "$host" -p "$port" -a "$REDIS_PASS" --no-auth-warning "$@" || true
  else
    timeout "${CMD_TIMEOUT}" redis-cli -h "$host" -p "$port" "$@" || true
  fi
}

# 可选在线调优：开启 latency-monitor、调整 SLOWLOG
tune_node() {
  local host="$1" port="$2"
  {
    echo "--- TUNE $(ts) ${host}:${port} ---"
    rc "$host" "$port" CONFIG SET latency-monitor-threshold "${LATENCY_THRESHOLD_MS}"
    rc "$host" "$port" CONFIG SET slowlog-max-len "${SLOWLOG_MAX_LEN}"
    rc "$host" "$port" CONFIG SET slowlog-log-slower-than "${SLOWLOG_SLOWER_THAN_US}"
    echo "--- TUNE DONE ---"
  } >>"${OUT_DIR}/$(date_ymd)-${host}_${port}.log" 2>&1 || true
}

# 对单个节点采集一轮
snapshot_node_once() {
  local hostport="$1"
  local host="${hostport%%:*}"
  local port="${hostport##*:}"
  local file="${OUT_DIR}/$(date_ymd)-${host}_${port}.log"

  {
    echo "===== SNAPSHOT $(ts) ${host}:${port} ====="

    echo "--- PING"
    rc "$host" "$port" PING

    echo "--- CONFIG GET latency-monitor-threshold"
    rc "$host" "$port" CONFIG GET latency-monitor-threshold

    echo "--- SLOWLOG LEN"
    rc "$host" "$port" SLOWLOG LEN

    echo "--- LATENCY LATEST"
    rc "$host" "$port" LATENCY LATEST

    if [[ "${ENABLE_HEAVY_CMDS}" == "1" ]]; then
      echo "--- LATENCY DOCTOR"
      rc "$host" "$port" LATENCY DOCTOR
    fi

    for ev in "${LATENCY_EVENTS[@]}"; do
      echo "--- LATENCY GRAPH ${ev}"
      rc "$host" "$port" LATENCY GRAPH "${ev}"
    done

    if [[ "${ENABLE_HEAVY_CMDS}" == "1" ]]; then
      echo "--- SLOWLOG GET 128"
      rc "$host" "$port" SLOWLOG GET 128
    fi

    echo "--- INFO stats"
    rc "$host" "$port" INFO stats

    echo "--- INFO persistence"
    rc "$host" "$port" INFO persistence

    echo "--- INFO memory"
    rc "$host" "$port" INFO memory

    echo "--- INFO commandstats"
    rc "$host" "$port" INFO commandstats

    echo "--- CLUSTER INFO"
    rc "$host" "$port" CLUSTER INFO

    echo "===== END SNAPSHOT $(ts) ${host}:${port} ====="

  } >>"$file" 2>&1
}

# 并发执行（不使用 local -n；简单后台+计数控制）
run_with_concurrency() {
  local nodes=("$@")
  local running=0
  local pids=()

  for node in "${nodes[@]}"; do
    snapshot_node_once "$node" &
    pids+=($!)
    running=$((running+1))

    # 达到并发上限则等待任一任务结束
    if (( running >= CONCURRENCY )); then
      wait -n 2>/dev/null || true
      running=$((running-1))
    fi
  done

  # 等待剩余任务
  for pid in "${pids[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
}

snapshot_once_all_nodes() {
  run_with_concurrency "${REDIS_NODES[@]}"
}

tune_all_nodes_once() {
  if [[ "${ENABLE_TUNING}" == "1" ]]; then
    for node in "${REDIS_NODES[@]}"; do
      local host="${node%%:*}"
      local port="${node##*:}"
      tune_node "$host" "$port"
    done
  fi
}

daemon_mode() {
  local interval="${DEFAULT_INTERVAL}"
  local tight_window="${TIGHT_WINDOW}"
  local tight_interval="${TIGHT_INTERVAL}"

  echo "[INFO] daemon start at $(ts). interval=${interval}s, tight_window='${tight_window}', tight_interval=${tight_interval}s"
  tune_all_nodes_once

  while true; do
    local now_ts
    now_ts="$(ts)"
    if in_tight_window "${tight_window}"; then
      interval="${tight_interval}"
      echo "[INFO] ${now_ts} in tight window (${tight_window}), using interval=${interval}s"
    else
      interval="${DEFAULT_INTERVAL}"
      echo "[INFO] ${now_ts} outside tight window, using interval=${interval}s"
    fi

    snapshot_once_all_nodes
    sleep "${interval}"
  done
}

print_help() {
  cat <<EOF
Usage:
  $(basename "$0") once
    - 立即对所有节点执行一次采集（适合配合 cron 或手动抓取）。
    - 首轮会尝试配置 latency-monitor 与 slowlog（可通过 ENABLE_TUNING=0 关闭）。

  $(basename "$0") daemon [--interval N] [--tight-window "HH:MM-HH:MM"] [--tight-interval M]
    - 常驻后台循环采集，支持在指定紧密窗口内提高采集频率。
    - 示例：$(basename "$0") daemon --interval 60 --tight-window "23:55-00:10" --tight-interval 10

Env overrides:
  REDIS_NODES        节点数组（在脚本内修改或自行包装）
  REDIS_PASS         认证密码（推荐用环境变量注入）
  OUT_DIR            输出目录（默认 /var/log/redis-snapshots）
  DEFAULT_INTERVAL   常驻模式默认间隔（秒，默认 60）
  TIGHT_WINDOW       紧密窗口（默认 "23:55-00:10"）
  TIGHT_INTERVAL     紧密窗口间隔（秒，默认 10）
  CMD_TIMEOUT        单命令超时（秒，默认 8）
  ENABLE_TUNING      首轮是否开启 latency-monitor/slowlog（1/0，默认 1）
  LATENCY_THRESHOLD_MS latency-monitor 阈值（毫秒，默认 50）
  SLOWLOG_MAX_LEN    慢日志最大长度（默认 2048）
  SLOWLOG_SLOWER_THAN_US 慢日志阈值（微秒，默认 20000）
  ENABLE_HEAVY_CMDS  是否执行 LATENCY DOCTOR 与 SLOWLOG GET（1/0，默认 1）
  CONCURRENCY        每轮节点并发数（默认 6）

Examples:
  REDIS_PASS=xxx OUT_DIR=/data/redis-snap ./redis-snapshot.sh once
  REDIS_PASS=xxx ./redis-snapshot.sh daemon --interval 300 --tight-window "23:58-00:05" --tight-interval 5
EOF
}

MODE="${1:-}"
shift || true

case "${MODE}" in
  once)
    tune_all_nodes_once
    snapshot_once_all_nodes
    ;;
  daemon)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --interval) DEFAULT_INTERVAL="$2"; shift 2 ;;
        --tight-window) TIGHT_WINDOW="$2"; shift 2 ;;
        --tight-interval) TIGHT_INTERVAL="$2"; shift 2 ;;
        *) echo "[WARN] Unknown option: $1"; shift ;;
      esac
    done
    daemon_mode
    ;;
  -h|--help|"")
    print_help
    ;;
  *)
    echo "[ERROR] Unknown mode: ${MODE}"
    print_help
    exit 1
    ;;
esac
