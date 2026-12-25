"""通用、项目无关的只读游戏服务端 Log MCP Server（stdio JSON-RPC 2.0，零第三方依赖）。

环境变量配置:
  LOG_BACKEND      后端类型，默认 victorialogs（后续可扩展 clickhouse/sls/cls/es）
  LOG_BACKEND_URL  后端 HTTP 地址，例如 http://192.168.109.130:9428（仅允许 http/https）
  LOG_DEFAULT_ENV  默认环境过滤，例如 test / prod（留空则查询全部环境）
  LOG_DEFAULT_TZ   无时区偏移时间戳的默认解析时区（如 +08:00 / Z / UTC，默认 UTC）
  LOG_AUTH_HEADER  可选认证头；自定义 Header 须含空格（如 "X-Api-Key: secret"、"Authorization: Bearer xxx"），不含空格的 "key_id:secret" 按裸 Bearer Token 处理
  LOG_AUTH_USER        可选 Basic Auth 用户名（当 LOG_AUTH_HEADER 为空时与 LOG_AUTH_PASS 组合使用）
  LOG_AUTH_PASS        可选 Basic Auth 密码
  LOG_TIMEOUT_SEC      单次 HTTP 查询超时秒数，默认 15
  LOG_ALLOW_ENV_PROXY  是否允许继承宿主机 HTTP_PROXY/HTTPS_PROXY 环境变量，默认 false（防内网鉴权头泄露至外部代理）
"""

from __future__ import annotations

import base64
import json
import math
import os
import re
import sys
from datetime import datetime, timedelta, timezone
from typing import Any

# 允许直接通过 `python ops/log-mcp/server.py` 运行
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from backends.base import LogBackend
from backends.victorialogs import VictoriaLogsBackend, mask_sensitive

PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "game-ops-log-mcp", "version": "1.0.0"}
_MAX_WINDOW_HOURS = 168  # 最多允许单次查询 7 天窗口，防误查拖慢存储
_MAX_LIMIT = 500
_MAX_AGGREGATE_LIMIT = 100
_MAX_STDIO_LINE_CHARS = 1024 * 1024  # 1 MiB 单行 JSON-RPC 帧保护上限
_TZ_OFFSET_PATTERN = re.compile(r"^([+-])([0-9]{2}):?([0-9]{2})$")


def _parse_bool(raw: Any, default: bool) -> bool:
    """严格解析布尔参数，避免字符串 "false" 或 NaN/非有限浮点被误判为 True。"""
    if raw is None:
        return default
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, int):
        if raw in (0, 1):
            return raw == 1
        raise ValueError(f"非法布尔参数值: {raw!r}，允许值为 true / false")
    if isinstance(raw, float):
        if not math.isfinite(raw) or raw not in (0.0, 1.0):
            raise ValueError(f"非法布尔参数值: {raw!r}，允许值为 true / false")
        return raw == 1.0
    if isinstance(raw, str):
        text = raw.strip().lower()
        if not text:
            return default
        if text in ("true", "1", "yes", "on"):
            return True
        if text in ("false", "0", "no", "off"):
            return False
    raise ValueError(f"非法布尔参数值: {raw!r}，允许值为 true / false")


_MAX_TIMEOUT_SEC = 300


_ASCII_INT_PATTERN = re.compile(r"^[+-]?[0-9]+\Z")
_ISO_FRAC_SEC_PATTERN = re.compile(r"(\d{2}:\d{2}:\d{2})\.(\d+)")


def _parse_timeout_sec(raw: str | None, default: int = 15) -> int:
    """解析并校验单次 HTTP 超时秒数，限制在 [1, 300] 秒。"""
    text = (raw or "").strip()
    if not text:
        return default
    if not _ASCII_INT_PATTERN.match(text):
        raise ValueError(f"非法 LOG_TIMEOUT_SEC={raw!r}，必须是 1..{_MAX_TIMEOUT_SEC} 之间的纯 ASCII 整数")
    if text[0] == "-":
        raise ValueError(f"LOG_TIMEOUT_SEC 超出范围: 不能为负数，允许范围为 1..{_MAX_TIMEOUT_SEC}")
    digits = text.lstrip("+").lstrip("0")
    if not digits:
        raise ValueError(f"LOG_TIMEOUT_SEC 超出范围: 0，允许范围为 1..{_MAX_TIMEOUT_SEC}")
    if len(digits) > 9:
        raise ValueError(f"LOG_TIMEOUT_SEC 超出范围: 过大，允许范围为 1..{_MAX_TIMEOUT_SEC}")
    val = int(digits)
    if not (1 <= val <= _MAX_TIMEOUT_SEC):
        raise ValueError(f"LOG_TIMEOUT_SEC 超出范围: {val}，允许范围为 1..{_MAX_TIMEOUT_SEC}")
    return val


def _parse_default_tz(raw: str | None = None) -> timezone:
    """解析 LOG_DEFAULT_TZ（支持 UTC / Z / +HH:MM / -HH:MM），缺省返回 UTC。"""
    text = (os.environ.get("LOG_DEFAULT_TZ", "") if raw is None else raw).strip()
    if not text or text.upper() in ("UTC", "Z"):
        return timezone.utc
    match = _TZ_OFFSET_PATTERN.match(text)
    if not match:
        raise ValueError(f"非法 LOG_DEFAULT_TZ={text!r}，允许格式为 UTC / Z / +08:00 / -05:00")
    sign, hours_s, mins_s = match.groups()
    hours, mins = int(hours_s), int(mins_s)
    if hours > 14 or (hours == 14 and mins > 0) or mins > 59:
        raise ValueError(f"非法 LOG_DEFAULT_TZ={text!r}，偏移超出范围 (±14:00)")
    delta = timedelta(hours=hours, minutes=mins)
    if sign == "-":
        delta = -delta
    return timezone(delta)


def build_backend() -> LogBackend:
    """根据环境变量创建日志查询后端实例。"""
    backend_name = os.environ.get("LOG_BACKEND", "victorialogs").strip().lower()
    base_url = os.environ.get("LOG_BACKEND_URL", "http://127.0.0.1:9428").strip()
    default_env = os.environ.get("LOG_DEFAULT_ENV", "").strip() or None
    # 启动期预检 LOG_DEFAULT_TZ 合法性，避免配置错误延迟到查询阶段才暴露
    _parse_default_tz()
    auth_header = os.environ.get("LOG_AUTH_HEADER", "").strip() or None
    auth_user = os.environ.get("LOG_AUTH_USER", "").strip()
    auth_pass = os.environ.get("LOG_AUTH_PASS", "")
    if auth_header:
        if auth_user or auth_pass.strip():
            print(
                "[log-mcp] WARNING: 同时配置了 LOG_AUTH_HEADER 与 LOG_AUTH_USER/LOG_AUTH_PASS，将优先使用 LOG_AUTH_HEADER，忽略 Basic Auth",
                file=sys.stderr,
            )
    else:
        if bool(auth_user) != bool(auth_pass.strip()):
            raise ValueError("LOG_AUTH_USER 与 LOG_AUTH_PASS 必须同时配置（且密码不可为空白），禁止单边配置导致静默无鉴权")
        if auth_user and auth_pass:
            if ":" in auth_user:
                raise ValueError("非法 LOG_AUTH_USER：RFC 7617 Basic Auth 用户名禁止包含 ':'")
            token = base64.b64encode(f"{auth_user}:{auth_pass}".encode("utf-8")).decode("ascii")
            auth_header = f"Authorization: Basic {token}"
    timeout_sec = _parse_timeout_sec(os.environ.get("LOG_TIMEOUT_SEC"))
    allow_env_proxy = _parse_bool(os.environ.get("LOG_ALLOW_ENV_PROXY"), False)

    if backend_name == "victorialogs":
        return VictoriaLogsBackend(
            base_url=base_url,
            default_env=default_env,
            auth_header=auth_header,
            timeout_sec=timeout_sec,
            allow_env_proxy=allow_env_proxy,
        )
    raise ValueError(
        f"不支持的 LOG_BACKEND={backend_name!r}，当前已实现: victorialogs"
    )


def _default_window(hours: int = 24) -> tuple[str, str]:
    now = datetime.now(timezone.utc)
    start = now - timedelta(hours=hours)
    return start.isoformat().replace("+00:00", "Z"), now.isoformat().replace("+00:00", "Z")


def _clamp_limit(raw_limit: Any, default: int = 100, max_limit: int = _MAX_LIMIT) -> int:
    if raw_limit is None:
        return default
    if isinstance(raw_limit, (bool, float)):
        raise ValueError(f"非法 limit 参数: 必须为正整数，收到 {type(raw_limit).__name__} ({raw_limit!r})")
    if isinstance(raw_limit, int):
        val = raw_limit
    elif isinstance(raw_limit, str):
        text = raw_limit.strip()
        if not text:
            return default
        if not _ASCII_INT_PATTERN.match(text):
            raise ValueError(f"非法 limit 参数: 必须为纯 ASCII 正整数，收到 {raw_limit!r}")
        sign = ""
        digits = text
        if digits[0] in ("+", "-"):
            sign, digits = digits[0], digits[1:]
        digits = digits.lstrip("0")
        if not digits:
            raise ValueError(f"非法 limit 参数: 必须 >= 1，收到 {raw_limit!r}")
        if sign == "-":
            raise ValueError(f"非法 limit 参数: 必须 >= 1，收到 {raw_limit!r}")
        if len(digits) > 18:
            return max_limit
        val = int(digits)
    else:
        raise ValueError(f"非法 limit 参数: 必须为正整数，收到 {type(raw_limit).__name__}")
    if val < 1:
        raise ValueError(f"非法 limit 参数: 必须 >= 1，收到 {val}")
    return min(val, max_limit)


def _parse_iso_time(raw: str, field_name: str, default_tz: timezone | None = None) -> datetime:
    """解析 ISO-8601 / RFC3339 时间字符串（兼容末尾 Z 及 Python 3.10 任意位小数秒），无时区偏移时按 LOG_DEFAULT_TZ（默认 UTC）解析。"""
    normalized = raw[:-1] + "+00:00" if raw.endswith(("Z", "z")) else raw
    # Python 3.10 的 datetime.fromisoformat 仅支持 0/3/6 位小数秒，统一归一化为 6 位微秒
    normalized = _ISO_FRAC_SEC_PATTERN.sub(
        lambda m: f"{m.group(1)}.{m.group(2)[:6].ljust(6, '0')}",
        normalized,
        count=1,
    )
    try:
        dt = datetime.fromisoformat(normalized)
    except ValueError as exc:
        raise ValueError(f"非法时间格式 {field_name}={raw!r}，请使用带时区的 ISO-8601 / RFC3339 格式（如 2026-12-20T14:00:00+08:00 或 Z）") from exc
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=default_tz or _parse_default_tz())
    return dt


def _resolve_time_window(args: dict[str, Any], default_hours: int = 24) -> tuple[str, str]:
    default_start, default_end = _default_window(default_hours)
    default_tz = _parse_default_tz()
    start = _parse_optional_str(args, "start_time") or default_start
    end = _parse_optional_str(args, "end_time") or default_end
    start_dt = _parse_iso_time(start, "start_time", default_tz)
    end_dt = _parse_iso_time(end, "end_time", default_tz)
    delta = end_dt - start_dt
    if delta <= timedelta(0):
        raise ValueError(f"时间窗非法: end_time ({end}) 必须晚于 start_time ({start})")
    max_delta = timedelta(hours=_MAX_WINDOW_HOURS)
    if delta > max_delta:
        hours = delta.total_seconds() / 3600
        hours_str = f">{_MAX_WINDOW_HOURS}h" if f"{hours:.2f}" == f"{_MAX_WINDOW_HOURS:.2f}" else f"{hours:.2f}h"
        raise ValueError(
            f"时间窗超过上限: 当前 {hours_str}，最大允许 {_MAX_WINDOW_HOURS}h（7天）"
        )
    try:
        start_utc = start_dt.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
        end_utc = end_dt.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
    except OverflowError as exc:
        raise ValueError(f"时间参数超出 UTC 可表示范围 (start={start!r}, end={end!r})") from exc
    return start_utc, end_utc


_TIME_PARAM_DESC_START = "开始时间（强烈建议带时区偏移如 2026-12-20T14:00:00+08:00 或 Z；缺省时区按 LOG_DEFAULT_TZ/默认 UTC 解析；默认近 24h）"
_TIME_PARAM_DESC_START_48H = "开始时间（强烈建议带时区偏移如 2026-12-20T14:00:00+08:00 或 Z；缺省时区按 LOG_DEFAULT_TZ/默认 UTC 解析；默认近 48h）"
_TIME_PARAM_DESC_END = "结束时间（强烈建议带时区偏移如 2026-12-20T16:00:00+08:00 或 Z；缺省时区按 LOG_DEFAULT_TZ/默认 UTC 解析；默认当前时间）"

TOOL_DEFINITIONS: list[dict[str, Any]] = [
    {
        "name": "log_health",
        "description": "检查集中日志库连通性，并按 env / service / node_id / log_type 统计指定时间窗（默认近 24h）内的可查日志流数量。",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "env": {"type": "string", "description": "可选环境名，例如 test 或 prod"},
                "start_time": {"type": "string", "description": _TIME_PARAM_DESC_START},
                "end_time": {"type": "string", "description": _TIME_PARAM_DESC_END},
            },
        },
    },
    {
        "name": "get_player_timeline",
        "description": "按时间顺序获取指定玩家或账号跨所有节点（Login/Game/Cross）的结构化日志时间线（player_id 与 account_id 至少填一个；同时提供时自动关联该账号下无 player_id 的登录服日志），可选混排 BI 流水对账。",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "player_id": {"type": "string", "description": "玩家 ID 字符串（与 account_id 至少填一个；建议传字符串避免 64 位 ID 精度丢失）"},
                "account_id": {"type": "string", "description": "账号 ID 字符串（适用于创角前登录/鉴权失败排查，与 player_id 至少填一个）"},
                "start_time": {"type": "string", "description": _TIME_PARAM_DESC_START},
                "end_time": {"type": "string", "description": _TIME_PARAM_DESC_END},
                "env": {"type": "string", "description": "可选环境名"},
                "include_bi": {"type": "boolean", "description": "是否混排 BI 业务流水日志（money/item/recharge 等），默认 false"},
                "levels": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "可选日志级别过滤，如 [\"WARN\", \"ERROR\"]",
                },
                "order": {
                    "type": "string",
                    "enum": ["latest", "asc", "desc"],
                    "description": "排序策略：latest（默认，取最新 limit 条后按时间正序返回）、asc（最早优先）、desc（最新优先倒序）",
                },
                "limit": {"type": "integer", "description": "返回最大条数（默认 100，上限 500）"},
            },
        },
    },
    {
        "name": "get_trace_detail",
        "description": "根据 trace_id 拉取单次请求在所有进程中的完整上下游调用日志。",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["trace_id"],
            "properties": {
                "trace_id": {"type": "string", "description": "链路追踪 ID"},
                "start_time": {"type": "string", "description": _TIME_PARAM_DESC_START_48H},
                "end_time": {"type": "string", "description": _TIME_PARAM_DESC_END},
                "env": {"type": "string", "description": "可选环境名"},
                "limit": {"type": "integer", "description": "返回最大条数（默认 200，上限 500）"},
            },
        },
    },
    {
        "name": "search_by_code_anchor",
        "description": "从源码中的 Logger/类名或关键日志文案反查全服命中日志（logger_or_class 与 keyword 至少填一个），适合 AI 读代码后直接搜证据。",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "logger_or_class": {"type": "string", "description": "类名或 Logger 片段（子串匹配，自动转义 $ 等正则特殊字符，如 PlayerHandler 或 VertxThirdPartyConfirmReq$WechatAuthHandler）"},
                "keyword": {"type": "string", "description": "日志正文关键字"},
                "start_time": {"type": "string", "description": _TIME_PARAM_DESC_START},
                "end_time": {"type": "string", "description": _TIME_PARAM_DESC_END},
                "env": {"type": "string", "description": "可选环境名"},
                "level": {"type": "string", "description": "可选级别过滤：INFO / WARN / ERROR"},
                "server_id": {"type": "string", "description": "可选逻辑区服 ID 字符串"},
                "node_id": {"type": "string", "description": "可选物理节点 ID（如 game_test / login_test）"},
                "search_stack": {"type": "boolean", "description": "keyword 是否同时检索异常堆栈 stack 与异常类名 err_class（默认 true）"},
                "match_mode": {
                    "type": "string",
                    "enum": ["auto", "word", "substring"],
                    "description": "关键字匹配模式：auto（默认，对中文/非 ASCII 自动启用 RE2 字面量子串匹配，ASCII 走词项索引）、word（词项/短语匹配）、substring（强制子串匹配）",
                },
                "limit": {"type": "integer", "description": "返回最大条数（默认 100，上限 500）"},
            },
        },
    },
    {
        "name": "aggregate_errors",
        "description": "按 service / node_id / level / logger / err_class 聚合 WARN/ERROR 日志次数、最近出现时间，并附带脱敏截断后的 sample_msg 与 sample_trace_id（注意：sample_msg 与 sample_trace_id 为 LogsQL 各列独立取样，二者未必出自同一条日志）。",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "start_time": {"type": "string", "description": _TIME_PARAM_DESC_START},
                "end_time": {"type": "string", "description": _TIME_PARAM_DESC_END},
                "env": {"type": "string", "description": "可选环境名"},
                "node_id": {"type": "string", "description": "可选物理节点 ID"},
                "server_id": {"type": "string", "description": "可选逻辑区服 ID 字符串"},
                "limit": {"type": "integer", "description": "返回聚合分组上限（默认 30，上限 100）"},
            },
        },
    },
    {
        "name": "locate_player_nodes",
        "description": "定位指定玩家或账号在时间窗内活跃过的全部物理节点（node_id）、逻辑区服及首末活跃时间（player_id 与 account_id 至少填一个；同时提供时自动关联该账号下无 player_id 的登录服日志）。",
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "player_id": {"type": "string", "description": "玩家 ID 字符串（与 account_id 至少填一个）"},
                "account_id": {"type": "string", "description": "账号 ID 字符串（与 player_id 至少填一个）"},
                "start_time": {"type": "string", "description": _TIME_PARAM_DESC_START},
                "end_time": {"type": "string", "description": _TIME_PARAM_DESC_END},
                "env": {"type": "string", "description": "可选环境名"},
            },
        },
    },
]

_TOOL_ALLOWED_KEYS: dict[str, set[str]] = {
    t["name"]: set(t["inputSchema"]["properties"].keys())
    for t in TOOL_DEFINITIONS
}


def _parse_optional_str(
    args: dict[str, Any],
    key: str,
    *,
    allow_int: bool = False,
) -> str | None:
    """严格校验可选字符串参数；allow_int=True 时兼容数字 ID（拒绝 bool/list/dict）。"""
    raw = args.get(key)
    if raw is None:
        return None
    if isinstance(raw, bool):
        raise ValueError(f"非法参数 {key}: 必须为字符串，收到 bool ({raw!r})")
    if isinstance(raw, str):
        if allow_int and any(ord(c) < 0x20 or ord(c) == 0x7F for c in raw):
            raise ValueError(f"非法参数 {key}: 禁止包含控制字符")
        text = raw.strip()
        if allow_int and text and re.fullmatch(r"[+-][0-9]+", text):
            raise ValueError(f"非法参数 {key}: 必须为无符号非负整数，收到 {text!r}")
        return text or None
    if allow_int and isinstance(raw, int):
        if raw < 0:
            raise ValueError(f"非法参数 {key}: 必须为非负整数，收到 {raw}")
        return str(raw)
    raise ValueError(f"非法参数 {key}: 必须为字符串，收到 {type(raw).__name__}")


def _parse_levels(raw: Any) -> list[str] | None:
    """严格校验 levels 必须为非空字符串数组，避免误传字符串被按字符拆解静默查空。"""
    if raw is None:
        return None
    if not isinstance(raw, list):
        raise ValueError(
            f"非法参数 levels: 必须为字符串数组（如 [\"WARN\", \"ERROR\"]），收到 {type(raw).__name__}"
        )
    parsed: list[str] = []
    if len(raw) > 16:
        raise ValueError(f"非法参数 levels: 最多支持 16 个级别，收到 {len(raw)} 个")
    for idx, item in enumerate(raw):
        if not isinstance(item, str) or not item.strip():
            raise ValueError(f"非法参数 levels[{idx}]: 必须为非空字符串，收到 {item!r}")
        text = item.strip()
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", text):
            raise ValueError(f"非法参数 levels[{idx}]: 仅允许 1..32 位字母/数字/_/-，收到 {text!r}")
        parsed.append(text)
    return parsed or None


def call_tool(backend: LogBackend, name: str, arguments: dict[str, Any] | None) -> dict[str, Any]:
    """统一分发只读工具调用。"""
    if arguments is None:
        args: dict[str, Any] = {}
    elif isinstance(arguments, dict):
        args = arguments
    else:
        raise ValueError(f"非法工具参数: arguments 必须为 JSON 对象，收到 {type(arguments).__name__}")
    allowed = _TOOL_ALLOWED_KEYS.get(name)
    if allowed is None:
        raise ValueError(f"未知工具: {name}")
    unknown_keys = sorted(k for k in args.keys() if k not in allowed)
    if unknown_keys:
        raise ValueError(f"工具 {name} 收到未知参数: {', '.join(unknown_keys)}")

    if name == "log_health":
        start, end = _resolve_time_window(args, default_hours=24)
        return backend.health(env=_parse_optional_str(args, "env"), start_time=start, end_time=end)
    if name == "get_player_timeline":
        player_id = _parse_optional_str(args, "player_id", allow_int=True)
        account_id = _parse_optional_str(args, "account_id", allow_int=True)
        if not player_id and not account_id:
            raise ValueError("缺少必填参数: player_id 或 account_id 至少提供其一")
        raw_order = args.get("order")
        if raw_order is None:
            order = "latest"
        elif isinstance(raw_order, str):
            order = raw_order.strip().lower()
            if order not in ("latest", "asc", "desc"):
                raise ValueError(f"非法 order 参数: {raw_order!r}，允许值为 latest / asc / desc")
        else:
            raise ValueError(f"非法参数 order: 必须为字符串，收到 {type(raw_order).__name__}")
        levels = _parse_levels(args.get("levels"))
        start, end = _resolve_time_window(args)
        return backend.get_player_timeline(
            player_id=player_id,
            account_id=account_id,
            start_time=start,
            end_time=end,
            env=_parse_optional_str(args, "env"),
            include_bi=_parse_bool(args.get("include_bi"), False),
            levels=levels,
            limit=_clamp_limit(args.get("limit"), 100),
            order=order,
        )
    if name == "get_trace_detail":
        trace_id = _parse_optional_str(args, "trace_id")
        if not trace_id:
            raise ValueError("缺少必填参数: trace_id")
        start, end = _resolve_time_window(args, default_hours=48)
        return backend.get_trace_detail(
            trace_id=trace_id,
            start_time=start,
            end_time=end,
            env=_parse_optional_str(args, "env"),
            limit=_clamp_limit(args.get("limit"), 200),
        )
    if name == "search_by_code_anchor":
        logger_or_class = _parse_optional_str(args, "logger_or_class")
        keyword = _parse_optional_str(args, "keyword")
        if not logger_or_class and not keyword:
            raise ValueError("search_by_code_anchor 至少需要提供 logger_or_class 或 keyword 之一")
        raw_match_mode = args.get("match_mode")
        if raw_match_mode is None:
            match_mode = "auto"
        elif isinstance(raw_match_mode, str):
            match_mode = raw_match_mode.strip().lower()
            if match_mode not in ("auto", "word", "substring"):
                raise ValueError(f"非法 match_mode 参数: {raw_match_mode!r}，允许值为 auto / word / substring")
        else:
            raise ValueError(f"非法参数 match_mode: 必须为字符串，收到 {type(raw_match_mode).__name__}")
        level = _parse_optional_str(args, "level")
        if level is not None and not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", level):
            raise ValueError(f"非法 level 参数: {level!r}，仅允许 1..32 位字母/数字/_/-")
        start, end = _resolve_time_window(args)
        return backend.search_by_code_anchor(
            logger_or_class=logger_or_class,
            keyword=keyword,
            start_time=start,
            end_time=end,
            env=_parse_optional_str(args, "env"),
            level=level,
            server_id=_parse_optional_str(args, "server_id", allow_int=True),
            node_id=_parse_optional_str(args, "node_id"),
            search_stack=_parse_bool(args.get("search_stack"), True),
            limit=_clamp_limit(args.get("limit"), 100),
            match_mode=match_mode,
        )
    if name == "aggregate_errors":
        start, end = _resolve_time_window(args)
        return backend.aggregate_errors(
            start_time=start,
            end_time=end,
            env=_parse_optional_str(args, "env"),
            node_id=_parse_optional_str(args, "node_id"),
            server_id=_parse_optional_str(args, "server_id", allow_int=True),
            limit=_clamp_limit(args.get("limit"), 30, _MAX_AGGREGATE_LIMIT),
        )
    if name == "locate_player_nodes":
        player_id = _parse_optional_str(args, "player_id", allow_int=True)
        account_id = _parse_optional_str(args, "account_id", allow_int=True)
        if not player_id and not account_id:
            raise ValueError("缺少必填参数: player_id 或 account_id 至少提供其一")
        start, end = _resolve_time_window(args)
        return backend.locate_player_nodes(
            player_id=player_id,
            account_id=account_id,
            start_time=start,
            end_time=end,
            env=_parse_optional_str(args, "env"),
        )
    raise ValueError(f"未知工具: {name}")


def _is_valid_rpc_id(val: Any) -> bool:
    """JSON-RPC 2.0 合法请求 id 仅允许非 bool 的 int 或不含孤立代理项的 str。"""
    if isinstance(val, str):
        return not any(0xD800 <= ord(c) <= 0xDFFF for c in val)
    return isinstance(val, int) and not isinstance(val, bool)


def handle_rpc_request(backend: LogBackend, req: Any) -> dict[str, Any] | None:
    """处理单条 MCP JSON-RPC 2.0 消息；合法通知类消息返回 None。"""
    if not isinstance(req, dict):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: expected JSON object"},
        }
    has_id = "id" in req
    raw_id = req.get("id") if has_id else None
    safe_err_id = raw_id if (has_id and _is_valid_rpc_id(raw_id)) else None

    if req.get("jsonrpc") != "2.0":
        return {
            "jsonrpc": "2.0",
            "id": safe_err_id,
            "error": {"code": -32600, "message": "Invalid Request: jsonrpc must be '2.0'"},
        }
    method = req.get("method")
    if not isinstance(method, str) or not method.strip():
        return {
            "jsonrpc": "2.0",
            "id": safe_err_id,
            "error": {"code": -32600, "message": "Invalid Request: method must be a non-empty string"},
        }
    # 严格按 JSON-RPC 2.0 区分合法通知（无 id 键）与畸形请求（非法 id 类型 / null）
    if not has_id:
        return None
    if not _is_valid_rpc_id(raw_id):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: id must be a string or integer"},
        }
    req_id = raw_id

    raw_params = req.get("params")
    if raw_params is not None and not isinstance(raw_params, dict):
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32602, "message": "Invalid params: expected JSON object"},
        }
    params = raw_params or {}

    try:
        if method == "initialize":
            result: dict[str, Any] = {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": SERVER_INFO,
            }
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOL_DEFINITIONS}
        elif method == "tools/call":
            tool_name = params.get("name")
            if not isinstance(tool_name, str) or not tool_name.strip():
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32602, "message": "Invalid params: tool name must be a non-empty string"},
                }
            if not any(t["name"] == tool_name for t in TOOL_DEFINITIONS):
                safe_tool = mask_sensitive(tool_name[:128])
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32602, "message": f"Invalid params: Unknown tool: {safe_tool}"},
                }
            raw_args = params.get("arguments")
            if raw_args is not None and not isinstance(raw_args, dict):
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32602, "message": "Invalid params: arguments must be a JSON object"},
                }
            tool_args = raw_args or {}
            try:
                data = call_tool(backend, tool_name, tool_args)
                result = {
                    "content": [{"type": "text", "text": json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False)}],
                    "isError": False,
                }
            except Exception as exc:
                result = {
                    "content": [{"type": "text", "text": f"工具执行失败: {mask_sensitive(str(exc))}"}],
                    "isError": True,
                }
        else:
            safe_method = mask_sensitive(method[:128])
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {safe_method}"},
            }
        return {"jsonrpc": "2.0", "id": req_id, "result": result}
    except Exception as exc:
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32603, "message": mask_sensitive(str(exc))},
        }


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"非标准 JSON 常量: {token}")


def run_stdio_server(backend: LogBackend) -> None:
    """运行标准 stdio 行分隔 JSON-RPC MCP 服务循环（带单行长度上限与深度递归保护）。"""
    for stream in (sys.stdin, sys.stdout):
        reconfigure = getattr(stream, "reconfigure", None)
        if callable(reconfigure):
            try:
                reconfigure(encoding="utf-8", errors="replace")
            except (OSError, ValueError):
                pass
    try:
        while True:
            chunk = sys.stdin.readline(_MAX_STDIO_LINE_CHARS + 1)
            if not chunk:
                break
            if len(chunk) > _MAX_STDIO_LINE_CHARS and not chunk.endswith("\n"):
                # 完整排空超长行直至换行或 EOF，避免尾部残余串入下一帧
                while True:
                    discard = sys.stdin.readline(65536)
                    if not discard or discard.endswith("\n"):
                        break
                err_resp = {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32600, "message": f"Invalid Request: line exceeds {_MAX_STDIO_LINE_CHARS} chars"},
                }
                sys.stdout.write(json.dumps(err_resp, ensure_ascii=False, allow_nan=False) + "\n")
                sys.stdout.flush()
                continue

            line = chunk.strip().lstrip("\ufeff").strip()
            if not line:
                continue
            try:
                req = json.loads(line, parse_constant=_reject_json_constant)
            except (json.JSONDecodeError, RecursionError, ValueError) as exc:
                err_resp = {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32700, "message": f"Parse error: {mask_sensitive(str(exc))}"},
                }
                sys.stdout.write(json.dumps(err_resp, ensure_ascii=False, allow_nan=False) + "\n")
                sys.stdout.flush()
                continue

            resp = handle_rpc_request(backend, req)
            if resp is not None:
                sys.stdout.write(json.dumps(resp, ensure_ascii=False, allow_nan=False) + "\n")
                sys.stdout.flush()
    except BrokenPipeError:
        return


if __name__ == "__main__":
    run_stdio_server(build_backend())
