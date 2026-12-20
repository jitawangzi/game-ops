# game-ops — Java 游戏服务器 Linux 运维与部署工程

独立于游戏业务源码仓库（`D:\work-all\game\server`）之外的**运维与部署 Git 工程**（推荐嵌套挂载在 `D:\work-all\game\server\ops`，并在宿主 `.gitignore` 中忽略 `/ops/`），统一管理：
- Linux 服务器分层配置与密钥隔离（`config/`）
- Linux 游戏服生命周期管理、原子发布、备份回滚、增量 SQL 迁移与中间件启停（`bin/`、`lib/`）
- Windows 开发机到 Linux 目标机的一键构建、同步与部署工具链（`deploy/`）

---

## 仓库目录结构

```text
game-ops/
├── .gitattributes                # 强制 Linux *.sh/*.conf 使用 LF，Windows *.bat 使用 CRLF
├── .gitignore                    # 忽略本地中间件大目录、secrets.conf、日志与构建产物
├── AGENTS.md                     # AI 运维路由表、不猜环境铁律与生产安全红线
├── lib/                          # Linux Bash 公共库（日志、锁、端口检测、兼容解压、分层配置加载）
│   ├── common.sh
│   └── config.sh
├── bin/                          # Linux 核心运维脚本（同步至 /server/ops/bin，并软链 /server/bin）
│   ├── serverctl.sh              # 统一启停/状态/健康检查/日志（gameserver / crossserver / loginserver / all）
│   ├── release.sh                # 原子发布流水线（加锁->校验->备份->停服->解压->SQL->启动验活）
│   ├── backup.sh                 # 代码目录备份与保留份数轮转
│   ├── restore.sh                # 安全回滚（保留 logs、原子切换、失败自动回滚）
│   ├── execute_sql.sh            # 幂等数据库增量 SQL 执行（sql_updates 记录表、MYSQL_PWD、--dry-run）
│   ├── middleware.sh             # 中间件统一管理（mysql / redis / zookeeper / apollo / zkui / all）
│   ├── profile.sh                # JDK 25 运行时采样（JFR / CPU-Time / 虚拟线程 JSON / GC 统计）
│   ├── init-host.sh              # Linux 宿主机初始化（标准目录、软链、权限修复、别名安装、自检）
│   └── tools/                    # 辅助运维工具（测试清档、Vert.x 内核调优、Redis 诊断）
├── config/                       # 分层配置（公共默认 -> 环境配置 -> 本地密钥 -> 服务定义）
│   ├── common/                   # base.conf / jvm.conf / aliases.sh
│   ├── servers/                  # gameserver.conf / crossserver.conf / loginserver.conf
│   └── envs/
│       ├── test/                 # 测试环境 (server@test) 配置及单机 redis.conf / zoo.cfg
│       └── prod.example/         # 生产环境配置模板
├── deploy/                       # Windows -> Linux 统一部署与压测工具链（基于原生 OpenSSH 免密）
│   ├── deploy.ps1                # 统一 PowerShell CLI（部署 / 启停 / 回滚 / 远程采样）
│   ├── run-loadtest.ps1          # 标准化压测 + 并发采样编排器（默认 129 远端发压，融合 /gm-console/api/ops/perf 遥测）
│   ├── run-stepload.ps1          # 自动化阶梯探顶器（自动识别容量拐点 Knee Point）
│   ├── lib/DeployCommon.psm1     # 公共部署模块（SSH/SCP、LF 同步、数表同步、Maven/7z 构建）
│   ├── envs/                     # 目标主机配置（test.psd1、prod.psd1.example）
│   └── shortcuts/                # 双击/命令行快捷 .bat 入口
├── docs/                         # 规范与操作手册
│   ├── directory-spec.md         # Linux /server 标准目录规范
│   ├── deploy-guide.md           # 打包、部署、回滚与中间件操作指南
│   └── multi-env-and-security-guide.md # 多环境多节点拓扑、RO/RW 双密钥物理隔离与跳板机预留
└── legacy/                       # 整理前的历史脚本归档（已脱敏密码并移除大日志）
```

---

## 快速上手（Windows -> `server@test`）

### 1. 首次同步脚本并初始化 Linux 宿主机

```powershell
# 查看所有可用环境与节点（deploy.ps1 强制显式传入 -Env，禁止默认猜测）
.\deploy\deploy.ps1 -Action list-envs

# 同步运维脚本到测试服
.\deploy\deploy.ps1 -Env test -Action sync-ops
```

该命令会自动将 `bin/`、`lib/`、`config/` 转为 **LF** 换行上传到 `server@test:/server/ops`，建立 `/server/bin` 与 `/server/config` 软链接，创建 `/server/game/{gameserver,crossserver,loginserver}` 等标准目录，并修复中间件执行权限。

> 若需要执行 `execute_sql.sh` 或 `clear_data.sh`，请在 Linux 上复制密钥模板并填写密码（不会进 Git）：
> ```bash
> cp /server/ops/config/envs/test/secrets.conf.example /server/ops/config/envs/test/secrets.conf
> ```

### 2. 环境自检（本地 + 远程）

```powershell
.\deploy\deploy.ps1 -Env test -Action doctor
```

### 3. 启动/查看 Linux 中间件

```powershell
.\deploy\deploy.ps1 -Env test -Action mw-start -Component all
.\deploy\deploy.ps1 -Env test -Action mw-status -Component all
```

### 4. 构建并部署游戏服

```powershell
# 全量构建并部署全部服务（loginserver -> crossserver -> gameserver，自动清旧 lib）
.\deploy\deploy.ps1 -Env test -Action deploy -Service all -Mode full -CleanLib

# 日常增量部署 gameserver（只打内部 util/protocol/core jar + classes）
.\deploy\deploy.ps1 -Env test -Action deploy -Service gameserver -Mode inc

# 极速迭代部署 gameserver（跳过 Maven clean，直接压缩 target/classes，可选同步数表）
.\deploy\deploy.ps1 -Env test -Action deploy -Service gameserver -Mode fast -SyncConfig

# 先演练查看完整命令（不实际执行）
.\deploy\deploy.ps1 -Env test -Action deploy -Service gameserver -Mode inc -DryRun
```

### 5. 远程服务控制与回滚

```powershell
.\deploy\deploy.ps1 -Env test -Action status -Service all
.\deploy\deploy.ps1 -Env test -Action restart -Service gameserver
.\deploy\deploy.ps1 -Env test -Action logs -Service gameserver -Lines 200 -Follow
.\deploy\deploy.ps1 -Env test -Action list-backups -Service gameserver
.\deploy\deploy.ps1 -Env test -Action rollback -Service gameserver

# AI 只读日志排查（优先路由到 logserver；无独立日志服时自动回退至对应服务节点）
.\deploy\deploy.ps1 -Env test -Action log-query -Pattern "ERROR|Exception" -Lines 80

# 生产环境写操作必须由人工在交互式终端显式传 -ConfirmProdWrite 并输入环境名与 rw 私钥 passphrase
# .\deploy\deploy.ps1 -Env prod-s1 -Action deploy -Service gameserver -Node game-1 -Mode inc -ConfirmProdWrite
```

### 6. 运行时性能采样与压测闭环（仅非生产环境）

```powershell
# 独立抓取 30s JFR + CPU-Time + 虚拟线程快照 + GC 统计，并自动拉取摘要到本地
.\deploy\deploy.ps1 -Env test -Action profile -Service gameserver -Duration 30 -Tag baseline

# 即时查看虚拟线程堆栈聚合 / 堆类直方图
.\deploy\deploy.ps1 -Env test -Action vthreads -Service gameserver
.\deploy\deploy.ps1 -Env test -Action heap-histo -Service gameserver

# 自动化阶梯探顶（由独立压测机 192.168.109.129 递增施压，寻找吞吐/P99 拐点）
.\deploy\run-stepload.ps1 -Env test -Tag mix_knee -BotSteps @(20, 50, 100) -DurationMinutes 1 -WarmupSeconds 12 -ProfileDurationSeconds 20

# 标准化压测 + 并发采样（默认 -SendIntervalMs 0 无全局限速、固定 -BotIdStart 与 -Seed、自动剔除预热期并计算 cpuMsPerRequest）
.\deploy\run-loadtest.ps1 -Env test -Tag baseline_aa1 -BotCount 30 -BotIdStart 90000000 -Seed 20261217 -DurationMinutes 2 -WarmupSeconds 45 -ProfileDurationSeconds 45

# A/A 噪声标定与基线 vs 复测规则化对比裁决（自动输出 KEEP / NEED_STAGE2_CONFIRM / NEUTRAL / REVERT / INVALID）
.\deploy\compare-perf.ps1 -Mode calibrate -Reports @("<aa1>/perf-report.json", "<aa2>/perf-report.json") -PrimaryMetric cpuMsPerRequest -OutJson "<loop>/noise.json"
.\deploy\compare-perf.ps1 -Mode verdict -BaselineReport "<aa1>/perf-report.json" -CandidateReports @("<iter1>/perf-report.json") -NoiseFile "<loop>/noise.json" -PrimaryMetric cpuMsPerRequest -OutJson "<loop>/verdict.json"
```

更多细节请参阅 [docs/directory-spec.md](docs/directory-spec.md) 与 [docs/deploy-guide.md](docs/deploy-guide.md)。
