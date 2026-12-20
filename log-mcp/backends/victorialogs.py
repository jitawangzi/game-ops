"""VictoriaLogs 只读查询后端实现（零第三方依赖）。"""

from __future__ import annotations

import json
import re
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

from .base import LogBackend

_SECRET_PATTERN = re.compile(
    r"(?i)(password|passwd|token|secret|paysign|sessionkey|authorization)=([^&\s,;\"']+)"
)
_MAX_STACK_CHARS = 1500
_MAX_MSG_CHARS = 1000


def quote_logsql(value: str) -> str:
    """将用户输入安全转义为 LogsQL 双引号字面量，防止查询语法注入。"""
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ").replace("\r", " ")
    return f'"{escaped}"'


def mask_sensitive(text: str) -> str:
    """对常见凭据字段做只读返回前脱敏。"""
    return _SECRET_PATTERN.sub(r"\1=***", text)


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
        headers = {"Accept": "application/json"}
        if self.auth_header:
            if ":" in self.auth_header:
                k, v = self.auth_header.split(":", 1)
                headers[k.strip()] = v.strip()
            else:
                headers["Authorization"] = f"Bearer {self.auth_header}"
        return headers

    def _http_get(self, path: str, params: dict[str, Any] | None = None) -> str:
        url = f"{self.base_url}{path}"
        if params:
            filtered = {k: v for k, v in params.items() if v is not None and v != ""}
            if filtered:
                url = f"{url}?{urllib.parse.urlencode(filtered)}"
        req = urllib.request.Request(url, headers=self._headers(), method="GET")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_sec) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")[:400]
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
                "limit": max(1, min(limit, 500)),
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

    def _env_filter(self, env: str | None) -> str | None:
        effective = env.strip() if env else self.default_env
        return f"env:{quote_logsql(effective)}" if effective else None

    def health(self, env: str | None = None) -> dict[str, Any]:
        health_text = self._http_get("/health").strip()
        filters = [self._env_filter(env)]
        base_q = " AND ".join(f for f in filters if f) or "*"
        stats_q = f"{base_q} | stats by (env, service, node_id, log_type) count() as cnt"
        rows = self._query_ndjson(stats_q, limit=100)
        return {
            "backend": "victorialogs",
            "url": self.base_url,
            "status": health_text or "OK",
            "streams": rows,
        }

    def get_player_timeline(
        self,
        player_id: str,
        start_time: str,
        end_time: str,
        env: str | None = None,
        include_bi: bool = False,
        levels: list[str] | None = None,
        limit: int = 100,
    ) -> dict[str, Any]:
        clauses = [f"player_id:{quote_logsql(str(player_id).strip())}"]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        if not include_bi:
            clauses.append('log_type:"app"')
        if levels:
            valid_levels = [quote_logsql(lv.strip().upper()) for lv in levels if lv and lv.strip()]
            if valid_levels:
                clauses.append(f"level:({ ' OR '.join(valid_levels) })")
        query = f"{' AND '.join(clauses)} | sort by (_time) asc"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=limit)
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "player_id": str(player_id).strip(),
            "count": len(entries),
            "entries": entries,
        }

    def get_trace_detail(
        self,
        trace_id: str,
        start_time: str | None = None,
        end_time: str | None = None,
        env: str | None = None,
        limit: int = 200,
    ) -> dict[str, Any]:
        clauses = [f"trace_id:{quote_logsql(trace_id.strip())}"]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        query = f"{' AND '.join(clauses)} | sort by (_time) asc"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=limit)
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "trace_id": trace_id.strip(),
            "count": len(entries),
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
        limit: int = 100,
    ) -> dict[str, Any]:
        clauses: list[str] = ['log_type:"app"']
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        if logger_or_class and logger_or_class.strip():
            clauses.append(f"logger:~{quote_logsql(logger_or_class.strip())}")
        if keyword and keyword.strip():
            clauses.append(quote_logsql(keyword.strip()))
        if level and level.strip():
            clauses.append(f"level:{quote_logsql(level.strip().upper())}")
        if server_id and server_id.strip():
            clauses.append(f"server_id:{quote_logsql(server_id.strip())}")
        query = f"{' AND '.join(clauses)} | sort by (_time) desc"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=limit)
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "count": len(entries),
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
        clauses = ['log_type:"app"', '(level:"ERROR" OR level:"WARN")']
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        if node_id and node_id.strip():
            clauses.append(f"node_id:{quote_logsql(node_id.strip())}")
        if server_id and server_id.strip():
            clauses.append(f"server_id:{quote_logsql(server_id.strip())}")
        safe_limit = max(1, min(limit, 100))
        query = (
            f"{' AND '.join(clauses)} "
            f"| stats by (service, node_id, level, logger, err_class) count() as cnt, max(_time) as last_seen "
            f"| sort by (cnt) desc | limit {safe_limit}"
        )
        rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit)
        return {
            "query": query,
            "count": len(rows),
            "groups": rows,
        }

    def locate_player_nodes(
        self,
        player_id: str,
        start_time: str,
        end_time: str,
        env: str | None = None,
    ) -> dict[str, Any]:
        clauses = [f"player_id:{quote_logsql(str(player_id).strip())}"]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        query = (
            f"{' AND '.join(clauses)} "
            f"| stats by (env, service, node_id, server_id, log_type) "
            f"count() as cnt, min(_time) as first_seen, max(_time) as last_seen"
        )
        rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=100)
        return {
            "query": query,
            "player_id": str(player_id).strip(),
            "nodes": rows,
        }
