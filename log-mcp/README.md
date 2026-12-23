# game-ops 通用只读 Log MCP Server

零第三方依赖（Python 3.10+ 标准库）的通用分布式游戏服务端只读日志查询 MCP Server，独立于具体业务项目仓库，方便跨项目复用与切换底层日志存储。

## 架构设计

- **统一工具层（`server.py`）**：暴露 6 个面向 AI 排障的高语义只读工具，内置时间窗与条数护栏、堆栈截断与敏感凭据脱敏。
- **可插拔后端层（`backends/`）**：
  - 当前已实现：`VictoriaLogsBackend`（`victorialogs.py`）。
  - 未来迁移 ClickHouse / 阿里云 SLS / 腾讯云 CLS / Elasticsearch 时，仅需新增一个继承 `LogBackend` 的适配器并在 `build_backend()` 注册即可，AI 排查工具与工作流零改动。

## 暴露工具

1. `log_health`：检查连通性及指定时间窗（默认近 24h）内 `env / service / node_id / log_type` 日志流计数。
2. `get_player_timeline`：按 `player_id` 或 `account_id`（二选一或同时提供，双 ID 自动关联无 `player_id` 的登录服日志）拉取跨进程（Login/Game/Cross）日志，默认 `order=latest`（取最新 `limit` 条后按时间正序返回并附 `truncated` 标识），可选 `include_bi=true` 混排 BI 流水。
3. `get_trace_detail`：按 `trace_id` 拉取单次请求的跨服务完整链路日志（附 `truncated` 标识）。
4. `search_by_code_anchor`：按源码 Logger/类名（子串匹配并自动转义 `$` 等正则特殊字符）或日志关键字反查全服命中记录（支持 `match_mode=auto|word|substring`，默认 `auto` 对中文/非 ASCII 自动启用 RE2 字面量子串匹配、ASCII 走词项索引；默认同时匹配 `_msg` / `stack` / `err_class`，支持独立 `server_id` 与 `node_id` 过滤，附 `truncated` 标识）。
5. `aggregate_errors`：按 `service / node_id / level / logger / err_class` 聚合 WARN/ERROR，并附带脱敏截断后的 `sample_msg` 与 `sample_trace_id`。
6. `locate_player_nodes`：按 `player_id` 或 `account_id`（双 ID 自动关联登录服日志）定位在时间窗内活跃过的全部物理节点与逻辑区服。

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `LOG_BACKEND` | `victorialogs` | 存储后端类型 |
| `LOG_BACKEND_URL` | `http://127.0.0.1:9428` | 日志库 HTTP 地址 |
| `LOG_DEFAULT_ENV` | *(空)* | 默认环境过滤（如 `test` / `prod`） |
| `LOG_DEFAULT_TZ` | `UTC` | 缺省时区解析偏移（支持 `UTC` / `Z` / `+08:00` / `-05:00`） |
| `LOG_AUTH_HEADER` | *(空)* | 可选认证头；自定义 Header 须写成带空格的 `"Header-Name: value"`（如 `"X-Api-Key: secret"`、`"Authorization: Bearer xxx"`），也支持 `"Basic xxx"`、`"Bearer xxx"`，不含冒号后空格的字符串（如 `"key_id:secret"`）按裸 Bearer Token 处理 |
| `LOG_AUTH_USER` | *(空)* | 可选 Basic Auth 用户名（未设置 `LOG_AUTH_HEADER` 时与 `LOG_AUTH_PASS` 自动组合） |
| `LOG_AUTH_PASS` | *(空)* | 可选 Basic Auth 密码 |
| `LOG_TIMEOUT_SEC` | `15` | 查询超时时间（秒） |

## AI 客户端挂载示例（stdio MCP）

```json
{
  "mcpServers": {
    "game-logs-test": {
      "command": "python",
      "args": ["D:/work-all/game/server_log/ops/log-mcp/server.py"],
      "env": {
        "LOG_BACKEND": "victorialogs",
        "LOG_BACKEND_URL": "http://192.168.109.130:9428",
        "LOG_DEFAULT_ENV": "test"
      }
    }
  }
}
```

## 命令行调试与单元测试

```powershell
# 运行单元测试
python ops/log-mcp/test_mcp.py

# 手动查询测试服日志健康状态
$env:LOG_BACKEND_URL="http://192.168.109.130:9428"
$env:LOG_DEFAULT_ENV="test"
python ops/log-mcp/cli.py log_health
```
