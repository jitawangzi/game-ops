# Windows -> Linux 打包、部署与运维操作指南

## 一、配置分层与多环境扩展

### 1.1 Linux 端配置加载优先级（后者覆盖前者）

1. `config/common/base.conf` — 公共目录与中间件默认路径
2. `config/common/jvm.conf` — JDK 21/25 共享 JVM 参数与可选开关
3. `config/envs/<ENV>/env.conf` — 环境拓扑（Apollo/MySQL/Redis/ZK 地址、节点 ID、内存配额、运行模式）
4. `config/envs/<ENV>/secrets.conf` — **仅存在于目标服务器，不入 Git**，存放数据库/Redis 密码与 GM Token
5. `config/servers/<SERVICE>.conf` — 服务主类、端口、包名、清理目录
6. `config/envs/<ENV>/servers/<SERVICE>.conf` — 可选的单环境单服微调

### 1.2 新增一套环境（例如 `staging` 或 `prod`）

1. 复制 `config/envs/prod.example/` 为 `config/envs/<新环境>/`，修改 `env.conf`。
2. 复制 `deploy/envs/prod.psd1.example` 为 `deploy/envs/<新环境>.psd1`，填写 SSH 主机别名与路径。
3. 执行 `.\deploy\deploy.ps1 -Env <新环境> -Action sync-ops`。
4. 登录目标 Linux 服务器创建 `/server/ops/config/envs/<新环境>/secrets.conf` 并赋权 `chmod 600`。

> 若团队成员本机 Windows 路径不同（如源码不在 `D:\work-all\game\server`），可新建 `deploy/envs/test.local.psd1` 覆盖任意键值，该文件已被 `.gitignore` 忽略。

---

## 二、三种构建与部署模式

| 模式 (`-Mode`) | 构建行为 | 适用场景 | 是否自动 `--clean-lib` |
| :--- | :--- | :--- | :--- |
| `full` | `mvn clean install -DskipTests -Dgame.assembly.descriptor=package_full.xml` | 首次部署、POM 依赖变更、发布正式版 | 是（防止旧版本依赖 jar 残留） |
| `inc` | `mvn clean install -DskipTests -Dgame.assembly.descriptor=package.xml` | 日常代码迭代（仅打包 `util/protocol/core` jar + `classes`） | 否 |
| `fast` | 直接使用 7-Zip 压缩 `target/classes/*`（排除 `log4j2.xml`） | IDE 已编译完成，极速验证改动的测试迭代 | 否 |

常用组合参数：
- `-SyncOps`：部署前顺带把最新 `game-ops` 脚本与配置同步到目标机
- `-SyncConfig`：构建前自动将 `D:\work-all\game\configs\Server\output` 下的数表 Java 类与 XML 同步到源码工程
- `-GitPull`：构建前先在游戏代码仓库执行 `git pull`
- `-SkipBuild`：跳过本地打包，直接上传当前已生成的 `game.zip` / `login.zip`
- `-RunSql`：远程解压后自动通过 `execute_sql.sh` 幂等执行 `sql/update.sql`
- `-DryRun`：仅打印将要执行的全部本地与远程命令，不产生任何修改

---

## 三、Linux 端直接运维命令

登录目标服务器（`ssh server@test`）后可直接使用 `/server/bin/` 下的脚本（安装别名后可用 `sctl` / `mwctl` / `srel`）：

```bash
# 游戏服生命周期
/server/bin/serverctl.sh all status
/server/bin/serverctl.sh gameserver start
/server/bin/serverctl.sh gameserver startf          # 前台启动，便于实时排查启动问题
/server/bin/serverctl.sh gameserver stop
/server/bin/serverctl.sh gameserver restart
/server/bin/serverctl.sh gameserver health
/server/bin/serverctl.sh gameserver logs -n 200 --follow

# 中间件管理
/server/bin/middleware.sh all doctor                # 体检各中间件权限、配置与端口
/server/bin/middleware.sh all start                 # 按依赖顺序启动 mysql -> redis -> zk -> apollo -> zkui
/server/bin/middleware.sh all status
/server/bin/middleware.sh all stop                  # 逆序停止

# 备份、回滚与增量 SQL
/server/bin/backup.sh gameserver
/server/bin/restore.sh gameserver --list
/server/bin/restore.sh gameserver --start
/server/bin/execute_sql.sh gameserver --dry-run     # 预览待执行 SQL
/server/bin/execute_sql.sh gameserver               # 幂等执行并归档

# GM/程序内触发后台发布（避免阻塞调用进程）
/server/bin/release.sh gameserver --background

# 测试环境清档（生产环境自动硬拦截）
/server/bin/tools/clear_data.sh --env test --yes-wipe-all

# 热更新 Agent 部署（不进 lib/）
# Windows 侧执行: .\deploy\deploy.ps1 -Env test -Action deploy-agent
# 然后在对应 env.conf 中将 ENABLE_HOTUPDATE_AGENT="1"
```

---

## 四、关于 `game/tool/` 旧批处理脚本的衔接建议

1. 业务代码仓库内的 `D:\work-all\game\server\game\tool\copy.bat`、`protocol.bat` 等属于**研发期代码/协议生成工具**，继续留在源码仓库合理。
2. 面向 Linux 部署的 `upload*.bat`、`deploy_*.bat`、`全量部署game.bat`、`快速部署game.bat` 以及明文密码 `plink/pscp` 脚本，后续可逐步淘汰，统一使用本仓库的 `deploy\deploy.ps1` 与 `deploy\shortcuts\*.bat`。

---

## 五、Linux 新机首次部署避坑与实测校准清单

以下均为 `server@test`（Ubuntu 24.04 + JDK 25 + MySQL 8.0）实机联调验证过的必检项，均已固化到脚本或文档中：

1. **MySQL 大小写敏感 (`lower_case_table_names=1`)**：
   - 若从 Windows MySQL 导出 `apolloconfigdb` / `apolloportaldb` / `game` / `passport` 导入 Linux，表名均为小写，而 Apollo 2.0.1 JPA 按驼峰名（如 `ServerConfig`）查询。
   - Linux MySQL 8.0 **必须在 `--initialize` 初始化前**在 `/server/mysql/my.cnf` 中配置 `lower_case_table_names = 1` 与 `bind-address = 0.0.0.0`，并为 `root@'%'` 授权。
2. **Apollo 客户端本地缓存目录 `/opt/data`**：
   - 游戏服源码 `ApolloLoader` 在 Linux 下读取 `/opt/data/<appId>/config-cache/`，非 `root` 用户必须拥有 `/opt/data` 写权限（`init-host.sh` 已自动处理）。
3. **JDK 25 XML 属性数量限制 (`JAXP00010002`)**：
   - JDK 25 将 `jdk.xml.elementAttributeLimit` 默认阈值收紧至 200，导致加载 `GlobalConst.xml` 报错；`config/common/jvm.conf` 已内置 `-Djdk.xml.elementAttributeLimit=0 -Djdk.xml.entityExpansionLimit=0 -Djdk.xml.totalEntitySizeLimit=0 --enable-native-access=ALL-UNNAMED`。
4. **`game.zip` 排除 `log4j2.xml`**：
   - `game/package*.xml` 有意排除 `log4j2.xml` 以防止覆盖各环境日志配置；`config/servers/gameserver-log4j2.xml` 作为运维默认模板，`release.sh` 在首次部署时自动补齐，已有则不覆盖。
5. **Ubuntu 24.04 原生 Redis**：
   - 从 CentOS 7 拷贝的旧 `redis-server` 依赖 `libssl.so.10`，在 Ubuntu 24.04 上无法启动；测试环境直接安装系统原生 `redis-server`（停用 systemd 自启）并在 `config/envs/test/env.conf` 指向 `/usr/bin/redis-server`。
6. **ZooKeeper `game_test` 节点 IP 与 Apollo ZK 地址**：
   - Windows 客户端通过 `LoginServer` 获取 `GameServer` 地址，需确保 Linux ZooKeeper `/io.vertx/server/login/game/nodes/game_test` 中的 `ip` 字段为 Linux 局域网 IP（如 `192.168.109.128`），而非 `127.0.0.1`。
   - 单机测试环境仅运行 `zookeeper1 (2181)` 时，请确认 Apollo `common/default/zookeeper` 中的 `zookeeperHosts` 为 `test:2181`（不要残留未启动的 `2182/2183` 端口），避免 Vert.x 集群重连抖动。

---

## 六、Windows 联调验证（新玩家创角 + 登录 Linux 服务器）

在 `D:\work-all\game\server` 根目录下执行：

```powershell
# 创建新测试账号并完整走通 LoginServer(9390) -> GameServer(7011) 创角、登录与心跳
.\run_client.ps1 cn.game.simulation.test.ai.ClientRuntimeIdentityTest `
    -LoginUrl http://192.168.109.128:9390 `
    -GameId game_test `
    -TestAccount linux_smoke_001
```

同时可在浏览器直接访问：
- GM Web 控制台：`http://192.168.109.128:18080/gm-console`
- Apollo Portal：`http://192.168.109.128:8070`
- ZKUI：`http://192.168.109.128:9990`

---

## 六、JDK 25 运行时采样 (`profile.sh`) 与压测编排 (`run-loadtest.ps1`)

> **安全边界**：`profile.sh` 与 `run-loadtest.ps1` 默认**硬拦截生产环境（`prod`/`PRODUCTION`）**，仅供 `test` / 独立压测环境使用。

### 6.1 远程独立性能采样

基于目标机 JDK 25 原生 `jcmd` / `jfr view` / `Thread.dump_to_file -format=json`，零第三方 Agent 依赖，自动产出 `summary.json` 与 `SUMMARY.md`（包含 JEP 509 `cpu-time-hot-methods`、`hot-methods`、`allocation-by-class/site`、`contention-by-site`、`pinned-threads` 虚拟线程 Pinning、`gc-pauses`、堆类直方图及虚拟线程堆栈聚合）：

```powershell
# 采集 30 秒 JFR + 虚拟线程快照 + GC 日志切片并自动拉取摘要到本地
.\ops\deploy\deploy.ps1 -Env test -Action profile -Service gameserver -Duration 30 -Tag baseline

# 启用 JDK 25 JEP 520 精细方法计时过滤
.\ops\deploy\deploy.ps1 -Env test -Action profile -Service gameserver -Duration 30 -MethodTiming "cn.game.games.net.game.module.*" -Tag timing

# 同时拉回原始 recording.jfr 与 vthreads-end.json（便于 JMC 深度分析）
.\ops\deploy\deploy.ps1 -Env test -Action profile -Service gameserver -Duration 30 -PullJfr

# 即时诊断命令
.\ops\deploy\deploy.ps1 -Env test -Action vthreads -Service gameserver
.\ops\deploy\deploy.ps1 -Env test -Action heap-histo -Service gameserver
.\ops\deploy\deploy.ps1 -Env test -Action profile-list -Service gameserver
```

### 6.2 标准化远端压测 (`run-loadtest.ps1`) 与阶梯探顶 (`run-stepload.ps1`)

`ops/deploy/run-loadtest.ps1` 在 `test` 环境下默认选用 `-RunnerMode remote`：通过 SHA256 指纹增量同步第三方依赖 JAR 与编译 `classes` 至独立压测机 `192.168.109.129:/server/stress/runtime` 发起压测（如需 Windows 本机发压可显式传 `-RunnerMode local`）。预热完成后自动重置 `192.168.109.128:18080/gm-console/api/ops/perf/reset` 遥测窗口并并发执行 `profile.sh capture`，结束后自动汇总客户端 CSV、服务端 JFR 与云 DB/Redis 客户端侧 I/O 放大指标为 `perf-report.json` 与 `PERF_REPORT.md`：

```powershell
# 0. 自动化阶梯探顶（寻找容量拐点 Knee Point，输出 STEPLOAD_REPORT.md）
.\ops\deploy\run-stepload.ps1 -Env test -Tag mix_knee -BotSteps @(20, 50, 100) -DurationMinutes 1 -WarmupSeconds 12 -ProfileDurationSeconds 20

# 1. 基线压测（默认 129 远端发压，20 机器人混压 1 分钟，预热 15s 后采样 gameserver 25s）
.\ops\deploy\run-loadtest.ps1 -Env test -Tag baseline -BotCount 20 -DurationMinutes 1 -WarmupSeconds 15 -ProfileDurationSeconds 25

# 2. 定向单协议/模块压测（通过 -ProtocolFilter 筛选 messages.csv，不改源码仓库）
.\ops\deploy\run-loadtest.ps1 -Env test -Tag shop_only -BotCount 30 -ProtocolFilter "Shop|PlayerHeartbeat" -DurationMinutes 1

# 3. 调优后复测并与基线自动对比
.\ops\deploy\run-loadtest.ps1 -Env test -Tag iter1 -BotCount 20 -DurationMinutes 1 -WarmupSeconds 15 -ProfileDurationSeconds 25 -BaselineReport "<baseline>/perf-report.json"
```
