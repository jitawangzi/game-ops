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

function Get-DeployProfile {
    param(
        [Parameter(Mandatory)][string]$OpsRoot,
        [Parameter(Mandatory)][string]$EnvName
    )
    $envFile = Join-Path $OpsRoot "deploy\envs\$EnvName.psd1"
    if (-not (Test-Path $envFile)) {
        throw "未找到环境部署配置文件: $envFile"
    }

    $cfg = Import-PowerShellDataFile -Path $envFile

    # 合并本机覆盖配置（*.local.psd1，已加入 .gitignore）
    $localFile = Join-Path $OpsRoot "deploy\envs\$EnvName.local.psd1"
    if (Test-Path $localFile) {
        $localCfg = Import-PowerShellDataFile -Path $localFile
        foreach ($k in $localCfg.Keys) {
            $cfg[$k] = $localCfg[$k]
        }
    }

    # 自动推导游戏源码仓库路径（优先配置 -> 上级目录 pom.xml（嵌套在 server/ops 时）-> 环境变量 workspace）
    if ([string]::IsNullOrWhiteSpace($cfg.GameRepoPath)) {
        $parentDir = Split-Path -Parent $OpsRoot
        if ($parentDir -and (Test-Path (Join-Path $parentDir 'pom.xml'))) {
            $cfg.GameRepoPath = $parentDir
        } elseif ($env:workspace) {
            $cfg.GameRepoPath = $env:workspace
        }
    }
    if ([string]::IsNullOrWhiteSpace($cfg.MetaFolderPath) -and $env:metafolder) {
        $cfg.MetaFolderPath = $env:metafolder
    }
    if ([string]::IsNullOrWhiteSpace($cfg.JavaHome) -and $env:JAVA_HOME) {
        $cfg.JavaHome = $env:JAVA_HOME
    }

    return $cfg
}

function Get-SshTarget {
    param([hashtable]$Profile)
    return "$($Profile.SshUser)@$($Profile.SshHost)"
}

function Invoke-RemoteSsh {
    param(
        [Parameter(Mandatory)][hashtable]$Profile,
        [Parameter(Mandatory)][string]$Command,
        [switch]$DryRun,
        [switch]$AllowFailure
    )
    $target = Get-SshTarget -Profile $Profile
    $port = if ($Profile.SshPort) { [string]$Profile.SshPort } else { '22' }
    $sshArgs = @(
        '-n',
        '-o', 'BatchMode=yes',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=10',
        '-o', 'ServerAliveInterval=10',
        '-o', 'ServerAliveCountMax=3',
        '-p', $port,
        $target,
        $Command
    )

    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] ssh $($sshArgs -join ' ')"
        return
    }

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
        [switch]$DryRun
    )
    if (-not (Test-Path $LocalPath)) {
        throw "本地文件不存在，无法上传: $LocalPath"
    }

    $target = Get-SshTarget -Profile $Profile
    $port = if ($Profile.SshPort) { [string]$Profile.SshPort } else { '22' }
    $scpArgs = @(
        '-o', 'BatchMode=yes',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=10',
        '-P', $port,
        $LocalPath,
        "${target}:${RemotePath}"
    )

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
        [switch]$DryRun,
        [switch]$AllowFailure
    )
    $target = Get-SshTarget -Profile $Profile
    $port = if ($Profile.SshPort) { [string]$Profile.SshPort } else { '22' }
    $scpArgs = @(
        '-o', 'BatchMode=yes',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=10',
        '-P', $port
    )
    if ($Recursive) { $scpArgs += '-r' }
    $scpArgs += @("${target}:${RemotePath}", $LocalPath)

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
        [switch]$AllowFailure
    )
    $target = Get-SshTarget -Profile $Profile
    $port = if ($Profile.SshPort) { [string]$Profile.SshPort } else { '22' }
    $sshArgs = @(
        '-n',
        '-o', 'BatchMode=yes',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=10',
        '-o', 'ServerAliveInterval=10',
        '-o', 'ServerAliveCountMax=3',
        '-p', $port,
        $target,
        $Command
    )
    $output = & ssh @sshArgs 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "远程 SSH 命令执行失败 (ExitCode=$code): $Command`n$($output -join "`n")"
    }
    return @($output | ForEach-Object { [string]$_ })
}

function Sync-OpsToRemote {
    param(
        [Parameter(Mandatory)][string]$OpsRoot,
        [Parameter(Mandatory)][hashtable]$Profile,
        [switch]$DryRun
    )
    $remoteOps = $Profile.RemoteOpsRoot
    $envName = $Profile.EnvName

    Write-OpsLog -Level 'STEP' -Message "同步 game-ops 脚本与配置 -> $(Get-SshTarget -Profile $Profile):$remoteOps (自动转 LF + chmod +x)"

    if ($DryRun) {
        Write-OpsLog -Level 'INFO' -Message "[DRY-RUN] 打包 bin/ lib/ config/ (LF 归一化，排除 secrets.conf) 并同步至 $remoteOps"
        Invoke-RemoteSsh -Profile $Profile -Command "bash '$remoteOps/bin/init-host.sh' --env '$envName'" -DryRun
        return
    }

    $staging = Join-Path ([System.IO.Path]::GetTempPath()) ("game_ops_sync_" + [Guid]::NewGuid().ToString('N'))
    $tarPath = "$staging.tar.gz"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $lfExts = @('.sh', '.conf', '.cfg', '.properties', '.sql', '.example', '.yml', '.yaml', '.json', '.xml', '.md')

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

        $remoteTmp = "/tmp/game_ops_sync_$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).tar.gz"
        Invoke-RemoteScp -Profile $Profile -LocalPath $tarPath -RemotePath $remoteTmp

        $remoteCmd = @(
            "set -euo pipefail",
            "mkdir -p '$remoteOps'",
            "tar -xzf '$remoteTmp' -C '$remoteOps'",
            "rm -f '$remoteTmp'",
            "find '$remoteOps/bin' '$remoteOps/lib' -type f -name '*.sh' -exec chmod +x {} +",
            "bash '$remoteOps/bin/init-host.sh' --env '$envName'"
        ) -join '; '

        Invoke-RemoteSsh -Profile $Profile -Command $remoteCmd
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
            Split-Path -Leaf $_.Trim()
        } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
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
        if (Test-Path $globalConst -and (Test-Path (Join-Path $repo 'login\target\classes'))) {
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
                Compress-Archive -Path "$($t.Classes)\*" -DestinationPath $t.Zip -CompressionLevel Fastest -Force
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

Export-ModuleMember -Function @(
    'Write-OpsLog',
    'Resolve-NormalizedService',
    'Get-DeployProfile',
    'Get-SshTarget',
    'Invoke-RemoteSsh',
    'Invoke-RemoteSshCapture',
    'Invoke-RemoteScp',
    'Invoke-RemoteScpDownload',
    'Sync-OpsToRemote',
    'Sync-ConfigTables',
    'Build-GameArtifacts',
    'Get-LocalArtifactPath'
)
