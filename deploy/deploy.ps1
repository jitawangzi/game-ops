<#
.SYNOPSIS
    game-ops Windows -> Linux 统一构建、同步与多环境多节点部署 CLI

.DESCRIPTION
    基于原生 OpenSSH 实现：
    - 环境清单查询 (list-envs)，避免猜测环境名
    - 按角色 (loginserver / gameserver / crossserver / logserver / loadgen / middleware) 与读写通道 (RO/RW) 自动路由
    - 运维脚本同步（自动 CRLF->LF、chmod +x、宿主机目录初始化）
    - 本地 Maven/7z 构建（full 全量 / inc 增量 / fast 快速）
    - 远程发布流水线（上传 -> 校验 -> 备份 -> 停服 -> 解压 -> SQL 迁移 -> 启动验活）
    - 远程游戏服与中间件启停、只读日志查询 (log-query)、回滚与环境体检 (doctor)
    - 生产环境硬拦截：禁止非交互式写操作，仅允许只读检查与 -DryRun 预览；人工写操作须显式传 -ConfirmProdWrite 并在终端确认

.EXAMPLE
    .\deploy\deploy.ps1 -Action list-envs
    .\deploy\deploy.ps1 -Env test -Action doctor
    .\deploy\deploy.ps1 -Env test -Action sync-ops
    .\deploy\deploy.ps1 -Env test -Action deploy -Service gameserver -Mode inc
    .\deploy\deploy.ps1 -Env prod-s1 -Action log-query -Pattern "ERROR" -Lines 80
    .\deploy\deploy.ps1 -Env prod-s1 -Action deploy -Service gameserver -Node game-1 -Mode inc -DryRun

.NOTES
    @author shuyongqiang
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet(
        'list-envs',
        'doctor', 'sync-ops', 'build', 'deploy',
        'start', 'stop', 'restart', 'status', 'health', 'logs', 'log-query',
        'vector-start', 'vector-stop', 'vector-restart', 'vector-status', 'vlogs-status',
        'rollback', 'list-backups', 'deploy-agent',
        'profile', 'vthreads', 'heap-histo', 'profile-list',
        'mw-start', 'mw-stop', 'mw-restart', 'mw-status', 'mw-doctor'
    )]
    [string]$Action,

    # 不设默认值：除 list-envs 外必须显式传入，防止误操作默认环境
    [string]$Env = '',

    [string]$Service = 'gameserver',

    # 可选节点 ID、逗号分隔多 ID 或 all（多节点写操作必填）
    [string]$Node = '',

    # 可选节点角色（用于 doctor / sync-ops 指定目标角色）
    [ValidateSet('', 'all', 'loginserver', 'gameserver', 'crossserver', 'logserver', 'loadgen', 'middleware')]
    [string]$Role = '',

    [ValidateSet('full', 'inc', 'fast')]
    [string]$Mode = 'inc',

    [ValidateSet('all', 'mysql', 'redis', 'zookeeper', 'zk', 'apollo', 'zkui')]
    [string]$Component = 'all',

    [switch]$SyncOps,
    [switch]$SyncConfig,
    [switch]$SyncLog4j2,
    [switch]$GitPull,
    [switch]$SkipBuild,
    [switch]$CleanLib,
    [switch]$RunSql,
    [switch]$NoBackup,
    [switch]$SkipStart,
    [switch]$ForceStop,
    [int]$Lines = 100,
    [switch]$Follow,
    [string]$Pattern = '',
    [string]$LogFile = '',
    [int]$ContextLines = 2,
    [int]$MaxMatches = 100,
    [string]$BackupFile = '',
    [int]$Duration = 30,
    [ValidateSet('profile', 'default')]
    [string]$ProfileSettings = 'profile',
    [string]$Tag = '',
    [string]$MethodTiming = '',
    [string]$OutDir = '',
    [switch]$PullJfr,
    [switch]$NoCpuTime,
    [switch]$ConfirmProdWrite,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$OpsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $PSScriptRoot 'lib\DeployCommon.psm1') -Force

if ($Action -eq 'list-envs') {
    $envs = Get-DeployEnvList -OpsRoot $OpsRoot
    if ($envs.Count -eq 0) {
        Write-OpsLog -Level 'WARN' -Message "未在 $OpsRoot\deploy\envs 下找到任何环境配置（*.psd1）"
        exit 0
    }
    Write-OpsLog -Level 'STEP' -Message "========== 可用环境清单 ($($envs.Count)) =========="
    foreach ($e in $envs) {
        $tagLabel = if ($e.IsProduction) { 'PRODUCTION' } else { 'NON-PROD' }
        $aliasText = if ($e.Aliases.Count -gt 0) { " | 别名: $($e.Aliases -join ', ')" } else { '' }
        Write-Host ("- {0} [{1}] ({2}, {3}){4}" -f $e.EnvName, $e.DisplayName, $tagLabel, $e.SourceType, $aliasText) -ForegroundColor Cyan
        if ($e.Roles.Count -eq 0) {
            Write-Host "    (未配置任何节点)" -ForegroundColor DarkGray
        } else {
            foreach ($rk in $e.Roles.Keys) {
                $nodeList = @($e.Roles[$rk]) -join ', '
                Write-Host ("    {0,-12}: {1}" -f $rk, $nodeList) -ForegroundColor Gray
            }
        }
    }
    exit 0
}

if ([string]::IsNullOrWhiteSpace($Env)) {
    throw "必须显式指定 -Env（禁止默认猜测环境）。请先运行: .\deploy\deploy.ps1 -Action list-envs"
}

$profile = Get-DeployProfile -OpsRoot $OpsRoot -EnvName $Env
$remoteOps = $profile.RemoteOpsRoot
$remoteBin = "$remoteOps/bin"

function Get-TargetServiceList {
    param([string]$Svc)
    $norm = Resolve-NormalizedService -Service $Svc
    if ($norm -eq 'all') {
        return [string[]]$profile.DefaultServices
    }
    return @($norm)
}

function Get-TargetRoleList {
    param(
        [string]$RequestedRole,
        [string[]]$DefaultRoles
    )
    if ([string]::IsNullOrWhiteSpace($RequestedRole) -or $RequestedRole -ieq 'all') {
        return $DefaultRoles
    }
    return @($RequestedRole.ToLowerInvariant())
}

function Get-MiddlewareTargetNodes {
    param(
        [ValidateSet('ro', 'rw')][string]$Access,
        [switch]$AllowImplicitMulti
    )
    $mwNodes = Resolve-NodeProfiles -Profile $profile -Role 'middleware' -Access $Access -Node $Node -AllowImplicitMulti:$AllowImplicitMulti
    if ($mwNodes.Count -gt 0) {
        return ,@($mwNodes)
    }
    $fallbackNodes = Resolve-NodeProfiles -Profile $profile -Role 'gameserver' -Access $Access -Node $Node -AllowImplicitMulti:$AllowImplicitMulti
    if ($fallbackNodes.Count -eq 0) {
        throw "环境 [$Env] 未配置 middleware 或 gameserver 节点，无法执行中间件操作"
    }
    return ,@($fallbackNodes)
}

function Get-LogQueryTargetNodes {
    $logNodes = Resolve-NodeProfiles -Profile $profile -Role 'logserver' -Access 'ro' -Node $Node -AllowImplicitMulti
    if ($logNodes.Count -gt 0) {
        return ,@($logNodes)
    }
    $normSvc = Resolve-NormalizedService -Service $Service
    if ($normSvc -eq 'all') { $normSvc = 'gameserver' }
    Write-OpsLog -Level 'INFO' -Message "环境 [$Env] 未配置独立 logserver，回退至 [$normSvc] 节点只读查询日志"
    $svcNodes = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'ro' -Node $Node -AllowImplicitMulti
    foreach ($np in $svcNodes) {
        if (-not $np.ContainsKey('LogRoot') -or [string]::IsNullOrWhiteSpace([string]$np['LogRoot'])) {
            $np['LogRoot'] = "$($np['RemoteBaseDir'])/game/$normSvc/logs"
        }
    }
    return ,@($svcNodes)
}

function Format-NodeBanner {
    param([hashtable]$NodeProfile)
    $covered = if ($NodeProfile.ContainsKey('CoveredRoles') -and $NodeProfile['CoveredRoles']) {
        (@($NodeProfile['CoveredRoles']) -join '+')
    } else {
        $NodeProfile['NodeRole']
    }
    return "$($NodeProfile['NodeId']) [$covered] ($(Get-SshTarget -Profile $NodeProfile), $($NodeProfile['AccessMode']))"
}

function Get-SyncOpsTargetNodes {
    param([switch]$Quiet)
    $explicitRole = -not [string]::IsNullOrWhiteSpace($Role) -and ($Role -ine 'all')
    if ($explicitRole) {
        return ,@(Get-UniqueNodeProfiles -Profile $profile -Roles @($Role.ToLowerInvariant()) -Access 'rw' -Node $Node -AllowImplicitMulti:$false)
    }

    $roles = @('loginserver', 'gameserver', 'crossserver')
    $rawLogNodes = Get-RawNodeList -Profile $profile -Role 'logserver'
    if ($rawLogNodes.Count -gt 0) {
        $hasWritableLogServer = $true
        if ($profile.IsProduction) {
            $hasWritableLogServer = $false
            foreach ($ln in $rawLogNodes) {
                $hasRw = ($ln.ContainsKey('SshHostRw') -and -not [string]::IsNullOrWhiteSpace([string]$ln['SshHostRw'])) -or
                         ($ln.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$ln['SshHost']))
                if ($hasRw) { $hasWritableLogServer = $true; break }
            }
        }
        if ($hasWritableLogServer) {
            $roles += 'logserver'
        } elseif (-not $Quiet) {
            Write-OpsLog -Level 'INFO' -Message "环境 [$Env] 的 logserver 仅配置只读通道 (SshHostRo)，默认 sync-ops 已自动跳过"
        }
    }

    return ,@(Get-UniqueNodeProfiles -Profile $profile -Roles $roles -Access 'rw' -Node $Node -AllowImplicitMulti)
}

function Resolve-ActionTargetPreview {
    switch ($Action) {
        'sync-ops' {
            return ,@(Get-SyncOpsTargetNodes -Quiet)
        }
        'deploy-agent' {
            $normSvc = Resolve-NormalizedService -Service $Service
            if ($normSvc -eq 'all') { throw "deploy-agent 请指定单个服务名（gameserver|crossserver|loginserver）" }
            return ,@(Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node)
        }
        'deploy' {
            $services = Get-TargetServiceList -Svc $Service
            $allTargets = @()
            foreach ($svc in $services) {
                $allTargets += Resolve-NodeProfiles -Profile $profile -Role $svc -Access 'rw' -Node $Node
            }
            return ,@($allTargets)
        }
        { $_ -in @('start', 'stop', 'restart') } {
            $services = Get-TargetServiceList -Svc $Service
            $allTargets = @()
            foreach ($svc in $services) {
                $allTargets += Resolve-NodeProfiles -Profile $profile -Role $svc -Access 'rw' -Node $Node
            }
            return ,@($allTargets)
        }
        { $_ -in @('vector-start', 'vector-stop', 'vector-restart') } {
            $roles = Get-TargetRoleList -RequestedRole $Role -DefaultRoles @('loginserver', 'gameserver', 'crossserver')
            $allowMulti = [string]::IsNullOrWhiteSpace($Role) -or ($Role -ieq 'all')
            return ,@(Get-UniqueNodeProfiles -Profile $profile -Roles $roles -Access 'rw' -Node $Node -AllowImplicitMulti:$allowMulti)
        }
        'rollback' {
            $normSvc = Resolve-NormalizedService -Service $Service
            if ($normSvc -eq 'all') { throw "rollback 请指定单个服务名（gameserver|crossserver|loginserver）" }
            return ,@(Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node)
        }
        { $_ -in @('mw-start', 'mw-stop', 'mw-restart') } {
            return ,@(Get-MiddlewareTargetNodes -Access 'rw')
        }
        default {
            return ,@(@())
        }
    }
}

# 生产环境安全拦截：禁止对生产执行压测/高开销采样；禁止非交互式写操作
$useInteractiveSsh = $false
$writeActions = @('sync-ops', 'deploy', 'deploy-agent', 'start', 'stop', 'restart', 'rollback', 'mw-start', 'mw-stop', 'mw-restart', 'vector-start', 'vector-stop', 'vector-restart')
if ($profile.IsProduction -and -not $DryRun) {
    if ($Action -in @('profile', 'vthreads', 'heap-histo')) {
        throw "安全拦截：禁止通过自动化 deploy.ps1 对生产环境 [$Env] 执行 [$Action] 性能采样"
    }
    if ($Action -in $writeActions) {
        if (-not $ConfirmProdWrite -or -not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
            throw "安全拦截：生产环境 [$Env] 禁止非人工交互执行写操作 [$Action]。请先加 -DryRun 预览命令，并由人工在交互式终端携带 -ConfirmProdWrite 执行。"
        }
        $previewTargets = Resolve-ActionTargetPreview
        Write-OpsLog -Level 'WARN' -Message "即将对生产环境 [$Env] 执行写操作 [$Action]："
        foreach ($pt in $previewTargets) {
            Write-Host "  -> $(Format-NodeBanner -NodeProfile $pt)" -ForegroundColor Yellow
        }
        $answer = Read-Host "请输入环境名 '$Env' 确认继续"
        if ($answer -ne $Env) {
            Write-OpsLog -Level 'WARN' -Message "已取消操作"
            exit 1
        }
        # 人工确认后允许 OpenSSH 交互输入高权限 rw 私钥 passphrase
        $useInteractiveSsh = $true
    }
}

switch ($Action) {
    'doctor' {
        Write-OpsLog -Level 'STEP' -Message "========== 本地环境体检 (Env=$Env) =========="
        Write-OpsLog -Level 'INFO' -Message "OpsRoot        : $OpsRoot"
        Write-OpsLog -Level 'INFO' -Message "GameRepoPath   : $($profile.GameRepoPath) (Exists=$(Test-Path $profile.GameRepoPath))"
        Write-OpsLog -Level 'INFO' -Message "MetaFolderPath : $($profile.MetaFolderPath) (Exists=$(Test-Path $profile.MetaFolderPath))"
        Write-OpsLog -Level 'INFO' -Message "JavaHome       : $($profile.JavaHome) (Exists=$(Test-Path (Join-Path $profile.JavaHome 'bin\java.exe')))"
        Write-OpsLog -Level 'INFO' -Message "MavenBin       : $($profile.MavenBin) (Exists=$(Test-Path $profile.MavenBin))"
        $null = Test-Log4j2ConfigSync -OpsRoot $OpsRoot -GameRepoPath $profile.GameRepoPath -VerboseMatch
        foreach ($cmd in @('ssh', 'scp', 'tar', 'git')) {
            $found = Get-Command $cmd -ErrorAction SilentlyContinue
            if ($found) {
                Write-OpsLog -Level 'INFO' -Message ("  {0,-8}: {1}" -f $cmd, $found.Source)
            } else {
                Write-OpsLog -Level 'WARN' -Message ("  {0,-8}: MISSING" -f $cmd)
            }
        }

        $roles = Get-TargetRoleList -RequestedRole $Role -DefaultRoles @('loginserver', 'gameserver', 'crossserver', 'logserver', 'loadgen', 'middleware')
        $targets = Get-UniqueNodeProfiles -Profile $profile -Roles $roles -Access 'ro' -Node $Node -AllowImplicitMulti
        if ($targets.Count -eq 0) {
            throw "环境 [$Env] 未找到任何可体检的目标节点"
        }

        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $covered = @($np['CoveredRoles'])
            $isBizHost = [bool]($covered | Where-Object { $_ -in @('loginserver', 'gameserver', 'crossserver', 'middleware') })
            Write-OpsLog -Level 'STEP' -Message "========== 远程宿主机体检: $(Format-NodeBanner -NodeProfile $np) =========="
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            if ($isBizHost) {
                $qBaseDir = ConvertTo-BashSingleQuoted -Value ([string]$np['RemoteBaseDir'])
                $qMw = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/middleware.sh"
                $qSvc = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/serverctl.sh"
                $qWarnOps = ConvertTo-BashSingleQuoted -Value "[WARN] 远程尚未同步 game-ops ($($np['RemoteOpsRoot'])) 或当前账号无执行权限"
                $remoteCheck = "printf 'Host: %s | User: %s | Kernel: %s\n' `$(hostname) `$(id -un) `$(uname -r); df -h $qBaseDir 2>/dev/null || df -h /; if [ -x $qMw ]; then $qMw all doctor --env $qEnv || true; $qSvc all status --env $qEnv || true; else echo $qWarnOps; fi"
            } else {
                $checkDir = if ($np.ContainsKey('LogRoot') -and $np['LogRoot']) { [string]$np['LogRoot'] } else { [string]$np['RemoteBaseDir'] }
                $qCheckDir = ConvertTo-BashSingleQuoted -Value $checkDir
                $qWarnDir = ConvertTo-BashSingleQuoted -Value "[WARN] 目录不存在或无访问权限: $checkDir"
                $remoteCheck = "printf 'Host: %s | User: %s | Kernel: %s\n' `$(hostname) `$(id -un) `$(uname -r); df -h $qCheckDir 2>/dev/null || df -h /; ls -ld $qCheckDir 2>/dev/null || echo $qWarnDir"
            }
            Invoke-RemoteSsh -Profile $np -Command $remoteCheck -DryRun:$DryRun -AllowFailure
        }
    }

    'sync-ops' {
        $null = Test-Log4j2ConfigSync -OpsRoot $OpsRoot -GameRepoPath $profile.GameRepoPath
        $targets = Get-SyncOpsTargetNodes
        if ($targets.Count -eq 0) {
            throw "环境 [$Env] 未找到任何可同步的目标节点"
        }
        foreach ($np in $targets) {
            Write-OpsLog -Level 'STEP' -Message "同步至节点: $(Format-NodeBanner -NodeProfile $np)"
            Sync-OpsToRemote -OpsRoot $OpsRoot -Profile $np -Interactive:$useInteractiveSsh -DryRun:$DryRun
        }
    }

    'build' {
        $services = Get-TargetServiceList -Svc $Service
        Build-GameArtifacts -Profile $profile -Mode $Mode -Services $services -SyncConfig:$SyncConfig -GitPull:$GitPull -DryRun:$DryRun
    }

    'deploy-agent' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "deploy-agent 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $targets = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node
        if ($targets.Count -eq 0) {
            throw "环境 [$Env] 未配置角色 [$normSvc] 的目标节点"
        }

        $agentJar = Join-Path $profile.GameRepoPath 'hotupdate-agent\target\hotupdate-1.0.jar'
        if (-not $SkipBuild) {
            Write-OpsLog -Level 'STEP' -Message "编译 hotupdate-agent 模块..."
            if (-not $DryRun) {
                $mvn = $profile.MavenBin
                Push-Location $profile.GameRepoPath
                try {
                    & $mvn clean package -pl hotupdate-agent -DskipTests
                    if ($LASTEXITCODE -ne 0) { throw "hotupdate-agent 构建失败" }
                } finally { Pop-Location }
            }
        }
        foreach ($np in $targets) {
            Write-OpsLog -Level 'STEP' -Message "上传 hotupdate-1.0.jar -> $(Format-NodeBanner -NodeProfile $np)"
            $qAgentDir = ConvertTo-BashSingleQuoted -Value ([string]$np['RemoteAgentDir'])
            Invoke-RemoteSsh -Profile $np -Command "mkdir -p $qAgentDir" -Interactive:$useInteractiveSsh -DryRun:$DryRun
            Invoke-RemoteScp -Profile $np -LocalPath $agentJar -RemotePath "$($np['RemoteAgentDir'])/hotupdate-1.0.jar" -Interactive:$useInteractiveSsh -DryRun:$DryRun
            Write-OpsLog -Level 'INFO' -Message "hotupdate-1.0.jar 已部署至 $($np['RemoteAgentDir'])/hotupdate-1.0.jar"
        }
    }

    'deploy' {
        $null = Test-Log4j2ConfigSync -OpsRoot $OpsRoot -GameRepoPath $profile.GameRepoPath
        $services = Get-TargetServiceList -Svc $Service

        # 提前解析所有目标节点（避免编完包才发现缺 -Node 或节点不存在）
        $serviceTargets = [ordered]@{}
        foreach ($svc in $services) {
            $nodes = Resolve-NodeProfiles -Profile $profile -Role $svc -Access 'rw' -Node $Node
            if ($nodes.Count -eq 0) {
                throw "环境 [$Env] 未配置服务 [$svc] 的目标节点"
            }
            $serviceTargets[$svc] = $nodes
        }

        if ($SyncOps) {
            $syncTargets = Get-UniqueNodeProfiles -Profile $profile -Roles $services -Access 'rw' -Node $Node -AllowImplicitMulti
            foreach ($np in $syncTargets) {
                Sync-OpsToRemote -OpsRoot $OpsRoot -Profile $np -Interactive:$useInteractiveSsh -DryRun:$DryRun
            }
        }

        if (-not $SkipBuild) {
            Build-GameArtifacts -Profile $profile -Mode $Mode -Services $services -SyncConfig:$SyncConfig -GitPull:$GitPull -DryRun:$DryRun
        } else {
            Write-OpsLog -Level 'INFO' -Message "已跳过本地构建 (-SkipBuild)，直接使用现有产物"
        }

        # full 模式默认清理 lib，避免旧版本依赖 jar 残留
        $effectiveCleanLib = $CleanLib -or ($Mode -eq 'full')

        foreach ($svc in $services) {
            $localPkg = Get-LocalArtifactPath -Profile $profile -Service $svc
            $pkgName = Split-Path -Leaf $localPkg

            foreach ($np in $serviceTargets[$svc]) {
                $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
                $remotePkgDir = "$($np['RemotePackageDir'])/$svc"
                $remotePkgPath = "$remotePkgDir/$pkgName"
                $qRemotePkgDir = ConvertTo-BashSingleQuoted -Value $remotePkgDir
                $qRemotePkgPath = ConvertTo-BashSingleQuoted -Value $remotePkgPath
                $qReleaseSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/release.sh"
                $qEnv = ConvertTo-BashSingleQuoted -Value $Env
                $qSvc = ConvertTo-BashSingleQuoted -Value $svc
                Write-OpsLog -Level 'STEP' -Message "========== 部署服务: $svc -> $(Format-NodeBanner -NodeProfile $np) (Mode=$Mode) =========="

                Invoke-RemoteSsh -Profile $np -Command "mkdir -p $qRemotePkgDir" -Interactive:$useInteractiveSsh -DryRun:$DryRun
                Invoke-RemoteScp -Profile $np -LocalPath $localPkg -RemotePath $remotePkgPath -Interactive:$useInteractiveSsh -DryRun:$DryRun

                $relFlags = @($qSvc, '--env', $qEnv, '--package', $qRemotePkgPath)
                if ($effectiveCleanLib) { $relFlags += '--clean-lib' }
                if ($RunSql)            { $relFlags += '--run-sql' }
                if ($NoBackup)          { $relFlags += '--no-backup' }
                if ($SkipStart)         { $relFlags += '--skip-start' }
                if ($ForceStop)         { $relFlags += '--force-stop' }
                if ($SyncLog4j2)        { $relFlags += '--sync-log4j2' }

                $cmd = "bash $qReleaseSh $($relFlags -join ' ')"
                Invoke-RemoteSsh -Profile $np -Command $cmd -Interactive:$useInteractiveSsh -DryRun:$DryRun
            }
        }

        Write-OpsLog -Level 'INFO' -Message "所有目标服务部署完成: $($services -join ', ')"
    }

    { $_ -in @('start', 'stop', 'restart') } {
        $services = Get-TargetServiceList -Svc $Service
        foreach ($svc in $services) {
            $targets = Resolve-NodeProfiles -Profile $profile -Role $svc -Access 'rw' -Node $Node
            if ($targets.Count -eq 0) {
                throw "环境 [$Env] 未配置服务 [$svc] 的目标节点"
            }
            foreach ($np in $targets) {
                $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
                $qServerCtl = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/serverctl.sh"
                $qSvc = ConvertTo-BashSingleQuoted -Value $svc
                $qEnv = ConvertTo-BashSingleQuoted -Value $Env
                $flags = @($qSvc, $Action, '--env', $qEnv)
                if ($ForceStop -and $Action -in @('stop', 'restart')) { $flags += '--force' }
                $cmd = "bash $qServerCtl $($flags -join ' ')"
                Write-OpsLog -Level 'STEP' -Message "执行 [$Action] $svc -> $(Format-NodeBanner -NodeProfile $np)"
                Invoke-RemoteSsh -Profile $np -Command $cmd -Interactive:$useInteractiveSsh -DryRun:$DryRun
            }
        }
    }

    { $_ -in @('status', 'health', 'logs') } {
        $services = Get-TargetServiceList -Svc $Service
        if ($Action -eq 'logs' -and $Follow -and $services.Count -gt 1) {
            throw "logs -Follow 请指定单个服务名（gameserver|crossserver|loginserver）"
        }
        foreach ($svc in $services) {
            $allowMulti = -not ($Action -eq 'logs' -and $Follow)
            $targets = Resolve-NodeProfiles -Profile $profile -Role $svc -Access 'ro' -Node $Node -AllowImplicitMulti:$allowMulti
            if ($targets.Count -eq 0) {
                throw "环境 [$Env] 未配置服务 [$svc] 的目标节点"
            }
            foreach ($np in $targets) {
                $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
                $qServerCtl = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/serverctl.sh"
                $qSvc = ConvertTo-BashSingleQuoted -Value $svc
                $qEnv = ConvertTo-BashSingleQuoted -Value $Env
                $flags = @($qSvc, $Action, '--env', $qEnv)
                if ($Action -eq 'logs') {
                    $flags += @('--lines', "$Lines")
                    if ($Follow) { $flags += '--follow' }
                }
                $cmd = "bash $qServerCtl $($flags -join ' ')"
                $allowFail = ($Action -eq 'status')
                Write-OpsLog -Level 'STEP' -Message "查询 [$Action] $svc -> $(Format-NodeBanner -NodeProfile $np)"
                Invoke-RemoteSsh -Profile $np -Command $cmd -DryRun:$DryRun -AllowFailure:$allowFail
            }
        }
    }

    { $_ -in @('vector-start', 'vector-stop', 'vector-restart', 'vector-status') } {
        $vecAction = $Action.Substring('vector-'.Length)
        $vecAccess = if ($vecAction -eq 'status') { 'ro' } else { 'rw' }
        $roles = Get-TargetRoleList -RequestedRole $Role -DefaultRoles @('loginserver', 'gameserver', 'crossserver')
        $allowMulti = ($vecAction -eq 'status') -or [string]::IsNullOrWhiteSpace($Role) -or ($Role -ieq 'all')
        $targets = Get-UniqueNodeProfiles -Profile $profile -Roles $roles -Access $vecAccess -Node $Node -AllowImplicitMulti:$allowMulti
        if ($targets.Count -eq 0) {
            throw "环境 [$Env] 未找到任何可操作 Vector 的目标节点"
        }
        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qVecCtl = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/vectorctl.sh"
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $cmd = "bash $qVecCtl $vecAction --env $qEnv"
            Write-OpsLog -Level 'STEP' -Message "执行 [vector-$vecAction] -> $(Format-NodeBanner -NodeProfile $np)"
            $allowFail = ($vecAction -eq 'status')
            Invoke-RemoteSsh -Profile $np -Command $cmd -Interactive:$useInteractiveSsh -DryRun:$DryRun -AllowFailure:$allowFail
        }
    }

    'vlogs-status' {
        $logNodes = Resolve-NodeProfiles -Profile $profile -Role 'logserver' -Access 'ro' -Node $Node -AllowImplicitMulti
        if ($logNodes.Count -eq 0) {
            throw "环境 [$Env] 未配置 logserver 节点"
        }
        foreach ($np in $logNodes) {
            $vlogsUrl = if ($np.ContainsKey('VictoriaLogsUrl') -and $np['VictoriaLogsUrl']) { [string]$np['VictoriaLogsUrl'] } else { '' }
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qVlogsSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/victorialogs.sh"
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $qWarn = ConvertTo-BashSingleQuoted -Value "[WARN] 未找到 $nodeRemoteBin/victorialogs.sh，请先执行 sync-ops"
            $cmd = "if [ -f $qVlogsSh ]; then rc=0; bash $qVlogsSh status --env $qEnv || rc=`$?; bash $qVlogsSh health --env $qEnv || rc=`$?; exit `$rc; else echo $qWarn; exit 1; fi"
            Write-OpsLog -Level 'STEP' -Message "查询 [vlogs-status] -> $(Format-NodeBanner -NodeProfile $np) $vlogsUrl"
            Invoke-RemoteSsh -Profile $np -Command $cmd -DryRun:$DryRun -AllowFailure
        }
    }

    'log-query' {
        if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
            if ($LogFile.StartsWith('/') -or $LogFile -match '\.\.' -or $LogFile -notmatch '^[A-Za-z0-9._/*-]+$') {
                throw "非法 -LogFile 参数 [$LogFile]：不允许绝对路径、'..' 或特殊字符，仅允许相对文件名/子路径通配符（如 error.log 或 system/app.jsonl）"
            }
        }
        $safeLines = [Math]::Max(1, [Math]::Min($Lines, 2000))
        $safeCtx = [Math]::Max(0, [Math]::Min($ContextLines, 20))
        $safeMax = [Math]::Max(1, [Math]::Min($MaxMatches, 2000))

        $targets = Get-LogQueryTargetNodes
        if ($targets.Count -eq 0) {
            throw "环境 [$Env] 未找到可用于日志查询的节点"
        }

        foreach ($np in $targets) {
            $logRoot = if ($np.ContainsKey('LogRoot') -and -not [string]::IsNullOrWhiteSpace([string]$np['LogRoot'])) {
                [string]$np['LogRoot']
            } else {
                "$($np['RemoteBaseDir'])/log"
            }
            $qRoot = ConvertTo-BashSingleQuoted -Value $logRoot
            $nameExpr = if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
                if ($LogFile.Contains('/')) {
                    $qPath = ConvertTo-BashSingleQuoted -Value "*/$LogFile"
                    "-path $qPath"
                } else {
                    $qName = ConvertTo-BashSingleQuoted -Value $LogFile
                    "-name $qName"
                }
            } else {
                "-name '*.log'"
            }

            $qWarnMissing = ConvertTo-BashSingleQuoted -Value "[WARN] 日志目录不存在: $logRoot"
            if (-not [string]::IsNullOrWhiteSpace($Pattern)) {
                $qPattern = ConvertTo-BashSingleQuoted -Value $Pattern
                $remoteCmd = "if [ ! -d $qRoot ]; then echo $qWarnMissing; exit 1; fi; find $qRoot -maxdepth 3 -type f $nameExpr -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 10 | cut -d' ' -f2- | xargs -r -d '\n' grep -n -E -H -C $safeCtx -- $qPattern 2>/dev/null | tail -n $safeMax"
            } else {
                $remoteCmd = "if [ ! -d $qRoot ]; then echo $qWarnMissing; exit 1; fi; find $qRoot -maxdepth 3 -type f $nameExpr -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2- | xargs -r -d '\n' tail -v -n $safeLines --"
            }

            Write-OpsLog -Level 'STEP' -Message "只读日志查询 -> $(Format-NodeBanner -NodeProfile $np) | Dir=$logRoot"
            Invoke-RemoteSsh -Profile $np -Command $remoteCmd -DryRun:$DryRun -AllowFailure
        }
    }

    'list-backups' {
        $services = Get-TargetServiceList -Svc $Service
        foreach ($svc in $services) {
            $targets = Resolve-NodeProfiles -Profile $profile -Role $svc -Access 'ro' -Node $Node -AllowImplicitMulti
            if ($targets.Count -eq 0) {
                throw "环境 [$Env] 未配置服务 [$svc] 的目标节点"
            }
            foreach ($np in $targets) {
                $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
                $qRestoreSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/restore.sh"
                $qSvc = ConvertTo-BashSingleQuoted -Value $svc
                $qEnv = ConvertTo-BashSingleQuoted -Value $Env
                Write-OpsLog -Level 'STEP' -Message "列出备份 [$svc] -> $(Format-NodeBanner -NodeProfile $np)"
                Invoke-RemoteSsh -Profile $np -Command "bash $qRestoreSh $qSvc --env $qEnv --list" -DryRun:$DryRun
            }
        }
    }

    'rollback' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "rollback 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $targets = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node
        if ($targets.Count -eq 0) {
            throw "环境 [$Env] 未配置服务 [$normSvc] 的目标节点"
        }
        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qRestoreSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/restore.sh"
            $qSvc = ConvertTo-BashSingleQuoted -Value $normSvc
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $flags = @($qSvc, '--env', $qEnv, '--yes', '--start')
            if (-not [string]::IsNullOrWhiteSpace($BackupFile)) {
                $qBackup = ConvertTo-BashSingleQuoted -Value $BackupFile
                $flags += @('--file', $qBackup)
            }
            Write-OpsLog -Level 'STEP' -Message "回滚服务 [$normSvc] -> $(Format-NodeBanner -NodeProfile $np)"
            Invoke-RemoteSsh -Profile $np -Command "bash $qRestoreSh $($flags -join ' ')" -Interactive:$useInteractiveSsh -DryRun:$DryRun
        }
    }

    'profile' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "profile 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $targets = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node
        if ($targets.Count -ne 1) {
            throw "profile 采样一次只能针对 1 台节点（当前匹配 $($targets.Count) 台），请显式指定单个 -Node"
        }
        $np = $targets[0]
        $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
        $qProfileSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/profile.sh"
        $qSvc = ConvertTo-BashSingleQuoted -Value $normSvc
        $qEnv = ConvertTo-BashSingleQuoted -Value $Env
        $qSettings = ConvertTo-BashSingleQuoted -Value $ProfileSettings

        $flags = @($qSvc, 'capture', '--env', $qEnv, '--duration', "$Duration", '--settings', $qSettings)
        if (-not [string]::IsNullOrWhiteSpace($Tag)) { $flags += @('--tag', (ConvertTo-BashSingleQuoted -Value $Tag)) }
        if (-not [string]::IsNullOrWhiteSpace($MethodTiming)) { $flags += @('--method-timing', (ConvertTo-BashSingleQuoted -Value $MethodTiming)) }
        if ($NoCpuTime) { $flags += '--no-cpu-time' }

        $cmd = "bash $qProfileSh $($flags -join ' ')"
        if ($DryRun) {
            Invoke-RemoteSsh -Profile $np -Command $cmd -DryRun
            break
        }

        Write-OpsLog -Level 'STEP' -Message "启动远程性能采样: $(Format-NodeBanner -NodeProfile $np), Duration=${Duration}s, Settings=$ProfileSettings"
        $linesOut = Invoke-RemoteSshCapture -Profile $np -Command $cmd
        foreach ($ln in $linesOut) { Write-Host $ln }

        $remoteDirLine = $linesOut | Where-Object { $_ -like 'PROFILE_DIR=*' } | Select-Object -Last 1
        if ($remoteDirLine) {
            $remoteProfDir = $remoteDirLine.Substring('PROFILE_DIR='.Length).Trim()
            if ($remoteProfDir -notmatch '^/[A-Za-z0-9._/-]+$' -or $remoteProfDir -match '(^|/)\.\.(/|$)') {
                throw "远程 profile.sh 返回了非法的 PROFILE_DIR: '$remoteProfDir'"
            }
            $localOut = if (-not [string]::IsNullOrWhiteSpace($OutDir)) {
                $OutDir
            } else {
                $leaf = Split-Path -Leaf $remoteProfDir
                if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf -notmatch '^[A-Za-z0-9._-]+$' -or $leaf -eq '.' -or $leaf -eq '..') {
                    throw "远程 PROFILE_DIR 末段目录名非法: '$leaf'"
                }
                Join-Path $OpsRoot "profiles\$normSvc\$leaf"
            }
            New-Item -ItemType Directory -Force -Path $localOut | Out-Null
            Write-OpsLog -Level 'INFO' -Message "拉取采样摘要 -> $localOut"
            Invoke-RemoteScpDownload -Profile $np -RemotePath "$remoteProfDir/summary.json" -LocalPath (Join-Path $localOut 'summary.json') -AllowFailure
            Invoke-RemoteScpDownload -Profile $np -RemotePath "$remoteProfDir/SUMMARY.md" -LocalPath (Join-Path $localOut 'SUMMARY.md') -AllowFailure
            if ($PullJfr) {
                Invoke-RemoteScpDownload -Profile $np -RemotePath "$remoteProfDir/recording.jfr" -LocalPath (Join-Path $localOut 'recording.jfr') -AllowFailure
                Invoke-RemoteScpDownload -Profile $np -RemotePath "$remoteProfDir/vthreads-mid.json" -LocalPath (Join-Path $localOut 'vthreads-mid.json') -AllowFailure
                Invoke-RemoteScpDownload -Profile $np -RemotePath "$remoteProfDir/vthreads-end.json" -LocalPath (Join-Path $localOut 'vthreads-end.json') -AllowFailure
            }
            Write-Output "LOCAL_PROFILE_DIR=$localOut"
        }
    }

    'vthreads' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "vthreads 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $targets = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node
        if ($targets.Count -eq 0) { throw "环境 [$Env] 未配置服务 [$normSvc] 的目标节点" }
        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qProfileSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/profile.sh"
            $qSvc = ConvertTo-BashSingleQuoted -Value $normSvc
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $flags = @($qSvc, 'vthreads', '--env', $qEnv)
            if (-not [string]::IsNullOrWhiteSpace($Tag)) { $flags += @('--tag', (ConvertTo-BashSingleQuoted -Value $Tag)) }
            $cmd = "bash $qProfileSh $($flags -join ' ')"
            Invoke-RemoteSsh -Profile $np -Command $cmd -DryRun:$DryRun
        }
    }

    'heap-histo' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "heap-histo 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $targets = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'rw' -Node $Node
        if ($targets.Count -eq 0) { throw "环境 [$Env] 未配置服务 [$normSvc] 的目标节点" }
        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qProfileSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/profile.sh"
            $qSvc = ConvertTo-BashSingleQuoted -Value $normSvc
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $cmd = "bash $qProfileSh $qSvc heap-histo --env $qEnv"
            Invoke-RemoteSsh -Profile $np -Command $cmd -DryRun:$DryRun
        }
    }

    'profile-list' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "profile-list 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $targets = Resolve-NodeProfiles -Profile $profile -Role $normSvc -Access 'ro' -Node $Node -AllowImplicitMulti
        if ($targets.Count -eq 0) { throw "环境 [$Env] 未配置服务 [$normSvc] 的目标节点" }
        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qProfileSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/profile.sh"
            $qSvc = ConvertTo-BashSingleQuoted -Value $normSvc
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $cmd = "bash $qProfileSh $qSvc list --env $qEnv"
            Invoke-RemoteSsh -Profile $np -Command $cmd -DryRun:$DryRun
        }
    }

    { $_ -like 'mw-*' } {
        $mwAction = $Action.Substring(3)
        $isReadOnlyMw = ($mwAction -in @('status', 'doctor'))
        $access = if ($isReadOnlyMw) { 'ro' } else { 'rw' }
        $targets = Get-MiddlewareTargetNodes -Access $access -AllowImplicitMulti:$isReadOnlyMw
        foreach ($np in $targets) {
            $nodeRemoteBin = "$($np['RemoteOpsRoot'])/bin"
            $qMwSh = ConvertTo-BashSingleQuoted -Value "$nodeRemoteBin/middleware.sh"
            $qComp = ConvertTo-BashSingleQuoted -Value $Component
            $qEnv = ConvertTo-BashSingleQuoted -Value $Env
            $cmd = "bash $qMwSh $qComp $mwAction --env $qEnv"
            Write-OpsLog -Level 'STEP' -Message "中间件 [$mwAction] ($Component) -> $(Format-NodeBanner -NodeProfile $np)"
            Invoke-RemoteSsh -Profile $np -Command $cmd -Interactive:$useInteractiveSsh -DryRun:$DryRun -AllowFailure:$isReadOnlyMw
        }
    }
}
