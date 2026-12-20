# 多环境 × 多节点拓扑与生产只读/读写物理隔离配置指南

本指南说明如何在实际运维中落地：
1. **RO/RW 双账号 + 双密钥物理隔离**（AI 随时免密查日志/状态，但操作系统底层拒绝任何写操作）
2. **Windows `~/.ssh/config` 统一管理逻辑别名**（真实 IP、端口、跳板机均不进 Git、不暴露给 AI）
3. **前期单机起步 → 后期同角色多台扩容**（登录服 / 游戏服 / 跨服 / 日志服 / 压测服）
4. **未来接入公司跳板机的预留方案**

---

## 一、Linux 线上服务器：创建只读诊断账号 `ops_ro`

在每台线上业务服及日志服上用 `root` 执行一次：

```bash
# 1. 创建无 sudo 权限的只读用户
useradd -m -s /bin/bash ops_ro
mkdir -p /home/ops_ro/.ssh
chmod 700 /home/ops_ro/.ssh
chown -R ops_ro:ops_ro /home/ops_ro/.ssh

# 2. 仅授予日志目录的“只读 + 目录遍历”权限（假设业务进程以 server 用户运行）
#    -m 对已有文件生效，-d 对未来新滚动生成的日志文件自动生效
setfacl -m u:ops_ro:x /server /server/game
setfacl -R -m u:ops_ro:rX /server/game/gameserver/logs
setfacl -R -d -m u:ops_ro:rX /server/game/gameserver/logs

# 如果是 loginserver / crossserver 所在机器，按需授权对应日志目录：
# setfacl -R -m u:ops_ro:rX /server/game/loginserver/logs
# setfacl -R -d -m u:ops_ro:rX /server/game/loginserver/logs
# setfacl -R -m u:ops_ro:rX /server/game/crossserver/logs
# setfacl -R -d -m u:ops_ro:rX /server/game/crossserver/logs

# 如果是独立日志服，直接对日志根目录授只读 ACL：
# setfacl -R -m u:ops_ro:rX /data/game-logs
# setfacl -R -d -m u:ops_ro:rX /data/game-logs
```

效果：
- `ops_ro` 无法修改 `/server/game` 下的 jar、配置与脚本；
- Linux 内核天然禁止非 `root` 用户向 `server` 用户的进程发送信号，`ops_ro` 无法 `kill` 或重启游戏服；
- `ops_ro` 可正常执行 `find`/`grep`/`tail`/`ps`/`ss`/`df`/`free`，完全满足 AI 巡检与排查 Bug 需求。

---

## 二、Windows 本机：生成 RO/RW 两套独立 SSH 密钥

```powershell
# 1. AI 专用【只读密钥】：无 passphrase（-N '""'），用于免密查状态/查日志
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\id_ed25519_prod_ro" -N '""' -C "ai-prod-readonly"

# 2. 人工发版专用【读写密钥】：务必设置强 passphrase！
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\id_ed25519_prod_rw" -C "human-prod-deploy"
```

公钥分发：
- `id_ed25519_prod_ro.pub` → 线上各台服务器的 `/home/ops_ro/.ssh/authorized_keys`
- `id_ed25519_prod_rw.pub` → 线上业务服的 `/home/server/.ssh/authorized_keys`（**独立日志服不需要放 rw 公钥**）

> **重要防坑**：**切勿把 `id_ed25519_prod_rw` 常驻加入 Windows `ssh-agent`！** 否则解锁后的私钥驻留内存，AI 也能免密借用。如果临时 `ssh-add` 过，发版完请立刻执行 `ssh-add -D`。

---

## 三、Windows 本机：`~/.ssh/config` 别名模板

在 `C:\Users\<你的用户名>\.ssh\config` 中维护真实 IP、端口和私钥：

```sshconfig
# ===== 内网测试服 =====
Host test
    HostName 192.168.109.128
    User server
    Port 22
    IdentityFile ~/.ssh/id_ed25519_test
    IdentitiesOnly yes

# ===== 线上正式 1 服：只读通道（AI 可免密调用）=====
Host prod-s1-login-ro
    HostName <LOGIN_IP>
    User ops_ro
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_ro
    IdentitiesOnly yes

Host prod-s1-game1-ro
    HostName <GAME1_IP>
    User ops_ro
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_ro
    IdentitiesOnly yes

Host prod-s1-cross-ro
    HostName <CROSS_IP>
    User ops_ro
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_ro
    IdentitiesOnly yes

Host prod-s1-log-ro
    HostName <LOGSERVER_IP>
    User ops_ro
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_ro
    IdentitiesOnly yes

# ===== 线上正式 1 服：读写发布通道（带 passphrase，仅人工使用）=====
Host prod-s1-login-rw
    HostName <LOGIN_IP>
    User server
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_rw
    IdentitiesOnly yes

Host prod-s1-game1-rw
    HostName <GAME1_IP>
    User server
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_rw
    IdentitiesOnly yes

Host prod-s1-cross-rw
    HostName <CROSS_IP>
    User server
    Port 2222
    IdentityFile ~/.ssh/id_ed25519_prod_rw
    IdentitiesOnly yes
```

然后在 `ops/deploy/envs/` 下复制 [prod.psd1.example](../deploy/envs/prod.psd1.example) 为 `prod-s1.psd1`（如果连别名清单也不想进 Git，可命名为 `prod-s1.local.psd1`，已被 `.gitignore` 忽略，脚本同样支持独立加载）。

---

## 四、常用命令速查（单机与多节点）

```powershell
# 查看所有环境与节点
.\deploy\deploy.ps1 -Action list-envs

# AI 排查 Bug：优先连日志服（RO 通道，无独立日志服时自动回退至对应服务机）
.\deploy\deploy.ps1 -Env prod-s1 -Action log-query -Pattern "ERROR|Exception" -Lines 80
.\deploy\deploy.ps1 -Env prod-s1 -Action log-query -LogFile "game-*.log" -Pattern "playerId=12345"

# AI 预览生产发版命令（DryRun）
.\deploy\deploy.ps1 -Env prod-s1 -Action deploy -Service gameserver -Node game-1 -Mode inc -DryRun

# 人工在本地交互式终端执行真实生产发版（须显式传 -ConfirmProdWrite，随后输入环境名与 rw 私钥 passphrase）
.\deploy\deploy.ps1 -Env prod-s1 -Action deploy -Service gameserver -Node game-1 -Mode inc -ConfirmProdWrite

# 后期某角色扩容为多台后（例如 game-1, game-2）：
# - 只读 status/health/log-query 不传 -Node 默认巡检全部节点
# - 写操作 deploy/restart/rollback 不传 -Node 会被硬拦截，必须显式传 -Node game-1 或 -Node all
.\deploy\deploy.ps1 -Env prod-s1 -Action status -Service gameserver
.\deploy\deploy.ps1 -Env prod-s1 -Action deploy -Service gameserver -Node game-2 -Mode inc -ConfirmProdWrite
```

---

## 五、后续接入公司跳板机的预留方案

当前不需要跳板机；未来公司确定跳板机形态后，按下面顺序适配即可：

1. **标准 OpenSSH 堡垒机（推荐，零代码改动）**：直接在本机 `~/.ssh/config` 对应 `Host` 下加 `ProxyJump bastion` 或 `ProxyCommand ...`；`DeployCommon.psm1` 在别名模式下不会覆盖 `User`/`Port`，完全原生透传。
2. **需要按环境/节点显式指定跳板参数**：在 `*.psd1` 的顶层或单个节点 hashtable 中直接填写 `ProxyJump = 'bastion-alias'` 或 `SshOptions = @('-o', 'ProxyCommand=...')`，`Build-SshTransportArgs` 会自动附加给 `ssh` 与 `scp`。
3. **非 OpenSSH 私有堡垒机（如 Web/API 工单式发布平台）**：仅需替换 `DeployCommon.psm1` 内的 `Invoke-RemoteSsh` / `Invoke-RemoteScp` 传输层函数，上层 `deploy.ps1` 的环境/角色/节点路由与安全门禁无需改动。
