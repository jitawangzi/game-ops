"""通用、项目无关的只读游戏服务端 Log MCP Server（stdio JSON-RPC 2.0，零第三方依赖）。

环境变量配置:
  LOG_BACKEND      后端类型，默认 victorialogs（后续可扩展 clickhouse/sls/cls/es）
  LOG_BACKEND_URL  后端 HTTP 地址，例如 http://192.168.109.130:9428
  LOG_DEFAULT_ENV  默认环境过滤，例如 test / prod（留空则查询全部环境）
  LOG_AUTH_HEADER  可选认证头；自定义 Header 须含空格（如 "X-Api-Key: secret"、"Authorization: Bearer xxx"），不含空格的 "key_id:secret" 按裸 Bearer Token 处理
  LOG_AUTH_USER    可选 Basic Auth 用户名（当 LOG_AUTH_HEADER 为空时与 LOG_AUTH_PASS 组合使用）
  LOG_AUTH_PASS    可选 Basic Auth 密码
  LOG_TIMEOUT_SEC  单次 HTTP 查询超时秒数，默认 15
"""

from __future__ import annotations

import base64
import json
import os
import sys
from datetime import datetime, timedelta, timezone
from typing import Any

# 允许直接通过 `python ops/log-mcp/server.py` 运行
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from backends.base import LogBackend
from backends.victorialogs import VictoriaLogsBackend

PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "game-ops-log-mcp", "version": "1.0.0"}
_MAX_WINDOW_HOURS = 168  # 最多允许单次查询 7 天窗口，防误查拖慢存储
_MAX_LIMIT = 500
_MAX_AGGREGATE_LIMIT = 100


def _parse_bool(raw: Any, default: bool) -> bool:
    """严格解析布尔参数，避免字符串 "false" 被 Python bool() 误判为 True。"""
    if raw is None:
        return default
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, (int, float)):
        return raw != 0
    if isinstance(raw, str):
        text = raw.strip().lower()
        if text in ("true", "1", "yes", "on"):
            return True
        if text in ("false", "0", "no", "off", ""):
            return False
    raise ValueError(f"非法布尔参数值: {raw!r}，允许值为 true / false")


_MAX_TIMEOUT_SEC = 300


def _parse_timeout_sec(raw: str | None, default: int = 15) -> int:
    """解析并校验单次 HTTP 超时秒数，限制在 [1, 300] 秒。"""
    text = (raw or "").strip()
    if not text:
        return default
    try:
        val = int(text)
    except ValueError as exc:
        raise ValueError(f"非法 LOG_TIMEOUT_SEC={raw!r}，必须是 1..{_MAX_TIMEOUT_SEC} 之间的整数") from exc
    if not (1 <= val <= _MAX_TIMEOUT_SEC):
        raise ValueError(f"LOG_TIMEOUT_SEC 超出范围: {val}，允许范围为 1..{_MAX_TIMEOUT_SEC}")
    return val


def build_backend() -> LogBackend:
    """根据环境变量创建日志查询后端实例。"""
    backend_name = os.environ.get("LOG_BACKEND", "victorialogs").strip().lower()
    base_url = os.environ.get("LOG_BACKEND_URL", "http://127.0.0.1:9428").strip()
    default_env = os.environ.get("LOG_DEFAULT_ENV", "").strip() or None
    auth_header = os.environ.get("LOG_AUTH_HEADER", "").strip() or None
    if not auth_header:
        auth_user = os.environ.get("LOG_AUTH_USER", "").strip()
        auth_pass = os.environ.get("LOG_AUTH_PASS", "")
        if bool(auth_user) != bool(auth_pass):
            raise ValueError("LOG_AUTH_USER 与 LOG_AUTH_PASS 必须同时配置，禁止单边配置导致静默无鉴权")
        if auth_user and auth_pass:
            token = base64.b64encode(f"{auth_user}:{auth_pass}".encode("utf-8")).decode("ascii")
            auth_header = f"Authorization: Basic {token}"
    timeout_sec = _parse_timeout_sec(os.environ.get("LOG_TIMEOUT_SEC"))

    if backend_name == "victorialogs":
        return VictoriaLogsBackend(
            base_url=base_url,
            default_env=default_env,
            auth_header=auth_header,
            timeout_sec=timeout_sec,
        )
    raise ValueError(
        f"不支持的 LOG_BACKEND={backend_name!r}，当前已实现: victorialogs"
    )


def _default_window(hours: int = 24) -> tuple[str, str]:
    now = datetime.now(timezone.utc)
    start = now - timedelta(hours=hours)
    return start.isoformat().replace("+00:00", "Z"), now.isoformat().replace("+00:00", "Z")


def _clamp_limit(raw_limit: Any, default: int = 100, max_limit: int = _MAX_LIMIT) -> int:
    if isinstance(raw_limit, bool):
        raise ValueError(f"非法 limit 参数: 必须为整数，收到 bool ({raw_limit!r})")
    try:
        val = int(raw_limit) if raw_limit is not None else default
    except (TypeError, ValueError):
        val = default
    return max(1, min(val, max_limit))


def _parse_iso_time(raw: str, field_name: str) -> datetime:
    """解析 ISO-8601 / RFC3339 时间字符串（兼容末尾 Z），缺省时区视为 UTC。"""
    normalized = raw[:-1] + "+00:00" if raw.endswith(("Z", "z")) else raw
    try:
        dt = datetime.fromisoformat(normalized)
    except ValueError as exc:
        raise ValueError(f"非法时间格式 {field_name}={raw!r}，请使用 ISO-8601 / RFC3339 格式") from exc
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def _resolve_time_window(args: dict[str, Any], default_hours: int = 24) -> tuple[str, str]:
    default_start, default_end = _default_window(default_hours)
    raw_start = args.get("start_time")
    raw_end = args.get("end_time")
    start = str(raw_start).strip() if raw_start is not None and str(raw_start).strip() else default_start
    end = str(raw_end).strip() if raw_end is not None and str(raw_end).strip() else default_end
    start_dt = _parse_iso_time(start, "start_time")
    end_dt = _parse_iso_time(end, "end_time")
    delta = end_dt - start_dt
    if delta <= timedelta(0):
        raise ValueError(f"时间窗非法: end_time ({end}) 必须晚于 start_time ({start})")
    max_delta = timedelta(hours=_MAX_WINDOW_HOURS)
    if delta > max_delta:
        raise ValueError(
            f"时间窗超过上限: 当前 {delta.total_seconds() / 3600:.2f}h，最大允许 {_MAX_WINDOW_HOURS}h（7天）"
        )
    return (
        start_dt.astimezone(timezone.utc).isoformat().replace("+00:00", "Z"),
        end_dt.astimezone(timezone.utc).isoformat().replace("+00:00", "Z"),
    )


TOOL_DEFINITIONS: list[dict[str, Any]] = [
    {
        "name": "log_health",
        "description": "检查集中日志库连通性，并按 env / service / node_id / log_type 统计指定时间窗（默认近 24h）内的可查日志流数量。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "env": {"type": "string", "description": "可选环境名，例如 test 或 prod"},
                "start_time": {"type": "string", "description": "可选开始时间（ISO-8601 或 RFC3339，默认近 24h）"},
                "end_time": {"type": "string", "description": "可选结束时间（ISO-8601 或 RFC3339，默认当前时间）"},
            },
        },
    },
    {
        "name": "get_player_timeline",
        "description": "按时间顺序获取指定玩家或账号跨所有节点（Login/Game/Cross）的结构化日志时间线（player_id 与 account_id 至少填一个；同时提供时自动关联该账号下无 player_id 的登录服日志），可选混排 BI 流水对账。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "player_id": {"type": "string", "description": "玩家 ID（与 account_id 至少填一个）"},
                "account_id": {"type": "string", "description": "账号 ID（适用于创角前登录/鉴权失败排查，与 player_id 至少填一个）"},
                "start_time": {"type": "string", "description": "开始时间（ISO-8601 或 RFC3339，默认近 24h）"},
                "end_time": {"type": "string", "description": "结束时间（ISO-8601 或 RFC3339，默认当前时间）"},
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
            "required": ["trace_id"],
            "properties": {
                "trace_id": {"type": "string", "description": "链路追踪 ID"},
                "start_time": {"type": "string", "description": "可选开始时间"},
                "end_time": {"type": "string", "description": "可选结束时间"},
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
            "properties": {
                "logger_or_class": {"type": "string", "description": "类名或 Logger 片段（子串匹配，自动转义 $ 等正则特殊字符，如 PlayerHandler 或 VertxThirdPartyConfirmReq$WechatAuthHandler）"},
                "keyword": {"type": "string", "description": "日志正文关键字"},
                "start_time": {"type": "string", "description": "开始时间（默认近 24h）"},
                "end_time": {"type": "string", "description": "结束时间（默认当前时间）"},
                "env": {"type": "string", "description": "可选环境名"},
                "level": {"type": "string", "description": "可选级别过滤：INFO / WARN / ERROR"},
                "server_id": {"type": "string", "description": "可选逻辑区服 ID"},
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
            "properties": {
                "start_time": {"type": "string", "description": "开始时间（默认近 24h）"},
                "end_time": {"type": "string", "description": "结束时间（默认当前时间）"},
                "env": {"type": "string", "description": "可选环境名"},
                "node_id": {"type": "string", "description": "可选物理节点 ID"},
                "server_id": {"type": "string", "description": "可选逻辑区服 ID"},
                "limit": {"type": "integer", "description": "返回聚合分组上限（默认 30，上限 100）"},
            },
        },
    },
    {
        "name": "locate_player_nodes",
        "description": "定位指定玩家或账号在时间窗内活跃过的全部物理节点（node_id）、逻辑区服及首末活跃时间（player_id 与 account_id 至少填一个；同时提供时自动关联该账号下无 player_id 的登录服日志）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "player_id": {"type": "string", "description": "玩家 ID（与 account_id 至少填一个）"},
                "account_id": {"type": "string", "description": "账号 ID（与 player_id 至少填一个）"},
                "start_time": {"type": "string", "description": "开始时间（默认近 24h）"},
                "end_time": {"type": "string", "description": "结束时间（默认当前时间）"},
                "env": {"type": "string", "description": "可选环境名"},
            },
        },
    },
]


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
        text = raw.strip()
        return text or None
    if allow_int and isinstance(raw, int):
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
    for idx, item in enumerate(raw):
        if not isinstance(item, str) or not item.strip():
            raise ValueError(f"非法参数 levels[{idx}]: 必须为非空字符串，收到 {item!r}")
        parsed.append(item.strip())
    return parsed or None


def call_tool(backend: LogBackend, name: str, arguments: dict[str, Any] | None) -> dict[str, Any]:
    """统一分发只读工具调用。"""
    args = arguments or {}
    if name == "log_health":
        start, end = _resolve_time_window(args, default_hours=24)
        return backend.health(env=_parse_optional_str(args, "env"), start_time=start, end_time=end)
    if name == "get_player_timeline":
        player_id = _parse_optional_str(args, "player_id", allow_int=True)
        account_id = _parse_optional_str(args, "account_id", allow_int=True)
        if not player_id and not account_id:
            raise ValueError("缺少必填参数: player_id 或 account_id 至少提供其一")
        order = (_parse_optional_str(args, "order") or "latest").lower()
        if order not in ("latest", "asc", "desc"):
            raise ValueError(f"非法 order 参数: {order!r}，允许值为 latest / asc / desc")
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
        match_mode = (_parse_optional_str(args, "match_mode") or "auto").lower()
        if match_mode not in ("auto", "word", "substring"):
            raise ValueError(f"非法 match_mode 参数: {match_mode!r}，允许值为 auto / word / substring")
        start, end = _resolve_time_window(args)
        return backend.search_by_code_anchor(
            logger_or_class=logger_or_class,
            keyword=keyword,
            start_time=start,
            end_time=end,
            env=_parse_optional_str(args, "env"),
            level=_parse_optional_str(args, "level"),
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


def handle_rpc_request(backend: LogBackend, req: Any) -> dict[str, Any] | None:
    """处理单条 MCP JSON-RPC 2.0 消息；通知类消息返回 None。"""
    if not isinstance(req, dict):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: expected JSON object"},
        }
    method = req.get("method")
    # 严格按 JSON-RPC 2.0 区分通知（无 id 键）与畸形请求（"id": null）
    if "id" not in req:
        return None
    req_id = req.get("id")
    if req_id is None:
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: id must not be null"},
        }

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
                    "content": [{"type": "text", "text": json.dumps(data, ensure_ascii=False, indent=2)}],
                    "isError": False,
                }
            except Exception as exc:
                result = {
                    "content": [{"type": "text", "text": f"工具执行失败: {exc}"}],
                    "isError": True,
                }
        else:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }
        return {"jsonrpc": "2.0", "id": req_id, "result": result}
    except Exception as exc:
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32603, "message": str(exc)},
        }


def run_stdio_server(backend: LogBackend) -> None:
    """运行标准 stdio 行分隔 JSON-RPC MCP 服务循环。"""
    for stream in (sys.stdin, sys.stdout):
        reconfigure = getattr(stream, "reconfigure", None)
        if callable(reconfigure):
            try:
                reconfigure(encoding="utf-8", errors="replace")
            except (OSError, ValueError):
                pass
    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError as exc:
                err_resp = {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32700, "message": f"Parse error: {exc}"},
                }
                sys.stdout.write(json.dumps(err_resp, ensure_ascii=False) + "\n")
                sys.stdout.flush()
                continue

            resp = handle_rpc_request(backend, req)
            if resp is not None:
                sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
                sys.stdout.flush()
    except BrokenPipeError:
        return


if __name__ == "__main__":
    run_stdio_server(build_backend())
