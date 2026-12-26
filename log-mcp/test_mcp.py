"""ops/log-mcp 单元测试（Mock HTTP + 真实 stdio JSON-RPC 协议测试）。"""

from __future__ import annotations

import gzip
import io
import json
import os
import subprocess
import sys
import time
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
            if "GZIP_HTTP_ERROR" in q:
                self._send(500, "backend gzip boom 中文错误 Authorization: Bearer leak_secret_999")
                return
            if "HTML_200_PAGE" in q:
                self._send(200, "<html><body>SSO Login</body></html>")
                return
            if "CORRUPT_NDJSON_LINE" in q:
                self._send(200, '{"_msg":"ok"}\n{broken token=secret999\n')
                return
            if "TRUNCATED_PEM_CORRUPT" in q:
                long_pem = "-----BEGIN PRIVATE KEY-----\\n" + ("MIIEvQIBADAN" * 45) + "\\n-----END PRIVATE KEY-----"
                self._send(200, "{broken " + long_pem + "\n")
                return
            if "UNICODE_LS_NDJSON" in q:
                raw_row = '{"_time":"2026-12-20T09:00:00Z","level":"INFO","log_type":"app","_msg":"chat\u2028line2\u2029end"}\n'
                self._send(200, raw_row)
                return
            if "NAN_NDJSON_LINE" in q:
                self._send(200, '{"_msg":"ok","score":NaN}\n')
                return
            if "EMPTY_200_RESULT" in q:
                self._send(200, "")
                return
            if "REDIRECT_302" in q:
                self.send_response(302)
                self.send_header("Location", "http://evil.example.com/steal")
                self.end_headers()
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
                if "sort by (_time) asc" in q:
                    rows = list(reversed(rows))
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
            "redirect=https%3A%2F%2Fa.b%3Ftoken%3D***%26u%3D1",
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
        # 单引号、JSON 内嵌转义引号、URL 编码 %3A/%26、连字符 Header、微信支付/Cookie 与裸 signature 豁免
        self.assertEqual(
            mask_sensitive("password='secret123' {'token': 'abc 123', 'u': 'a'}"),
            "password='***' {'token': '***', 'u': 'a'}",
        )
        self.assertEqual(
            mask_sensitive(r'{"password":"foo\"bar","u":"a"}'),
            '{"password":"***","u":"a"}',
        )
        self.assertEqual(
            mask_sensitive(r'{"password":"\"secret\""}'),
            '{"password":"***"}',
        )
        self.assertEqual(
            mask_sensitive("token%3Asecret123%26u%3D1 Authorization%3ABearer%20jwt123%26x=1 X-Api-Key: sk-123456"),
            "token%3A***%26u%3D1 Authorization%3ABearer%20***%26x=1 X-Api-Key: ***",
        )
        self.assertEqual(
            mask_sensitive('pay_sig="ps123" api_v3_key="v3k" encodingAesKey="aes1" Set-Cookie: sid=abc; HttpOnly signature: "我是菜鸟"'),
            'pay_sig="***" api_v3_key="***" encodingAesKey="***" Set-Cookie: ***; HttpOnly signature: "我是菜鸟"',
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
                self._buf = io.BytesIO(payload)
                self.headers = {"Content-Encoding": "gzip"}

            def read(self, size: int = -1) -> bytes:
                return self._buf.read(size)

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

        # 验证 log_health 与 search_by_code_anchor 的查询显式排序 limit 与精确过滤前置顺序
        _MockVictoriaLogsHandler.last_requests.clear()
        call_tool(self.backend, "log_health", {})
        self.assertIn("| sort by (cnt) desc limit 101", _MockVictoriaLogsHandler.last_requests[-1]["query"])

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

        expected_count = len(vl_mod._SECRET_RULES)
        for var_name in ("msg_str", "stack_str", "bi_msg"):
            found = re.findall(rf"replace\({var_name},\s*r'([^']+)',\s*\"([^\"]+)\"\)", content)
            self.assertEqual(
                len(found),
                expected_count,
                f"expected {expected_count} redaction regexes for {var_name}, got {len(found)}",
            )
            for idx, ((vrl_pat, vrl_repl), (py_pat, _, expected_vrl_repl)) in enumerate(
                zip(found, vl_mod._SECRET_RULES), start=1
            ):
                normalized_vrl = vrl_pat.replace(r"\x27", "'")
                # 三端全量规则已消除负向前瞻，要求 Vector VRL 与 victorialogs.py 严格字符级一致（零漂移）
                self.assertEqual(
                    normalized_vrl,
                    py_pat.pattern,
                    f"{var_name} 第 {idx} 条脱敏正则与 victorialogs.py 不一致",
                )
                self.assertEqual(
                    vrl_repl,
                    expected_vrl_repl,
                    f"{var_name} 第 {idx} 条替换模板与 victorialogs.py 不一致",
                )

    def test_http_gzip_error_and_decompressed_limit(self) -> None:
        # 验证 gzip 压缩的 500 错误体能正确解压为可读 UTF-8，且脱敏敏感凭据
        with self.assertRaises(RuntimeError) as ctx:
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "GZIP_HTTP_ERROR"})
        err_msg = str(ctx.exception)
        self.assertIn("VictoriaLogs HTTP 500", err_msg)
        self.assertIn("backend gzip boom 中文错误", err_msg)
        self.assertNotIn("leak_secret_999", err_msg)
        self.assertIn("Authorization: Bearer ***", err_msg)

        # 验证压缩体未超限但解压后超 _MAX_RESPONSE_BYTES 时被流式拦截
        class _FakeGzipResp:
            def __init__(self, payload: bytes) -> None:
                self._buf = io.BytesIO(payload)
                self.headers = {"Content-Encoding": "gzip"}

            def read(self, size: int = -1) -> bytes:
                return self._buf.read(size)

        compressed_big = gzip.compress(b"A" * 2048)
        self.assertLess(len(compressed_big), 128)
        with mock.patch.object(vl_mod, "_MAX_RESPONSE_BYTES", 128):
            with self.assertRaises(RuntimeError) as ctx2:
                self.backend._read_bounded_response(_FakeGzipResp(compressed_big))
            self.assertIn("解压后响应体超过上限", str(ctx2.exception))

        # 验证墙钟总超时保护
        class _SlowResp:
            headers: dict[str, str] = {}

            def read(self, size: int = -1) -> bytes:
                return b"x"

        with self.assertRaises(RuntimeError) as ctx3:
            self.backend._read_bounded_response(_SlowResp(), deadline=time.monotonic() - 1.0)
        self.assertIn("超时", str(ctx3.exception))

    def test_round14_security_redaction_http_and_jsonrpc_hardening(self) -> None:
        # 1. URL 协议白名单与禁止内联 userinfo
        for bad_url in (
            "file:///etc/passwd",
            "ftp://127.0.0.1:9428",
            "http://127.0.0.1:9428/query?a=1",
            "http://127.0.0.1:9428#frag",
            "http://127.0.0.1:9428\r\nX-Inject: 1",
            f"http://admin:SuperSecretPass@127.0.0.1:{self.port}",
            "",
        ):
            with self.assertRaises(ValueError) as bad_url_err:
                VictoriaLogsBackend(bad_url)
            self.assertNotIn("SuperSecretPass", str(bad_url_err.exception))
        # 反代子路径合法保留
        subpath_backend = VictoriaLogsBackend("http://127.0.0.1:9428/vlogs/")
        self.assertEqual(subpath_backend.base_url, "http://127.0.0.1:9428/vlogs")

        # URLError 异常中的凭据同样经过脱敏
        dead_backend = VictoriaLogsBackend("http://127.0.0.1:1", timeout_sec=1)
        with mock.patch.object(
            dead_backend._opener,
            "open",
            side_effect=vl_mod.urllib.error.URLError("dial tcp https://admin:SuperSecretPass@10.0.0.1:9428 refused"),
        ):
            with self.assertRaises(RuntimeError) as url_err:
                dead_backend.health()
        self.assertNotIn("SuperSecretPass", str(url_err.exception))
        self.assertIn("https://admin:***@10.0.0.1:9428", str(url_err.exception))

        # 2. 禁止 302 跨源重定向（防 Authorization 泄露）
        authed_backend = VictoriaLogsBackend(f"http://127.0.0.1:{self.port}", auth_header="Bearer top_secret_tok")
        with self.assertRaises(RuntimeError) as redir_err:
            call_tool(authed_backend, "search_by_code_anchor", {"keyword": "REDIRECT_302"})
        self.assertIn("HTTP 302", str(redir_err.exception))
        self.assertIn("禁止自动重定向", str(redir_err.exception))

        # 3. HTTP 200 非 JSON / HTML / 损坏行报错且脱敏；空响应仍正常返回 []
        empty_res = call_tool(self.backend, "search_by_code_anchor", {"keyword": "EMPTY_200_RESULT"})
        self.assertEqual(empty_res["count"], 0)
        with self.assertRaises(RuntimeError) as html_err:
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "HTML_200_PAGE"})
        self.assertIn("非 JSON", str(html_err.exception))
        with self.assertRaises(RuntimeError) as corrupt_err:
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "CORRUPT_NDJSON_LINE"})
        self.assertIn("非 JSON", str(corrupt_err.exception))
        self.assertNotIn("secret999", str(corrupt_err.exception))

        # 4. 新增脱敏规则 + 误伤保护
        self.assertEqual(
            mask_sensitive("Cookie: session_id=abc123; sid=xyz789; user=bob, ip=1.2.3.4"),
            "Cookie: ***, ip=1.2.3.4",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; HttpOnly"),
            "Set-Cookie: ***; HttpOnly",
        )
        self.assertEqual(
            mask_sensitive("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "***",
        )
        self.assertEqual(
            mask_sensitive("Bearer abcdef1234567890 and Bearer token expired and Basic authentication failed"),
            "Bearer *** and Bearer token expired and Basic authentication failed",
        )
        self.assertEqual(
            mask_sensitive("https://admin:hunter2@api.internal/v1/login redis://:supersecretpass@10.0.0.5:6379/0"),
            "https://admin:***@api.internal/v1/login redis://:***@10.0.0.5:6379/0",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADAN\n-----END PRIVATE KEY-----"),
            "-----BEGIN PRIVATE KEY-----***-----END PRIVATE KEY-----",
        )
        self.assertEqual(
            mask_sensitive("HGET session:abcdef1234567890 player session: closed"),
            "HGET session:*** player session: closed",
        )
        self.assertEqual(
            mask_sensitive(r'{\\"token\\":\\"secret123\\",\\"u\\":\\"a\\"} {\"password\":\"foo\\\"bar\",\"u\":\"a\"}'),
            r'{\\"token\\":\\"***\\",\\"u\\":\\"a\\"} {\"password\":\"***\",\"u\":\"a\"}',
        )
        self.assertEqual(
            mask_sensitive("token%253Dsecret123%2526u%253D1 token%20%3D%20secret123 %22token%22%3A%22secret123%22"),
            "token%253D***%2526u%253D1 token%20%3D%20*** %22token%22%3A%22***%22",
        )
        self.assertEqual(
            mask_sensitive(r"authorization[Bearer secret123] token[abc\]def] Authorization: Token mytok999"),
            "authorization[***] token[***] Authorization: Token ***",
        )

        # 5. quote_logsql NUL 过滤 & Authorization:Bearer 无空格兼容（保留 key_id:secret 契约）
        self.assertNotIn("\x00", quote_logsql("abc\x00def"))
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Authorization:Bearer tok123")._headers()["Authorization"],
            "Bearer tok123",
        )
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Bearer ok\r\nEvil: 1")

        # 6. _clamp_limit / _parse_bool / call_tool 非法参数与未知键拦截
        from server import TOOL_DEFINITIONS, _clamp_limit, _parse_bool

        for tool_def in TOOL_DEFINITIONS:
            self.assertFalse(tool_def["inputSchema"].get("additionalProperties", True))
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"playerId": "10086"})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "log_health", [1])  # type: ignore[arg-type]
        for bad_lim in (float("inf"), float("nan"), 3.9, True):
            with self.assertRaises(ValueError):
                _clamp_limit(bad_lim)
        for bad_bool in (float("nan"), float("inf"), 2, 0.5):
            with self.assertRaises(ValueError):
                _parse_bool(bad_bool, False)

        # 7. LOG_DEFAULT_TZ 解析无时区时间戳
        _MockVictoriaLogsHandler.last_requests.clear()
        with mock.patch.dict(os.environ, {"LOG_DEFAULT_TZ": "+08:00"}, clear=False):
            tl_tz = call_tool(
                self.backend,
                "get_player_timeline",
                {
                    "player_id": "10086",
                    "start_time": "2026-12-20T14:00:00",
                    "end_time": "2026-12-20T16:00:00",
                },
            )
            self.assertEqual(tl_tz["window"]["start"], "2026-12-20T06:00:00Z")
            self.assertEqual(tl_tz["window"]["end"], "2026-12-20T08:00:00Z")

        # 8. JSON-RPC 2.0 严格校验 + stdio 超长行排空与深层递归保护
        for bad_req in (
            {},
            {"id": 1, "method": "ping"},
            {"jsonrpc": "1.0", "id": 1, "method": "ping"},
            {"jsonrpc": "2.0", "id": True, "method": "ping"},
            {"jsonrpc": "2.0", "id": [1], "method": "ping"},
            {"jsonrpc": "2.0", "id": 1.5, "method": "ping"},
            {"jsonrpc": "2.0", "id": 1, "method": 123},
        ):
            r = handle_rpc_request(self.backend, bad_req)
            assert r is not None
            self.assertEqual(r["error"]["code"], -32600, f"expected -32600 for {bad_req!r}, got {r!r}")

        env = os.environ.copy()
        env["LOG_BACKEND"] = "victorialogs"
        env["LOG_BACKEND_URL"] = f"http://127.0.0.1:{self.port}"
        deep_json = "[" * 2000 + "]" * 2000
        nan_json = '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"limit":NaN}}'
        oversized = '{"jsonrpc":"2.0","id":1,"method":"ping","pad":"' + ("A" * (1024 * 1024 + 128)) + '"}'
        frames = (
            nan_json
            + "\n"
            + deep_json
            + "\n"
            + oversized
            + "\n"
            + '{"jsonrpc":"2.0","id":42,"method":"ping"}\n'
        )
        proc = subprocess.run(
            [sys.executable, os.path.join(_SCRIPT_DIR, "server.py")],
            input=frames,
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=15,
            check=True,
        )
        out_lines = [json.loads(line) for line in proc.stdout.strip().splitlines()]
        self.assertEqual(len(out_lines), 4)
        self.assertEqual(out_lines[0]["error"]["code"], -32700)
        self.assertIn(out_lines[1]["error"]["code"], (-32700, -32600))
        self.assertEqual(out_lines[2]["error"]["code"], -32600)
        self.assertEqual(out_lines[3]["id"], 42)
        self.assertEqual(out_lines[3]["result"], {})

    def test_order_asc_desc_blank_window_bool_limit_and_jsonrpc_null_id(self) -> None:
        # order=asc / desc 排序行为（Mock 已真实区分 sort by (_time) asc/desc）
        _MockVictoriaLogsHandler.last_requests.clear()
        tl_asc = call_tool(self.backend, "get_player_timeline", {"account_id": "MULTI_ROWS", "order": "asc", "limit": 2})
        self.assertIn("sort by (_time) asc limit 3", _MockVictoriaLogsHandler.last_requests[-1]["query"])
        self.assertEqual(tl_asc["entries"][0]["msg"], "MULTI_ROWS_1")
        self.assertEqual(tl_asc["entries"][1]["msg"], "MULTI_ROWS_2")

        tl_desc = call_tool(self.backend, "get_player_timeline", {"account_id": "MULTI_ROWS", "order": "desc", "limit": 2})
        self.assertIn("sort by (_time) desc limit 3", _MockVictoriaLogsHandler.last_requests[-1]["query"])
        self.assertEqual(tl_desc["entries"][0]["msg"], "MULTI_ROWS_3")
        self.assertEqual(tl_desc["entries"][1]["msg"], "MULTI_ROWS_2")

        # 纯空白时间窗回退默认 24h
        ok_blank = call_tool(self.backend, "log_health", {"start_time": "   ", "end_time": "  "})
        self.assertEqual(ok_blank["status"], "OK")

        # limit 拒绝 bool（防止 limit=True 静默变 1）
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": "10086", "limit": True})

        # JSON-RPC 2.0：无 id 通知返回 None；"id": null 返回 -32600；非法 JSON 返回 -32700
        self.assertIsNone(handle_rpc_request(self.backend, {"jsonrpc": "2.0", "method": "notifications/initialized"}))
        null_id_resp = handle_rpc_request(self.backend, {"jsonrpc": "2.0", "id": None, "method": "ping"})
        assert null_id_resp is not None
        self.assertEqual(null_id_resp["error"]["code"], -32600)

        env = os.environ.copy()
        env["LOG_BACKEND"] = "victorialogs"
        env["LOG_BACKEND_URL"] = f"http://127.0.0.1:{self.port}"
        env["LOG_DEFAULT_ENV"] = "test"
        frames = (
            "{bad json\n"
            + json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"})
            + "\n"
            + json.dumps({"jsonrpc": "2.0", "id": None, "method": "ping"})
            + "\n"
            + json.dumps({"jsonrpc": "2.0", "id": 9, "method": "ping"})
            + "\n"
        )
        proc = subprocess.run(
            [sys.executable, os.path.join(_SCRIPT_DIR, "server.py")],
            input=frames,
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=10,
            check=True,
        )
        out_lines = [json.loads(line) for line in proc.stdout.strip().splitlines()]
        # 通知帧不输出，应有 3 条响应：-32700、-32600、id=9 的正常结果
        self.assertEqual(len(out_lines), 3)
        self.assertEqual(out_lines[0]["error"]["code"], -32700)
        self.assertEqual(out_lines[1]["error"]["code"], -32600)
        self.assertEqual(out_lines[2]["id"], 9)
        self.assertEqual(out_lines[2]["result"], {})

    def test_round15_redos_unicode_pem_and_validation_hardening(self) -> None:
        # 1. ReDoS 线性耗时保护（4000 个反斜杠、4000 个字母、重复未闭合 BEGIN）
        t0 = time.monotonic()
        mask_sensitive("\\" * 4000 + "x")
        mask_sensitive("a" * 4000)
        mask_sensitive("-----BEGIN PRIVATE KEY-----" * 80)
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        self.assertLess(elapsed_ms, 200.0, f"ReDoS guard exceeded 200ms: {elapsed_ms:.1f}ms")

        # 2. 第 15 轮新增脱敏绕过回归
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC"),
            "-----BEGIN PRIVATE KEY-----***",
        )
        self.assertEqual(
            mask_sensitive("redis://admin:p@ssw0rd@10.0.0.5:6379/0 https://admin:pass@host?email=bob@x.com"),
            "redis://admin:***@10.0.0.5:6379/0 https://admin:***@host?email=bob@x.com",
        )
        self.assertEqual(
            mask_sensitive('Cookie: a="b;c"; sid=SECRET999'),
            "Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; HttpOnly; token2=SECRET999"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive(r"\\'password\\':\\'MyPass123\\' \'password\':\'MyPass456\'"),
            r"\\'password\\':\\'***\\' \'password\':\'***\'",
        )
        self.assertEqual(
            mask_sensitive("token=secret%2522next_field %2522token%2522%253A%2522secret123%2522"),
            "token=***%2522next_field %2522token%2522%253A%2522***%2522",
        )
        self.assertEqual(
            mask_sensitive(r"password=abc\def token%5B0%5D=secret123 Authorization: Negotiate YIIsecret123"),
            "password=*** token%5B0%5D=*** Authorization: Negotiate ***",
        )
        # 确认受限反斜杠分支不二次破坏已脱敏的转义 JSON
        self.assertEqual(
            mask_sensitive(r'{\"password\":\"mysecret\",\"u\":\"a\"}'),
            r'{\"password\":\"***\",\"u\":\"a\"}',
        )

        # 3. U+2028 / U+2029 NDJSON 不被拦腰截断；NaN NDJSON 被拒绝；超长截断 PEM 不泄露私钥正文
        u_res = call_tool(self.backend, "search_by_code_anchor", {"keyword": "UNICODE_LS_NDJSON"})
        self.assertEqual(u_res["count"], 1)
        self.assertIn("\u2028", u_res["entries"][0]["msg"])
        with self.assertRaises(RuntimeError):
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "NAN_NDJSON_LINE"})
        with self.assertRaises(RuntimeError) as pem_err:
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "TRUNCATED_PEM_CORRUPT"})
        self.assertNotIn("MIIEvQIBADAN", str(pem_err.exception))

        # 4. 参数校验：start_time 拒整数、_clamp_limit 拒 0/负数/下划线/非ASCII数字、URL 拒 ; 和 ..、Auth 头拒空凭据并兼容 Token
        from server import _clamp_limit, _parse_timeout_sec

        with self.assertRaises(ValueError):
            call_tool(self.backend, "log_health", {"start_time": 20261220})  # type: ignore[dict-item]
        for bad_lim in (0, -50, "0", "-1", "1_000", "\u0661\u0660"):
            with self.assertRaises(ValueError):
                _clamp_limit(bad_lim)
        for bad_to in ("1_0", "\u0661\u0660"):
            with self.assertRaises(ValueError):
                _parse_timeout_sec(bad_to)
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Authorization:Token mytok")._headers()["Authorization"],
            "Token mytok",
        )
        for bad_auth in ("Authorization: Bearer   ", "Bearer", "X-Api-Key:   ", "Authorization:"):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend("http://127.0.0.1:9428", auth_header=bad_auth)
        for bad_url in (
            "http://127.0.0.1:9428/vlogs;param=1",
            "http://127.0.0.1:9428/vlogs/../admin",
            "http://127.0.0.1:9428/%2e%2e/admin",
        ):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)

        # 5. cli.py 对 5000 位超大整数与 NaN 优雅退出码 2（无未捕获 Traceback）
        cli_path = os.path.join(_SCRIPT_DIR, "cli.py")
        for bad_json in ('{"limit":' + ("9" * 5000) + "}", '{"limit":NaN}'):
            proc = subprocess.run(
                [sys.executable, cli_path, "log_health", bad_json],
                capture_output=True,
                text=True,
                encoding="utf-8",
                timeout=10,
            )
            self.assertEqual(proc.returncode, 2)
            self.assertNotIn("Traceback", proc.stderr)

    def test_round16_redaction_and_backend_hardening(self) -> None:
        """回归测试：第16轮 Set-Cookie Expires、中文紧邻密钥、转义尾反斜杠、PGP/config[token]、Token/ApiKey、标量校验与通信异常脱敏。"""
        import http.client
        from server import _parse_default_tz

        # 1. Set-Cookie Expires HTTP-date 不再截断后续 cookie，同时保持 HttpOnly 尾部不变
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc123; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/; tok2=REAL_SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc123; Expires=Wed, 21 Oct 2015 07:28:00 GMT; HttpOnly"),
            "Set-Cookie: ***; HttpOnly",
        )

        # 2. 中文紧邻 Bearer/JWT/session 不绕过，相邻 JWT 不吞分隔符，签名尾连字符正常脱敏
        self.assertEqual(
            mask_sensitive(
                "令牌Bearer abcdef1234567890 "
                "用户eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c,"
                "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiI4NzY1NDMyMSJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5- "
                "日志passport_session_12345678 会话session:abcdef1234"
            ),
            "令牌Bearer *** 用户***,*** 日志passport_session_*** 会话session:***",
        )

        # 3. 转义 JSON 值尾反斜杠不再吞掉闭合分隔符（双引号/单引号对称）
        self.assertEqual(
            mask_sensitive(r'{\"password\":\"foo\\\\\",\"token\":\"SECRET_TOK\"}'),
            r'{\"password\":\"***\",\"token\":\"***\"}',
        )
        self.assertEqual(
            mask_sensitive(r"{\'password\':\'foo\\\\\',\'token\':\'SECRET_TOK\'}"),
            r"{\'password\':\'***\',\'token\':\'***\'}",
        )

        # 4. config[token]=... 与 PGP 私钥块脱敏
        self.assertEqual(
            mask_sensitive('config[token]=mysecret123&ok=1 config%5Btoken%5D=mysecret123&ok=1 config["token"]="mysecret123"'),
            'config[token]=***&ok=1 config%5Btoken%5D=***&ok=1 config["token"]="***"',
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQOYBG...\n-----END PGP PRIVATE KEY BLOCK-----"),
            "-----BEGIN PGP PRIVATE KEY BLOCK-----***-----END PGP PRIVATE KEY BLOCK-----",
        )

        # 5. 转义反斜杠 ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive(r'{\"password\":\"' + ("\\" * 4000))
        self.assertLess((time.monotonic() - t0) * 1000.0, 200.0)

        # 6. _headers 裸 Token / ApiKey 方案不再误拼 Bearer
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Token mytok123")._headers()["Authorization"],
            "Token mytok123",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="ApiKey mykey123")._headers()["Authorization"],
            "ApiKey mykey123",
        )

        # 7. _TZ_OFFSET_PATTERN 拒绝非 ASCII 数字
        with self.assertRaises(ValueError):
            _parse_default_tz("+\u0660\u0668:\u0660\u0660")

        # 8. 后端方法直接调用时的标量类型与空 trace_id 校验
        with self.assertRaises(ValueError):
            self.backend.get_player_timeline(player_id=True)  # type: ignore[arg-type]
        with self.assertRaises(ValueError):
            self.backend.locate_player_nodes(account_id=["acc_1"])  # type: ignore[arg-type]
        with self.assertRaises(ValueError):
            self.backend.get_trace_detail("   ")
        with self.assertRaises(ValueError):
            self.backend.get_trace_detail(["tr_1"])  # type: ignore[arg-type]
        with self.assertRaises(ValueError):
            self.backend.search_by_code_anchor(logger_or_class=True, keyword=None, start_time="2026-01-01T00:00:00Z", end_time="2026-01-01T01:00:00Z")  # type: ignore[arg-type]

        # 9. _http_get 对 TimeoutError 与 HTTPException 统一脱敏包装为 RuntimeError
        class _FakeTimeoutOpener:
            def open(self, req, timeout=None):  # noqa: ANN001, ANN202
                raise TimeoutError("read timed out token=secret_timeout_123")

        class _FakeHttpErrOpener:
            def open(self, req, timeout=None):  # noqa: ANN001, ANN202
                raise http.client.IncompleteRead(b"password=secret_incomplete_456")

        b_to = VictoriaLogsBackend("http://127.0.0.1:9428")
        b_to._opener = _FakeTimeoutOpener()
        with self.assertRaises(RuntimeError) as to_ctx:
            b_to._http_get("/health")
        self.assertIn("请求超时", str(to_ctx.exception))
        self.assertNotIn("secret_timeout_123", str(to_ctx.exception))

        b_he = VictoriaLogsBackend("http://127.0.0.1:9428")
        b_he._opener = _FakeHttpErrOpener()
        with self.assertRaises(RuntimeError) as he_ctx:
            b_he._http_get("/health")
        self.assertIn("通信异常", str(he_ctx.exception))
        self.assertNotIn("secret_incomplete_456", str(he_ctx.exception))

    def test_round17_redaction_and_backend_hardening(self) -> None:
        """回归测试：第17轮数字时区 Expires、多重转义、AWS4/WECHATPAY2、扩展键名、URL/Header 校验与异常脱敏。"""
        # 1. Set-Cookie Expires 含数字时区偏移 +0000 / +0800 不再截断
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=topsecret123; Expires=Wed, 21 Oct 2026 07:28:00 +0000; HttpOnly; token2=leak456"),
            "Set-Cookie: ***",
        )
        # 2. 多重转义（2-16反斜杠）值内含 \\ 与 \" / \' 不再截断且保留闭合分隔符
        self.assertEqual(
            mask_sensitive(r'\\"token\\":\\"part1\\\\part2\\",\\"other\\":\\"ok\\"'),
            r'\\"token\\":\\"***\\",\\"other\\":\\"ok\\"',
        )
        self.assertEqual(
            mask_sensitive(r'\\"token\\":\\"part1\\\"part2\\"'),
            r'\\"token\\":\\"***\\"',
        )
        self.assertEqual(
            mask_sensitive(r"\\'token\\':\\'part1\\\\part2\\',\\'other\\':\\'ok\\'"),
            r"\\'token\\':\\'***\\',\\'other\\':\\'ok\\'",
        )
        # 3. AWS4-HMAC-SHA256 与 WECHATPAY2 多字段 Authorization 完整脱敏，同时不误伤裸 signature
        self.assertEqual(
            mask_sensitive(
                "Authorization: AWS4-HMAC-SHA256 Credential=AKIA1234567890/20261222/us-east-1/s3/aws4_request, SignedHeaders=host, Signature=abcdef123456"
            ),
            "Authorization: AWS4-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive(
                'Authorization: WECHATPAY2-SHA256-RSA2048 mchid="123456",nonce_str="abc",signature="sigsecret999"; ok=1'
            ),
            "Authorization: WECHATPAY2-SHA256-RSA2048 ***; ok=1",
        )
        self.assertEqual(mask_sensitive("signature=normal_non_auth_sig"), "signature=normal_non_auth_sig")
        # 4. secret_access_key / mch_key / partner_key、Cookie 空格等号、NBSP ASCII 空白一致性、100字符 URL 用户名
        self.assertEqual(
            mask_sensitive('{"secret_access_key":"AWSSECRET123456","mch_key":"WeChatMchKey123456","partner_key":"PKEY999"}'),
            '{"secret_access_key":"***","mch_key":"***","partner_key":"***"}',
        )
        self.assertEqual(mask_sensitive("Cookie: sid = secretSid999; foo = bar"), "Cookie: ***")
        self.assertEqual(mask_sensitive("token=abc\u00a0tail"), "token=***")
        long_user = "u" * 100
        self.assertEqual(
            mask_sensitive(f"https://{long_user}:mysecret@example.com/v1"),
            f"https://{long_user}:***@example.com/v1",
        )
        # 5. ReDoS 线性保护
        t0 = time.monotonic()
        mask_sensitive(r'\\"password\\":\\"' + ("\\" * 4000))
        mask_sensitive("Authorization: AWS4-HMAC-SHA256 " + ("a=b," * 1000))
        self.assertLess((time.monotonic() - t0) * 1000.0, 200.0)

        # 6. _validate_and_split_url 拒绝非法端口、双重编码 .. 与反斜杠
        for bad_url in (
            "http://127.0.0.1:abc",
            "http://127.0.0.1:99999",
            "http://127.0.0.1:0",
            "http://127.0.0.1:9428/a%252e%252e/b",
            r"http://127.0.0.1:9428/a\..\b",
        ):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)

        # 7. LOG_AUTH_HEADER 拒绝非 ASCII / NUL（且错误文本不回显原值），并补全扩展方案与下划线自定义头
        for bad_hdr in ("Bearer 密钥_secret_12345", "Bearer abc\x00def", "Authorization: Negotiate"):
            with self.assertRaises(ValueError) as hdr_ctx:
                VictoriaLogsBackend("http://127.0.0.1:9428", auth_header=bad_hdr)
            self.assertNotIn("secret_12345", str(hdr_ctx.exception))
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Authorization:Negotiate negtok123")._headers()["Authorization"],
            "Negotiate negtok123",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Authorization:OAuth oauthtok123")._headers()["Authorization"],
            "OAuth oauthtok123",
        )
        self.assertEqual(
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="X_API_KEY: keyval123")._headers()["X_API_KEY"],
            "keyval123",
        )

        # 8. handle_rpc_request 未捕获异常脱敏兜底
        class _BoomBackend(VictoriaLogsBackend):
            def health(self, env: str | None = None, start_time: str | None = None, end_time: str | None = None) -> dict[str, Any]:
                raise RuntimeError("boom token=rpc_secret_leak_999")

        resp = handle_rpc_request(
            _BoomBackend("http://127.0.0.1:9428"),
            {"jsonrpc": "2.0", "id": 99, "method": "tools/call", "params": {"name": "log_health", "arguments": {}}},
        )
        assert resp is not None
        self.assertTrue(resp["result"]["isError"])
        err_text = resp["result"]["content"][0]["text"]
        self.assertIn("token=***", err_text)
        self.assertNotIn("rpc_secret_leak_999", err_text)

        # 9. cli.py 顶层异常脱敏退出码 1（无裸 Traceback）
        cli_path = os.path.join(_SCRIPT_DIR, "cli.py")
        env = os.environ.copy()
        env["LOG_BACKEND"] = "victorialogs"
        env["LOG_BACKEND_URL"] = "http://127.0.0.1:9428"
        env["LOG_AUTH_HEADER"] = "Bearer 密钥_cli_secret_999"
        proc = subprocess.run(
            [sys.executable, cli_path, "log_health", "{}"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=10,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertNotIn("Traceback", proc.stderr)
        self.assertNotIn("cli_secret_999", proc.stderr)

    def test_round18_redaction_and_validation_hardening(self) -> None:
        """回归测试：第18轮 AWS4 SignedHeaders 多头、引号下标、%2527、Authorization 空格等号、三重转义边界、Set-Cookie 冒号时区与 URL/Bool/BasicAuth 校验。"""
        from server import _parse_bool, build_backend

        # 1. AWS4 SignedHeaders 含多个分号头不再泄露 Signature，WECHATPAY2 等号两侧空格完整脱敏
        self.assertEqual(
            mask_sensitive(
                "Authorization: AWS4-HMAC-SHA256 Credential=AKIA123/20261222/us-east-1/s3/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=fe5f80f77d5fa3"
            ),
            "Authorization: AWS4-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid = "123456", signature = "sigsecret999"'),
            "Authorization: WECHATPAY2-SHA256-RSA2048 ***",
        )

        # 2. 带引号下标 KV 不再泄露密钥值，且双重 URL 编码单引号 %2527 正确脱敏
        masked_idx = mask_sensitive("token['mykey']=SECRET999 token[\"mykey\"]=\"SECRET999\"")
        self.assertNotIn("SECRET999", masked_idx)
        self.assertEqual(masked_idx, "token[***]=*** token[***]=\"***\"")
        self.assertEqual(
            mask_sensitive("%2527token%2527%253D%2527mysecret123%2527 %27token%27%3D%27mysecret456%27"),
            "%2527token%2527%253D%2527***%2527 %27token%27%3D%27***%27",
        )

        # 3. Set-Cookie 冒号时区偏移 +00:00 与超过 3 个连续布尔属性不再截断，且不误伤逗号后非 Cookie 字段
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=topsecret123; Expires=Wed, 21 Oct 2026 07:28:00 +00:00; HttpOnly; token2=leak456"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=s1; HttpOnly; Secure; Partitioned; HttpOnly; sid2=LEAK2"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Path=/, ip=1.2.3.4, playerId=10086"),
            "Set-Cookie: ***, ip=1.2.3.4, playerId=10086",
        )

        # 4. 三重转义 JSON 不再吞掉后续业务字段，同时 2 层转义仍覆盖值内 \\ 与 \"
        self.assertEqual(
            mask_sensitive(r'{\\\"password\\\":\\\"secret123\\\",\\\"user\\\":\\\"bob\\\",\\\"order_id\\\":999}'),
            r'{\\\"password\\\":\\\"***\\\",\\\"user\\\":\\\"bob\\\",\\\"order_id\\\":999}',
        )
        self.assertEqual(
            mask_sensitive(r"{\\\'password\\\':\\\'secret123\\\',\\\'user\\\':\\\'bob\\\'}"),
            r"{\\\'password\\\':\\\'***\\\',\\\'user\\\':\\\'bob\\\'}",
        )
        self.assertEqual(
            mask_sensitive(r'\\"token\\":\\"part1\\\"part2\\",\\"other\\":\\"ok\\"'),
            r'\\"token\\":\\"***\\",\\"other\\":\\"ok\\"',
        )

        # 5. ReDoS 线性保护
        t0 = time.monotonic()
        mask_sensitive(r'\\\"password\\\":\\\"' + ("\\" * 4000))
        mask_sensitive("Authorization: AWS4-HMAC-SHA256 " + ("SignedHeaders=a;b," * 100))
        self.assertLess((time.monotonic() - t0) * 1000.0, 200.0)

        # 6. _validate_and_split_url 拒绝尾部孤立 ?/# 及 6 层嵌套编码
        for bad_url in (
            "http://127.0.0.1:9428/foo?",
            "http://127.0.0.1:9428/foo#",
            "http://127.0.0.1:9428/a/%25252525252e%25252525252e/b",
        ):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)

        # 7. _parse_bool 空字符串回退 default，避免静默关闭 search_stack
        self.assertTrue(_parse_bool("", True))
        self.assertTrue(_parse_bool("   ", True))
        self.assertFalse(_parse_bool("", False))
        _MockVictoriaLogsHandler.last_requests.clear()
        call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "search_stack": ""})
        self.assertIn('stack:"login"', _MockVictoriaLogsHandler.last_requests[-1]["query"])

        # 8. Basic Auth 拒绝含 ':' 用户名与纯空白密码
        for env_patch in (
            {"LOG_BACKEND": "victorialogs", "LOG_AUTH_HEADER": "", "LOG_AUTH_USER": "bad:user", "LOG_AUTH_PASS": "secret"},
            {"LOG_BACKEND": "victorialogs", "LOG_AUTH_HEADER": "", "LOG_AUTH_USER": "ops", "LOG_AUTH_PASS": "   "},
        ):
            with mock.patch.dict(os.environ, env_patch, clear=False):
                with self.assertRaises(ValueError):
                    build_backend()

    def test_round19_redaction_and_protocol_hardening(self) -> None:
        """回归测试：第19轮 Authorization Digest、Cookie 空值/双分号/无空格时区、Bearer URL编码/+、%09/小写PEM/JSON斜杠URL、受保护协议头与解码后%00/%3b。"""
        # 1. Authorization: Digest 完整脱敏
        self.assertEqual(
            mask_sensitive('Authorization: Digest username="alice", response="REAL_DIGEST_HASH"'),
            "Authorization: Digest ***",
        )
        # 2. Set-Cookie / Cookie 空值属性、双分号、无空格 Expires 时区均不再断裂，且保留末尾 HttpOnly 语义
        self.assertEqual(mask_sensitive("Set-Cookie: sid=abc; foo=; tok2=SECRET"), "Set-Cookie: ***")
        self.assertEqual(mask_sensitive("Cookie: a=1;; sid=REAL_SESSION_SECRET_999"), "Cookie: ***")
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc123; Expires=Wed, 21 Oct 2026 07:28:00GMT; tok2=SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc123; Expires=Wed, 21 Oct 2015 07:28:00 GMT; HttpOnly"),
            "Set-Cookie: ***; HttpOnly",
        )
        # 3. Bearer URL 编码、Bearer+、%09、passphrase、小写 PEM、JSON 转义 URL、逗号多连接串、连字符 passport-session
        self.assertEqual(
            mask_sensitive("Bearer ab%2Bcdefghijkl Bearer abcdefghijkl%2Bmnop Bearer+REAL_BEARER_TOKEN_12345"),
            "Bearer *** Bearer *** Bearer+***",
        )
        self.assertEqual(mask_sensitive("token%09=%09SECRET123 passphrase=MY_SECRET"), "token%09=%09*** passphrase=***")
        self.assertEqual(
            mask_sensitive("-----begin private key-----\nSECRET\n-----end private key-----"),
            "-----begin private key-----***-----end private key-----",
        )
        self.assertEqual(
            mask_sensitive(r"http:\/\/admin:SECRET@example.com\/api"),
            r"http:\/\/admin:***@example.com\/api",
        )
        self.assertEqual(
            mask_sensitive("redis://u:p1@h1:6379,redis://u:p2@h2:6379"),
            "redis://u:***@h1:6379,redis://u:***@h2:6379",
        )
        self.assertEqual(mask_sensitive("error passport-session-abcdef123456"), "error passport-session-***")

        # 4. 长 Bearer 与多编码 ReDoS 线性保护
        t0 = time.monotonic()
        mask_sensitive("Bearer " + ("a" * 4000))
        mask_sensitive("Bearer " + ("%2B" * 4000))
        mask_sensitive("Set-Cookie: a=1" + (";;;;" * 500))
        self.assertLess((time.monotonic() - t0) * 1000.0, 1500.0)

        # 5. LOG_AUTH_HEADER 禁止覆盖受保护 HTTP 协议头
        for bad_hdr in ("Host: evil.com", "Content-Length: 0", "Accept-Encoding: identity", "Transfer-Encoding: chunked"):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend("http://127.0.0.1:9428", auth_header=bad_hdr)

        # 6. _validate_and_split_url 拒绝解码后的 NUL (%00) 与分号 (%3b)
        for bad_url in (
            "http://127.0.0.1:9428/foo%00bar",
            "http://127.0.0.1:9428/a%3bparam=1",
            "http://127.0.0.1:9428/a%253bparam=1",
        ):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)

    def test_round20_redaction_and_url_hardening(self) -> None:
        """回归测试：第20轮 Cookie 未知无值属性、百分号编码 URL userinfo、ReDoS 保护及解码后 ?/# 拒绝。"""
        # 1. Cookie 未知无值属性不再中断后续敏感 Cookie，同时保持尾部 HttpOnly 语义
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; foo; sid2=REAL_SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Expires=Wed, 21 Oct 2015 07:28:00 GMT; HttpOnly"),
            "Set-Cookie: ***; HttpOnly",
        )

        # 2. 百分号编码 URL userinfo（单/双重编码、空用户名）完整脱敏，非 userinfo URL 不误伤
        self.assertEqual(
            mask_sensitive("url=https%3A%2F%2Fadmin%3Asuperpass%40db.internal%3A5432%2Fgame"),
            "url=https%3A%2F%2Fadmin%3A***%40db.internal%3A5432%2Fgame",
        )
        self.assertEqual(
            mask_sensitive("https%253A%252F%252Fadmin%253Ap%252Bss%2540db.internal redis%3A%2F%2F%3Asuperpass%4010.0.0.1"),
            "https%253A%252F%252Fadmin%253A***%2540db.internal redis%3A%2F%2F%3A***%4010.0.0.1",
        )
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fexample.com%2Ffoo%3Abar%40baz"),
            "https%3A%2F%2Fexample.com%2Ffoo%3Abar%40baz",
        )

        # 3. ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive("https%3A%2F%2Fadmin%3A" + ("a" * 4000))
        mask_sensitive("https%3A%2F%2Fadmin%3A" + ("%2B" * 4000))
        mask_sensitive("Set-Cookie: a=1" + (";foo" * 500))
        self.assertLess((time.monotonic() - t0) * 1000.0, 200.0)

        # 4. _validate_and_split_url 拒绝百分号编码后的 ? (%3F) 与 # (%23)
        for bad_url in (
            "http://127.0.0.1:9428/vlogs%3Ffoo=1",
            "http://127.0.0.1:9428/vlogs%253Ffoo=1",
            "http://127.0.0.1:9428/vlogs%23frag",
            "http://127.0.0.1:9428/vlogs%2523frag",
        ):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)

    def test_round21_redaction_and_contract_hardening(self) -> None:
        """回归测试：第21轮单/双层编码 URL 拆分、二次 JSON 转义 URL、7 反斜杠引号、单位数小时 Expires、Authorization 编码分隔符、转义方括号键、3.10 小数秒与直调 limit 校验。"""
        from server import _clamp_limit, _parse_iso_time

        # 1. 单/双层编码 URL 拆分：密码含 %2540/%2523/%252F/%253F 及用户名含 %20 完整脱敏，同时带端口+邮箱非密码 URL 不误伤
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fadmin%3Ap%2540ss%40example.com%2Fpath"),
            "https%3A%2F%2Fadmin%3A***%40example.com%2Fpath",
        )
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fmy%20user%3As3cr3t%40host https%3A%2F%2Fuser%3Ap%2523ss%252F1%253F2%40host"),
            "https%3A%2F%2Fmy%20user%3A***%40host https%3A%2F%2Fuser%3A***%40host",
        )
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fexample.com%3A8080%2Fapi%3Femail%3Dbob%40x.com"),
            "https%3A%2F%2Fexample.com%3A8080%2Fapi%3Femail%3Dbob%40x.com",
        )

        # 2. 二次 JSON 转义 URL、7 反斜杠嵌套引号、Set-Cookie 单位数小时与 10 flag、Authorization 编码分隔符、转义方括号键
        self.assertEqual(
            mask_sensitive(r"http:\\/\\/admin:SECRET123@example.com\\/api"),
            r"http:\\/\\/admin:***@example.com\\/api",
        )
        self.assertEqual(
            mask_sensitive(r'{\\\"password\\\":\\\"part1\\\\\\\"part2\\\",\\\"user\\\":\\\"bob\\\"}'),
            r'{\\\"password\\\":\\\"***\\\",\\\"user\\\":\\\"bob\\\"}',
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Expires=Wed, 21 Oct 2026 7:28:00 GMT; tok2=REAL_SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; f1; f2; f3; f4; f5; f6; f7; f8; f9; f10; tok2=REAL_SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: Digest%20username="alice",%20response="DIGEST_SECRET"'),
            "Authorization: Digest%20***",
        )
        self.assertEqual(
            mask_sensitive(r'token[\"mykey\"]=\"SECRET999\"'),
            r'token[***]=\"***\"',
        )

        # 3. _parse_iso_time 归一化任意位小数秒（兼容 Python 3.10）
        self.assertEqual(_parse_iso_time("2026-12-20T14:00:00.1Z", "start_time").microsecond, 100000)
        self.assertEqual(_parse_iso_time("2026-12-20T14:00:00.123456789Z", "start_time").microsecond, 123456)

        # 4. _ASCII_INT_PATTERN 使用 \Z 拒绝含换行尾部的字符串（直接匹配不误放行）
        from server import _ASCII_INT_PATTERN

        self.assertIsNone(_ASCII_INT_PATTERN.match("10\n"))
        self.assertIsNotNone(_ASCII_INT_PATTERN.match("10"))

        # 5. 直调 VictoriaLogsBackend 拦截 bool/float/0 limit，且 get_trace_detail 返回 window
        for bad_lim in (True, False, 3.5, 0, -1):
            with self.assertRaises(ValueError):
                self.backend.get_player_timeline(player_id="1001", limit=bad_lim)  # type: ignore[arg-type]
            with self.assertRaises(ValueError):
                self.backend.get_trace_detail("tr_1", limit=bad_lim)  # type: ignore[arg-type]
            with self.assertRaises(ValueError):
                self.backend.aggregate_errors("2026-01-01T00:00:00Z", "2026-01-01T01:00:00Z", limit=bad_lim)  # type: ignore[arg-type]
        trace_res = self.backend.get_trace_detail("trace_abc", start_time="2026-01-01T00:00:00Z", end_time="2026-01-01T01:00:00Z")
        self.assertEqual(trace_res["window"], {"start": "2026-01-01T00:00:00Z", "end": "2026-01-01T01:00:00Z"})

    def test_round22_redaction_and_hardening(self) -> None:
        """回归测试：第22轮 7/15 反斜杠闭合保留、3 反斜杠内嵌 5 反斜杠引号、Set-Cookie 扩展、Bearer %2B、转义方括号键、PEM 连字符、200 字符用户名及 _validate_and_split_url 单值返回。"""
        from backends.victorialogs import _validate_and_split_url

        # 1. 7/15 反斜杠深层 JSON 闭合引号不被吞噬，后续字段完整保留
        self.assertEqual(
            mask_sensitive(r'{\\\\\\\"password\\\\\\\":\\\\\\\"topsecret\\\\\\\",\\\\\\\"userId\\\\\\\":12345,\\\\\\\"status\\\\\\\":\\\\\\\"ok\\\\\\\"}'),
            r'{\\\\\\\"password\\\\\\\":\\\\\\\"***\\\\\\\",\\\\\\\"userId\\\\\\\":12345,\\\\\\\"status\\\\\\\":\\\\\\\"ok\\\\\\\"}',
        )
        self.assertEqual(
            mask_sensitive(r'{\\\\\\\\\\\\\\\"password\\\\\\\\\\\\\\\":\\\\\\\\\\\\\\\"supersecret\\\\\\\\\\\\\\\",\\\\\\\\\\\\\\\"ok\\\\\\\\\\\\\\\":1}'),
            r'{\\\\\\\\\\\\\\\"password\\\\\\\\\\\\\\\":\\\\\\\\\\\\\\\"***\\\\\\\\\\\\\\\",\\\\\\\\\\\\\\\"ok\\\\\\\\\\\\\\\":1}',
        )
        self.assertEqual(
            mask_sensitive(r"{\\\\\\\'token\\\\\\\':\\\\\\\'topsecret\\\\\\\',\\\\\\\'ok\\\\\\\':1}"),
            r"{\\\\\\\'token\\\\\\\':\\\\\\\'***\\\\\\\',\\\\\\\'ok\\\\\\\':1}",
        )
        # 3 反斜杠 JSON 内嵌 5 反斜杠转义引号不再截断漏脱敏
        self.assertEqual(
            mask_sensitive(r'\\\"token\\\": \\\"abc\\\\\"defSecret99\\\"'),
            r'\\\"token\\\": \\\"***\\\"',
        )
        self.assertEqual(
            mask_sensitive(r"\\\'token\\\': \\\'abc\\\\\'defSecret99\\\'"),
            r"\\\'token\\\': \\\'***\\\'",
        )

        # 2. Set-Cookie：Expires 逗号无空格、Z 时区、中间含空格扩展属性均不截断，且不误吞尾随普通日志
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Expires=Wed,21 Oct 2026 07:28:00 GMT; sid2=REAL_SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Expires=Wed, 21 Oct 2026 07:28:00 Z; sid2=REAL_SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=mySidVal123; CustomAttr=foo bar; sid2=secondSecret456"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=mySidVal123; Path=/ user=alice status=ok"),
            "Set-Cookie: *** user=alice status=ok",
        )

        # 3. Bearer %2B/%252B、转义方括号键、PEM 连字符/下划线算法名、200 字符 URL 用户名
        self.assertEqual(
            mask_sensitive("Bearer%2BREAL_TOKEN_12345 Bearer%252BREAL_TOKEN_67890"),
            "Bearer%2B*** Bearer%252B***",
        )
        self.assertEqual(
            mask_sensitive(r"headers\[token\]=SECRET123 token\[mykey\]=SECRET456"),
            r"headers\[token\]=*** token\[mykey\]=***",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN ED25519-SK PRIVATE KEY-----\nSECRET_KEY_DATA\n-----END ED25519-SK PRIVATE KEY-----"),
            "-----BEGIN ED25519-SK PRIVATE KEY-----***-----END ED25519-SK PRIVATE KEY-----",
        )
        long_user = "u" * 200
        self.assertEqual(
            mask_sensitive(f"https://{long_user}:SECRET_PASS@example.com/api"),
            f"https://{long_user}:***@example.com/api",
        )

        # 4. 中间含空格属性 Cookie ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive("Set-Cookie: a=1" + ("; k=v w" * 500))
        self.assertLess((time.monotonic() - t0) * 1000.0, 200.0)

        # 5. _validate_and_split_url 精简为单 str 返回
        self.assertEqual(_validate_and_split_url("http://127.0.0.1:9428/"), "http://127.0.0.1:9428")

    def test_round23_redaction_url_and_unknown_tool(self) -> None:
        """回归测试：第23轮 URL 编码态结构化 Authorization、3/7 反斜杠 URL userinfo、URL 路径段校验与未知工具 -32602。"""
        from backends.victorialogs import _validate_and_split_url

        # 1. URL 编码 / 二次编码结构化 Authorization 头（WECHATPAY2 / Digest / AWS4）
        self.assertEqual(
            mask_sensitive("Authorization%3A%20WECHATPAY2-SHA256-RSA2048%20mchid%3D%221900%22%2Csignature%3D%22SECRET_SIG%22&other=1"),
            "Authorization%3A%20WECHATPAY2-SHA256-RSA2048%20***&other=1",
        )
        self.assertEqual(
            mask_sensitive("Authorization%253A%2520WECHATPAY2-SHA256-RSA2048%2520mchid%253D%25221900%2522%252Csignature%253D%2522SECRET_SIG%2522"),
            "Authorization%253A%2520WECHATPAY2-SHA256-RSA2048%2520***",
        )
        self.assertEqual(
            mask_sensitive("Authorization%3A%20Digest%20username%3D%22alice%22%2Cresponse%3D%22SECRETMD5HASH%22"),
            "Authorization%3A%20Digest%20***",
        )
        self.assertEqual(
            mask_sensitive("Authorization%3A%20AWS4-HMAC-SHA256%20Credential%3DAKIA123%2Faws4_request%2CSignedHeaders%3Dcontent-type%3Bhost%2CSignature%3DSECRET_AWS_SIG%26next%3D1"),
            "Authorization%3A%20AWS4-HMAC-SHA256%20***%26next%3D1",
        )
        self.assertEqual(
            mask_sensitive("Authorization%253A%2520AWS4-HMAC-SHA256%2520Credential%253DAKIA123%252Faws4_request%252CSignedHeaders%253Dcontent-type%253Bhost%252CSignature%253DSECRET_AWS_SIG"),
            "Authorization%253A%2520AWS4-HMAC-SHA256%2520***",
        )

        # 2. 3/7 反斜杠多层 JSON 转义 URL userinfo
        self.assertEqual(
            mask_sensitive(r"https:\\\/\\\/user:s3cr3t@example.com/path"),
            r"https:\\\/\\\/user:***@example.com/path",
        )
        bs7 = "\\" * 7
        self.assertEqual(
            mask_sensitive(f"https:{bs7}/{bs7}/user:s3cr3t@example.com/path"),
            f"https:{bs7}/{bs7}/user:***@example.com/path",
        )

        # 3. 编码态结构化 Authorization ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive("Authorization%3A%20WECHATPAY2-SHA256-RSA2048%20mchid%3D%22" + ("a" * 4000))
        mask_sensitive("Authorization%253A%2520Digest%2520username%253D%2522" + ("%20" * 2000))
        mask_sensitive("Authorization%3A%20AWS4-HMAC-SHA256%20" + ("SignedHeaders%3Da%3Bb%2C" * 200))
        self.assertLess((time.monotonic() - t0) * 1000.0, 1500.0)

        # 4. _validate_and_split_url：允许合法包含 ".." 的非穿越路径名，拒绝真实 ".." 穿越段，畸形 IPv6 报中文错
        self.assertEqual(
            _validate_and_split_url("http://127.0.0.1:9428/prefix/foo..bar/"),
            "http://127.0.0.1:9428/prefix/foo..bar",
        )
        with self.assertRaises(ValueError) as ctx_trav:
            _validate_and_split_url("http://127.0.0.1:9428/a/../b")
        self.assertIn("..", str(ctx_trav.exception))
        with self.assertRaises(ValueError) as ctx_ipv6:
            _validate_and_split_url("http://[invalid")
        self.assertIn("IPv6", str(ctx_ipv6.exception))
        self.assertIn("非法 LOG_BACKEND_URL", str(ctx_ipv6.exception))

        # 5. tools/call 未知工具名按 MCP 规范返回 JSON-RPC -32602
        unknown_resp = handle_rpc_request(
            self.backend,
            {"jsonrpc": "2.0", "id": 230, "method": "tools/call", "params": {"name": "no_such_tool", "arguments": {}}},
        )
        assert unknown_resp is not None
        self.assertIn("error", unknown_resp)
        self.assertEqual(unknown_resp["error"]["code"], -32602)
        self.assertIn("Unknown tool", unknown_resp["error"]["message"])

    def test_round24_redaction_and_protocol_hardening(self) -> None:
        """回归测试：第24轮结构化 Auth 转义/单引号、编码引号 KV 含空格、多段 session:、receipt-data、-32601 脱敏与超窗微秒提示。"""
        # 1. 结构化 Authorization 单层转义双引号与单引号
        self.assertEqual(
            mask_sensitive(r'{"headers":"Authorization: WECHATPAY2-SHA256-RSA2048 mchid=\"1900\",serial_no=\"ABC\",signature=\"REAL_SIG_999\""}'),
            '{"headers":"Authorization: WECHATPAY2-SHA256-RSA2048 ***"}',
        )
        self.assertEqual(
            mask_sensitive(r'Authorization: Digest username=\"alice\", response=\"REAL_DIGEST_999\"'),
            "Authorization: Digest ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: WECHATPAY2-SHA256-RSA2048 mchid='1900', signature='REAL_SIG_999'"),
            "Authorization: WECHATPAY2-SHA256-RSA2048 ***",
        )

        # 2. URL 编码引号 KV 含空格
        self.assertEqual(mask_sensitive("token=%22my secret val%22&user=alice"), "token=%22***%22&user=alice")
        self.assertEqual(mask_sensitive("token=%27my secret val%27&user=alice"), "token=%27***%27&user=alice")
        self.assertEqual(mask_sensitive("token=%2522my secret val%2522&user=alice"), "token=%2522***%2522&user=alice")
        self.assertEqual(mask_sensitive("token=%2527my secret val%2527&user=alice"), "token=%2527***%2527&user=alice")

        # 3. 多段 session: 与 Apple IAP receipt-data
        self.assertEqual(
            mask_sensitive("redis key session:game:10086:REAL_SESSION_TOKEN ok"),
            "redis key session:*** ok",
        )
        self.assertEqual(mask_sensitive("session: closed by peer"), "session: closed by peer")
        self.assertEqual(
            mask_sensitive('receipt-data=MIITXgYJKoZIhvcNAQcCoIIT receipt_data="MIIT_BASE64_DATA"'),
            'receipt-data=*** receipt_data="***"',
        )

        # 4. -32601 Method not found 脱敏 method
        resp_method = handle_rpc_request(
            self.backend,
            {"jsonrpc": "2.0", "id": 240, "method": "token=SECRET123"},
        )
        assert resp_method is not None
        self.assertEqual(resp_method["error"]["code"], -32601)
        self.assertNotIn("SECRET123", resp_method["error"]["message"])
        self.assertIn("token=***", resp_method["error"]["message"])

        # 5. 时间窗仅超 1 微秒时避免矛盾输出 "当前 168.00h，最大允许 168h"
        with self.assertRaises(ValueError) as ctx_win:
            call_tool(
                self.backend,
                "get_player_timeline",
                {
                    "player_id": "10086",
                    "start_time": "2026-12-01T00:00:00Z",
                    "end_time": "2026-12-08T00:00:00.000001Z",
                },
            )
        self.assertIn(">168h", str(ctx_win.exception))
        self.assertNotIn("168.00h", str(ctx_win.exception))

        # 6. R24 ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid="' + ("a" * 4000))
        mask_sensitive(r'Authorization: WECHATPAY2-SHA256-RSA2048 mchid=\"' + ("a" * 4000))
        mask_sensitive("Authorization: WECHATPAY2-SHA256-RSA2048 mchid='" + ("a" * 4000))
        mask_sensitive("token=%22" + ("a" * 4000))
        mask_sensitive("token=%22" + ("%20" * 2000))
        mask_sensitive("token=%2522" + ("%20" * 2000))
        self.assertLess((time.monotonic() - t0) * 1000.0, 1500.0)

    def test_round25_redaction_and_backend_hardening(self) -> None:
        """回归测试：第25轮 %09/%2509 空白、混合斜杠 URL userinfo、proxy-authorization 禁用、quote_logsql 控制符清理与 aggregate_errors logger 脱敏。"""
        # 1. 结构化 Authorization 与裸 Bearer 兼容 %09 / %2509
        self.assertEqual(
            mask_sensitive("Authorization%3A%20WECHATPAY2-SHA256-RSA2048%09mchid%3D%221900%22%2Csignature%3D%22secret123%22"),
            "Authorization%3A%20WECHATPAY2-SHA256-RSA2048%09***",
        )
        self.assertEqual(
            mask_sensitive("Authorization%3A%20Digest%20username%3D%22a%22%2C%09response%3D%22secret123%22"),
            "Authorization%3A%20Digest%20***",
        )
        self.assertEqual(
            mask_sensitive("Authorization%253A%2520Digest%2520username%253D%2522a%2522%252C%2509response%253D%2522secret123%2522"),
            "Authorization%253A%2520Digest%2520***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: Bearer%09topSecretToken1234"),
            "Authorization: Bearer%09***",
        )
        self.assertEqual(
            mask_sensitive("Bearer%09abcdef123456 Bearer%2509abcdef123456"),
            "Bearer%09*** Bearer%2509***",
        )

        # 2. 混合斜杠/反斜杠转义 URL userinfo 完整脱敏
        self.assertEqual(
            mask_sensitive(r"http:/\/user:s3cr3t@example.com/ http:\//user:s3cr3t@example.com/"),
            r"http:/\/user:***@example.com/ http:\//user:***@example.com/",
        )

        # 3. LOG_AUTH_HEADER 禁止覆盖 Proxy-Authorization
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Proxy-Authorization: Basic dXNlcjpwYXNz")

        # 4. quote_logsql 清理其余 ASCII 控制字符（保留 \t）
        quoted = quote_logsql("a\x01b\x07c\x0bd\x1fe\x7ff\tg")
        self.assertEqual(quoted, '"a b c d e f\tg"')

        # 5. aggregate_errors 对聚合结果中的 logger 也执行脱敏
        fake_row = {
            "service": "gameserver",
            "node_id": "game_1",
            "level": "ERROR",
            "logger": "bi.token=SUPER_SECRET_999",
            "err_class": "",
            "cnt": "3",
            "last_seen": "2026-12-23T00:00:00Z",
            "sample_msg": "password=MY_PASS",
        }
        old_query = self.backend._query_ndjson
        try:
            self.backend._query_ndjson = lambda *args, **kwargs: [dict(fake_row)]  # type: ignore[method-assign]
            res = self.backend.aggregate_errors(start_time="2026-12-23T00:00:00Z", end_time="2026-12-23T01:00:00Z")
        finally:
            self.backend._query_ndjson = old_query  # type: ignore[method-assign]
        self.assertEqual(res["count"], 1)
        self.assertEqual(res["groups"][0]["logger"], "bi.token=***")
        self.assertEqual(res["groups"][0]["sample_msg"], "password=***")

    def test_round26_list_json_array_jwt_and_url_hardening(self) -> None:
        """回归测试：第26轮列表/JSON数组凭据脱敏、短Payload与编码点号JWT、jwt键名、二次编码URL混合用户名及URL校验严格化。"""
        # 1. Java List / JSON 数组凭据完整脱敏且保留外层方括号与引号结构
        self.assertEqual(
            mask_sensitive("headers={Authorization=[Bearer mySecretToken123456]}"),
            "headers={Authorization=[***]}",
        )
        self.assertEqual(
            mask_sensitive("headers={Authorization=[Basic dXNlcjpwYXNzMTIzNDU=]}"),
            "headers={Authorization=[***]}",
        )
        self.assertEqual(
            mask_sensitive('headers={Authorization=[WECHATPAY2-SHA256-RSA2048 mchid="1900",signature="SecretSig12345=="]}'),
            "headers={Authorization=[***]}",
        )
        self.assertEqual(
            mask_sensitive('{"Authorization": ["Basic dXNlcjpwYXNzMTIzNDU="]}'),
            '{"Authorization": ["***"]}',
        )
        self.assertEqual(
            mask_sensitive('{"Cookie": ["sid=secret123; other=secret456"]}'),
            '{"Cookie": ["***"]}',
        )
        self.assertEqual(
            mask_sensitive("headers={Cookie=[sid=secret123; other=secret456]}"),
            "headers={Cookie=[***]}",
        )
        self.assertEqual(
            mask_sensitive('{"Authorization": []}'),
            '{"Authorization": []}',
        )

        # 2. 短 Payload JWT、URL 编码点号 JWT、jwt 键名与二次编码 URL 混合用户名
        self.assertEqual(
            mask_sensitive("tok=eyJhbGciOiJIUzI1NiJ9.eyJpZCI6MX0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "tok=***",
        )
        self.assertEqual(
            mask_sensitive("raw eyJhbGciOiJIUzI1NiJ9%2EeyJzdWIiOiIxMjM0NTY3ODkwIn0%2ESflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c end"),
            "raw *** end",
        )
        self.assertEqual(
            mask_sensitive("jwt=opaque_jwt_token_value_12345"),
            "jwt=***",
        )
        self.assertEqual(
            mask_sensitive("http%253A%252F%252Fuser%2B1%253AMySecret99%2540host"),
            "http%253A%252F%252Fuser%2B1%253A***%2540host",
        )

        # 3. _validate_and_split_url 在 strip 前拒绝 CR/LF 并拒绝 '.' 路径段（容忍首尾空格/Tab）
        for bad_url in (
            "http://127.0.0.1:9428\n",
            "http://127.0.0.1:9428\r\n",
            "http://127.0.0.1:9428/./vlogs",
            "http://127.0.0.1:9428/%2e/vlogs",
            "http://127.0.0.1:9428/%252e/vlogs",
        ):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)
        ok_backend = VictoriaLogsBackend("  http://127.0.0.1:9428/vlogs/  ")
        self.assertEqual(ok_backend.base_url, "http://127.0.0.1:9428/vlogs")

    def test_round27_array_url_jwt_proxy_and_entry_hardening(self) -> None:
        """回归测试：第27轮多元素/多行/编码数组、正文含[无引号值、字面\\n/\\t边界、带换行JWT、混合编码URL、出口字段脱敏、Schema与代理禁用。"""
        from backends.victorialogs import _normalize_entry
        from server import TOOL_DEFINITIONS

        # 1. 多元素 / 美化多行 / URL 编码列表数组脱敏，且不破坏空数组与正文含 [ 的无引号值
        self.assertEqual(
            mask_sensitive('{"Authorization": ["Basic dXNlcjpwYXNzMTIzNDU=", "Basic b3RoZXI6c2VjcmV0OTk="]}'),
            '{"Authorization": ["***"]}',
        )
        self.assertEqual(
            mask_sensitive('{"token": ["secret1", "secret2"]}'),
            '{"token": ["***"]}',
        )
        self.assertEqual(
            mask_sensitive('headers={Cookie=[sid=secret123, other=secret456]}'),
            'headers={Cookie=[***]}',
        )
        self.assertEqual(
            mask_sensitive('{"password": [\n"secret1"\n]}'),
            '{"password": [\n"***"\n]}',
        )
        self.assertEqual(
            mask_sensitive('{"Authorization": %5B"Basic dXNlcjpwYXNzMTIzNDU="%5D}'),
            '{"Authorization": %5B***%5D}',
        )
        self.assertEqual(
            mask_sensitive("token=%5B%22secret1%22%2C%22secret2%22%5D token=%255B%2522secret1%2522%255D token=%5B%5D"),
            "token=%5B***%5D token=%255B***%255D token=%5B%5D",
        )
        self.assertEqual(mask_sensitive("token=abc[def"), "token=***")

        # 2. 字面 \n / \t 边界、带换行 JSON Payload JWT 与混合编码 URL userinfo
        self.assertEqual(
            mask_sensitive(r"msg:\neyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.abc123def456 header:\tBearer abcdef1234567890"),
            r"msg:\n*** header:\tBearer ***",
        )
        self.assertEqual(
            mask_sensitive("eyJhbGciOiJIUzI1NiJ9.ewogICJzdWIiOiIxMjM0In0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"),
            "***",
        )
        self.assertEqual(
            mask_sensitive("https://user%3Apass%40example.com/path http:%2f%2fuser:pass@example.com/path http%3a//user:pass@example.com/path"),
            "https://user%3A***%40example.com/path http:%2f%2fuser:***@example.com/path http%3a//user:***@example.com/path",
        )
        self.assertEqual(
            mask_sensitive("https://example.com:8080/api?email=bob@x.com"),
            "https://example.com:8080/api?email=bob@x.com",
        )

        # 3. _normalize_entry 对 logger / event / msg_name 同样执行出口脱敏
        normalized = _normalize_entry(
            {
                "logger": "bi.token=LOGGER_SECRET",
                "event": "pay?secret=EVENT_SECRET",
                "msg_name": "GET /cb?access_token=MSG_SECRET",
                "msg": "ok",
            }
        )
        self.assertEqual(normalized["logger"], "bi.token=***")
        self.assertEqual(normalized["event"], "pay?secret=***")
        self.assertEqual(normalized["msg_name"], "GET /cb?access_token=***")

        # 4. get_trace_detail Schema 描述与 default_hours=48 对齐
        trace_tool = next(t for t in TOOL_DEFINITIONS if t["name"] == "get_trace_detail")
        self.assertIn("48h", trace_tool["inputSchema"]["properties"]["start_time"]["description"])

        # 5. 默认禁用宿主机环境代理，显式 allow_env_proxy=True 才允许继承代理
        import urllib.request

        old_http_proxy = os.environ.get("HTTP_PROXY")
        os.environ["HTTP_PROXY"] = "http://127.0.0.1:1"
        try:
            default_be = VictoriaLogsBackend("http://127.0.0.1:9428")
            self.assertFalse(default_be.allow_env_proxy)
            self.assertEqual(
                [h for h in default_be._opener.handlers if isinstance(h, urllib.request.ProxyHandler)],
                [],
            )
            env_proxy_be = VictoriaLogsBackend("http://127.0.0.1:9428", allow_env_proxy=True)
            self.assertTrue(env_proxy_be.allow_env_proxy)
            env_proxy_handlers = [h for h in env_proxy_be._opener.handlers if isinstance(h, urllib.request.ProxyHandler)]
            self.assertTrue(env_proxy_handlers)
        finally:
            if old_http_proxy is None:
                os.environ.pop("HTTP_PROXY", None)
            else:
                os.environ["HTTP_PROXY"] = old_http_proxy

        # 6. R27 列表/编码数组/混合 URL ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive('{"token": ["' + ("a" * 4000))
        mask_sensitive("headers={Authorization=[" + ("a" * 4000))
        mask_sensitive("headers={Authorization=[" + ('"a" ' * 500))
        mask_sensitive("token=%5B" + ("a" * 4000))
        mask_sensitive("token=%255B" + ("%20" * 2000))
        self.assertLess((time.monotonic() - t0) * 1000.0, 400.0)

    def test_round28_redaction_and_backend_hardening(self) -> None:
        """回归测试：第28轮编码前缀边界、单层转义与混合引号数组、Cookie首项双引号顺序、混合URL/JWE/alg:none、thread脱敏、timeout校验与Header空白拒绝。"""
        from backends.victorialogs import _normalize_entry
        from server import build_backend

        # 1. JWT / 裸 Bearer / 裸 session: 兼容前置 URL 编码分隔符
        self.assertEqual(
            mask_sensitive("raw%20eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "raw%20***",
        )
        self.assertEqual(
            mask_sensitive("param%3DeyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "param%3D***",
        )
        self.assertEqual(
            mask_sensitive("hdr%20Bearer%20abcdef1234567890"),
            "hdr%20Bearer%20***",
        )
        self.assertEqual(
            mask_sensitive("key%20session:abcdef1234567890"),
            "key%20session:***",
        )

        # 2. 5 段 JWE 与 alg:none 无签名 JWT 脱敏
        self.assertEqual(
            mask_sensitive("eyJhbGciOiJub25lIn0.eyJzdWIiOiIxMjM0NTY3ODkwIn0."),
            "***",
        )
        self.assertEqual(
            mask_sensitive("eyJhbGciOiJkaXIiLCJlbmMiOiJBMjU2R0NNIn0..iv123456.cipher123456.tag123456"),
            "***",
        )
        # 不误伤普通包名/版本
        self.assertEqual(mask_sensitive("cn.game.util.log.LogContext"), "cn.game.util.log.LogContext")

        # 3. 单层转义数组、混合引号数组、混合编码括号与 >33 元素数组
        self.assertEqual(
            mask_sensitive(r'{\"token\":[\"secret1\",\"secret2\"]},\"ok\":1'),
            r'{\"token\":[\"***\"]},\"ok\":1',
        )
        self.assertEqual(
            mask_sensitive(r"{\'password\': [\'s1\', \'s2\']}"),
            r"{\'password\': [\'***\']}",
        )
        self.assertEqual(
            mask_sensitive("token=[\"secret1\", 'secret2']"),
            "token=[***]",
        )
        self.assertEqual(
            mask_sensitive('token=%5B"secret1","secret2"]'),
            'token=%5B"***"]',
        )
        self.assertEqual(
            mask_sensitive('token=["secret1","secret2"%5D'),
            'token=["***"%5D',
        )
        self.assertEqual(
            mask_sensitive("token=[" + ",".join(f'"s{i}"' for i in range(40)) + "]"),
            'token=["***"]',
        )

        # 4. Cookie 首项双引号后接 ; 完整脱敏，且 JSON 单字段 {"Cookie": "..."} 保持结构合法
        self.assertEqual(
            mask_sensitive('Cookie: "a=1"; sid=REAL_SECRET_999'),
            "Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive('{"Cookie": "a=1; sid=REAL_SECRET_999", "ok": 1}'),
            '{"Cookie": "***", "ok": 1}',
        )

        # 5. 单层编码 URL 密码含字面 @、双层编码 URL 混合 : 与 %3A
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fadmin%3Ap@ssw0rd@10.0.0.5:6379/0"),
            "https%3A%2F%2Fadmin%3A***@10.0.0.5:6379/0",
        )
        self.assertEqual(
            mask_sensitive("https%253A%252F%252Fadmin:superpass%2540db.internal"),
            "https%253A%252F%252Fadmin:***%2540db.internal",
        )

        # 6. _normalize_entry 对 thread 字段同样执行脱敏
        norm = _normalize_entry({"thread": "worker-token=THREAD_SECRET_1", "msg": "ok"})
        self.assertEqual(norm["thread"], "worker-token=***")

        # 7. VictoriaLogsBackend 直接构造校验 timeout_sec 范围与 Header 冒号前空白
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", timeout_sec=0)
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", timeout_sec=301)
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", timeout_sec=True)  # type: ignore[arg-type]
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Authorization : Bearer secret123")

        # 8. 同时配置 LOG_AUTH_HEADER 与 LOG_AUTH_USER/PASS 时向 stderr 告警
        stderr_buf = io.StringIO()
        with mock.patch.dict(
            os.environ,
            {
                "LOG_BACKEND": "victorialogs",
                "LOG_BACKEND_URL": "http://127.0.0.1:9428",
                "LOG_AUTH_HEADER": "Authorization: Bearer tok123",
                "LOG_AUTH_USER": "admin",
                "LOG_AUTH_PASS": "pass123",
            },
            clear=False,
        ), mock.patch.object(sys, "stderr", stderr_buf):
            build_backend()
        self.assertIn("WARNING", stderr_buf.getvalue())
        self.assertIn("LOG_AUTH_HEADER", stderr_buf.getvalue())

        # 9. R28 新增正则 ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive(r'{\"token\":[\"' + ("a" * 4000))
        mask_sensitive(r"{\'password\':[\'" + ("a" * 4000))
        mask_sensitive('Cookie: "' + ("a" * 4000))
        mask_sensitive("https%3A%2F%2Fadmin%3A" + ("a" * 4000))
        mask_sensitive("eyJ" + ("a" * 4000) + ".eyJ" + ("b" * 4000))
        self.assertLess((time.monotonic() - t0) * 1000.0, 400.0)

    def test_round29_redaction_and_url_hardening(self) -> None:
        """回归测试：第29轮 StructuredAuth 前移+OAuth、双编码URL混合结尾、混合转义与大数组、%2F边界、e30 JWT、\f/\x0b 空白、access_key、长 Bearer 与 URL 路径段。"""
        # 1. 带引号 Authorization: Digest 与 OAuth 完整脱敏
        self.assertEqual(
            mask_sensitive(r'\"Authorization\": \"Digest username=\"Mufasa\", response=\"Sup3rS3cret1\"\"'),
            r'\"Authorization\": \"Digest ***\"',
        )
        self.assertEqual(
            mask_sensitive('"Authorization": "Digest username="Mufasa", response="Sup3rS3cret1""'),
            '"Authorization": "Digest ***"',
        )
        self.assertEqual(
            mask_sensitive('Authorization: OAuth oauth_consumer_key="abc", oauth_signature="Sup3rS3cret1"'),
            "Authorization: OAuth ***",
        )

        # 2. 双重编码 URL userinfo 兼容明文 @ 与单编码 %40
        self.assertEqual(
            mask_sensitive("https%253a%252f%252fadmin%253aSup3rS3cret!%40example.com"),
            "https%253a%252f%252fadmin%253a***%40example.com",
        )
        self.assertEqual(
            mask_sensitive("https%253a%252f%252fadmin%253aSup3rS3cret!@example.com"),
            "https%253a%252f%252fadmin%253a***@example.com",
        )

        # 3. 混合转义数组与 150 项数组完整脱敏
        self.assertEqual(
            mask_sensitive(r'token=[\"Sup3rS3cret1\", Sup3rS3cret2]'),
            "token=[***]",
        )
        self.assertEqual(
            mask_sensitive("token=[" + ",".join(f'"sec{i}"' for i in range(150)) + "]"),
            'token=["***"]',
        )

        # 4. %2F/%252F 边界、e30 空 payload JWT、\f/\x0b 空白、access_key/access_key_id 与长编码 Bearer
        self.assertEqual(
            mask_sensitive("x%2FeyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "x%2F***",
        )
        self.assertEqual(
            mask_sensitive("path%2FBearer%20Sup3rS3cretToken123456"),
            "path%2FBearer%20***",
        )
        self.assertEqual(
            mask_sensitive("key%2Fsession:abcdef123456"),
            "key%2Fsession:***",
        )
        self.assertEqual(
            mask_sensitive("eyJhbGciOiJIUzI1NiJ9.e30.Et9HFtf9R3GEMA0IICOfFMVXY7kkTX1wr4qCyhIf58U"),
            "***",
        )
        self.assertEqual(mask_sensitive("token:\x0cSup3rS3cret1"), "token:\x0c***")
        self.assertEqual(mask_sensitive("token:\x0bSup3rS3cret1"), "token:\x0b***")
        self.assertEqual(mask_sensitive("access_key=AKIAIOSFODNN7EXAMPLE"), "access_key=***")
        self.assertEqual(mask_sensitive("access_key_id=AKIAIOSFODNN7EXAMPLE"), "access_key_id=***")
        self.assertEqual(mask_sensitive("Bearer " + ("a%2Fb" * 50) + "Sup3rS3cret"), "Bearer ***")

        # 5. URL 路径段校验保持 R17 防御口径（拒绝含 ".." 的编码段与穿越段）
        with self.assertRaises(ValueError):
            vl_mod._validate_and_split_url("http://127.0.0.1:9428/api/v1..2%20x")
        with self.assertRaises(ValueError):
            vl_mod._validate_and_split_url("http://127.0.0.1:9428/api/%2e%2e/secret")

    def test_round30_redaction_prefilter_and_time_overflow(self) -> None:
        """回归测试：第30轮空格下标、2/3层转义Auth与数组、515项数组、超长/短编码Bearer、边界符、混合键引号、OAuth分号、%3a%252f、复数键名、预过滤与时间溢出。"""
        from server import _resolve_time_window

        # 1. 空格下标
        self.assertEqual(mask_sensitive("token[foo bar]=mysecret123"), "token[***]=***")

        # 2. 2/3 层转义结构化 Authorization 与 JSON 数组
        self.assertEqual(
            mask_sensitive(r'authorization=\\"OAuth oauth_token=\\"dblTok\\"\\"'),
            r'authorization=\\"OAuth ***\\"',
        )
        self.assertEqual(
            mask_sensitive(r'authorization=\\\"OAuth oauth_token=\\\"triTok\\\"\\\"'),
            r'authorization=\\\"OAuth ***\\\"',
        )
        self.assertEqual(mask_sensitive(r'token=[\\"tok1\\",\\"tok2\\"]'), r'token=[\\"***\\"]')
        self.assertEqual(mask_sensitive(r'token=[\\\"tok1\\\",\\\"tok2\\\"]'), r'token=[\\\"***\\\"]')
        self.assertEqual(mask_sensitive('token=[\\\\"\n tok1\\\\", \\\\"tok2\\\\"]'), 'token=[\\\\"\n ***\\\\"]')

        # 3. 515 项数组与超长/短编码 Bearer
        self.assertEqual(mask_sensitive("token=[" + ",".join(f'"t{i}"' for i in range(515)) + "]"), 'token=["***"]')
        self.assertEqual(mask_sensitive("Bearer " + ("a%2B" * 600)), "Bearer ***")
        self.assertEqual(mask_sensitive("Bearer%20ab%2Bcd%2Bef%2Bgh"), "Bearer%20***")
        self.assertEqual(mask_sensitive("Bearer short"), "Bearer short")

        # 4. %2B/%3F 边界、混合键引号、plain list 转义/嵌套括号、OAuth 分号、%3a%252f、复数键名
        self.assertEqual(mask_sensitive("a%2BBearer%20abcdefghijklmno123"), "a%2BBearer%20***")
        self.assertEqual(
            mask_sensitive("t%3FeyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "t%3F***",
        )
        self.assertEqual(mask_sensitive('%22token%22="mysecret123"'), '%22token%22="***"')
        self.assertEqual(mask_sensitive(r"token=[tok1\]more, tok2]"), "token=[***]")
        self.assertEqual(mask_sensitive("token=[sec[1], sec2]"), "token=[***]")
        self.assertEqual(
            mask_sensitive('Authorization: OAuth oauth_token="tokSemi"; oauth_signature="sigSemi"'),
            "Authorization: OAuth ***",
        )
        self.assertEqual(mask_sensitive("http%3a%252f%252fuser%3apass@host"), "http%3a%252f%252fuser%3a***@host")
        self.assertEqual(mask_sensitive('tokens=["tok1","tok2"]'), 'tokens=["***"]')
        self.assertEqual(mask_sensitive('cookies="sid=abc123"'), 'cookies="***"')

        # 5. Python 快速预过滤对 10KB 纯净日志保持亚毫秒级跳过
        clean_10k = "INFO request completed userId=12345 latencyMs=42 path=/api/v1/items " * 150
        t0 = time.monotonic()
        self.assertEqual(mask_sensitive(clean_10k), clean_10k)
        self.assertLess((time.monotonic() - t0) * 1000.0, 20.0)

        # 6. 极端时间偏移 astimezone OverflowError 转为 ValueError
        with self.assertRaises(ValueError):
            _resolve_time_window({"start_time": "0001-01-01T00:00:00+08:00", "end_time": "0001-01-02T00:00:00Z"})

    def test_round31_cookie_trailing_comma_auth_mixed_url_and_keys(self) -> None:
        """回归测试：第31轮单引号Cookie、分号前空白、数组尾逗号、通用Auth scheme兜底、混合编码URL与预过滤、嵌套引号括号、e30/%5C边界、时区偏移与新键名。"""
        # 1. 单引号 Cookie 与分号前空格/制表符
        self.assertEqual(mask_sensitive("Cookie: sid='SECRET1'; tok=SECRET2"), "Cookie: ***")
        self.assertEqual(mask_sensitive("Set-Cookie: sid='SECRET1'; Path=/; tok='SECRET2'"), "Set-Cookie: ***")
        self.assertEqual(mask_sensitive("Cookie: a=1; b=2\t; c=SECRET1"), "Cookie: ***")
        self.assertEqual(mask_sensitive("Cookie: a=1 ; b=2  ; c=SECRET1"), "Cookie: ***")

        # 2. 引号数组尾逗号
        self.assertEqual(mask_sensitive('tokens=["tok_secret_1", "tok_secret_2",]'), 'tokens=["***",]')
        self.assertEqual(mask_sensitive(r'tokens=[\"tok_secret_1\", \"tok_secret_2\",]'), r'tokens=[\"***\",]')
        self.assertEqual(mask_sensitive(r"tokens=[\'tok_secret_1\', \'tok_secret_2\',]"), r"tokens=[\'***\',]")

        # 3. 通用非内置 Auth scheme 兜底（保留 Bearer/Basic 语义，不误吞错误文本与 kv 字段）
        self.assertEqual(mask_sensitive("Authorization: CustomScheme MY_SECRET_TOKEN"), "Authorization: ***")
        self.assertEqual(mask_sensitive("Authorization: MAC abc123def456"), "Authorization: MAC ***")
        self.assertEqual(mask_sensitive("Authorization: HOBA a1b2c3d4e5f6=="), "Authorization: HOBA ***")
        self.assertEqual(mask_sensitive("Authorization: CustomScheme dXNlcjpwYXNz=="), "Authorization: ***")
        self.assertEqual(mask_sensitive("Authorization: CustomScheme dXNlcjpwYXNz= ok=1"), "Authorization: *** ok=1")
        self.assertEqual(mask_sensitive("Authorization: Bearer mySecretToken123"), "Authorization: Bearer ***")
        self.assertEqual(mask_sensitive("Authorization: Basic dXNlcjpwYXNz"), "Authorization: Basic ***")
        self.assertEqual(mask_sensitive("Authorization: failed"), "Authorization: ***")
        self.assertEqual(mask_sensitive("Authorization: invalid token"), "Authorization: *** token")
        self.assertEqual(mask_sensitive("Authorization: failed trace_id=abc123"), "Authorization: *** trace_id=abc123")
        self.assertEqual(mask_sensitive("Authorization: failed 401"), "Authorization: *** 401")

        # 4. 混合编码 URL userinfo 与 R21 负面保护
        self.assertEqual(mask_sensitive("http:%252f%252fuser:MySecretPass@example.com"), "http:%252f%252fuser:***@example.com")
        self.assertEqual(mask_sensitive("http%253a%2f%2fuser:MySecretPass@example.com"), "http%253a%2f%2fuser:***@example.com")
        self.assertEqual(mask_sensitive("http%3a%2f%2fuser%253aSECRET%2540host"), "http%3a%2f%2fuser%253a***%2540host")
        self.assertEqual(mask_sensitive("http%253a//user:SECRET@host"), "http%253a//user:***@host")
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fexample.com%3A8080%2Fapi%3Femail%3Dbob%40x.com"),
            "https%3A%2F%2Fexample.com%3A8080%2Fapi%3Femail%3Dbob%40x.com",
        )
        self.assertTrue(vl_mod._may_contain_sensitive_data("http%253a%2f%2fuser:MySecretPass@example.com"))
        self.assertTrue(vl_mod._may_contain_sensitive_data("http:%252f%252fuser:MySecretPass@example.com"))

        # 5. 嵌套引号括号、e30* JWT、%5C 边界、GMT+08:00/UTC-0500 时区、新键名与长下标
        self.assertEqual(mask_sensitive('tokens=[a[k="]"], secret_val_2]'), "tokens=[***]")
        self.assertEqual(
            mask_sensitive("hdr%5CeyJhbGciOiJIUzI1NiJ9.e30.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "hdr%5C***",
        )
        self.assertEqual(
            mask_sensitive("eyJhbGciOiJIUzI1NiJ9.e30abc12.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"),
            "***",
        )
        self.assertEqual(mask_sensitive("x%5CBearer%20abcdef1234567890"), "x%5CBearer%20***")
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Expires=Wed, 21 Oct 2026 07:28:00 GMT+08:00; tok=SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive("Set-Cookie: sid=abc; Expires=Wed, 21 Oct 2026 07:28:00 UTC-0500; tok=SECRET"),
            "Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive('{"aes_key": "1234567890abcdef", "rsaKey": "privval", "master_key": "mk", "encryption-key": "ek"}'),
            '{"aes_key": "***", "rsaKey": "***", "master_key": "***", "encryption-key": "***"}',
        )
        self.assertEqual(
            mask_sensitive("token[very_long_index_name_over_thirty_two_characters_1234567890]=SECRET"),
            "token[***]=***",
        )

    def test_round32_nested_lists_mac_hawk_and_mcp_guards(self) -> None:
        """回归测试：第32轮嵌套数组脱敏、MAC/Hawk 结构化 Authorization、二级字段脱敏、GET 长度上限、Proxy-Authorization 无空格与负整数 ID 校验。"""
        # 1. 嵌套数组（含空格、转义、多行、尾逗号、混合标量、内含引号方括号、非敏感键保护）
        self.assertEqual(mask_sensitive('{"tokens":[["secret1"],["secret2"]]}'), '{"tokens":[***]}')
        self.assertEqual(mask_sensitive('{"tokens": [ [ "secret1" ], [ "secret2" ] ]}'), '{"tokens": [***]}')
        self.assertEqual(mask_sensitive(r'{\"tokens\":[[\"secret1\"],[\"secret2\"]]}'), r'{\"tokens\":[***]}')
        self.assertEqual(mask_sensitive('{"tokens":[["a", "b"], ["c", "d"]], "ok": 1}'), '{"tokens":[***], "ok": 1}')
        self.assertEqual(mask_sensitive('{"tokens":[["a]b"], ["c"]]}'), '{"tokens":[***]}')
        self.assertEqual(mask_sensitive(r'{\"tokens\":[[\"a]b\"], [\"c\"]]}'), r'{\"tokens\":[***]}')
        self.assertEqual(mask_sensitive('{"tokens":[["secret1"], "scalarSecret2"]}'), '{"tokens":[***]}')
        self.assertEqual(mask_sensitive('{"tokens":[\n  ["secret1"],\n  ["secret2"]\n], "ok": 1}'), '{"tokens":[***], "ok": 1}')
        self.assertEqual(mask_sensitive('{"tokens":[["s1"],["s2"],], "ok": 1}'), '{"tokens":[***], "ok": 1}')
        self.assertEqual(mask_sensitive('{"tokens":[[1,2],[3,4]]}'), '{"tokens":[***]}')
        self.assertEqual(mask_sensitive('{"other":[["public1"],["public2"]]}'), '{"other":[["public1"],["public2"]]}')
        self.assertEqual(mask_sensitive('{"tokens":["plain", ["nested_secret"]]}'), '{"tokens":[***]}')

        # 2. 结构化 Authorization: MAC / Hawk（保留单段 MAC <token> 兜底语义）
        self.assertEqual(
            mask_sensitive('Authorization: MAC id="h480djs93hd8", ts="1336363200", nonce="dj83hs9s", mac="bYT5mE"'),
            "Authorization: MAC ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: Hawk id="dh37fgj492je", ts="1353832234", nonce="j4h3g2", mac="aSe1g"'),
            "Authorization: Hawk ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: MAC id="h480", nonce="dj83", mac="bYT5"; ok=1'),
            "Authorization: MAC ***; ok=1",
        )

        # 3. _normalize_entry 脱敏 trace_id / err_class
        from backends.victorialogs import _normalize_entry
        norm = _normalize_entry({
            "trace_id": "tr-token=TRACE_SECRET_1",
            "err_class": "com.example.AuthError token=CLASS_SECRET_2",
            "msg": "boom",
        })
        self.assertEqual(norm["trace_id"], "tr-token=***")
        self.assertEqual(norm["err_class"], "com.example.AuthError token=***")

        # 4. GET 查询参数最大长度保护
        with self.assertRaises(ValueError):
            self.backend.search_by_code_anchor(
                logger_or_class=None,
                keyword="a" * 1025,
                start_time="2026-01-01T00:00:00Z",
                end_time="2026-01-01T01:00:00Z",
            )
        with self.assertRaises(ValueError):
            self.backend.get_trace_detail(trace_id="t" * 1025)

        # 5. Proxy-Authorization:Bearer 无空格变体被拦截
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Proxy-Authorization:Bearer secret123")
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="proxy-authorization:Basic dXNlcjpwYXNz")

        # 6. _parse_optional_str(..., allow_int=True) 拒绝负数 ID
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": -1})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "server_id": -5})

        # 7. R32 嵌套数组 ReDoS 线性缩放保护
        t0 = time.monotonic()
        mask_sensitive('{"tokens":[' + ('["a"],' * 1200))
        mask_sensitive('{"tokens":[[' + ('a' * 8000))
        mask_sensitive('{"tokens":[[' + ('\\"' * 4000))
        self.assertLess((time.monotonic() - t0) * 1000.0, 400.0)

        # 8. aggregate_errors 脱敏 sample_trace_id / err_class
        with mock.patch.object(
            self.backend,
            "_query_ndjson",
            return_value=[{
                "service": "gameserver",
                "level": "ERROR",
                "logger": "cn.game.Pay",
                "err_class": "Err token=ERR_SECRET",
                "sample_trace_id": "tr-secret=TR_SECRET",
                "sample_msg": "failed",
                "cnt": "1",
            }],
        ):
            agg = self.backend.aggregate_errors(
                start_time="2026-01-01T00:00:00Z",
                end_time="2026-01-01T01:00:00Z",
            )
        self.assertEqual(agg["groups"][0]["err_class"], "Err token=***")
        self.assertEqual(agg["groups"][0]["sample_trace_id"], "tr-secret=***")

    def test_round33_escaped_brackets_3d_unclosed_auth_mcp_guards(self) -> None:
        """回归测试：第33轮转义外括号数组、三层嵌套数组、截断未闭合数组、Auth逗号前空白/空SignedHeaders/分号参数、MAC/Hawk鉴权头、URL长度上限、无空格受保护头、session%3A与负数字符串ID。"""
        # 1. 转义外括号 + 未转义内引号数组（不泄漏且不破坏 \[）
        self.assertEqual(mask_sensitive(r'tokens=\["SECRET_EB1","SECRET_EB2"\]'), r'tokens=\["***"\]')

        # 2. 三层嵌套数组与混合深层数组
        self.assertEqual(mask_sensitive('tokens=[[["SECRET_DEEP_12345"]]]'), "tokens=[***]")
        self.assertEqual(mask_sensitive('tokens=[["a", ["SECRET_L3_999"]]]'), "tokens=[***]")
        self.assertEqual(mask_sensitive('tokens=[1, [["SECRET_3L"]]]'), "tokens=[***]")

        # 3. 截断未闭合单行数组（不误吞后续已闭合字段）
        self.assertEqual(mask_sensitive('tokens=["SECRET_1","SECRET_2"'), "tokens=[***")
        self.assertEqual(mask_sensitive('tokens=[["SECRET_OK"],["SECRET_UNCLOSED'), "tokens=[***")
        self.assertEqual(mask_sensitive('{"tokens": ["***"], "other": [1, 2'), '{"tokens": ["***"], "other": [1, 2')

        # 4. 结构化 Auth：逗号前空白、空 SignedHeaders=、OAuth 分号续接常规参数（保留 R17 ; ok=1）
        self.assertEqual(
            mask_sensitive("Authorization: AWS4-HMAC-SHA256 Credential=AKIA123 , Signature=SPACE_BEFORE_COMMA_SEC"),
            "Authorization: AWS4-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: MAC id=123 , mac=SECRET_MAC"),
            "Authorization: MAC ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: AWS4-HMAC-SHA256 Credential=AKIA1, SignedHeaders=, Signature=SECRET_EMPTY_SH"),
            "Authorization: AWS4-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: OAuth oauth_token="t1"; realm="x"; mac="SECRET_MAC"'),
            "Authorization: OAuth ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid="1900",signature="SecretSig12345=="; ok=1'),
            "Authorization: WECHATPAY2-SHA256-RSA2048 ***; ok=1",
        )

        # 5. 编码冒号 session%3A / session%253A
        self.assertEqual(mask_sensitive("session%3Aabcd1234efgh"), "session%3A***")
        self.assertEqual(mask_sensitive("session%253Aabcd1234efgh"), "session%253A***")
        self.assertEqual(mask_sensitive("passport-session%3Aabcd1234efgh"), "passport-session%3A***")

        # 6. _AUTH_HEADER_SCHEMES 同步 MAC / Hawk，及空凭据拦截
        b_hawk = VictoriaLogsBackend("http://127.0.0.1:9428", auth_header='Hawk id="abc" mac="def"')
        self.assertEqual(b_hawk._headers()["Authorization"], 'Hawk id="abc" mac="def"')
        b_mac = VictoriaLogsBackend("http://127.0.0.1:9428", auth_header='Authorization:MAC id="abc"')
        self.assertEqual(b_mac._headers()["Authorization"], 'MAC id="abc"')
        for empty_hdr in ("Authorization: MAC", "MAC", "Authorization: Hawk", "Hawk"):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend("http://127.0.0.1:9428", auth_header=empty_hdr)

        # 7. 无空格受保护 HTTP 头泛化拦截
        for bad_hdr in ("Host:evil.com", "Content-Length:10", "Transfer-Encoding:chunked", "Proxy-Authorization:Bearer x"):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend("http://127.0.0.1:9428", auth_header=bad_hdr)

        # 8. levels 数量/长度上限、中文 3x 膨胀 GET URL 字节上限与负数字符串 ID
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": "1", "levels": ["ERR" + "X" * 40]})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": "1", "levels": ["ERROR"] * 17})
        with self.assertRaises(ValueError):
            self.backend.get_player_timeline(player_id="1", levels=["ERR" + "X" * 40])
        with self.assertRaises(ValueError):
            self.backend.search_by_code_anchor(
                logger_or_class=None,
                keyword="中" * 1024,
                start_time="2026-01-01T00:00:00Z",
                end_time="2026-01-01T01:00:00Z",
                search_stack=True,
            )
        with self.assertRaises(ValueError):
            call_tool(self.backend, "get_player_timeline", {"player_id": "-1"})
        with self.assertRaises(ValueError):
            call_tool(self.backend, "search_by_code_anchor", {"keyword": "login", "server_id": "-5"})

        # 9. R33 3D/未闭合数组 ReDoS 线性耗时保护
        t0 = time.monotonic()
        mask_sensitive('tokens=[' + ('[["a"]],' * 1000))
        mask_sensitive('tokens=[[[' + ('a' * 8000))
        mask_sensitive('tokens=[["a"],' * 500)
        self.assertLess((time.monotonic() - t0) * 1000.0, 1500.0)

    def test_round34_multiline_unclosed_auth_plural_and_guards(self) -> None:
        """回归测试：第34轮多行/嵌套未闭合列表、自定义方案URL编码尾值、Auth分号敏感词根、复数键名、PEM换行一致与MCP/URL/TZ/LogsQL边界。"""
        # 1. 多行未闭合列表（保留换行符且不破坏闭合多行转义数组）
        self.assertEqual(
            mask_sensitive('tokens=["sec1", "sec2"\nnext_line=ok'),
            "tokens=[***\nnext_line=ok",
        )
        self.assertEqual(
            mask_sensitive('tokens=["sec1", "sec2"\r\nnext_line=ok'),
            "tokens=[***\r\nnext_line=ok",
        )
        self.assertEqual(
            mask_sensitive('tokens=[["sec1"], [["sec2"'),
            "tokens=[***",
        )
        self.assertEqual(
            mask_sensitive("tokens=[sec1, [sec2], [sec3"),
            "tokens=[***",
        )
        self.assertEqual(
            mask_sensitive('token=[\\"\n tok1\\", \\"tok2\\"]'),
            'token=[\\"\n ***\\"]',
        )

        # 2. 自定义 Authorization 方案 URL 编码尾值（不吞 %20）
        self.assertEqual(
            mask_sensitive("Authorization: CustomScheme sec%2Bret%3D1234"),
            "Authorization: ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization%3A%20CustomScheme%20sec%2Bret%3D1234%20ok=1"),
            "Authorization%3A%20***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: CustomScheme sec%2Bret%3D1234 ok=1"),
            "Authorization: *** ok=1",
        )

        # 3. Auth 分号敏感词根（保留 ; ok=1 / ; user=alice / ; req_id=42）
        self.assertEqual(
            mask_sensitive('Authorization: OAuth oauth_token="sec123"; custom_tok="leaked_secret"'),
            "Authorization: OAuth ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: OAuth oauth_token="sec123"; auth_sig="leaked2"; ok=1; user=alice; req_id=42'),
            "Authorization: OAuth ***; ok=1; user=alice; req_id=42",
        )

        # 4. 复数键名
        self.assertEqual(mask_sensitive('secrets=["s1","s2"]'), 'secrets=["***"]')
        self.assertEqual(mask_sensitive('passwords=["p1","p2"]'), 'passwords=["***"]')
        self.assertEqual(mask_sensitive('api_keys=["k1","k2"]'), 'api_keys=["***"]')
        self.assertEqual(mask_sensitive('session_ids=["id1","id2"]'), 'session_ids=["***"]')

        # 5. 未闭合 PEM 末尾含换行保持三端一致
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADAN\n"),
            "-----BEGIN PRIVATE KEY-----***\n",
        )

        # 6. _validate_and_split_url 拒绝空冒号，__init__ 拒绝冒号开头 auth_header
        for bad_url in ("http://127.0.0.1:", "http://[::1]:"):
            with self.assertRaises(ValueError):
                VictoriaLogsBackend(bad_url)
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header=": secret")

        # 7. quote_logsql 清理 \x85 / \u2028 / \u2029
        self.assertEqual(quote_logsql("a\u2028b\u2029c\x85d"), '"a b c d"')

        # 8. _parse_default_tz 收紧到 ±14:00
        from server import _parse_default_tz
        self.assertEqual(_parse_default_tz("+14:00").utcoffset(None).total_seconds(), 14 * 3600)
        for bad_tz in ("+14:01", "+15:00", "-23:59"):
            with self.assertRaises(ValueError):
                _parse_default_tz(bad_tz)

        # 9. search_by_code_anchor 3 字段 OR 预检（300 中文 / 300 反斜杠）
        with self.assertRaises(ValueError) as ctx:
            self.backend.search_by_code_anchor(
                logger_or_class=None,
                keyword="中" * 300,
                start_time="2026-01-01T00:00:00Z",
                end_time="2026-01-01T01:00:00Z",
                search_stack=True,
            )
        self.assertIn("search_stack=False", str(ctx.exception))

    def test_round35_pem_lazy_cookies_bearer_multiline_bi_levels_and_guards(self) -> None:
        """回归测试：第35轮短单行PEM惰性匹配、复数cookies与Bearer前缀、多行引号未闭合数组、2D数组转义引号、复数密钥名、include_bi+levels、孤立代理项与畸形Authorization头。"""
        # 1. 短单行 PEM 私钥（必须掩码私钥体且保留私钥后文本！）
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY-----MIIEvgIBADANBgkqhkiG9w0BAQ-----END PRIVATE KEY----- after=ok"),
            "-----BEGIN PRIVATE KEY-----***-----END PRIVATE KEY----- after=ok",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----\nnext=1"),
            "-----BEGIN RSA PRIVATE KEY-----***-----END RSA PRIVATE KEY-----\nnext=1",
        )

        # 2. 复数 cookies / set-cookies 与 Cookie auth=Bearer SECRET
        self.assertEqual(mask_sensitive("cookies=a=SECRET1; b=SECRET2"), "cookies=***")
        self.assertEqual(mask_sensitive("set-cookies: sid=SECRET1; tok=SECRET2"), "set-cookies: ***")
        self.assertEqual(mask_sensitive("Cookie: auth=Bearer SECRET1; sid=SECRET2"), "Cookie: ***")

        # 3. 多行引号未闭合数组（不破坏闭合多行转义数组）
        self.assertEqual(mask_sensitive('tokens=["s1",\n"s2"'), "tokens=[***")
        self.assertEqual(mask_sensitive('tokens=["s1",\n"s2"\nnext=ok'), "tokens=[***\nnext=ok")
        self.assertEqual(
            mask_sensitive('token=[\\"\n tok1\\", \\"tok2\\"]'),
            'token=[\\"\n ***\\"]',
        )

        # 4. 2D 嵌套数组内含单层转义引号
        self.assertEqual(mask_sensitive(r'tokens=[["a\"b", "c"]]'), "tokens=[***]")

        # 5. 复数密钥名
        for k in ("credentials", "secret_keys", "private_keys", "access_keys", "master_keys", "encryption_keys", "session_keys", "jsapi_tickets"):
            self.assertEqual(mask_sensitive(f'{k}=["s1","s2"]'), f'{k}=["***"]', msg=k)

        # 6. include_bi=True + levels 不丢弃 BI 日志
        with mock.patch.object(self.backend, "_query_ndjson", return_value=[]) as mq:
            self.backend.get_player_timeline(
                player_id="100",
                start_time="2026-01-01T00:00:00Z",
                end_time="2026-01-01T01:00:00Z",
                include_bi=True,
                levels=["WARN", "ERROR"],
            )
            q = mq.call_args[0][0]
            self.assertIn('(log_type:="bi" OR (level:="WARN" OR level:="ERROR"))', q)

        # 7. 孤立 UTF-16 代理项抛 ValueError 而非 UnicodeEncodeError
        with self.assertRaises(ValueError):
            self.backend.search_by_code_anchor(
                logger_or_class=None,
                keyword="\ud800bad",
                start_time="2026-01-01T00:00:00Z",
                end_time="2026-01-01T01:00:00Z",
            )
        with self.assertRaises(ValueError):
            self.backend._http_get("/select/logsql/query", {"query": "\ud800"})

        # 8. 畸形无空格 Authorization:Foo bar 显式报错，AWS4-HMAC-SHA256-V2 正常识别
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Authorization:Foo bar")
        b_aws = VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="AWS4-HMAC-SHA256-V2 Credential=AKIA123")
        self.assertEqual(b_aws._headers()["Authorization"], "AWS4-HMAC-SHA256-V2 Credential=AKIA123")

    def test_round36_colon_bearer_multiline_escaped_sas_bot_and_java_parity(self) -> None:
        """回归测试：第36轮含冒号裸Bearer、换行/编码/无引号/字面量\\n未闭合与转义数组、SharedAccessSignature、Bot与三端Java+prefilter一致性门禁。"""
        # 1. 裸 Bearer 含冒号（key_id:secret）脱敏且不误伤常规冒号文案
        self.assertEqual(mask_sensitive("Bearer user:SECRET123456"), "Bearer ***")
        self.assertEqual(mask_sensitive("Bearer key_id:sec.ret_1234"), "Bearer ***")
        self.assertEqual(mask_sensitive("Bearer error: invalid"), "Bearer error: invalid")
        self.assertEqual(mask_sensitive("error: invalid"), "error: invalid")
        self.assertEqual(mask_sensitive("failed: timeout"), "failed: timeout")

        # 2. 未闭合多行 / 编码 / 无引号续行 / 转义字面量 \n 数组
        self.assertEqual(mask_sensitive('{\n  "tokens": [\n  "SECRET1",\n  "SECRET2"'), '{\n  "tokens": [***')
        self.assertEqual(mask_sensitive('{\n  "tokens": [\n  "SECRET1",\n  "SECRET2"\nnext=ok'), '{\n  "tokens": [***\nnext=ok')
        self.assertEqual(mask_sensitive('tokens=%5B\n  "SECRET1"'), 'tokens=%5B***')
        self.assertEqual(mask_sensitive('tokens=[a,\nSECRET2'), 'tokens=[***')
        self.assertEqual(mask_sensitive('tokens=["s1",\nnext=ok'), 'tokens=[***\nnext=ok')
        r_esc = mask_sensitive(r'{\"tokens\": [\n\"SECRET1\",\n\"SECRET2\"\n]}')
        self.assertNotIn("SECRET1", r_esc)
        self.assertNotIn("SECRET2", r_esc)
        r_sq = mask_sensitive(r"{\'tokens\': [\n\'SECRET1\',\n\'SECRET2\'\n]}")
        self.assertNotIn("SECRET1", r_sq)
        self.assertNotIn("SECRET2", r_sq)
        # 保留 R34 闭合多行转义数组语义
        self.assertEqual(mask_sensitive('token=[\\"\n tok1\\", \\"tok2\\"]'), 'token=[\\"\n ***\\"]')

        # 3. SharedAccessSignature & Bot 鉴权方案
        self.assertEqual(
            mask_sensitive("Authorization: SharedAccessSignature sr=foo&sig=SECRET_SAS&se=123"),
            "Authorization: SharedAccessSignature ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: SharedAccessSignature sr=foo%26sig=SECRET_SAS%26se=123"),
            "Authorization: SharedAccessSignature ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid="1900"; ok=1'),
            'Authorization: WECHATPAY2-SHA256-RSA2048 ***; ok=1',
        )
        self.assertEqual(
            mask_sensitive("Authorization: Bot MTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0"),
            "Authorization: Bot ***",
        )
        b_bot = VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="Bot MTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0")
        self.assertEqual(b_bot._headers()["Authorization"], "Bot MTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0")
        b_sas = VictoriaLogsBackend("http://127.0.0.1:9428", auth_header="SharedAccessSignature sr=foo&sig=abc&se=123")
        self.assertEqual(b_sas._headers()["Authorization"], "SharedAccessSignature sr=foo&sig=abc&se=123")

        # 4. 跨仓 Vector + Java LogContext.java 规则、替换模板与 VRL prefilter 同步门禁
        import pathlib
        import re
        from backends import victorialogs as vl
        ops_root = pathlib.Path(__file__).resolve().parents[1]
        vec_path = ops_root / "config" / "common" / "vector.yaml.tmpl"
        self.assertTrue(vec_path.is_file(), f"Missing vector.yaml.tmpl at {vec_path}")
        vec_text = vec_path.read_text(encoding="utf-8")
        for var in ("msg_str", "stack_str", "bi_msg"):
            self.assertIn(f"if may_sens_{var}", vec_text)
        for var in ("low_msg_str", "low_stack_str", "low_bi_msg"):
            m_pf = re.search(rf"may_sens_{var[4:]} = ([^\n]+)", vec_text)
            self.assertIsNotNone(m_pf, f"Missing prefilter line for {var}")
            for kw in (
                "eyJ", "-----begin", "bearer", "sess", r"\\u003",
                "pass", "pwd", "jwt", "tok", "sec", "key", "sig",
                "code", "tick", "rece", "cred", "auth", "cook",
            ):
                self.assertIn(kw, m_pf.group(1), f"Missing {kw} in {var} prefilter")

        parent_root = pathlib.Path(__file__).resolve().parents[2]
        java_candidates = [
            parent_root / "util" / "src" / "main" / "java" / "cn" / "game" / "util" / "log" / "LogContext.java",
            parent_root / "server" / "util" / "src" / "main" / "java" / "cn" / "game" / "util" / "log" / "LogContext.java",
        ]
        java_path = next((c for c in java_candidates if c.is_file()), None)
        if java_path is not None:
            java_text = java_path.read_text(encoding="utf-8")
            java_patterns = {}
            for m in re.finditer(
                r'private static final Pattern (SECRET_[A-Z0-9_]+)\s*=\s*Pattern\.compile\("((?:[^"\\]|\\.)*)"\);',
                java_text,
            ):
                name, lit = m.group(1), m.group(2)
                java_patterns[name] = re.sub(
                    r"\\(.)",
                    lambda x: {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"'}.get(x.group(1), "\\" + x.group(1)),
                    lit,
                )
            start_idx = java_text.find("SECRET_PEM_KEY_PATTERN.matcher")
            end_idx = java_text.find("catch (StackOverflowError", start_idx)
            block = java_text[start_idx:end_idx] if end_idx > start_idx else java_text[start_idx:]
            ordered = [
                n for n in re.findall(r"\b(SECRET_[A-Z0-9_]+_PATTERN)\b", block)
                if n in java_patterns
            ]
            self.assertEqual(len(ordered), len(vl._SECRET_RULES))
            java_repls = re.findall(
                r'(?:\.matcher\([^)]+\)\.replaceAll\(|applyUnclosed(?:Nested)?ListRule\([^,]+,\s*[^,]+,\s*)"([^"]+)"',
                block,
            )
            self.assertEqual(len(java_repls), len(vl._SECRET_RULES))

            def _strip_java_possessive(rule_name: str, p: str) -> str:
                res = (
                    p.replace(r"(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*+", r"(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*")
                    .replace(r"(?:%(?:25)?(?:20|09))*+", r"(?:%(?:25)?(?:20|09))*")
                    .replace(r"(?:[ \t\f\x0b]|%(?:25)?(?:20|09|2[bB])|\+)*+", r"(?:[ \t\f\x0b]|%(?:25)?(?:20|09|2[bB])|\+)*")
                )
                if rule_name in (
                    "SECRET_DEEP_ESCAPED_QUOTED_KV_PATTERN",
                    "SECRET_TRIPLE_ESCAPED_QUOTED_KV_PATTERN",
                    "SECRET_MULTI_ESCAPED_QUOTED_KV_PATTERN",
                    "SECRET_ESCAPED_QUOTED_KV_PATTERN",
                    "SECRET_DOUBLE_QUOTED_KV_PATTERN",
                    "SECRET_DEEP_ESCAPED_SINGLE_QUOTED_KV_PATTERN",
                    "SECRET_TRIPLE_ESCAPED_SINGLE_QUOTED_KV_PATTERN",
                    "SECRET_MULTI_ESCAPED_SINGLE_QUOTED_KV_PATTERN",
                    "SECRET_ESCAPED_SINGLE_QUOTED_KV_PATTERN",
                    "SECRET_SINGLE_QUOTED_KV_PATTERN",
                    "SECRET_BRACKET_PATTERN",
                ) and res.endswith(")++"):
                    return res[:-3] + ")+"
                if rule_name in ("SECRET_MULTI_COOKIE_PATTERN", "SECRET_JSON_OBJ_KV_PATTERN"):
                    return (
                        res.replace(r'(?:[^"\\\r\n]|\\[^\r\n])*+', r'(?:[^"\\\r\n]|\\[^\r\n])*')
                        .replace(r"(?:[^'\\\r\n]|\\[^\r\n])*+", r"(?:[^'\\\r\n]|\\[^\r\n])*")
                        .replace(r'(?:[^"\\\r\n]|\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])*+', r'(?:[^"\\\r\n]|\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])*')
                        .replace(r'\\"[^"\\\r\n]*+(?:(?:\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*+)*+\\"', r'\\"[^"\\\r\n]*(?:(?:\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*)*\\"')
                        .replace(r"){0,16}+", r"){0,16}")
                        .replace(r"){0,32}+", r"){0,32}")
                        .replace(r"){0,64}+", r"){0,64}")
                        .replace(r"){0,127}+", r"){0,127}")
                        .replace(r"){0,128}+", r"){0,128}")
                        .replace(r"){0,256}+", r"){0,256}")
                        .replace(r"){0,512}+", r"){0,512}")
                    )
                if rule_name in (
                    "SECRET_PEM_UNCLOSED_KEY_PATTERN",
                    "SECRET_ENCODED_URL_USERINFO_SINGLE_PATTERN",
                    "SECRET_ENCODED_URL_USERINFO_DOUBLE_PATTERN",
                    "SECRET_NESTED_LIST_VALUE_PATTERN",
                    "SECRET_DOUBLE_ENC_LIST_VALUE_PATTERN",
                    "SECRET_SINGLE_ENC_LIST_VALUE_PATTERN",
                    "SECRET_STRUCTURED_AUTH_PATTERN",
                ):
                    return (
                        res.replace(r"){0,16}+", r"){0,16}")
                        .replace(r"){0,32}+", r"){0,32}")
                        .replace(r"){0,64}+", r"){0,64}")
                        .replace(r"){1,64}+", r"){1,64}")
                        .replace(r"){0,128}+", r"){0,128}")
                        .replace(r"){1,128}+", r"){1,128}")
                        .replace(r"){0,256}+", r"){0,256}")
                    )
                if rule_name in (
                    "SECRET_QUOTED_LIST_VALUE_PATTERN",
                    "SECRET_UNICODE_QUOTED_LIST_VALUE_PATTERN",
                    "SECRET_TRIPLE_ESCAPED_QUOTED_LIST_VALUE_PATTERN",
                    "SECRET_ESCAPED_QUOTED_LIST_VALUE_PATTERN",
                    "SECRET_TRIPLE_ESCAPED_SINGLE_QUOTED_LIST_VALUE_PATTERN",
                    "SECRET_ESCAPED_SINGLE_QUOTED_LIST_VALUE_PATTERN",
                    "SECRET_PLAIN_LIST_VALUE_PATTERN",
                    "SECRET_UNICODE_QUOTED_KV_PATTERN",
                ):
                    return (
                        res.replace(r"(?:[ \t\r\n]|\\[nrt])*+", r"(?:[ \t\r\n]|\\[nrt])*")
                        .replace(r"(?:\\[nrt][ \t\r\n]*)*+", r"(?:\\[nrt][ \t\r\n]*)*")
                        .replace(r"){0,64}+", r"){0,64}")
                        .replace(r"){0,512}+", r"){0,512}")
                        .replace(r"){0,2048}+", r"){0,2048}")
                    )
                return res

            for idx, (entry, name, j_repl) in enumerate(zip(vl._SECRET_RULES, ordered, java_repls), 1):
                self.assertEqual(
                    entry[0].pattern,
                    _strip_java_possessive(name, java_patterns[name]),
                    msg=f"Java pattern mismatch at rule {idx} ({name})",
                )
                expected_j_repl = entry[1].replace("\\1", "$1").replace("\\2", "$2").replace("\\3", "$3")
                self.assertEqual(expected_j_repl, j_repl, msg=f"Java repl mismatch at rule {idx} ({name})")
        else:
            if os.environ.get("REQUIRE_JAVA_PARITY") == "1":
                self.fail("REQUIRE_JAVA_PARITY=1 but sibling server LogContext.java was not found")
            sys.stderr.write(
                f"[WARN] sibling server LogContext.java not found; skipped Java {len(vl._SECRET_RULES)}-rule parity check\n"
            )

    def test_round37_redos_rule12_auth_cookie_jwt_and_bom(self) -> None:
        """回归测试：第37轮 Rule#12 96字节ReDoS修复、裸Bearer:、字面量\\n停步、SAS分号/空格、JWT短签名、双Scheme与Cookie裸/转义引号项。"""
        import time
        t0 = time.monotonic()
        mask_sensitive("token=[" + ", ".join(["A, B"] * 15) + "]")
        mask_sensitive("tokens=[" + "A , " * 20 + "]")
        self.assertLess((time.monotonic() - t0) * 1000.0, 200.0)

        self.assertEqual(mask_sensitive("Bearer: abcdef1234567890"), "Bearer: ***")
        self.assertEqual(mask_sensitive("Bearer user:SECRET123456"), "Bearer ***")
        self.assertEqual(
            mask_sensitive(r'{"msg":"Authorization: Bearer abc123456789\nHost: example.com"}'),
            r'{"msg":"Authorization: Bearer ***\nHost: example.com"}',
        )
        self.assertEqual(
            mask_sensitive("Authorization: SharedAccessSignature sr=foo;sig=SECRET;se=12345;skn=RootKey"),
            "Authorization: SharedAccessSignature ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: SharedAccessSignature sr=foo sig=SECRET"),
            "Authorization: SharedAccessSignature ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: AWS4-HMAC-SHA256 Credential=AKIA123 Signature=SECRET"),
            "Authorization: AWS4-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid="1900"; ok=1'),
            'Authorization: WECHATPAY2-SHA256-RSA2048 ***; ok=1',
        )
        self.assertEqual(mask_sensitive("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123456"), "***")
        self.assertNotIn("SECRETTOK1", mask_sensitive("Authorization: Bearer Bearer SECRETTOK1"))
        self.assertEqual(mask_sensitive('Cookie: sid=abc; "SECRETVAL123"'), "Cookie: ***")
        self.assertEqual(mask_sensitive(r'Cookie: sid=abc; tok=\"SECRETVAL123\"'), "Cookie: ***")


    def test_round38_cookie_obj_aws4_enc_quotes_api_key_jwt_unicode_and_fatal(self) -> None:
        """回归测试：第38轮 Cookie对象、AWS4后缀、%5C%22/%5D、Api-Key/JWT、\u003d/\u003a、短Bearer、token-only URL、FATAL聚合、截断gzip与超长limit。"""
        self.assertEqual(mask_sensitive('cookies: {"a": "SECRET_A", "b": "SECRET_B"}'), "cookies: ***")
        self.assertEqual(mask_sensitive(r'Set-Cookie: {\"sid=SECRET_1; auth=SECRET_2\"}'), "Set-Cookie: ***")
        self.assertEqual(
            mask_sensitive("Authorization: AWS4-HMAC-SHA256-PAYLOAD Credential=AKIA123, SignedHeaders=host, Signature=DEADBEEF123456"),
            "Authorization: AWS4-HMAC-SHA256-PAYLOAD ***",
        )
        self.assertEqual(mask_sensitive("%7B%22secret%22%3A%22ab%5C%22cdSECRET123%22%7D"), "%7B%22secret%22%3A%22***%22%7D")
        self.assertEqual(mask_sensitive("passwords=%5B%22a%5D%22%2C%22SECRET123%22%5D"), "passwords=%5B***%5D")
        self.assertEqual(mask_sensitive("Authorization: Api-Key supersecretkey"), "Authorization: Api-Key ***")
        self.assertEqual(mask_sensitive("Authorization: JWT mysecrettokenvalue"), "Authorization: JWT ***")
        self.assertEqual(mask_sensitive(r"password\u003dSECRET123"), r"password\u003d***")
        self.assertEqual(mask_sensitive(r'{"password"\u003a"SECRET123"}'), r'{"password"\u003a"***"}')
        self.assertEqual(
            mask_sensitive("https://api.example.com/v1?auth=Bearer%20SECRET123&ok=1"),
            "https://api.example.com/v1?auth=Bearer%20***&ok=1",
        )
        self.assertEqual(mask_sensitive("Bearer abc12345678"), "Bearer ***")
        self.assertEqual(mask_sensitive("Bearer expired"), "Bearer expired")
        self.assertEqual(mask_sensitive("https://ghp_1234567890abcdef@github.com/org/repo.git"), "https://ghp_***@github.com/org/repo.git")
        self.assertEqual(mask_sensitive("https://user@example.com/path"), "https://user@example.com/path")
        self.assertEqual(mask_sensitive("signing_key=SECRET123"), "signing_key=***")
        self.assertEqual(mask_sensitive("authorized_keys=SECRET123"), "authorized_keys=***")
        self.assertNotIn("abcd1234", mask_sensitive("Authorization: Bearer *** abcd1234"))

        from unittest import mock
        with mock.patch.object(self.backend, "_query_ndjson", return_value=[]) as mq:
            self.backend.aggregate_errors(start_time="2026-01-01T00:00:00Z", end_time="2026-01-01T01:00:00Z")
            self.assertIn('(level:="FATAL" OR level:="ERROR" OR level:="WARN")', mq.call_args[0][0])

        import server as mcp_server
        self.assertEqual(mcp_server._clamp_limit("9" * 5000, default=50, max_limit=200), 200)


    def test_round39_cookie_nested_encoded_lists_unicode_short_bearer_and_clamp(self) -> None:
        """回归测试：第39轮 Cookie嵌套/含}/多行/未闭合、%27/%2522/%2527编码列表、\u0022/\\u003d、短Bearer防误伤、GHP/%40/WX/AWS4尾值与_clamp_limit边界。"""
        self.assertEqual(mask_sensitive('cookies: {"a": {"b": "SECRET_B"}, "c": "SECRET_C"}'), "cookies: ***")
        self.assertEqual(mask_sensitive('cookies: {"a": "x}y", "b": "SECRET"}'), "cookies: ***")
        self.assertEqual(mask_sensitive('cookies: {\n  "a": "SECRET"\n}'), "cookies: ***")
        self.assertEqual(mask_sensitive('cookies: {"a": "SECRET_TRUNC'), "cookies: ***")
        self.assertEqual(mask_sensitive("passwords=%5B%27a%5D%27%2C%27SECRET123%27%5D"), "passwords=%5B***%5D")
        self.assertEqual(mask_sensitive("passwords=%255B%2522a%255D%2522%252C%2522SECRET123%2522%255D"), "passwords=%255B***%255D")
        self.assertEqual(mask_sensitive("passwords=%255B%2527a%255D%2527%252C%2527SECRET123%2527%255D"), "passwords=%255B***%255D")
        self.assertEqual(mask_sensitive(r"{\u0022password\u0022:\u0022SECRET123\u0022}"), r"{\u0022password\u0022:***}")
        self.assertEqual(mask_sensitive(r"password\\u003dSECRET123"), r"password\\u003d***")
        self.assertEqual(mask_sensitive("Bearer auth-failed"), "Bearer auth-failed")
        self.assertEqual(mask_sensitive("Bearer not-found"), "Bearer not-found")
        self.assertEqual(mask_sensitive("Bearer abc123"), "Bearer ***")
        self.assertEqual(mask_sensitive("Bearer a1b2c3d4"), "Bearer ***")
        self.assertEqual(mask_sensitive("Bearer ab123456"), "Bearer ***")
        self.assertEqual(mask_sensitive("https://GHP_1234567890abcdef@github.com/org/repo.git"), "https://GHP_***@github.com/org/repo.git")
        self.assertEqual(mask_sensitive("https://ghp_1234567890abcdef%40github.com/org/repo.git"), "https://ghp_***%40github.com/org/repo.git")
        self.assertEqual(mask_sensitive("https://SK-1234567890abcdef@api.example.com/v1"), "https://SK-***@api.example.com/v1")
        self.assertEqual(mask_sensitive("Authorization: WECHATPAY2-SHA256-RSA2048 *** secret123"), "Authorization: ***")
        self.assertEqual(mask_sensitive("Authorization: AWS4-HMAC-SHA256-PAYLOAD *** deadbeef12"), "Authorization: ***")

        import server as mcp_server
        for bad in ("-9999999999999999999999999", "-00000000000000000001", "-0000000000000000000000000", "+0000000000000000000000000", "0" * 5000):
            with self.assertRaises(ValueError, msg=bad[:16]):
                mcp_server._clamp_limit(bad, default=50, max_limit=500)
        self.assertEqual(mcp_server._clamp_limit("0" * 5000 + "5", default=50, max_limit=500), 5)
        self.assertEqual(mcp_server._clamp_limit("9" * 5000, default=50, max_limit=500), 500)

    def test_round40_wechatpay_space_url_pct40_cookie3_unicode_list_and_url_seg(self) -> None:
        """回归测试：第40轮 WECHATPAY2 空格分隔、URL %40/%4@、Cookie 3层嵌套、\\u005b/未闭合%5b/%255b数组、多行***续项与URL编码段。"""
        self.assertEqual(
            mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid="1900000109" nonce_str="abc" signature="abcdef1234567890"'),
            "Authorization: WECHATPAY2-SHA256-RSA2048 ***",
        )
        self.assertEqual(mask_sensitive("https://user:sec%40ret@host.com/api"), "https://user:***@host.com/api")
        self.assertEqual(mask_sensitive("https://user:a%40b%40c@host.com/api"), "https://user:***@host.com/api")
        self.assertEqual(mask_sensitive("https://user:abc%4@host.com/api"), "https://user:***@host.com/api")
        self.assertEqual(mask_sensitive("https://ghp_1234567890abcdef%40github.com/org/repo.git"), "https://ghp_***%40github.com/org/repo.git")
        self.assertEqual(mask_sensitive('Cookie: {"a":{"b":{"c":"SEC1"}}}, "ok":1'), 'Cookie: ***, "ok":1')
        self.assertNotIn("SECRET", mask_sensitive(r'"tokens"\u003a\u005b\u0022SECRET1\u0022,\u0022SECRET2\u0022\u005d'))
        self.assertNotIn("SEC2", mask_sensitive("tokens=%5b%22SEC1%22%2c%22SEC2"))
        self.assertNotIn("SEC2", mask_sensitive("tokens=%255b%2522SEC1%2522%252c%2522SEC2"))
        self.assertEqual(mask_sensitive('tokens=[\n  "***",\n  "SECRET2"\n'), "tokens=[***\n")
        self.assertEqual(mask_sensitive('{"password": [\n"***"\n]}'), '{"password": [\n"***"\n]}')
        # P2 #13 已证伪：含 ".." 的编码段拒绝口径与 R17/R29 防御契约一致（见 test_round17/test_round29）
        with self.assertRaises(ValueError):
            vl_mod._validate_and_split_url("http://127.0.0.1:9428/a/%2e%2e/b")

    def test_round41_url_multi_pct40(self) -> None:
        """回归测试：第41轮 Rule 2 无字面量 @ 的多 %40 / %40+%2540 / 多 %2540 贪婪截断到最后分隔符。"""
        self.assertEqual(
            mask_sensitive("https://user:a%40b%40c%40host.com/api"),
            "https://user:***%40host.com/api",
        )
        self.assertEqual(
            mask_sensitive("https://user:abc%40def%2540host.com/api"),
            "https://user:***%2540host.com/api",
        )
        self.assertEqual(
            mask_sensitive("https://user:a%2540b%2540host.com/api"),
            "https://user:***%2540host.com/api",
        )
        self.assertEqual(
            mask_sensitive("https://user:pass%40word@host.com/api"),
            "https://user:***@host.com/api",
        )
        self.assertEqual(
            mask_sensitive("https://example.com:8080/api?email=a%40b.com"),
            "https://example.com:8080/api?email=a%40b.com",
        )

    def test_round42_enc_url_multi_pct40_token_only_bearer_colon_and_mcp_guards(self) -> None:
        """回归测试：第42轮单/双编码URL多%40与token-only、Bearer%3A%20、BOM空白顺序、timeout超长串、default_env、metadata裁剪与参数校验。"""
        # P1 #3 + P2 #2: Rule #3/#4 单双层编码 URL 多 %40/%2540 与 token-only 前缀
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fuser%3AA%40B%40host.com"),
            "https%3A%2F%2Fuser%3A***%40host.com",
        )
        self.assertEqual(
            mask_sensitive("https%253A%252F%252Fuser%253AA%2540B%2540host.com"),
            "https%253A%252F%252Fuser%253A***%2540host.com",
        )
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fghp_SUPERSECRET12345%40github.com%2Forg"),
            "https%3A%2F%2Fghp_***%40github.com%2Forg",
        )
        self.assertEqual(
            mask_sensitive("https%253A%252F%252Fsk-SUPERSECRET12345%2540api.example.com"),
            "https%253A%252F%252Fsk-***%2540api.example.com",
        )
        # 仍不误伤带 %2F 路径的普通编码 URL
        self.assertEqual(
            mask_sensitive("https%3A%2F%2Fexample.com%3A8080%2Fapi%3Femail%3Dbob%40x.com"),
            "https%3A%2F%2Fexample.com%3A8080%2Fapi%3Femail%3Dbob%40x.com",
        )
        # P2 #1: Rule #33 Bearer%3A%20
        self.assertEqual(mask_sensitive("Bearer%3A%20SUPERSECRET123"), "Bearer%3A%20***")
        self.assertEqual(mask_sensitive("Bearer%20%3A%20SUPERSECRET123"), "Bearer%20%3A%20***")

        # log-mcp P2: _parse_timeout_sec 超长数字串短路、default_env 校验、_normalize_entry 长度裁剪与嵌套对象脱敏
        import io
        import server as mcp_server

        with self.assertRaises(ValueError):
            mcp_server._parse_timeout_sec("9" * 5000)
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", default_env="e" * 2000)
        with self.assertRaises(ValueError):
            VictoriaLogsBackend("http://127.0.0.1:9428", default_env="bad\ud800env")

        norm = vl_mod._normalize_entry(
            {
                "logger": "L" * 1000,
                "player_id": {"token": "SECRET_NESTED_META"},
                "_msg": "ok",
            }
        )
        self.assertTrue(len(norm["logger"]) <= 530 and norm["logger"].endswith("...(truncated)"))
        self.assertNotIn("SECRET_NESTED_META", str(norm["player_id"]))

        # BOM 前带空白字符的 stdio JSON-RPC 帧应正常解析
        fake_in = io.StringIO('   \ufeff{"jsonrpc":"2.0","id":1,"method":"ping"}\n')
        fake_out = io.StringIO()
        with mock.patch.object(sys, "stdin", fake_in), mock.patch.object(sys, "stdout", fake_out):
            mcp_server.run_stdio_server(VictoriaLogsBackend("http://127.0.0.1:9428"))
        out_obj = json.loads(fake_out.getvalue().strip())
        self.assertEqual(out_obj["id"], 1)
        self.assertIn("result", out_obj)

        # order / match_mode 空白拒绝，level 非法拒绝，allow_int 控制符/+号拒绝
        backend = VictoriaLogsBackend("http://127.0.0.1:9428")
        with self.assertRaises(ValueError):
            mcp_server.call_tool(backend, "get_player_timeline", {"player_id": "1", "order": "   "})
        with self.assertRaises(ValueError):
            mcp_server.call_tool(backend, "search_by_code_anchor", {"keyword": "abc", "match_mode": ""})
        with self.assertRaises(ValueError):
            mcp_server.call_tool(backend, "search_by_code_anchor", {"keyword": "abc", "level": "ERROR\nWARN"})
        with self.assertRaises(ValueError):
            mcp_server.call_tool(backend, "get_player_timeline", {"player_id": "+123"})
        with self.assertRaises(ValueError):
            mcp_server.call_tool(backend, "get_player_timeline", {"player_id": "123\n456"})

    def test_round43_bearer_colon_eq_rule5_unicode_and_unclosed_nested_cookie(self) -> None:
        """回归测试：第43轮裸 Bearer:/=/%3A/%3D 无空格、Rule #5 字面引号内含 \\u0022、未闭合深度>=2嵌套 Cookie JSON。"""
        # P1 #3: 裸 Bearer 冒号/等号/编码无空格
        self.assertEqual(mask_sensitive("Bearer:SECRET_TOKEN_12345"), "Bearer:***")
        self.assertEqual(mask_sensitive("Bearer%3ASECRET_TOKEN_12345"), "Bearer%3A***")
        self.assertEqual(mask_sensitive("Bearer%253ASECRET_TOKEN_12345"), "Bearer%253A***")
        self.assertEqual(mask_sensitive("Bearer=SECRET_TOKEN_12345"), "Bearer=***")
        self.assertEqual(mask_sensitive("Bearer%3DSECRET_TOKEN_12345"), "Bearer%3D***")
        # 仍不误伤常规文案
        self.assertEqual(mask_sensitive("Bearer: expired"), "Bearer: expired")
        self.assertEqual(mask_sensitive("Bearer: error: invalid"), "Bearer: error: invalid")

        # P1 #4: Rule #5 字面引号数组含 \u0022 与 \u005b\u0022/\u0027 数组均不泄露后续元素
        self.assertEqual(mask_sensitive(r'{"tokens":["sec1\u0022","sec2"]}'), '{"tokens":["***"]}')
        self.assertNotIn("SECRET", mask_sensitive(r'"tokens"\u003a\u005b\u0022SECRET1\u0022,\u0022SECRET2\u0022\u005d'))
        self.assertNotIn("SECRET", mask_sensitive(r'"tokens"\u003a\u005b\u0027SECRET1\u0027,\u0027SECRET2\u0027\u005d'))

        # P1 #5: 未闭合嵌套 Cookie JSON（深度 2 & 3）不泄露，闭合态仍保留后续字段
        self.assertEqual(mask_sensitive('cookie: {"sid":"SECRET_D1"'), "cookie: ***")
        self.assertEqual(mask_sensitive('cookie: {"a":{"sid":"SECRET_D2"'), "cookie: ***")
        self.assertEqual(mask_sensitive('set-cookie: {"a":{"b":{"sid":"SECRET_SC3"'), "set-cookie: ***")
        self.assertEqual(mask_sensitive('Cookie: {"a":{"b":"SEC1"}}, "ok":1'), 'Cookie: ***, "ok":1')
        self.assertEqual(mask_sensitive('Cookie: {"a":{"b":{"c":"SEC1"}}}, "ok":1'), 'Cookie: ***, "ok":1')

    def test_round44_redos_p0_cloud_hmac_unicode_kv_obj_and_mcp_hardening(self) -> None:
        """回归测试：第44轮 3 项 P0 ReDoS、TC3/ACS3/HMAC/SigV4、Unicode 引号 KV/混排数组、敏感 JSON 对象、\\u003a URL、短冒号 Bearer、长 s 折叠与 MCP 截断/代理项校验。"""
        import time
        import server as mcp_server

        # P0-1/2/3 + P2-4: 全量 ReDoS 线性回归
        for label, payload in (
            ("cookie_l2", "Cookie: {" + "{}" * 40 + "a" * 2480 + '"'),
            ("esc_dq", 'token=[\\\\\\"' + 'a\\\\\\" ,\\\\\\"' * 25 + "x"),
            ("esc_sq", "token=[\\\\\\'" + "a\\\\\\' ,\\\\\\'" * 25 + "x"),
            ("uni_dq", 'tokens=[\\\\u0022' + 'a\\\\u0022,\\\\u0022' * 25 + 'x' * 5000),
            ("uni_sq", 'tokens=[\\\\u0027' + 'a\\\\u0027,\\\\u0027' * 25 + 'x' * 5000),
            ("unclosed_800", "token=[" * 800 + "]"),
        ):
            t0 = time.perf_counter()
            mask_sensitive(payload)
            elapsed_ms = (time.perf_counter() - t0) * 1000
            self.assertLess(elapsed_ms, 200.0, f"{label} exceeded 200ms: {elapsed_ms:.2f}ms")

        # P1-1: TC3 / ACS3 / HMAC / SigV4
        self.assertEqual(
            mask_sensitive("Authorization: TC3-HMAC-SHA256 Credential=AKID123/2026-12-25/cvm/tc3_request, SignedHeaders=content-type;host, Signature=SECRET_TC3_SIG"),
            "Authorization: TC3-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: ACS3-HMAC-SHA256 Credential=LTAI123,SignedHeaders=host,Signature=SECRET_ACS3_SIG"),
            "Authorization: ACS3-HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: HMAC-SHA256 Credential=id1, Signature=SECRET_HMAC_SIG"),
            "Authorization: HMAC-SHA256 ***",
        )
        self.assertEqual(
            mask_sensitive("Authorization: SigV4 Credential=id1, Signature=SECRET_SIGV4"),
            "Authorization: SigV4 ***",
        )

        # P1-2: 字面引号内 \u0022 与 Unicode 引号 Authorization 不双打码
        self.assertEqual(mask_sensitive(r'password="\u0022secret123\u0022"'), 'password="***"')
        self.assertEqual(mask_sensitive(r'{"token":"abc\u0022def"}'), '{"token":"***"}')
        self.assertEqual(mask_sensitive(r'{\u0022authorization\u0022:\u0022Bearer secret12345\u0022}'), r'{\u0022authorization\u0022:***}')

        # P1-3: 混排 Unicode 引号数组
        self.assertEqual(mask_sensitive(r'tokens: [\u0022tok1\u0022, "tok2"]'), "tokens: [***]")

        # P1-4: 敏感 JSON 嵌套对象整段脱敏且保留 password={mySecret}
        self.assertEqual(mask_sensitive('{"password":{"hash":"abc","salt":"def"}}'), '{"password":***}')
        self.assertEqual(mask_sensitive('{"password":{"hash":"abc","salt":"def"}, "user":"alice"}'), '{"password":***, "user":"alice"}')
        self.assertEqual(mask_sensitive("password={mySecret}"), "password=***")

        # P1-5: URL userinfo \u003a / \u002f
        self.assertEqual(mask_sensitive(r"https\u003a//user:PASS123@example.com"), r"https\u003a//user:***@example.com")
        self.assertEqual(mask_sensitive(r"https\u003a\u002f\u002fuser\u003aPASS123@example.com"), r"https\u003a\u002f\u002fuser\u003a***@example.com")

        # P2-6 & P3: 短冒号裸 Bearer 与 Unicode 长 s (U+017F) 大小写折叠
        self.assertEqual(mask_sensitive("Bearer: ab:12345"), "Bearer: ***")
        self.assertEqual(mask_sensitive("pa\u017f\u017fword=SECRET_LONGS"), "pa\u017f\u017fword=***")

        # P2-5 & P3: 超长 method/tool_name 截断、孤立代理项 rpc id 拒绝、levels 字符集校验
        backend = VictoriaLogsBackend("http://127.0.0.1:9428")
        resp_m = mcp_server.handle_rpc_request(backend, {"jsonrpc": "2.0", "id": 1, "method": "x" * 5000})
        self.assertLess(len(resp_m["error"]["message"]), 200)
        resp_t = mcp_server.handle_rpc_request(
            backend, {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "t" * 5000}}
        )
        self.assertLess(len(resp_t["error"]["message"]), 200)
        self.assertFalse(mcp_server._is_valid_rpc_id("bad\ud800id"))
        with self.assertRaises(ValueError):
            mcp_server._parse_levels(["ERROR\nWARN"])

    def test_round45_zero_lookahead_vrl_parity_auth_comma_pem_and_mcp_hardening(self) -> None:
        """回归测试：第45轮零前瞻三端严格对齐、Rule#6/#7/#8/#26 无吞字段、Rule#14 逗号白名单、Rule#1 未闭合 PEM 边界与 MCP 防护。"""
        import re

        # P1-1: 全量 40 条规则零负向前瞻（Python = Vector VRL 字符级严格一致）
        for idx, (pat, _, _) in enumerate(vl_mod._SECRET_RULES, 1):
            self.assertNotIn("(?!", pat.pattern, f"Rule {idx} should not contain negative lookahead")
            self.assertNotIn("(?=", pat.pattern, f"Rule {idx} should not contain positive lookahead")

        # P1-1: 原 VRL 漂移用例在 Python 与模拟 VRL 下均保留后续业务字段
        for raw, expected in (
            (r'tokens=[\u0022s1\u0022], other=[\u0022v1\u0022] playerId=1', r'tokens=[***], other=[\u0022v1\u0022] playerId=1'),
            (r'tokens=[\\u0022s1\\u0022], other=[\\u0022v1\\u0022] playerId=1', r'tokens=[***], other=[\\u0022v1\\u0022] playerId=1'),
            (r'tokens=[\"s1\"], other=[\"v1\"] playerId=1', r'tokens=[\"***\"], other=[\"v1\"] playerId=1'),
            (r'tokens=[\\\"s1\\\"], other=[\\\"v1\\\"] playerId=1', r'tokens=[\\\"***\\\"], other=[\\\"v1\\\"] playerId=1'),
            (r"tokens=[\'s1\'], other=[\'v1\'] playerId=1", r"tokens=[\'***\'], other=[\'v1\'] playerId=1"),
            (r"tokens=[\\\'s1\\\'], other=[\\\'v1\\\'] playerId=1", r"tokens=[\\\'***\\\'], other=[\\\'v1\\\'] playerId=1"),
            (r'token:\u0022secret123\u0022, playerId=123', r'token:***, playerId=123'),
            (r'token:\\u0022secret123\\u0022, playerId=123', r'token:***, playerId=123'),
            (r'token:\\u0027secret123\\u0027, playerId=123', r'token:***, playerId=123'),
        ):
            self.assertEqual(mask_sensitive(raw), expected)

        # P2-1: Rule #14 逗号续接白名单不误吞业务字段，同时完整脱敏标准认证字段
        self.assertEqual(
            mask_sensitive('Authorization: Digest username="u", response="r", playerId=10086, trace_id=tr123'),
            "Authorization: Digest ***, playerId=10086, trace_id=tr123",
        )
        self.assertEqual(
            mask_sensitive('Authorization: AWS4-HMAC-SHA256 Credential=AKIA/2026/s3, SignedHeaders=host;x-amz-date, Signature=abcdef1234, playerId=42'),
            "Authorization: AWS4-HMAC-SHA256 ***, playerId=42",
        )
        self.assertEqual(
            mask_sensitive('Authorization: WECHATPAY2-SHA256-RSA2048 mchid="1900",nonce_str="abc",timestamp="123",serial_no="s1",signature="sig123", playerId=99'),
            "Authorization: WECHATPAY2-SHA256-RSA2048 ***, playerId=99",
        )

        # P2-3: Rule #1/#2 闭合与未闭合 PEM 均脱敏，且未闭合 PEM 不吞掉后续排障字段
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADAN\nplayerId=10086"),
            "-----BEGIN PRIVATE KEY-----***\nplayerId=10086",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY----- MIIEvQIBADAN playerId=10086"),
            "-----BEGIN PRIVATE KEY-----*** playerId=10086",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADAN\n-----END PRIVATE KEY-----\nplayerId=10086"),
            "-----BEGIN PRIVATE KEY-----***-----END PRIVATE KEY-----\nplayerId=10086",
        )

        # P3: Accept-Encoding 同时声明 gzip 与 identity，且 locate_player_nodes 字段做白名单与脱敏裁剪
        backend = VictoriaLogsBackend("http://127.0.0.1:9428")
        self.assertEqual(backend._headers()["Accept-Encoding"], "gzip, identity")
        with mock.patch.object(
            backend,
            "_query_ndjson",
            return_value=[{"env": "test", "service": "gameserver", "node_id": "n1", "server_id": "s1", "log_type": "app", "cnt": "3", "first_seen": "2026-01-01T00:00:00Z", "last_seen": "2026-01-01T00:01:00Z", "extra_secret": "token=LEAK123"}],
        ):
            loc = backend.locate_player_nodes(player_id="1001", start_time="2026-01-01T00:00:00Z", end_time="2026-01-01T01:00:00Z")
            self.assertEqual(len(loc["nodes"]), 1)
            self.assertNotIn("extra_secret", loc["nodes"][0])

    def test_round46_redos_pipe_cookie_pem_unicode_and_health(self) -> None:
        """回归测试：第46轮未闭合列表跨行/同行 O(n²) ReDoS、管道符边界、Cookie未闭合引号与分号交互、未闭合PEM扩展、Unicode URL/JWT与health时间窗锚定。"""
        # P1-1: 跨行与同行 '][' 均保持线性耗时，无 O(n²) 退化
        for builder in (
            lambda n: ("token=[" * n) + "]\n[",
            lambda n: ("token=[" * n) + "][",
            lambda n: ("token=[" * n) + "], [",
        ):
            t0 = time.monotonic()
            mask_sensitive(builder(800))
            dt_ms = (time.monotonic() - t0) * 1000.0
            self.assertLess(dt_ms, 500.0)
        self.assertEqual(mask_sensitive("token=[a, [b], [c"), "token=[***")
        self.assertEqual(mask_sensitive('tokens=[\n  "SEC1",\n  "SEC2"\nplayerId=10086'), "tokens=[***\nplayerId=10086")

        # P1-2: 管道符 '|' 作为无引号值/Cookie/URL边界，防止跨规则吃键
        self.assertEqual(
            mask_sensitive("token=TOK_SEC2|Authorization: Basic BASIC_SEC1"),
            "token=***|Authorization: Basic ***",
        )
        self.assertEqual(
            mask_sensitive("Cookie: sid=COOKIE_SEC1|Set-Cookie: sid=SETCOOKIE_SEC1; Path=/"),
            "Cookie: ***|Set-Cookie: ***",
        )
        self.assertEqual(
            mask_sensitive('Cookie: sid=COOKIE_SEC1|cookies={"a":"COBJ_SEC2"}'),
            "Cookie: ***|cookies=***",
        )
        self.assertEqual(
            mask_sensitive("https://user:SECRET1@host/a|token=SECRET2"),
            "https://user:***@host/a|token=***",
        )

        # P1-3: Cookie / Set-Cookie 未闭合引号完整脱敏且不吞后续行
        self.assertEqual(mask_sensitive('Cookie: sid="SECRET1'), "Cookie: ***")
        self.assertEqual(mask_sensitive("Cookie: sid='SECRET1"), "Cookie: ***")
        self.assertEqual(mask_sensitive('Set-Cookie: sid="SECRET1'), "Set-Cookie: ***")
        self.assertEqual(mask_sensitive('Cookie: sid="SECRET1\nplayerId=10086'), "Cookie: ***\nplayerId=10086")

        # P1-4 & P1-5: Rule #22 分号续接不再吃掉带引号敏感键或 cookies={...}
        self.assertEqual(mask_sensitive('Cookie: sid=COOKIE1; "token": "SECRET2"'), "Cookie: ***")
        self.assertEqual(mask_sensitive('Cookie: sid=COOKIE1; "password"="SECRET2"'), "Cookie: ***")
        self.assertEqual(mask_sensitive('Cookie: sid=COOKIE_SEC1; cookies={"a":"COBJ_SEC2"}'), "Cookie: ***; cookies=***")
        self.assertEqual(mask_sensitive("Set-Cookie: sid=abc; foo=; tok2=SECRET"), "Set-Cookie: ***")

        # P1-6: 未闭合 PEM 支持 >256 行、JSON 转义 \n 与裸 \r 换行
        self.assertEqual(
            mask_sensitive("-----BEGIN RSA PRIVATE KEY-----\rAAAA\rBBBB\rCCCC"),
            "-----BEGIN RSA PRIVATE KEY-----***",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN RSA PRIVATE KEY-----" + ("\\n" + "A" * 64) * 260 + "\\nplayerId=10086"),
            "-----BEGIN RSA PRIVATE KEY-----***\\nplayerId=10086",
        )
        self.assertEqual(
            mask_sensitive("-----BEGIN RSA PRIVATE KEY-----\n" + ("A" * 64 + "\n") * 400 + "playerId=10086"),
            "-----BEGIN RSA PRIVATE KEY-----***\nplayerId=10086",
        )

        # P2-1 & P2-5: Rule #4 \u0040 与 Rule #38 JWT \u002e
        self.assertEqual(
            mask_sensitive(r"https\u003a\u002f\u002fuser\u003aSECRET123\u0040example.com/api"),
            r"https\u003a\u002f\u002fuser\u003a***\u0040example.com/api",
        )
        self.assertEqual(
            mask_sensitive(r"eyJhbGciOiJIUzI1NiJ9\u002eeyJzdWIiOiIxMjM0NTY3ODkwIn0\u002eabc123456789"),
            "***",
        )

        # C-R3-02: health() 仅传历史 end_time 时，start_time 锚定到 end_time - 24h 而非 now - 24h
        backend = VictoriaLogsBackend("http://127.0.0.1:9428")
        with mock.patch.object(backend, "_http_get", return_value="OK"), mock.patch.object(
            backend, "_query_ndjson", return_value=[]
        ):
            res = backend.health(end_time="2025-05-02T12:00:00Z")
            self.assertEqual(res["window"]["start"], "2025-05-01T12:00:00Z")
            self.assertEqual(res["window"]["end"], "2025-05-02T12:00:00Z")

    def test_round47_pem_redos_unclosed_nested_arrays_and_jwt_underscore(self) -> None:
        """回归测试：第47轮重复未闭合PEM头线性耗时、闭合子数组/引号内]/超64项/跨行嵌套未闭合数组脱敏及JWT下划线前缀。"""
        # P1-1: 重复未闭合 PEM 头跳过 Rule[00]（线性缩放，无 O(n²) 退化）
        t0 = time.monotonic()
        mask_sensitive("-----BEGIN PRIVATE KEY-----\n" * 400)
        t_400 = (time.monotonic() - t0) * 1000.0
        t1 = time.monotonic()
        mask_sensitive("-----BEGIN PRIVATE KEY-----\n" * 800)
        t_800 = (time.monotonic() - t1) * 1000.0
        self.assertLess(t_800, max(t_400 * 3.0, 200.0))

        # P1-2: 闭合子数组后紧跟未闭合元素
        self.assertEqual(mask_sensitive('token=[[1,2],"s3cr3tVal'), "token=[***")
        self.assertEqual(mask_sensitive('token=[a, [1,2], "s3cr3tVal'), "token=[***")

        # P2-5: 引号内含 ']'、>64 项及跨行嵌套未闭合数组
        self.assertEqual(mask_sensitive('token=["a]b","s3cr3tVal'), "token=[***")
        arr70 = "token=[" + ",".join(f'"v{i}"' for i in range(70)) + ',"s3cr3tVal'
        self.assertEqual(mask_sensitive(arr70), "token=[***")
        self.assertEqual(mask_sensitive('token=["a",\n["s3cr3t'), "token=[***")
        self.assertEqual(mask_sensitive('token=["a",\n["s3cr3t\nnext=ok'), "token=[***\nnext=ok")
        # 正常闭合数组不受影响
        self.assertEqual(mask_sensitive("token=[1,2], playerId=10086"), "token=[***], playerId=10086")
        self.assertEqual(mask_sensitive('token=["a]b","c"], playerId=10086'), 'token=["***"], playerId=10086')

        # P2-7: JWT 下划线前缀
        self.assertEqual(
            mask_sensitive("tok_eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N"),
            "tok_***",
        )
        self.assertEqual(
            mask_sensitive("jwt_eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N"),
            "jwt_***",
        )

    def test_round48_unclosed_inner_array_and_multi_challenge_auth(self) -> None:
        """回归测试：第48轮外层未闭合+内层已闭合数组（单元素/多元素/尾逗号/花括号截断）与逗号分隔多 challenge Authorization 脱敏。"""
        # P1-1: 外层未闭合但末尾元素为已闭合内层数组或尾逗号
        for raw, expected in (
            ('tokens=[["SECRET987654"]', "tokens=[***"),
            ('tokens=[["a","SECRET987654"]', "tokens=[***"),
            ('tokens=[["a"],["SECRET987654"]', "tokens=[***"),
            ('tokens=[["a","SECRET987654"],', "tokens=[***"),
            ('{"tokens":[["a","SECRET987654"]}', '{"tokens":[***'),
            ('authorization=[["Bearer SECRET987654"],["Basic OTHER"]', "authorization=[***"),
            ('tokens=[["a"]], playerId=10086', "tokens=[***], playerId=10086"),
            ('{"tokens":[["a"]], "ok":1}', '{"tokens":[***], "ok":1}'),
        ):
            self.assertEqual(mask_sensitive(raw), expected, raw)

        # P2-3: Authorization 头内逗号分隔的多 challenge 凭据（且不误吞非 scheme 业务字段）
        self.assertEqual(
            mask_sensitive("Authorization: Bearer SUPERSECRET987654, Basic OTHERSECRET12345"),
            "Authorization: ***",
        )
        self.assertEqual(
            mask_sensitive('Authorization: Bearer SUPERSECRET987654, Digest username="u", response="SECRET2", playerId=10086'),
            "Authorization: ***, playerId=10086",
        )
        self.assertEqual(
            mask_sensitive("Authorization: Bearer SUPERSECRET987654, playerId=10086"),
            "Authorization: Bearer ***, playerId=10086",
        )

    def test_round49_unicode_at_prefilter_and_auth_multi_challenge(self) -> None:
        """回归测试：第49轮 \\u0040 预过滤与 URL 凭据脱敏、HOBA/SCRAM 结构化头与自定义多 Challenge 脱敏。"""
        # P1-1: \\u0040 / \\\\u0040 / \\U0040 预过滤与脱敏
        for raw, expected in (
            (r"https://admin:s3cr3t99\u0040example.com", r"https://admin:***\u0040example.com"),
            (r"redis://:s3cr3t99\u0040redis.local:6379", r"redis://:***\u0040redis.local:6379"),
            (r"https:\u002f\u002fadmin:s3cr3t99\u0040example.com", r"https:\u002f\u002fadmin:***\u0040example.com"),
            (r"https://admin:s3cr3t99\\u0040example.com", r"https://admin:***\\u0040example.com"),
            (r"https://admin:s3cr3t99\U0040example.com", r"https://admin:***\U0040example.com"),
            (r"https://admin\u0040example.com", r"https://admin\u0040example.com"),
        ):
            self.assertEqual(mask_sensitive(raw), expected, raw)

        # 验证 vector.yaml.tmpl 三处预过滤同步包含 \u0040
        import pathlib
        vtmpl = (pathlib.Path(__file__).resolve().parent.parent / "config" / "common" / "vector.yaml.tmpl").read_text(encoding="utf-8")
        self.assertEqual(vtmpl.count(r'contains(low_msg_str, "\\u0040")'), 1)
        self.assertEqual(vtmpl.count(r'contains(low_stack_str, "\\u0040")'), 1)
        self.assertEqual(vtmpl.count(r'contains(low_bi_msg, "\\u0040")'), 1)

        # P2-2: HOBA / SCRAM-SHA-* 结构化头与多 Challenge 自定义 Scheme（不误伤业务字段）
        for raw, expected in (
            ("Authorization: Bearer tok123456, CustomScheme tok999999", "Authorization: ***"),
            ("Authorization: SCRAM-SHA-256 sid=abc, data=tok999999", "Authorization: SCRAM-SHA-256 ***"),
            ("Authorization: SCRAM-SHA-1 sid=abc, data=tok999999", "Authorization: SCRAM-SHA-1 ***"),
            ('Authorization: HOBA result="tok999999"', "Authorization: HOBA ***"),
            ("Authorization: CustomA tok123456, CustomB tok999999", "Authorization: ***"),
            ("Authorization: CustomA tok123456, Bearer tok999999", "Authorization: ***"),
            ("Authorization: CustomA tok123456, SCRAM-SHA-256 sid=abc, data=tok999999", "Authorization: ***"),
            ("Authorization: CustomA tok123456, traceId=req123456", "Authorization: ***, traceId=req123456"),
            ("Authorization: Bearer tok123456, userId 10086", "Authorization: Bearer ***, userId 10086"),
            ("Authorization: Bearer tok123456, status ok", "Authorization: Bearer ***, status ok"),
            ("Authorization: SCRAM-SHA-256 sid=abc, playerId=10086", "Authorization: SCRAM-SHA-256 ***, playerId=10086"),
        ):
            self.assertEqual(mask_sensitive(raw), expected, raw)
            self.assertEqual(mask_sensitive(expected), expected, f"not idempotent: {expected}")

    def test_round50_scram_plus_vapid_signature_and_multiline_quoted_bracket(self) -> None:
        """回归测试：第50轮 SCRAM-*-PLUS/Vapid/Signature 结构化认证脱敏与多行未闭合列表引号内 ']' 续行脱敏。"""
        # P1-2: SCRAM-SHA-256-PLUS / SCRAM-SHA-1-PLUS / Vapid / Signature 结构化认证与防误伤
        for raw, expected in (
            ("Authorization: SCRAM-SHA-256-PLUS data=c2VjcmV0MTIz, sid=abc999", "Authorization: SCRAM-SHA-256-PLUS ***"),
            ("Authorization: SCRAM-SHA-1-PLUS data=c2VjcmV0MTIz, sid=abc999", "Authorization: SCRAM-SHA-1-PLUS ***"),
            ("Authorization: Bearer tok111, SCRAM-SHA-256-PLUS data=c2VjcmV0MTIz, sid=abc999", "Authorization: ***"),
            ("Authorization: Vapid t=zzz999888, k=BEl62iUYgSECRET999", "Authorization: Vapid ***"),
            ('Authorization: Signature keyId="rsa-1", algorithm="rsa-sha256", signature="SECRET_LEAK_999"', "Authorization: Signature ***"),
            ("Authorization: Vapid t=zzz999888, playerId=10086", "Authorization: Vapid ***, playerId=10086"),
            ('Authorization: Signature keyId="rsa-1", traceId=req999', "Authorization: Signature ***, traceId=req999"),
        ):
            self.assertEqual(mask_sensitive(raw), expected, raw)
            self.assertEqual(mask_sensitive(expected), expected, f"not idempotent: {expected}")

        # P1-3: 多行未闭合列表在续行或首行含引号内 ']' 时完整脱敏后续行且不误伤已闭合数组
        for raw, expected in (
            ('tokens=[\n  "aaa",\n  "x]y",\n  "SECRET_LEAK_999', "tokens=[***"),
            ('tokens=[\n  "aaa",\n  "x\\"]y",\n  "SECRET_LEAK_999', "tokens=[***"),
            ('tokens=[\n  "x]y",\n  "SECRET_LEAK_999', "tokens=[***"),
            ('tokens=["x]y",\n  "SECRET_LEAK_999', "tokens=[***"),
            ('tokens=[\n  \\"x]y\\",\n  \\"SECRET_LEAK_999', "tokens=[***"),
            ('tokens=[\n  "aaa",\n  "x]y",\n  "SECRET_LEAK_999\nnext=ok', "tokens=[***\nnext=ok"),
            ('[INFO] tokens=["x]y",\n  "SECRET_LEAK_999', "[INFO] tokens=[***"),
            ('tokens=[\n  "x]y",\n  "SECRET_LEAK_999"\n]', 'tokens=[\n  "***"\n]'),
            ('{"password": [\n"***"\n]}', '{"password": [\n"***"\n]}'),
        ):
            self.assertEqual(mask_sensitive(raw), expected, raw)
            self.assertEqual(mask_sensitive(expected), expected, f"not idempotent: {expected}")


if __name__ == "__main__":
    unittest.main()
