# Linux `/server` 标准目录规范

所有游戏服务器运行实例、中间件、运维脚本、安装包、备份与日志统一收拢在 `/server` 目录下，由 `server` 用户持有并运行（除内核调优 `optimize_system.sh` 外，日常运维无需 `root` 或 `sudo`）。

## 目录布局

```text
/server/
├── ops/                         # 本仓库 (game-ops) 同步落地目录
│   ├── bin/                     # 核心运维脚本
│   ├── lib/                     # Bash 公共库与配置加载器
│   └── config/                  # 分层配置（含本机维护的 current_env 与 envs/<env>/secrets.conf）
├── bin -> /server/ops/bin       # 兼容旧习惯的软链接
├── config -> /server/ops/config # 兼容旧习惯的软链接
├── game/                        # 所有游戏业务进程运行目录
│   ├── gameserver/              # GameServer（WebSocket 7011 / GM 18080）
│   ├── crossserver/             # CrossServer（公会与跨服活动 RPC）
│   ├── loginserver/             # LoginServer（HTTP 9390）
│   └── agent/                   # 独立 JVM 热更新 Agent（hotupdate-1.0.jar，严禁放入 lib/）
├── packages/                    # 部署包暂存区（按服务分目录）
│   ├── gameserver/game.zip
│   ├── crossserver/game.zip
│   └── loginserver/login.zip
├── backup/                      # 发布前自动备份归档（按服务保留最近 N 份）
│   ├── gameserver/
│   ├── crossserver/
│   └── loginserver/
├── log/                         # 运维与中间件集中日志
│   ├── locks/                   # flock 并发锁文件
│   ├── apollo/
│   ├── redis/
│   ├── zookeeper/
│   └── zkui/
├── jdk25/                       # 便携式 JDK（含 env.sh）
├── mysql/                       # MySQL 便携安装目录（含 start.sh/stop.sh/status.sh）
├── redis/                       # Redis 安装与数据目录
├── zookeeper/                   # ZooKeeper 目录（zookeeper1..3）
├── apollo/                      # Apollo（configservice / adminservice / portalservice）
└── zkui/                        # ZKUI Web 工具
```

## 与旧脚本目录的差异与迁移

1. **游戏服目录统一在 `/server/game/{gameserver,crossserver,loginserver}`**：若此前在 `/server/` 根目录建过空的 `/server/{gameserver,crossserver,loginserver}`，确认为空后可直接删除避免混淆。
2. **安装包集中存放在 `/server/packages/<service>/`**：不再直接丢在 `/server/game/game.zip` 污染运行目录（`release.sh` 仍向后兼容旧路径回退查找）。
3. **日志与运行文件归位**：
   - 各游戏服日志位于 `/server/game/<service>/logs/`（`out.log` 与 `gc/gc.log`）。
   - Redis / ZooKeeper / Apollo 不再写入 `/root/...` 或 `/opt/logs/...`，彻底消除非 `root` 用户运行时的权限报错。
4. **无 `unzip` / `netstat` 环境兼容**：
   - `lib/common.sh` 优先使用 `ss`（回退 `netstat` / `python3`）检测端口，优先使用 `unzip`（回退 `python3 zipfile` / `jar`）校验与解压，适配精简版 Ubuntu 服务器。
5. **Apollo 客户端缓存目录 `/opt/data`**：
   - 源码 `ApolloLoader` 在 Linux 固定读取 `/opt/data/<appId>/config-cache/`，由 `init-host.sh` 自动确保该目录存在且归属 `server:server`。
