<#
.SYNOPSIS
    game-ops 标准化压测 + Linux 并发性能采样编排器 (Windows -> Linux test)

.DESCRIPTION
    在不修改源码仓库中 env.properties / messages.csv 的前提下：
    1. 硬拦截生产环境 (IsProduction = $true)
    2. 校检目标 Linux 环境各服务健康状态
    3. 在隔离目录中生成压测配置，启动 simulationclient (ServerTestContext)
    4. 预热结束后并发触发 Linux 端 profile.sh capture（JDK 25 JFR + CPU-Time + 虚拟线程 JSON + GC）
    5. 等待压测自然收尾、拉取远程采样摘要，合并客户端延迟 CSV 与服务端画像为：
       - perf-report.json（机器可读，供 AI 闭环对比）
       - PERF_REPORT.md（人类/AI 可直接阅读的汇总与基线对比报告）

.EXAMPLE
    .\deploy\run-loadtest.ps1 -Env test -Tag baseline -BotCount 20 -DurationMinutes 1 -WarmupSeconds 15 -ProfileDurationSeconds 25
    .\deploy\run-loadtest.ps1 -Env test -Tag iter1 -BotCount 20 -DurationMinutes 1 -BaselineReport "..\.ai-workspace\.runtime\perf\...\perf-report.json"

.NOTES
    @author shuyongqiang
#>

[CmdletBinding()]
param(
    [string]$Env = 'test',
    [string]$Tag = 'loadtest',

    [ValidateSet('gameserver', 'crossserver', 'loginserver', 'none')]
    [string]$ProfileService = 'gameserver',

    [ValidateRange(1, 5000)]
    [int]$BotCount = 20,

    [int]$BotIdStart = 0,

    [ValidateRange(1, 256)]
    [int]$LoginConcurrency = 8,

    [ValidateRange(1, 10000)]
    [int]$LoginIntervalMs = 20,

    [ValidateRange(1, 10000)]
    [int]$SendIntervalMs = 10,

    [ValidateRange(200, 60000)]
    [int]$BotSendIntervalMs = 500,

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
if ($profile.IsProduction -or $Env -ieq 'prod') {
    throw "安全拦截：严禁对生产环境 [$Env] 运行压测！"
}

$repo = $profile.GameRepoPath
if ([string]::IsNullOrWhiteSpace($repo) -or -not (Test-Path (Join-Path $repo 'pom.xml'))) {
    throw "未找到游戏服务端代码仓库 (GameRepoPath=$repo)"
}

$effectiveLoginUrl = if (-not [string]::IsNullOrWhiteSpace($LoginServerUrl)) {
    $LoginServerUrl.TrimEnd('/')
} elseif ($profile.ContainsKey('LoginServerUrl') -and -not [string]::IsNullOrWhiteSpace($profile.LoginServerUrl)) {
    $profile.LoginServerUrl.TrimEnd('/')
} else {
    "http://$($profile.SshHost):9390"
}

$effectiveGameId = if (-not [string]::IsNullOrWhiteSpace($GameServerId)) {
    $GameServerId
} elseif ($profile.ContainsKey('DefaultGameServerId') -and -not [string]::IsNullOrWhiteSpace($profile.DefaultGameServerId)) {
    $profile.DefaultGameServerId
} else {
    'game_test'
}

if ($BotIdStart -le 0) {
    # 使用时间戳生成默认无冲突机器人起始号（避开正式测试号段）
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

Write-OpsLog -Level 'STEP' -Message "========== 压测编排启动 (Env=$Env, Tag=$safeTag) =========="
Write-OpsLog -Level 'INFO' -Message "Target Login : $effectiveLoginUrl (GameId=$effectiveGameId)"
Write-OpsLog -Level 'INFO' -Message "Load Config  : Bots=$BotCount (StartId=$BotIdStart), Concurrency=$LoginConcurrency, BotSendInterval=${BotSendIntervalMs}ms, Duration=${DurationMinutes}m"
Write-OpsLog -Level 'INFO' -Message "Profiling    : Service=$ProfileService, Warmup=${WarmupSeconds}s, ProfileDuration=${ProfileDurationSeconds}s, Settings=$ProfileSettings"
Write-OpsLog -Level 'INFO' -Message "Output Dir   : $runDir"

if ($DryRun) {
    Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] 跳过健康检查、编译、执行与远程采样"
    exit 0
}

# 1. 健康检查
if (-not $SkipHealthCheck) {
    Write-OpsLog -Level 'STEP' -Message "[1/6] 校验 Linux 目标环境服务健康状态..."
    Invoke-RemoteSsh -Profile $profile -Command "bash '$remoteBin/serverctl.sh' all health --env '$Env'"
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

# 3. 准备隔离运行目录（不污染仓库内 env.properties / messages.csv）
Write-OpsLog -Level 'STEP' -Message "[3/6] 生成隔离压测配置目录..."
$cfgDir = Join-Path $runDir 'config'
$profDir = Join-Path $runDir 'profile'
New-Item -ItemType Directory -Force -Path $cfgDir, $profDir | Out-Null

$envPropsContent = @"
logbackFile=logback.xml
initLogback=false
argsFile=applicationContext-gameserver.xml
game.server.id=$effectiveGameId
login.server.url=$effectiveLoginUrl
user.name=
user.pwd=
wechat.token=token
game.server.version=1.0.1
dev=true
login=true
msgGroup=$MsgGroup
singleMessage=$SingleMessage
botIdStart=$BotIdStart
botCount=$BotCount
loginConcurrency=$LoginConcurrency
loginInterval=$LoginIntervalMs
sendInterval=$SendIntervalMs
botSendInterval=$BotSendIntervalMs
messageStatisticsInterval=$DurationMinutes
botRunTimeMax=$DurationMinutes
"@
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $cfgDir 'env.properties'), $envPropsContent, $utf8NoBom)

$srcMessagesCsv = Join-Path $repo 'simulationclient\messages.csv'
if (-not (Test-Path $srcMessagesCsv)) {
    throw "未找到协议配置文件: $srcMessagesCsv"
}
$dstMessagesCsv = Join-Path $runDir 'messages.csv'
if ([string]::IsNullOrWhiteSpace($ProtocolFilter)) {
    Copy-Item -LiteralPath $srcMessagesCsv -Destination $dstMessagesCsv -Force
} else {
    $allLines = [System.IO.File]::ReadAllLines($srcMessagesCsv, [System.Text.Encoding]::UTF8)
    $filtered = [System.Collections.Generic.List[string]]::new()
    if ($allLines.Length -gt 0) { $filtered.Add($allLines[0]) }
    for ($i = 1; $i -lt $allLines.Length; $i++) {
        if ($allLines[$i] -match $ProtocolFilter) {
            $filtered.Add($allLines[$i])
        }
    }
    if ($filtered.Count -le 1) {
        throw "ProtocolFilter='$ProtocolFilter' 未匹配到任何协议行"
    }
    [System.IO.File]::WriteAllLines($dstMessagesCsv, $filtered, $utf8NoBom)
    Write-OpsLog -Level 'INFO' -Message "ProtocolFilter 已筛选 $($filtered.Count - 1) 条协议写入 $dstMessagesCsv"
}

# 复制 log4j2.xml（如存在）
$srcLog4j = Join-Path $repo 'simulationclient\log4j2.xml'
if (Test-Path $srcLog4j) {
    Copy-Item -LiteralPath $srcLog4j -Destination (Join-Path $runDir 'log4j2.xml') -Force
}

# 4. 构造 classpath 并异步启动 ServerTestContext
Write-OpsLog -Level 'STEP' -Message "[4/6] 启动压测客户端 (ServerTestContext)..."
$javaExe = if ($profile.JavaHome -and (Test-Path (Join-Path $profile.JavaHome 'bin\java.exe'))) {
    Join-Path $profile.JavaHome 'bin\java.exe'
} else {
    'java'
}

$cpParts = @(
    $cfgDir,
    (Join-Path $repo 'simulationclient\target\classes'),
    (Join-Path $repo 'util\target\classes'),
    (Join-Path $repo 'core\target\classes'),
    (Join-Path $repo 'game\target\classes'),
    (Join-Path $repo 'protocol\target\classes'),
    (Join-Path $repo 'simulationclient\target\lib\*'),
    (Join-Path $repo 'simulationclient\target\dependency\*')
)
$classPath = $cpParts -join ';'

$javaArgs = @(
    '--add-opens', 'java.base/java.lang=ALL-UNNAMED',
    '--add-opens', 'java.base/java.util=ALL-UNNAMED',
    '-Djdk.xml.elementAttributeLimit=0',
    '-Djdk.xml.entityExpansionLimit=0',
    '-Djdk.xml.totalEntitySizeLimit=0',
    '-DpressureDev=true',
    '-Dfile.encoding=UTF-8',
    '-Xmx2048m',
    '-cp', $classPath,
    'cn.game.simulation.client.ServerTestContext'
)

$clientStdout = Join-Path $runDir 'client-stdout.log'
$clientStderr = Join-Path $runDir 'client-stderr.log'
$startWall = Get-Date

$proc = Start-Process -FilePath $javaExe `
    -ArgumentList $javaArgs `
    -WorkingDirectory $runDir `
    -RedirectStandardOutput $clientStdout `
    -RedirectStandardError $clientStderr `
    -NoNewWindow `
    -PassThru

$profileRan = $false
$profileError = $null
$remoteProfileDir = $null

try {
    # 等待预热窗口（同时监控客户端进程是否提前崩溃）
    if ($WarmupSeconds -gt 0) {
        Write-OpsLog -Level 'INFO' -Message "客户端已启动 (PID=$($proc.Id))，预热等待 ${WarmupSeconds}s..."
        for ($s = 0; $s -lt $WarmupSeconds; $s++) {
            if ($proc.HasExited) {
                throw "压测客户端在预热阶段提前退出 (ExitCode=$($proc.ExitCode))，请检查 $clientStdout 与 $clientStderr"
            }
            Start-Sleep -Seconds 1
        }
    }

    # 5. 稳态负载下触发远程 Linux 性能采样
    if ($ProfileService -ne 'none') {
        Write-OpsLog -Level 'STEP' -Message "[5/6] 并发触发 Linux 端性能采样 (Service=$ProfileService, Duration=${ProfileDurationSeconds}s)..."
        $profFlags = @($ProfileService, 'capture', '--env', $Env, '--duration', "$ProfileDurationSeconds", '--settings', $ProfileSettings, '--tag', "'$safeTag'")
        if (-not [string]::IsNullOrWhiteSpace($MethodTiming)) {
            $profFlags += @('--method-timing', "'$MethodTiming'")
        }
        $profCmd = "bash '$remoteBin/profile.sh' $($profFlags -join ' ')"
        try {
            $profOut = Invoke-RemoteSshCapture -Profile $profile -Command $profCmd
            foreach ($ln in $profOut) { Write-Host $ln }
            $dirLine = $profOut | Where-Object { $_ -like 'PROFILE_DIR=*' } | Select-Object -Last 1
            if ($dirLine) {
                $remoteProfileDir = $dirLine.Substring('PROFILE_DIR='.Length).Trim()
                Invoke-RemoteScpDownload -Profile $profile -RemotePath "$remoteProfileDir/summary.json" -LocalPath (Join-Path $profDir 'summary.json') -AllowFailure
                Invoke-RemoteScpDownload -Profile $profile -RemotePath "$remoteProfileDir/SUMMARY.md" -LocalPath (Join-Path $profDir 'SUMMARY.md') -AllowFailure
                if ($PullJfr) {
                    Invoke-RemoteScpDownload -Profile $profile -RemotePath "$remoteProfileDir/recording.jfr" -LocalPath (Join-Path $profDir 'recording.jfr') -AllowFailure
                    Invoke-RemoteScpDownload -Profile $profile -RemotePath "$remoteProfileDir/vthreads-mid.json" -LocalPath (Join-Path $profDir 'vthreads-mid.json') -AllowFailure
                    Invoke-RemoteScpDownload -Profile $profile -RemotePath "$remoteProfileDir/vthreads-end.json" -LocalPath (Join-Path $profDir 'vthreads-end.json') -AllowFailure
                }
            }
            $profileRan = $true
        } catch {
            $profileError = $_.Exception.Message
            Write-OpsLog -Level 'WARN' -Message "远程采样失败（继续等待压测客户端收尾）: $profileError"
        }
    }

    # 等待压测客户端主循环结束并导出 statistics/*.csv
    # 注：ServerTestContext 退出 main() 后 Netty 非守护线程不会自动终止 JVM，因此检测到 "Main loop exited. run=false" 且 CSV 落盘后即可收尾
    $maxWaitSec = ($DurationMinutes * 60) + 120
    Write-OpsLog -Level 'INFO' -Message "等待压测客户端主循环结束并导出统计 CSV (最长等待 ${maxWaitSec}s)..."
    $mainLoopExitedAt = $null
    $statsDirCheck = Join-Path $runDir 'statistics'
    while (-not $proc.HasExited) {
        $elapsed = ((Get-Date) - $startWall).TotalSeconds
        if ($null -eq $mainLoopExitedAt -and (Test-Path $clientStdout)) {
            $tailLines = Get-Content -LiteralPath $clientStdout -Tail 25 -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($tailLines -and ($tailLines -match 'Main loop exited\. run=false')) {
                $mainLoopExitedAt = Get-Date
                Write-OpsLog -Level 'INFO' -Message "检测到压测主循环已结束，等待统计 CSV 落盘..."
            }
        }
        if ($null -ne $mainLoopExitedAt) {
            $hasCsv = (Test-Path $statsDirCheck) -and (@(Get-ChildItem -LiteralPath $statsDirCheck -Filter '*.csv' -File -ErrorAction SilentlyContinue).Count -gt 0)
            $sinceExit = ((Get-Date) - $mainLoopExitedAt).TotalSeconds
            if (($hasCsv -and $sinceExit -ge 3) -or $sinceExit -ge 15) {
                Write-OpsLog -Level 'INFO' -Message "统计 CSV 已落盘，结束压测客户端进程 (PID=$($proc.Id))"
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 500
                break
            }
        }
        if ($elapsed -gt $maxWaitSec) {
            Write-OpsLog -Level 'WARN' -Message "压测客户端超时 (${maxWaitSec}s)，强制终止 PID=$($proc.Id)"
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            break
        }
        Start-Sleep -Seconds 2
    }
} finally {
    if (-not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
}

$endWall = Get-Date
$elapsedTotalSec = [math]::Round(($endWall - $startWall).TotalSeconds, 2)
$clientExitCode = if ($proc.HasExited) { $proc.ExitCode } else { -1 }

# 6. 汇总客户端 CSV + 服务端 profile/summary.json + 基线对比 -> perf-report.json & PERF_REPORT.md
Write-OpsLog -Level 'STEP' -Message "[6/6] 聚合压测与服务端采样报告..."

$statsDir = Join-Path $runDir 'statistics'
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
$effectiveDurationSec = [math]::Max(($DurationMinutes * 60.0), 1.0)
$overallRps = [math]::Round($totalResponses / $effectiveDurationSec, 2)

# 提取登录成功/失败计数
$loginSuccess = $null
$loginFail = $null
if (Test-Path $clientStdout) {
    $stdoutLines = Get-Content -LiteralPath $clientStdout -ErrorAction SilentlyContinue
    $monLine = $stdoutLines | Where-Object { $_ -match '\[Login Monitor\].*Success:\s*(\d+),\s*Fail:\s*(\d+)' } | Select-Object -Last 1
    if ($monLine -and $monLine -match 'Success:\s*(\d+),\s*Fail:\s*(\d+)') {
        $loginSuccess = [int]$Matches[1]
        $loginFail = [int]$Matches[2]
    }
}

# 读取远程采样 summary.json
$serverProfile = $null
$localSummaryJson = Join-Path $profDir 'summary.json'
if (Test-Path $localSummaryJson) {
    $serverProfile = Get-Content -LiteralPath $localSummaryJson -Raw -Encoding UTF8 | ConvertFrom-Json
}

# 基线对比
$comparison = $null
if (-not [string]::IsNullOrWhiteSpace($BaselineReport) -and (Test-Path $BaselineReport)) {
    $base = Get-Content -LiteralPath $BaselineReport -Raw -Encoding UTF8 | ConvertFrom-Json
    $baseRps = [double]$base.client.overallRps
    $baseAvg = [double]$base.client.weightedAvgMs
    $baseMaxP99 = [double]$base.client.maxProtocolP99Ms
    $baseRespRate = [double]$base.client.responseRatePercent
    $comparison = [ordered]@{
        baselinePath        = (Resolve-Path -LiteralPath $BaselineReport).Path
        baselineTag         = $base.config.tag
        rpsDelta            = [math]::Round($overallRps - $baseRps, 2)
        rpsChangePercent    = if ($baseRps -gt 0) { [math]::Round((($overallRps - $baseRps) / $baseRps) * 100.0, 2) } else { $null }
        avgMsDelta          = [math]::Round($overallAvgMs - $baseAvg, 2)
        avgMsChangePercent  = if ($baseAvg -gt 0) { [math]::Round((($overallAvgMs - $baseAvg) / $baseAvg) * 100.0, 2) } else { $null }
        maxP99DeltaMs       = [math]::Round($maxP99 - $baseMaxP99, 2)
        respRateDeltaPct    = [math]::Round($overallRespRate - $baseRespRate, 2)
    }
}

$topSlowProtocols = @($protocolStats | Sort-Object -Property p99Ms -Descending | Select-Object -First 15)

$report = [ordered]@{
    schemaVersion = '1.0'
    generatedAt   = (Get-Date).ToString('o')
    config        = [ordered]@{
        env                    = $Env
        tag                    = $safeTag
        loginServerUrl         = $effectiveLoginUrl
        gameServerId           = $effectiveGameId
        profileService         = $ProfileService
        botCount               = $BotCount
        botIdStart             = $BotIdStart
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
    execution     = [ordered]@{
        elapsedWallSec   = $elapsedTotalSec
        clientExitCode   = $clientExitCode
        profileCaptured  = $profileRan
        profileError     = $profileError
        remoteProfileDir = $remoteProfileDir
        outputDir        = $runDir
    }
    client        = [ordered]@{
        loginSuccess        = $loginSuccess
        loginFail           = $loginFail
        totalRequests       = $totalRequests
        totalResponses      = $totalResponses
        responseRatePercent = $overallRespRate
        overallRps          = $overallRps
        weightedAvgMs       = $overallAvgMs
        maxProtocolP50Ms    = $maxP50
        maxProtocolP90Ms    = $maxP90
        maxProtocolP99Ms    = $maxP99
        protocolCount       = $protocolStats.Count
        csvFiles            = @($csvFiles | ForEach-Object { $_.FullName })
        topSlowProtocols    = $topSlowProtocols
        protocols           = $protocolStats
    }
    serverProfile = $serverProfile
    comparison    = $comparison
}

$reportJsonPath = Join-Path $runDir 'perf-report.json'
[System.IO.File]::WriteAllText($reportJsonPath, ($report | ConvertTo-Json -Depth 12), $utf8NoBom)

# 生成 PERF_REPORT.md
$md = [System.Collections.Generic.List[string]]::new()
$md.Add("# Load Test & Profile Report: ``$safeTag``")
$md.Add("")
$md.Add("- **Env / Target**: ``$Env`` | Login: ``$effectiveLoginUrl`` | GameId: ``$effectiveGameId`` | Profiled: ``$ProfileService``")
$md.Add("- **Workload**: Bots=``$BotCount`` (StartId=``$BotIdStart``), Concurrency=``$LoginConcurrency``, BotSendInterval=``${BotSendIntervalMs}ms``, Duration=``${DurationMinutes}m`` (Wall=``${elapsedTotalSec}s``)")
$md.Add("- **Client Summary**: TotalReq=``$totalRequests``, TotalResp=``$totalResponses``, RespRate=``${overallRespRate}%``, Throughput=``${overallRps} RPS``, WeightedAvg=``${overallAvgMs} ms``, MaxProtocolP90=``${maxP90} ms``, MaxProtocolP99=``${maxP99} ms``")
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
