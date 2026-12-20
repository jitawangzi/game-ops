@{
    # ==========================================================================
    # test 环境部署目标配置 (Windows -> Linux server@test)
    # 个人本机路径差异可新建 test.local.psd1 覆盖（已被 .gitignore 忽略）
    # ==========================================================================
    EnvName          = 'test'
    DisplayName      = '内网测试服'
    Aliases          = @('测试服', '内网测试服', '128')
    IsProduction     = $false

    # 单机测试环境节点拓扑（login/game/cross 合署在 server@test，loadgen 独立在 129）
    # 后续若拆分为多台测试机，只需把对应角色改为独立 SSH 别名或 @{ Id=...; SshHost=... } 数组
    Nodes = @{
        loginserver = @{ Id = 'login-1'; SshHost = 'test'; SshUser = 'server'; SshPort = 22 }
        gameserver  = @{ Id = 'game-1';  SshHost = 'test'; SshUser = 'server'; SshPort = 22 }
        crossserver = @{ Id = 'cross-1'; SshHost = 'test'; SshUser = 'server'; SshPort = 22 }
        logserver   = @{
            Id              = 'log-1'
            SshHost         = '192.168.109.130'
            SshUser         = 'server'
            SshPort         = 22
            RemoteBaseDir   = '/server'
            VictoriaLogsUrl = 'http://192.168.109.130:9428'
        }
        loadgen     = @{
            Id            = 'loadgen-1'
            SshHost       = '192.168.109.129'
            SshUser       = 'server'
            SshPort       = 22
            RemoteBaseDir = '/server/stress'
            JavaHome      = '/server/jdk25'
            MaxHeapMb     = 1280
        }
    }

    # SSH 连接配置（基于 OpenSSH 免密登录，严禁写入明文密码）
    SshUser          = 'server'
    SshHost          = 'test'
    SshPort          = 22

    # Linux 端目录规范
    RemoteBaseDir    = '/server'
    RemoteOpsRoot    = '/server/ops'
    RemotePackageDir = '/server/packages'
    RemoteAgentDir   = '/server/game/agent'

    # Windows 本机构建环境（GameRepoPath 留空时自动识别上级 server 仓库或 workspace 环境变量）
    GameRepoPath     = ''
    MetaFolderPath   = 'D:\work-all\game\configs\Server'
    JavaHome         = 'D:\Java\jdk-25.0.5.0.2'
    MavenBin         = 'D:\maven\bin\mvn.cmd'
    SevenZipBin      = 'C:\Program Files\7-Zip\7z.exe'

    # 默认全服部署顺序
    DefaultServices     = @('loginserver', 'crossserver', 'gameserver')

    # 压测入口配置（仅供非生产环境 run-loadtest.ps1 / run-stepload.ps1 使用）
    LoginServerUrl      = 'http://192.168.109.128:9390'
    DefaultGameServerId = 'game_test'
    GmConsoleUrl        = 'http://192.168.109.128:18080'

    # 独立 Linux 压测客户端配置 (192.168.109.129 / loadgen)
    LoadGenSshUser      = 'server'
    LoadGenSshHost      = '192.168.109.129'
    LoadGenSshPort      = 22
    LoadGenRemoteDir    = '/server/stress'
    LoadGenJavaHome     = '/server/jdk25'
    LoadGenMaxHeapMb    = 1280
}
