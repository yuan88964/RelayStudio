param([string]$EvidenceRoot = (Join-Path $PSScriptRoot '..\.scratch\public-mcp-tunnel-auth-unattended\evidence'))
$ErrorActionPreference='Stop'
$modulePath=Join-Path $PSScriptRoot '..\ConnectionManager.psm1'
Import-Module $modulePath -Force
$root=Join-Path ([IO.Path]::GetTempPath()) ('relay-public-races-'+[Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root) | Out-Null
[IO.Directory]::CreateDirectory($EvidenceRoot) | Out-Null
$passed=0
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw "FAIL: $Message"};$script:passed++}
$exe=Join-Path $root 'fake.cmd';$cfg=Join-Path $root 'config.json';$log=Join-Path $root 'calls.log'
$map='{"TCP":{"443":{"HTTPS":true}},"Web":{"fixture.tail123.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8766"}}}},"AllowFunnel":{"fixture.tail123.ts.net:443":true}}'
$lines=@('@echo off',('echo %*>>"'+$log+'"'),'if "%~1"=="status" (echo {"BackendState":"Running"} & exit /b 0)',('if "%~2"=="status" (type "'+$cfg+'" & exit /b 0)'),('echo %* | findstr /c:" off" >nul'),('if not errorlevel 1 (echo {}>"'+$cfg+'" & exit /b 0)'),'exit /b 0')
[IO.File]::WriteAllLines($exe,$lines,[Text.Encoding]::ASCII)
function New-LegacyContext([string]$Name,[bool]$HasRecord){
    $c=New-ConnectionContext -DataRoot (Join-Path $root $Name) -Isolated
    [IO.Directory]::CreateDirectory($c.DataRoot) | Out-Null
    Write-Utf8File -Path (Join-Path $c.DataRoot 'public-tunnels.json') -Text '{"schema_version":1,"items":[{"id":"legacy","name":"legacy","is_builtin":false,"base_url":"https://fixture.tail123.ts.net/mcp","key_file":""}],"selected_by_platform":{"gemini":"legacy","claude":"legacy"}}'
    if($HasRecord){Write-Utf8File -Path (Join-Path $c.DataRoot 'public-tunnel-rt-legacy.json') -Text '{"Running":false,"Mode":"tailscale","HealthPhase":"Fault","ErrorReason":"old failed check","EffectiveUrl":"https://fixture.tail123.ts.net/mcp"}'}
    return $c
}
try{
    Set-TailscaleTestOverrides -ClientPathOverride $exe
    Set-PublicMcpEdgeProbeOverride { [pscustomobject]@{Reachable=$true;Phase='Online';PublicRttMs=1;IngressIp='203.0.113.1'} }
    foreach($hasRecord in @($true,$false)){
        $ctx=New-LegacyContext -Name "legacy-$hasRecord" -HasRecord $hasRecord
        [IO.File]::WriteAllText($cfg,'not valid json',[Text.Encoding]::ASCII)
        $first=Invoke-PublicTunnelMaintenance -Context $ctx
        $item=(Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq 'legacy'
        Assert ($first.CheckedCount -eq 1 -and -not $item.IntentKnown) 'old intent remains pending after unknown observation'
        $data=Copy-PublicTunnelRuntimeData (Read-PublicTunnelRuntimeRecord -Context $ctx -TunnelId 'legacy')
        $data.NextCheckUtc='';$data.OperationVersion=[long]$item.OperationVersion
        Write-PublicTunnelItemRuntimeFile -Context $ctx -TunnelId 'legacy' -StateData $data
        [IO.File]::WriteAllText($cfg,$map,[Text.Encoding]::ASCII)
        $second=Invoke-PublicTunnelMaintenance -Context $ctx
        $item=(Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq 'legacy'
        Assert ($second.CheckedCount -eq 1 -and $item.IntentKnown -and $item.DesiredRunning -eq $hasRecord -and (Get-PublicTunnelItemRuntimeState -Context $ctx -Item $item).Running) 'later known mapping resolves old intent without inventing desire for recordless config'
    }
    $ctx=New-LegacyContext -Name 'explicit-close' -HasRecord $true
    Set-PublicTunnelItemDesiredRunning -Context $ctx -TunnelId 'legacy' -DesiredRunning $false
    $before=[IO.File]::ReadAllText($log)
    $maintenance=Invoke-PublicTunnelMaintenance -Context $ctx
    Assert ($maintenance.CheckedCount -eq 0 -and [IO.File]::ReadAllText($log) -eq $before) 'explicit close takes precedence over unresolved old state'
    $ctx=New-ConnectionContext -DataRoot (Join-Path $root 'ownership') -Isolated
    $saved=Save-PublicTunnelItem -Context $ctx -Name 'owner' -BaseUrl 'https://fixture.tail123.ts.net'
    $id=$saved.LastSavedTunnelId
    $null=Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $exe
    [IO.File]::WriteAllText($cfg,'unknown',[Text.Encoding]::ASCII)
    $before=[IO.File]::ReadAllText($log);$thrown=$false
    try{Stop-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $exe}catch{$thrown=$true}
    $item=(Get-PublicTunnelsPool -Context $ctx).Items | Where-Object Id -eq $id
    Assert ($thrown -and (Get-PublicTunnelItemRuntimeState -Context $ctx -Item $item).MappingState -eq 'unknown' -and -not ([IO.File]::ReadAllText($log).Substring($before.Length).Contains(' off'))) 'unknown mapping ownership never executes off or pretends closed'
    [IO.File]::WriteAllText($cfg,$map,[Text.Encoding]::ASCII)
    $null=Start-PublicTunnelItem -Context $ctx -TunnelId $id -TailscalePath $exe
    Write-Utf8File -Path (Join-Path $ctx.DataRoot 'public-mcp-tunnel.json') -Text '{"Mode":"tailscale","FixedUrl":"https://fixture.tail123.ts.net/mcp","ProcessId":0}'
    $before=[IO.File]::ReadAllText($log);$thrown=$false
    try{$null=Start-PublicMcpTunnel -Context $ctx -FixedDomain 'https://different.example.com' -ClientPath $exe -ForceReconnect}catch{$thrown=$_.Exception.Message -match '公网隧道列表'}
    Assert ($thrown -and [IO.File]::ReadAllText($log) -eq $before) 'legacy target switch protects the old shared resource before touching it'
    $fresh=New-ConnectionContext -DataRoot (Join-Path $root 'untracked') -Isolated
    $saved=Save-PublicTunnelItem -Context $fresh -Name 'wanted' -BaseUrl 'https://fixture.tail123.ts.net'
    foreach ($badConfig in @('not valid json','[]','"unexpected"')) {
        [IO.File]::WriteAllText($cfg,$badConfig,[Text.Encoding]::ASCII)
        $before=[IO.File]::ReadAllText($log); $thrown=$false
        try { $null=Start-PublicTunnelItem -Context $fresh -TunnelId $saved.LastSavedTunnelId -TailscalePath $exe } catch { $thrown=$_.Exception.Message -match '无法核实' }
        $unknownItem=(Get-PublicTunnelsPool -Context $fresh).Items | Where-Object Id -eq $saved.LastSavedTunnelId
        Assert ($thrown -and -not ([IO.File]::ReadAllText($log).Substring($before.Length).Contains('--bg')) -and (Get-PublicTunnelItemRuntimeState -Context $fresh -Item $unknownItem).MappingState -eq 'unknown') 'unreadable or non-object mapping status prevents start and preserves unknown state'
    }
    foreach ($emptyConfig in @('{}','null')) {
        [IO.File]::WriteAllText($cfg,$emptyConfig,[Text.Encoding]::ASCII)
        $empty=Get-TailscaleMappingObservation -Context $fresh -Url 'https://fixture.tail123.ts.net/mcp' -TailscalePath $exe
        Assert ($empty.Known -and -not $empty.Open -and -not $empty.Conflict) 'valid empty mapping configurations remain eligible for first start'
    }
    [IO.File]::WriteAllText($cfg,($map.Replace('fixture.tail123','someone-else.tail123')),[Text.Encoding]::ASCII)
    $before=[IO.File]::ReadAllText($log);$thrown=$false
    try{$null=Start-PublicTunnelItem -Context $fresh -TunnelId $saved.LastSavedTunnelId -TailscalePath $exe}catch{$thrown=$_.Exception.Message -match '占用'}
    Assert ($thrown -and -not ([IO.File]::ReadAllText($log).Substring($before.Length).Contains('--bg'))) 'untracked existing 443 mapping is rejected instead of overwritten'
    foreach ($longCloseWait in @($false,$true)) {
    $race=New-ConnectionContext -DataRoot (Join-Path $root ("race-$longCloseWait")) -Isolated
    $saved=Save-PublicTunnelItem -Context $race -Name 'race' -BaseUrl 'https://fixture.tail123.ts.net'
    $raceId=$saved.LastSavedTunnelId
    [IO.File]::WriteAllText($cfg,$map,[Text.Encoding]::ASCII)
    $ready=Join-Path $root ("ready-$longCloseWait");$release=Join-Path $root ("release-$longCloseWait")
    $starter=[PowerShell]::Create();$closer=[PowerShell]::Create()
    try{
        [void]$starter.AddScript({
            param($Module,$DataRoot,$Id,$Exe,$Ready,$Release)
            Import-Module $Module -Force
            $context=New-ConnectionContext -DataRoot $DataRoot -Isolated
            $probe={
                [IO.File]::WriteAllText($Ready,'ready')
                $deadline=[DateTime]::UtcNow.AddSeconds(14)
                while(-not (Test-Path $Release) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 10}
                [pscustomobject]@{Reachable=$true;Phase='Online';PublicRttMs=1;IngressIp='203.0.113.1'}
            }.GetNewClosure()
            Set-PublicMcpEdgeProbeOverride $probe
            Start-PublicTunnelItem -Context $context -TunnelId $Id -TailscalePath $Exe
        }).AddArgument($modulePath).AddArgument($race.DataRoot).AddArgument($raceId).AddArgument($exe).AddArgument($ready).AddArgument($release)
        $startHandle=$starter.BeginInvoke()
        $deadline=[DateTime]::UtcNow.AddSeconds(14)
        while(-not(Test-Path $ready) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 10}
        Assert (Test-Path $ready) 'race fixture reaches delayed successful probe'
        [void]$closer.AddScript({
            param($Module,$DataRoot,$Id,$Exe)
            Import-Module $Module -Force
            $context=New-ConnectionContext -DataRoot $DataRoot -Isolated
            try { Stop-PublicTunnelItem -Context $context -TunnelId $Id -TailscalePath $Exe; [pscustomobject]@{ Failed=$false; Error='' } }
            catch { [pscustomobject]@{ Failed=$true; Error=[string]$_.Exception.Message } }
        }).AddArgument($modulePath).AddArgument($race.DataRoot).AddArgument($raceId).AddArgument($exe)
        $closeWatch=[Diagnostics.Stopwatch]::StartNew()
        $closeHandle=$closer.BeginInvoke()
        do{
            $pending=(Get-PublicTunnelsPool -Context $race).Items | Where-Object Id -eq $raceId
            if(-not $pending.DesiredRunning){break}
            Start-Sleep -Milliseconds 10
        }while([DateTime]::UtcNow -lt $deadline)
        $closeResult=$null
        if ($longCloseWait) {
            Assert ($closeHandle.AsyncWaitHandle.WaitOne(8500)) 'close returns within its finite lock budget'
            $closeResult=@($closer.EndInvoke($closeHandle))[-1]
            Assert ($closeWatch.ElapsedMilliseconds -ge 4900 -and $closeResult.Failed -and $closeResult.Error -match '正在操作') 'close really times out after five seconds while the old start still owns the lock'
            $pendingRecord=Read-PublicTunnelRuntimeRecord -Context $race -TunnelId $raceId
            Assert ([bool]$pendingRecord.PendingClose -and -not ((Get-PublicTunnelsPool -Context $race).Items | Where-Object Id -eq $raceId).DesiredRunning) 'timed out close durably keeps closed intent and pending cleanup'
        }
        [IO.File]::WriteAllText($release,'go')
        [void]$starter.EndInvoke($startHandle)
        if (-not $longCloseWait) { $closeResult=@($closer.EndInvoke($closeHandle))[-1] }
        Assert ($starter.Streams.Error.Count -eq 0 -and $closer.Streams.Error.Count -eq 0 -and ($longCloseWait -or -not $closeResult.Failed)) 'parallel operations preserve expected completion or bounded close timeout'
        if ($longCloseWait) {
            $late=Read-PublicTunnelRuntimeRecord -Context $race -TunnelId $raceId
            Assert ([bool]$late.PendingClose -and [bool]$late.Running -and $late.Operation -eq 'stopping') 'late successful start exposes actual open mapping and persists compensation'
            $lateCheck=Copy-PublicTunnelRuntimeData $late
            $lateCheck.OperationKind='check'; $lateCheck.PendingClose=$false; $lateCheck.Operation='idle'
            $lateCheck.ObservationStartedUtc=[DateTime]::UtcNow.ToString('o')
            Write-PublicTunnelItemRuntimeFile -Context $race -TunnelId $raceId -StateData $lateCheck
            Assert ((Read-PublicTunnelRuntimeRecord -Context $race -TunnelId $raceId).PendingClose) 'same-version delayed check cannot erase durable pending close'
            $cleanup=Invoke-PublicTunnelMaintenance -Context $race -AllowRecovery $false
            $cleanupDiagnostic=[ordered]@{ Tick=$cleanup; Runtime=(Read-PublicTunnelRuntimeRecord -Context $race -TunnelId $raceId); FakeConfig=[IO.File]::ReadAllText($cfg) }
            Assert ($cleanup.CheckedCount -eq 1 -and $cleanup.Errors.Count -eq 0 -and -not $cleanupDiagnostic.Runtime.PendingClose) ('guardian closes pending late start even when automatic recovery is disabled; '+(ConvertTo-Json -InputObject $cleanupDiagnostic -Depth 8 -Compress))
            Write-PublicTunnelItemRuntimeFile -Context $race -TunnelId $raceId -StateData $lateCheck
            $afterCheck=Read-PublicTunnelRuntimeRecord -Context $race -TunnelId $raceId
            $closedPhysical=Read-PublicTunnelPhysicalRecord -Context $race -ResourceKey ([string]$late.ResourceKey)
            Assert ($afterCheck.MappingState -eq 'closed' -and -not $closedPhysical.Running) 'same-version observation started before close cannot revive runtime or physical ownership'
        }
        $finalItem=(Get-PublicTunnelsPool -Context $race).Items | Where-Object Id -eq $raceId
        $final=Get-PublicTunnelItemRuntimeState -Context $race -Item $finalItem
        Assert ((-not $finalItem.DesiredRunning) -and $final.MappingState -eq 'closed' -and [IO.File]::ReadAllText($cfg).Trim() -eq '{}') 'late success cannot revive explicitly closed physical mapping'
    }finally{$starter.Dispose();$closer.Dispose()}
    }
    $resume=New-ConnectionContext -DataRoot (Join-Path $root 'resume') -Isolated
    $null=Start-PublicTunnelItem -Context $resume
    Set-PublicTunnelItemDesiredRunning -Context $resume -TunnelId 'pub_builtin_quick' -DesiredRunning $false
    $resumeItem=(Get-PublicTunnelsPool -Context $resume).Items | Where-Object Id -eq 'pub_builtin_quick'
    $resumeData=Copy-PublicTunnelRuntimeData (Read-PublicTunnelRuntimeRecord -Context $resume -TunnelId 'pub_builtin_quick')
    $resumeData.OperationVersion=[long]$resumeItem.OperationVersion; $resumeData.PendingClose=$true; $resumeData.Operation='stopping'; $resumeData.OperationKind='stop-intent'
    Write-PublicTunnelItemRuntimeFile -Context $resume -TunnelId 'pub_builtin_quick' -StateData $resumeData
    $resumed=Start-PublicTunnelItem -Context $resume
    Assert ($resumed.DesiredRunning -and $resumed.Running -and -not $resumed.PendingClose -and $resumed.Operation -eq 'idle') 'new explicit start safely cancels pending close on a reused process'
    Write-Utf8File -Path (Join-Path $EvidenceRoot ("tunnel-migration-races-ps"+$PSVersionTable.PSVersion.Major+'.json')) -Text (@{Passed=$passed;Engine=$PSVersionTable.PSVersion.ToString();ProductionChanged=$false;CheckedUtc=[DateTime]::UtcNow.ToString('o')}|ConvertTo-Json)
    Write-Output "PASS tunnel migration/races: $passed ($($PSVersionTable.PSVersion))"
}finally{Set-TailscaleTestOverrides -ClientPathOverride $null -ControlPlaneIpsOverride $null;Set-PublicMcpEdgeProbeOverride $null;Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue}
