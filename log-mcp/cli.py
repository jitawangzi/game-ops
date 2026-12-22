"""轻量命令行调试工具，用于直接调用 Log MCP 工具而无需手工构造 JSON-RPC。"""

from __future__ import annotations

import argparse
import json
import os
import sys

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from backends.victorialogs import mask_sensitive
from server import build_backend, call_tool


def _reject_json_constant(token: str) -> object:
    raise ValueError(f"非标准 JSON 常量: {token}")


def main() -> None:
    parser = argparse.ArgumentParser(description="调试通用只读 Log MCP Server 工具")
    parser.add_argument("tool", help="工具名，如 log_health / get_player_timeline / get_trace_detail")
    parser.add_argument("args_json", nargs="?", default="{}", help="JSON 格式的工具参数")
    args = parser.parse_args()

    try:
        tool_args = json.loads(args.args_json, parse_constant=_reject_json_constant)
    except (json.JSONDecodeError, RecursionError, ValueError) as exc:
        print(f"参数 args_json 解析失败: {mask_sensitive(str(exc))}", file=sys.stderr)
        sys.exit(2)
    if not isinstance(tool_args, dict):
        print(f"args_json 必须是 JSON 对象，收到 {type(tool_args).__name__}", file=sys.stderr)
        sys.exit(2)

    reconfigure = getattr(sys.stdout, "reconfigure", None)
    if callable(reconfigure):
        try:
            reconfigure(encoding="utf-8", errors="replace")
        except (OSError, ValueError):
            pass
    try:
        backend = build_backend()
        result = call_tool(backend, args.tool, tool_args)
    except Exception as exc:
        print(f"执行失败: {mask_sensitive(str(exc))}", file=sys.stderr)
        sys.exit(1)
    print(json.dumps(result, ensure_ascii=False, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
