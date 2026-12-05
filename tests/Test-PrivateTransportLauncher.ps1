$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repoRoot 'ConnectionManager.psm1') -Force

$script:passed = 0
function Assert-LauncherTest([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:passed++
    Write-Output "PASS: $Message"
}

function Assert-LauncherThrows([scriptblock]$Action, [string]$Message) {
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert-LauncherTest $threw $Message
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-pt-launcher-' + [Guid]::NewGuid().ToString('N'))
$liveCtx = $null
$listener = $null
try {
    [IO.Directory]::CreateDirectory($tempRoot) | Out-Null

    # 1. Private transport token generation & in-memory protection round-trip
    $tok1 = New-PrivateTransportToken
    $tok2 = New-PrivateTransportToken
    Assert-LauncherTest ($tok1 -match '^rs_pt1_[A-Za-z0-9_-]{43}$') "New-PrivateTransportToken matches expected rs_pt1 format"
    Assert-LauncherTest ($tok1 -ne $tok2) "New-PrivateTransportToken generates unique tokens"

    $prot = Protect-PrivateTransportInMemory -Token $tok1
    Assert-LauncherTest ($prot -and $prot -ne $tok1) "Protect-PrivateTransportInMemory obfuscates token"
    $unprot = Unprotect-PrivateTransportInMemory -ProtectedToken $prot
    Assert-LauncherTest ($unprot -eq $tok1) "Unprotect-PrivateTransportInMemory recovers exact token"

    # 2. Effective tunnel endpoint selection with and without PrivateShieldPort
    $isoCtx = New-ConnectionContext -DataRoot (Join-Path $tempRoot 'iso-data') -ReleaseRoot $repoRoot -Isolated
    $settings = Get-DefaultConnectionSettings -Context $isoCtx
    $settings.readonly_shield = $true
    $settings.shield_port = 8766
    Assert-LauncherTest ((Get-EffectiveTunnelEndpoint -Settings $settings -CoreEndpoint 'http://127.0.0.1:9123/mcp') -eq 'http://127.0.0.1:8766/mcp') 'Get-EffectiveTunnelEndpoint defaults to public shield port without PrivateShieldPort'
    Assert-LauncherTest ((Get-EffectiveTunnelEndpoint -Settings $settings -CoreEndpoint 'http://127.0.0.1:9123/mcp' -PrivateShieldPort 19111) -eq 'http://127.0.0.1:19111/mcp') 'Get-EffectiveTunnelEndpoint routes to PrivateShieldPort when provided'
    $settings.readonly_shield = $false
    Assert-LauncherTest ((Get-EffectiveTunnelEndpoint -Settings $settings -CoreEndpoint 'http://127.0.0.1:9123/mcp' -PrivateShieldPort 19111) -eq 'http://127.0.0.1:9123/mcp') 'Get-EffectiveTunnelEndpoint routes direct to CoreEndpoint when readonly_shield disabled'

    # 3. Pre-stop / pre-start readiness assertions (isolated guard + non-isolated temp-root binary/port checks)
    $isoErr = ''
    try {
        $null = Assert-ConnectionTunnelReadyToStart -Context $isoCtx -Settings $settings -SkipCoreProbe
    } catch { $isoErr = $_.Exception.Message }
    Assert-LauncherTest ($isoErr -match '隔离') "Assert-ConnectionTunnelReadyToStart rejects Isolated context ($isoErr)"

    $preflightData = Join-Path $tempRoot 'preflight-data'
    $preflightCtx = New-ConnectionContext -DataRoot $preflightData -ReleaseRoot $repoRoot
    $preflightCtx.Isolated = $false

    $missingBinSettings = Get-DefaultConnectionSettings -Context $preflightCtx
    $missingBinSettings.readonly_shield = $true
    $missingBinSettings.tunnel_id = 'tunnel_0123456789abcdef0123456789abcdef'
    $missingBinSettings.tunnel_client = Join-Path $tempRoot 'nonexistent-tunnel-bin.exe'
    $missingBinSettings.health_port = Select-FreeLoopbackPort -ExcludePorts @()
    $missingBinSettings.shield_port = Select-FreeLoopbackPort -ExcludePorts @($missingBinSettings.health_port)
    Save-ConnectionSettings -Context $preflightCtx -Settings $missingBinSettings -ApiKey 'sk-offline-test-key' -RelayToken 'offline-test-token'
    $missingErr = ''
    try {
        $null = Assert-ConnectionTunnelReadyToStart -Context $preflightCtx -Settings $missingBinSettings -SkipCoreProbe
    } catch { $missingErr = $_.Exception.Message }
    Assert-LauncherTest (-not [string]::IsNullOrWhiteSpace($missingErr) -and ($missingErr -notmatch '隔离')) "Assert-ConnectionTunnelReadyToStart rejects missing tunnel_client ($missingErr)"

    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $occupiedPort = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
    $fakeBin = Join-Path $tempRoot 'fake-tunnel.cmd'
    [IO.File]::WriteAllText($fakeBin, "@echo off`r`nexit /b 0`r`n")
    $occupiedSettings = Get-DefaultConnectionSettings -Context $preflightCtx
    $occupiedSettings.readonly_shield = $true
    $occupiedSettings.tunnel_id = 'tunnel_0123456789abcdef0123456789abcdef'
    $occupiedSettings.tunnel_client = $fakeBin
    $occupiedSettings.health_port = $occupiedPort
    $occupiedSettings.shield_port = Select-FreeLoopbackPort -ExcludePorts @($occupiedPort)
    $occErr = ''
    try {
        $null = Assert-ConnectionTunnelReadyToStart -Context $preflightCtx -Settings $occupiedSettings -SkipCoreProbe
    } catch { $occErr = $_.Exception.Message }
    Assert-LauncherTest ($occErr -match [regex]::Escape([string]$occupiedPort)) "Assert-ConnectionTunnelReadyToStart rejects occupied health_port=$occupiedPort ($occErr)"
    $listener.Stop()
    $listener = $null

    # 4. Live loopback Start-ReadOnlyShield -RequirePrivateTransport (isolated via temp DataRoot, non-isolated flag for local process spawn)
    $liveData = Join-Path $tempRoot 'live-data'
    $liveTasks = Join-Path $tempRoot 'live-tasks'
    [IO.Directory]::CreateDirectory($liveData) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $liveData 'logs')) | Out-Null
    [IO.Directory]::CreateDirectory($liveTasks) | Out-Null

    $liveCtx = New-ConnectionContext -DataRoot $liveData -ReleaseRoot $repoRoot
    $liveCtx.Isolated = $false
    $liveCtx | Add-Member -NotePropertyName 'TasksRoot' -NotePropertyValue $liveTasks -Force

    $freeShieldPort = Select-FreeLoopbackPort -ExcludePorts @()
    $freeCorePort = Select-FreeLoopbackPort -ExcludePorts @($freeShieldPort)
    $liveSettings = Get-DefaultConnectionSettings -Context $liveCtx
    $liveSettings.readonly_shield = $true
    $liveSettings.shield_port = $freeShieldPort

    $endpointRes = Start-ReadOnlyShield -Context $liveCtx -Settings $liveSettings -CoreEndpoint ("http://127.0.0.1:$freeCorePort/mcp") -ForceRestart -RequirePrivateTransport
    $endpointUrl = [string](@($endpointRes)[-1])
    $privMeta = & (Get-Module ConnectionManager) {
        param($Ctx)
        $k = Get-PrivateShieldRegistryKey $Ctx
        if ($script:ActivePrivateShieldMap.ContainsKey($k)) { $script:ActivePrivateShieldMap[$k] } else { $null }
    } $liveCtx
    Assert-LauncherTest ($null -ne $privMeta -and [int]$privMeta.PrivatePort -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$privMeta.ProtectedToken)) 'Start-ReadOnlyShield -RequirePrivateTransport registers PrivatePort and ProtectedToken'
    Assert-LauncherTest ($endpointUrl -eq ("http://127.0.0.1:" + [int]$privMeta.PrivatePort + "/mcp")) "Start-ReadOnlyShield returns private endpoint URL ($endpointUrl)"

    $plainToken = Unprotect-PrivateTransportInMemory -ProtectedToken $privMeta.ProtectedToken
    Assert-LauncherTest ($plainToken -match '^rs_pt1_') 'Unprotected runtime private token matches expected prefix'

    # Public /shieldz must succeed and report private_transport=true
    $shieldzResp = Invoke-RestMethod -Uri ("http://127.0.0.1:$freeShieldPort/shieldz") -TimeoutSec 3
    Assert-LauncherTest ([bool]$shieldzResp.ok -and [bool]$shieldzResp.private_transport) 'Public /shieldz reports ok=true and private_transport=true'

    # Private /mcp rejects unauthenticated OPTIONS and accepts valid X-Relay-Private-Transport header
    $ready = Test-PrivateShieldEndpointReady -PrivatePort ([int]$privMeta.PrivatePort) -Token $plainToken
    Assert-LauncherTest $ready 'Test-PrivateShieldEndpointReady verifies 200/204 with token and 401 without token'

    # Ensure plaintext token never appears on Shield command line or Shield log files
    $listenPid = @(Get-NetTCPConnection -State Listen -LocalPort ([int]$privMeta.PrivatePort) -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)
    Assert-LauncherTest ($listenPid.Count -ge 1) ("Found listening process on private port " + [int]$privMeta.PrivatePort)
    $stoppedPid = [int]$listenPid[0]
    $procInfo = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $stoppedPid) -ErrorAction SilentlyContinue
    Assert-LauncherTest ($null -ne $procInfo -and -not ([string]$procInfo.CommandLine).Contains($plainToken)) 'Shield process command line does not leak plaintext private token'

    [void](Stop-ReadOnlyShield -Context $liveCtx -Settings $liveSettings)
    $stillRunning = $null
    for ($i = 0; $i -lt 20; $i++) {
        $stillRunning = Get-Process -Id $stoppedPid -ErrorAction SilentlyContinue
        if (-not $stillRunning) { break }
        Start-Sleep -Milliseconds 100
    }
    Assert-LauncherTest ($null -eq $stillRunning) 'Stop-ReadOnlyShield terminates spawned private shield process'

    foreach ($logName in @('shield.out.log', 'shield.err.log')) {
        $logPath = Join-Path (Join-Path $liveData 'logs') $logName
        if (Test-Path -LiteralPath $logPath) {
            $fs = [IO.File]::Open($logPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                $sr = [IO.StreamReader]::new($fs, [Text.Encoding]::UTF8)
                try { $logText = $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $fs.Dispose() }
            Assert-LauncherTest (-not $logText.Contains($plainToken)) "$logName does not contain plaintext private token"
        }
    }
    $liveCtx = $null

    # 5. External ingress receipt promotes open tunnel from unreachable to verified without falsifying closed tunnels
    $ingressData = Join-Path $tempRoot 'ingress-promo-data'
    [IO.Directory]::CreateDirectory($ingressData) | Out-Null
    $ingressCtx = New-ConnectionContext -DataRoot $ingressData -ReleaseRoot $repoRoot -Isolated
    $null = Save-PublicTunnelItem -Context $ingressCtx -Name 'gemini-live' -Mode 'tailscale' -BaseUrl 'https://thinkbook16pl.tail29988f.ts.net'
    $tunItem = @((Get-PublicTunnelsPool -Context $ingressCtx).Items) | Where-Object { $_.Name -eq 'gemini-live' } | Select-Object -First 1
    $tid = [string]$tunItem.Id
    $rtData = [ordered]@{
        TunnelId = $tid; Mode = 'tailscale'; ModeLabel = 'Tailscale Funnel';
        EffectiveUrl = 'https://thinkbook16pl.tail29988f.ts.net'; Running = $true;
        MappingState = 'open'; AccessState = 'unreachable'; HealthPhase = 'Fault';
        FailureStage = 'tls'; ErrorReason = '公网入口暂无法从本机检查路径访问';
        LifecycleUpdatedUtc = [DateTime]::UtcNow.AddHours(-3).ToString('o');
        LastCheckedUtc = [DateTime]::UtcNow.ToString('o'); CheckSource = 'local-public-path';
        Simulated = $false
    }
    Write-PublicTunnelItemRuntimeFile -Context $ingressCtx -TunnelId $tid -StateData $rtData
    $beforeExt = Get-PublicTunnelItemRuntimeState -Context $ingressCtx -Item $tunItem
    Assert-LauncherTest ($beforeExt.AccessState -eq 'unreachable' -and $beforeExt.Status -eq '已开启 · 待外部访问验证' -and $beforeExt.LocalProbeBlocked -and [string]::IsNullOrWhiteSpace($beforeExt.ErrorReason)) 'Open managed tunnel with failed local TLS probe starts in calm wait state without error alarm'

    $receiptPath = Join-Path $ingressData 'public-ingress-receipts.json'
    $twoHoursAgoUtc = [DateTime]::UtcNow.AddHours(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $freshJson = (@{ version = 1; receipts = @{ 'https://thinkbook16pl.tail29988f.ts.net' = @{ public_url = 'https://thinkbook16pl.tail29988f.ts.net'; host = 'thinkbook16pl.tail29988f.ts.net'; last_seen_utc = $twoHoursAgoUtc; last_seen_unix = 1794656177; last_endpoint = '/mcp'; seen_count = 1 } } } | ConvertTo-Json -Depth 5)
    [IO.File]::WriteAllText($receiptPath, $freshJson, (New-Object System.Text.UTF8Encoding($false)))
    $afterExt = Get-PublicTunnelItemRuntimeState -Context $ingressCtx -Item $tunItem
    Assert-LauncherTest ($afterExt.Running -and $afterExt.AccessState -eq 'verified' -and $afterExt.CheckSource -eq 'external_client' -and $afterExt.Status -eq '已开启 · 外部已验证' -and [string]::IsNullOrWhiteSpace($afterExt.ErrorReason)) 'Session-persistent external ingress receipt (2h old, >= LifecycleUpdatedUtc) promotes open tunnel to verified external_client'

    $rtData.LifecycleUpdatedUtc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-PublicTunnelItemRuntimeFile -Context $ingressCtx -TunnelId $tid -StateData $rtData
    $staleExt = Get-PublicTunnelItemRuntimeState -Context $ingressCtx -Item $tunItem
    Assert-LauncherTest ($staleExt.AccessState -eq 'unreachable' -and $staleExt.Status -eq '已开启 · 待外部访问验证') 'Pre-open external ingress receipt (< LifecycleUpdatedUtc) does not promote newly reopened tunnel'

    [IO.File]::WriteAllText($receiptPath, $freshJson, (New-Object System.Text.UTF8Encoding($false)))
    $rtData.MappingState = 'closed'; $rtData.Running = $false; $rtData.HealthPhase = 'Offline'; $rtData.ErrorReason = ''
    Write-PublicTunnelItemRuntimeFile -Context $ingressCtx -TunnelId $tid -StateData $rtData
    $closedExt = Get-PublicTunnelItemRuntimeState -Context $ingressCtx -Item $tunItem
    Assert-LauncherTest (-not $closedExt.Running -and $closedExt.Status -eq '未开启') 'Closed tunnel never shows external verified status even with fresh receipt'

    Write-Output ([pscustomobject]@{ suite = 'private-transport-launcher'; engine = $PSVersionTable.PSVersion.ToString(); passed = $script:passed; failed = 0 } | ConvertTo-Json -Compress)
} finally {
    if ($listener) { try { $listener.Stop() } catch {} }
    if ($liveCtx -and $liveSettings) {
        try { [void](Stop-ReadOnlyShield -Context $liveCtx -Settings $liveSettings) } catch {}
    }
    try { if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force } } catch {}
}
