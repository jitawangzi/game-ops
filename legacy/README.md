# Legacy 历史脚本归档

本目录保留了 `game-ops` 工程化整理前的原始 `bin/` 与 `config/` 文件，仅作历史对照与迁移参考，**不再同步到 Linux 服务器，也不建议直接执行**。

## 整理说明

1. 原始 `bin/` 中的两个历史调试日志大文件（`redis_connection_monitor.log`、`back_connection.txt`，合计约 9.4MB）已移除。
2. 历史脚本与配置中硬编码的数据库/Redis 密码已替换为 `<REDACTED_PASSWORD>`，防止误提交敏感信息到 Git 仓库。
3. 新旧脚本对照关系：
   - `game.sh` / `login.sh` / `common_server.sh` / `runWithServer.sh` → `bin/serverctl.sh`
   - `restart.sh` / `restart_background.sh` / `install_*.sh` → `bin/release.sh`
   - `load_config.sh` + `common_functions.sh` → `lib/config.sh` + `lib/common.sh`
   - `startall.sh` / `autoStart.sh` → `bin/middleware.sh` + `bin/serverctl.sh all start`
   - `backup.sh` / `restore.sh` / `execute_sql.sh` → 同名重构版（位于 `bin/`）
   - `clear_redis_mysql.sh` → `bin/tools/clear_data.sh`（增加生产环境拦截与强确认）
   - `optimize_system_for_vertx.sh` → `bin/tools/optimize_system.sh`
   - `redis-snapshot.sh` / `monitor_redis_connections.sh` / `cleanup_idle_connections.sh` → `bin/tools/redis_ops.sh`
