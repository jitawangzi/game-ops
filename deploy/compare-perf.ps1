<#
.SYNOPSIS
    game-ops 性能压测 A/A 噪声标定与规则化对比裁决器 (perf-tuning-loop Phase 1 & Phase 6 核心引擎)

.DESCRIPTION
    提供两种工作模式 (-Mode)：
    1. calibrate（Phase 1 A/A 噪声标定）：
       接收同一代码版本、同口径连续运行的 2~3 份 perf-report.json，校验测量契约与参数一致性，
       计算各核心效率/延迟指标的变异系数 (σ = StdDev / Mean)，检验环境稳定性 (主指标 σ <= 10%)，
       选出中位数报告作为 activeBaseline 并输出 noise.json。
    2. verdict（Phase 6 基线 vs 复测规则化裁决，默认）：
       严格按 perf-tuning-loop/SKILL.md 测量契约执行四级流水线裁决：
       - [契约门禁 -> INVALID]：参数指纹不一致、发压端饱和 (loadGenSaturated)、协议占比漂移 (>10%)、分位数样本量不足 (P99<1000 / P90<200)、缺少必需的噪声标定；
       - [护栏门禁 -> REVERT]：loginFail > 0、响应率下降 > 0.5%、新增服务端 ERROR/慢任务超时日志、主指标退化超过 max(3σ, 5%)、其他高样本协议 P90 退化超过 max(3σ, 10%) 且绝对增量 >= 2ms；
       - [病灶门禁 -> NEUTRAL / KEEP_AS_BUGFIX]：事前声明的服务端病灶指标 (HypothesisMetric / HypothesisJfrPattern) 改善 < 1σ；
       - [两阶段效率裁决]：
         * 单份复测（阶段一快筛）：主指标改善 Δ >= max(3σ, 5%) -> KEEP；落在 [1σ, max(3σ, 5%)) 临界带 -> NEED_STAGE2_CONFIRM；否则 -> NEUTRAL；
         * 3 份复测（阶段二中位数确认）：中位数改善 Δ >= max(2σ, 3%) -> KEEP；否则 -> NEUTRAL。

.NOTES
    @author shuyongqiang
#>

[CmdletBinding(PositionalBinding = $false)]
param(
    [ValidateSet('verdict', 'calibrate')]
    [string]$Mode = 'verdict',

    [string[]]$Reports = @(),

    [string]$BaselineReport = '',

    [string[]]$CandidateReports = @(),

    [string]$NoiseFile = '',

    [double]$DefaultSigma = 0.02,

    [switch]$RequireNoise,

    [ValidateSet('cpuMsPerRequest', 'sqlPerRequest', 'redisPerRequest', 'rpcPerRequest', 'weightedAvgMs', 'targetP50Ms', 'targetP90Ms', 'targetP99Ms', 'gcPauseRatioPercent')]
    [string]$PrimaryMetric = 'cpuMsPerRequest',

    [string]$TargetProtocol = '',

    [string]$HypothesisMetric = '',

    [string]$HypothesisJfrPattern = '',

    [double]$MaxProtocolShareDriftPct = 10.0,

    [switch]$IsPureBugfix,

    [string]$OutJson = '',

    [string]$OutMarkdown = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Expand-PathList {
    param([string[]]$RawList)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $RawList) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        foreach ($tok in ($item -split ',')) {
            $trimmed = $tok.Trim(' ', '"', "'")
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $out.Add((Resolve-Path -LiteralPath $trimmed).Path)
            }
        }
    }
    return @($out)
}

function Get-NestedProp {
    param($Obj, [string[]]$Path)
    $cur = $Obj
    foreach ($p in $Path) {
        if ($null -eq $cur) { return $null }
        if ($cur -is [System.Collections.IDictionary]) {
            if ($cur.Contains($p)) { $cur = $cur[$p] } else { return $null }
        } elseif ($cur.PSObject.Properties[$p]) {
            $cur = $cur.PSObject.Properties[$p].Value
        } else {
            return $null
        }
    }
    return $cur
}

function Find-ProtocolRow {
    param($Report, [string]$ProtoName)
    $protos = Get-NestedProp -Obj $Report -Path @('client', 'protocols')
    if ($null -eq $protos) { return $null }
    foreach ($p in @($protos)) {
        if ([string]$p.message -eq $ProtoName) {
            return $p
        }
    }
    return $null
}

function Get-JfrPatternPercent {
    param($Report, [string]$Pattern)
    if ([string]::IsNullOrWhiteSpace($Pattern)) { return $null }
    $rows = Get-NestedProp -Obj $Report -Path @('serverProfile', 'jfrViews', 'cpu-time-hot-methods', 'rows')
    if ($null -eq $rows -or @($rows).Count -eq 0) {
        $rows = Get-NestedProp -Obj $Report -Path @('serverProfile', 'jfrViews', 'hot-methods', 'rows')
    }
    if ($null -eq $rows) { return $null }
    $sum = 0.0
    foreach ($line in @($rows)) {
        $s = [string]$line
        if ($s -match $Pattern -and $s -match '([0-9]+(?:\.[0-9]+)?)\s*%') {
            $sum += [double]$Matches[1]
        }
    }
    return [math]::Round($sum, 4)
}

function Get-MetricValue {
    param(
        $Report,
        [string]$MetricName,
        [string]$ProtoName = '',
        [string]$JfrPattern = ''
    )
    switch ($MetricName) {
        'cpuMsPerRequest' {
            return Get-NestedProp -Obj $Report -Path @('efficiency', 'cpuMsPerRequest')
        }
        'sqlPerRequest' {
            $v = Get-NestedProp -Obj $Report -Path @('efficiency', 'sqlPerRequest')
            if ($null -eq $v) { $v = Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'amplification', 'sqlPerRequest') }
            return $v
        }
        'redisPerRequest' {
            $v = Get-NestedProp -Obj $Report -Path @('efficiency', 'redisPerRequest')
            if ($null -eq $v) { $v = Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'amplification', 'redisPerRequest') }
            return $v
        }
        'rpcPerRequest' {
            $v = Get-NestedProp -Obj $Report -Path @('efficiency', 'rpcPerRequest')
            if ($null -eq $v) { $v = Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'amplification', 'rpcPerRequest') }
            return $v
        }
        'weightedAvgMs' {
            return Get-NestedProp -Obj $Report -Path @('client', 'weightedAvgMs')
        }
        'gcPauseRatioPercent' {
            return Get-NestedProp -Obj $Report -Path @('serverProfile', 'gc', 'gcPauseRatioPercent')
        }
        'mailboxMaxQueueDepth' {
            return Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'mailboxes', 'maxQueueDepth')
        }
        'sqlAvgMs' {
            return Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'ioStats', 'sql', 'avgMs')
        }
        'redisAvgMs' {
            return Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'ioStats', 'redis', 'avgMs')
        }
        'rpcAvgMs' {
            return Get-NestedProp -Obj $Report -Path @('serverTelemetry', 'ioStats', 'rpc', 'avgMs')
        }
        'jfrPatternPct' {
            return Get-JfrPatternPercent -Report $Report -Pattern $JfrPattern
        }
        'targetP50Ms' {
            $row = Find-ProtocolRow -Report $Report -ProtoName $ProtoName
            if ($null -eq $row) { return $null }
            return [double]$row.p50Ms
        }
        'targetP90Ms' {
            $row = Find-ProtocolRow -Report $Report -ProtoName $ProtoName
            if ($null -eq $row) { return $null }
            return [double]$row.p90Ms
        }
        'targetP99Ms' {
            $row = Find-ProtocolRow -Report $Report -ProtoName $ProtoName
            if ($null -eq $row) { return $null }
            return [double]$row.p99Ms
        }
        default {
            return $null
        }
    }
}

function Get-MedianValue {
    param([double[]]$Values)
    $arr = @($Values)
    if ($arr.Count -eq 0) { return $null }
    $sorted = @($arr | Sort-Object)
    $mid = [int][math]::Floor($sorted.Count / 2)
    if (($sorted.Count % 2) -eq 1) {
        return $sorted[$mid]
    }
    return [math]::Round((($sorted[$mid - 1] + $sorted[$mid]) / 2.0), 6)
}

function Get-CoeffOfVariation {
    param([double[]]$Values)
    $arr = @($Values)
    if ($arr.Count -lt 2) { return 0.0 }
    $mean = ($arr | Measure-Object -Average).Average
    if ([math]::Abs($mean) -lt 1e-9) { return 0.0 }
    $sumSq = 0.0
    foreach ($v in $arr) {
        $diff = $v - $mean
        $sumSq += ($diff * $diff)
    }
    $stdDev = [math]::Sqrt($sumSq / [double]($arr.Count - 1))
    return [math]::Round(($stdDev / [math]::Abs($mean)), 6)
}

function Test-ConfigParity {
    param($BaseRep, $CandRep)
    $parityKeys = @(
        'env', 'runnerMode', 'profileService', 'profileSettings', 'methodTiming',
        'restartBeforeRun', 'botCount', 'botIdStart', 'seed', 'loginConcurrency',
        'loginIntervalMs', 'sendIntervalMs', 'botSendIntervalMs', 'durationMinutes',
        'warmupSeconds', 'profileDurationSeconds', 'singleMessage', 'msgGroup', 'protocolFilter'
    )
    $mismatches = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $parityKeys) {
        $bv = Get-NestedProp -Obj $BaseRep -Path @('config', $k)
        $cv = Get-NestedProp -Obj $CandRep -Path @('config', $k)
        $bs = if ($null -eq $bv) { '' } else { [string]$bv }
        $cs = if ($null -eq $cv) { '' } else { [string]$cv }
        if ($bs -ne $cs) {
            $mismatches.Add("${k}: baseline='$bs' vs candidate='$cs'")
        }
    }
    return @($mismatches)
}

function Test-ProtocolMixParity {
    param($BaseRep, $CandRep, [double]$MaxDriftPct)
    $drifts = [System.Collections.Generic.List[string]]::new()
    $baseTotal = [double](Get-NestedProp -Obj $BaseRep -Path @('client', 'totalRequests'))
    $candTotal = [double](Get-NestedProp -Obj $CandRep -Path @('client', 'totalRequests'))
    if ($baseTotal -le 0 -or $candTotal -le 0) { return @($drifts) }

    $rawProtos = Get-NestedProp -Obj $BaseRep -Path @('client', 'protocols')
    $baseProtos = if ($null -eq $rawProtos) { @() } else { @($rawProtos) }
    if ($baseProtos.Count -le 1) { return @($drifts) }

    foreach ($bp in $baseProtos) {
        if ([string]$bp.message -eq 'PlayerLoginRequest_01000001') { continue }
        $baseShare = ([double]$bp.requests) / $baseTotal
        if ($baseShare -lt 0.05) { continue }
        $cp = Find-ProtocolRow -Report $CandRep -ProtoName ([string]$bp.message)
        $candShare = if ($null -ne $cp) { ([double]$cp.requests) / $candTotal } else { 0.0 }
        $relDriftPct = ([math]::Abs($candShare - $baseShare) / $baseShare) * 100.0
        if ($relDriftPct -gt $MaxDriftPct) {
            $drifts.Add("$($bp.message): share $([math]::Round($baseShare*100,2))% -> $([math]::Round($candShare*100,2))% (drift=$([math]::Round($relDriftPct,2))% > ${MaxDriftPct}%)")
        }
    }
    return @($drifts)
}

function Get-ImprovementRatio {
    param([double]$BaseVal, [double]$CandVal)
    # 所有成本与延迟指标均为“越小越好”：改善率 Δ = (Base - Cand) / Base
    if ([math]::Abs($BaseVal) -lt 1e-9) {
        if ($CandVal -le 1e-9) { return 0.0 }
        return -1.0
    }
    return [math]::Round((($BaseVal - $CandVal) / [math]::Abs($BaseVal)), 6)
}

if (($PrimaryMetric -like 'targetP*Ms') -and [string]::IsNullOrWhiteSpace($TargetProtocol)) {
    throw "当 -PrimaryMetric 为 $PrimaryMetric 时，必须指定 -TargetProtocol"
}

# ======================= MODE 1: A/A NOISE CALIBRATION =======================
if ($Mode -eq 'calibrate') {
    $repPaths = @(Expand-PathList -RawList $Reports)
    if ($repPaths.Count -lt 2) {
        throw "calibrate 模式至少需要传入 2 份同口径 A/A 压测报告 (-Reports)"
    }
    $loaded = @($repPaths | ForEach-Object {
        [pscustomobject]@{
            Path = $_
            Data = (Get-Content -LiteralPath $_ -Raw -Encoding UTF8 | ConvertFrom-Json)
        }
    })

    $invalidReasons = [System.Collections.Generic.List[string]]::new()
    $first = $loaded[0].Data
    for ($i = 0; $i -lt $loaded.Count; $i++) {
        $r = $loaded[$i].Data
        $p = $loaded[$i].Path
        $lf = Get-NestedProp -Obj $r -Path @('client', 'loginFail')
        $rr = [double](Get-NestedProp -Obj $r -Path @('client', 'responseRatePercent'))
        $sat = [bool](Get-NestedProp -Obj $r -Path @('client', 'loadGenSaturated'))
        if ($null -ne $lf -and [int]$lf -gt 0) { $invalidReasons.Add("Run[$i] ($p) loginFail=$lf") }
        if ($rr -lt 99.5) { $invalidReasons.Add("Run[$i] ($p) responseRatePercent=$rr% < 99.5%") }
        if ($sat) { $invalidReasons.Add("Run[$i] ($p) LOADGEN_SATURATED=true") }
        if ($i -gt 0) {
            $mm = @(Test-ConfigParity -BaseRep $first -CandRep $r)
            foreach ($m in $mm) { $invalidReasons.Add("Run[$i] parity mismatch — $m") }
        }
    }

    $metricNames = @('cpuMsPerRequest', 'sqlPerRequest', 'redisPerRequest', 'rpcPerRequest', 'weightedAvgMs', 'gcPauseRatioPercent')
    if (-not [string]::IsNullOrWhiteSpace($TargetProtocol)) {
        $metricNames += @('targetP50Ms', 'targetP90Ms', 'targetP99Ms')
    }

    $noiseMap = [ordered]@{}
    $mediansMap = [ordered]@{}
    foreach ($mName in $metricNames) {
        $vals = [System.Collections.Generic.List[double]]::new()
        foreach ($item in $loaded) {
            $v = Get-MetricValue -Report $item.Data -MetricName $mName -ProtoName $TargetProtocol
            if ($null -ne $v) { $vals.Add([double]$v) }
        }
        if ($vals.Count -ge 2) {
            $noiseMap[$mName] = Get-CoeffOfVariation -Values @($vals)
            $mediansMap[$mName] = Get-MedianValue -Values @($vals)
        }
    }

    $primarySigma = if ($noiseMap.Contains($PrimaryMetric)) { [double]$noiseMap[$PrimaryMetric] } else { $null }
    $status = 'CALIBRATED'
    if ($invalidReasons.Count -gt 0) {
        $status = 'INVALID'
    } elseif ($null -eq $primarySigma) {
        $status = 'INVALID'
        $invalidReasons.Add("无法从 A/A 报告提取主指标 $PrimaryMetric")
    } elseif ($primarySigma -gt 0.10) {
        $status = 'UNSTABLE_ENVIRONMENT'
        $invalidReasons.Add("主指标 $PrimaryMetric 变异系数 σ=$([math]::Round($primarySigma*100,2))% > 10% 上限")
    }

    # 选出最接近主指标中位数的那份报告作为推荐 activeBaseline
    $recommendedPath = $loaded[0].Path
    if ($mediansMap.Contains($PrimaryMetric)) {
        $targetMed = [double]$mediansMap[$PrimaryMetric]
        $bestDist = [double]::PositiveInfinity
        foreach ($item in $loaded) {
            $v = Get-MetricValue -Report $item.Data -MetricName $PrimaryMetric -ProtoName $TargetProtocol
            if ($null -ne $v) {
                $dist = [math]::Abs(([double]$v) - $targetMed)
                if ($dist -lt $bestDist) {
                    $bestDist = $dist
                    $recommendedPath = $item.Path
                }
            }
        }
    }

    $calResult = [ordered]@{
        schemaVersion             = '1.0'
        generatedAt               = (Get-Date).ToString('o')
        mode                      = 'calibrate'
        status                    = $status
        primaryMetric             = $PrimaryMetric
        targetProtocol            = $TargetProtocol
        primarySigma              = $primarySigma
        recommendedActiveBaseline = $recommendedPath
        reports                   = $repPaths
        noise                     = $noiseMap
        medians                   = $mediansMap
        issues                    = @($invalidReasons)
    }

    $jsonText = $calResult | ConvertTo-Json -Depth 10
    if (-not [string]::IsNullOrWhiteSpace($OutJson)) {
        $outDir = Split-Path -Parent $OutJson
        if (-not [string]::IsNullOrWhiteSpace($outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
        [System.IO.File]::WriteAllText($OutJson, $jsonText, $utf8NoBom)
    }
    Write-Output "CALIBRATION_STATUS=$status"
    Write-Output "RECOMMENDED_BASELINE=$recommendedPath"
    if (-not [string]::IsNullOrWhiteSpace($OutJson)) { Write-Output "NOISE_JSON=$OutJson" }
    exit 0
}

# ======================= MODE 2: BASELINE VS CANDIDATE VERDICT =======================
if ([string]::IsNullOrWhiteSpace($BaselineReport) -or -not (Test-Path -LiteralPath $BaselineReport)) {
    throw "verdict 模式必须提供有效的 -BaselineReport 路径"
}
$candPaths = @(Expand-PathList -RawList $CandidateReports)
if ($candPaths.Count -eq 0) {
    throw "verdict 模式必须提供至少 1 份 -CandidateReports 路径（阶段一传 1 份，阶段二传 3 份）"
}

$basePathResolved = (Resolve-Path -LiteralPath $BaselineReport).Path
$baseData = Get-Content -LiteralPath $basePathResolved -Raw -Encoding UTF8 | ConvertFrom-Json
$candLoaded = @($candPaths | ForEach-Object {
    [pscustomobject]@{
        Path = $_
        Data = (Get-Content -LiteralPath $_ -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
})

$noiseLookup = @{}
$noiseSource = 'default'
if (-not [string]::IsNullOrWhiteSpace($NoiseFile)) {
    if (-not (Test-Path -LiteralPath $NoiseFile)) {
        throw "指定的 -NoiseFile 不存在: $NoiseFile"
    }
    $noiseObj = Get-Content -LiteralPath $NoiseFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($noiseObj.PSObject.Properties['status'] -and [string]$noiseObj.status -ne 'CALIBRATED') {
        throw "NoiseFile 状态不是 CALIBRATED ($($noiseObj.status))，不得用于裁决"
    }
    if ($noiseObj.PSObject.Properties['noise'] -and $null -ne $noiseObj.noise) {
        foreach ($prop in $noiseObj.noise.PSObject.Properties) {
            $noiseLookup[$prop.Name] = [double]$prop.Value
        }
    }
    $noiseSource = (Resolve-Path -LiteralPath $NoiseFile).Path
} elseif ($RequireNoise) {
    $invalidVerdict = [ordered]@{
        schemaVersion = '1.0'
        generatedAt   = (Get-Date).ToString('o')
        mode          = 'compare-perf.ps1'
        verdict       = 'INVALID'
        stage         = if ($candLoaded.Count -ge 3) { 2 } else { 1 }
        reasons       = @('缺少 Phase 1 A/A 噪声标定文件 (-RequireNoise 已启用)')
    }
    if (-not [string]::IsNullOrWhiteSpace($OutJson)) {
        [System.IO.File]::WriteAllText($OutJson, ($invalidVerdict | ConvertTo-Json -Depth 10), $utf8NoBom)
    }
    Write-Output "VERDICT=INVALID"
    exit 0
}

$effHypMetric = if (-not [string]::IsNullOrWhiteSpace($HypothesisJfrPattern)) {
    'jfrPatternPct'
} elseif (-not [string]::IsNullOrWhiteSpace($HypothesisMetric)) {
    $HypothesisMetric
} else {
    $PrimaryMetric
}

$primarySigma = if ($noiseLookup.ContainsKey($PrimaryMetric)) { [double]$noiseLookup[$PrimaryMetric] } else { $DefaultSigma }
$hypSigma = if ($noiseLookup.ContainsKey($effHypMetric)) { [double]$noiseLookup[$effHypMetric] } else { $DefaultSigma }

$reasons = [System.Collections.Generic.List[string]]::new()
$contractErrors = [System.Collections.Generic.List[string]]::new()
$guardrailErrors = [System.Collections.Generic.List[string]]::new()

# 1. 测量契约核验 (Contract Gate -> INVALID)
$baseSat = [bool](Get-NestedProp -Obj $baseData -Path @('client', 'loadGenSaturated'))
if ($baseSat) {
    $contractErrors.Add("Baseline 报告本身处于发压端饱和状态 (LOADGEN_SATURATED)")
}

for ($i = 0; $i -lt $candLoaded.Count; $i++) {
    $c = $candLoaded[$i].Data
    $cp = $candLoaded[$i].Path
    $mm = @(Test-ConfigParity -BaseRep $baseData -CandRep $c)
    foreach ($m in $mm) {
        $contractErrors.Add("Candidate[$i] ($cp) 参数不一致: $m")
    }
    if ([bool](Get-NestedProp -Obj $c -Path @('client', 'loadGenSaturated'))) {
        $contractErrors.Add("Candidate[$i] ($cp) 发压端饱和 (LOADGEN_SATURATED)")
    }
    $drifts = @(Test-ProtocolMixParity -BaseRep $baseData -CandRep $c -MaxDriftPct $MaxProtocolShareDriftPct)
    foreach ($d in $drifts) {
        $contractErrors.Add("Candidate[$i] ($cp) 协议请求占比漂移超限: $d")
    }
}

# 分位数样本量下限契约 (P99 >= 1000, P90 >= 200)
if ($PrimaryMetric -eq 'targetP99Ms' -or $PrimaryMetric -eq 'targetP90Ms') {
    $minSamples = if ($PrimaryMetric -eq 'targetP99Ms') { 1000 } else { 200 }
    $bRow = Find-ProtocolRow -Report $baseData -ProtoName $TargetProtocol
    if ($null -eq $bRow -or [long]$bRow.requests -lt $minSamples) {
        $bCnt = if ($null -ne $bRow) { $bRow.requests } else { 0 }
        $contractErrors.Add("Baseline 目标协议 $TargetProtocol 样本数 ($bCnt) 低于 $PrimaryMetric 下限 ($minSamples)")
    }
    for ($i = 0; $i -lt $candLoaded.Count; $i++) {
        $cRow = Find-ProtocolRow -Report $candLoaded[$i].Data -ProtoName $TargetProtocol
        if ($null -eq $cRow -or [long]$cRow.requests -lt $minSamples) {
            $cCnt = if ($null -ne $cRow) { $cRow.requests } else { 0 }
            $contractErrors.Add("Candidate[$i] 目标协议 $TargetProtocol 样本数 ($cCnt) 低于 $PrimaryMetric 下限 ($minSamples)")
        }
    }
}

$basePrimary = Get-MetricValue -Report $baseData -MetricName $PrimaryMetric -ProtoName $TargetProtocol -JfrPattern $HypothesisJfrPattern
$baseHyp = Get-MetricValue -Report $baseData -MetricName $effHypMetric -ProtoName $TargetProtocol -JfrPattern $HypothesisJfrPattern
if ($null -eq $basePrimary) {
    $contractErrors.Add("Baseline 缺少主指标 $PrimaryMetric 数据")
}
if ($null -eq $baseHyp) {
    $contractErrors.Add("Baseline 缺少假设病灶指标 $effHypMetric 数据")
}

$candPrimaryList = [System.Collections.Generic.List[double]]::new()
$candHypList = [System.Collections.Generic.List[double]]::new()
for ($i = 0; $i -lt $candLoaded.Count; $i++) {
    $pv = Get-MetricValue -Report $candLoaded[$i].Data -MetricName $PrimaryMetric -ProtoName $TargetProtocol -JfrPattern $HypothesisJfrPattern
    $hv = Get-MetricValue -Report $candLoaded[$i].Data -MetricName $effHypMetric -ProtoName $TargetProtocol -JfrPattern $HypothesisJfrPattern
    if ($null -eq $pv) { $contractErrors.Add("Candidate[$i] 缺少主指标 $PrimaryMetric 数据") } else { $candPrimaryList.Add([double]$pv) }
    if ($null -eq $hv) { $contractErrors.Add("Candidate[$i] 缺少假设病灶指标 $effHypMetric 数据") } else { $candHypList.Add([double]$hv) }
}

$verdict = 'INVALID'
$stage = if ($candLoaded.Count -ge 3) { 2 } else { 1 }
$candPrimaryEval = $null
$candHypEval = $null
$primaryDeltaRatio = $null
$hypDeltaRatio = $null
$selectedMedianReport = $candLoaded[0].Path

if ($contractErrors.Count -gt 0) {
    $verdict = 'INVALID'
    foreach ($e in $contractErrors) { $reasons.Add("[CONTRACT] $e") }
} else {
    $candPrimaryEval = Get-MedianValue -Values @($candPrimaryList)
    $candHypEval = Get-MedianValue -Values @($candHypList)
    $primaryDeltaRatio = Get-ImprovementRatio -BaseVal ([double]$basePrimary) -CandVal ([double]$candPrimaryEval)
    $hypDeltaRatio = Get-ImprovementRatio -BaseVal ([double]$baseHyp) -CandVal ([double]$candHypEval)

    # 选出最接近主指标中位数的复测报告（用于阶段二 KEEP 后滚动升级 activeBaseline）
    $bestDist = [double]::PositiveInfinity
    foreach ($item in $candLoaded) {
        $v = [double](Get-MetricValue -Report $item.Data -MetricName $PrimaryMetric -ProtoName $TargetProtocol -JfrPattern $HypothesisJfrPattern)
        $dist = [math]::Abs($v - $candPrimaryEval)
        if ($dist -lt $bestDist) {
            $bestDist = $dist
            $selectedMedianReport = $item.Path
        }
    }

    # 2. 正确性与退化护栏核验 (Guardrail Gate -> REVERT)
    $baseRespRate = [double](Get-NestedProp -Obj $baseData -Path @('client', 'responseRatePercent'))
    $baseErrDelta = [int](Get-NestedProp -Obj $baseData -Path @('efficiency', 'serverErrorLogDelta'))
    $baseTimeoutDelta = [int](Get-NestedProp -Obj $baseData -Path @('efficiency', 'serverTimeoutLogDelta'))

    for ($i = 0; $i -lt $candLoaded.Count; $i++) {
        $c = $candLoaded[$i].Data
        $lf = Get-NestedProp -Obj $c -Path @('client', 'loginFail')
        if ($null -ne $lf -and [int]$lf -gt 0) {
            $guardrailErrors.Add("Candidate[$i] loginFail=$lf > 0")
        }
        $cRespRate = [double](Get-NestedProp -Obj $c -Path @('client', 'responseRatePercent'))
        if (($baseRespRate - $cRespRate) -gt 0.5) {
            $guardrailErrors.Add("Candidate[$i] 响应率下降超过 0.5% ($baseRespRate% -> $cRespRate%)")
        }
        $cErrDelta = [int](Get-NestedProp -Obj $c -Path @('efficiency', 'serverErrorLogDelta'))
        if ($cErrDelta -gt $baseErrDelta) {
            $guardrailErrors.Add("Candidate[$i] 窗口内服务端新增 ERROR 日志 ($cErrDelta > $baseErrDelta)")
        }
        $cTimeoutDelta = [int](Get-NestedProp -Obj $c -Path @('efficiency', 'serverTimeoutLogDelta'))
        if ($cTimeoutDelta -gt $baseTimeoutDelta) {
            $guardrailErrors.Add("Candidate[$i] 窗口内服务端新增 ExecutionMonitor 超时 ($cTimeoutDelta > $baseTimeoutDelta)")
        }

        # 检查旁路高样本协议 P90 是否显著退化 (> max(3σ, 10%) 且绝对增加 >= 2.0ms)
        $collateralLimit = [math]::Max((3.0 * $primarySigma), 0.10)
        $rawBaseProtos = Get-NestedProp -Obj $baseData -Path @('client', 'protocols')
        $iterBaseProtos = if ($null -eq $rawBaseProtos) { @() } else { @($rawBaseProtos) }
        foreach ($bp in $iterBaseProtos) {
            $pName = [string]$bp.message
            if ($pName -eq 'PlayerLoginRequest_01000001' -and $TargetProtocol -ne 'PlayerLoginRequest_01000001') { continue }
            if ([long]$bp.requests -lt 200 -or [double]$bp.p90Ms -le 0) { continue }
            $cp = Find-ProtocolRow -Report $c -ProtoName $pName
            if ($null -ne $cp -and [long]$cp.requests -ge 200) {
                $absDiff = ([double]$cp.p90Ms) - ([double]$bp.p90Ms)
                $regRatio = $absDiff / ([double]$bp.p90Ms)
                if ($absDiff -ge 2.0 -and $regRatio -gt $collateralLimit) {
                    $guardrailErrors.Add("Candidate[$i] 协议 $pName P90 显著退化: $($bp.p90Ms)ms -> $($cp.p90Ms)ms (+$([math]::Round($regRatio*100,2))%)")
                }
            }
        }
    }

    $primaryRevertFloor = -[math]::Max((3.0 * $primarySigma), 0.05)
    if ($primaryDeltaRatio -le $primaryRevertFloor) {
        $guardrailErrors.Add("主指标 $PrimaryMetric 显著退化: $basePrimary -> $candPrimaryEval (Δ=$([math]::Round($primaryDeltaRatio*100,2))% <= $([math]::Round($primaryRevertFloor*100,2))%)")
    }

    if ($guardrailErrors.Count -gt 0) {
        $verdict = 'REVERT'
        foreach ($g in $guardrailErrors) { $reasons.Add("[GUARDRAIL] $g") }
    } elseif ($hypDeltaRatio -lt $hypSigma) {
        # 3. 服务端病灶假设门禁 (Hypothesis Gate)
        if ($IsPureBugfix) {
            $verdict = 'KEEP_AS_BUGFIX'
            $reasons.Add("[HYPOTHESIS] 服务端病灶指标 $effHypMetric 改善 ($([math]::Round($hypDeltaRatio*100,2))%) < 1σ ($([math]::Round($hypSigma*100,2))%)，但标记为 A 类纯 Bug 修复且无护栏退化 -> KEEP_AS_BUGFIX")
        } else {
            $verdict = 'NEUTRAL'
            $reasons.Add("[HYPOTHESIS] 服务端病灶指标 $effHypMetric 变化 ($baseHyp -> $candHypEval, Δ=$([math]::Round($hypDeltaRatio*100,2))%) 未达到 1σ ($([math]::Round($hypSigma*100,2))%)，数据未证实假设有效")
        }
    } else {
        # 4. 两阶段主指标阈值裁决
        if ($stage -eq 1) {
            $keepThresh = [math]::Max((3.0 * $primarySigma), 0.05)
            if ($primaryDeltaRatio -ge $keepThresh) {
                $verdict = 'KEEP'
                $reasons.Add("[STAGE-1 KEEP] 主指标 $PrimaryMetric 改善 $([math]::Round($primaryDeltaRatio*100,2))% >= max(3σ, 5%) ($([math]::Round($keepThresh*100,2))%)，且服务端病灶指标 $effHypMetric 同步改善 $([math]::Round($hypDeltaRatio*100,2))%")
            } elseif ($primaryDeltaRatio -ge $primarySigma) {
                $verdict = 'NEED_STAGE2_CONFIRM'
                $reasons.Add("[STAGE-1 CRITICAL_BAND] 主指标 $PrimaryMetric 改善 $([math]::Round($primaryDeltaRatio*100,2))% 位于临界带 [1σ=$([math]::Round($primarySigma*100,2))%, $([math]::Round($keepThresh*100,2))%)，请加跑 2 次同口径复测后取 3 次中位数裁决")
            } else {
                $verdict = if ($IsPureBugfix) { 'KEEP_AS_BUGFIX' } else { 'NEUTRAL' }
                $reasons.Add("[STAGE-1 NEUTRAL] 主指标 $PrimaryMetric 改善 $([math]::Round($primaryDeltaRatio*100,2))% < 1σ ($([math]::Round($primarySigma*100,2))%)")
            }
        } else {
            $stage2KeepThresh = [math]::Max((2.0 * $primarySigma), 0.03)
            if ($primaryDeltaRatio -ge $stage2KeepThresh) {
                $verdict = 'KEEP'
                $reasons.Add("[STAGE-2 MEDIAN KEEP] 3 次复测中位数主指标 $PrimaryMetric 改善 $([math]::Round($primaryDeltaRatio*100,2))% >= max(2σ, 3%) ($([math]::Round($stage2KeepThresh*100,2))%)，服务端病灶指标 $effHypMetric 同步改善 $([math]::Round($hypDeltaRatio*100,2))%")
            } else {
                $verdict = if ($IsPureBugfix) { 'KEEP_AS_BUGFIX' } else { 'NEUTRAL' }
                $reasons.Add("[STAGE-2 MEDIAN NEUTRAL] 3 次复测中位数主指标 $PrimaryMetric 改善 $([math]::Round($primaryDeltaRatio*100,2))% < max(2σ, 3%) ($([math]::Round($stage2KeepThresh*100,2))%)")
            }
        }
    }
}

$verdictObj = [ordered]@{
    schemaVersion            = '1.0'
    generatedAt              = (Get-Date).ToString('o')
    mode                     = 'compare-perf.ps1'
    verdict                  = $verdict
    stage                    = $stage
    baselineReport           = $basePathResolved
    candidateReports         = $candPaths
    recommendedNewBaseline   = if ($verdict -eq 'KEEP') { $selectedMedianReport } else { $basePathResolved }
    noiseSource              = $noiseSource
    buildFingerprints        = [ordered]@{
        baseline   = Get-NestedProp -Obj $baseData -Path @('build', 'buildFingerprint')
        candidates = @($candLoaded | ForEach-Object { Get-NestedProp -Obj $_.Data -Path @('build', 'buildFingerprint') })
    }
    primaryMetric            = [ordered]@{
        name               = $PrimaryMetric
        targetProtocol     = $TargetProtocol
        baselineValue      = $basePrimary
        candidateEvalValue = $candPrimaryEval
        improvementPct     = if ($null -ne $primaryDeltaRatio) { [math]::Round($primaryDeltaRatio * 100.0, 2) } else { $null }
        sigmaPct           = [math]::Round($primarySigma * 100.0, 2)
    }
    hypothesisMetric         = [ordered]@{
        name               = $effHypMetric
        jfrPattern         = $HypothesisJfrPattern
        baselineValue      = $baseHyp
        candidateEvalValue = $candHypEval
        improvementPct     = if ($null -ne $hypDeltaRatio) { [math]::Round($hypDeltaRatio * 100.0, 2) } else { $null }
        sigmaPct           = [math]::Round($hypSigma * 100.0, 2)
    }
    reasons                  = @($reasons)
}

$verdictJsonText = $verdictObj | ConvertTo-Json -Depth 10
if (-not [string]::IsNullOrWhiteSpace($OutJson)) {
    $outDir = Split-Path -Parent $OutJson
    if (-not [string]::IsNullOrWhiteSpace($outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    [System.IO.File]::WriteAllText($OutJson, $verdictJsonText, $utf8NoBom)
}

if (-not [string]::IsNullOrWhiteSpace($OutMarkdown)) {
    $md = @(
        "# Perf Verdict: ``$verdict`` (Stage $stage)",
        "",
        "- **Baseline**: ``$basePathResolved`` (Build: ``$($verdictObj.buildFingerprints.baseline)``)",
        "- **Candidates**: ``$($candPaths -join ', ')``",
        "- **Primary Metric (``$PrimaryMetric``)**: ``$basePrimary`` -> ``$candPrimaryEval`` (Improvement: ``$($verdictObj.primaryMetric.improvementPct)%``, σ=``$($verdictObj.primaryMetric.sigmaPct)%``)",
        "- **Hypothesis Focal Metric (``$effHypMetric``)**: ``$baseHyp`` -> ``$candHypEval`` (Improvement: ``$($verdictObj.hypothesisMetric.improvementPct)%``, σ=``$($verdictObj.hypothesisMetric.sigmaPct)%``)",
        "- **Recommended Active Baseline**: ``$($verdictObj.recommendedNewBaseline)``",
        "",
        "## Reasons",
        @($reasons | ForEach-Object { "- $_" })
    ) -join "`n"
    $mdDir = Split-Path -Parent $OutMarkdown
    if (-not [string]::IsNullOrWhiteSpace($mdDir)) { New-Item -ItemType Directory -Force -Path $mdDir | Out-Null }
    [System.IO.File]::WriteAllText($OutMarkdown, ($md + "`n"), $utf8NoBom)
}

Write-Output "VERDICT=$verdict"
Write-Output "RECOMMENDED_ACTIVE_BASELINE=$($verdictObj.recommendedNewBaseline)"
if (-not [string]::IsNullOrWhiteSpace($OutJson)) { Write-Output "VERDICT_JSON=$OutJson" }
