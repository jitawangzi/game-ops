"""ops/log-mcp 单元测试（Mock HTTP + 真实 stdio JSON-RPC 协议测试）。"""

from __future__ import annotations

import gzip
import json
import os
import subprocess
import sys
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
from unittest import mock
from urllib.parse import parse_qs, urlparse

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from backends import victorialogs as vl_mod
from backends.victorialogs import VictoriaLogsBackend, escape_re2_literal, mask_sensitive, quote_logsql
from server import call_tool, handle_rpc_request


class _MockVictoriaLogsHandler(BaseHTTPRequestHandler):
    last_requests: list[dict[str, str]] = []

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        if parsed.path == "/health":
            self._send(200, "OK")
            return
        if parsed.path == "/select/logsql/query":
            qs = parse_qs(parsed.query)
            q = (qs.get("query") or [""])[0]
            _MockVictoriaLogsHandler.last_requests.append(
                {
                    "query": q,
                    "start": (qs.get("start") or [""])[0],
                    "end": (qs.get("end") or [""])[0],
                    "limit": (qs.get("limit") or [""])[0],
                }
            )
            if "stats by (env, service, node_id, log_type)" in q:
                if 'env:="many_streams"' in q:
                    many = [
                        {"env": "many_streams", "service": "gameserver", "node_id": f"game_{i}", "log_type": "app", "cnt": "1"}
                        for i in range(101)
                    ]
                    self._send(200, "\n".join(json.dumps(r) for r in many) + "\n")
                    return
                self._send(
                    200,
                    json.dumps({"env": "test", "service": "gameserver", "node_id": "game_test", "log_type": "app", "cnt": "12"})
                    + "\n",
                )
                return
            if "stats by (service, node_id, level, logger, err_class)" in q:
                if 'node_id:="many_errors"' in q:
                    many_err = [
                        {
                            "service": "gameserver",
                            "node_id": "many_errors",
                            "level": "ERROR",
                            "logger": f"Logger{i}",
                            "cnt": str(10 - i),
                            "last_seen": "2026-12-20T09:05:00Z",
                            "sample_msg": f"err {i}",
                        }
                        for i in range(3)
                    ]
                    self._send(200, "\n".join(json.dumps(r) for r in many_err) + "\n")
                    return
                long_sample = "token=topsecret999 " + ("x" * 450)
                self._send(
                    200,
                    json.dumps(
                        {
                            "service": "gameserver",
                            "node_id": "game_test",
                            "level": "ERROR",
                            "logger": "MailModule",
                            "cnt": "3",
                            "last_seen": "2026-12-20T09:05:00Z",
                            "sample_msg": long_sample,
                            "sample_trace_id": "tr_agg_001",
                        }
                    )
                    + "\n",
                )
                return
            if "stats by (env, service, node_id, server_id, log_type)" in q:
                if 'player_id:="many_nodes"' in q:
                    many_nodes = [
                        {"env": "test", "service": "gameserver", "node_id": f"node_{i}", "server_id": f"s{i}", "cnt": "1"}
                        for i in range(101)
                    ]
                    self._send(200, "\n".join(json.dumps(r) for r in many_nodes) + "\n")
                    return
                self._send(
                    200,
                    json.dumps({"env": "test", "service": "gameserver", "node_id": "game_test", "server_id": "s1", "cnt": "5"})
                    + "\n",
                )
                return
            if "MULTI_ROWS" in q:
                rows = [
                    {
                        "_time": "2026-12-20T09:00:03Z",
                        "env": "test",
                        "service": "gameserver",
                        "node_id": "game_test",
                        "account_id": "acc_multi",
                        "level": "INFO",
                        "log_type": "app",
                        "_msg": "MULTI_ROWS_3",
                    },
                    {
                        "_time": "2026-12-20T09:00:02Z",
                        "env": "test",
                        "service": "gameserver",
                        "node_id": "game_test",
                        "account_id": "acc_multi",
                        "level": "INFO",
                        "log_type": "app",
                        "_msg": "MULTI_ROWS_2",
                    },
                    {
                        "_time": "2026-12-20T09:00:01Z",
                        "env": "test",
                        "service": "gameserver",
                        "node_id": "game_test",
                        "account_id": "acc_multi",
                        "level": "INFO",
                        "log_type": "app",
                        "_msg": "MULTI_ROWS_1",
                    },
                ]
                self._send(200, "\n".join(json.dumps(r) for r in rows) + "\n")
                return
            row = {
                "_time": "2026-12-20T09:00:00Z",
                "env": "test",
                "service": "gameserver",
                "node_id": "game_test",
                "player_id": "10086",
                "trace_id": "abcdef0123456789",
                "logger": "cn.game.PlayerHandler",
                "level": "INFO",
                "log_type": "app",
                "_msg": "login ok token=secret123 password=abc",
            }
            self._send(200, json.dumps(row) + "\n")
            return
        self._send(404, "not found")

    def _send(self, code: int, text: str) -> None:
        raw = text.encode("utf-8")
        accept_enc = (self.headers.get("Accept-Encoding") or "").lower()
        use_gzip = "gzip" in accept_enc
        data = gzip.compress(raw) if use_gzip else raw
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if use_gzip:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, format: str, *args) -> None:
        return


class LogMcpTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.httpd = HTTPServer(("127.0.0.1", 0), _MockVictoriaLogsHandler)
        cls.port = cls.httpd.server_address[1]
        cls.thread = Thread(target=cls.httpd.serve_forever, daemon=True)
        cls.thread.start()
        cls.backend = VictoriaLogsBackend(f"http://127.0.0.1:{cls.port}", default_env="test")

    @classmethod
    def tearDownClass(cls) -> None:
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def test_quote_and_mask(self) -> None:
        self.assertEqual(quote_logsql('a"b\\c'), '"a\\"b\\\\c"')
        self.assertEqual(mask_sensitive("token=abc&password=123"), "token=***&password=***")
        self.assertEqual(
            mask_sensitive('{"password":"secret1","token": "tok2","authorization":"Bearer jwt123"}'),
            '{"password":"***","token": "***","authorization":"Bearer ***"}',
        )
        self.assertEqual(mask_sensitive("token: zzz123"), "token: ***")
        self.assertEqual(mask_sensitive("Processing login token[user1 pass123]"), "Processing login token[***]")
        self.assertEqual(mask_sensitive('"Authorization": "Basic dXNlcjpwYXNz"'), '"Authorization": "Basic ***"')
        self.assertEqual(mask_sensitive("Authorization: Digest abc123"), "Authorization: Digest ***")
        self.assertEqual(mask_sensitive("passportSessionId=998877"), "passportSessionId=***")
        self.assertEqual(mask_sensitive('"sessionId":"sid_123"'), '"sessionId":"***"')
        self.assertEqual(mask_sensitive("session_id[abc]"), "session_id[***]")
        self.assertEqual(mask_sensitive("secretKey=sk_123&apiKey=ak_456&appSecret=as_789"), "secretKey=***&apiKey=***&appSecret=***")
        self.assertEqual(mask_sensitive('"privateKey":"pk_abc","js_code":"jc_1","ticket":"tk_2","jsapiTicket":"jt_3","accessToken":"at_4"'),
                         '"privateKey":"***","js_code":"***","ticket":"***","jsapiTicket":"***","accessToken":"***"')
        self.assertEqual(mask_sensitive("User(token=abc123)"), "User(token=***)")
        self.assertEqual(mask_sensitive("Payload[secret=xyz789]"), "Payload[secret=***]")
        self.assertEqual(mask_sensitive("token%3Dabc123&other=1"), "token%3D***&other=1")
        self.assertEqual(mask_sensitive("password%3dxyz999"), "password%3d***")
        self.assertEqual(
            mask_sensitive("redirect=https%3A%2F%2Fa.b%3Ftoken%3Dsec123%26u%3D1"),
            "redirect=https%3A%2F%2Fa.b%3Ftoken%3D***",
        )
        # 转义 JSON 与带空格的引号值必须完整脱敏且不破坏转义结构
        self.assertEqual(
            mask_sensitive(r'sdk raw: {\"access_token\":\"secret123456\",\"openid\":\"o1\"}'),
            r'sdk raw: {\"access_token\":\"***\",\"openid\":\"o1\"}',
        )
        self.assertEqual(
            mask_sensitive(r'{\"password\":\"my secret pass\",\"user\":\"alice\"}'),
            r'{\"password\":\"***\",\"user\":\"alice\"}',
        )
        self.assertEqual(
            mask_sensitive('{"password": "my secret pass", "user": "alice"}'),
            '{"password": "***", "user": "alice"}',
        )
        self.assertEqual(
            mask_sensitive('password="my secret pass" user=alice'),
            'password="***" user=alice',
        )
        self.assertEqual(
            mask_sensitive('{"token": "", "password": "abc def"}'),
            '{"token": "", "password": "***"}',
        )
        self.assertEqual(
            mask_sensitive('sessionId: "sid with space"\njsCode: "jc_99"\npaySign: "ps_88"\nitemId: 5'),
            'sessionId: "***"\njsCode: "***"\npaySign: "***"\nitemId: 5',
        )
        self.assertEqual(escape_re2_literal("VertxThirdPartyConfirmReq$WechatAuthHandler"), r"VertxThirdPartyConfirmReq\$WechatAuthHandler")
        self.assertEqual(escape_re2_literal("Foo[1](bar)"), r"Foo\[1\]\(bar\)")

    def test_time_window_guardrails(self) -> None:
        with self.assertRaises(ValueError):
            call_tool(
                self.backend,
                "get_player_timeline",
                {
                    "player_id": "10086",
                    "start_time": "2026-12-01T00:00:00Z",
                    "end_time": "2026-12-10T00:00:00Z",
                },
            )
        with self.assertRaises(ValueError):
            call_tool(
                self.backend,
                "get_player_timeline",
                {
                    "player_id": "10086",
                    "start_time": "2026-12-20T10:00:00Z",
                    "end_time": "2026-12-20T10:00:00Z",
                },
            )
        with self.assertRaises(ValueError):
            call_tool(
                self.backend,
                "get_player_timeline",
                {
                    "player_id": "10086",
                    "start_time": "not-a-timestamp",
                    "end_time": "2026-12-20T10:00:00Z",
                },
            )
        ok = call_tool(
            self.backend,
            "get_player_timeline",
            {
                "player_id": "10086",
                "start_time": "2026-12-20T00:00:00+08:00",
                "end_time": "2026-12-20T12:00:00Z",
            },
        )
        self.assertEqual(ok["count"], 1)

    def test_search_anchor_and_topn_limit(self) -> None:
        with self.assertRaises(ValueError):
            call_tool(self.backend, "search_by_code_anchor", {})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "locate_player_nodes", {})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "order": "bad"})

        _MockVictoriaLogsHandler.last_requests.clear()
        h = call_tool(self.backend, "log_health", {})
        self.assertIn("window", h)
        self.assertTrue(_MockVictoriaLogsHandler.last_requests[-1]["start"])
        self.assertTrue(_MockVictoriaLogsHandler.last_requests[-1]["end"])
        self.assertIn('env:="test"', _MockVictoriaLogsHandler.last_requests[-1]["query"])

        tl = call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "limit": 25, "levels": ["WARN", "ERROR"]})
        self.assertFalse(tl["truncated"])
        self.assertEqual(tl["order"], "latest")
        q_tl = _MockVictoriaLogsHandler.last_requests[-1]["query"]
        self.assertIn('player_id:="10086"', q_tl)
        self.assertIn('log_type:="app"', q_tl)
        self.assertIn('(level:="WARN" OR level:="ERROR")', q_tl)
        self.assertIn("sort by (_time) desc limit 26", q_tl)

        # 验证仅按 account_id 查询、truncated=True 与 latest 反转为时间正序
        tl_acc = call_tool(self.backend, "get_player_timeline", {"account_id": "MULTI_ROWS", "limit": 2})
        self.assertTrue(tl_acc["truncated"])
        self.assertEqual(tl_acc["count"], 2)
        self.assertEqual(tl_acc["account_id"], "MULTI_ROWS")
        self.assertEqual(tl_acc["entries"][0]["msg"], "MULTI_ROWS_2")
        self.assertEqual(tl_acc["entries"][1]["msg"], "MULTI_ROWS_3")
        self.assertIn('account_id:="MULTI_ROWS"', _MockVictoriaLogsHandler.last_requests[-1]["query"])

        tr = call_tool(self.backend, "get_trace_detail", {"trace_id": "abcdef0123456789", "limit": 40})
        self.assertFalse(tr["truncated"])
        q_tr = _MockVictoriaLogsHandler.last_requests[-1]["query"]
        self.assertIn('trace_id:="abcdef0123456789"', q_tr)
        self.assertIn("sort by (_time) asc limit 41", q_tr)

        sc = call_tool(
            self.backend,
            "search_by_code_anchor",
            {"keyword": "login", "server_id": "s1", "node_id": "game_test", "level": "error", "limit": 15},
        )
        self.assertFalse(sc["truncated"])
        q_sc = _MockVictoriaLogsHandler.last_requests[-1]["query"]
        self.assertIn('server_id:="s1"', q_sc)
        self.assertIn('node_id:="game_test"', q_sc)
        self.assertIn('level:="ERROR"', q_sc)
        self.assertIn("sort by (_time) desc limit 16", q_sc)

        ln_acc = call_tool(self.backend, "locate_player_nodes", {"account_id": "acc_9527"})
        self.assertEqual(ln_acc["account_id"], "acc_9527")
        self.assertIn('account_id:="acc_9527"', _MockVictoriaLogsHandler.last_requests[-1]["query"])

        # 同时传 player_id 和 account_id 时用 OR 关联无 player_id 的登录服日志
        call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "account_id": "acc_1"})
        self.assertIn(
            '(player_id:="10086" OR (account_id:="acc_1" AND player_id:=""))',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )
        call_tool(self.backend, "locate_player_nodes", {"player_id": "10086", "account_id": "acc_1"})
        self.assertIn(
            '(player_id:="10086" OR (account_id:="acc_1" AND player_id:=""))',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )

        # 验证 search_by_code_anchor 默认检索 _msg/stack/err_class，可关闭 search_stack
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "NullPointerException"})
        self.assertIn(
            '(_msg:"NullPointerException" OR stack:"NullPointerException" OR err_class:"NullPointerException")',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "search_stack": False})
        self.assertIn('_msg:"login"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        self.assertNotIn('stack:"login"', _MockVictoriaLogsHandler.last_requests[-1]["query"])

        # 验证 logger_or_class 对 $ / [] / () 做 RE2 字面量转义，避免内部类失效或 HTTP 400
        call_tool(self.backend, "search_by_code_anchor", {"logger_or_class": "VertxThirdPartyConfirmReq$WechatAuthHandler"})
        self.assertIn(
            'logger:~"VertxThirdPartyConfirmReq\\\\$WechatAuthHandler"',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )
        call_tool(self.backend, "search_by_code_anchor", {"logger_or_class": "Foo[1](bar)"})
        self.assertIn(
            'logger:~"Foo\\\\[1\\\\]\\\\(bar\\\\)"',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )

        # 验证中文 keyword 自动走 RE2 字面量子串匹配，支持显式 match_mode，且非法值抛 ValueError
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "补单"})
        self.assertIn(
            '(_msg:~"补单" OR stack:~"补单" OR err_class:~"补单")',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "补单[失败]", "search_stack": False})
        self.assertIn(
            '_msg:~"补单\\\\[失败\\\\]"',
            _MockVictoriaLogsHandler.last_requests[-1]["query"],
        )
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "match_mode": "substring", "search_stack": False})
        self.assertIn('_msg:~"login"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "补单", "match_mode": "word", "search_stack": False})
        self.assertIn('_msg:"补单"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        with self.assertRaises(ValueError):
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "match_mode": "regex"})

        # 验证时间窗统一规范化为 UTC RFC3339 Z 后缀
        call_tool(
            self.backend,
            "get_player_timeline",
            {
                "player_id": "10086",
                "start_time": "2026-12-20T10:00:00",
                "end_time": "2026-12-20T20:00:00+08:00",
            },
        )
        self.assertEqual(_MockVictoriaLogsHandler.last_requests[-1]["start"], "2026-12-20T10:00:00Z")
        self.assertEqual(_MockVictoriaLogsHandler.last_requests[-1]["end"], "2026-12-20T12:00:00Z")

        # 验证 aggregate_errors 在 server.py 层即钳制 limit 上限为 100（内部多查 1 条做 truncated 检测）
        call_tool(self.backend, "aggregate_errors", {"limit": 500})
        self.assertIn("limit 101", _MockVictoriaLogsHandler.last_requests[-1]["query"])

    def test_response_size_guard(self) -> None:
        with mock.patch.object(vl_mod, "_MAX_RESPONSE_BYTES", 32):
            with self.assertRaises(RuntimeError) as ctx:
                call_tool(self.backend, "get_player_timeline", {"player_id": "10086"})
            self.assertIn("超过上限", str(ctx.exception))

    def test_corrupted_gzip_raises_runtime_error(self) -> None:
        class _FakeResp:
            def __init__(self, payload: bytes) -> None:
                self._payload = payload
                self.headers = {"Content-Encoding": "gzip"}

            def read(self, size: int = -1) -> bytes:
                return self._payload[:size] if size >= 0 else self._payload

        for payload in (b"not-a-gzip-payload", gzip.compress(b"hello world")[:10]):
            with self.assertRaises(RuntimeError) as ctx:
                self.backend._read_bounded_response(_FakeResp(payload))
            self.assertIn("gzip 响应解压失败", str(ctx.exception))

    def test_auth_headers_and_bool_parsing(self) -> None:
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Basic dXNlcjpwYXNz")._headers()["Authorization"],
            "Basic dXNlcjpwYXNz",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Bearer tok123")._headers()["Authorization"],
            "Bearer tok123",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="rawtok")._headers()["Authorization"],
            "Bearer rawtok",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="X-Api-Key: secret")._headers()["X-Api-Key"],
            "secret",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="key_id:secret")._headers()["Authorization"],
            "Bearer key_id:secret",
        )

        from server import build_backend
        with mock.patch.dict(
            os.environ,
            {"LOG_BACKEND": "victorialogs", "LOG_AUTH_HEADER": "", "LOG_AUTH_USER": "ops", "LOG_AUTH_PASS": "p@ss"},
            clear=False,
        ):
            b = build_backend()
            assert isinstance(b, VictoriaLogsBackend)
            self.assertEqual(b._headers()["Authorization"], "Basic b3BzOnBAc3M=")

        _MockVictoriaLogsHandler.last_requests.clear()
        call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "include_bi": "false"})
        self.assertIn('log_type:="app"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "include_bi": "true"})
        self.assertNotIn('log_type:="app"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "search_stack": "0"})
        self.assertNotIn('stack:"login"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "search_stack": "1"})
        self.assertIn('stack:"login"', _MockVictoriaLogsHandler.last_requests[-1]["query"])
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "include_bi": "maybe"})

    def test_all_six_tools(self) -> None:
        h = call_tool(self.backend, "log_health", {})
        self.assertEqual(h["status"], "OK")
        self.assertEqual(len(h["streams"]), 1)

        tl = call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "include_bi": True})
        self.assertEqual(tl["count"], 1)
        self.assertIn("token=***", tl["entries"][0]["msg"])
        self.assertIn("password=***", tl["entries"][0]["msg"])

        tr = call_tool(self.backend, "get_trace_detail", {"trace_id": "abcdef0123456789"})
        self.assertEqual(tr["count"], 1)

        sc = call_tool(self.backend, "search_by_code_anchor", {"logger_or_class": "PlayerHandler", "keyword": "login"})
        self.assertEqual(sc["count"], 1)

        ag = call_tool(self.backend, "aggregate_errors", {})
        self.assertEqual(ag["count"], 1)
        self.assertIn("any(_msg) as sample_msg, any(trace_id) if (trace_id:*) as sample_trace_id", ag["query"])
        self.assertIn("token=***", ag["groups"][0]["sample_msg"])
        self.assertTrue(ag["groups"][0]["sample_msg"].endswith("...(truncated)"))
        self.assertEqual(ag["groups"][0]["sample_trace_id"], "tr_agg_001")

        ln = call_tool(self.backend, "locate_player_nodes", {"player_id": "10086"})
        self.assertEqual(len(ln["nodes"]), 1)

    def test_rpc_stdio_protocol(self) -> None:
        init_resp = handle_rpc_request(self.backend, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        assert init_resp is not None
        self.assertEqual(init_resp["result"]["serverInfo"]["name"], "game-ops-log-mcp")

        env = os.environ.copy()
        env["LOG_BACKEND"] = "victorialogs"
        env["LOG_BACKEND_URL"] = f"http://127.0.0.1:{self.port}"
        env["LOG_DEFAULT_ENV"] = "test"
        requests = (
            "[]\n"
            + '"ping"\n'
            + json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
            + "\n"
            + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            + "\n"
            + json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "log_health", "arguments": {}}})
            + "\n"
        )
        proc = subprocess.run(
            [sys.executable, os.path.join(_SCRIPT_DIR, "server.py")],
            input=requests,
            capture_output=True,
            text=True,
            env=env,
            timeout=10,
            check=True,
        )
        lines = [json.loads(line) for line in proc.stdout.strip().splitlines()]
        self.assertEqual(len(lines), 5)
        self.assertEqual(lines[0]["error"]["code"], -32600)
        self.assertEqual(lines[1]["error"]["code"], -32600)
        self.assertEqual(len(lines[3]["result"]["tools"]), 6)
        self.assertFalse(lines[4]["result"]["isError"])

    def test_timeout_validation_and_invalid_params(self) -> None:
        from server import _parse_timeout_sec
        self.assertEqual(_parse_timeout_sec(None), 15)
        self.assertEqual(_parse_timeout_sec(""), 15)
        self.assertEqual(_parse_timeout_sec("1"), 1)
        self.assertEqual(_parse_timeout_sec("300"), 300)
        for bad in ("0", "-5", "301", "abc"):
            with self.assertRaises(ValueError):
                _parse_timeout_sec(bad)

        bad_params = handle_rpc_request(self.backend, {"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": []})
        assert bad_params is not None
        self.assertEqual(bad_params["error"]["code"], -32602)

        bad_name = handle_rpc_request(self.backend, {"jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": {"name": 123}})
        assert bad_name is not None
        self.assertEqual(bad_name["error"]["code"], -32602)

        bad_args = handle_rpc_request(
            self.backend,
            {"jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": {"name": "log_health", "arguments": ["bad"]}},
        )
        assert bad_args is not None
        self.assertEqual(bad_args["error"]["code"], -32602)

    def test_levels_and_string_type_validation(self) -> None:
        # levels 误传字符串/非字符串元素/非列表时必须显式报错，不能按字符拆分静默查空
        for bad_levels in ("ERROR", ["ERROR", 123], [""], ["  "], {"level": "ERROR"}):
            with self.assertRaises(ValueError):
                call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "levels": bad_levels})
        with self.assertRaises(ValueError):
            self.backend.get_player_timeline(player_id="10086", levels="ERROR")  # type: ignore[arg-type]

        # 字符串参数类型防守
        for tool_name, bad_args in (
            ("log_health", {"env": ["test"]}),
            ("log_health", {"env": 123}),
            ("get_player_timeline", {"player_id": True}),
            ("get_player_timeline", {"player_id": "10086", "env": {"a": 1}}),
            ("search_by_code_anchor", {"keyword": "login", "node_id": 123}),
            ("search_by_code_anchor", {"keyword": "login", "level": ["ERROR"]}),
            ("aggregate_errors", {"server_id": ["s1"]}),
        ):
            with self.assertRaises(ValueError):
                call_tool(self.backend, tool_name, bad_args)

        # player_id / server_id 仍兼容整型 ID（防 LLM 传数字 ID 失败）
        tl = call_tool(self.backend, "get_player_timeline", {"player_id": 10086})
        self.assertEqual(tl["player_id"], "10086")
        sc = call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "server_id": 1})
        self.assertIn('server_id:="1"', sc["query"])

    def test_stats_truncation_detection_and_aggregate_description(self) -> None:
        from server import TOOL_DEFINITIONS

        agg_def = next(t for t in TOOL_DEFINITIONS if t["name"] == "aggregate_errors")
        self.assertIn("独立取样", agg_def["description"])

        h_ok = call_tool(self.backend, "log_health", {})
        self.assertFalse(h_ok["truncated"])
        h_trunc = call_tool(self.backend, "log_health", {"env": "many_streams"})
        self.assertTrue(h_trunc["truncated"])
        self.assertEqual(len(h_trunc["streams"]), 100)

        ag_ok = call_tool(self.backend, "aggregate_errors", {"limit": 5})
        self.assertFalse(ag_ok["truncated"])
        ag_trunc = call_tool(self.backend, "aggregate_errors", {"node_id": "many_errors", "limit": 2})
        self.assertTrue(ag_trunc["truncated"])
        self.assertEqual(ag_trunc["count"], 2)
        self.assertEqual(len(ag_trunc["groups"]), 2)

        ln_ok = call_tool(self.backend, "locate_player_nodes", {"player_id": "10086"})
        self.assertFalse(ln_ok["truncated"])
        self.assertIn("| sort by (last_seen) desc limit 101", ln_ok["query"])
        ln_trunc = call_tool(self.backend, "locate_player_nodes", {"player_id": "many_nodes"})
        self.assertTrue(ln_trunc["truncated"])
        self.assertEqual(len(ln_trunc["nodes"]), 100)

        # 验证 log_health 与 search_by_code_anchor 的查询显式 limit 与精确过滤前置顺序
        _MockVictoriaLogsHandler.last_requests.clear()
        call_tool(self.backend, "log_health", {})
        self.assertIn("| limit 101", _MockVictoriaLogsHandler.last_requests[-1]["query"])

        sc_order = call_tool(
            self.backend,
            "search_by_code_anchor",
            {"logger_or_class": "PlayerHandler", "keyword": "login", "level": "ERROR", "server_id": "s1", "node_id": "g1"},
        )
        q_order = sc_order["query"]
        self.assertLess(q_order.index('level:="ERROR"'), q_order.index('logger:~"PlayerHandler"'))
        self.assertLess(q_order.index('server_id:="s1"'), q_order.index('logger:~"PlayerHandler"'))
        self.assertLess(q_order.index('node_id:="g1"'), q_order.index('_msg:"login"'))

        # 验证半配置 Basic Auth 显式报错而非静默降级无鉴权
        from server import build_backend

        for env_patch in (
            {"LOG_BACKEND": "victorialogs", "LOG_AUTH_HEADER": "", "LOG_AUTH_USER": "ops", "LOG_AUTH_PASS": ""},
            {"LOG_BACKEND": "victorialogs", "LOG_AUTH_HEADER": "", "LOG_AUTH_USER": "", "LOG_AUTH_PASS": "secret"},
        ):
            with mock.patch.dict(os.environ, env_patch, clear=False):
                with self.assertRaises(ValueError):
                    build_backend()

        # 直接调用后端时，整型 server_id 也能正常归一化不抛 AttributeError
        direct = self.backend.search_by_code_anchor(
            logger_or_class=None,
            keyword="login",
            start_time="2026-12-20T00:00:00Z",
            end_time="2026-12-20T12:00:00Z",
            server_id=1001,  # type: ignore[arg-type]
        )
        self.assertIn('server_id:="1001"', direct["query"])

    def test_mask_regex_synced_with_vector_template(self) -> None:
        import re

        tmpl_path = os.path.normpath(os.path.join(_SCRIPT_DIR, "..", "config", "common", "vector.yaml.tmpl"))
        self.assertTrue(os.path.isfile(tmpl_path), f"missing vector template: {tmpl_path}")
        with open(tmpl_path, "r", encoding="utf-8") as fh:
            content = fh.read()

        patterns = re.findall(r"replace\((?:msg_str|stack_str),\s*r'([^']+)',\s*\"\$\{1\}\*\*\*\"\)", content)
        self.assertEqual(len(patterns), 6, f"expected 6 redaction regexes (.msg/.stack x 3), got {len(patterns)}")
        self.assertEqual(patterns[0], patterns[3], ".msg 与 .stack 的引号 KV 脱敏正则不一致")
        self.assertEqual(patterns[1], patterns[4], ".msg 与 .stack 的非引号 KV 脱敏正则不一致")
        self.assertEqual(patterns[2], patterns[5], ".msg 与 .stack 的方括号脱敏正则不一致")

        vec_quoted_kv = patterns[0].replace(r"\x27", r"\'")
        vec_kv = patterns[1].replace(r"\x27", r"\'")
        vec_bracket = patterns[2].replace(r"\x27", r"\'")

        # Python 正则把值段包成了第 2 个捕获组 (...)，去掉外层括号后应与 VRL 正则逐字符一致
        py_quoted_kv = vl_mod._SECRET_QUOTED_KV_PATTERN.pattern.replace(
            ")((?:[^\"\\\\\\r\\n]|\\\\[^\"\\r\\n])+)",
            ")(?:[^\"\\\\\\r\\n]|\\\\[^\"\\r\\n])+",
        )
        py_kv = vl_mod._SECRET_KV_PATTERN.pattern.replace(
            ")([^&\\s,;\"\\'\\\\\\}\\)\\]]+)",
            ")[^&\\s,;\"\\'\\\\\\}\\)\\]]+",
        )
        py_bracket = vl_mod._SECRET_BRACKET_PATTERN.pattern.replace(")([^\\]]+)", ")[^\\]]+")
        self.assertEqual(vec_quoted_kv, py_quoted_kv)
        self.assertEqual(vec_kv, py_kv)
        self.assertEqual(vec_bracket, py_bracket)


if __name__ == "__main__":
    unittest.main()
