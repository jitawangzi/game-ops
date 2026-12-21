"""轻量命令行调试工具，用于直接调用 Log MCP 工具而无需手工构造 JSON-RPC。"""

from __future__ import annotations

import argparse
import json
import os
import sys

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from server import build_backend, call_tool


def main() -> None:
    parser = argparse.ArgumentParser(description="调试通用只读 Log MCP Server 工具")
    parser.add_argument("tool", help="工具名，如 log_health / get_player_timeline / get_trace_detail")
    parser.add_argument("args_json", nargs="?", default="{}", help="JSON 格式的工具参数")
    args = parser.parse_args()

    backend = build_backend()
    tool_args = json.loads(args.args_json)
    if not isinstance(tool_args, dict):
        raise ValueError(f"args_json 必须是 JSON 对象，收到 {type(tool_args).__name__}")
    reconfigure = getattr(sys.stdout, "reconfigure", None)
    if callable(reconfigure):
        try:
            reconfigure(encoding="utf-8", errors="replace")
        except (OSError, ValueError):
            pass
    result = call_tool(backend, args.tool, tool_args)
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
