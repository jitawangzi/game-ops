# game-ops AI 运维路由与安全规范

本文件约束 AI 通过 `ops/` 操作任何游戏服务器环境的行为边界。

## 1. 环境识别铁律（默认不猜环境）

1. **先查再连**：不确定环境名或节点 ID 时，先执行：
   ```powershell
   pwsh -NoProfile -File ./deploy/deploy.ps1 -Action list-envs
   ```
2. **禁止默认猜测**：`deploy.ps1` 已强制要求显式 `-Env`（`list-envs` 除外）。
   - 用户未说明环境且涉及变更/部署/重启/回滚 → **必须先反问确认 `-Env`**。
   - 仅当用户明确说“测试服 / 内网测试服 / 128”时，对应 `-Env test`。
   - 只要用户提到“线上 / 正式 / 生产 / 外网”，如果存在多个生产环境或未指明具体区服 → **必须先反问确认具体 `-Env`**，严禁自行挑选。
3. **多节点显式指定**：当某角色存在多台节点（例如 `game-1`, `game-2`）时，写操作（`deploy`/`start`/`stop`/`restart`/`rollback`）必须显式指定 `-Node <id>` 或 `-Node all`；未确认目标节点前必须先询问用户。

## 2. 场景 → 统一入口路由表

AI 应优先调用 `deploy.ps1` 由脚本自动完成“角色 → 目标机器 → RO/RW 通道”路由，**不要手动拼接 IP、用户名或 SSH 参数**。

| 用户意图 | 执行命令模板 | 自动路由目标 | 通道级别 |
| :--- | :--- | :--- | :--- |
| 查看所有环境与节点 | `deploy.ps1 -Action list-envs` | 本地扫描 `deploy/envs/` | 无 |
| 环境体检 | `deploy.ps1 -Env <env> -Action doctor` | 去重后的各角色节点 | RO |
| 部署/重启 GameServer | `deploy.ps1 -Env <env> -Action deploy -Service gameserver -Mode inc [-Node <id>]` | 游戏服 | RW |
| 部署/重启 LoginServer | `deploy.ps1 -Env <env> -Action deploy -Service loginserver -Mode inc [-Node <id>]` | 登录服 | RW |
| 部署/重启 CrossServer | `deploy.ps1 -Env <env> -Action deploy -Service crossserver -Mode inc [-Node <id>]` | 跨服 | RW |
| 查服务状态/健康/备份 | `deploy.ps1 -Env <env> -Action status\|health\|list-backups -Service <svc\|all>` | 对应服务节点 | RO |
| 排查 Bug / 搜报错日志 | `deploy.ps1 -Env <env> -Action log-query -Pattern "<regex>" -Lines 80` | **优先日志服 `logserver`**（无独立日志服时自动回退至 `-Service` 所在机） | RO |
| 启停 Vector 日志采集器 | `deploy.ps1 -Env <env> -Action vector-start\|vector-stop\|vector-restart\|vector-status` | 对应业务服宿主机（与游戏服完全解耦） | RW/RO |
| 查看 VictoriaLogs 状态 | `deploy.ps1 -Env <env> -Action vlogs-status` | 独立日志服 `logserver` | RO |
| 通用 AI 只读日志 MCP | `ops/log-mcp/server.py`（环境变量 `LOG_BACKEND=victorialogs` / `LOG_BACKEND_URL`） | 集中日志库只读 API | RO |
| 看某服务实时进程日志 | `deploy.ps1 -Env <env> -Action logs -Service <svc> -Lines 150` | 对应服务节点 | RO |
| 压测 / 阶梯探顶 | `run-loadtest.ps1` / `run-stepload.ps1 -Env test` | 发压机 `loadgen`（**生产硬拦截**） | 非生产 |

## 3. 线上生产环境红线

1. **默认只读**：对 `IsProduction = $true` 的环境，AI 只允许直接执行只读动作（`doctor`、`status`、`health`、`logs`、`log-query`、`list-backups`、`profile-list`）。
2. **变更仅预览**：对生产环境的写操作（`sync-ops`、`deploy`、`deploy-agent`、`start`、`stop`、`restart`、`rollback`、`mw-start/stop/restart`），AI **只能加 `-DryRun` 生成预览命令**，交给人工在交互式终端显式携带 `-ConfirmProdWrite` 并输入环境名与私钥 `passphrase` 执行。
3. **禁止索要或操作凭证**：严禁在对话中索要服务器密码、数据库密码、`secrets.conf` 内容，严禁尝试读取/解锁 `*-rw` 高权限私钥或将其加入 `ssh-agent`。
4. **禁止线上压测与高开销采样**：严禁对生产环境执行 `run-loadtest.ps1`、`run-stepload.ps1`、`profile`、`vthreads`、`heap-histo`。

## 4. 相关文档

- 多机 RO/RW 双密钥物理隔离与 `~/.ssh/config` 配置：[docs/multi-env-and-security-guide.md](docs/multi-env-and-security-guide.md)
- 部署、回滚与中间件操作指南：[docs/deploy-guide.md](docs/deploy-guide.md)
