param([string]$EvidenceRoot = (Join-Path $PSScriptRoot '..\.scratch\public-mcp-tunnel-auth-unattended\evidence'), [int]$Stage = 1)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\ConnectionManager.psm1') -Force
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-public-reliability-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($testRoot) | Out-Null
[IO.Directory]::CreateDirectory($EvidenceRoot) | Out-Null
$script:Passed = 0
$script:Checks = New-Object 'System.Collections.Generic.List[string]'
function Assert([bool]$Condition,[string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:Passed++; [void]$script:Checks.Add($Message)
}
$ctx = New-ConnectionContext -DataRoot (Join-Path $testRoot 'data') -Isolated
$global:RelayReliabilityProbeCount = 0
$global:RelayReliabilityProbeReachable = $false
$fakeExe = Join-Path $testRoot 'fake-tailscale.cmd'
$fakeCfg = Join-Path $testRoot 'mapping.json'
$fakeLog = Join-Path $testRoot 'calls.log'
$fakeTemplate = Join-Path $testRoot 'mapping-template.json'
$fakeFailStop = Join-Path $testRoot 'stop-fails.flag'
$mapping = '{"TCP":{"443":{"HTTPS":true}},"Web":{"fixture.tail123.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8766"}}}},"AllowFunnel":{"fixture.tail123.ts.net:443":true}}'
[IO.File]::WriteAllText($fakeCfg,$mapping,[Text.Encoding]::ASCII)
[IO.File]::WriteAllText($fakeTemplate,$mapping,[Text.Encoding]::ASCII)
$cmd = "@echo off" + [Environment]::NewLine +
    'echo %*>>"' + $fakeLog + '"' + [Environment]::NewLine +
    'if "%~1"=="status" (echo {"BackendState":"Running","Self":{"DNSName":"fixture.tail123.ts.net."}} & exit /b 0)' + [Environment]::NewLine +
    'if "%~2"=="status" (type "' + $fakeCfg + '" & exit /b 0)' + [Environment]::NewLine +
    'if "%~2"=="--bg" (copy /y "' + $fakeTemplate + '" "' + $fakeCfg + '" >nul & exit /b 0)' + [Environment]::NewLine +
    'echo %* | findstr /c:" off" >nul' + [Environment]::NewLine +
    'if not errorlevel 1 (if exist "' + $fakeFailStop + '" (exit /b 7) else (echo {}>"' + $fakeCfg + '" & exit /b 0))' + [Environment]::NewLine +
    'exit /b 0' + [Environment]::NewLine
[IO.File]::WriteAllText($fakeExe,$cmd,[Text.Encoding]::ASCII)
try {
    Set-TailscaleTestOverrides -ClientPathOverride $fakeExe
    Set-PublicMcpEdgeProbeOverride {
        param($Url,$Context,$TimeoutMs,$SlowThresholdMs)
        $global:RelayReliabilityProbeCount++
        [pscustomobject]@{ Reachable=$global:RelayReliabilityProbeReachable; Phase=$(if($global:RelayReliabilityProbeReachable){'Online'}else{'Offline'}); PublicRttMs=17; IngressIp='203.0.113.1' }
    }
    $saved = Save-PublicTunnelItem -Context $ctx -Name 'fixture' -BaseUrl 'https://fixture.tail123.ts.net'
    $id = [string]$saved.SavedId
    if (-not $id) { $id = [string](($saved.Items | Where-Object Name -eq 'fixture' | Select-Object -First 1).Id) }
    if (-not $id) { $id = [string]((Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Name -eq 'fixture').Id }
    $rt = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
    Assert ($rt.Running -and $rt.MappingState -eq 'open' -and $rt.AccessState -eq 'unreachable' -and $rt.Status -eq '已开启 · 待外部访问验证' -and $rt.LocalProbeBlocked -and (-not $rt.ErrorReason) -and $rt.CanStop) '01: open mapping survives failed access check with calm label and remains stoppable'
    Assert (-not ([IO.File]::ReadAllText($fakeLog).Contains('--bg'))) '01: existing correct Tailscale mapping is not recreated'
    $before = $global:RelayReliabilityProbeCount
    for ($i=0;$i -lt 100;$i++) { $null=Get-PublicTunnelItemsWithRuntime -Context $ctx -EnabledPlatforms @('gemini','claude') }
    Assert ($global:RelayReliabilityProbeCount -eq $before) '01: 100 state reads cause no external probes'
    $legacy=@{ TunnelId=$id; Mode='tailscale'; ModeLabel='Tailscale'; Running=$false; Status='连接失败'; HealthPhase='Fault'; EffectiveUrl='https://fixture.tail123.ts.net/mcp'; ErrorReason='old failure'; TailscalePath=$fakeExe; Port=8766 }
    Write-Utf8File -Path (Join-Path $ctx.DataRoot "public-tunnel-rt-$id.json") -Text ($legacy | ConvertTo-Json)
    Clear-PublicMcpTunnelLogCache
    $item = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
    $global:RelayReliabilityProbeReachable = $true
    $rt = Update-PublicTunnelObservation -Context $ctx -Item $item -TailscalePath $fakeExe -Probe
    Assert ($rt.Running -and $rt.AccessState -eq 'verified' -and $rt.LastSuccessUtc -and $rt.LastCheckedUtc -and $rt.CheckSource -eq 'simulation') '01: legacy false Running is rebuilt from verified mapping and recovery preserves desired intent'
    Assert ($item.DesiredRunning -and (-not ([IO.File]::ReadAllText($fakeLog).Contains('--bg')))) '01: normalization preserves intent and never launches an existing mapping'
    $row = (Get-PublicTunnelItemsWithRuntime -Context $ctx -EnabledPlatforms @('gemini','claude')).PublicTunnels | Where-Object Id -eq $id
    Assert ($row.Status -eq '已开启 · 正常' -and $row.LastSuccessUtc -and $row.MappingCheckedUtc -and $row.CanStop) '01: public UI bundle carries separate mapping/access facts and evidence'
    if ($Stage -ge 2) {
        $null = Set-PublicTunnelItemAutoRecover -Context $ctx -TunnelId $id -AutoRecover $false
        [IO.File]::WriteAllText($fakeCfg,'{}',[Text.Encoding]::ASCII)
        $item = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $record = Read-PublicTunnelRuntimeRecord -Context $ctx -TunnelId $id
        $data = Copy-PublicTunnelRuntimeData $record
        $data.NextCheckUtc = ''; $data.OperationVersion = [long]$item.OperationVersion
        Write-PublicTunnelItemRuntimeFile -Context $ctx -TunnelId $id -StateData $data
        $beforeLog = [IO.File]::ReadAllText($fakeLog)
        $maintenance = Invoke-PublicTunnelMaintenance -Context $ctx
        $rt = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $item
        Assert ($maintenance.CheckedCount -eq 1 -and $maintenance.RecoveredCount -eq 0 -and $rt.MappingState -eq 'closed' -and $item.DesiredRunning) '02: disabling recovery keeps low-frequency observation and never recreates a missing mapping'
        Assert (-not ([IO.File]::ReadAllText($fakeLog).Substring($beforeLog.Length).Contains('--bg'))) '02: observed loss with recovery disabled issues no start command'
        $null = Set-PublicTunnelItemAutoRecover -Context $ctx -TunnelId $id -AutoRecover $true
        $item = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $data = Copy-PublicTunnelRuntimeData (Read-PublicTunnelRuntimeRecord -Context $ctx -TunnelId $id)
        $data.NextCheckUtc = ''; $data.OperationVersion = [long]$item.OperationVersion
        Write-PublicTunnelItemRuntimeFile -Context $ctx -TunnelId $id -StateData $data
        $maintenance = Invoke-PublicTunnelMaintenance -Context $ctx
        Assert ($maintenance.RecoveredCount -eq 1 -and $maintenance.Errors.Count -eq 0) '02: recovery enabled recreates a genuinely missing mapping'
        $oldVersion = [long]$item.OperationVersion
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $closed = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $stale = @{ OperationVersion=$oldVersion; Mode='tailscale'; ModeLabel='Tailscale'; Running=$true; MappingState='open'; AccessState='verified'; HealthPhase='Online'; EffectiveUrl=$item.BaseUrl; ErrorReason=''; LastCheckedUtc=[DateTime]::UtcNow.ToString('o') }
        Write-PublicTunnelItemRuntimeFile -Context $ctx -TunnelId $id -StateData $stale
        $rt = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $closed
        Assert ((-not $rt.Running) -and (-not $closed.DesiredRunning) -and $rt.MappingState -eq 'closed') '02: delayed old successful checks cannot overwrite explicit close'
        $before = $global:RelayReliabilityProbeCount
        $beforeLog = [IO.File]::ReadAllText($fakeLog)
        $null = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe -SkipDesiredStateUpdate
        $null = Invoke-PublicTunnelMaintenance -Context $ctx
        Assert ($global:RelayReliabilityProbeCount -eq $before -and [IO.File]::ReadAllText($fakeLog) -eq $beforeLog) '02: queued recovery and periodic checks respect explicit close'
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $null = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        [IO.File]::WriteAllText($fakeFailStop,'fail')
        $failed = $false
        try { $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe } catch { $failed = $true }
        $afterFailure = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $rt = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $afterFailure
        Assert ($failed -and $rt.Running -and (-not $afterFailure.DesiredRunning) -and $rt.ErrorReason -match '可能仍然开放') '02: failed close retains actual open state and records closed intent'
        Remove-Item -LiteralPath $fakeFailStop
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        # Zero-waste background patrol on managed tunnels + session-persistent verification + lifecycle reset
        [IO.File]::WriteAllText($fakeCfg,$mapping,[Text.Encoding]::ASCII)
        $global:RelayReliabilityProbeReachable = $false
        $null = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $item = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $savedRec = Read-PublicTunnelRuntimeRecord -Context $ctx -TunnelId $id
        $mData = Copy-PublicTunnelRuntimeData $savedRec
        $mData.NextCheckUtc = ''; $mData.OperationVersion = [long]$item.OperationVersion
        Write-PublicTunnelItemRuntimeFile -Context $ctx -TunnelId $id -StateData $mData
        $beforeMaintProbe = $global:RelayReliabilityProbeCount
        $mManaged = Invoke-PublicTunnelMaintenance -Context $ctx
        $afterManagedRec = Read-PublicTunnelRuntimeRecord -Context $ctx -TunnelId $id
        $managedNextDelta = ([DateTimeOffset]::Parse($afterManagedRec.NextCheckUtc) - [DateTimeOffset]::UtcNow).TotalSeconds
        Assert ($mManaged.CheckedCount -eq 1 -and $global:RelayReliabilityProbeCount -eq $beforeMaintProbe -and $managedNextDelta -ge 45 -and $managedNextDelta -le 75) '02: open managed tunnel background patrol runs zero public probes and schedules ~60s local check'
        $global:RelayReliabilityNow = [DateTime]::UtcNow
        Set-PublicTunnelProbeTestOverrides -Clock { $global:RelayReliabilityNow }
        $global:RelayReliabilityProbeReachable = $true
        $rtLocal = Update-PublicTunnelObservation -Context $ctx -Item $item -TailscalePath $fakeExe -Probe -ForceProbe:$true
        $global:RelayReliabilityNow = $global:RelayReliabilityNow.AddHours(2)
        $rtAfter2h = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $item
        Assert ($rtLocal.AccessState -eq 'verified' -and $rtAfter2h.AccessState -eq 'verified' -and (-not $rtAfter2h.IsStale) -and $rtAfter2h.Status -eq '已开启 · 正常') '02: managed tunnel verification never auto-expires after 360s/1800s while open'
        $global:RelayReliabilityProbeReachable = $false
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        [IO.File]::WriteAllText($fakeCfg,$mapping,[Text.Encoding]::ASCII)
        $null = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $ek = Get-PublicTunnelEndpointKey $item.BaseUrl
        $passiveFile = Join-Path $ctx.DataRoot "public-tunnel-passive-$ek.json"
        $passiveSeen = $global:RelayReliabilityNow.AddSeconds(5).ToString('o')
        Write-Utf8File -Path $passiveFile -Text (@{ schema_version=1; endpoint_key=$ek; public_origin=$item.BaseUrl; normalized_mcp_url="$($item.BaseUrl)/mcp"; last_seen_utc=$passiveSeen; last_endpoint='/mcp'; last_method='POST'; seen_count=1 } | ConvertTo-Json)
        $global:RelayReliabilityNow = $global:RelayReliabilityNow.AddHours(2)
        $item = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $rtPassive2h = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $item
        Assert ($rtPassive2h.Status -eq '已开启 · 外部已验证' -and $rtPassive2h.CheckSource -eq 'external_client' -and (-not $rtPassive2h.IsStale)) '02: per-endpoint passive receipt stays valid across 2h open session'
        $rtManualFail = Update-PublicTunnelObservation -Context $ctx -Item $item -TailscalePath $fakeExe -Probe -ForceProbe:$true
        Assert ($rtManualFail.Status -eq '已开启 · 外部已验证' -and $rtManualFail.AccessState -eq 'verified' -and $rtManualFail.LocalProbeBlocked -and [string]::IsNullOrEmpty($rtManualFail.ErrorReason)) '02: passive external verification wins over failed manual local check without error alarm'
        $global:RelayReliabilityNow = $global:RelayReliabilityNow.AddSeconds(10)
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        [IO.File]::WriteAllText($fakeCfg,$mapping,[Text.Encoding]::ASCII)
        $rtReopened = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        Assert ($rtReopened.Status -eq '已开启 · 待外部访问验证' -and $rtReopened.LocalProbeBlocked) '02: reopening bumps LifecycleUpdatedUtc and ignores pre-close passive receipt'
        Remove-Item -LiteralPath $passiveFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $ctx.DataRoot "public-tunnel-health-$ek.json") -Force -ErrorAction SilentlyContinue
        Set-PublicTunnelProbeTestOverrides
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $extSaved = Save-PublicTunnelItem -Context $ctx -Name 'ext-patrol-test' -BaseUrl 'https://ext-patrol.example.com'
        $extId = [string]$extSaved.LastSavedTunnelId
        $global:RelayReliabilityNow = [DateTime]::UtcNow
        Set-PublicTunnelProbeTestOverrides -Clock { $global:RelayReliabilityNow }
        $global:RelayReliabilityProbeReachable = $true
        $null = Start-PublicTunnelItem -Context $ctx -TunnelId $extId
        $beforeExtProbe = $global:RelayReliabilityProbeCount
        $global:RelayReliabilityNow = $global:RelayReliabilityNow.AddSeconds(1801)
        $mExt = Invoke-PublicTunnelMaintenance -Context $ctx
        $afterExtRec = Read-PublicTunnelRuntimeRecord -Context $ctx -TunnelId $extId
        $extNextDelta = ([DateTimeOffset]::Parse($afterExtRec.NextCheckUtc) - [DateTimeOffset]::Parse($global:RelayReliabilityNow.ToString('o'))).TotalSeconds
        Assert ($mExt.CheckedCount -eq 1 -and $global:RelayReliabilityProbeCount -eq ($beforeExtProbe + 1) -and $extNextDelta -ge 1790 -and $extNextDelta -le 1810) '02: external_url background patrol probes public endpoint on ~1800s cadence'
        Set-PublicTunnelProbeTestOverrides
        Remove-Item -LiteralPath (Join-Path $ctx.DataRoot ('public-tunnel-health-' + (Get-PublicTunnelEndpointKey 'https://ext-patrol.example.com') + '.json')) -Force -ErrorAction SilentlyContinue
        $null = Remove-PublicTunnelItem -Context $ctx -TunnelId $extId
    }
    if ($Stage -ge 3) {
        $global:RelayReliabilityNow = [DateTime]::UtcNow
        Set-PublicTunnelProbeTestOverrides -Clock { $global:RelayReliabilityNow }
        $global:RelayReliabilityProbeReachable = $true
        $first = Invoke-PublicTunnelSharedProbe -Context $ctx -Url $item.BaseUrl -Force
        $before = $global:RelayReliabilityProbeCount
        for ($n=0;$n -lt 100;$n++) { $cached = Invoke-PublicTunnelSharedProbe -Context $ctx -Url $item.BaseUrl.ToUpperInvariant() }
        Assert ($global:RelayReliabilityProbeCount -eq $before -and $cached.Reachable) '03: shared canonical endpoint caches one result across 100 consumers'
        $delays = @()
        $global:RelayReliabilityProbeReachable = $false
        foreach ($n in 1..4) {
            $failedProbe = Invoke-PublicTunnelSharedProbe -Context $ctx -Url $item.BaseUrl -Force
            $delays += [int](([DateTimeOffset]::Parse($failedProbe.NextCheckUtc)-[DateTimeOffset]::Parse($failedProbe.LastCheckedUtc)).TotalSeconds)
            $global:RelayReliabilityNow = $global:RelayReliabilityNow.AddMinutes(6)
        }
        Assert (($delays -join ',') -eq '30,60,120,300') '03: repeated failures use bounded 30/60/120/300-second backoff'
        $global:RelayReliabilityProbeReachable = $true
        $recoveredProbe = Invoke-PublicTunnelSharedProbe -Context $ctx -Url $item.BaseUrl -Force
        Assert ($recoveredProbe.ConsecutiveFailures -eq 0 -and ([DateTimeOffset]::Parse($recoveredProbe.NextCheckUtc)-[DateTimeOffset]::Parse($recoveredProbe.LastCheckedUtc)).TotalSeconds -eq 180) '03: success resets failures and returns to 180-second observation'
        $sameKey = Get-PublicTunnelEndpointKey $item.BaseUrl
        $held = Enter-PublicTunnelFileLock -Path (Join-Path $ctx.DataRoot "public-tunnel-health-$sameKey.lock")
        try {
            $same = Invoke-PublicTunnelSharedProbe -Context $ctx -Url $item.BaseUrl -Force
            Assert ($same.Deferred -and $same.FailureStage -eq 'in_progress') '03: same endpoint has only one in-flight probe'
        } finally { $held.Dispose() }
        $slot0 = Enter-PublicTunnelFileLock -Path (Join-Path $ctx.DataRoot 'public-tunnel-probe-slot-0.lock')
        $slot1 = Enter-PublicTunnelFileLock -Path (Join-Path $ctx.DataRoot 'public-tunnel-probe-slot-1.lock')
        try {
            $before = $global:RelayReliabilityProbeCount
            $third = Invoke-PublicTunnelSharedProbe -Context $ctx -Url 'https://third.example.com/mcp' -Force
            Assert ($third.Deferred -and $third.FailureStage -eq 'capacity' -and $global:RelayReliabilityProbeCount -eq $before) '03: two global slots prevent a third concurrent probe'
        } finally { $slot0.Dispose(); $slot1.Dispose() }
        $beforeFiles = @(Get-ChildItem -LiteralPath $ctx.DataRoot -File).Count
        $beforeMemory = [GC]::GetTotalMemory($true)
        foreach ($n in 1..480) {
            $global:RelayReliabilityNow = $global:RelayReliabilityNow.AddSeconds(180)
            $null = Invoke-PublicTunnelSharedProbe -Context $ctx -Url $item.BaseUrl
        }
        $afterMemory = [GC]::GetTotalMemory($true)
        $afterFiles = @(Get-ChildItem -LiteralPath $ctx.DataRoot -File).Count
        $cacheFile = Get-Item (Join-Path $ctx.DataRoot "public-tunnel-health-$sameKey.json")
        Assert ($beforeFiles -eq $afterFiles -and $cacheFile.Length -lt 16384 -and ($afterMemory-$beforeMemory) -lt 16MB) '03: simulated 24 hours (480 checks) keeps file count stable and retained memory bounded'
        Set-PublicMcpEdgeProbeOverride $null
        $global:RelayReliabilityBudgets = New-Object 'System.Collections.Generic.List[int]'
        Set-PublicTunnelProbeTestOverrides -Resolve { @('203.0.113.1','203.0.113.2','203.0.113.3') } -ProbeAddress {
            param($Uri,$Address,$Remaining)
            [void]$global:RelayReliabilityBudgets.Add($Remaining)
            if ($Address -eq '203.0.113.1') { Start-Sleep -Milliseconds 35; return [pscustomobject]@{Reachable=$false;FailureStage='connect'} }
            return [pscustomobject]@{Reachable=$true;FailureStage=''}
        }
        $multi = Test-PublicMcpEdgeHealth -Url 'https://budget.example.com/mcp' -TimeoutMs 500
        Assert ($multi.Reachable -and $multi.Attempts.Count -eq 2 -and $global:RelayReliabilityBudgets[1] -lt $global:RelayReliabilityBudgets[0]) '03: all address attempts share a shrinking deadline and success is never overwritten'
        $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,0)
        $listener.Start()
        try {
            $port = $listener.LocalEndpoint.Port
            Set-PublicTunnelProbeTestOverrides -Resolve { @('127.0.0.1') }
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $tlsTimeout = Test-PublicMcpEdgeHealth -Url "https://localhost:$port/mcp" -TimeoutMs 250
            $watch.Stop()
            Assert ((-not $tlsTimeout.Reachable) -and $tlsTimeout.FailureStage -eq 'tls' -and $watch.ElapsedMilliseconds -lt 1250) '03: real stalled TLS peer is bounded by the total deadline and socket is disposed'
        } finally { $listener.Stop(); Set-PublicTunnelProbeTestOverrides }
        $proxyListener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,0)
        $proxyListener.Start()
        $proxyDataRoot = Join-Path $testRoot 'proxy-probe-data'
        [IO.Directory]::CreateDirectory($proxyDataRoot) | Out-Null
        try {
            $proxyPort = $proxyListener.LocalEndpoint.Port
            $proxyCtx = New-ConnectionContext -DataRoot $proxyDataRoot
            Write-Utf8File -Path $proxyCtx.SettingsPath -Text (@{ schema_version = 1; outbound_proxy = "http://127.0.0.1:$proxyPort" } | ConvertTo-Json)
            $global:RelayProxyProbeCalls = 0
            $global:RelayDirectProbeCalls = 0
            Set-PublicTunnelProbeTestOverrides -ProxyProbe {
                param($Uri,$ProxyUrl,$Budget)
                $global:RelayProxyProbeCalls++
                [pscustomobject]@{ Reachable=$true; FailureStage=''; IngressIp="proxy:$ProxyUrl"; ErrorReason='' }
            } -Resolve { @('203.0.113.5') } -ProbeAddress {
                param($Uri,$Address,$Remaining)
                $global:RelayDirectProbeCalls++
                [pscustomobject]@{ Reachable=$true; FailureStage='' }
            }
            $proxyWin = Test-PublicMcpEdgeHealth -Url 'https://proxy-first.example.com/mcp' -Context $proxyCtx -TimeoutMs 11000
            Assert ($proxyWin.Reachable -and $proxyWin.IngressIp -eq "proxy:http://127.0.0.1:$proxyPort" -and $global:RelayProxyProbeCalls -eq 1 -and $global:RelayDirectProbeCalls -eq 0) '03: edge probe prefers configured outbound proxy before direct socket fallback'
            Set-PublicTunnelProbeTestOverrides -ProxyProbe {
                param($Uri,$ProxyUrl,$Budget)
                $global:RelayProxyProbeCalls++
                [pscustomobject]@{ Reachable=$false; FailureStage='proxy'; IngressIp="proxy:$ProxyUrl"; ErrorReason='proxy_unavailable' }
            } -Resolve { @('203.0.113.5') } -ProbeAddress {
                param($Uri,$Address,$Remaining)
                $global:RelayDirectProbeCalls++
                [pscustomobject]@{ Reachable=$true; FailureStage='' }
            }
            $proxyFallback = Test-PublicMcpEdgeHealth -Url 'https://proxy-first.example.com/mcp' -Context $proxyCtx -TimeoutMs 11000
            Assert ($proxyFallback.Reachable -and $proxyFallback.IngressIp -eq '203.0.113.5' -and $global:RelayProxyProbeCalls -eq 2 -and $global:RelayDirectProbeCalls -eq 1 -and $proxyFallback.Attempts.Count -eq 2) '03: failed proxy probe falls back to direct DoH/socket probe within total budget'
        } finally {
            $proxyListener.Stop()
            Set-PublicTunnelProbeTestOverrides
            Remove-Variable -Name RelayProxyProbeCalls,RelayDirectProbeCalls -Scope Global -ErrorAction SilentlyContinue
        }
        Set-PublicMcpEdgeProbeOverride {
            param($Url,$Context,$TimeoutMs,$SlowThresholdMs)
            $global:RelayReliabilityProbeCount++
            [pscustomobject]@{ Reachable=$global:RelayReliabilityProbeReachable; Phase=$(if($global:RelayReliabilityProbeReachable){'Online'}else{'Offline'}); PublicRttMs=17; IngressIp='203.0.113.1' }
        }
        Remove-Variable -Name RelayReliabilityNow,RelayReliabilityBudgets -Scope Global -ErrorAction SilentlyContinue
    }
    if ($Stage -ge 4) {
        [IO.File]::WriteAllText($fakeCfg,$mapping,[Text.Encoding]::ASCII)
        $null = Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $savedB = Save-PublicTunnelItem -Context $ctx -Name 'shared-b' -BaseUrl $item.BaseUrl
        $idB = $savedB.LastSavedTunnelId
        $rtB = Start-PublicTunnelItem -Context $ctx -TunnelId $idB -TailscalePath $fakeExe
        $beforeLog = [IO.File]::ReadAllText($fakeLog)
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $fakeExe
        $a = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
        $b = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $idB
        $rtA = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $a
        $rtB = Get-PublicTunnelItemRuntimeState -Context $ctx -Item $b
        Assert ((-not $a.DesiredRunning) -and $b.DesiredRunning -and $rtA.SharedInUse -and $rtB.Running -and -not ([IO.File]::ReadAllText($fakeLog).Substring($beforeLog.Length).Contains(' off'))) '04: stopping one shared Tailscale reference preserves the other and never issues off'
        $null = Remove-PublicTunnelItem -Context $ctx -TunnelId $id
        Assert (((Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $idB).DesiredRunning -and ([IO.File]::ReadAllText($fakeCfg).Contains('AllowFunnel'))) '04: deleting a shared reference preserves the active physical mapping'
        $conflict = Save-PublicTunnelItem -Context $ctx -Name 'conflict' -BaseUrl 'https://other.tail123.ts.net'
        $conflictId=$conflict.LastSavedTunnelId
        $rejected=$false
        try { $null=Start-PublicTunnelItem -Context $ctx -TunnelId $conflictId -TailscalePath $fakeExe } catch { $rejected=$_.Exception.Message -match '冲突' }
        Assert ($rejected -and ((Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $idB).DesiredRunning) '04: incompatible Tailscale hostname is rejected without stealing another desired mapping'
        Set-PublicTunnelItemDesiredRunning -Context $ctx -TunnelId $conflictId -DesiredRunning $false
        $legacyRejected=$false
        try { $null=Start-PublicMcpTunnel -Context $ctx -FixedDomain $b.BaseUrl -TailscalePath $fakeExe -ForceReconnect } catch { $legacyRejected=$_.Exception.Message -match '公网隧道列表' }
        Assert $legacyRejected '04: legacy start cannot reconfigure a mapping owned by the pool'
        Write-Utf8File -Path (Join-Path $ctx.DataRoot 'public-mcp-tunnel.json') -Text (@{Mode='tailscale';Url=$b.BaseUrl;Running=$true;TailscalePath=$fakeExe;ProcessId=0} | ConvertTo-Json)
        $legacyRejected=$false
        try { Stop-PublicMcpTunnel -Context $ctx } catch { $legacyRejected=$_.Exception.Message -match '公网隧道列表' }
        Assert $legacyRejected '04: legacy stop cannot close a mapping owned by the pool'
        Remove-Item (Join-Path $ctx.DataRoot 'public-mcp-tunnel.json') -Force
        $null = Stop-PublicTunnelItem -Context $ctx -TunnelId $idB -TailscalePath $fakeExe
        $b = (Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $idB
        Assert ((-not (Get-PublicTunnelItemRuntimeState -Context $ctx -Item $b).Running) -and ([IO.File]::ReadAllText($fakeCfg).Trim() -eq '{}')) '04: releasing the final reference closes the physical mapping'
        [IO.File]::WriteAllText($fakeCfg,$mapping,[Text.Encoding]::ASCII)
        $null=Start-PublicTunnelItem -Context $ctx -TunnelId $idB -TailscalePath $fakeExe
        $savedC=Save-PublicTunnelItem -Context $ctx -Name 'shutdown-peer' -BaseUrl $b.BaseUrl
        $null=Start-PublicTunnelItem -Context $ctx -TunnelId $savedC.LastSavedTunnelId -TailscalePath $fakeExe
        Stop-AllPublicTunnelItems -Context $ctx -PreserveDesiredState
        $afterShutdown=Get-PublicTunnelsPool -Context $ctx
        $remainingOpen=@($afterShutdown.Items | Where-Object { $_.Id -in @($idB,$savedC.LastSavedTunnelId) -and (Get-PublicTunnelItemRuntimeState -Context $ctx -Item $_).Running })
        Assert ($remainingOpen.Count -eq 0 -and @($afterShutdown.Items | Where-Object { $_.Id -in @($idB,$savedC.LastSavedTunnelId) -and $_.DesiredRunning }).Count -eq 2) '04: application shutdown closes shared resources once while preserving the two desired intents'
        $orphanRt=Join-Path $ctx.DataRoot 'public-tunnel-rt-deleted.json'
        Write-Utf8File -Path $orphanRt -Text '{"ProcessId":0,"Running":false,"Mode":"quick"}'
        $oldKey=Get-PublicTunnelEndpointKey 'https://orphan.example.com/mcp'
        $orphanCache=Join-Path $ctx.DataRoot "public-tunnel-health-$oldKey.json"
        Write-Utf8File -Path $orphanCache -Text '{"Reachable":false}'
        $activeCache=Join-Path $ctx.DataRoot ('public-tunnel-health-'+(Get-PublicTunnelEndpointKey $b.BaseUrl)+'.json')
        $busyKey=Get-PublicTunnelEndpointKey 'https://busy.example.com/mcp'
        $busyCache=Join-Path $ctx.DataRoot "public-tunnel-health-$busyKey.json"
        Write-Utf8File -Path $busyCache -Text '{"Reachable":false}'
        $busyLock=Enter-PublicTunnelFileLock -Path (Join-Path $ctx.DataRoot "public-tunnel-health-$busyKey.lock")
        try { $cleanup=Invoke-PublicTunnelResourceCleanup -Context $ctx } finally { $busyLock.Dispose() }
        Assert ((-not(Test-Path $orphanRt)) -and (-not(Test-Path $orphanCache)) -and (Test-Path $activeCache) -and (Test-Path $busyCache)) '04: bounded cleanup removes only unowned idle records and preserves active references and held locks'
        $largeLog=Join-Path $ctx.DataRoot "public-tunnel-$idB.log"
        Write-Utf8File -Path $largeLog -Text (('资源测试 line'+[Environment]::NewLine)*180000)
        $null=Invoke-PublicTunnelResourceCleanup -Context $ctx
        Assert ((Get-Item $largeLog).Length -lt 2MB) '04: active tunnel diagnostic logs are truncated under the existing bound'
    }
    $evidence=[pscustomobject]@{ Stage=$Stage; Engine=$PSVersionTable.PSVersion.ToString(); Passed=$script:Passed; Checks=@($script:Checks); ProductionChanged=$false; CheckedUtc=[DateTime]::UtcNow.ToString('o') }
    $name='tunnel-stage'+$Stage+'-ps'+$PSVersionTable.PSVersion.Major+'.json'
    Write-Utf8File -Path (Join-Path $EvidenceRoot $name) -Text ($evidence | ConvertTo-Json -Depth 6)
    Write-Output "PASS tunnel stage $Stage ($($PSVersionTable.PSVersion)): $script:Passed"
} finally {
    Set-TailscaleTestOverrides -ClientPathOverride $null -ControlPlaneIpsOverride $null
    Set-PublicMcpEdgeProbeOverride $null
    Remove-Variable -Name RelayReliabilityProbeCount,RelayReliabilityProbeReachable -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
