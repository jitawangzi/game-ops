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
