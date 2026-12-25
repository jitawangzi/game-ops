#!/usr/bin/env bash
# ==============================================================================
# game-ops JDK 25 运行时性能采样与虚拟线程诊断脚本
# 基于 JDK 25 原生 jcmd / JFR (含 JEP 509 CPU-Time / JEP 520 Method-Timing) /
# Thread.dump_to_file (-format=json) / GC 日志分析，输出结构化 JSON + Markdown 报告，
# 供人工排障与 AI 压测调优闭环（perf-tuning-loop）直接消费。
#
# 用法:
#   profile.sh <service> capture [options]          # 一键有界采样（JFR + 虚拟线程 + GC + OS -> summary.json + SUMMARY.md）
#   profile.sh <service> vthreads [options]         # 即时采集虚拟线程 JSON 快照与堆栈聚合
#   profile.sh <service> heap-histo [options]       # 即时采集堆概况 + Top 类直方图
#   profile.sh <service> jfr-start [options]        # 手动异步启动 JFR 录制
#   profile.sh <service> jfr-stop [options]         # 停止并导出异步 JFR 录制，自动分析
#   profile.sh <service> jfr-status [options]       # 查看当前运行中的 JFR 录制
#   profile.sh <service> analyze <file.jfr> [opts]  # 对已有 .jfr 文件执行离线视图分析与汇总
#   profile.sh <service> list [options]             # 列出历史采样目录
#   profile.sh <service> prune [options]            # 清理历史采样（默认保留最近 20 份）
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
  profile.sh <service> <action> [options]

参数:
  service   gameserver(game) | crossserver(cross) | loginserver(login)
  action    capture | vthreads | heap-histo | jfr-start | jfr-stop | jfr-status | analyze | list | prune

常用选项:
  -e, --env <env>             指定环境（默认读取 config/current_env 或 test）
  -d, --duration <sec>        capture 采样时长，单位秒（默认 30）
  -s, --settings <cfg>        JFR 配置模板: profile | default | /path/to.jfc（默认 profile）
  --no-cpu-time               关闭 JDK 25 JEP 509 CPU-Time 采样（默认自动开启并优雅回退）
  --no-vthreads               capture 时跳过虚拟线程 JSON 快照
  --mid-vthreads              在 JFR 录制中段额外抓取虚拟线程快照（注意：会引入少量 dumpThreads 分配采样）
  --no-gc                     capture 时跳过堆直方图与 GC 日志切片统计
  --method-timing <filter>    启用 JDK 25 JEP 520 方法计时过滤（如 cn.game.games.net.game.handler.*）
  --tag <label>               本次采样标签（用于目录命名与摘要，如 baseline / iter1）
  -o, --out <dir>             指定输出目录（默认 /server/log/profiles/<service>/<ts>_<tag>）
  --name <rec_name>           jfr-start / jfr-stop 录制名（默认 ops_prof）
  --force                     jfr-start 时强制覆盖同名运行中录制
  --keep <N>                  prune 保留最新份数（默认 20）
  --top <N>                   heap-histo 显示类数量（默认 40）
  --live                      capture / heap-histo 仅统计存活对象（注意：会触发一次 Full GC STW；默认 -all 不触发）
  --allow-prod                显式允许对 PRODUCTION 环境采样（默认拦截高开销 profile）
  -h, --help                  显示帮助

示例:
  profile.sh gameserver capture --duration 30 --tag baseline
  profile.sh gameserver capture --duration 45 --method-timing "cn.game.games.net.game.module.*"
  profile.sh gameserver vthreads
  profile.sh gameserver heap-histo --top 50
  profile.sh gameserver list
EOF
}

# 与 serverctl.sh 保持一致的服务 PID 定位逻辑
get_service_pid() {
    if [[ -f "$PID_FILE" ]]; then
        local file_pid
        file_pid="$(tr -dc '0-9' < "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$file_pid" ]] && is_pid_matching "$file_pid" "$MAIN_CLASS" "$APP_SERVER_ID"; then
            printf '%s\n' "$file_pid"
            return 0
        fi
    fi

    local pids=()
    mapfile -t pids < <(find_java_pids "$MAIN_CLASS" "$APP_SERVER_ID")
    if [[ ${#pids[@]} -eq 0 ]]; then
        return 1
    elif [[ ${#pids[@]} -gt 1 ]]; then
        log_error "${PROCESS_NAME} (${APP_SERVER_ID}) 发现多个运行实例: ${pids[*]}"
        return 2
    fi

    printf '%s\n' "${pids[0]}"
    return 0
}

require_running_pid() {
    local pid="" rc=0
    pid="$(get_service_pid)" || rc=$?
    if [[ "$rc" -ne 0 || -z "$pid" ]]; then
        die "${PROCESS_NAME} (${APP_SERVER_ID}) 未运行，无法采样"
    fi
    printf '%s\n' "$pid"
}

guard_production() {
    local allow_prod="$1"
    local settings="${2:-profile}"
    if is_production_env; then
        if [[ "$allow_prod" != "1" ]]; then
            die "安全拦截：禁止默认对生产环境 (${OPS_ENV}/${SERVER_RUN_MODE:-unset}) 执行性能采样；如确需线上低开销排查，请使用 --settings default --allow-prod"
        fi
        if [[ "$settings" == "profile" ]]; then
            log_warn "生产环境检测到 --settings profile，建议改用 --settings default 以降低采样开销"
        fi
    fi
}

sanitize_tag() {
    printf '%s' "$1" | tr -cs 'A-Za-z0-9._-' '_' | sed 's/^_//; s/_$//'
}

resolve_profile_base_dir() {
    printf '%s/%s\n' "${PROFILE_BASE_DIR:-${LOG_BASE_DIR}/profiles}" "${SERVER_NAME}"
}

make_output_dir() {
    local explicit_out="$1"
    local tag="$2"
    if [[ -n "$explicit_out" ]]; then
        ensure_dir "$explicit_out"
        printf '%s\n' "$explicit_out"
        return 0
    fi

    local ts clean_tag dir_name
    ts="$(date '+%Y%m%d_%H%M%S')"
    clean_tag="$(sanitize_tag "${tag:-capture}")"
    dir_name="${ts}${clean_tag:+_${clean_tag}}"
    local out_dir
    out_dir="$(resolve_profile_base_dir)/${dir_name}"
    ensure_dir "$out_dir"
    printf '%s\n' "$out_dir"
}

# 采集宿主机与目标进程瞬时系统指标
capture_os_snapshot() {
    local pid="$1"
    local out_file="$2"
    {
        echo "timestamp=$(date '+%Y-%m-%dT%H:%M:%S%z')"
        echo "epoch_ms=$(date +%s%3N 2>/dev/null || echo 0)"
        echo "clk_tck=$(getconf CLK_TCK 2>/dev/null || echo 100)"
        echo "hostname=$(hostname 2>/dev/null || true)"
        echo "pid=${pid}"
        echo "loadavg=$(cat /proc/loadavg 2>/dev/null || true)"
        echo "cpus=$(nproc 2>/dev/null || echo 1)"
        echo "ps=$(ps -p "$pid" -o pid=,pcpu=,pmem=,rss=,vsz=,nlwp=,etime= 2>/dev/null | xargs || true)"
        if [[ -r "/proc/${pid}/stat" ]]; then
            awk '{s=$0; sub(/^.*\)[ ]+/, "", s); split(s, a, " "); printf "proc_ticks=%s\n", (a[12]+a[13])}' "/proc/${pid}/stat" 2>/dev/null || true
        fi
        local err_lines=0 warn_lines=0 timeout_lines=0 ef wf
        local sys_log_dir="${SERVICE_LOG_DIR:-${GAME_DIR:-}/logs}/system"
        for ef in "${sys_log_dir}/err.log" "${sys_log_dir}/error.log" "${LOG_BASE_DIR:-}/${SERVER_NAME:-}/err.log" "${LOG_BASE_DIR:-}/${SERVER_NAME:-}/error.log"; do
            if [[ -n "$ef" && -r "$ef" ]]; then
                err_lines="$(wc -l < "$ef" 2>/dev/null | tr -d ' ' || echo 0)"
                break
            fi
        done
        for wf in "${sys_log_dir}/warn.log" "${LOG_BASE_DIR:-}/${SERVER_NAME:-}/warn.log"; do
            if [[ -n "$wf" && -r "$wf" ]]; then
                warn_lines="$(wc -l < "$wf" 2>/dev/null | tr -d ' ' || echo 0)"
                timeout_lines="$(grep -Fc 'ExecutionMonitor' "$wf" 2>/dev/null || true)"
                break
            fi
        done
        echo "error_log_lines=${err_lines:-0}"
        echo "warn_log_lines=${warn_lines:-0}"
        echo "timeout_log_lines=${timeout_lines:-0}"
        if [[ -r "/proc/${pid}/status" ]]; then
            grep -E '^(VmRSS|VmSize|Threads|voluntary_ctxt_switches|nonvoluntary_ctxt_switches):' "/proc/${pid}/status" 2>/dev/null || true
        fi
        if [[ -r "/proc/meminfo" ]]; then
            grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree):' /proc/meminfo 2>/dev/null || true
        fi
    } > "$out_file"
}

# 启动 JFR（优先带 JEP 509 CPU-Time，不支持时优雅回退）
start_jfr_recording() {
    local pid="$1"
    local rec_name="$2"
    local settings="$3"
    local duration="$4"
    local jfr_file="$5"
    local enable_cpu_time="$6"
    local method_timing="$7"

    local cmd=("${JAVA_HOME}/bin/jcmd" "$pid" "JFR.start" "name=${rec_name}" "settings=${settings}" "filename=${jfr_file}" "disk=true")
    if [[ -n "$duration" && "$duration" != "0" ]]; then
        cmd+=("duration=${duration}s")
    else
        cmd+=("maxage=2h" "maxsize=1024m")
    fi
    if [[ -n "$method_timing" ]]; then
        cmd+=("method-timing=${method_timing}")
    fi

    # 避免同名录制冲突
    "${JAVA_HOME}/bin/jcmd" "$pid" JFR.stop "name=${rec_name}" >/dev/null 2>&1 || true

    if [[ "$enable_cpu_time" == "1" ]]; then
        local out=""
        if out="$("${cmd[@]}" "jdk.CPUTimeSample#enabled=true" 2>&1)"; then
            log_info "JFR 已启动（含 JDK 25 CPU-Time 采样）: name=${rec_name}, settings=${settings}, duration=${duration}s"
            return 0
        fi
        log_warn "JFR 启用 jdk.CPUTimeSample 失败（回退到标准 ${settings} 采样）: ${out}"
    fi

    "${cmd[@]}"
    log_info "JFR 已启动: name=${rec_name}, settings=${settings}, duration=${duration}s"
}

# 使用 JDK 25 jfr view 离线导出关键性能视图
export_jfr_views() {
    local jfr_file="$1"
    local views_dir="$2"
    local method_timing="${3:-}"
    ensure_dir "$views_dir"

    local jfr_bin="${JAVA_HOME}/bin/jfr"
    if [[ ! -x "$jfr_bin" ]]; then
        log_warn "未找到 ${jfr_bin}，跳过 jfr view 离线分析"
        return 0
    fi

    local view_list=(
        "hot-methods"
        "cpu-time-hot-methods"
        "allocation-by-class"
        "allocation-by-site"
        "allocation-by-thread"
        "contention-by-site"
        "contention-by-class"
        "pinned-threads"
        "gc"
        "gc-pauses"
        "safepoints"
        "cpu-load"
        "thread-cpu-load"
        "thread-count"
        "exception-by-type"
        "exception-by-site"
        "socket-reads-by-host"
        "socket-writes-by-host"
    )
    if [[ -n "$method_timing" ]]; then
        view_list+=("method-timing")
    fi

    local v
    for v in "${view_list[@]}"; do
        "$jfr_bin" view --width 180 --cell-height 25 "$v" "$jfr_file" > "${views_dir}/${v}.txt" 2>&1 || true
    done

    # 导出本服内置自定义 JFR 遥测事件（cn.game.perf.SqlOp / RedisOp / RpcOp）
    for custom_ev in "cn.game.perf.SqlOp" "cn.game.perf.RedisOp" "cn.game.perf.RpcOp"; do
        "$jfr_bin" view --width 180 "$custom_ev" "$jfr_file" > "${views_dir}/${custom_ev}.txt" 2>&1 || true
    done

    "$jfr_bin" summary "$jfr_file" > "${views_dir}/jfr-summary.txt" 2>&1 || true
}

# 使用 python3 聚合所有原始采样产物为 summary.json + SUMMARY.md
generate_profile_summary() {
    local out_dir="$1"
    local service="$2"
    local app_id="$3"
    local env_name="$4"
    local pid="$5"
    local duration="$6"
    local tag="$7"
    local settings="$8"

    if ! has_cmd python3; then
        log_warn "未安装 python3，跳过 summary.json / SUMMARY.md 聚合（原始视图仍保存在 ${out_dir}/views/）"
        return 0
    fi

    python3 - "$out_dir" "$service" "$app_id" "$env_name" "$pid" "$duration" "$tag" "$settings" <<'PY'
import collections
import datetime
import json
import os
import re
import sys

out_dir, service, app_id, env_name, pid_str, duration_str, tag, settings = sys.argv[1:9]
views_dir = os.path.join(out_dir, "views")


def read_text(path):
    if not os.path.isfile(path):
        return ""
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def parse_os_snapshot(path):
    raw = read_text(path)
    info = {}
    for line in raw.splitlines():
        if "=" in line and not line.startswith(("Vm", "Threads", "voluntary", "nonvoluntary", "Mem", "Swap")):
            k, v = line.split("=", 1)
            info[k.strip()] = v.strip()
        elif ":" in line:
            k, v = line.split(":", 1)
            info[k.strip()] = v.strip()
    ps_parts = info.get("ps", "").split()
    def to_int(key, default=None):
        v = info.get(key, "")
        return int(v) if v.isdigit() else default
    parsed = {
        "timestamp": info.get("timestamp", ""),
        "epochMs": to_int("epoch_ms", 0),
        "clkTck": to_int("clk_tck", 100) or 100,
        "procTicks": to_int("proc_ticks", None),
        "errorLogLines": to_int("error_log_lines", 0) or 0,
        "warnLogLines": to_int("warn_log_lines", 0) or 0,
        "timeoutLogLines": to_int("timeout_log_lines", 0) or 0,
        "hostname": info.get("hostname", ""),
        "cpus": int(info.get("cpus", "1") or 1),
        "loadavg": info.get("loadavg", ""),
        "cpuPercent": float(ps_parts[1]) if len(ps_parts) >= 2 else None,
        "memPercent": float(ps_parts[2]) if len(ps_parts) >= 3 else None,
        "rssMB": round(int(ps_parts[3]) / 1024.0, 2) if len(ps_parts) >= 4 and ps_parts[3].isdigit() else None,
        "osThreads": int(ps_parts[5]) if len(ps_parts) >= 6 and ps_parts[5].isdigit() else None,
        "uptime": ps_parts[6] if len(ps_parts) >= 7 else "",
        "memTotal": info.get("MemTotal", ""),
        "memAvailable": info.get("MemAvailable", ""),
    }
    return parsed


def parse_jfr_table(view_name, max_rows=15):
    raw = read_text(os.path.join(views_dir, f"{view_name}.txt"))
    if not raw.strip():
        return {"available": False, "rows": [], "rawExcerpt": ""}
    lines = [ln.rstrip() for ln in raw.splitlines() if ln.strip()]
    if any("No events" in ln or "No data" in ln or "Could not find" in ln for ln in lines[:5]):
        return {"available": True, "rows": [], "rawExcerpt": "\n".join(lines[:5])}
    rows = []
    sep_idx = -1
    for i, ln in enumerate(lines):
        if re.match(r"^\s*-{3,}", ln):
            sep_idx = i
            break
    if sep_idx >= 0:
        header = lines[sep_idx - 1] if sep_idx > 0 else ""
        data_lines = [ln for ln in lines[sep_idx + 1:] if ln.strip() and not re.match(r"^\s*-{3,}$", ln)]
        rows = data_lines[:max_rows]
        excerpt = "\n".join(([header, lines[sep_idx]] if header else []) + rows)
    else:
        rows = lines[:max_rows]
        excerpt = "\n".join(rows)
    return {"available": True, "rows": rows, "rawExcerpt": excerpt}


def analyze_vthreads(path):
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            data = json.load(f)
    except Exception as e:
        return {"error": str(e)}

    td = data.get("threadDump", {})
    containers = td.get("threadContainers", [])
    total_threads = 0
    virtual_threads = 0
    platform_threads = 0
    vt_states = collections.Counter()
    pt_states = collections.Counter()
    vt_top_frames = collections.Counter()
    vt_app_frames = collections.Counter()
    blocked_threads = []
    pinned_candidates = []

    for c in containers:
        for t in c.get("threads", []):
            total_threads += 1
            is_vt = bool(t.get("virtual"))
            state = t.get("state", "UNKNOWN")
            stack = t.get("stack", []) or []
            if is_vt:
                virtual_threads += 1
                vt_states[state] += 1
                if stack:
                    vt_top_frames[stack[0]] += 1
                    for frame in stack:
                        if frame.startswith("cn.game."):
                            vt_app_frames[frame] += 1
                            break
                if t.get("monitorsOwned") or state == "BLOCKED":
                    pinned_candidates.append({
                        "name": t.get("name", ""),
                        "tid": t.get("tid", ""),
                        "state": state,
                        "monitorsOwned": t.get("monitorsOwned", []),
                        "topFrames": stack[:5],
                    })
            else:
                platform_threads += 1
                pt_states[state] += 1
                if state == "BLOCKED":
                    blocked_threads.append({
                        "name": t.get("name", ""),
                        "tid": t.get("tid", ""),
                        "blockedOn": t.get("blockedOn", ""),
                        "topFrames": stack[:5],
                    })

    return {
        "time": td.get("time", ""),
        "runtimeVersion": td.get("runtimeVersion", ""),
        "containerCount": len(containers),
        "totalThreads": total_threads,
        "platformThreads": platform_threads,
        "virtualThreads": virtual_threads,
        "platformStates": dict(pt_states),
        "virtualStates": dict(vt_states),
        "topVirtualFrames": [{"frame": k, "count": v} for k, v in vt_top_frames.most_common(12)],
        "topAppVirtualFrames": [{"frame": k, "count": v} for k, v in vt_app_frames.most_common(12)],
        "blockedPlatformThreads": blocked_threads[:10],
        "virtualWithMonitorsOrBlocked": pinned_candidates[:10],
    }


def parse_gc_window(path, window_sec):
    raw = read_text(path)
    pauses = []
    safepoints = []
    for ln in raw.splitlines():
        m = re.search(r"GC\(\d+\)\s+Pause\s+.*?(\d+(?:\.\d+)?)ms\s*$", ln)
        if m:
            pauses.append(float(m.group(1)))
            continue
        sm = re.search(r"Total time for which application threads were stopped:\s*(\d+(?:\.\d+)?)\s+seconds", ln)
        if sm:
            safepoints.append(float(sm.group(1)) * 1000.0)
    pauses_sorted = sorted(pauses)
    total_gc_ms = round(sum(pauses), 3)
    gc_ratio = round((total_gc_ms / (max(window_sec, 1) * 1000.0)) * 100.0, 4)
    p95 = pauses_sorted[int(len(pauses_sorted) * 0.95)] if pauses_sorted else 0.0
    return {
        "gcPauseCount": len(pauses),
        "gcTotalPauseMs": total_gc_ms,
        "gcAvgPauseMs": round(total_gc_ms / len(pauses), 3) if pauses else 0.0,
        "gcP95PauseMs": round(p95, 3),
        "gcMaxPauseMs": round(max(pauses), 3) if pauses else 0.0,
        "gcPauseRatioPercent": gc_ratio,
        "safepointStopCount": len(safepoints),
        "safepointMaxMs": round(max(safepoints), 3) if safepoints else 0.0,
    }


def parse_heap_info(path):
    raw = read_text(path)
    lines = [ln.strip() for ln in raw.splitlines() if ln.strip() and not re.match(r"^\d+:$", ln.strip())]
    return lines[:12]


def parse_histo(path, top_n=25):
    raw = read_text(path)
    rows = []
    total = ""
    for ln in raw.splitlines():
        s = ln.strip()
        if re.match(r"^\d+:\s+\d+", s):
            rows.append(s)
        elif s.startswith("Total"):
            total = s
    return {"topClasses": rows[:top_n], "total": total}


duration_sec = int(duration_str) if duration_str.isdigit() else 0
os_pre = parse_os_snapshot(os.path.join(out_dir, "os-pre.txt"))
os_post = parse_os_snapshot(os.path.join(out_dir, "os-post.txt"))

wall_ms = (os_post.get("epochMs", 0) - os_pre.get("epochMs", 0)) if (os_post.get("epochMs", 0) > os_pre.get("epochMs", 0) > 0) else (duration_sec * 1000)
cpu_ms = None
win_cpu_pct = None
norm_cpu_pct = None
if os_pre.get("procTicks") is not None and os_post.get("procTicks") is not None:
    clk = os_post.get("clkTck") or 100
    cpu_ms = round(max(0, os_post["procTicks"] - os_pre["procTicks"]) * 1000.0 / clk, 2)
    if wall_ms > 0:
        win_cpu_pct = round((cpu_ms / wall_ms) * 100.0, 2)
        cpus_cnt = max(1, int(os_post.get("cpus") or 1))
        norm_cpu_pct = round(win_cpu_pct / cpus_cnt, 2)

rss_delta_mb = None
if os_pre.get("rssMB") is not None and os_post.get("rssMB") is not None:
    rss_delta_mb = round(os_post["rssMB"] - os_pre["rssMB"], 2)

os_window = {
    "wallMs": wall_ms,
    "cpuMs": cpu_ms,
    "windowCpuPercent": win_cpu_pct,
    "normalizedHostCpuPercent": norm_cpu_pct,
    "rssDeltaMB": rss_delta_mb,
    "errorLogDelta": max(0, (os_post.get("errorLogLines") or 0) - (os_pre.get("errorLogLines") or 0)),
    "warnLogDelta": max(0, (os_post.get("warnLogLines") or 0) - (os_pre.get("warnLogLines") or 0)),
    "timeoutLogDelta": max(0, (os_post.get("timeoutLogLines") or 0) - (os_pre.get("timeoutLogLines") or 0)),
}
vt_mid = analyze_vthreads(os.path.join(out_dir, "vthreads-mid.json"))
vt_end = analyze_vthreads(os.path.join(out_dir, "vthreads-end.json"))
vt_single = analyze_vthreads(os.path.join(out_dir, "vthreads.json"))
gc_stats = parse_gc_window(os.path.join(out_dir, "gc-window.log"), duration_sec)
heap_pre = parse_heap_info(os.path.join(out_dir, "heap-pre.txt"))
heap_post = parse_heap_info(os.path.join(out_dir, "heap-post.txt"))
histo = parse_histo(os.path.join(out_dir, "heap-histo.txt"), 25)

jfr_views = {}
for name in [
    "cpu-time-hot-methods",
    "hot-methods",
    "allocation-by-class",
    "allocation-by-site",
    "contention-by-site",
    "contention-by-class",
    "pinned-threads",
    "gc",
    "gc-pauses",
    "safepoints",
    "cpu-load",
    "thread-cpu-load",
    "exception-by-type",
    "exception-by-site",
    "socket-reads-by-host",
    "socket-writes-by-host",
    "method-timing",
]:
    if os.path.isfile(os.path.join(views_dir, f"{name}.txt")):
        jfr_views[name] = parse_jfr_table(name, 15)

jfr_file = os.path.join(out_dir, "recording.jfr")
jfr_size_kb = round(os.path.getsize(jfr_file) / 1024.0, 1) if os.path.isfile(jfr_file) else 0

summary = {
    "schemaVersion": "1.0",
    "generatedAt": datetime.datetime.now().astimezone().isoformat(),
    "target": {
        "service": service,
        "appServerId": app_id,
        "env": env_name,
        "pid": int(pid_str) if pid_str.isdigit() else None,
        "tag": tag,
        "durationSec": duration_sec,
        "jfrSettings": settings,
        "jfrSizeKB": jfr_size_kb,
        "outputDir": out_dir,
    },
    "os": {
        "pre": os_pre,
        "post": os_post,
        "window": os_window,
    },
    "gc": gc_stats,
    "heap": {
        "pre": heap_pre,
        "post": heap_post,
        "histogram": histo,
    },
    "virtualThreads": {
        "mid": vt_mid,
        "end": vt_end,
        "snapshot": vt_single,
    },
    "jfrViews": jfr_views,
}

json_path = os.path.join(out_dir, "summary.json")
with open(json_path, "w", encoding="utf-8") as f:
    json.dump(summary, f, ensure_ascii=False, indent=2)

# 生成面向人 & AI 的紧凑 Markdown 报告
md = []
md.append(f"# Profile Summary: `{service}` (`{app_id}`) [{tag or 'capture'}]")
md.append("")
md.append(f"- **Env / PID**: `{env_name}` / `{pid_str}` | **Duration**: `{duration_sec}s` | **JFR**: `{settings}` ({jfr_size_kb} KB)")
md.append(f"- **Generated**: `{summary['generatedAt']}`")
md.append(f"- **OS Pre -> Post**: CPU `{os_pre.get('cpuPercent')}% -> {os_post.get('cpuPercent')}%` (Window CPU `{os_window.get('cpuMs')} ms` / `{os_window.get('windowCpuPercent')}%`), RSS `{os_pre.get('rssMB')} MB -> {os_post.get('rssMB')} MB` (Δ `{os_window.get('rssDeltaMB')} MB`), LogΔ `ERR={os_window.get('errorLogDelta')}, WARN={os_window.get('warnLogDelta')}, Timeout={os_window.get('timeoutLogDelta')}`")
md.append(f"- **GC Window**: pauses=`{gc_stats['gcPauseCount']}`, total=`{gc_stats['gcTotalPauseMs']} ms`, avg=`{gc_stats['gcAvgPauseMs']} ms`, p95=`{gc_stats['gcP95PauseMs']} ms`, max=`{gc_stats['gcMaxPauseMs']} ms`, pauseRatio=`{gc_stats['gcPauseRatioPercent']}%`")
md.append("")

def append_view(title, key):
    v = jfr_views.get(key)
    if not v or not v.get("rawExcerpt"):
        return
    md.append(f"## {title}")
    md.append("```text")
    md.append(v["rawExcerpt"])
    md.append("```")
    md.append("")

append_view("CPU-Time Hot Methods (JEP 509)", "cpu-time-hot-methods")
append_view("Execution Sample Hot Methods", "hot-methods")
append_view("Allocation by Class", "allocation-by-class")
append_view("Allocation by Site", "allocation-by-site")
append_view("Lock Contention by Site", "contention-by-site")
append_view("Virtual Thread Pinning (pinned-threads)", "pinned-threads")
append_view("GC Pauses & Safepoints", "gc-pauses")
append_view("Exceptions by Type", "exception-by-type")
append_view("Method Timing (JEP 520)", "method-timing")

vt_active = vt_mid or vt_end or vt_single
if vt_active and "error" not in vt_active:
    md.append("## Virtual Thread Dump Summary")
    md.append(f"- **Total**: `{vt_active['totalThreads']}` (Platform: `{vt_active['platformThreads']}`, Virtual: `{vt_active['virtualThreads']}`, Containers: `{vt_active['containerCount']}`)")
    md.append(f"- **Virtual States**: `{vt_active['virtualStates']}`")
    md.append(f"- **Platform States**: `{vt_active['platformStates']}`")
    if vt_active.get("virtualWithMonitorsOrBlocked"):
        md.append(f"- **WARNING — Virtual Threads Holding Monitor or Blocked**: `{len(vt_active['virtualWithMonitorsOrBlocked'])}`")
    if vt_active.get("topAppVirtualFrames"):
        md.append("- **Top `cn.game.*` Virtual Thread Frames**:")
        for item in vt_active["topAppVirtualFrames"][:8]:
            md.append(f"  - `{item['count']}x` `{item['frame']}`")
    md.append("")

if heap_post:
    md.append("## Heap Post Snapshot")
    md.append("```text")
    md.extend(heap_post)
    md.append("```")
    md.append("")

if histo.get("topClasses"):
    md.append("## Heap Class Histogram (Top 15)")
    md.append("```text")
    md.extend(histo["topClasses"][:15])
    if histo.get("total"):
        md.append(histo["total"])
    md.append("```")
    md.append("")

md_path = os.path.join(out_dir, "SUMMARY.md")
with open(md_path, "w", encoding="utf-8") as f:
    f.write("\n".join(md))

print(f"SUMMARY_JSON={json_path}")
print(f"SUMMARY_MD={md_path}")
PY
}

wait_for_jfr_finish() {
    local pid="$1"
    local rec_name="$2"
    local max_wait="$3"
    local waited=0

    while [[ "$waited" -lt "$max_wait" ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log_warn "目标进程 PID=${pid} 已退出，提前结束 JFR 等待"
            return 0
        fi
        local chk=""
        chk="$("${JAVA_HOME}/bin/jcmd" "$pid" JFR.check "name=${rec_name}" 2>&1 || true)"
        if printf '%s' "$chk" | grep -qiE "Could not find|No available recordings|\(stopped\)"; then
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done

    log_warn "等待 JFR 结束超时 (${max_wait}s)，尝试手动停止录制 ${rec_name}"
    "${JAVA_HOME}/bin/jcmd" "$pid" JFR.stop "name=${rec_name}" >/dev/null 2>&1 || true
}

do_capture() {
    local duration="$1"
    local settings="$2"
    local enable_cpu_time="$3"
    local enable_vthreads="$4"
    local enable_mid_vthreads="$5"
    local enable_gc="$6"
    local method_timing="$7"
    local tag="$8"
    local explicit_out="$9"
    local allow_prod="${10}"
    local live_histo="${11:-0}"

    guard_production "$allow_prod" "$settings"
    ensure_java || return 1

    local pid
    pid="$(require_running_pid)"
    local out_dir
    out_dir="$(make_output_dir "$explicit_out" "${tag:-capture}")"
    local rec_name="ops_prof_$$"
    local jfr_file="${out_dir}/recording.jfr"

    # 异常退出时单次清理 JFR 录制（INT/TERM 仅退出由 EXIT trap 统一执行，避免重复 jcmd JFR.stop）
    _CAPTURE_JFR_PID="$pid"
    _CAPTURE_JFR_NAME="$rec_name"
    _CAPTURE_JFR_CLEANED=0
    _cleanup_capture_jfr() {
        local rc=$?
        trap - EXIT INT TERM
        if [[ "${_CAPTURE_JFR_CLEANED:-0}" != "1" ]]; then
            _CAPTURE_JFR_CLEANED=1
            "${JAVA_HOME}/bin/jcmd" "${_CAPTURE_JFR_PID}" JFR.stop "name=${_CAPTURE_JFR_NAME}" >/dev/null 2>&1 || true
        fi
        exit "$rc"
    }
    trap '_cleanup_capture_jfr' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    log_info "开始采样 ${PROCESS_NAME} (${APP_SERVER_ID}, PID=${pid}, duration=${duration}s) -> ${out_dir}"

    # 1. Pre-snapshot
    capture_os_snapshot "$pid" "${out_dir}/os-pre.txt"
    "${JAVA_HOME}/bin/jcmd" "$pid" GC.heap_info > "${out_dir}/heap-pre.txt" 2>&1 || true

    local gc_log="${SERVICE_LOG_DIR}/gc/gc.log"
    local gc_start_line=0
    local gc_start_inode=""
    if [[ "$enable_gc" == "1" && -f "$gc_log" ]]; then
        gc_start_line="$(wc -l < "$gc_log" 2>/dev/null || echo 0)"
        gc_start_inode="$(stat -c %i "$gc_log" 2>/dev/null || echo "")"
    fi

    # 2. 启动有界 JFR 录制
    start_jfr_recording "$pid" "$rec_name" "$settings" "$duration" "$jfr_file" "$enable_cpu_time" "$method_timing"

    # 3. 等待 JFR 录制窗口（仅在显式开启 --mid-vthreads 时才在中段抓 dump，避免污染 JFR 分配采样）
    local mid_wait=$(( duration / 2 ))
    [[ "$mid_wait" -lt 1 ]] && mid_wait=1
    sleep "$mid_wait"

    if [[ "$enable_vthreads" == "1" && "$enable_mid_vthreads" == "1" ]]; then
        log_info "采集中段虚拟线程快照 (Thread.dump_to_file -format=json)..."
        "${JAVA_HOME}/bin/jcmd" "$pid" Thread.dump_to_file -format=json -overwrite "${out_dir}/vthreads-mid.json" >/dev/null 2>&1 || \
            log_warn "中段 Thread.dump_to_file 失败"
    fi

    # 4. 等待 JFR 录制自动落盘完成
    local remaining=$(( duration - mid_wait + 20 ))
    wait_for_jfr_finish "$pid" "$rec_name" "$remaining"
    trap - EXIT INT TERM

    # 5. Post-snapshot（JFR 结束后立刻抓取虚拟线程 JSON + 堆概况 + 直方图 + GC 窗口日志，避免观测污染 JFR）
    capture_os_snapshot "$pid" "${out_dir}/os-post.txt"
    if [[ "$enable_vthreads" == "1" ]]; then
        log_info "采集虚拟线程快照 (Thread.dump_to_file -format=json)..."
        "${JAVA_HOME}/bin/jcmd" "$pid" Thread.dump_to_file -format=json -overwrite "${out_dir}/vthreads-end.json" >/dev/null 2>&1 || true
    fi
    if [[ "$enable_gc" == "1" ]]; then
        "${JAVA_HOME}/bin/jcmd" "$pid" GC.heap_info > "${out_dir}/heap-post.txt" 2>&1 || true
        if [[ "$live_histo" == "1" ]]; then
            log_warn "已启用 --live，执行 GC.class_histogram 将触发一次 Full GC (STW)..."
            "${JAVA_HOME}/bin/jcmd" "$pid" GC.class_histogram > "${out_dir}/heap-histo.txt" 2>&1 || true
        else
            "${JAVA_HOME}/bin/jcmd" "$pid" GC.class_histogram -all > "${out_dir}/heap-histo.txt" 2>&1 || true
        fi
        if [[ -f "$gc_log" ]]; then
            local gc_end_inode=""
            gc_end_inode="$(stat -c %i "$gc_log" 2>/dev/null || echo "")"
            if [[ -n "$gc_start_inode" && -n "$gc_end_inode" && "$gc_start_inode" != "$gc_end_inode" ]]; then
                log_warn "检测到 GC 日志在采样窗口内发生轮转 (inode ${gc_start_inode} -> ${gc_end_inode})，从新文件首行截取 gc-window.log"
                cat "$gc_log" > "${out_dir}/gc-window.log" 2>/dev/null || true
            else
                tail -n +"$((gc_start_line + 1))" "$gc_log" > "${out_dir}/gc-window.log" 2>/dev/null || true
            fi
        fi
    fi

    # 6. 离线解析 JFR 视图并生成结构化摘要
    if [[ -s "$jfr_file" ]]; then
        log_info "正在解析 JFR 视图 (${jfr_file})..."
        export_jfr_views "$jfr_file" "${out_dir}/views" "$method_timing"
    else
        log_warn "未生成有效的 JFR 文件: ${jfr_file}"
    fi

    generate_profile_summary "$out_dir" "$SERVER_NAME" "$APP_SERVER_ID" "$OPS_ENV" "$pid" "$duration" "$tag" "$settings"

    echo "PROFILE_DIR=${out_dir}"
    log_info "采样完成！报告目录: ${out_dir}"
}

do_vthreads() {
    local tag="$1"
    local explicit_out="$2"
    local allow_prod="$3"

    guard_production "$allow_prod" "default"
    ensure_java || return 1

    local pid
    pid="$(require_running_pid)"
    local out_dir
    out_dir="$(make_output_dir "$explicit_out" "${tag:-vthreads}")"

    capture_os_snapshot "$pid" "${out_dir}/os-post.txt"
    log_info "采集虚拟线程快照 (PID=${pid}) -> ${out_dir}/vthreads.json"
    "${JAVA_HOME}/bin/jcmd" "$pid" Thread.dump_to_file -format=json -overwrite "${out_dir}/vthreads.json"
    generate_profile_summary "$out_dir" "$SERVER_NAME" "$APP_SERVER_ID" "$OPS_ENV" "$pid" "0" "${tag:-vthreads}" "vthreads"

    echo "PROFILE_DIR=${out_dir}"
    [[ -f "${out_dir}/SUMMARY.md" ]] && cat "${out_dir}/SUMMARY.md"
}

do_heap_histo() {
    local top_n="$1"
    local tag="$2"
    local explicit_out="$3"
    local allow_prod="$4"
    local live_histo="${5:-0}"

    guard_production "$allow_prod" "default"
    ensure_java || return 1

    local pid
    pid="$(require_running_pid)"
    local out_dir
    out_dir="$(make_output_dir "$explicit_out" "${tag:-heap}")"

    log_info "采集堆概况与类直方图 (PID=${pid}, top=${top_n}, live=${live_histo})..."
    "${JAVA_HOME}/bin/jcmd" "$pid" GC.heap_info | tee "${out_dir}/heap-post.txt"
    echo "--- Top ${top_n} Classes ---"
    if [[ "$live_histo" == "1" ]]; then
        log_warn "已启用 --live，执行 GC.class_histogram 将触发一次 Full GC (STW)..."
        "${JAVA_HOME}/bin/jcmd" "$pid" GC.class_histogram > "${out_dir}/heap-histo.txt"
    else
        "${JAVA_HOME}/bin/jcmd" "$pid" GC.class_histogram -all > "${out_dir}/heap-histo.txt"
    fi
    head -n "$((top_n + 4))" "${out_dir}/heap-histo.txt"
    tail -n 2 "${out_dir}/heap-histo.txt"
    echo "PROFILE_DIR=${out_dir}"
}

do_jfr_start() {
    local rec_name="$1"
    local settings="$2"
    local duration="$3"
    local enable_cpu_time="$4"
    local method_timing="$5"
    local tag="$6"
    local explicit_out="$7"
    local allow_prod="$8"
    local force="${9:-0}"

    guard_production "$allow_prod" "$settings"
    ensure_java || return 1

    local pid
    pid="$(require_running_pid)"
    # 使用独立锁文件（不复用部署 $LOCK_FILE），防止并发 jfr-start 竞态误停对方录制
    if [[ -n "${LOCK_FILE:-}" ]] && declare -F acquire_service_lock >/dev/null 2>&1; then
        acquire_service_lock "${LOCK_FILE}.profile" 15 || return 1
    fi
    if [[ "$force" != "1" ]]; then
        local check_out=""
        check_out="$("${JAVA_HOME}/bin/jcmd" "$pid" JFR.check 2>/dev/null || true)"
        if printf '%s\n' "$check_out" | grep -E "name=${rec_name//./\\.}([,[:space:]]|$)" | grep -viq "(stopped)"; then
            die "JFR 录制 ${rec_name} 已在运行中（PID=${pid}）。请先执行 jfr-stop，或使用 --name 指定其他名称，或加 --force 强制覆盖"
        fi
    fi
    local out_dir
    out_dir="$(make_output_dir "$explicit_out" "${tag:-jfr}")"
    local jfr_file="${out_dir}/recording.jfr"

    ensure_dir "$(resolve_profile_base_dir)"
    start_jfr_recording "$pid" "$rec_name" "$settings" "$duration" "$jfr_file" "$enable_cpu_time" "$method_timing"
    printf '%s\n' "$out_dir" > "$(resolve_profile_base_dir)/.${rec_name}.dir"
    echo "PROFILE_DIR=${out_dir}"
}

do_jfr_stop() {
    local rec_name="$1"
    local explicit_out="$2"

    ensure_java || return 1
    local pid
    pid="$(require_running_pid)"
    if [[ -n "${LOCK_FILE:-}" ]] && declare -F acquire_service_lock >/dev/null 2>&1; then
        acquire_service_lock "${LOCK_FILE}.profile" 15 || return 1
    fi

    local out_dir="$explicit_out"
    local marker="$(resolve_profile_base_dir)/.${rec_name}.dir"
    if [[ -z "$out_dir" && -f "$marker" ]]; then
        out_dir="$(head -n 1 "$marker" | tr -d '\r')"
        if [[ "$out_dir" != /* || "$out_dir" == *"/../"* || "$out_dir" == *"/.." ]]; then
            die "JFR 标记文件 ${marker} 包含非法输出路径: ${out_dir}"
        fi
    fi
    [[ -n "$out_dir" ]] || out_dir="$(make_output_dir "" "jfr_stop")"
    ensure_dir "$out_dir"
    local jfr_file="${out_dir}/recording.jfr"

    log_info "停止并导出 JFR 录制 (PID=${pid}, name=${rec_name}) -> ${jfr_file}"
    local dump_rc=0
    "${JAVA_HOME}/bin/jcmd" "$pid" JFR.dump "name=${rec_name}" "filename=${jfr_file}" || dump_rc=$?
    if [[ "$dump_rc" -ne 0 || ! -s "$jfr_file" ]]; then
        log_error "JFR.dump 失败或导出文件为空 (rc=${dump_rc}, file=${jfr_file})，保留录制与标记文件 ${marker}"
        return 1
    fi
    "${JAVA_HOME}/bin/jcmd" "$pid" JFR.stop "name=${rec_name}" || log_warn "JFR.stop 返回非零（可能已自动结束）: name=${rec_name}"
    rm -f "$marker"

    export_jfr_views "$jfr_file" "${out_dir}/views" ""
    capture_os_snapshot "$pid" "${out_dir}/os-post.txt"
    generate_profile_summary "$out_dir" "$SERVER_NAME" "$APP_SERVER_ID" "$OPS_ENV" "$pid" "0" "$rec_name" "manual"
    echo "PROFILE_DIR=${out_dir}"
}

do_jfr_status() {
    ensure_java || return 1
    local pid
    pid="$(require_running_pid)"
    "${JAVA_HOME}/bin/jcmd" "$pid" JFR.check
}

do_analyze() {
    local jfr_file="$1"
    local explicit_out="$2"

    [[ -n "$jfr_file" ]] || die "analyze 缺少 JFR 文件路径参数"
    [[ -f "$jfr_file" ]] || die "JFR 文件不存在: ${jfr_file}"
    ensure_java || return 1

    local out_dir="$explicit_out"
    if [[ -z "$out_dir" ]]; then
        out_dir="$(dirname "$(readlink -f "$jfr_file")")"
    fi
    ensure_dir "$out_dir"

    export_jfr_views "$jfr_file" "${out_dir}/views" ""
    generate_profile_summary "$out_dir" "$SERVER_NAME" "$APP_SERVER_ID" "$OPS_ENV" "0" "0" "analyze" "existing"
    echo "PROFILE_DIR=${out_dir}"
}

do_list() {
    local base_dir
    base_dir="$(resolve_profile_base_dir)"
    if [[ ! -d "$base_dir" ]]; then
        log_info "暂无采样记录: ${base_dir}"
        return 0
    fi
    log_info "${PROCESS_NAME} 采样目录 (${base_dir}):"
    local dirs=()
    mapfile -d '' -t dirs < <(find "$base_dir" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z -r)
    local shown=0 d sz
    for d in "${dirs[@]}"; do
        (( shown < 30 )) || break
        sz="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
        printf '  %s  (%s)\n' "$d" "${sz:-?}"
        shown=$((shown + 1))
    done
}

do_prune() {
    local keep="$1"
    local base_dir
    base_dir="$(resolve_profile_base_dir)"
    [[ -d "$base_dir" ]] || { log_info "目录不存在，无需清理: ${base_dir}"; return 0; }

    local dirs=()
    mapfile -d '' -t dirs < <(find "$base_dir" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z -r)
    local total="${#dirs[@]}"
    if [[ "$total" -le "$keep" ]]; then
        log_info "当前共 ${total} 份采样（保留上限 ${keep}），无需清理"
        return 0
    fi

    local i
    for (( i = keep; i < total; i++ )); do
        log_info "清理历史采样: ${dirs[$i]}"
        rm -rf -- "${dirs[$i]}"
    done
}

main() {
    if [[ $# -lt 2 ]]; then
        usage
        exit 1
    fi

    local raw_service="$1"
    local action="$2"
    shift 2

    local jfr_target=""
    if [[ "$action" == "analyze" && $# -ge 1 && "$1" != -* ]]; then
        jfr_target="$1"
        shift
    fi

    local env_name=""
    local duration="30"
    local settings="profile"
    local enable_cpu_time="1"
    local enable_vthreads="1"
    local enable_mid_vthreads="0"
    local enable_gc="1"
    local method_timing=""
    local tag=""
    local out_dir=""
    local rec_name="ops_prof"
    local force="0"
    local keep="${PROFILE_RETENTION_COUNT:-20}"
    local top_n="40"
    local live_histo="0"
    local allow_prod="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)         [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            -d|--duration)    [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; duration="$2"; shift 2 ;;
            -s|--settings)    [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; settings="$2"; shift 2 ;;
            --no-cpu-time)    enable_cpu_time="0"; shift ;;
            --no-vthreads)    enable_vthreads="0"; shift ;;
            --mid-vthreads)   enable_mid_vthreads="1"; shift ;;
            --no-gc)          enable_gc="0"; shift ;;
            --method-timing)  [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; method_timing="$2"; shift 2 ;;
            --tag)            [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; tag="$2"; shift 2 ;;
            -o|--out)         [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; out_dir="$2"; shift 2 ;;
            --name)           [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; rec_name="$2"; shift 2 ;;
            --force)          force="1"; shift ;;
            --keep)           [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; keep="$2"; shift 2 ;;
            --top)            [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; top_n="$2"; shift 2 ;;
            --live)           live_histo="1"; shift ;;
            --allow-prod)     allow_prod="1"; shift ;;
            -h|--help)        usage; exit 0 ;;
            *)                die "未知选项: $1" ;;
        esac
    done

    [[ "$rec_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$rec_name" != *".."* ]] || die "非法 JFR 录制名称（须以字母/数字开头，仅允许字母/数字/._- 且禁止 ..）: ${rec_name}"
    if [[ ! "$keep" =~ ^[0-9]+$ ]] || (( 10#$keep < 1 )); then
        die "无效的保留份数 --keep / PROFILE_RETENTION_COUNT: ${keep}（必须是正整数）"
    fi
    keep="$((10#$keep))"
    if [[ ! "$duration" =~ ^[0-9]+$ ]]; then
        die "无效的采样时长 --duration: ${duration}（必须是非负整数秒）"
    fi
    duration="$((10#$duration))"
    if [[ "$action" == "capture" && "$duration" -lt 1 ]]; then
        die "无效的采样时长 --duration: ${duration}（capture 模式必须是正整数秒；持续录制请使用 jfr-start --duration 0）"
    fi
    if [[ ! "$top_n" =~ ^[0-9]+$ ]] || (( 10#$top_n < 1 )); then
        die "无效的 --top 参数: ${top_n}（必须是正整数）"
    fi
    top_n="$((10#$top_n))"

    local service
    service="$(normalize_service_name "$raw_service")"
    [[ "$service" != "all" ]] || die "profile.sh 请指定单个服务名（gameserver|crossserver|loginserver）"

    load_ops_config "$service" "$env_name"

    case "$action" in
        capture)    do_capture "$duration" "$settings" "$enable_cpu_time" "$enable_vthreads" "$enable_mid_vthreads" "$enable_gc" "$method_timing" "$tag" "$out_dir" "$allow_prod" "$live_histo" ;;
        vthreads)   do_vthreads "$tag" "$out_dir" "$allow_prod" ;;
        heap-histo) do_heap_histo "$top_n" "$tag" "$out_dir" "$allow_prod" "$live_histo" ;;
        jfr-start)  do_jfr_start "$rec_name" "$settings" "$duration" "$enable_cpu_time" "$method_timing" "$tag" "$out_dir" "$allow_prod" "$force" ;;
        jfr-stop)   do_jfr_stop "$rec_name" "$out_dir" ;;
        jfr-status) do_jfr_status ;;
        analyze)    do_analyze "$jfr_target" "$out_dir" ;;
        list)       do_list ;;
        prune)      do_prune "$keep" ;;
        *)          die "不支持的 profile 操作: ${action}" ;;
    esac
}

main "$@"
