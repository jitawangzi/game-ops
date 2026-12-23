<#
.SYNOPSIS
    game-ops 标准化压测 + Linux 并发性能采样编排器 (支持独立压测机 loadgen 远端发压 & Windows 本地发压)

.DESCRIPTION
    在不修改源码仓库中 env.properties / messages.csv 的前提下：
    1. 硬拦截生产环境 (IsProduction = $true)
    2. 校验目标 Linux 游戏服健康状态
    3. 按需编译 simulationclient，并支持两种发压模式 (-RunnerMode)：
       - remote（推荐，test 环境默认自动选中）：增量指纹同步依赖 JAR 与各模块 classes 至独立 Linux 压测机 (192.168.109.129 /server/stress)，远端启动压测
       - local：在 Windows 本机隔离目录启动压测
    4. 预热结束后自动重置服务端 /gm-console/api/ops/perf 计时窗口（若已部署探针），并并发触发 Linux 游戏服 profile.sh capture（JDK 25 JFR + CPU-Time + 虚拟线程 JSON + GC）
    5. 等待压测主循环收尾并落盘 CSV，拉回压测 CSV + 服务端采样摘要 + 服务端 I/O 放大探针快照，合并生成：
       - perf-report.json（机器可读，供 AI 闭环对比）
       - PERF_REPORT.md（人类/AI 可直接阅读的汇总与基线对比报告）

.EXAMPLE
    .\deploy\run-loadtest.ps1 -Env test -Tag baseline -BotCount 30 -DurationMinutes 1 -WarmupSeconds 15 -ProfileDurationSeconds 25
    .\deploy\run-loadtest.ps1 -Env test -Tag iter1 -RunnerMode remote -BotCount 30 -DurationMinutes 1 -BaselineReport "<baseline>\perf-report.json"

.NOTES
    @author shuyongqiang
#>

[CmdletBinding()]
param(
    [string]$Env = 'test',
    [string]$Tag = 'loadtest',

    [ValidateSet('auto', 'remote', 'local')]
    [string]$RunnerMode = 'auto',

    [ValidateSet('gameserver', 'crossserver', 'loginserver', 'none')]
    [string]$ProfileService = 'gameserver',

    [ValidateRange(1, 5000)]
    [int]$BotCount = 20,

    [int]$BotIdStart = 0,

    [ValidateRange(1, 256)]
    [int]$LoginConcurrency = 8,

    [ValidateRange(1, 10000)]
    [int]$LoginIntervalMs = 20,

    [ValidateRange(0, 10000)]
    [int]$SendIntervalMs = 0,

    [ValidateRange(200, 60000)]
    [int]$BotSendIntervalMs = 500,

    [long]$Seed = 20261217,

    [ValidateRange(1, 60)]
    [int]$DurationMinutes = 1,

    [ValidateRange(0, 600)]
    [int]$WarmupSeconds = 15,

    [ValidateRange(5, 600)]
    [int]$ProfileDurationSeconds = 25,

    [ValidateSet(0, 1)]
    [int]$SingleMessage = 0,

    [int]$MsgGroup = 0,

    [string]$ProtocolFilter = '',

    [string]$GameServerId = '',
    [string]$LoginServerUrl = '',

    [ValidateSet('profile', 'default')]
    [string]$ProfileSettings = 'profile',

    [string]$MethodTiming = '',
    [string]$BaselineReport = '',
    [string]$OutDir = '',

    [int]$ClientXmxMb = 0,
    [switch]$RestartBeforeRun,
    [switch]$VerboseNetLog,
    [switch]$ForceSyncRuntime,
    [switch]$SkipBuild,
    [switch]$SkipHealthCheck,
    [switch]$PullJfr,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$OpsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $PSScriptRoot 'lib\DeployCommon.psm1') -Force

$profile = Get-DeployProfile -OpsRoot $OpsRoot -EnvName $Env

# 红线：压测脚本严禁指向生产环境
if ($profile.IsProduction -or ($Env -like 'prod*')) {
    throw "安全拦截：严禁对生产环境 [$Env] 运行压测！"
}

$repo = $profile.GameRepoPath
if ([string]::IsNullOrWhiteSpace($repo) -or -not (Test-Path (Join-Path $repo 'pom.xml'))) {
    throw "未找到游戏服务端代码仓库 (GameRepoPath=$repo)"
}

$loadGenNodes = Resolve-NodeProfiles -Profile $profile -Role 'loadgen' -Access 'rw'
$hasLoadGenHost = ($loadGenNodes.Count -gt 0)
$effectiveRunnerMode = if ($RunnerMode -eq 'auto') {
    if ($hasLoadGenHost) { 'remote' } else { 'local' }
} else {
    $RunnerMode
}
if ($effectiveRunnerMode -eq 'remote' -and -not $hasLoadGenHost) {
    throw "当前环境配置 ($Env.psd1) 未配置 LoadGenSshHost 或 Nodes.loadgen，无法使用 -RunnerMode remote"
}

$loadGenProfile = $null
if ($effectiveRunnerMode -eq 'remote') {
    $lgNode = $loadGenNodes[0]
    $loadGenProfile = @{
        SshHost       = $lgNode['SshHost']
        RemoteBaseDir = if ($lgNode.ContainsKey('RemoteBaseDir') -and $lgNode['RemoteBaseDir']) { $lgNode['RemoteBaseDir'] } else { '/server/stress' }
        JavaHome      = if ($lgNode.ContainsKey('JavaHome') -and $lgNode['JavaHome']) { $lgNode['JavaHome'] } else { '/server/jdk25' }
        MaxHeapMb     = if ($ClientXmxMb -gt 0) { $ClientXmxMb } elseif ($lgNode.ContainsKey('MaxHeapMb') -and $lgNode['MaxHeapMb']) { [int]$lgNode['MaxHeapMb'] } else { 1280 }
    }
    if ($lgNode.ContainsKey('SshUser') -and $lgNode['SshUser']) { $loadGenProfile['SshUser'] = $lgNode['SshUser'] }
    if ($lgNode.ContainsKey('SshPort') -and $lgNode['SshPort']) { $loadGenProfile['SshPort'] = $lgNode['SshPort'] }
    if ($lgNode.ContainsKey('ProxyJump') -and $lgNode['ProxyJump']) { $loadGenProfile['ProxyJump'] = $lgNode['ProxyJump'] }
    if ($lgNode.ContainsKey('SshOptions') -and $lgNode['SshOptions']) { $loadGenProfile['SshOptions'] = $lgNode['SshOptions'] }
}

$targetRole = if ($ProfileService -ne 'none') { $ProfileService } else { 'gameserver' }
$targetNodes = Resolve-NodeProfiles -Profile $profile -Role $targetRole -Access 'rw'
$targetProfile = if ($targetNodes.Count -gt 0) { $targetNodes[0] } else { $profile }

$effectiveLoginUrl = if (-not [string]::IsNullOrWhiteSpace($LoginServerUrl)) {
    $LoginServerUrl.TrimEnd('/')
} elseif ($profile.ContainsKey('LoginServerUrl') -and -not [string]::IsNullOrWhiteSpace($profile.LoginServerUrl)) {
    $profile.LoginServerUrl.TrimEnd('/')
} elseif ($profile.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$profile['SshHost'])) {
    "http://$($profile['SshHost']):9390"
} elseif ($targetProfile.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$targetProfile['SshHost'])) {
    "http://$($targetProfile['SshHost']):9390"
} else {
    throw "未配置 LoginServerUrl 或可用 SshHost，请显式传入 -LoginServerUrl"
}

$effectiveGameId = if (-not [string]::IsNullOrWhiteSpace($GameServerId)) {
    $GameServerId
} elseif ($profile.ContainsKey('DefaultGameServerId') -and -not [string]::IsNullOrWhiteSpace($profile.DefaultGameServerId)) {
    $profile.DefaultGameServerId
} else {
    'game_test'
}

$gmConsoleUrl = if ($profile.ContainsKey('GmConsoleUrl') -and -not [string]::IsNullOrWhiteSpace($profile.GmConsoleUrl)) {
    $profile.GmConsoleUrl.TrimEnd('/')
} else {
    ''
}

if ($BotIdStart -le 0) {
    $BotIdStart = 80000000 + [int](Get-Date -Format 'HHmmss')
}

$safeTag = ($Tag -replace '[^A-Za-z0-9._-]', '_').Trim('_')
if ([string]::IsNullOrWhiteSpace($safeTag)) { $safeTag = 'loadtest' }
$ts = Get-Date -Format 'yyyyMMdd_HHmmss'

$runDir = if (-not [string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir
} elseif (Test-Path (Join-Path $repo '.ai-workspace')) {
    Join-Path $repo ".ai-workspace\.runtime\perf\${ts}_${safeTag}"
} else {
    Join-Path $OpsRoot "profiles\loadtest\${ts}_${safeTag}"
}

$remoteBin = "$($profile.RemoteOpsRoot)/bin"

function Get-DirectoryFingerprint {
    param([string[]]$Paths, [string[]]$ExcludeNames = @())
    $sb = [System.Text.StringBuilder]::new()
    foreach ($p in $Paths) {
        if (-not (Test-Path $p)) { continue }
        Get-ChildItem -LiteralPath $p -Recurse -File | Sort-Object FullName | ForEach-Object {
            if ($ExcludeNames -contains $_.Name) { return }
            $rel = $_.FullName.Substring($p.Length).TrimStart('\', '/')
            [void]$sb.AppendLine("$rel|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)")
        }
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($sb.ToString())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($bytes)
    } finally {
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
}

function Sync-LoadGenRuntime {
    param(
        [hashtable]$LgProfile,
        [string]$RepoPath,
        [switch]$ForceSync
    )
    $remoteRuntime = "$($LgProfile.RemoteBaseDir)/runtime"
    $qDepsDir = ConvertTo-BashSingleQuoted -Value "$remoteRuntime/deps"
    $qClassesDir = ConvertTo-BashSingleQuoted -Value "$remoteRuntime/classes"
    $qRunsDir = ConvertTo-BashSingleQuoted -Value "$($LgProfile.RemoteBaseDir)/runs"
    $qDepsHashFile = ConvertTo-BashSingleQuoted -Value "$remoteRuntime/.deps.sha256"
    $qClassesHashFile = ConvertTo-BashSingleQuoted -Value "$remoteRuntime/.classes.sha256"
    Invoke-RemoteSsh -Profile $LgProfile -Command "mkdir -p $qDepsDir $qClassesDir $qRunsDir"

    # 1. 第三方依赖 JAR（去重：只取 simulationclient/target/dependency 或 lib，排除兄弟模块内部 JAR）
    $depSrc = Join-Path $RepoPath 'simulationclient\target\dependency'
    if (-not (Test-Path $depSrc)) {
        $depSrc = Join-Path $RepoPath 'simulationclient\target\lib'
    }
    if (-not (Test-Path $depSrc)) {
        throw "未找到 simulationclient 依赖目录: $depSrc（请去掉 -SkipBuild 先编译一次）"
    }
    $internalJars = @('util-1.0.jar', 'core-1.0.jar', 'game-1.0.jar', 'protocol-1.0.jar', 'simulationclient-1.0.jar', 'login-1.0.jar')
    $depsHash = Get-DirectoryFingerprint -Paths @($depSrc) -ExcludeNames $internalJars
    $remoteDepsHash = ((Invoke-RemoteSshCapture -Profile $LgProfile -Command "cat $qDepsHashFile 2>/dev/null || true" -AllowFailure) -join '').Trim()

    if ($ForceSync -or $depsHash -ne $remoteDepsHash) {
        Write-OpsLog -Level 'STEP' -Message "同步第三方依赖 JAR 至压测机 $(Get-SshTarget -Profile $LgProfile):$remoteRuntime/deps ..."
        $tmpStage = Join-Path ([System.IO.Path]::GetTempPath()) ("lg_deps_" + [Guid]::NewGuid().ToString('N'))
        $tmpTar = "$tmpStage.tar.gz"
        try {
            New-Item -ItemType Directory -Force -Path $tmpStage | Out-Null
            Get-ChildItem -LiteralPath $depSrc -Filter '*.jar' -File | Where-Object { $internalJars -notcontains $_.Name } | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $tmpStage $_.Name) -Force
            }
            & tar -czf $tmpTar -C $tmpStage .
            if ($LASTEXITCODE -ne 0) { throw "打包第三方依赖 JAR 失败" }
            $remoteTmp = "/tmp/lg_deps_${ts}_$([Guid]::NewGuid().ToString('N').Substring(0, 8)).tar.gz"
            $qRemoteTmp = ConvertTo-BashSingleQuoted -Value $remoteTmp
            $qDepsHash = ConvertTo-BashSingleQuoted -Value $depsHash
            $qTrapCmd = ConvertTo-BashSingleQuoted -Value "rm -f $qRemoteTmp"
            Invoke-RemoteScp -Profile $LgProfile -LocalPath $tmpTar -RemotePath $remoteTmp
            Invoke-RemoteSsh -Profile $LgProfile -Command "trap $qTrapCmd EXIT; rm -rf $qDepsDir && mkdir -p $qDepsDir && tar -xzf $qRemoteTmp -C $qDepsDir && printf '%s\n' $qDepsHash > $qDepsHashFile"
        } finally {
            if (Test-Path $tmpStage) { Remove-Item -Recurse -Force $tmpStage -ErrorAction SilentlyContinue }
            if (Test-Path $tmpTar) { Remove-Item -Force $tmpTar -ErrorAction SilentlyContinue }
        }
    } else {
        Write-OpsLog -Level 'INFO' -Message "压测机第三方依赖 JAR 指纹一致 ($($depsHash.Substring(0, 12)))，跳过上传"
    }

    # 2. 五个模块的编译 classes（增量指纹校验，Step-Load 连续跑时 0 上传）
    $modules = @('simulationclient', 'util', 'core', 'game', 'protocol')
    $classDirs = @($modules | ForEach-Object { Join-Path $RepoPath "$_\target\classes" })
    $classesHash = Get-DirectoryFingerprint -Paths $classDirs
    $remoteClassesHash = ((Invoke-RemoteSshCapture -Profile $LgProfile -Command "cat $qClassesHashFile 2>/dev/null || true" -AllowFailure) -join '').Trim()

    if ($ForceSync -or $classesHash -ne $remoteClassesHash) {
        Write-OpsLog -Level 'STEP' -Message "同步最新模块 classes 至压测机 $(Get-SshTarget -Profile $LgProfile):$remoteRuntime/classes ..."
        $tmpStage = Join-Path ([System.IO.Path]::GetTempPath()) ("lg_cls_" + [Guid]::NewGuid().ToString('N'))
        $tmpTar = "$tmpStage.tar.gz"
        try {
            New-Item -ItemType Directory -Force -Path $tmpStage | Out-Null
            foreach ($m in $modules) {
                $srcCls = Join-Path $RepoPath "$m\target\classes"
                if (Test-Path $srcCls) {
                    $dstCls = Join-Path $tmpStage $m
                    Copy-Item -LiteralPath $srcCls -Destination $dstCls -Recurse -Force
                }
            }
            & tar -czf $tmpTar -C $tmpStage .
            if ($LASTEXITCODE -ne 0) { throw "打包模块 classes 失败" }
            $remoteTmp = "/tmp/lg_cls_${ts}_$([Guid]::NewGuid().ToString('N').Substring(0, 8)).tar.gz"
            $qRemoteTmp = ConvertTo-BashSingleQuoted -Value $remoteTmp
            $qClassesHash = ConvertTo-BashSingleQuoted -Value $classesHash
            $qTrapCmd = ConvertTo-BashSingleQuoted -Value "rm -f $qRemoteTmp"
            Invoke-RemoteScp -Profile $LgProfile -LocalPath $tmpTar -RemotePath $remoteTmp
            Invoke-RemoteSsh -Profile $LgProfile -Command "trap $qTrapCmd EXIT; rm -rf $qClassesDir && mkdir -p $qClassesDir && tar -xzf $qRemoteTmp -C $qClassesDir && printf '%s\n' $qClassesHash > $qClassesHashFile"
        } finally {
            if (Test-Path $tmpStage) { Remove-Item -Recurse -Force $tmpStage -ErrorAction SilentlyContinue }
            if (Test-Path $tmpTar) { Remove-Item -Force $tmpTar -ErrorAction SilentlyContinue }
        }
    } else {
        Write-OpsLog -Level 'INFO' -Message "压测机模块 classes 指纹一致 ($($classesHash.Substring(0, 12)))，跳过上传"
    }
}

function Invoke-GmPerfApi {
    param([string]$BaseUrl, [string]$Method, [string]$Path, [string]$BodyJson = '')
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) { return $null }
    try {
        $uri = "$BaseUrl$Path"
        $params = @{
            Uri         = $uri
            Method      = $Method
            TimeoutSec  = 5
            ErrorAction = 'Stop'
        }
        if (-not [string]::IsNullOrWhiteSpace($BodyJson)) {
            $params['ContentType'] = 'application/json; charset=utf-8'
            $params['Body'] = $BodyJson
        }
        return Invoke-RestMethod @params
    } catch {
        return $null
    }
}

$runnerLabel = if ($effectiveRunnerMode -eq 'remote') { "remote ($(Get-SshTarget -Profile $loadGenProfile))" } else { 'local (Windows)' }
Write-OpsLog -Level 'STEP' -Message "========== 压测编排启动 (Env=$Env, Tag=$safeTag, Runner=$runnerLabel) =========="
Write-OpsLog -Level 'INFO' -Message "Target Login : $effectiveLoginUrl (GameId=$effectiveGameId)"
Write-OpsLog -Level 'INFO' -Message "Load Config  : Bots=$BotCount (StartId=$BotIdStart), Concurrency=$LoginConcurrency, BotSendInterval=${BotSendIntervalMs}ms, Duration=${DurationMinutes}m"
Write-OpsLog -Level 'INFO' -Message "Profiling    : Service=$ProfileService, Warmup=${WarmupSeconds}s, ProfileDuration=${ProfileDurationSeconds}s, Settings=$ProfileSettings"
Write-OpsLog -Level 'INFO' -Message "Output Dir   : $runDir"

if ($DryRun) {
    Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] 跳过健康检查、编译、执行与远程采样"
    exit 0
}

# 采集当前构建代码指纹（gitHead + 工作区未提交差异哈希）
$gitHead = ((git -C $repo rev-parse HEAD 2>$null) -join '').Trim()
$gitShortHead = ((git -C $repo rev-parse --short HEAD 2>$null) -join '').Trim()
$gitStatusPorcelain = @((git -C $repo status --porcelain 2>$null) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$gitDirty = ($gitStatusPorcelain.Count -gt 0)
$gitDiffSha256 = 'clean'
if ($gitDirty) {
    $rawDiff = ((git -C $repo diff HEAD 2>$null) -join "`n")
    $diffBytes = [System.Text.Encoding]::UTF8.GetBytes($rawDiff)
    $diffSha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $diffHash = $diffSha.ComputeHash($diffBytes)
    } finally {
        $diffSha.Dispose()
    }
    $gitDiffSha256 = ([System.BitConverter]::ToString($diffHash)).Replace('-', '').ToLowerInvariant()
}
$buildFingerprint = "${gitShortHead}+$(if ($gitDiffSha256 -eq 'clean') { 'clean' } else { $gitDiffSha256.Substring(0, 12) })"

# 1. 可选重启与健康检查
$qServerctlSh = ConvertTo-BashSingleQuoted -Value "$remoteBin/serverctl.sh"
$qEnv = ConvertTo-BashSingleQuoted -Value $Env
$qProfileService = ConvertTo-BashSingleQuoted -Value $ProfileService
if ($RestartBeforeRun -and $ProfileService -ne 'none') {
    Write-OpsLog -Level 'STEP' -Message "[1/6] 按对等预热契约重启目标服务 ($ProfileService) 并等待健康检查..."
    Invoke-RemoteSsh -Profile $targetProfile -Command "bash $qServerctlSh $qProfileService restart --env $qEnv"
}
if (-not $SkipHealthCheck) {
    Write-OpsLog -Level 'STEP' -Message "[1/6] 校验 Linux 目标环境服务健康状态..."
    Invoke-RemoteSsh -Profile $targetProfile -Command "bash $qServerctlSh all health --env $qEnv"
}

# 2. 编译 simulationclient（含兄弟模块最新改动）
if (-not $SkipBuild) {
    Write-OpsLog -Level 'STEP' -Message "[2/6] 编译 simulationclient 与依赖模块..."
    $mvn = $profile.MavenBin
    if (-not (Test-Path $mvn)) { $mvn = 'mvn' }
    Push-Location $repo
    try {
        $oldJH = $env:JAVA_HOME
        if ($profile.JavaHome -and (Test-Path $profile.JavaHome)) { $env:JAVA_HOME = $profile.JavaHome }
        try {
            & $mvn compile process-resources -pl simulationclient -am -DskipTests
            if ($LASTEXITCODE -ne 0) { throw "simulationclient 编译失败" }
            & $mvn dependency:copy-dependencies -pl simulationclient -DskipTests
            if ($LASTEXITCODE -ne 0) { throw "simulationclient 依赖拷贝失败" }
        } finally {
            $env:JAVA_HOME = $oldJH
        }
    } finally {
        Pop-Location
    }
}

# 3. 准备隔离运行配置（不污染仓库内 env.properties / messages.csv / log4j2.xml）
Write-OpsLog -Level 'STEP' -Message "[3/6] 生成隔离压测配置目录..."
$cfgDir = Join-Path $runDir 'config'
$profDir = Join-Path $runDir 'profile'
$statsDir = Join-Path $runDir 'statistics'
New-Item -ItemType Directory -Force -Path $cfgDir, $profDir, $statsDir | Out-Null

$envPropsContent = (@(
    "logbackFile=logback.xml",
    "initLogback=false",
    "argsFile=applicationContext-gameserver.xml",
    "game.server.id=$effectiveGameId",
    "login.server.url=$effectiveLoginUrl",
    "user.name=",
    "user.pwd=",
    "wechat.token=token",
    "game.server.version=1.0.1",
    "dev=true",
    "login=true",
    "msgGroup=$MsgGroup",
    "singleMessage=$SingleMessage",
    "botIdStart=$BotIdStart",
    "botCount=$BotCount",
    "loginConcurrency=$LoginConcurrency",
    "loginInterval=$LoginIntervalMs",
    "sendInterval=$SendIntervalMs",
    "botSendInterval=$BotSendIntervalMs",
    "warmupSeconds=$WarmupSeconds",
    "randomSeed=$Seed",
    "messageStatisticsInterval=$DurationMinutes",
    "botRunTimeMax=$DurationMinutes"
) -join "`n") + "`n"

$netLogLevel = if ($VerboseNetLog) { 'INFO' } else { 'WARN' }
$log4jContent = (@(
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<Configuration status="ERROR" shutdownHook="disable">',
    '  <Appenders>',
    '    <Console name="Console"><PatternLayout charset="UTF-8" pattern="%-5p|%d{yyyy-MM-dd HH:mm:ss,SSS}|%-6c|%m%n"/></Console>',
    '  </Appenders>',
    '  <Loggers>',
    '    <Logger name="cn.game.core.net.socket.handler" level="FATAL"/>',
    '    <Logger name="cn.game.simulation.client" level="WARN"/>',
    "    <Logger name=`"Net`" level=`"$netLogLevel`" additivity=`"false`"><AppenderRef ref=`"Console`"/></Logger>",
    '    <Root level="WARN"><AppenderRef ref="Console"/></Root>',
    '  </Loggers>',
    '</Configuration>'
) -join "`n") + "`n"

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $cfgDir 'env.properties'), $envPropsContent, $utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $cfgDir 'log4j2.xml'), $log4jContent, $utf8NoBom)

$srcMessagesCsv = Join-Path $repo 'simulationclient\messages.csv'
if (-not (Test-Path $srcMessagesCsv)) {
    throw "未找到协议配置文件: $srcMessagesCsv"
}
$dstMessagesCsv = Join-Path $runDir 'messages.csv'
if ([string]::IsNullOrWhiteSpace($ProtocolFilter)) {
    $csvLines = [System.IO.File]::ReadAllLines($srcMessagesCsv, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText($dstMessagesCsv, (($csvLines -join "`n") + "`n"), $utf8NoBom)
} else {
    try {
        $protocolRegex = [regex]::new($ProtocolFilter, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    } catch {
        throw "ProtocolFilter='$ProtocolFilter' 不是合法的正则表达式（如需按字面量匹配请转义特殊字符）: $($_.Exception.Message)"
    }
    $allLines = [System.IO.File]::ReadAllLines($srcMessagesCsv, [System.Text.Encoding]::UTF8)
    $filtered = [System.Collections.Generic.List[string]]::new()
    if ($allLines.Length -gt 0) { $filtered.Add($allLines[0]) }
    for ($i = 1; $i -lt $allLines.Length; $i++) {
        if ($protocolRegex.IsMatch($allLines[$i])) {
            $filtered.Add($allLines[$i])
        }
    }
    if ($filtered.Count -le 1) {
        throw "ProtocolFilter='$ProtocolFilter' 未匹配到任何协议行"
    }
    [System.IO.File]::WriteAllLines($dstMessagesCsv, $filtered, $utf8NoBom)
    Write-OpsLog -Level 'INFO' -Message "ProtocolFilter 已筛选 $($filtered.Count - 1) 条协议写入 $dstMessagesCsv"
}

$clientStdout = Join-Path $runDir 'client-stdout.log'
$clientStderr = Join-Path $runDir 'client-stderr.log'
$profileRan = $false
$profileError = $null
$remoteProfileDir = $null
$remoteLoadGenRunDir = $null
$serverTelemetry = $null
$clientExitCode = 0
$startWall = Get-Date

# 辅助函数：稳态窗口内执行服务端计时重置 + 远程 JFR 采样
function Invoke-SteadyStateProfiling {
    if (-not [string]::IsNullOrWhiteSpace($gmConsoleUrl)) {
        $resetRes = Invoke-GmPerfApi -BaseUrl $gmConsoleUrl -Method 'POST' -Path '/gm-console/api/ops/perf/reset' -BodyJson '{"enabled":true}'
        if ($null -ne $resetRes) {
            Write-OpsLog -Level 'INFO' -Message "已重置并开启服务端进程内 I/O 遥测窗口 ($gmConsoleUrl/gm-console/api/ops/perf/reset)"
        }
    }

    if ($ProfileService -eq 'none') { return }

    Write-OpsLog -Level 'STEP' -Message "[5/6] 并发触发 Linux 端性能采样 (Service=$ProfileService, Duration=${ProfileDurationSeconds}s)..."
    $qProfileSh = ConvertTo-BashSingleQuoted -Value "$remoteBin/profile.sh"
    $qProfileSettings = ConvertTo-BashSingleQuoted -Value $ProfileSettings
    $qSafeTag = ConvertTo-BashSingleQuoted -Value $safeTag
    $profFlags = @($qProfileService, 'capture', '--env', $qEnv, '--duration', "$ProfileDurationSeconds", '--settings', $qProfileSettings, '--tag', $qSafeTag)
    if (-not [string]::IsNullOrWhiteSpace($MethodTiming)) {
        $qMethodTiming = ConvertTo-BashSingleQuoted -Value $MethodTiming
        $profFlags += @('--method-timing', $qMethodTiming)
    }
    $profCmd = "bash $qProfileSh $($profFlags -join ' ')"
    try {
        $profOut = Invoke-RemoteSshCapture -Profile $targetProfile -Command $profCmd
        foreach ($ln in $profOut) { Write-Host $ln }
        $dirLine = $profOut | Where-Object { $_ -like 'PROFILE_DIR=*' } | Select-Object -Last 1
        if ($dirLine) {
            $candidateProfDir = $dirLine.Substring('PROFILE_DIR='.Length).Trim()
            if ($candidateProfDir -notmatch '^/[A-Za-z0-9._/-]+$' -or $candidateProfDir -match '(^|/)\.\.(/|$)') {
                throw "远程 profile.sh 返回了非法的 PROFILE_DIR: '$candidateProfDir'"
            }
            $script:remoteProfileDir = $candidateProfDir
            Invoke-RemoteScpDownload -Profile $targetProfile -RemotePath "$($script:remoteProfileDir)/summary.json" -LocalPath (Join-Path $profDir 'summary.json') -AllowFailure
            Invoke-RemoteScpDownload -Profile $targetProfile -RemotePath "$($script:remoteProfileDir)/SUMMARY.md" -LocalPath (Join-Path $profDir 'SUMMARY.md') -AllowFailure
            if ($PullJfr) {
                Invoke-RemoteScpDownload -Profile $targetProfile -RemotePath "$($script:remoteProfileDir)/recording.jfr" -LocalPath (Join-Path $profDir 'recording.jfr') -AllowFailure
                Invoke-RemoteScpDownload -Profile $targetProfile -RemotePath "$($script:remoteProfileDir)/vthreads-end.json" -LocalPath (Join-Path $profDir 'vthreads-end.json') -AllowFailure
            }
        }
        $script:profileRan = $true
    } catch {
        $script:profileError = $_.Exception.Message
        Write-OpsLog -Level 'WARN' -Message "远程采样失败（继续等待压测客户端收尾）: $($script:profileError)"
    }
}

if ($effectiveRunnerMode -eq 'remote') {
    # ================= 4A. 独立 Linux 压测机 (192.168.109.129) 远端执行 =================
    Sync-LoadGenRuntime -LgProfile $loadGenProfile -RepoPath $repo -ForceSync:$ForceSyncRuntime

    $remoteLoadGenRunDir = "$($loadGenProfile.RemoteBaseDir)/runs/${ts}_${safeTag}"
    $remoteRuntime = "$($loadGenProfile.RemoteBaseDir)/runtime"
    $qRunDir = ConvertTo-BashSingleQuoted -Value $remoteLoadGenRunDir
    $qRunCfgDir = ConvertTo-BashSingleQuoted -Value "$remoteLoadGenRunDir/config"
    $qRunStatsDir = ConvertTo-BashSingleQuoted -Value "$remoteLoadGenRunDir/statistics"
    $qJavaBin = ConvertTo-BashSingleQuoted -Value "$($loadGenProfile.JavaHome)/bin/java"
    $qLog4jOpt = ConvertTo-BashSingleQuoted -Value "-Dlog4j.configurationFile=$remoteLoadGenRunDir/config/log4j2.xml"
    $qStdoutLog = ConvertTo-BashSingleQuoted -Value "$remoteLoadGenRunDir/client-stdout.log"
    $qStderrLog = ConvertTo-BashSingleQuoted -Value "$remoteLoadGenRunDir/client-stderr.log"
    $qPidFile = ConvertTo-BashSingleQuoted -Value "$remoteLoadGenRunDir/client.pid"
    $qRunsRoot = ConvertTo-BashSingleQuoted -Value "$($loadGenProfile.RemoteBaseDir)/runs"

    Invoke-RemoteSsh -Profile $loadGenProfile -Command "mkdir -p $qRunCfgDir $qRunStatsDir"
    Invoke-RemoteScp -Profile $loadGenProfile -LocalPath (Join-Path $cfgDir 'env.properties') -RemotePath "$remoteLoadGenRunDir/config/env.properties"
    Invoke-RemoteScp -Profile $loadGenProfile -LocalPath (Join-Path $cfgDir 'log4j2.xml') -RemotePath "$remoteLoadGenRunDir/config/log4j2.xml"
    Invoke-RemoteScp -Profile $loadGenProfile -LocalPath $dstMessagesCsv -RemotePath "$remoteLoadGenRunDir/messages.csv"

    $remoteCp = "$remoteLoadGenRunDir/config:$remoteRuntime/classes/simulationclient:$remoteRuntime/classes/util:$remoteRuntime/classes/core:$remoteRuntime/classes/game:$remoteRuntime/classes/protocol:$remoteRuntime/deps/*"
    $qRemoteCp = ConvertTo-BashSingleQuoted -Value $remoteCp
    $remoteLaunch = @(
        'set -euo pipefail;',
        "cd $qRunDir;",
        'ulimit -n 65535 2>/dev/null || true;',
        "nohup $qJavaBin --add-opens java.base/java.lang=ALL-UNNAMED --add-opens java.base/java.util=ALL-UNNAMED -Djdk.xml.elementAttributeLimit=10000 $qLog4jOpt -DpressureDev=true -Dpressure.warmupSeconds=$WarmupSeconds -Dpressure.seed=$Seed -Dpressure.sendInterval=$SendIntervalMs -Dfile.encoding=UTF-8 -Xmx$($loadGenProfile.MaxHeapMb)m -cp $qRemoteCp cn.game.simulation.client.ServerTestContext > $qStdoutLog 2> $qStderrLog < /dev/null &",
        "echo `$! > $qPidFile;",
        "cat $qPidFile"
    ) -join ' '

    Write-OpsLog -Level 'STEP' -Message "[4/6] 在远程压测机 $(Get-SshTarget -Profile $loadGenProfile) 启动 ServerTestContext (Xmx=$($loadGenProfile.MaxHeapMb)m)..."
    $startWall = Get-Date
    $remotePid = ([string]((Invoke-RemoteSshCapture -Profile $loadGenProfile -Command $remoteLaunch) | Select-Object -Last 1)).Trim()
    if ($remotePid -notmatch '^\d+$') {
        throw "远程压测客户端启动返回非法 PID: '$remotePid'（请检查 $remoteLoadGenRunDir/client-stderr.log）"
    }
    Write-OpsLog -Level 'INFO' -Message "远程压测客户端已启动: Host=$($loadGenProfile.SshHost), PID=$remotePid, Dir=$remoteLoadGenRunDir"

    try {
        if ($WarmupSeconds -gt 0) {
            Write-OpsLog -Level 'INFO' -Message "预热等待 ${WarmupSeconds}s..."
            Start-Sleep -Seconds $WarmupSeconds
            $aliveCheck = ([string]((Invoke-RemoteSshCapture -Profile $loadGenProfile -Command "kill -0 $remotePid 2>/dev/null && echo ALIVE || echo EXITED" -AllowFailure) | Select-Object -Last 1)).Trim()
            if ($aliveCheck -ne 'ALIVE') {
                Invoke-RemoteScpDownload -Profile $loadGenProfile -RemotePath "$remoteLoadGenRunDir/client-stdout.log" -LocalPath $clientStdout -AllowFailure
                Invoke-RemoteScpDownload -Profile $loadGenProfile -RemotePath "$remoteLoadGenRunDir/client-stderr.log" -LocalPath $clientStderr -AllowFailure
                throw "远程压测客户端在预热阶段提前退出 (PID=$remotePid)，请检查 $clientStdout 与 $clientStderr"
            }
        }

        Invoke-SteadyStateProfiling

        $maxWaitSec = ($DurationMinutes * 60) + 120
        Write-OpsLog -Level 'INFO' -Message "等待远程压测客户端主循环结束并导出统计 CSV (最长等待 ${maxWaitSec}s)..."
        while ($true) {
            $elapsed = ((Get-Date) - $startWall).TotalSeconds
            $probeCmd = "if ! kill -0 $remotePid 2>/dev/null; then echo STATE=EXITED; elif grep -Fq 'Main loop exited. run=false' $qStdoutLog 2>/dev/null; then find $qRunStatsDir -maxdepth 1 -name '*.csv' -print -quit 2>/dev/null | grep -q . && echo STATE=DONE_WITH_CSV || echo STATE=EXITING; else echo STATE=RUNNING; fi"
            $stateLine = ([string]((Invoke-RemoteSshCapture -Profile $loadGenProfile -Command $probeCmd -AllowFailure) | Select-Object -Last 1)).Trim()
            if ($stateLine -eq 'STATE=EXITED' -or $stateLine -eq 'STATE=DONE_WITH_CSV') {
                Start-Sleep -Seconds 2
                Write-OpsLog -Level 'INFO' -Message "远程压测完成 ($stateLine)，终止残留非守护线程并拉回结果..."
                Invoke-RemoteSsh -Profile $loadGenProfile -Command "kill -TERM $remotePid 2>/dev/null || true; sleep 1; kill -KILL $remotePid 2>/dev/null || true" -AllowFailure
                break
            }
            if ($elapsed -gt $maxWaitSec) {
                Write-OpsLog -Level 'WARN' -Message "远程压测客户端超时 (${maxWaitSec}s)，强制停止 PID=$remotePid"
                Invoke-RemoteSsh -Profile $loadGenProfile -Command "kill -TERM $remotePid 2>/dev/null || true; sleep 2; kill -KILL $remotePid 2>/dev/null || true" -AllowFailure
                $clientExitCode = -1
                break
            }
            Start-Sleep -Seconds 3
        }
    } finally {
        Invoke-RemoteSsh -Profile $loadGenProfile -Command "if [ -f $qPidFile ]; then IFS= read -r p < $qPidFile || true; case `$p in ''|*[!0-9]*) ;; *) kill -KILL `$p 2>/dev/null || true ;; esac; fi" -AllowFailure
        Invoke-RemoteScpDownload -Profile $loadGenProfile -RemotePath "$remoteLoadGenRunDir/client-stdout.log" -LocalPath $clientStdout -AllowFailure
        Invoke-RemoteScpDownload -Profile $loadGenProfile -RemotePath "$remoteLoadGenRunDir/client-stderr.log" -LocalPath $clientStderr -AllowFailure
        Invoke-RemoteScpDownload -Profile $loadGenProfile -RemotePath "$remoteLoadGenRunDir/statistics/*" -LocalPath $statsDir -AllowFailure
        # 自动保留最近 10 次远程运行目录，防止压测机磁盘膨胀
        Invoke-RemoteSsh -Profile $loadGenProfile -Command "find $qRunsRoot -mindepth 1 -maxdepth 1 -type d | sort -r | tail -n +11 | xargs -r -d '\n' rm -rf --" -AllowFailure
    }
} else {
    # ================= 4B. Windows 本机发压回退模式 =================
    Write-OpsLog -Level 'STEP' -Message "[4/6] 在本机启动压测客户端 (ServerTestContext)..."
    $javaExe = if ($profile.JavaHome -and (Test-Path (Join-Path $profile.JavaHome 'bin\java.exe'))) {
        Join-Path $profile.JavaHome 'bin\java.exe'
    } else {
        'java'
    }
    $localHeap = if ($ClientXmxMb -gt 0) { $ClientXmxMb } else { 2048 }
    $cpParts = @(
        $cfgDir,
        (Join-Path $repo 'simulationclient\target\classes'),
        (Join-Path $repo 'util\target\classes'),
        (Join-Path $repo 'core\target\classes'),
        (Join-Path $repo 'game\target\classes'),
        (Join-Path $repo 'protocol\target\classes'),
        (Join-Path $repo 'simulationclient\target\dependency\*')
    )
    $javaArgs = @(
        '--add-opens', 'java.base/java.lang=ALL-UNNAMED',
        '--add-opens', 'java.base/java.util=ALL-UNNAMED',
        '-Djdk.xml.elementAttributeLimit=10000',
        "-Dlog4j.configurationFile=$(Join-Path $cfgDir 'log4j2.xml')",
        '-DpressureDev=true',
        "-Dpressure.warmupSeconds=$WarmupSeconds",
        "-Dpressure.seed=$Seed",
        "-Dpressure.sendInterval=$SendIntervalMs",
        '-Dfile.encoding=UTF-8',
        "-Xmx${localHeap}m",
        '-cp', ($cpParts -join ';'),
        'cn.game.simulation.client.ServerTestContext'
    )

    function Format-StartProcessArg {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Arg)
        if ($Arg.Length -eq 0) { return '""' }
        if ($Arg -notmatch '[\s"]') { return $Arg }
        $escaped = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        return '"' + $escaped + '"'
    }
    $quotedJavaArgs = @($javaArgs | ForEach-Object { Format-StartProcessArg -Arg ([string]$_) })

    $startWall = Get-Date
    $proc = Start-Process -FilePath $javaExe `
        -ArgumentList $quotedJavaArgs `
        -WorkingDirectory $runDir `
        -RedirectStandardOutput $clientStdout `
        -RedirectStandardError $clientStderr `
        -NoNewWindow `
        -PassThru

    try {
        if ($WarmupSeconds -gt 0) {
            Write-OpsLog -Level 'INFO' -Message "客户端已启动 (PID=$($proc.Id))，预热等待 ${WarmupSeconds}s..."
            for ($s = 0; $s -lt $WarmupSeconds; $s++) {
                if ($proc.HasExited) {
                    throw "压测客户端在预热阶段提前退出 (ExitCode=$($proc.ExitCode))，请检查 $clientStdout 与 $clientStderr"
                }
                Start-Sleep -Seconds 1
            }
        }

        Invoke-SteadyStateProfiling

        $maxWaitSec = ($DurationMinutes * 60) + 120
        Write-OpsLog -Level 'INFO' -Message "等待压测客户端主循环结束并导出统计 CSV (最长等待 ${maxWaitSec}s)..."
        $mainLoopExitedAt = $null
        while (-not $proc.HasExited) {
            $elapsed = ((Get-Date) - $startWall).TotalSeconds
            if ($null -eq $mainLoopExitedAt -and (Test-Path $clientStdout)) {
                $tailLines = Get-Content -LiteralPath $clientStdout -Tail 25 -Encoding UTF8 -ErrorAction SilentlyContinue
                if ($tailLines -and ($tailLines -match 'Main loop exited\. run=false')) {
                    $mainLoopExitedAt = Get-Date
                }
            }
            if ($null -ne $mainLoopExitedAt) {
                $hasCsv = (Test-Path $statsDir) -and (@(Get-ChildItem -LiteralPath $statsDir -Filter '*.csv' -File -ErrorAction SilentlyContinue).Count -gt 0)
                $sinceExit = ((Get-Date) - $mainLoopExitedAt).TotalSeconds
                if (($hasCsv -and $sinceExit -ge 3) -or $sinceExit -ge 15) {
                    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                    break
                }
            }
            if ($elapsed -gt $maxWaitSec) {
                Write-OpsLog -Level 'WARN' -Message "压测客户端超时 (${maxWaitSec}s)，强制终止 PID=$($proc.Id)"
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                $clientExitCode = -1
                break
            }
            Start-Sleep -Seconds 2
        }
    } finally {
        if (-not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

$endWall = Get-Date
$elapsedTotalSec = [math]::Round(($endWall - $startWall).TotalSeconds, 2)

# 拉取服务端进程内 I/O 遥测快照（云 DB/Redis 放大系数、HikariCP、邮箱积压等，若已部署），拉取后自动关闭窗口恢复零开销常态
if (-not [string]::IsNullOrWhiteSpace($gmConsoleUrl)) {
    $perfRes = Invoke-GmPerfApi -BaseUrl $gmConsoleUrl -Method 'GET' -Path '/gm-console/api/ops/perf'
    if ($null -ne $perfRes -and $null -ne $perfRes.PSObject.Properties['data']) {
        $serverTelemetry = $perfRes.data
        [System.IO.File]::WriteAllText((Join-Path $profDir 'server-telemetry.json'), ($serverTelemetry | ConvertTo-Json -Depth 10), $utf8NoBom)
        Write-OpsLog -Level 'INFO' -Message "已采集服务端进程内 I/O 遥测快照 -> $(Join-Path $profDir 'server-telemetry.json')"
        $null = Invoke-GmPerfApi -BaseUrl $gmConsoleUrl -Method 'POST' -Path '/gm-console/api/ops/perf/reset' -BodyJson '{"enabled":false}'
    }
}

# 6. 汇总客户端 CSV + 服务端 profile/summary.json + 服务端遥测 + 基线对比 -> perf-report.json & PERF_REPORT.md
Write-OpsLog -Level 'STEP' -Message "[6/6] 聚合压测与服务端采样报告..."

$csvFiles = @()
if (Test-Path $statsDir) {
    $csvFiles = @(Get-ChildItem -LiteralPath $statsDir -Filter '*.csv' -File | Where-Object { $_.Name -notlike '*-slowMessage.csv' } | Sort-Object LastWriteTime -Descending)
}

$protocolStats = @()
$totalRequests = [long]0
$totalResponses = [long]0
$weightedAvgSum = 0.0
$maxP99 = 0.0
$maxP90 = 0.0
$maxP50 = 0.0
$bizMaxP99 = 0.0

if ($csvFiles.Count -gt 0) {
    $latestCsv = $csvFiles[0].FullName
    $rows = Import-Csv -LiteralPath $latestCsv -Encoding UTF8
    foreach ($r in $rows) {
        $msgName = [string]$r.'消息号'
        if ([string]::IsNullOrWhiteSpace($msgName)) { continue }
        $req = [long]$r.'请求数量'
        $resp = [long]$r.'响应数量'
        $rateStr = ([string]$r.'响应率').Replace('%', '').Trim()
        $rate = if ($rateStr -as [double]) { [double]$rateStr } else { 0.0 }
        $minMs = [double]$r.'最小响应'
        $maxMs = [double]$r.'最大响应'
        $avgMs = [double]$r.'平均响应'
        $p50 = [double]$r.'50%分位'
        $p75 = [double]$r.'75%分位'
        $p90 = [double]$r.'90%分位'
        $p99 = [double]$r.'99%分位'

        $totalRequests += $req
        $totalResponses += $resp
        $weightedAvgSum += ($avgMs * $resp)
        if ($p99 -gt $maxP99) { $maxP99 = $p99 }
        if ($p90 -gt $maxP90) { $maxP90 = $p90 }
        if ($p50 -gt $maxP50) { $maxP50 = $p50 }
        if ($msgName -ne 'PlayerLoginRequest_01000001' -and $p99 -gt $bizMaxP99) { $bizMaxP99 = $p99 }

        $protocolStats += [ordered]@{
            message      = $msgName
            requests     = $req
            responses    = $resp
            responseRate = $rate
            minMs        = $minMs
            maxMs        = $maxMs
            avgMs        = $avgMs
            p50Ms        = $p50
            p75Ms        = $p75
            p90Ms        = $p90
            p99Ms        = $p99
        }
    }
}

$overallRespRate = if ($totalRequests -gt 0) { [math]::Round(($totalResponses / [double]$totalRequests) * 100.0, 2) } else { 0.0 }
$overallAvgMs = if ($totalResponses -gt 0) { [math]::Round($weightedAvgSum / [double]$totalResponses, 2) } else { 0.0 }

$loginSuccess = $null
$loginFail = $null
$steadyWindowSec = $null
$warmupExcluded = [long]0
$totalResends = [long]0
$readyBots = $null
if (Test-Path $clientStdout) {
    $stdoutLines = Get-Content -LiteralPath $clientStdout -ErrorAction SilentlyContinue
    $monLine = $stdoutLines | Where-Object { $_ -match '\[Login Monitor\].*Success:\s*(\d+),\s*Fail:\s*(\d+)' } | Select-Object -Last 1
    if ($monLine -and $monLine -match 'Success:\s*(\d+),\s*Fail:\s*(\d+)') {
        $loginSuccess = [int]$Matches[1]
        $loginFail = [int]$Matches[2]
    }
    $sumLine = $stdoutLines | Where-Object { $_ -match '\[LoadGen Summary\]' } | Select-Object -Last 1
    if ($sumLine -and $sumLine -match 'steadyWindowSec=([0-9.]+),\s*steadyRequests=(\d+),\s*steadyResponses=(\d+),\s*warmupExcluded=(\d+),\s*totalResends=(\d+),\s*readyBots=(\d+)') {
        $steadyWindowSec = [double]$Matches[1]
        $warmupExcluded = [long]$Matches[4]
        $totalResends = [long]$Matches[5]
        $readyBots = [int]$Matches[6]
    }
}

$effectiveDurationSec = if ($null -ne $steadyWindowSec -and $steadyWindowSec -ge 1.0) {
    $steadyWindowSec
} else {
    [math]::Max(($DurationMinutes * 60.0) - [double]$WarmupSeconds, 1.0)
}
$actualSendRps = [math]::Round($totalRequests / $effectiveDurationSec, 2)
$overallRps = [math]::Round($totalResponses / $effectiveDurationSec, 2)

# 计算理论稳态发包速率上限（业务包 + 3s 一次心跳包）与发压端饱和检测
$botBizCapRps = [double]$BotCount * (1000.0 / [double]$BotSendIntervalMs)
$botHeartbeatRps = [double]$BotCount * (1.0 / 3.0)
$expectedSendRps = if ($SendIntervalMs -gt 0) {
    [math]::Round([math]::Min($botBizCapRps, (1000.0 / [double]$SendIntervalMs)) + $botHeartbeatRps, 2)
} else {
    [math]::Round($botBizCapRps + $botHeartbeatRps, 2)
}
$sendAchieveRatioPct = if ($expectedSendRps -gt 0) {
    [math]::Round(($actualSendRps / $expectedSendRps) * 100.0, 2)
} else {
    100.0
}
$loadGenSaturated = ($overallAvgMs -lt ($BotSendIntervalMs * 0.25)) -and ($expectedSendRps -gt 0) -and ($sendAchieveRatioPct -lt 85.0)

$serverProfile = $null
$localSummaryJson = Join-Path $profDir 'summary.json'
if (Test-Path $localSummaryJson) {
    $serverProfile = Get-Content -LiteralPath $localSummaryJson -Raw -Encoding UTF8 | ConvertFrom-Json
}

$comparison = $null
if (-not [string]::IsNullOrWhiteSpace($BaselineReport) -and (Test-Path $BaselineReport)) {
    $base = Get-Content -LiteralPath $BaselineReport -Raw -Encoding UTF8 | ConvertFrom-Json
    $baseRps = [double]$base.client.overallRps
    $baseAvg = [double]$base.client.weightedAvgMs
    $baseMaxP99 = [double]$base.client.maxProtocolP99Ms
    $baseRespRate = [double]$base.client.responseRatePercent
    $comparison = [ordered]@{
        baselinePath       = (Resolve-Path -LiteralPath $BaselineReport).Path
        baselineTag        = $base.config.tag
        rpsDelta           = [math]::Round($overallRps - $baseRps, 2)
        rpsChangePercent   = if ($baseRps -gt 0) { [math]::Round((($overallRps - $baseRps) / $baseRps) * 100.0, 2) } else { $null }
        avgMsDelta         = [math]::Round($overallAvgMs - $baseAvg, 2)
        avgMsChangePercent = if ($baseAvg -gt 0) { [math]::Round((($overallAvgMs - $baseAvg) / $baseAvg) * 100.0, 2) } else { $null }
        maxP99DeltaMs      = [math]::Round($maxP99 - $baseMaxP99, 2)
        respRateDeltaPct   = [math]::Round($overallRespRate - $baseRespRate, 2)
    }
}

$topSlowProtocols = @($protocolStats | Sort-Object -Property p99Ms -Descending | Select-Object -First 15)

function Get-OptionalPropValue {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -ne $Obj -and $Obj.PSObject.Properties[$Name]) {
        return $Obj.PSObject.Properties[$Name].Value
    }
    return $Default
}

# 计算单请求资源成本（效率核心标尺：cpuMsPerRequest / sqlPerRequest / redisPerRequest / rpcPerRequest）与服务端异常增量
$windowCpuMs = $null
$windowWallMs = $null
$windowCpuPct = $null
$errorLogDelta = 0
$warnLogDelta = 0
$timeoutLogDelta = 0
if ($serverProfile -and $serverProfile.PSObject.Properties['os'] -and $serverProfile.os.PSObject.Properties['window'] -and $null -ne $serverProfile.os.window) {
    $osWin = $serverProfile.os.window
    $windowCpuMs = Get-OptionalPropValue -Obj $osWin -Name 'cpuMs'
    $windowWallMs = Get-OptionalPropValue -Obj $osWin -Name 'wallMs'
    $windowCpuPct = Get-OptionalPropValue -Obj $osWin -Name 'windowCpuPercent'
    $rawErrDelta = Get-OptionalPropValue -Obj $osWin -Name 'errorLogDelta'
    $rawWarnDelta = Get-OptionalPropValue -Obj $osWin -Name 'warnLogDelta'
    $rawTimeoutDelta = Get-OptionalPropValue -Obj $osWin -Name 'timeoutLogDelta'
    if ($null -ne $rawErrDelta) { $errorLogDelta = [int]$rawErrDelta }
    if ($null -ne $rawWarnDelta) { $warnLogDelta = [int]$rawWarnDelta }
    if ($null -ne $rawTimeoutDelta) { $timeoutLogDelta = [int]$rawTimeoutDelta }
}

$telemetryWindowReqs = $null
$sqlPerReq = $null
$redisPerReq = $null
$rpcPerReq = $null
if ($serverTelemetry -and $serverTelemetry.PSObject.Properties['amplification'] -and $null -ne $serverTelemetry.amplification) {
    $amp = $serverTelemetry.amplification
    $rawWinReqs = Get-OptionalPropValue -Obj $amp -Name 'windowRequests'
    $rawSqlPerReq = Get-OptionalPropValue -Obj $amp -Name 'sqlPerRequest'
    $rawRedisPerReq = Get-OptionalPropValue -Obj $amp -Name 'redisPerRequest'
    $rawRpcPerReq = Get-OptionalPropValue -Obj $amp -Name 'rpcPerRequest'
    if ($null -ne $rawWinReqs) { $telemetryWindowReqs = [long]$rawWinReqs }
    if ($null -ne $rawSqlPerReq) { $sqlPerReq = [double]$rawSqlPerReq }
    if ($null -ne $rawRedisPerReq) { $redisPerReq = [double]$rawRedisPerReq }
    if ($null -ne $rawRpcPerReq) { $rpcPerReq = [double]$rawRpcPerReq }
}

$estimatedProfileWindowReqs = if ($windowWallMs -and $windowWallMs -gt 0) {
    [math]::Round($actualSendRps * ($windowWallMs / 1000.0), 2)
} else {
    [math]::Round($actualSendRps * [double]$ProfileDurationSeconds, 2)
}
# 注意：profile.sh JFR 窗口时长为 ProfileDurationSeconds，而 serverTelemetry 覆盖 [预热结束 -> 压测结束]；计算 cpuMsPerRequest 按 JFR 窗口内实际请求数对齐
$cpuMsPerRequest = if ($null -ne $windowCpuMs -and $estimatedProfileWindowReqs -gt 0) {
    [math]::Round(([double]$windowCpuMs / [double]$estimatedProfileWindowReqs), 4)
} else {
    $null
}

$report = [ordered]@{
    schemaVersion   = '1.2'
    generatedAt     = (Get-Date).ToString('o')
    build           = [ordered]@{
        gitHead          = $gitHead
        gitShortHead     = $gitShortHead
        gitDirty         = $gitDirty
        gitDiffSha256    = $gitDiffSha256
        buildFingerprint = $buildFingerprint
    }
    config          = [ordered]@{
        env                    = $Env
        tag                    = $safeTag
        runnerMode             = $effectiveRunnerMode
        loadGenHost            = if ($loadGenProfile) { $loadGenProfile.SshHost } else { 'localhost' }
        loginServerUrl         = $effectiveLoginUrl
        gameServerId           = $effectiveGameId
        profileService         = $ProfileService
        profileSettings        = $ProfileSettings
        methodTiming           = $MethodTiming
        restartBeforeRun       = [bool]$RestartBeforeRun
        botCount               = $BotCount
        botIdStart             = $BotIdStart
        seed                   = $Seed
        loginConcurrency       = $LoginConcurrency
        loginIntervalMs        = $LoginIntervalMs
        sendIntervalMs         = $SendIntervalMs
        botSendIntervalMs      = $BotSendIntervalMs
        durationMinutes        = $DurationMinutes
        warmupSeconds          = $WarmupSeconds
        profileDurationSeconds = $ProfileDurationSeconds
        singleMessage          = $SingleMessage
        msgGroup               = $MsgGroup
        protocolFilter         = $ProtocolFilter
    }
    execution       = [ordered]@{
        elapsedWallSec      = $elapsedTotalSec
        steadyWindowSec     = [math]::Round($effectiveDurationSec, 2)
        clientExitCode      = $clientExitCode
        profileCaptured     = $profileRan
        profileError        = $profileError
        remoteProfileDir    = $remoteProfileDir
        remoteLoadGenRunDir = $remoteLoadGenRunDir
        outputDir           = $runDir
    }
    efficiency      = [ordered]@{
        cpuMsPerRequest            = $cpuMsPerRequest
        windowCpuMs                = $windowCpuMs
        windowCpuPercent           = $windowCpuPct
        estimatedProfileWindowReqs = $estimatedProfileWindowReqs
        telemetryWindowRequests    = $telemetryWindowReqs
        sqlPerRequest              = $sqlPerReq
        redisPerRequest            = $redisPerReq
        rpcPerRequest              = $rpcPerReq
        serverErrorLogDelta        = $errorLogDelta
        serverWarnLogDelta         = $warnLogDelta
        serverTimeoutLogDelta      = $timeoutLogDelta
    }
    client          = [ordered]@{
        loginSuccess        = $loginSuccess
        loginFail           = $loginFail
        readyBots           = $readyBots
        warmupExcluded      = $warmupExcluded
        totalResends        = $totalResends
        totalRequests       = $totalRequests
        totalResponses      = $totalResponses
        responseRatePercent = $overallRespRate
        expectedSendRps     = $expectedSendRps
        actualSendRps       = $actualSendRps
        sendAchieveRatioPct = $sendAchieveRatioPct
        loadGenSaturated    = $loadGenSaturated
        overallRps          = $overallRps
        weightedAvgMs       = $overallAvgMs
        maxProtocolP50Ms    = $maxP50
        maxProtocolP90Ms    = $maxP90
        maxProtocolP99Ms    = $maxP99
        bizMaxProtocolP99Ms = $bizMaxP99
        protocolCount       = $protocolStats.Count
        csvFiles            = @($csvFiles | ForEach-Object { $_.FullName })
        topSlowProtocols    = $topSlowProtocols
        protocols           = $protocolStats
    }
    serverTelemetry = $serverTelemetry
    serverProfile   = $serverProfile
    comparison      = $comparison
}

$reportJsonPath = Join-Path $runDir 'perf-report.json'
[System.IO.File]::WriteAllText($reportJsonPath, ($report | ConvertTo-Json -Depth 12), $utf8NoBom)

$md = [System.Collections.Generic.List[string]]::new()
$md.Add("# Load Test & Profile Report: ``$safeTag``")
$md.Add("")
$md.Add("- **Runner / Env**: ``$runnerLabel`` -> ``$Env`` | Login: ``$effectiveLoginUrl`` | GameId: ``$effectiveGameId`` | Profiled: ``$ProfileService``")
$md.Add("- **Build / Config**: Fingerprint=``$buildFingerprint``, Seed=``$Seed``, SendInterval=``${SendIntervalMs}ms``, Warmup=``${WarmupSeconds}s`` (Steady=``$([math]::Round($effectiveDurationSec, 2))s``, WarmupExcluded=``$warmupExcluded``)")
$md.Add("- **Workload**: Bots=``$BotCount`` (StartId=``$BotIdStart``), Concurrency=``$LoginConcurrency``, BotSendInterval=``${BotSendIntervalMs}ms``, Duration=``${DurationMinutes}m`` (Wall=``${elapsedTotalSec}s``)")
$md.Add("- **Client Summary (Steady Window)**: TotalReq=``$totalRequests``, TotalResp=``$totalResponses``, RespRate=``${overallRespRate}%``, SendRps=``$actualSendRps / $expectedSendRps ($sendAchieveRatioPct%)``, Saturated=``$loadGenSaturated``, Resends=``$totalResends``, Throughput=``${overallRps} RPS``, WeightedAvg=``${overallAvgMs} ms``, BizMaxP99=``${bizMaxP99} ms``")
$md.Add("- **Per-Request Efficiency & Guardrails**: CPU=``$cpuMsPerRequest ms/req`` (WindowCPU=``$windowCpuPct%``), SQL/Req=``$sqlPerReq``, Redis/Req=``$redisPerReq``, RPC/Req=``$rpcPerReq``, ServerLogΔ(ERR/WARN/Timeout)=``$errorLogDelta/$warnLogDelta/$timeoutLogDelta``")
if ($null -ne $loginSuccess) {
    $md.Add("- **Login Summary**: Success=``$loginSuccess``, Fail=``$loginFail``")
}
$md.Add("")

if ($comparison) {
    $md.Add("## Baseline Comparison (vs ``$($comparison.baselineTag)``)")
    $md.Add("| Metric | Delta | Change % |")
    $md.Add("|---|---|---|")
    $md.Add("| Throughput (RPS) | $($comparison.rpsDelta) | $($comparison.rpsChangePercent)% |")
    $md.Add("| Weighted Avg Latency (ms) | $($comparison.avgMsDelta) | $($comparison.avgMsChangePercent)% |")
    $md.Add("| Max Protocol P99 (ms) | $($comparison.maxP99DeltaMs) | - |")
    $md.Add("| Response Rate (%) | $($comparison.respRateDeltaPct)% | - |")
    $md.Add("")
}

if ($topSlowProtocols.Count -gt 0) {
    $md.Add("## Top Slow Protocols (by P99)")
    $md.Add("| Protocol | Req | Resp | Rate% | Avg(ms) | P50(ms) | P90(ms) | P99(ms) | Max(ms) |")
    $md.Add("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    foreach ($p in $topSlowProtocols) {
        $md.Add("| ``$($p.message)`` | $($p.requests) | $($p.responses) | $($p.responseRate)% | $($p.avgMs) | $($p.p50Ms) | $($p.p90Ms) | $($p.p99Ms) | $($p.maxMs) |")
    }
    $md.Add("")
}

if ($serverTelemetry) {
    $md.Add("## Server In-Process Telemetry (Cloud DB / Redis / Mailbox / RPC)")
    if ($serverTelemetry.PSObject.Properties['amplification']) {
        $amp = $serverTelemetry.amplification
        $md.Add("- **I/O Amplification (per request)**: Requests=``$($amp.windowRequests)``, SQL/Req=``$($amp.sqlPerRequest)``, Redis/Req=``$($amp.redisPerRequest)``, CrossRPC/Req=``$($amp.rpcPerRequest)``")
    }
    if ($serverTelemetry.PSObject.Properties['hikariPool'] -and $null -ne $serverTelemetry.hikariPool) {
        $hp = $serverTelemetry.hikariPool
        $md.Add("- **MySQL HikariCP Pool**: active=``$($hp.activeConnections)``, idle=``$($hp.idleConnections)``, total=``$($hp.totalConnections)``, awaiting=``$($hp.threadsAwaitingConnection)``")
    }
    if ($serverTelemetry.PSObject.Properties['ioStats']) {
        $io = $serverTelemetry.ioStats
        $md.Add("- **SQL Window**: count=``$($io.sql.count)``, errors=``$($io.sql.errors)``, avgMs=``$($io.sql.avgMs)``, maxMs=``$($io.sql.maxMs)``, over10ms=``$($io.sql.over10ms)``")
        $md.Add("- **Redis Window**: count=``$($io.redis.count)``, errors=``$($io.redis.errors)``, avgMs=``$($io.redis.avgMs)``, maxMs=``$($io.redis.maxMs)``, over10ms=``$($io.redis.over10ms)``")
        $md.Add("- **Cross/Login RPC Window**: count=``$($io.rpc.count)``, errors=``$($io.rpc.errors)``, avgMs=``$($io.rpc.avgMs)``, maxMs=``$($io.rpc.maxMs)``, over10ms=``$($io.rpc.over10ms)``")
    }
    if ($serverTelemetry.PSObject.Properties['mailboxes'] -and $null -ne $serverTelemetry.mailboxes) {
        $mb = $serverTelemetry.mailboxes
        $md.Add("- **Actor Mailboxes**: active=``$($mb.activeMailboxes)``, totalQueued=``$($mb.totalQueuedTasks)``, maxQueueDepth=``$($mb.maxQueueDepth)``, timeoutTasks=``$($mb.totalTimeoutTasks)``")
    }
    $md.Add("")
}

if ($serverProfile) {
    $md.Add("## Server Profile Highlights (``$ProfileService``)")
    $md.Add("- **OS Pre -> Post**: CPU ``$($serverProfile.os.pre.cpuPercent)% -> $($serverProfile.os.post.cpuPercent)%``, RSS ``$($serverProfile.os.pre.rssMB) MB -> $($serverProfile.os.post.rssMB) MB``, Load ``$($serverProfile.os.post.loadavg)``")
    $md.Add("- **GC Window**: pauses=``$($serverProfile.gc.gcPauseCount)``, total=``$($serverProfile.gc.gcTotalPauseMs) ms``, p95=``$($serverProfile.gc.gcP95PauseMs) ms``, max=``$($serverProfile.gc.gcMaxPauseMs) ms``, ratio=``$($serverProfile.gc.gcPauseRatioPercent)%``")
    $vt = if ($serverProfile.virtualThreads.mid) { $serverProfile.virtualThreads.mid } else { $serverProfile.virtualThreads.end }
    if ($vt) {
        $md.Add("- **Threads**: total=``$($vt.totalThreads)`` (Platform=``$($vt.platformThreads)``, Virtual=``$($vt.virtualThreads)``), Pinned/Monitor-Holding VT=``$(@($vt.virtualWithMonitorsOrBlocked).Count)``")
    }
    $md.Add("- **Full Server Profile Markdown**: ``$($profDir)\SUMMARY.md``")
    $md.Add("")
}

$reportMdPath = Join-Path $runDir 'PERF_REPORT.md'
[System.IO.File]::WriteAllText($reportMdPath, ($md -join "`n"), $utf8NoBom)

Write-OpsLog -Level 'INFO' -Message "压测报告已生成: $reportJsonPath"
Write-OpsLog -Level 'INFO' -Message "Markdown 摘要 : $reportMdPath"
Write-Output "PERF_REPORT_JSON=$reportJsonPath"
Write-Output "PERF_REPORT_MD=$reportMdPath"
