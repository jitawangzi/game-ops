<#
.SYNOPSIS
    DeployCommon.psm1 与 deploy.ps1 多环境 × 多节点路由、RO/RW 物理隔离及安全护栏回归测试

.NOTES
    @author shuyongqiang
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$OpsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$DeployScript = Join-Path $OpsRoot 'deploy\deploy.ps1'
Import-Module (Join-Path $OpsRoot 'deploy\lib\DeployCommon.psm1') -Force

$tmpOps = Join-Path ([System.IO.Path]::GetTempPath()) ("ops_routing_test_" + [Guid]::NewGuid().ToString('N'))
$tmpEnvs = Join-Path $tmpOps 'deploy\envs'
$tmpDeploy = Join-Path $tmpOps 'deploy'
$tmpLib = Join-Path $tmpOps 'deploy\lib'
New-Item -ItemType Directory -Force -Path $tmpEnvs, $tmpLib | Out-Null
Copy-Item -Path (Join-Path $OpsRoot 'deploy\deploy.ps1') -Destination $tmpDeploy -Force
Copy-Item -Path (Join-Path $OpsRoot 'deploy\lib\DeployCommon.psm1') -Destination $tmpLib -Force
$tmpDeployScript = Join-Path $tmpDeploy 'deploy.ps1'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$passed = 0

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "ASSERT FAILED [$Message]: expected '$Expected', got '$Actual'"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw "ASSERT FAILED [$Message]: expected true"
    }
}

function Assert-Throws {
    param([scriptblock]$Block, [string]$ExpectedPattern, [string]$Message)
    $threw = $false
    $errMsg = ''
    try {
        & $Block | Out-Null
    } catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    if (-not $threw) {
        throw "ASSERT FAILED [$Message]: expected exception matching '$ExpectedPattern', but succeeded"
    }
    if ($ExpectedPattern -and $errMsg -notmatch $ExpectedPattern) {
        throw "ASSERT FAILED [$Message]: exception '$errMsg' did not match '$ExpectedPattern'"
    }
}

function Pass-Test {
    param([string]$Name)
    $script:passed++
    Write-Host "[PASS] $Name" -ForegroundColor Green
}

try {
    # 构造测试夹具环境
    [System.IO.File]::WriteAllText((Join-Path $tmpEnvs 'legacy.psd1'), @'
@{
    EnvName = 'legacy'
    IsProduction = $false
    SshUser = 'server'
    SshHost = '192.168.109.128'
    SshPort = 2222
    LoadGenSshUser = 'bench'
    LoadGenSshHost = '192.168.109.129'
    LoadGenSshPort = 22
    LoadGenRemoteDir = '/server/stress'
}
'@, $utf8NoBom)

    [System.IO.File]::WriteAllText((Join-Path $tmpEnvs 'legacy.local.psd1'), @'
@{
    MetaFolderPath = 'D:\custom\meta'
}
'@, $utf8NoBom)

    [System.IO.File]::WriteAllText((Join-Path $tmpEnvs 'secret.local.psd1'), @'
@{
    EnvName = 'secret'
    DisplayName = '私密本地环境'
    IsProduction = $false
    Nodes = @{
        gameserver = @{ Id = 'game-1'; SshHost = 'secret-game-alias' }
    }
}
'@, $utf8NoBom)

    [System.IO.File]::WriteAllText((Join-Path $tmpEnvs 'prod.psd1.example'), @'
@{ EnvName = 'example'; IsProduction = $true }
'@, $utf8NoBom)

    [System.IO.File]::WriteAllText((Join-Path $tmpEnvs 'prod-s1.psd1'), @'
@{
    EnvName = 'prod-s1'
    DisplayName = '线上正式1服'
    Aliases = @('线上1服', 's1')
    IsProduction = $true
    ProxyJump = 'corp-bastion'
    SshOptions = @('-o', 'ForwardAgent=no')
    Nodes = @{
        loginserver = @(
            @{ Id = 'login-1'; SshHostRo = 'prod-s1-login1-ro'; SshHostRw = 'prod-s1-login1-rw' },
            @{ Id = 'login-2'; SshHostRo = 'prod-s1-login2-ro'; SshHostRw = 'prod-s1-login2-rw' }
        )
        gameserver = @(
            @{ Id = 'game-1'; SshHostRo = 'prod-s1-game1-ro'; SshHostRw = 'prod-s1-game1-rw' },
            @{ Id = 'game-2'; SshHostRo = 'prod-s1-game2-ro'; SshHostRw = 'prod-s1-game2-rw' }
        )
        crossserver = @{ Id = 'cross-1'; SshHostRo = 'prod-s1-cross-ro'; SshHostRw = 'prod-s1-cross-rw' }
        logserver   = @{ Id = 'log-1';   SshHostRo = 'prod-s1-log-ro';   LogRoot = '/data/game-logs' }
    }
}
'@, $utf8NoBom)

    # 1. Get-DeployProfile：tracked+local 合并 & 纯 local-only 环境加载
    $legacyProf = Get-DeployProfile -OpsRoot $tmpOps -EnvName 'legacy'
    Assert-Equal '192.168.109.128' $legacyProf.SshHost 'legacy base host preserved'
    Assert-Equal 'D:\custom\meta' $legacyProf.MetaFolderPath 'legacy local override applied'
    $secretProf = Get-DeployProfile -OpsRoot $tmpOps -EnvName 'secret'
    Assert-Equal '私密本地环境' $secretProf.DisplayName 'local-only profile loaded'
    Pass-Test 'Get-DeployProfile (tracked+local & local-only)'

    # 2. Get-DeployEnvList：发现所有环境并忽略 *.example
    $envList = Get-DeployEnvList -OpsRoot $tmpOps
    $envNames = @($envList | ForEach-Object { $_.EnvName })
    Assert-Equal 3 $envList.Count 'env list count excludes .example'
    Assert-True ($envNames -contains 'legacy') 'env list contains legacy'
    Assert-True ($envNames -contains 'prod-s1') 'env list contains prod-s1'
    Assert-True ($envNames -contains 'secret') 'env list contains secret'
    $legacyMeta = $envList | Where-Object { $_.EnvName -eq 'legacy' }
    Assert-Equal 'tracked+local' $legacyMeta.SourceType 'legacy source type'
    $secretMeta = $envList | Where-Object { $_.EnvName -eq 'secret' }
    Assert-Equal 'local-only' $secretMeta.SourceType 'secret source type'
    Pass-Test 'Get-DeployEnvList'

    # 3. 旧版单机向后兼容 & loadgen 兼容
    $legacyGameNodes = Resolve-NodeProfiles -Profile $legacyProf -Role 'gameserver' -Access 'rw'
    Assert-Equal 1 $legacyGameNodes.Count 'legacy gameserver single node'
    Assert-Equal 'server@192.168.109.128' (Get-SshTarget -Profile $legacyGameNodes[0]) 'legacy ssh target'
    Assert-Equal 2222 $legacyGameNodes[0].SshPort 'legacy ssh port'
    $legacyLgNodes = Resolve-NodeProfiles -Profile $legacyProf -Role 'loadgen' -Access 'rw'
    Assert-Equal 1 $legacyLgNodes.Count 'legacy loadgen single node'
    Assert-Equal 'bench@192.168.109.129' (Get-SshTarget -Profile $legacyLgNodes[0]) 'legacy loadgen target'
    $legacyUnique = Get-UniqueNodeProfiles -Profile $legacyProf -Roles @('loginserver', 'gameserver', 'crossserver') -Access 'ro'
    Assert-Equal 1 $legacyUnique.Count 'legacy single-host dedup'
    Assert-Equal 3 $legacyUnique[0].CoveredRoles.Count 'legacy dedup covers 3 roles'
    Pass-Test 'Legacy single-host & loadgen compatibility + dedup'

    # 4. ~/.ssh/config 别名模式 + 跳板机字段预留
    $prodProf = Get-DeployProfile -OpsRoot $tmpOps -EnvName 'prod-s1'
    $game2Ro = (Resolve-NodeProfiles -Profile $prodProf -Role 'gameserver' -Access 'ro' -Node 'game-2')[0]
    Assert-Equal 'prod-s1-game2-ro' (Get-SshTarget -Profile $game2Ro) 'alias mode omits user@'
    $sshArgs = Build-SshTransportArgs -Profile $game2Ro -Tool 'ssh'
    $scpArgs = Build-SshTransportArgs -Profile $game2Ro -Tool 'scp'
    Assert-True (-not ($sshArgs -contains '-p')) 'alias mode omits -p for ssh'
    Assert-True (-not ($scpArgs -contains '-P')) 'alias mode omits -P for scp'
    Assert-True ($sshArgs -contains 'BatchMode=yes') 'non-interactive ssh uses BatchMode=yes'
    Assert-True ($sshArgs -contains 'ProxyJump=corp-bastion') 'ssh includes ProxyJump'
    Assert-True ($scpArgs -contains 'ProxyJump=corp-bastion') 'scp includes ProxyJump'
    Assert-True ($sshArgs -contains 'ForwardAgent=no') 'ssh includes SshOptions'
    $sshInteractiveArgs = Build-SshTransportArgs -Profile $game2Ro -Tool 'ssh' -Interactive
    Assert-True (-not ($sshInteractiveArgs -contains 'BatchMode=yes')) 'interactive ssh omits BatchMode=yes'
    Assert-True (-not ($sshInteractiveArgs -contains '-n')) 'interactive ssh omits -n'
    Pass-Test 'SSH alias mode, ProxyJump/SshOptions & interactive switch'

    # 5. 多节点筛选与写操作护栏
    $allGamesRo = Resolve-NodeProfiles -Profile $prodProf -Role 'gameserver' -Access 'ro' -AllowImplicitMulti
    Assert-Equal 2 $allGamesRo.Count 'read-only implicit multi returns all gameserver nodes'
    Assert-Throws {
        Resolve-NodeProfiles -Profile $prodProf -Role 'gameserver' -Access 'rw'
    } '多台节点' 'write without -Node throws'
    $game1Rw = Resolve-NodeProfiles -Profile $prodProf -Role 'gameserver' -Access 'rw' -Node 'game-1'
    Assert-Equal 1 $game1Rw.Count 'explicit -Node game-1 returns 1'
    Assert-Equal 'prod-s1-game1-rw' (Get-SshTarget -Profile $game1Rw[0]) 'rw uses SshHostRw'
    $allGamesRw = Resolve-NodeProfiles -Profile $prodProf -Role 'gameserver' -Access 'rw' -Node 'all'
    Assert-Equal 2 $allGamesRw.Count 'explicit -Node all returns 2'
    Assert-Throws {
        Resolve-NodeProfiles -Profile $prodProf -Role 'gameserver' -Access 'ro' -Node 'game-99'
    } 'game-1, game-2' 'invalid -Node throws with available list'
    Pass-Test 'Multi-node selection & write guardrails'

    # 6. RO/RW 物理隔离（只读日志服禁止写通道）
    $logRo = Resolve-NodeProfiles -Profile $prodProf -Role 'logserver' -Access 'ro'
    Assert-Equal 1 $logRo.Count 'logserver ro resolves'
    Assert-Equal 'prod-s1-log-ro' (Get-SshTarget -Profile $logRo[0]) 'logserver uses SshHostRo'
    Assert-Throws {
        Resolve-NodeProfiles -Profile $prodProf -Role 'logserver' -Access 'rw'
    } '仅配置只读通道' 'prod read-only logserver rejects rw'
    Pass-Test 'RO/RW physical isolation enforcement'

    # 7. ConvertTo-BashSingleQuoted 防注入（不含双引号，兼容 PowerShell 5.1 与 7+）
    $quoted = ConvertTo-BashSingleQuoted -Value "ERROR; rm -rf /; 'test'"
    Assert-Equal "'ERROR; rm -rf /; '\''test'\'''" $quoted 'single quotes safely escaped'
    Pass-Test 'ConvertTo-BashSingleQuoted escaping'

    # 8. deploy.ps1 CLI 端到端测试（隔离临时目录）
    Assert-Throws {
        & $tmpDeployScript -Action status -Service gameserver
    } '必须显式指定 -Env' 'deploy.ps1 rejects missing -Env'

    $listOut = (& $tmpDeployScript -Action list-envs 6>&1 | Out-String)
    Assert-True ($listOut -match 'prod-s1') 'CLI list-envs displays prod-s1'

    Assert-Throws {
        & $tmpDeployScript -Env prod-s1 -Action deploy -Service gameserver -Node game-1 -SkipBuild
    } '禁止非人工交互执行写操作' 'CLI blocks non-interactive prod write without -ConfirmProdWrite'

    $dryDeploy = (& $tmpDeployScript -Env prod-s1 -Action deploy -Service gameserver -Node game-2 -Mode fast -SkipBuild -DryRun 6>&1 | Out-String)
    Assert-True ($dryDeploy -match 'prod-s1-game2-rw') 'CLI deploy DryRun routes to prod-s1-game2-rw'
    Assert-True ($dryDeploy -notmatch 'prod-s1-game1-rw') 'CLI deploy DryRun excludes game-1'
    Assert-True ($dryDeploy -notmatch 'System\.Object\[\]') 'CLI deploy DryRun ssh args are flat strings'
    Assert-True ($dryDeploy -match 'BatchMode=yes') 'CLI deploy DryRun includes BatchMode=yes'

    $dryLog = (& $tmpDeployScript -Env prod-s1 -Action log-query -Pattern "O'Brien|ERROR" -DryRun 6>&1 | Out-String)
    Assert-True ($dryLog -match 'prod-s1-log-ro') 'CLI log-query DryRun routes to logserver ro'
    Assert-True ($dryLog -match '/data/game-logs') 'CLI log-query DryRun uses LogRoot'

    Assert-Throws {
        & $tmpDeployScript -Env prod-s1 -Action log-query -LogFile '../secrets.conf' -DryRun
    } '非法 -LogFile' 'CLI log-query rejects path traversal'
    Assert-Throws {
        & $tmpDeployScript -Env prod-s1 -Action log-query -LogFile '/etc/passwd' -DryRun
    } '非法 -LogFile' 'CLI log-query rejects absolute path'
    $drySubpathLog = (& $tmpDeployScript -Env prod-s1 -Action log-query -LogFile 'system/app.jsonl' -DryRun 6>&1 | Out-String)
    Assert-True ($drySubpathLog -match "-path '\*/system/app\.jsonl'") 'CLI log-query uses -path for relative subdir LogFile'
    Assert-True ($drySubpathLog -notmatch '\[DRY-RUN\] ssh[^\r\n]*"') 'CLI log-query (tail) remote cmd contains no bare double quotes (PS 5.1 safe)'
    Assert-True ($dryLog -notmatch '\[DRY-RUN\] ssh[^\r\n]*"') 'CLI log-query (grep) remote cmd contains no bare double quotes (PS 5.1 safe)'
    Pass-Test 'deploy.ps1 CLI end-to-end routing & safety gates'

    # 9. ConvertTo-NativeSshArg 在 Legacy 模式下正确转义双引号与含空格尾部反斜杠
    $deployMod = Get-Module DeployCommon | Select-Object -First 1
    $legacyRes = & $deployMod {
        $prevPassing = if (Test-Path Variable:PSNativeCommandArgumentPassing) { $PSNativeCommandArgumentPassing } else { $null }
        try {
            $PSNativeCommandArgumentPassing = 'Legacy'
            return @{
                TrailingSlashWithSpace = (ConvertTo-NativeSshArg -Value 'echo C:\dir\')
                TrailingSlashNoSpace   = (ConvertTo-NativeSshArg -Value 'C:\dir\')
                QuotedAndTrailingSlash = (ConvertTo-NativeSshArg -Value 'echo "a" C:\dir\')
            }
        } finally {
            if ($null -ne $prevPassing) {
                $PSNativeCommandArgumentPassing = $prevPassing
            }
        }
    }
    Assert-Equal 'echo C:\dir\\' $legacyRes.TrailingSlashWithSpace 'Legacy mode doubles trailing backslash when value contains whitespace'
    Assert-Equal 'C:\dir\' $legacyRes.TrailingSlashNoSpace 'Legacy mode keeps trailing backslash untouched without whitespace'
    Assert-Equal 'echo \"a\" C:\dir\\' $legacyRes.QuotedAndTrailingSlash 'Legacy mode escapes both quotes and trailing backslash'
    Pass-Test 'ConvertTo-NativeSshArg legacy quote & trailing backslash escaping'

    Write-Host "`nAll $passed deploy-routing tests passed!" -ForegroundColor Green
} finally {
    if (Test-Path $tmpOps) {
        Remove-Item -Recurse -Force $tmpOps -ErrorAction SilentlyContinue
    }
}
