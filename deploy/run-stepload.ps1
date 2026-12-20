<#
.SYNOPSIS
    game-ops 自动化阶梯探顶压测器 (Step-Load Knee-Point Explorer)

.DESCRIPTION
    按指定的机器人阶梯（如 20 -> 50 -> 100 -> 200）依次驱动 run-loadtest.ps1（默认由 192.168.109.129 远端发压），
    自动编译一次、后续阶梯复用远端同步缓存（0 重复上传），自动识别容量拐点（Knee Point：响应率跌破阈值、
    登录失败或业务协议 P99 急剧恶化）并提前熔断，最终输出：
    - stepload-report.json
    - STEPLOAD_REPORT.md

.EXAMPLE
    .\deploy\run-stepload.ps1 -Env test -Tag mix_knee -BotSteps @(15, 40, 80) -DurationMinutes 1 -WarmupSeconds 12 -ProfileDurationSeconds 20

.NOTES
    @author shuyongqiang
#>

[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Env = 'test',
    [string]$Tag = 'stepload',

    [string[]]$BotSteps = @('20', '50', '100'),

    [ValidateSet('auto', 'remote', 'local')]
    [string]$RunnerMode = 'auto',

    [ValidateSet('gameserver', 'crossserver', 'loginserver', 'none')]
    [string]$ProfileService = 'gameserver',

    [int]$LoginConcurrency = 10,
    [int]$LoginIntervalMs = 20,
    [int]$SendIntervalMs = 0,
    [int]$BotSendIntervalMs = 500,
    [int]$BotIdStart = 91000000,
    [long]$Seed = 20261217,
    [int]$DurationMinutes = 1,
    [int]$WarmupSeconds = 12,
    [int]$ProfileDurationSeconds = 20,
    [int]$CooldownSeconds = 8,
    [int]$SingleMessage = 0,
    [int]$MsgGroup = 0,
    [string]$ProtocolFilter = '',
    [double]$MinResponseRatePercent = 99.0,
    [double]$KneeBizP99ThresholdMs = 200.0,
    [switch]$SkipBuild,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$OpsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $PSScriptRoot 'lib\DeployCommon.psm1') -Force

$profile = Get-DeployProfile -OpsRoot $OpsRoot -EnvName $Env
if ($profile.IsProduction -or ($Env -like 'prod*')) {
    throw "安全拦截：严禁对生产环境 [$Env] 运行阶梯压测！"
}

$repo = $profile.GameRepoPath
$safeTag = ($Tag -replace '[^A-Za-z0-9._-]', '_').Trim('_')
$ts = Get-Date -Format 'yyyyMMdd_HHmmss'
$suiteDir = if (Test-Path (Join-Path $repo '.ai-workspace')) {
    Join-Path $repo ".ai-workspace\.runtime\perf\${ts}_${safeTag}_suite"
} else {
    Join-Path $OpsRoot "profiles\loadtest\${ts}_${safeTag}_suite"
}
New-Item -ItemType Directory -Force -Path $suiteDir | Out-Null

$parsedSteps = [System.Collections.Generic.List[int]]::new()
foreach ($rawStep in $BotSteps) {
    foreach ($token in ($rawStep -split '[,\s]+')) {
        $trimmed = $token.Trim('@', '(', ')', ' ')
        if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
            $parsedSteps.Add([int]$trimmed)
        }
    }
}
if ($parsedSteps.Count -eq 0) {
    throw "BotSteps 不能为空（示例: -BotSteps 20,50,100）"
}

$loadtestScript = Join-Path $PSScriptRoot 'run-loadtest.ps1'
$stepResults = @()
$kneeDetected = $false
$kneeReason = ''
$recommendedBaselineBots = $parsedSteps[0]

for ($idx = 0; $idx -lt $parsedSteps.Count; $idx++) {
    $bots = $parsedSteps[$idx]
    $stepTag = "${safeTag}_step$($idx + 1)_${bots}bots"
    $stepOutDir = Join-Path $suiteDir $stepTag
    $skipBuildThisStep = $SkipBuild -or ($idx -gt 0)

    Write-OpsLog -Level 'STEP' -Message "========== 阶梯 [$($idx + 1)/$($parsedSteps.Count)] : Bots=$bots =========="
    $invokeArgs = @{
        Env                    = $Env
        Tag                    = $stepTag
        RunnerMode             = $RunnerMode
        ProfileService         = $ProfileService
        BotCount               = $bots
        BotIdStart             = $BotIdStart
        Seed                   = $Seed
        LoginConcurrency       = $LoginConcurrency
        LoginIntervalMs        = $LoginIntervalMs
        SendIntervalMs         = $SendIntervalMs
        BotSendIntervalMs      = $BotSendIntervalMs
        DurationMinutes        = $DurationMinutes
        WarmupSeconds          = $WarmupSeconds
        ProfileDurationSeconds = $ProfileDurationSeconds
        SingleMessage          = $SingleMessage
        MsgGroup               = $MsgGroup
        ProtocolFilter         = $ProtocolFilter
        OutDir                 = $stepOutDir
        SkipBuild              = $skipBuildThisStep
        SkipHealthCheck        = ($idx -gt 0)
        DryRun                 = $DryRun
    }
    & $loadtestScript @invokeArgs

    if ($DryRun) { continue }

    $repPath = Join-Path $stepOutDir 'perf-report.json'
    if (-not (Test-Path $repPath)) {
        throw "未找到阶梯压测报告: $repPath"
    }
    $rep = Get-Content -LiteralPath $repPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $cpuPost = if ($rep.PSObject.Properties['efficiency'] -and $null -ne $rep.efficiency.windowCpuPercent) { $rep.efficiency.windowCpuPercent } elseif ($rep.serverProfile -and $rep.serverProfile.os -and $rep.serverProfile.os.post) { $rep.serverProfile.os.post.cpuPercent } else { $null }
    $cpuMsPerReq = if ($rep.PSObject.Properties['efficiency']) { $rep.efficiency.cpuMsPerRequest } else { $null }
    $saturated = if ($rep.client.PSObject.Properties['loadGenSaturated']) { [bool]$rep.client.loadGenSaturated } else { $false }
    $gcRatio = if ($rep.serverProfile -and $rep.serverProfile.gc) { $rep.serverProfile.gc.gcPauseRatioPercent } else { $null }
    $sqlPerReq = if ($rep.serverTelemetry -and $rep.serverTelemetry.PSObject.Properties['amplification']) { $rep.serverTelemetry.amplification.sqlPerRequest } else { $null }
    $redisPerReq = if ($rep.serverTelemetry -and $rep.serverTelemetry.PSObject.Properties['amplification']) { $rep.serverTelemetry.amplification.redisPerRequest } else { $null }

    $row = [ordered]@{
        step           = $idx + 1
        bots           = $bots
        loginSuccess   = $rep.client.loginSuccess
        loginFail      = $rep.client.loginFail
        requests       = $rep.client.totalRequests
        responses      = $rep.client.totalResponses
        respRatePct    = [double]$rep.client.responseRatePercent
        rps            = [double]$rep.client.overallRps
        weightedAvgMs  = [double]$rep.client.weightedAvgMs
        bizMaxP99Ms    = [double]$rep.client.bizMaxProtocolP99Ms
        maxP99Ms       = [double]$rep.client.maxProtocolP99Ms
        cpuPercent     = $cpuPost
        cpuMsPerReq    = $cpuMsPerReq
        loadGenSat     = $saturated
        gcPauseRatio   = $gcRatio
        sqlPerReq      = $sqlPerReq
        redisPerReq    = $redisPerReq
        reportJsonPath = $repPath
    }
    $stepResults += $row

    if ($row.loadGenSat) {
        $kneeDetected = $true
        $kneeReason = "Step $($idx + 1) (Bots=$bots) 压测发压端已饱和 (LOADGEN_SATURATED)，当前 RPS 已不代表服务端容量上限"
        Write-OpsLog -Level 'WARN' -Message "$kneeReason — 停止递增阶梯"
        break
    } elseif (($null -ne $row.loginFail -and $row.loginFail -gt 0) -or $row.respRatePct -lt $MinResponseRatePercent -or $row.bizMaxP99Ms -gt $KneeBizP99ThresholdMs) {
        $kneeDetected = $true
        $kneeReason = "Step $($idx + 1) (Bots=$bots) 触发拐点阈值: loginFail=$($row.loginFail), respRate=$($row.respRatePct)%, bizMaxP99=$($row.bizMaxP99Ms)ms"
        Write-OpsLog -Level 'WARN' -Message "$kneeReason — 提前停止后续更高负载阶梯"
        break
    } else {
        $recommendedBaselineBots = $bots
    }

    if ($idx -lt ($parsedSteps.Count - 1) -and $CooldownSeconds -gt 0) {
        Write-OpsLog -Level 'INFO' -Message "阶梯冷却 ${CooldownSeconds}s..."
        Start-Sleep -Seconds $CooldownSeconds
    }
}

if ($DryRun) { exit 0 }

$suiteSummary = [ordered]@{
    schemaVersion           = '1.0'
    generatedAt             = (Get-Date).ToString('o')
    env                     = $Env
    tag                     = $safeTag
    protocolFilter          = $ProtocolFilter
    kneeDetected            = $kneeDetected
    kneeReason              = $kneeReason
    recommendedBaselineBots = $recommendedBaselineBots
    steps                   = $stepResults
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$suiteJsonPath = Join-Path $suiteDir 'stepload-report.json'
[System.IO.File]::WriteAllText($suiteJsonPath, ($suiteSummary | ConvertTo-Json -Depth 10), $utf8NoBom)

$md = [System.Collections.Generic.List[string]]::new()
$md.Add("# Step-Load Knee-Point Report: ``$safeTag``")
$md.Add("")
$md.Add("- **Env**: ``$Env`` | **Steps**: ``$($parsedSteps -join ' -> ')`` | **ProtocolFilter**: ``$(if ($ProtocolFilter) { $ProtocolFilter } else { 'ALL (mixed)' })``")
$md.Add("- **Knee Detected**: ``$kneeDetected`` $(if ($kneeReason) { "($kneeReason)" } else { '(All steps healthy within thresholds)' })")
$md.Add("- **Recommended Baseline BotCount**: ``$recommendedBaselineBots``")
$md.Add("")
$md.Add("## Step Progression Table")
$md.Add("| Step | Bots | Login(OK/Fail) | RespRate% | RPS | Saturated | CPU(ms/req) | Avg(ms) | BizMaxP99(ms) | WinCPU% | GC% | SQL/Req | Redis/Req |")
$md.Add("|---:|---:|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|")
foreach ($s in $stepResults) {
    $md.Add("| $($s.step) | $($s.bots) | $($s.loginSuccess)/$($s.loginFail) | $($s.respRatePct)% | $($s.rps) | $($s.loadGenSat) | $($s.cpuMsPerReq) | $($s.weightedAvgMs) | $($s.bizMaxP99Ms) | $($s.cpuPercent)% | $($s.gcPauseRatio)% | $($s.sqlPerReq) | $($s.redisPerReq) |")
}

$suiteMdPath = Join-Path $suiteDir 'STEPLOAD_REPORT.md'
[System.IO.File]::WriteAllText($suiteMdPath, ($md -join "`n"), $utf8NoBom)

Write-OpsLog -Level 'INFO' -Message "阶梯探顶汇总报告: $suiteMdPath"
Write-Output "STEPLOAD_REPORT_JSON=$suiteJsonPath"
Write-Output "STEPLOAD_REPORT_MD=$suiteMdPath"
