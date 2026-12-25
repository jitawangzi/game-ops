# ==============================================================================
# game-ops Windows 部署公共模块 (兼容 PowerShell 5.1 与 PowerShell 7+)
# @author shuyongqiang
# ==============================================================================

Set-StrictMode -Version Latest

function Write-OpsLog {
    param(
        [Parameter(Mandatory)][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $color = switch ($Level) {
        'STEP'  { 'Cyan' }
        'INFO'  { 'Green' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
        default { 'Gray' }
    }
    Write-Host "[$ts] [$Level] $Message" -ForegroundColor $color
}

function Resolve-NormalizedService {
    param([string]$Service)
    switch ($Service.ToLowerInvariant()) {
        'game'        { return 'gameserver' }
        'gameserver'  { return 'gameserver' }
        'cross'       { return 'crossserver' }
        'crossserver' { return 'crossserver' }
        'login'       { return 'loginserver' }
        'loginserver' { return 'loginserver' }
        'all'         { return 'all' }
        default       { throw "不支持的服务名: $Service（允许: gameserver|crossserver|loginserver|all）" }
    }
}

function ConvertTo-BashSingleQuoted {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return "''" }
    return "'" + $Value.Replace("'", "'\''") + "'"
}

function Get-DeployProfile {
    param(
        [Parameter(Mandatory)][string]$OpsRoot,
        [Parameter(Mandatory)][string]$EnvName
    )
    $envDir = Join-Path $OpsRoot 'deploy\envs'
    $envFile = Join-Path $envDir "$EnvName.psd1"
    $localFile = Join-Path $envDir "$EnvName.local.psd1"
    $hasBase = Test-Path $envFile
    $hasLocal = Test-Path $localFile

    if (-not $hasBase -and -not $hasLocal) {
        throw "未找到环境部署配置文件: $envFile（也不存在 $localFile）"
    }

    $cfg = @{}
    if ($hasBase) {
        $cfg = Import-PowerShellDataFile -Path $envFile
    }

    # 合并本机覆盖配置（*.local.psd1，已加入 .gitignore）；Nodes 按 role 逐项合并
    if ($hasLocal) {
        $localCfg = Import-PowerShellDataFile -Path $localFile
        foreach ($k in $localCfg.Keys) {
            if ($k -eq 'Nodes' -and $cfg.ContainsKey('Nodes') -and ($cfg['Nodes'] -is [hashtable]) -and ($localCfg['Nodes'] -is [hashtable])) {
                foreach ($roleKey in $localCfg['Nodes'].Keys) {
                    $cfg['Nodes'][$roleKey] = $localCfg['Nodes'][$roleKey]
                }
            } else {
                $cfg[$k] = $localCfg[$k]
            }
        }
    }

    if (-not $cfg.ContainsKey('EnvName') -or [string]::IsNullOrWhiteSpace($cfg['EnvName'])) {
        $cfg['EnvName'] = $EnvName
    }
    if (-not $cfg.ContainsKey('IsProduction')) {
        $cfg['IsProduction'] = ($cfg['EnvName'] -match '(?i)^prod($|[-_])')
    }

    # 自动推导游戏源码仓库路径（优先配置 -> 上级目录 pom.xml（嵌套在 server/ops 时）-> 环境变量 workspace）
    $gameRepoVal = if ($cfg.ContainsKey('GameRepoPath')) { [string]$cfg['GameRepoPath'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($gameRepoVal)) {
        $parentDir = Split-Path -Parent $OpsRoot
        if ($parentDir -and (Test-Path (Join-Path $parentDir 'pom.xml'))) {
            $cfg['GameRepoPath'] = $parentDir
        } elseif ($env:workspace) {
            $cfg['GameRepoPath'] = $env:workspace
        } else {
            $cfg['GameRepoPath'] = ''
        }
    }
    $metaVal = if ($cfg.ContainsKey('MetaFolderPath')) { [string]$cfg['MetaFolderPath'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($metaVal) -and $env:metafolder) {
        $cfg['MetaFolderPath'] = $env:metafolder
    } elseif (-not $cfg.ContainsKey('MetaFolderPath')) {
        $cfg['MetaFolderPath'] = ''
    }
    $javaVal = if ($cfg.ContainsKey('JavaHome')) { [string]$cfg['JavaHome'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($javaVal) -and $env:JAVA_HOME) {
        $cfg['JavaHome'] = $env:JAVA_HOME
    } elseif (-not $cfg.ContainsKey('JavaHome')) {
        $cfg['JavaHome'] = ''
    }

    if (-not $cfg.ContainsKey('RemoteBaseDir') -or [string]::IsNullOrWhiteSpace($cfg['RemoteBaseDir'])) {
        $cfg['RemoteBaseDir'] = '/server'
    }
    if (-not $cfg.ContainsKey('RemoteOpsRoot') -or [string]::IsNullOrWhiteSpace($cfg['RemoteOpsRoot'])) {
        $cfg['RemoteOpsRoot'] = "$($cfg['RemoteBaseDir'])/ops"
    }
    if (-not $cfg.ContainsKey('RemotePackageDir') -or [string]::IsNullOrWhiteSpace($cfg['RemotePackageDir'])) {
        $cfg['RemotePackageDir'] = "$($cfg['RemoteBaseDir'])/packages"
    }
    if (-not $cfg.ContainsKey('RemoteAgentDir') -or [string]::IsNullOrWhiteSpace($cfg['RemoteAgentDir'])) {
        $cfg['RemoteAgentDir'] = "$($cfg['RemoteBaseDir'])/game/agent"
    }
    if (-not $cfg.ContainsKey('DefaultServices') -or -not $cfg['DefaultServices']) {
        $cfg['DefaultServices'] = @('loginserver', 'crossserver', 'gameserver')
    }

    return $cfg
}

function Get-DeployEnvList {
    param([Parameter(Mandatory)][string]$OpsRoot)

    $envDir = Join-Path $OpsRoot 'deploy\envs'
    if (-not (Test-Path $envDir)) {
        return @()
    }

    $envMap = @{}
    Get-ChildItem -Path $envDir -File -Filter '*.psd1' | ForEach-Object {
        $name = $_.Name
        if ($name -like '*.example' -or $name -like '*.example.psd1') {
            return
        }
        if ($name -like '*.local.psd1') {
            $envName = $name.Substring(0, $name.Length - '.local.psd1'.Length)
            if ($envMap.ContainsKey($envName)) {
                $envMap[$envName] = 'tracked+local'
            } else {
                $envMap[$envName] = 'local-only'
            }
        } else {
            $envName = [System.IO.Path]::GetFileNameWithoutExtension($name)
            if ($envMap.ContainsKey($envName)) {
                $envMap[$envName] = 'tracked+local'
            } else {
                $envMap[$envName] = 'tracked'
            }
        }
    }

    $result = @()
    $knownRoles = @('loginserver', 'gameserver', 'crossserver', 'logserver', 'loadgen', 'middleware')
    foreach ($envName in ($envMap.Keys | Sort-Object)) {
        $prof = Get-DeployProfile -OpsRoot $OpsRoot -EnvName $envName
        $rolesSummary = [ordered]@{}
        foreach ($r in $knownRoles) {
            $rawNodes = Get-RawNodeList -Profile $prof -Role $r
            if ($rawNodes.Count -eq 0) { continue }
            $nodeSummaries = @()
            for ($i = 0; $i -lt $rawNodes.Count; $i++) {
                $n = $rawNodes[$i]
                $nodeId = if ($n.ContainsKey('Id') -and -not [string]::IsNullOrWhiteSpace($n['Id'])) { [string]$n['Id'] } else { "$r-$($i + 1)" }
                $roHost = if ($n.ContainsKey('SshHostRo') -and $n['SshHostRo']) { [string]$n['SshHostRo'] } elseif ($n.ContainsKey('SshHost') -and $n['SshHost']) { [string]$n['SshHost'] } else { '' }
                $rwHost = if ($n.ContainsKey('SshHostRw') -and $n['SshHostRw']) { [string]$n['SshHostRw'] } elseif ($n.ContainsKey('SshHost') -and $n['SshHost']) { [string]$n['SshHost'] } else { '' }
                if ($roHost -and $rwHost -and $roHost -ne $rwHost) {
                    $nodeSummaries += "${nodeId}(ro:${roHost},rw:${rwHost})"
                } elseif ($roHost -and -not $rwHost) {
                    $nodeSummaries += "${nodeId}(ro:${roHost})"
                } else {
                    $nodeSummaries += "${nodeId}(${roHost})"
                }
            }
            $rolesSummary[$r] = $nodeSummaries
        }

        $aliases = @()
        if ($prof.ContainsKey('Aliases') -and $prof['Aliases']) {
            $aliases = @($prof['Aliases'] | ForEach-Object { [string]$_ })
        }
        $displayName = if ($prof.ContainsKey('DisplayName') -and -not [string]::IsNullOrWhiteSpace($prof['DisplayName'])) {
            [string]$prof['DisplayName']
        } else {
            $envName
        }

        $result += [pscustomobject]@{
            EnvName      = $envName
            DisplayName  = $displayName
            Aliases      = $aliases
            IsProduction = [bool]$prof['IsProduction']
            SourceType   = $envMap[$envName]
            Roles        = $rolesSummary
        }
    }

    return ,@($result)
}

function Get-RawNodeList {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$Role
    )

    if ($Profile.ContainsKey('Nodes') -and ($Profile['Nodes'] -is [hashtable]) -and $Profile['Nodes'].ContainsKey($Role)) {
        $entry = $Profile['Nodes'][$Role]
        if ($null -eq $entry) { return ,@(@()) }
        if ($entry -is [hashtable]) {
            return ,@($entry)
        }
        return ,@(@($entry | Where-Object { $_ -is [hashtable] }))
    }

    # 向下兼容旧版单机配置（无 Nodes 字段）
    if ($Role -eq 'loadgen') {
        if ($Profile.ContainsKey('LoadGenSshHost') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['LoadGenSshHost'])) {
            $lgNode = @{
                Id            = 'loadgen-1'
                SshHost       = [string]$Profile['LoadGenSshHost']
                SshUser       = if ($Profile.ContainsKey('LoadGenSshUser') -and $Profile['LoadGenSshUser']) { [string]$Profile['LoadGenSshUser'] } else { 'server' }
                SshPort       = if ($Profile.ContainsKey('LoadGenSshPort') -and $Profile['LoadGenSshPort']) { [int]$Profile['LoadGenSshPort'] } else { 22 }
                RemoteBaseDir = if ($Profile.ContainsKey('LoadGenRemoteDir') -and $Profile['LoadGenRemoteDir']) { [string]$Profile['LoadGenRemoteDir'] } else { '/server/stress' }
            }
            if ($Profile.ContainsKey('LoadGenJavaHome')) { $lgNode['JavaHome'] = $Profile['LoadGenJavaHome'] }
            if ($Profile.ContainsKey('LoadGenMaxHeapMb')) { $lgNode['MaxHeapMb'] = $Profile['LoadGenMaxHeapMb'] }
            return ,@($lgNode)
        }
        return ,@(@())
    }

    if ($Role -in @('loginserver', 'gameserver', 'crossserver', 'middleware')) {
        if ($Profile.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['SshHost'])) {
            $fallback = @{
                Id      = "$Role-1"
                SshHost = [string]$Profile['SshHost']
            }
            if ($Profile.ContainsKey('SshUser') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['SshUser'])) {
                $fallback['SshUser'] = [string]$Profile['SshUser']
            }
            if ($Profile.ContainsKey('SshPort') -and $Profile['SshPort']) {
                $fallback['SshPort'] = [int]$Profile['SshPort']
            }
            return ,@($fallback)
        }
    }

    return ,@(@())
}

function Resolve-NodeProfiles {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][ValidateSet('loginserver', 'gameserver', 'crossserver', 'logserver', 'loadgen', 'middleware')][string]$Role,
        [ValidateSet('ro', 'rw')][string]$Access = 'ro',
        [string]$Node = '',
        [switch]$AllowImplicitMulti
    )

    $envName = if ($Profile.ContainsKey('EnvName')) { [string]$Profile['EnvName'] } else { 'unknown' }
    $isProd = $Profile.ContainsKey('IsProduction') -and [bool]$Profile['IsProduction']
    $rawNodes = Get-RawNodeList -Profile $Profile -Role $Role

    if ($rawNodes.Count -eq 0) {
        return ,@(@())
    }

    # 为每个节点生成稳定 Id
    $indexedNodes = @()
    for ($i = 0; $i -lt $rawNodes.Count; $i++) {
        $n = $rawNodes[$i]
        $nodeId = if ($n.ContainsKey('Id') -and -not [string]::IsNullOrWhiteSpace([string]$n['Id'])) {
            [string]$n['Id']
        } else {
            "$Role-$($i + 1)"
        }
        $indexedNodes += [pscustomobject]@{
            Id   = $nodeId
            Data = $n
        }
    }

    $availableIds = @($indexedNodes | ForEach-Object { $_.Id })

    # 节点筛选（多节点写操作必须显式指定 -Node）
    $selected = @()
    if (-not [string]::IsNullOrWhiteSpace($Node)) {
        if ($Node -ieq 'all') {
            $selected = $indexedNodes
        } else {
            $requested = @($Node -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            foreach ($reqId in $requested) {
                $match = $indexedNodes | Where-Object { $_.Id -ieq $reqId } | Select-Object -First 1
                if (-not $match) {
                    throw "环境 [$envName] 角色 [$Role] 下未找到节点 [$reqId]。可用节点: $($availableIds -join ', ')"
                }
                $selected += $match
            }
        }
    } else {
        if ($indexedNodes.Count -eq 1) {
            $selected = $indexedNodes
        } elseif ($AllowImplicitMulti) {
            $selected = $indexedNodes
        } else {
            throw "安全拦截：角色 [$Role] 在环境 [$envName] 下存在多台节点 ($($availableIds -join ', '))，请显式指定 -Node <id> 或 -Node all"
        }
    }

    $inheritKeys = @(
        'EnvName', 'IsProduction', 'RemoteBaseDir', 'RemoteOpsRoot', 'RemotePackageDir',
        'RemoteAgentDir', 'GameRepoPath', 'MetaFolderPath', 'JavaHome', 'MavenBin',
        'SevenZipBin', 'DefaultServices', 'ProxyJump', 'SshOptions'
    )

    $resolved = @()
    foreach ($item in $selected) {
        $n = $item.Data
        $nodeId = $item.Id
        $out = @{}
        foreach ($k in $inheritKeys) {
            if ($Profile.ContainsKey($k)) {
                $out[$k] = $Profile[$k]
            }
        }

        $hasExplicitRo = $n.ContainsKey('SshHostRo') -and -not [string]::IsNullOrWhiteSpace([string]$n['SshHostRo'])
        $hasExplicitRw = $n.ContainsKey('SshHostRw') -and -not [string]::IsNullOrWhiteSpace([string]$n['SshHostRw'])
        $hasSingleHost = $n.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$n['SshHost'])
        $usesAliasMode = $hasExplicitRo -or $hasExplicitRw

        if ($Access -eq 'rw') {
            if ($isProd -and $hasExplicitRo -and -not $hasExplicitRw -and -not $hasSingleHost) {
                throw "安全拦截：生产环境 [$envName] 节点 [$nodeId] 仅配置只读通道 (SshHostRo)，禁止执行写操作"
            }
            if ($isProd -and $hasExplicitRo -and $hasExplicitRw -and ([string]$n['SshHostRo'] -ieq [string]$n['SshHostRw'])) {
                Write-OpsLog -Level 'WARN' -Message "生产环境 [$envName] 节点 [$nodeId] 的 SshHostRo 与 SshHostRw 相同 ($($n['SshHostRw']))，建议按权限物理隔离双别名"
            }
            if ($hasExplicitRw) {
                $out['SshHost'] = [string]$n['SshHostRw']
            } elseif ($hasSingleHost) {
                $out['SshHost'] = [string]$n['SshHost']
            } elseif ($Profile.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['SshHost'])) {
                $out['SshHost'] = [string]$Profile['SshHost']
            } else {
                throw "环境 [$envName] 节点 [$nodeId] 未配置可用于写操作的 SSH 主机 (SshHostRw/SshHost)"
            }
        } else {
            if ($hasExplicitRo) {
                $out['SshHost'] = [string]$n['SshHostRo']
            } elseif ($hasSingleHost) {
                $out['SshHost'] = [string]$n['SshHost']
            } elseif ($Profile.ContainsKey('SshHost') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['SshHost'])) {
                $out['SshHost'] = [string]$Profile['SshHost']
            } else {
                throw "环境 [$envName] 节点 [$nodeId] 未配置可用于只读操作的 SSH 主机 (SshHostRo/SshHost)"
            }
        }

        # SshUser：优先节点显式值；别名模式（SshHostRo/Rw）下不继承顶层 SshUser，以免覆盖 ~/.ssh/config
        $userKey = if ($Access -eq 'rw') { 'SshUserRw' } else { 'SshUserRo' }
        if ($n.ContainsKey($userKey) -and -not [string]::IsNullOrWhiteSpace([string]$n[$userKey])) {
            $out['SshUser'] = [string]$n[$userKey]
        } elseif ($n.ContainsKey('SshUser') -and -not [string]::IsNullOrWhiteSpace([string]$n['SshUser'])) {
            $out['SshUser'] = [string]$n['SshUser']
        } elseif (-not $usesAliasMode -and $Profile.ContainsKey('SshUser') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['SshUser'])) {
            $out['SshUser'] = [string]$Profile['SshUser']
        }

        # SshPort：优先节点显式值；别名模式下不继承顶层 SshPort，以免覆盖 ~/.ssh/config
        $portKey = if ($Access -eq 'rw') { 'SshPortRw' } else { 'SshPortRo' }
        if ($n.ContainsKey($portKey) -and $n[$portKey]) {
            $out['SshPort'] = [int]$n[$portKey]
        } elseif ($n.ContainsKey('SshPort') -and $n['SshPort']) {
            $out['SshPort'] = [int]$n['SshPort']
        } elseif (-not $usesAliasMode -and $Profile.ContainsKey('SshPort') -and $Profile['SshPort']) {
            $out['SshPort'] = [int]$Profile['SshPort']
        }

        # 节点级路径与跳板机选项覆盖
        foreach ($optKey in @('RemoteBaseDir', 'RemoteOpsRoot', 'RemotePackageDir', 'RemoteAgentDir', 'LogRoot', 'ProxyJump', 'SshOptions', 'JavaHome', 'MaxHeapMb')) {
            if ($n.ContainsKey($optKey) -and $null -ne $n[$optKey] -and -not [string]::IsNullOrWhiteSpace([string]$n[$optKey])) {
                $out[$optKey] = $n[$optKey]
            }
        }
        if ($n.ContainsKey('RemoteBaseDir') -and -not $n.ContainsKey('RemoteOpsRoot')) {
            $out['RemoteOpsRoot'] = "$($out['RemoteBaseDir'])/ops"
        }
        if ($n.ContainsKey('RemoteBaseDir') -and -not $n.ContainsKey('RemotePackageDir')) {
            $out['RemotePackageDir'] = "$($out['RemoteBaseDir'])/packages"
        }
        if ($n.ContainsKey('RemoteBaseDir') -and -not $n.ContainsKey('RemoteAgentDir')) {
            $out['RemoteAgentDir'] = "$($out['RemoteBaseDir'])/game/agent"
        }

        $out['NodeId'] = $nodeId
        $out['NodeRole'] = $Role
        $out['AccessMode'] = $Access
        $out['CoveredRoles'] = @($Role)
        $resolved += $out
    }

    return ,@($resolved)
}

function Get-UniqueNodeProfiles {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string[]]$Roles,
        [ValidateSet('ro', 'rw')][string]$Access = 'ro',
        [string]$Node = '',
        [switch]$AllowImplicitMulti
    )

    $uniqueMap = [ordered]@{}
    foreach ($r in $Roles) {
        $nodes = Resolve-NodeProfiles -Profile $Profile -Role $r -Access $Access -Node $Node -AllowImplicitMulti:$AllowImplicitMulti
        foreach ($np in $nodes) {
            $target = Get-SshTarget -Profile $np
            $portStr = if ($np.ContainsKey('SshPort') -and $np['SshPort']) { [string]$np['SshPort'] } else { '' }
            $jumpStr = if ($np.ContainsKey('ProxyJump') -and $np['ProxyJump']) { [string]$np['ProxyJump'] } else { '' }
            $dedupKey = "$target|$portStr|$jumpStr"
            if ($uniqueMap.Contains($dedupKey)) {
                $existing = $uniqueMap[$dedupKey]
                if ($existing['CoveredRoles'] -notcontains $r) {
                    $existing['CoveredRoles'] = @($existing['CoveredRoles']) + $r
                }
            } else {
                $uniqueMap[$dedupKey] = $np
            }
        }
    }

    return ,@($uniqueMap.Values)
}

function Get-SshTarget {
    param([hashtable]$Profile)
    $hostName = if ($Profile.ContainsKey('SshHost')) { [string]$Profile['SshHost'] } else { '' }
    if ($Profile.ContainsKey('SshUser') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['SshUser'])) {
        return "$($Profile['SshUser'])@$hostName"
    }
    return $hostName
}

function Build-SshTransportArgs {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][ValidateSet('ssh', 'scp')][string]$Tool,
        [switch]$Interactive
    )

    $argsList = @()
    if ($Tool -eq 'ssh' -and -not $Interactive) {
        $argsList += '-n'
    }
    if (-not $Interactive) {
        $argsList += @('-o', 'BatchMode=yes')
    }
    $argsList += @(
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=10'
    )
    if ($Tool -eq 'ssh') {
        $argsList += @(
            '-o', 'ServerAliveInterval=10',
            '-o', 'ServerAliveCountMax=3'
        )
    }

    if ($Profile.ContainsKey('SshPort') -and $Profile['SshPort']) {
        $portNum = [int]$Profile['SshPort']
        if ($portNum -gt 0) {
            $portFlag = if ($Tool -eq 'scp') { '-P' } else { '-p' }
            $argsList += @($portFlag, [string]$portNum)
        }
    }

    if ($Profile.ContainsKey('ProxyJump') -and -not [string]::IsNullOrWhiteSpace([string]$Profile['ProxyJump'])) {
        $argsList += @('-o', "ProxyJump=$($Profile['ProxyJump'])")
    }

    if ($Profile.ContainsKey('SshOptions') -and $null -ne $Profile['SshOptions']) {
        foreach ($opt in @($Profile['SshOptions'])) {
            $optStr = [string]$opt
            if (-not [string]::IsNullOrWhiteSpace($optStr)) {
                $argsList += $optStr
            }
        }
    }

    return [string[]]$argsList
}

function ConvertTo-NativeSshArg {
    param([Parameter(Mandatory)][string]$Value)
    # Windows PowerShell 5.1 与 PS 7 Legacy 模式在调用原生 ssh.exe 时会剥离未转义的字面量双引号，
    # 且当参数含空白并由外层自动加引号时，尾部连续反斜杠会转义闭合双引号
    $isLegacyPassing = ($PSVersionTable.PSVersion.Major -lt 7) -or (
        (Test-Path Variable:PSNativeCommandArgumentPassing) -and ([string]$PSNativeCommandArgumentPassing -eq 'Legacy')
    )
    if ($isLegacyPassing) {
        $escaped = $Value
        if ($escaped.Contains('"')) {
            $escaped = [regex]::Replace($escaped, '(\\*)"', '$1$1\"')
        }
        if (($escaped -match '\s') -and $escaped.EndsWith('\')) {
            $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        }
        return $escaped
    }
    return $Value
}

function Invoke-RemoteSsh {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$Command,
        [switch]$Interactive,
        [switch]$DryRun,
        [switch]$AllowFailure
    )
    $target = Get-SshTarget -Profile $Profile
    $sshArgs = @(Build-SshTransportArgs -Profile $Profile -Tool 'ssh' -Interactive:$Interactive)

    if ($DryRun) {
        $dryArgs = @($sshArgs + @($target, $Command))
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] ssh $($dryArgs -join ' ')"
        return
    }

    $sshArgs += @($target, (ConvertTo-NativeSshArg -Value $Command))
    & ssh @sshArgs
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "远程 SSH 命令执行失败 (ExitCode=$code): $Command"
    }
}

function Invoke-RemoteScp {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$RemotePath,
        [switch]$Interactive,
        [switch]$DryRun
    )
    if (-not (Test-Path $LocalPath)) {
        throw "本地文件不存在，无法上传: $LocalPath"
    }
    if ($LocalPath.StartsWith('-') -or $RemotePath.StartsWith('-')) {
        throw "SCP 路径禁止以 '-' 开头: LocalPath='$LocalPath', RemotePath='$RemotePath'"
    }

    $target = Get-SshTarget -Profile $Profile
    $scpArgs = @(Build-SshTransportArgs -Profile $Profile -Tool 'scp' -Interactive:$Interactive)
    $scpArgs += @('--', $LocalPath, "${target}:${RemotePath}")

    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] scp $($scpArgs -join ' ')"
        return
    }

    $sizeMB = [math]::Round((Get-Item $LocalPath).Length / 1MB, 2)
    Write-OpsLog -Level 'INFO' -Message "上传文件: $LocalPath (${sizeMB} MB) -> ${target}:${RemotePath}"
    & scp @scpArgs
    if ($LASTEXITCODE -ne 0) {
        throw "SCP 上传失败 (ExitCode=$LASTEXITCODE): $LocalPath -> $RemotePath"
    }
}

function Invoke-RemoteScpDownload {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$RemotePath,
        [Parameter(Mandatory)][string]$LocalPath,
        [switch]$Recursive,
        [switch]$Interactive,
        [switch]$DryRun,
        [switch]$AllowFailure
    )
    if ($RemotePath.StartsWith('-') -or $LocalPath.StartsWith('-')) {
        throw "SCP 路径禁止以 '-' 开头: RemotePath='$RemotePath', LocalPath='$LocalPath'"
    }
    $target = Get-SshTarget -Profile $Profile
    $scpArgs = @(Build-SshTransportArgs -Profile $Profile -Tool 'scp' -Interactive:$Interactive)
    if ($Recursive) { $scpArgs += '-r' }
    $scpArgs += @('--', "${target}:${RemotePath}", $LocalPath)

    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] scp $($scpArgs -join ' ')"
        return
    }

    $parentDir = Split-Path -Parent $LocalPath
    if ($parentDir -and -not (Test-Path $parentDir)) {
        New-Item -ItemType Directory -Force -Path $parentDir | Out-Null
    }
    & scp @scpArgs
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "SCP 下载失败 (ExitCode=$code): ${target}:${RemotePath} -> $LocalPath"
    }
}

function Invoke-RemoteSshCapture {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$Command,
        [switch]$Interactive,
        [switch]$AllowFailure
    )
    $target = Get-SshTarget -Profile $Profile
    $sshArgs = @(Build-SshTransportArgs -Profile $Profile -Tool 'ssh' -Interactive:$Interactive)
    $sshArgs += @($target, (ConvertTo-NativeSshArg -Value $Command))
    $stderrFile = [System.IO.Path]::GetTempFileName()
    $prevEap = $ErrorActionPreference
    $stdoutLines = @()
    $stderrText = ''
    $code = 0
    try {
        # 避免 PS 5.1 在 $ErrorActionPreference='Stop' 下把正常 SSH stderr 警告转为终止性错误，并防止警告污染 stdout
        $ErrorActionPreference = 'Continue'
        $stdoutLines = @(& ssh @sshArgs 2> $stderrFile | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
        if (Test-Path $stderrFile) {
            $stderrText = ([System.IO.File]::ReadAllText($stderrFile)).Trim()
        }
    } finally {
        $ErrorActionPreference = $prevEap
        Remove-Item -Force -ErrorAction SilentlyContinue $stderrFile
    }
    if ($code -ne 0 -and -not $AllowFailure) {
        $detailParts = New-Object System.Collections.Generic.List[string]
        foreach ($line in $stdoutLines) { $detailParts.Add($line) }
        if ($stderrText) { $detailParts.Add($stderrText) }
        throw "远程 SSH 命令执行失败 (ExitCode=$code): $Command`n$($detailParts -join "`n")"
    }
    return $stdoutLines
}

function Sync-OpsToRemote {
    param(
        [Parameter(Mandatory)][string]$OpsRoot,
        [Parameter(Mandatory)][hashtable]$Profile,
        [switch]$Interactive,
        [switch]$DryRun
    )
    $remoteOps = $Profile.RemoteOpsRoot
    $envName = $Profile.EnvName

    Write-OpsLog -Level 'STEP' -Message "同步 game-ops 脚本与配置 -> $(Get-SshTarget -Profile $Profile):$remoteOps (自动转 LF + chmod +x)"

    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] 打包 bin/ lib/ config/ (LF 归一化，排除 secrets.conf) 并同步至 $remoteOps"
        $qInitScript = ConvertTo-BashSingleQuoted -Value "$remoteOps/bin/init-host.sh"
        $qEnvName = ConvertTo-BashSingleQuoted -Value $envName
        Invoke-RemoteSsh -Profile $Profile -Command "bash $qInitScript --env $qEnvName" -Interactive:$Interactive -DryRun
        return
    }

    $staging = Join-Path ([System.IO.Path]::GetTempPath()) ("game_ops_sync_" + [Guid]::NewGuid().ToString('N'))
    $tarPath = "$staging.tar.gz"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $lfExts = @('.sh', '.conf', '.cfg', '.properties', '.sql', '.example', '.yml', '.yaml', '.tmpl', '.json', '.xml', '.md')

    try {
        New-Item -ItemType Directory -Force -Path $staging | Out-Null

        foreach ($folder in @('bin', 'lib', 'config')) {
            $srcDir = Join-Path $OpsRoot $folder
            if (-not (Test-Path $srcDir)) { continue }

            Get-ChildItem -Path $srcDir -Recurse -File | ForEach-Object {
                $relPath = $_.FullName.Substring($OpsRoot.Length).TrimStart('\', '/')
                # 绝不覆盖服务器本地密钥与当前环境标记
                if ($_.Name -eq 'secrets.conf' -or $_.Name -eq 'current_env' -or $_.Name -like '*.local.conf') {
                    return
                }

                $destFile = Join-Path $staging $relPath
                $destParent = Split-Path -Parent $destFile
                if (-not (Test-Path $destParent)) {
                    New-Item -ItemType Directory -Force -Path $destParent | Out-Null
                }

                $ext = $_.Extension.ToLowerInvariant()
                if ($lfExts -contains $ext) {
                    $text = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8)
                    $text = $text.Replace("`r`n", "`n").Replace("`r", "`n")
                    [System.IO.File]::WriteAllText($destFile, $text, $utf8NoBom)
                } else {
                    Copy-Item -Path $_.FullName -Destination $destFile -Force
                }
            }
        }

        & tar -czf $tarPath -C $staging bin lib config
        if ($LASTEXITCODE -ne 0) {
            throw "本地 tar 打包 game-ops 失败 (ExitCode=$LASTEXITCODE)"
        }

        $randSuffix = [Guid]::NewGuid().ToString('N').Substring(0, 8)
        $remoteTmp = "/tmp/game_ops_sync_$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))_${randSuffix}.tar.gz"
        Invoke-RemoteScp -Profile $Profile -LocalPath $tarPath -RemotePath $remoteTmp -Interactive:$Interactive

        $qRemoteTmp = ConvertTo-BashSingleQuoted -Value $remoteTmp
        $qRemoteOps = ConvertTo-BashSingleQuoted -Value $remoteOps
        $qRemoteBin = ConvertTo-BashSingleQuoted -Value "$remoteOps/bin"
        $qRemoteLib = ConvertTo-BashSingleQuoted -Value "$remoteOps/lib"
        $qInitScript = ConvertTo-BashSingleQuoted -Value "$remoteOps/bin/init-host.sh"
        $qEnvName = ConvertTo-BashSingleQuoted -Value $envName

        $qTrapRm = ConvertTo-BashSingleQuoted -Value "rm -f $qRemoteTmp"
        $remoteCmd = @(
            "set -euo pipefail",
            "trap $qTrapRm EXIT",
            "mkdir -p $qRemoteOps",
            "tar -xzf $qRemoteTmp -C $qRemoteOps",
            "find $qRemoteBin $qRemoteLib -type f -name '*.sh' -exec chmod +x {} +",
            "bash $qInitScript --env $qEnvName"
        ) -join '; '

        Invoke-RemoteSsh -Profile $Profile -Command $remoteCmd -Interactive:$Interactive
        Write-OpsLog -Level 'INFO' -Message "game-ops 同步与宿主机初始化完成！"
    } finally {
        if (Test-Path $staging) { Remove-Item -Recurse -Force $staging -ErrorAction SilentlyContinue }
        if (Test-Path $tarPath) { Remove-Item -Force $tarPath -ErrorAction SilentlyContinue }
    }
}

function Sync-ConfigTables {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [switch]$CopyToTarget,
        [switch]$DryRun
    )
    $repo = $Profile.GameRepoPath
    $meta = $Profile.MetaFolderPath

    if (-not (Test-Path $meta)) {
        throw "数表目录不存在: $meta"
    }
    $outputDir = Join-Path $meta 'output'
    if (-not (Test-Path $outputDir)) {
        throw "数表 output 目录不存在: $outputDir"
    }

    Write-OpsLog -Level 'STEP' -Message "同步策划数表 (Java 配置类 + XML) : $outputDir -> $repo"
    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] 同步 entity/enum/init/manager 与 xml/data (CopyToTarget=$CopyToTarget)"
        return
    }

    $excludeList = @()
    $excludeFile = Join-Path $repo 'game\tool\exclude.txt'
    if (Test-Path $excludeFile) {
        $excludeList = Get-Content $excludeFile | ForEach-Object {
            $_.Trim()
        } | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_)
        } | ForEach-Object {
            Split-Path -Leaf $_
        }
    }

    $copyPairs = @(
        @{ Src = (Join-Path $outputDir 'java\entity');  Dst = (Join-Path $repo 'protocol\src\main\java\cn\game\protocol\generated\config');  Excl = @() },
        @{ Src = (Join-Path $outputDir 'java\enum');    Dst = (Join-Path $repo 'protocol\src\main\java\cn\game\protocol\generated\enume');   Excl = $excludeList },
        @{ Src = (Join-Path $outputDir 'java\init');    Dst = (Join-Path $repo 'protocol\src\main\java\cn\game\protocol\generated\helper');  Excl = @() },
        @{ Src = (Join-Path $outputDir 'java\manager'); Dst = (Join-Path $repo 'protocol\src\main\java\cn\game\protocol\generated\manager'); Excl = @() },
        @{ Src = (Join-Path $outputDir 'xml\data');     Dst = (Join-Path $repo 'game\src\main\resources\xml');                                Excl = @() }
    )

    foreach ($p in $copyPairs) {
        if (-not (Test-Path $p.Src)) { continue }
        New-Item -ItemType Directory -Force -Path $p.Dst | Out-Null
        Get-ChildItem -Path $p.Src -File | ForEach-Object {
            if ($p.Excl -contains $_.Name) { return }
            Copy-Item -Path $_.FullName -Destination (Join-Path $p.Dst $_.Name) -Force
        }
    }

    $globalConst = Join-Path $outputDir 'xml\data\GlobalConst.xml'
    if (Test-Path $globalConst) {
        $loginXml = Join-Path $repo 'login\src\main\resources\xml'
        New-Item -ItemType Directory -Force -Path $loginXml | Out-Null
        Copy-Item -Path $globalConst -Destination (Join-Path $loginXml 'GlobalConst.xml') -Force
    }

    if ($CopyToTarget) {
        $gameTargetXml = Join-Path $repo 'game\target\classes\xml'
        if (Test-Path (Join-Path $repo 'game\target\classes')) {
            New-Item -ItemType Directory -Force -Path $gameTargetXml | Out-Null
            Copy-Item -Path (Join-Path $outputDir 'xml\data\*') -Destination $gameTargetXml -Force -ErrorAction SilentlyContinue
        }
        if ((Test-Path $globalConst) -and (Test-Path (Join-Path $repo 'login\target\classes'))) {
            $loginTargetXml = Join-Path $repo 'login\target\classes\xml'
            New-Item -ItemType Directory -Force -Path $loginTargetXml | Out-Null
            Copy-Item -Path $globalConst -Destination (Join-Path $loginTargetXml 'GlobalConst.xml') -Force
        }
    }

    Write-OpsLog -Level 'INFO' -Message "策划数表同步完成"
}

function Resolve-SevenZip {
    param([hashtable]$Profile)
    $candidates = @(
        $Profile.SevenZipBin,
        (Join-Path $Profile.GameRepoPath 'game\tool\7z\7za.exe'),
        'C:\Program Files\7-Zip\7z.exe'
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path $c)) {
            return $c
        }
    }
    return $null
}

function Build-GameArtifacts {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][ValidateSet('full', 'inc', 'fast')][string]$Mode,
        [Parameter(Mandatory)][string[]]$Services,
        [switch]$SyncConfig,
        [switch]$GitPull,
        [switch]$DryRun
    )
    $repo = $Profile.GameRepoPath
    if (-not (Test-Path $repo)) {
        throw "游戏代码仓库不存在: $repo"
    }

    if ($GitPull) {
        Write-OpsLog -Level 'STEP' -Message "拉取游戏仓库最新代码 (git pull): $repo"
        if ($DryRun) {
            Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] git -C '$repo' pull"
        } else {
            & git -C $repo pull
            if ($LASTEXITCODE -ne 0) { throw "git pull 失败 (ExitCode=$LASTEXITCODE)" }
        }
    }

    if ($SyncConfig) {
        Sync-ConfigTables -Profile $Profile -CopyToTarget:($Mode -eq 'fast') -DryRun:$DryRun
    }

    $needGame = ($Services -contains 'gameserver') -or ($Services -contains 'crossserver')
    $needLogin = ($Services -contains 'loginserver')

    if ($Mode -eq 'fast') {
        Write-OpsLog -Level 'STEP' -Message "快速打包模式 (直接压缩 target/classes，不重跑 Maven clean)"
        $sevenZip = Resolve-SevenZip -Profile $Profile

        $targets = @()
        if ($needGame)  { $targets += @{ Module = 'game';  Zip = (Join-Path $repo 'game\target\game.zip');   Classes = (Join-Path $repo 'game\target\classes') } }
        if ($needLogin) { $targets += @{ Module = 'login'; Zip = (Join-Path $repo 'login\target\login.zip'); Classes = (Join-Path $repo 'login\target\classes') } }

        foreach ($t in $targets) {
            if (-not (Test-Path $t.Classes)) {
                throw "未找到编译输出目录: $($t.Classes)（首次构建请先使用 -Mode full）"
            }
            if ($DryRun) {
                Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] 压缩 $($t.Classes)\* -> $($t.Zip)"
                continue
            }
            if (Test-Path $t.Zip) { Remove-Item -Force $t.Zip }
            if ($sevenZip) {
                & $sevenZip a -tzip -mx=1 -x!log4j2.xml $t.Zip "$($t.Classes)\*" | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "7z 压缩失败: $($t.Zip)" }
            } else {
                $items = @(Get-ChildItem -Path $t.Classes -Force | Where-Object { $_.Name -ne 'log4j2.xml' } | Select-Object -ExpandProperty FullName)
                if ($items.Count -eq 0) {
                    Write-OpsLog -Level 'WARN' -Message "目录无可打包内容（排除 log4j2.xml 后为空），跳过: $($t.Classes)"
                    continue
                }
                Compress-Archive -Path $items -DestinationPath $t.Zip -CompressionLevel Fastest -Force
            }
            $sizeMB = [math]::Round((Get-Item $t.Zip).Length / 1MB, 2)
            Write-OpsLog -Level 'INFO' -Message "快速包已生成: $($t.Zip) (${sizeMB} MB)"
        }
        return
    }

    # Maven full / inc 构建
    $mvn = $Profile.MavenBin
    if (-not (Test-Path $mvn)) {
        $cmd = Get-Command mvn -ErrorAction SilentlyContinue
        if ($cmd) { $mvn = $cmd.Source } else { throw "未找到 Maven: $mvn" }
    }

    $descriptor = if ($Mode -eq 'full') { 'package_full.xml' } else { 'package.xml' }
    $mvnArgs = @(
        'clean', 'install',
        '-f', (Join-Path $repo 'pom.xml'),
        '-DskipTests',
        "-Dgame.assembly.descriptor=$descriptor"
    )

    Write-OpsLog -Level 'STEP' -Message "Maven 构建开始 (Mode=$Mode, Descriptor=$descriptor)..."
    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] JAVA_HOME=$($Profile.JavaHome); $mvn $($mvnArgs -join ' ')"
        return
    }

    $oldJavaHome = $env:JAVA_HOME
    $oldPath = $env:PATH
    $oldMavenOpts = $env:MAVEN_OPTS
    try {
        if ($Profile.JavaHome -and (Test-Path $Profile.JavaHome)) {
            $env:JAVA_HOME = $Profile.JavaHome
            $env:PATH = "$($Profile.JavaHome)\bin;$env:PATH"
        }
        $env:MAVEN_OPTS = '-Dfile.encoding=UTF-8 -Duser.timezone=GMT+08'

        Push-Location $repo
        try {
            & $mvn @mvnArgs
            if ($LASTEXITCODE -ne 0) {
                throw "Maven 构建失败 (ExitCode=$LASTEXITCODE)"
            }
        } finally {
            Pop-Location
        }
    } finally {
        $env:JAVA_HOME = $oldJavaHome
        $env:PATH = $oldPath
        $env:MAVEN_OPTS = $oldMavenOpts
    }

    Write-OpsLog -Level 'INFO' -Message "Maven 构建成功！"
}

function Get-LocalArtifactPath {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$Service
    )
    $repo = $Profile.GameRepoPath
    switch ($Service) {
        'gameserver'  { return (Join-Path $repo 'game\target\game.zip') }
        'crossserver' { return (Join-Path $repo 'game\target\game.zip') }
        'loginserver' { return (Join-Path $repo 'login\target\login.zip') }
        default       { throw "未知服务: $Service" }
    }
}

function Test-Log4j2ConfigSync {
    param(
        [Parameter(Mandatory)][string]$OpsRoot,
        [AllowEmptyString()][string]$GameRepoPath,
        [switch]$VerboseMatch
    )
    if ([string]::IsNullOrWhiteSpace($GameRepoPath) -or -not (Test-Path $GameRepoPath)) {
        return $true
    }
    $pairs = @(
        @{
            Name = 'gameserver-log4j2.xml'
            Left = Join-Path $GameRepoPath 'game\src\main\resources\log4j2.xml'
            Right = Join-Path $OpsRoot 'config\servers\gameserver-log4j2.xml'
        },
        @{
            Name = 'loginserver-log4j2.xml'
            Left = Join-Path $GameRepoPath 'login\src\main\resources\log4j2.xml'
            Right = Join-Path $OpsRoot 'config\servers\loginserver-log4j2.xml'
        }
    )
    $allSynced = $true
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($pair in $pairs) {
            if (-not (Test-Path $pair.Left) -or -not (Test-Path $pair.Right)) {
                continue
            }
            $leftNorm = ([System.IO.File]::ReadAllText($pair.Left, [System.Text.Encoding]::UTF8)).Replace("`r`n", "`n").Replace("`r", "`n")
            $rightNorm = ([System.IO.File]::ReadAllText($pair.Right, [System.Text.Encoding]::UTF8)).Replace("`r`n", "`n").Replace("`r", "`n")
            $leftHash = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($leftNorm)))
            $rightHash = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($rightNorm)))
            if ($leftHash -ne $rightHash) {
                $allSynced = $false
                Write-OpsLog -Level 'WARN' -Message "检测到 log4j2 配置漂移 [$($pair.Name)]: $($pair.Left) 与 $($pair.Right) 内容不一致（已忽略换行符差异）"
            } elseif ($VerboseMatch) {
                Write-OpsLog -Level 'INFO' -Message "log4j2 配置一致: $($pair.Name)"
            }
        }

        $loginTpl = Join-Path $OpsRoot 'config\servers\loginserver-log4j2.xml'
        $crossTpl = Join-Path $OpsRoot 'config\servers\crossserver-log4j2.xml'
        if ((Test-Path $loginTpl) -and (Test-Path $crossTpl)) {
            try {
                $loadSecureXml = {
                    param([string]$Path)
                    $xmlSettings = New-Object System.Xml.XmlReaderSettings
                    $xmlSettings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
                    $xmlSettings.XmlResolver = $null
                    $doc = New-Object System.Xml.XmlDocument
                    $doc.XmlResolver = $null
                    $rawText = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
                    $sr = New-Object System.IO.StringReader($rawText)
                    try {
                        $reader = [System.Xml.XmlReader]::Create($sr, $xmlSettings)
                        try {
                            $doc.Load($reader)
                        } finally {
                            $reader.Dispose()
                        }
                    } finally {
                        $sr.Dispose()
                    }
                    return $doc
                }
                $loginXml = & $loadSecureXml $loginTpl
                $crossXml = & $loadSecureXml $crossTpl
                $normXmlNode = {
                    param($node)
                    if ($null -eq $node) { return '' }
                    return (($node.OuterXml -replace '\s+', ' ').Trim())
                }
                $cfgAttrs = @('status', 'shutdownHook', 'monitorInterval')
                $crossDrifts = New-Object System.Collections.Generic.List[string]
                foreach ($attr in $cfgAttrs) {
                    $lv = [string]$loginXml.Configuration.GetAttribute($attr)
                    $cv = [string]$crossXml.Configuration.GetAttribute($attr)
                    if ($lv -ne $cv) { $crossDrifts.Add("Configuration/@$attr ($cv != $lv)") }
                }
                if ((& $normXmlNode $loginXml.Configuration.Properties) -ne (& $normXmlNode $crossXml.Configuration.Properties)) {
                    $crossDrifts.Add('<Properties>')
                }
                if ((& $normXmlNode $loginXml.Configuration.Appenders) -ne (& $normXmlNode $crossXml.Configuration.Appenders)) {
                    $crossDrifts.Add('<Appenders>')
                }
                if ((& $normXmlNode $loginXml.Configuration.Loggers.Root) -ne (& $normXmlNode $crossXml.Configuration.Loggers.Root)) {
                    $crossDrifts.Add('<Loggers>/<Root>')
                }
                $allowedCrossExtraLoggers = @('org.quartz')
                $getLoggerMap = {
                    param($doc)
                    $map = @{}
                    foreach ($child in @($doc.Configuration.Loggers.ChildNodes)) {
                        if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element -and $child.LocalName -ieq 'Logger') {
                            $name = [string]$child.GetAttribute('name')
                            $map[$name] = (& $normXmlNode $child)
                        }
                    }
                    return $map
                }
                $loginLoggers = & $getLoggerMap $loginXml
                $crossLoggers = & $getLoggerMap $crossXml
                foreach ($k in $loginLoggers.Keys) {
                    if (-not $crossLoggers.ContainsKey($k) -or $crossLoggers[$k] -ne $loginLoggers[$k]) {
                        $crossDrifts.Add("<Logger name='$k'>")
                    }
                }
                foreach ($k in $crossLoggers.Keys) {
                    if (-not $loginLoggers.ContainsKey($k) -and ($k -notin $allowedCrossExtraLoggers)) {
                        $crossDrifts.Add("unexpected <Logger name='$k'>")
                    }
                }
                if ($crossDrifts.Count -gt 0) {
                    $allSynced = $false
                    Write-OpsLog -Level 'WARN' -Message "检测到 log4j2 配置漂移 [crossserver-log4j2.xml]: 差异项 $($crossDrifts -join ', ') ($crossTpl vs $loginTpl)"
                } elseif ($VerboseMatch) {
                    Write-OpsLog -Level 'INFO' -Message "log4j2 配置一致 (XML DOM): crossserver-log4j2.xml vs loginserver-log4j2.xml"
                }
            } catch {
                $allSynced = $false
                Write-OpsLog -Level 'WARN' -Message "检测到 log4j2 XML 解析失败 [crossserver-log4j2.xml]: $($_.Exception.Message)"
            }
        }
    } finally {
        $sha.Dispose()
    }
    return $allSynced
}

Export-ModuleMember -Function @(
    'Write-OpsLog',
    'ConvertTo-BashSingleQuoted',
    'Resolve-NormalizedService',
    'Get-DeployProfile',
    'Get-DeployEnvList',
    'Get-RawNodeList',
    'Resolve-NodeProfiles',
    'Get-UniqueNodeProfiles',
    'Get-SshTarget',
    'Build-SshTransportArgs',
    'Invoke-RemoteSsh',
    'Invoke-RemoteSshCapture',
    'Invoke-RemoteScp',
    'Invoke-RemoteScpDownload',
    'Sync-OpsToRemote',
    'Sync-ConfigTables',
    'Build-GameArtifacts',
    'Get-LocalArtifactPath',
    'Test-Log4j2ConfigSync'
)
