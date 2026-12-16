<#
.SYNOPSIS
    compare-perf.ps1 自动化回归测试套件（覆盖 A/A 噪声标定、INVALID 契约拦截、REVERT 护栏、NEUTRAL 病灶未动、临界带 NEED_STAGE2_CONFIRM 与两阶段 KEEP）

.NOTES
    @author shuyongqiang
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$compareScript = Join-Path $PSScriptRoot '..\compare-perf.ps1'
$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("compare_perf_test_" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "ASSERT FAILED [$Message]: expected '$Expected', got '$Actual'"
    }
}

function Write-MockReport {
    param(
        [string]$FileName,
        [double]$CpuMsPerReq = 2.00,
        [double]$SqlPerReq = 0.50,
        [double]$GuildP90Ms = 12.0,
        [long]$GuildReqs = 1200,
        [int]$BotIdStart = 90000000,
        [bool]$Saturated = $false,
        [int]$LoginFail = 0,
        [double]$RespRate = 100.0,
        [int]$ErrDelta = 0,
        [string]$JfrHotRow = '  12.50%  cn.game.util.LogHotMethod()'
    )
    $path = Join-Path $tmpRoot $FileName
    $obj = [ordered]@{
        schemaVersion = '1.2'
        build = [ordered]@{
            gitHead = 'c39c936f'
            buildFingerprint = 'c39c936f+clean'
        }
        config = [ordered]@{
            env = 'test'
            runnerMode = 'remote'
            profileService = 'gameserver'
            profileSettings = 'profile'
            methodTiming = ''
            restartBeforeRun = $true
            botCount = 30
            botIdStart = $BotIdStart
            seed = 20261217
            loginConcurrency = 8
            loginIntervalMs = 20
            sendIntervalMs = 0
            botSendIntervalMs = 500
            durationMinutes = 2
            warmupSeconds = 45
            profileDurationSeconds = 45
            singleMessage = 0
            msgGroup = 0
            protocolFilter = ''
        }
        efficiency = [ordered]@{
            cpuMsPerRequest = $CpuMsPerReq
            sqlPerRequest = $SqlPerReq
            redisPerRequest = 1.0
            rpcPerRequest = 0.0
            serverErrorLogDelta = $ErrDelta
            serverWarnLogDelta = 0
            serverTimeoutLogDelta = 0
        }
        client = [ordered]@{
            loginSuccess = 30
            loginFail = $LoginFail
            totalRequests = $GuildReqs
            totalResponses = $GuildReqs
            responseRatePercent = $RespRate
            loadGenSaturated = $Saturated
            weightedAvgMs = 4.5
            protocols = @(
                [ordered]@{
                    message = 'GuildListRequest_40000001'
                    requests = $GuildReqs
                    responses = $GuildReqs
                    p50Ms = 3.0
                    p90Ms = $GuildP90Ms
                    p99Ms = ($GuildP90Ms * 1.5)
                }
            )
        }
        serverProfile = [ordered]@{
            gc = [ordered]@{ gcPauseRatioPercent = 0.4 }
            jfrViews = [ordered]@{
                'cpu-time-hot-methods' = [ordered]@{
                    rows = @($JfrHotRow)
                }
            }
        }
    }
    [System.IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 10), $utf8NoBom)
    return $path
}

try {
    # 1. 测试 A/A 噪声标定 (CALIBRATED, σ ≈ 1%)
    $aa1 = Write-MockReport -FileName 'aa1.json' -CpuMsPerReq 2.00 -SqlPerReq 0.50
    $aa2 = Write-MockReport -FileName 'aa2.json' -CpuMsPerReq 2.02 -SqlPerReq 0.50
    $aa3 = Write-MockReport -FileName 'aa3.json' -CpuMsPerReq 1.98 -SqlPerReq 0.50
    $noiseJson = Join-Path $tmpRoot 'noise.json'

    & $compareScript -Mode calibrate -Reports @($aa1, $aa2, $aa3) -PrimaryMetric cpuMsPerRequest -TargetProtocol 'GuildListRequest_40000001' -OutJson $noiseJson | Out-Null
    $cal = Get-Content -LiteralPath $noiseJson -Raw | ConvertFrom-Json
    Assert-Equal 'CALIBRATED' $cal.status 'A/A Calibration status'
    Assert-Equal $aa1 $cal.recommendedActiveBaseline 'Median baseline selection'

    # 2. 测试参数不一致 -> INVALID
    $badParam = Write-MockReport -FileName 'cand_bad_param.json' -CpuMsPerReq 1.50 -BotIdStart 99999999
    $vInvalid = Join-Path $tmpRoot 'v_invalid.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($badParam) -NoiseFile $noiseJson -OutJson $vInvalid | Out-Null
    Assert-Equal 'INVALID' ((Get-Content $vInvalid -Raw | ConvertFrom-Json).verdict) 'Mismatched BotIdStart must be INVALID'

    # 3. 测试发压饱和 -> INVALID
    $satRep = Write-MockReport -FileName 'cand_sat.json' -CpuMsPerReq 1.50 -Saturated $true
    $vSat = Join-Path $tmpRoot 'v_sat.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($satRep) -NoiseFile $noiseJson -OutJson $vSat | Out-Null
    Assert-Equal 'INVALID' ((Get-Content $vSat -Raw | ConvertFrom-Json).verdict) 'LoadGen saturated must be INVALID'

    # 4. 测试 P99 样本量不足 (<1000) -> INVALID
    $lowSample = Write-MockReport -FileName 'cand_low_sample.json' -GuildReqs 300 -GuildP90Ms 8.0
    $vSample = Join-Path $tmpRoot 'v_sample.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($lowSample) -NoiseFile $noiseJson -PrimaryMetric targetP99Ms -TargetProtocol 'GuildListRequest_40000001' -OutJson $vSample | Out-Null
    Assert-Equal 'INVALID' ((Get-Content $vSample -Raw | ConvertFrom-Json).verdict) 'P99 with <1000 samples must be INVALID'

    # 5. 测试新增服务端 ERROR 日志 -> REVERT
    $errRep = Write-MockReport -FileName 'cand_err.json' -CpuMsPerReq 1.20 -ErrDelta 2
    $vErr = Join-Path $tmpRoot 'v_err.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($errRep) -NoiseFile $noiseJson -OutJson $vErr | Out-Null
    Assert-Equal 'REVERT' ((Get-Content $vErr -Raw | ConvertFrom-Json).verdict) 'New server ERROR logs must REVERT'

    # 6. 测试客户端指标好转但服务端假设病灶丝毫未动 -> NEUTRAL (防假阳性)
    $noFocalChange = Write-MockReport -FileName 'cand_nofocal.json' -CpuMsPerReq 1.70 -JfrHotRow '  12.48%  cn.game.util.LogHotMethod()'
    $vNeutral = Join-Path $tmpRoot 'v_neutral.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($noFocalChange) -NoiseFile $noiseJson -PrimaryMetric cpuMsPerRequest -HypothesisJfrPattern 'LogHotMethod' -OutJson $vNeutral | Out-Null
    Assert-Equal 'NEUTRAL' ((Get-Content $vNeutral -Raw | ConvertFrom-Json).verdict) 'Unchanged server focal JFR frame must be NEUTRAL'

    # 7. 测试临界带 (改善 3.5%，介于 1σ=1% 与 max(3σ,5%)=5% 之间) -> NEED_STAGE2_CONFIRM，补齐 3 次后 -> KEEP
    $crit1 = Write-MockReport -FileName 'cand_crit1.json' -CpuMsPerReq 1.93 -JfrHotRow '  4.00%  cn.game.util.LogHotMethod()'
    $vStage1 = Join-Path $tmpRoot 'v_stage1.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($crit1) -NoiseFile $noiseJson -PrimaryMetric cpuMsPerRequest -HypothesisJfrPattern 'LogHotMethod' -OutJson $vStage1 | Out-Null
    Assert-Equal 'NEED_STAGE2_CONFIRM' ((Get-Content $vStage1 -Raw | ConvertFrom-Json).verdict) '3.5% gain must trigger Stage-2 confirm'

    $crit2 = Write-MockReport -FileName 'cand_crit2.json' -CpuMsPerReq 1.92 -JfrHotRow '  3.90%  cn.game.util.LogHotMethod()'
    $crit3 = Write-MockReport -FileName 'cand_crit3.json' -CpuMsPerReq 1.94 -JfrHotRow '  4.10%  cn.game.util.LogHotMethod()'
    $vStage2 = Join-Path $tmpRoot 'v_stage2.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($crit1, $crit2, $crit3) -NoiseFile $noiseJson -PrimaryMetric cpuMsPerRequest -HypothesisJfrPattern 'LogHotMethod' -OutJson $vStage2 | Out-Null
    $stage2Res = Get-Content $vStage2 -Raw | ConvertFrom-Json
    Assert-Equal 'KEEP' $stage2Res.verdict 'Stage-2 3-run median 3.5% (>= max(2σ,3%)) must KEEP'
    Assert-Equal $crit1 $stage2Res.recommendedNewBaseline 'Stage-2 median candidate report becomes new rolling baseline'

    # 8. 测试显著双端改善 (CPU ms/req 下降 35%, JFR 热点帧从 12.5% 降至 0.5%) -> Stage-1 直接 KEEP
    $clearWin = Write-MockReport -FileName 'cand_win.json' -CpuMsPerReq 1.30 -JfrHotRow '  0.50%  cn.game.util.LogHotMethod()'
    $vKeep = Join-Path $tmpRoot 'v_keep.json'
    & $compareScript -Mode verdict -BaselineReport $aa1 -CandidateReports @($clearWin) -NoiseFile $noiseJson -PrimaryMetric cpuMsPerRequest -HypothesisJfrPattern 'LogHotMethod' -OutJson $vKeep | Out-Null
    Assert-Equal 'KEEP' ((Get-Content $vKeep -Raw | ConvertFrom-Json).verdict) '35% dual-evidence improvement must KEEP directly in Stage 1'

    # 9. 测试通过外部 pwsh -File 以逗号分隔字符串传参（防止 CLI 数组拆词绑定错误）
    $vCli = Join-Path $tmpRoot 'v_cli.json'
    & pwsh -NoProfile -File $compareScript -Mode calibrate -Reports "$aa1,$aa2,$aa3" -PrimaryMetric cpuMsPerRequest -OutJson $vCli | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "pwsh -File CLI calibrate invocation failed with exit code $LASTEXITCODE" }
    Assert-Equal 'CALIBRATED' ((Get-Content $vCli -Raw | ConvertFrom-Json).status) 'pwsh -File comma-separated Reports must calibrate cleanly'

    Write-Host "ALL 9 COMPARE-PERF CONTRACT TESTS PASSED!" -ForegroundColor Green
} finally {
    if (Test-Path $tmpRoot) {
        Remove-Item -Recurse -Force $tmpRoot -ErrorAction SilentlyContinue
    }
}
