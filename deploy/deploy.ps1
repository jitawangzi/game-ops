<#
.SYNOPSIS
    game-ops Windows -> Linux 统一构建、同步与部署 CLI

.DESCRIPTION
    替代旧版分散在 game/tool 下的数十个 .bat / plink / pscp 脚本，基于原生 OpenSSH 实现：
    - 运维脚本同步（自动 CRLF->LF、chmod +x、宿主机目录初始化）
    - 本地 Maven/7z 构建（full 全量 / inc 增量 / fast 快速）
    - 远程发布流水线（上传 -> 校验 -> 备份 -> 停服 -> 解压 -> SQL 迁移 -> 启动验活）
    - 远程游戏服与中间件启停、日志查看、回滚与环境体检 (doctor)

.EXAMPLE
    .\deploy\deploy.ps1 -Env test -Action doctor
    .\deploy\deploy.ps1 -Env test -Action sync-ops
    .\deploy\deploy.ps1 -Env test -Action deploy -Service gameserver -Mode full -CleanLib
    .\deploy\deploy.ps1 -Env test -Action deploy -Service gameserver -Mode fast
    .\deploy\deploy.ps1 -Env test -Action deploy -Service all -Mode full -CleanLib
    .\deploy\deploy.ps1 -Env test -Action status -Service all
    .\deploy\deploy.ps1 -Env test -Action mw-status -Component all
    .\deploy\deploy.ps1 -Env test -Action rollback -Service gameserver

.NOTES
    @author shuyongqiang
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet(
        'doctor', 'sync-ops', 'build', 'deploy',
        'start', 'stop', 'restart', 'status', 'health', 'logs',
        'rollback', 'list-backups', 'deploy-agent',
        'mw-start', 'mw-stop', 'mw-restart', 'mw-status', 'mw-doctor'
    )]
    [string]$Action,

    [string]$Env = 'test',

    [string]$Service = 'gameserver',

    [ValidateSet('full', 'inc', 'fast')]
    [string]$Mode = 'inc',

    [ValidateSet('all', 'mysql', 'redis', 'zookeeper', 'zk', 'apollo', 'zkui')]
    [string]$Component = 'all',

    [switch]$SyncOps,
    [switch]$SyncConfig,
    [switch]$GitPull,
    [switch]$SkipBuild,
    [switch]$CleanLib,
    [switch]$RunSql,
    [switch]$NoBackup,
    [switch]$SkipStart,
    [switch]$ForceStop,
    [int]$Lines = 100,
    [switch]$Follow,
    [string]$BackupFile = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$OpsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $PSScriptRoot 'lib\DeployCommon.psm1') -Force

$profile = Get-DeployProfile -OpsRoot $OpsRoot -EnvName $Env
$remoteOps = $profile.RemoteOpsRoot
$remoteBin = "$remoteOps/bin"

# 生产环境安全确认提醒（非 DryRun 变更动作）
if ($profile.IsProduction -and -not $DryRun -and $Action -in @('deploy', 'stop', 'restart', 'rollback', 'mw-stop', 'mw-restart')) {
    Write-OpsLog -Level 'WARN' -Message "即将对生产环境 [$Env] 执行 [$Action] (Service=$Service, Component=$Component)"
    $answer = Read-Host "请输入环境名 '$Env' 确认继续"
    if ($answer -ne $Env) {
        Write-OpsLog -Level 'WARN' -Message "已取消操作"
        exit 1
    }
}

function Get-TargetServiceList {
    param([string]$Svc)
    $norm = Resolve-NormalizedService -Service $Svc
    if ($norm -eq 'all') {
        return [string[]]$profile.DefaultServices
    }
    return @($norm)
}

switch ($Action) {
    'doctor' {
        Write-OpsLog -Level 'STEP' -Message "========== 本地环境体检 (Env=$Env) =========="
        Write-OpsLog -Level 'INFO' -Message "OpsRoot        : $OpsRoot"
        Write-OpsLog -Level 'INFO' -Message "GameRepoPath   : $($profile.GameRepoPath) (Exists=$(Test-Path $profile.GameRepoPath))"
        Write-OpsLog -Level 'INFO' -Message "MetaFolderPath : $($profile.MetaFolderPath) (Exists=$(Test-Path $profile.MetaFolderPath))"
        Write-OpsLog -Level 'INFO' -Message "JavaHome       : $($profile.JavaHome) (Exists=$(Test-Path (Join-Path $profile.JavaHome 'bin\java.exe')))"
        Write-OpsLog -Level 'INFO' -Message "MavenBin       : $($profile.MavenBin) (Exists=$(Test-Path $profile.MavenBin))"
        Write-OpsLog -Level 'INFO' -Message "SSH Target     : $(Get-SshTarget -Profile $profile):$($profile.SshPort)"
        foreach ($cmd in @('ssh', 'scp', 'tar', 'git')) {
            $found = Get-Command $cmd -ErrorAction SilentlyContinue
            if ($found) {
                Write-OpsLog -Level 'INFO' -Message ("  {0,-8}: {1}" -f $cmd, $found.Source)
            } else {
                Write-OpsLog -Level 'WARN' -Message ("  {0,-8}: MISSING" -f $cmd)
            }
        }

        Write-OpsLog -Level 'STEP' -Message "========== 远程宿主机体检 ($(Get-SshTarget -Profile $profile)) =========="
        $remoteCheck = "echo `"Host: `$(hostname) | User: `$(id -un) | Kernel: `$(uname -r)`"; df -h /server 2>/dev/null || df -h /; if [ -x '$remoteBin/middleware.sh' ]; then '$remoteBin/middleware.sh' all doctor --env '$Env' || true; '$remoteBin/serverctl.sh' all status --env '$Env' || true; else echo '[WARN] 远程尚未同步 game-ops ($remoteOps)，请先执行: deploy.ps1 -Env $Env -Action sync-ops'; fi"
        Invoke-RemoteSsh -Profile $profile -Command $remoteCheck -DryRun:$DryRun -AllowFailure
    }

    'sync-ops' {
        Sync-OpsToRemote -OpsRoot $OpsRoot -Profile $profile -DryRun:$DryRun
    }

    'build' {
        $services = Get-TargetServiceList -Svc $Service
        Build-GameArtifacts -Profile $profile -Mode $Mode -Services $services -SyncConfig:$SyncConfig -GitPull:$GitPull -DryRun:$DryRun
    }

    'deploy-agent' {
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
        Invoke-RemoteSsh -Profile $profile -Command "mkdir -p '$($profile.RemoteAgentDir)'" -DryRun:$DryRun
        Invoke-RemoteScp -Profile $profile -LocalPath $agentJar -RemotePath "$($profile.RemoteAgentDir)/hotupdate-1.0.jar" -DryRun:$DryRun
        Write-OpsLog -Level 'INFO' -Message "hotupdate-1.0.jar 已部署至 $($profile.RemoteAgentDir)/hotupdate-1.0.jar"
    }

    'deploy' {
        $services = Get-TargetServiceList -Svc $Service

        if ($SyncOps) {
            Sync-OpsToRemote -OpsRoot $OpsRoot -Profile $profile -DryRun:$DryRun
        }

        if (-not $SkipBuild) {
            Build-GameArtifacts -Profile $profile -Mode $Mode -Services $services -SyncConfig:$SyncConfig -GitPull:$GitPull -DryRun:$DryRun
        } else {
            Write-OpsLog -Level 'INFO' -Message "已跳过本地构建 (-SkipBuild)，直接使用现有产物"
        }

        # full 模式默认清理 lib，避免旧版本依赖 jar 残留
        $effectiveCleanLib = $CleanLib -or ($Mode -eq 'full')

        foreach ($svc in $services) {
            Write-OpsLog -Level 'STEP' -Message "========== 部署服务: $svc (Env=$Env, Mode=$Mode) =========="
            $localPkg = Get-LocalArtifactPath -Profile $profile -Service $svc
            $pkgName = Split-Path -Leaf $localPkg
            $remotePkgDir = "$($profile.RemotePackageDir)/$svc"
            $remotePkgPath = "$remotePkgDir/$pkgName"

            Invoke-RemoteSsh -Profile $profile -Command "mkdir -p '$remotePkgDir'" -DryRun:$DryRun
            Invoke-RemoteScp -Profile $profile -LocalPath $localPkg -RemotePath $remotePkgPath -DryRun:$DryRun

            $relFlags = @($svc, '--env', $Env, '--package', "'$remotePkgPath'")
            if ($effectiveCleanLib) { $relFlags += '--clean-lib' }
            if ($RunSql)            { $relFlags += '--run-sql' }
            if ($NoBackup)          { $relFlags += '--no-backup' }
            if ($SkipStart)         { $relFlags += '--skip-start' }
            if ($ForceStop)         { $relFlags += '--force-stop' }

            $cmd = "bash '$remoteBin/release.sh' $($relFlags -join ' ')"
            Invoke-RemoteSsh -Profile $profile -Command $cmd -DryRun:$DryRun
        }

        Write-OpsLog -Level 'INFO' -Message "所有目标服务部署完成: $($services -join ', ')"
    }

    { $_ -in @('start', 'stop', 'restart', 'status', 'health', 'logs') } {
        $normSvc = Resolve-NormalizedService -Service $Service
        $flags = @($normSvc, $Action, '--env', $Env)
        if ($ForceStop -and $Action -in @('stop', 'restart')) { $flags += '--force' }
        if ($Action -eq 'logs') {
            $flags += @('--lines', "$Lines")
            if ($Follow) { $flags += '--follow' }
        }
        $cmd = "bash '$remoteBin/serverctl.sh' $($flags -join ' ')"
        $allowFail = ($Action -eq 'status')
        Invoke-RemoteSsh -Profile $profile -Command $cmd -DryRun:$DryRun -AllowFailure:$allowFail
    }

    'list-backups' {
        $normSvc = Resolve-NormalizedService -Service $Service
        Invoke-RemoteSsh -Profile $profile -Command "bash '$remoteBin/restore.sh' $normSvc --env $Env --list" -DryRun:$DryRun
    }

    'rollback' {
        $normSvc = Resolve-NormalizedService -Service $Service
        if ($normSvc -eq 'all') { throw "rollback 请指定单个服务名（gameserver|crossserver|loginserver）" }
        $flags = @($normSvc, '--env', $Env, '--yes', '--start')
        if (-not [string]::IsNullOrWhiteSpace($BackupFile)) {
            $flags += @('--file', "'$BackupFile'")
        }
        Invoke-RemoteSsh -Profile $profile -Command "bash '$remoteBin/restore.sh' $($flags -join ' ')" -DryRun:$DryRun
    }

    { $_ -like 'mw-*' } {
        $mwAction = $Action.Substring(3)
        $cmd = "bash '$remoteBin/middleware.sh' $Component $mwAction --env $Env"
        $allowFail = ($mwAction -in @('status', 'doctor'))
        Invoke-RemoteSsh -Profile $profile -Command $cmd -DryRun:$DryRun -AllowFailure:$allowFail
    }
}
