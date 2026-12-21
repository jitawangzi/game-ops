"""VictoriaLogs 只读查询后端实现（零第三方依赖）。"""

from __future__ import annotations

import gzip
import io
import json
import re
import urllib.error
import urllib.parse
import urllib.request
import zlib
from datetime import datetime, timedelta, timezone
from typing import Any

from .base import LogBackend

_SECRET_ESCAPED_QUOTED_KV_PATTERN = re.compile(
    r'(?i)((?:\\?["\'])?(?:password|passwd|pwd|token|access[-_]?token|refresh[-_]?token|secret|secret[-_]?key|app[-_]?secret|api[-_]?key|api[-_]?v3[-_]?key|private[-_]?key|encoding[-_]?aes[-_]?key|pay[-_]?sig(?:n)?|session[-_]?key|passport[-_]?session[-_]?id|session[-_]?id|js[-_]?code|jsapi[-_]?ticket|ticket|authorization|(?:set[-_]?)?cookie)(?:\\?["\'])?\s*(?:[:=]|%3[aAdD])\s*\\"(?:(?:Bearer|Basic|Digest)(?:\s+|%20))?)((?:[^"\\\r\n]|\\[^"\r\n])+)'
)
_SECRET_DOUBLE_QUOTED_KV_PATTERN = re.compile(
    r'(?i)((?:\\?["\'])?(?:password|passwd|pwd|token|access[-_]?token|refresh[-_]?token|secret|secret[-_]?key|app[-_]?secret|api[-_]?key|api[-_]?v3[-_]?key|private[-_]?key|encoding[-_]?aes[-_]?key|pay[-_]?sig(?:n)?|session[-_]?key|passport[-_]?session[-_]?id|session[-_]?id|js[-_]?code|jsapi[-_]?ticket|ticket|authorization|(?:set[-_]?)?cookie)(?:\\?["\'])?\s*(?:[:=]|%3[aAdD])\s*"(?:(?:Bearer|Basic|Digest)(?:\s+|%20))?)((?:[^"\\\r\n]|\\[^\r\n])+)'
)
_SECRET_SINGLE_QUOTED_KV_PATTERN = re.compile(
    r'(?i)((?:\\?["\'])?(?:password|passwd|pwd|token|access[-_]?token|refresh[-_]?token|secret|secret[-_]?key|app[-_]?secret|api[-_]?key|api[-_]?v3[-_]?key|private[-_]?key|encoding[-_]?aes[-_]?key|pay[-_]?sig(?:n)?|session[-_]?key|passport[-_]?session[-_]?id|session[-_]?id|js[-_]?code|jsapi[-_]?ticket|ticket|authorization|(?:set[-_]?)?cookie)(?:\\?["\'])?\s*(?:[:=]|%3[aAdD])\s*\'(?:(?:Bearer|Basic|Digest)(?:\s+|%20))?)((?:[^\'\\\r\n]|\\[^\r\n])+)'
)
_SECRET_KV_PATTERN = re.compile(
    r'(?i)((?:\\?["\'])?(?:password|passwd|pwd|token|access[-_]?token|refresh[-_]?token|secret|secret[-_]?key|app[-_]?secret|api[-_]?key|api[-_]?v3[-_]?key|private[-_]?key|encoding[-_]?aes[-_]?key|pay[-_]?sig(?:n)?|session[-_]?key|passport[-_]?session[-_]?id|session[-_]?id|js[-_]?code|jsapi[-_]?ticket|ticket|authorization|(?:set[-_]?)?cookie)(?:\\?["\'])?\s*(?:[:=]|%3[aAdD])\s*(?:(?:Bearer|Basic|Digest)(?:\s+|%20))?)((?:[^&\s,;"\'\\\}\)\]%]|%[^2\s&]|%2[^6\s&])+)'
)
_SECRET_BRACKET_PATTERN = re.compile(
    r"(?i)((?:password|passwd|pwd|token|access[-_]?token|refresh[-_]?token|secret|secret[-_]?key|app[-_]?secret|api[-_]?key|api[-_]?v3[-_]?key|private[-_]?key|encoding[-_]?aes[-_]?key|pay[-_]?sig(?:n)?|session[-_]?key|passport[-_]?session[-_]?id|session[-_]?id|js[-_]?code|jsapi[-_]?ticket|ticket)\[)([^\]]+)"
)
_RE2_META_PATTERN = re.compile(r"([\\.+\*?()|\[\]{}^$])")
_MAX_STACK_CHARS = 1500
_MAX_MSG_CHARS = 1000
_MAX_SAMPLE_MSG_CHARS = 400
_MAX_RESPONSE_BYTES = 16 * 1024 * 1024


def escape_re2_literal(value: str) -> str:
    """将输入按 RE2 字面量规则转义（等价 Go regexp.QuoteMeta），避免 $ / [] / () 破坏 LogsQL 正则。"""
    return _RE2_META_PATTERN.sub(r"\\\1", value)


def quote_logsql(value: str) -> str:
    """将用户输入安全转义为 LogsQL 双引号字面量，防止查询语法注入。"""
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ").replace("\r", " ")
    return f'"{escaped}"'


def mask_sensitive(text: str) -> str:
    """对常见凭据字段（普通/转义双引号、单引号、URL 编码、KV、Bearer 与方括号格式）做只读返回前脱敏。"""
    masked = _SECRET_ESCAPED_QUOTED_KV_PATTERN.sub(r"\1***", text)
    masked = _SECRET_DOUBLE_QUOTED_KV_PATTERN.sub(r"\1***", masked)
    masked = _SECRET_SINGLE_QUOTED_KV_PATTERN.sub(r"\1***", masked)
    masked = _SECRET_KV_PATTERN.sub(r"\1***", masked)
    return _SECRET_BRACKET_PATTERN.sub(r"\1***", masked)


def _normalize_entry(raw: dict[str, Any]) -> dict[str, Any]:
    """裁剪并规范化单条日志，防止超长堆栈或冗余内部字段撑爆 AI 上下文。"""
    entry: dict[str, Any] = {}
    for key in (
        "_time",
        "ts",
        "env",
        "service",
        "node_id",
        "server_id",
        "level",
        "logger",
        "thread",
        "log_type",
        "event",
        "player_id",
        "account_id",
        "trace_id",
        "msg_id",
        "msg_name",
        "err_class",
    ):
        val = raw.get(key)
        if val is not None and val != "":
            entry[key] = val

    msg = raw.get("_msg")
    if msg is None:
        msg = raw.get("msg", "")
    msg_str = mask_sensitive(str(msg))
    if len(msg_str) > _MAX_MSG_CHARS:
        msg_str = msg_str[:_MAX_MSG_CHARS] + "...(truncated)"
    entry["msg"] = msg_str

    stack = raw.get("stack")
    if stack:
        stack_str = mask_sensitive(str(stack))
        if len(stack_str) > _MAX_STACK_CHARS:
            stack_str = stack_str[:_MAX_STACK_CHARS] + "\n...(truncated)"
        entry["stack"] = stack_str
    return entry


class VictoriaLogsBackend(LogBackend):
    """基于 VictoriaLogs HTTP API (/select/logsql/query) 的只读查询实现。"""

    def __init__(
        self,
        base_url: str,
        default_env: str | None = None,
        auth_header: str | None = None,
        timeout_sec: int = 15,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.default_env = default_env.strip() if default_env else None
        self.auth_header = auth_header.strip() if auth_header else None
        self.timeout_sec = timeout_sec

    def _headers(self) -> dict[str, str]:
        headers = {
            "Accept": "application/json",
            "Accept-Encoding": "gzip",
        }
        if self.auth_header:
            # 自定义 HTTP Header 须写成 "Header-Name: value"（冒号后带空白），
            # 以便将无空格的裸 Token（如 "key_id:secret"）安全回落为 Authorization: Bearer。
            if re.match(r"^[A-Za-z0-9-]+:\s+\S", self.auth_header):
                k, v = self.auth_header.split(":", 1)
                headers[k.strip()] = v.strip()
            elif re.match(r"^(?i:Bearer|Basic|Digest)\s+", self.auth_header):
                headers["Authorization"] = self.auth_header
            else:
                headers["Authorization"] = f"Bearer {self.auth_header}"
        return headers

    def _read_bounded_response(self, resp: Any) -> str:
        """按上限读取 HTTP 响应体，支持 gzip 压缩并防止超大载荷撑爆 MCP 进程内存。"""
        limit = _MAX_RESPONSE_BYTES
        raw_bytes = resp.read(limit + 1)
        if len(raw_bytes) > limit:
            raise RuntimeError(f"VictoriaLogs 响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")
        encoding = (resp.headers.get("Content-Encoding") or "").lower()
        if "gzip" in encoding:
            try:
                with gzip.GzipFile(fileobj=io.BytesIO(raw_bytes)) as gz:
                    decoded_bytes = gz.read(limit + 1)
            except (gzip.BadGzipFile, EOFError, OSError, zlib.error) as exc:
                raise RuntimeError(f"VictoriaLogs gzip 响应解压失败: {exc}") from exc
            if len(decoded_bytes) > limit:
                raise RuntimeError(f"VictoriaLogs 解压后响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")
            raw_bytes = decoded_bytes
        return raw_bytes.decode("utf-8", errors="replace")

    def _http_get(self, path: str, params: dict[str, Any] | None = None) -> str:
        url = f"{self.base_url}{path}"
        if params:
            filtered = {k: v for k, v in params.items() if v is not None and v != ""}
            if filtered:
                url = f"{url}?{urllib.parse.urlencode(filtered)}"
        req = urllib.request.Request(url, headers=self._headers(), method="GET")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_sec) as resp:
                return self._read_bounded_response(resp)
        except urllib.error.HTTPError as exc:
            with exc:
                raw_err = exc.read(65536)
                encoding = (exc.headers.get("Content-Encoding") or "").lower() if exc.headers else ""
                if "gzip" in encoding and raw_err:
                    try:
                        with gzip.GzipFile(fileobj=io.BytesIO(raw_err)) as gz:
                            raw_err = gz.read(4096)
                    except (gzip.BadGzipFile, EOFError, OSError, zlib.error):
                        pass
                body = raw_err.decode("utf-8", errors="replace")[:400]
            raise RuntimeError(f"VictoriaLogs HTTP {exc.code}: {body}") from exc
        except urllib.error.URLError as exc:
            raise RuntimeError(f"VictoriaLogs 连接失败 ({self.base_url}): {exc.reason}") from exc

    def _query_ndjson(
        self,
        query: str,
        start_time: str | None = None,
        end_time: str | None = None,
        limit: int = 100,
    ) -> list[dict[str, Any]]:
        body = self._http_get(
            "/select/logsql/query",
            {
                "query": query,
                "start": start_time,
                "end": end_time,
                "limit": max(1, min(limit, 501)),
            },
        )
        items: list[dict[str, Any]] = []
        for line in body.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                parsed = json.loads(line)
                if isinstance(parsed, dict):
                    items.append(parsed)
            except json.JSONDecodeError:
                continue
        return items

    def _norm_opt_str(self, value: Any, field_name: str) -> str | None:
        if value is None:
            return None
        if isinstance(value, (bool, list, dict)):
            raise ValueError(f"非法 {field_name} 参数: 必须为标量字符串，收到 {type(value).__name__}")
        text = str(value).strip()
        return text or None

    def _env_filter(self, env: str | None) -> str | None:
        norm_env = self._norm_opt_str(env, "env")
        effective = norm_env if norm_env else self.default_env
        return f"env:={quote_logsql(effective)}" if effective else None

    def health(
        self,
        env: str | None = None,
        start_time: str | None = None,
        end_time: str | None = None,
    ) -> dict[str, Any]:
        health_text = self._http_get("/health").strip()
        if not start_time or not end_time:
            now = datetime.now(timezone.utc)
            end_time = end_time or now.isoformat().replace("+00:00", "Z")
            start_time = start_time or (now - timedelta(hours=24)).isoformat().replace("+00:00", "Z")
        filters = [self._env_filter(env)]
        base_q = " AND ".join(f for f in filters if f) or "*"
        max_streams = 100
        stats_q = f"{base_q} | stats by (env, service, node_id, log_type) count() as cnt | limit {max_streams + 1}"
        rows = self._query_ndjson(stats_q, start_time=start_time, end_time=end_time, limit=max_streams + 1)
        truncated = len(rows) > max_streams
        if truncated:
            rows = rows[:max_streams]
        return {
            "backend": "victorialogs",
            "url": self.base_url,
            "status": health_text or "OK",
            "window": {"start": start_time, "end": end_time},
            "truncated": truncated,
            "streams": rows,
        }

    def _identity_clause(self, norm_player: str | None, norm_account: str | None) -> str:
        """构造玩家/账号过滤表达式；同时提供时用 OR 关联该账号下无 player_id 的登录服日志。"""
        if norm_player and norm_account:
            return f'(player_id:={quote_logsql(norm_player)} OR (account_id:={quote_logsql(norm_account)} AND player_id:=""))'
        if norm_player:
            return f"player_id:={quote_logsql(norm_player)}"
        return f"account_id:={quote_logsql(str(norm_account))}"

    def get_player_timeline(
        self,
        player_id: str | None = None,
        start_time: str = "",
        end_time: str = "",
        env: str | None = None,
        include_bi: bool = False,
        levels: list[str] | None = None,
        limit: int = 100,
        account_id: str | None = None,
        order: str = "latest",
    ) -> dict[str, Any]:
        norm_player = str(player_id).strip() if player_id is not None and str(player_id).strip() else None
        norm_account = str(account_id).strip() if account_id is not None and str(account_id).strip() else None
        if not norm_player and not norm_account:
            raise ValueError("get_player_timeline 至少需要提供 player_id 或 account_id 之一")
        effective_order = (order or "latest").strip().lower()
        if effective_order not in ("latest", "asc", "desc"):
            raise ValueError(f"非法 order 参数: {order!r}，允许值为 latest / asc / desc")

        safe_limit = max(1, min(limit, 500))
        clauses: list[str] = [self._identity_clause(norm_player, norm_account)]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        if not include_bi:
            clauses.append('log_type:="app"')
        if levels is not None:
            if not isinstance(levels, list):
                raise ValueError(f"非法 levels 参数: 必须为字符串数组，收到 {type(levels).__name__}")
            valid_levels: list[str] = []
            for idx, lv in enumerate(levels):
                if not isinstance(lv, str) or not lv.strip():
                    raise ValueError(f"非法 levels[{idx}] 参数: 必须为非空字符串，收到 {lv!r}")
                valid_levels.append(quote_logsql(lv.strip().upper()))
            if len(valid_levels) == 1:
                clauses.append(f"level:={valid_levels[0]}")
            elif valid_levels:
                clauses.append(f"({ ' OR '.join(f'level:={lv}' for lv in valid_levels) })")
        sort_dir = "asc" if effective_order == "asc" else "desc"
        query = f"{' AND '.join(clauses)} | sort by (_time) {sort_dir} limit {safe_limit + 1}"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(raw_rows) > safe_limit
        if truncated:
            raw_rows = raw_rows[:safe_limit]
        if effective_order == "latest":
            raw_rows.reverse()
        entries = [_normalize_entry(r) for r in raw_rows]
        result: dict[str, Any] = {
            "query": query,
            "order": effective_order,
            "count": len(entries),
            "truncated": truncated,
            "entries": entries,
        }
        if norm_player:
            result["player_id"] = norm_player
        if norm_account:
            result["account_id"] = norm_account
        return result

    def get_trace_detail(
        self,
        trace_id: str,
        start_time: str | None = None,
        end_time: str | None = None,
        env: str | None = None,
        limit: int = 200,
    ) -> dict[str, Any]:
        safe_limit = max(1, min(limit, 500))
        clauses = [f"trace_id:={quote_logsql(trace_id.strip())}"]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        query = f"{' AND '.join(clauses)} | sort by (_time) asc limit {safe_limit + 1}"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(raw_rows) > safe_limit
        if truncated:
            raw_rows = raw_rows[:safe_limit]
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "trace_id": trace_id.strip(),
            "count": len(entries),
            "truncated": truncated,
            "entries": entries,
        }

    def search_by_code_anchor(
        self,
        logger_or_class: str | None,
        keyword: str | None,
        start_time: str,
        end_time: str,
        env: str | None = None,
        level: str | None = None,
        server_id: str | None = None,
        node_id: str | None = None,
        search_stack: bool = True,
        limit: int = 100,
        match_mode: str = "auto",
    ) -> dict[str, Any]:
        has_logger = bool(logger_or_class and logger_or_class.strip())
        has_keyword = bool(keyword and keyword.strip())
        if not has_logger and not has_keyword:
            raise ValueError("search_by_code_anchor 至少需要提供 logger_or_class 或 keyword 之一")
        effective_mode = (match_mode or "auto").strip().lower()
        if effective_mode not in ("auto", "word", "substring"):
            raise ValueError(f"非法 match_mode 参数: {match_mode!r}，允许值为 auto / word / substring")
        safe_limit = max(1, min(limit, 500))
        clauses: list[str] = ['log_type:="app"']
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        norm_level = self._norm_opt_str(level, "level")
        if norm_level:
            clauses.append(f"level:={quote_logsql(norm_level.upper())}")
        norm_server_id = self._norm_opt_str(server_id, "server_id")
        if norm_server_id:
            clauses.append(f"server_id:={quote_logsql(norm_server_id)}")
        norm_node_id = self._norm_opt_str(node_id, "node_id")
        if norm_node_id:
            clauses.append(f"node_id:={quote_logsql(norm_node_id)}")
        if has_logger:
            clauses.append(f"logger:~{quote_logsql(escape_re2_literal(str(logger_or_class).strip()))}")
        if has_keyword:
            kw_raw = str(keyword).strip()
            use_substring = effective_mode == "substring" or (effective_mode == "auto" and not kw_raw.isascii())
            if use_substring:
                op = ":~"
                kw_expr = quote_logsql(escape_re2_literal(kw_raw))
            else:
                op = ":"
                kw_expr = quote_logsql(kw_raw)
            if search_stack:
                clauses.append(f"(_msg{op}{kw_expr} OR stack{op}{kw_expr} OR err_class{op}{kw_expr})")
            else:
                clauses.append(f"_msg{op}{kw_expr}")
        query = f"{' AND '.join(clauses)} | sort by (_time) desc limit {safe_limit + 1}"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(raw_rows) > safe_limit
        if truncated:
            raw_rows = raw_rows[:safe_limit]
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "count": len(entries),
            "truncated": truncated,
            "entries": entries,
        }

    def aggregate_errors(
        self,
        start_time: str,
        end_time: str,
        env: str | None = None,
        node_id: str | None = None,
        server_id: str | None = None,
        limit: int = 30,
    ) -> dict[str, Any]:
        clauses = ['log_type:="app"', '(level:="ERROR" OR level:="WARN")']
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        norm_node_id = self._norm_opt_str(node_id, "node_id")
        if norm_node_id:
            clauses.append(f"node_id:={quote_logsql(norm_node_id)}")
        norm_server_id = self._norm_opt_str(server_id, "server_id")
        if norm_server_id:
            clauses.append(f"server_id:={quote_logsql(norm_server_id)}")
        safe_limit = max(1, min(limit, 100))
        query = (
            f"{' AND '.join(clauses)} "
            f"| stats by (service, node_id, level, logger, err_class) "
            f"count() as cnt, max(_time) as last_seen, any(_msg) as sample_msg, any(trace_id) if (trace_id:*) as sample_trace_id "
            f"| sort by (cnt) desc limit {safe_limit + 1}"
        )
        rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(rows) > safe_limit
        if truncated:
            rows = rows[:safe_limit]
        groups: list[dict[str, Any]] = []
        for row in rows:
            item = dict(row)
            sample_msg = item.get("sample_msg")
            if sample_msg is None or sample_msg == "":
                item.pop("sample_msg", None)
            else:
                masked = mask_sensitive(str(sample_msg))
                if len(masked) > _MAX_SAMPLE_MSG_CHARS:
                    masked = masked[:_MAX_SAMPLE_MSG_CHARS] + "...(truncated)"
                item["sample_msg"] = masked
            if not item.get("sample_trace_id"):
                item.pop("sample_trace_id", None)
            groups.append(item)
        return {
            "query": query,
            "count": len(groups),
            "truncated": truncated,
            "groups": groups,
        }

    def locate_player_nodes(
        self,
        player_id: str | None = None,
        start_time: str = "",
        end_time: str = "",
        env: str | None = None,
        account_id: str | None = None,
    ) -> dict[str, Any]:
        norm_player = str(player_id).strip() if player_id is not None and str(player_id).strip() else None
        norm_account = str(account_id).strip() if account_id is not None and str(account_id).strip() else None
        if not norm_player and not norm_account:
            raise ValueError("locate_player_nodes 至少需要提供 player_id 或 account_id 之一")
        clauses: list[str] = [self._identity_clause(norm_player, norm_account)]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        max_nodes = 100
        query = (
            f"{' AND '.join(clauses)} "
            f"| stats by (env, service, node_id, server_id, log_type) "
            f"count() as cnt, min(_time) as first_seen, max(_time) as last_seen "
            f"| sort by (last_seen) desc limit {max_nodes + 1}"
        )
        rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=max_nodes + 1)
        truncated = len(rows) > max_nodes
        if truncated:
            rows = rows[:max_nodes]
        result: dict[str, Any] = {
            "query": query,
            "truncated": truncated,
            "nodes": rows,
        }
        if norm_player:
            result["player_id"] = norm_player
        if norm_account:
            result["account_id"] = norm_account
        return result
