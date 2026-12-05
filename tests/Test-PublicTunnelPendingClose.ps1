param([string]$EvidenceRoot = (Join-Path $PSScriptRoot '..\.scratch\public-mcp-tunnel-auth-unattended\evidence'), [string]$EvidenceName = 'resume-1-pending-close', [switch]$InjectFirstStatusFailure)
$ErrorActionPreference='Stop'
$modulePath=Join-Path $PSScriptRoot '..\ConnectionManager.psm1'
$module=Import-Module $modulePath -Force -PassThru
$testRoot=Join-Path ([IO.Path]::GetTempPath()) ('relay-public-pending-'+[Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($testRoot) | Out-Null
[IO.Directory]::CreateDirectory($EvidenceRoot) | Out-Null
$traceSetup={
    $script:PendingCloseCliTrace=New-Object 'System.Collections.Generic.List[object]'
    $script:PendingCloseWriteTrace=New-Object 'System.Collections.Generic.List[object]'
    $script:PendingCloseOriginalCli=(Get-Item Function:Invoke-TailscaleCliFast).ScriptBlock
    $script:PendingCloseInjectStatusFailure=$false
    $script:PendingCloseOriginalWrite=(Get-Item Function:Write-PublicTunnelItemRuntimeFile).ScriptBlock
    function script:Invoke-TailscaleCliFast {
        param([string]$TailscaleExe,[string[]]$Arguments=@(),[int]$TimeoutMs=1500)
        $stamp=[DateTime]::UtcNow.ToString('o');$watch=[Diagnostics.Stopwatch]::StartNew()
        $injected=$script:PendingCloseInjectStatusFailure -and $Arguments.Count -ge 2 -and $Arguments[0] -eq 'funnel' -and $Arguments[1] -eq 'status'
        if($injected){
            $script:PendingCloseInjectStatusFailure=$false
            $result=[pscustomobject]@{TimedOut=$false;ExitCode=1;StdOut='';StdErr='injected_once_cli_status_failure'}
        }else{$result=& $script:PendingCloseOriginalCli @PSBoundParameters}
        [void]$script:PendingCloseCliTrace.Add([pscustomobject]@{StartedUtc=$stamp;Arguments=@($Arguments);TimeoutMs=$TimeoutMs;DurationMs=$watch.ElapsedMilliseconds;Injected=[bool]$injected;Result=$result})
        return $result
    }
    function script:Write-PublicTunnelItemRuntimeFile {
        param($Context,[string]$TunnelId,[hashtable]$StateData,[switch]$PhysicalStartResult)
        $inputJson=ConvertTo-Json -InputObject $StateData -Depth 10 -Compress
        & $script:PendingCloseOriginalWrite @PSBoundParameters
        $path=Join-Path $Context.DataRoot "public-tunnel-rt-$TunnelId.json"
        $disk=if(Test-Path -LiteralPath $path){[IO.File]::ReadAllText($path)}else{''}
        [void]$script:PendingCloseWriteTrace.Add([pscustomobject]@{CompletedUtc=[DateTime]::UtcNow.ToString('o');PhysicalStartResult=[bool]$PhysicalStartResult;Input=$inputJson;Disk=$disk})
    }
}
& $module $traceSetup
$report=[ordered]@{Engine=$PSVersionTable.PSVersion.ToString();CheckedUtc=[DateTime]::UtcNow.ToString('o');ProductionChanged=$false;Scenario='one delayed start, real five-second close timeout, one guardian compensation tick';Result='FAIL'}
$starter=$null;$closer=$null;$startHandle=$null;$closeHandle=$null
$cfg=Join-Path $testRoot 'config.json';$log=Join-Path $testRoot 'calls.log';$exe=Join-Path $testRoot 'fake.cmd'
$ready=Join-Path $testRoot 'ready';$release=Join-Path $testRoot 'release'
$map='{"TCP":{"443":{"HTTPS":true}},"Web":{"fixture.tail123.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8766"}}}},"AllowFunnel":{"fixture.tail123.ts.net:443":true}}'
$lines=@('@echo off',('echo %*>>"'+$log+'"'),'if "%~1"=="status" (echo {"BackendState":"Running"} & exit /b 0)',('if "%~2"=="status" (type "'+$cfg+'" & exit /b 0)'),('echo %* | findstr /c:" off" >nul'),('if not errorlevel 1 (echo {}>"'+$cfg+'" & exit /b 0)'),'exit /b 0')
[IO.File]::WriteAllLines($exe,$lines,[Text.Encoding]::ASCII)
[IO.File]::WriteAllText($cfg,$map,[Text.Encoding]::ASCII)
$checks=New-Object 'System.Collections.Generic.List[string]'
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw "FAIL: $Message"};[void]$checks.Add($Message)}
try {
    Set-TailscaleTestOverrides -ClientPathOverride $exe
    $context=New-ConnectionContext -DataRoot (Join-Path $testRoot 'context') -Isolated
    $saved=Save-PublicTunnelItem -Context $context -Name 'pending-close' -BaseUrl 'https://fixture.tail123.ts.net'
    $id=$saved.LastSavedTunnelId
    if($InjectFirstStatusFailure){Set-PublicTunnelItemAutoRecover -Context $context -TunnelId $id -AutoRecover $false}
    $starter=[PowerShell]::Create();$closer=[PowerShell]::Create()
    [void]$starter.AddScript({
        param($Module,$DataRoot,$Id,$Exe,$Ready,$Release)
        Import-Module $Module -Force
        $c=New-ConnectionContext -DataRoot $DataRoot -Isolated
        $probe={
            [IO.File]::WriteAllText($Ready,'ready')
            $deadline=[DateTime]::UtcNow.AddSeconds(14)
            while(-not(Test-Path $Release) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 10}
            [pscustomobject]@{Reachable=$true;Phase='Online';PublicRttMs=1;IngressIp='203.0.113.1'}
        }.GetNewClosure()
        Set-PublicMcpEdgeProbeOverride $probe
        Start-PublicTunnelItem -Context $c -TunnelId $Id -TailscalePath $Exe
    }).AddArgument($modulePath).AddArgument($context.DataRoot).AddArgument($id).AddArgument($exe).AddArgument($ready).AddArgument($release)
    $startHandle=$starter.BeginInvoke()
    $deadline=[DateTime]::UtcNow.AddSeconds(8)
    while(-not(Test-Path $ready) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 10}
    Assert (Test-Path $ready) 'delayed start reached its probe'
    [void]$closer.AddScript({
        param($Module,$DataRoot,$Id,$Exe)
        Import-Module $Module -Force
        $c=New-ConnectionContext -DataRoot $DataRoot -Isolated
        try{Stop-PublicTunnelItem -Context $c -TunnelId $Id -TailscalePath $Exe;[pscustomobject]@{Failed=$false;Error=''}}
        catch{[pscustomobject]@{Failed=$true;Error=[string]$_.Exception.Message}}
    }).AddArgument($modulePath).AddArgument($context.DataRoot).AddArgument($id).AddArgument($exe)
    $closeWatch=[Diagnostics.Stopwatch]::StartNew()
    $closeHandle=$closer.BeginInvoke()
    Assert ($closeHandle.AsyncWaitHandle.WaitOne(8500)) 'close returns within its finite wait'
    $report.CloseResult=@($closer.EndInvoke($closeHandle))[-1]
    $report.CloseDurationMs=$closeWatch.ElapsedMilliseconds
    Assert ($report.CloseDurationMs -ge 4900 -and $report.CloseResult.Failed -and $report.CloseResult.Error -match '正在操作') 'close times out while the start still owns its lock'
    [IO.File]::WriteAllText($release,'go')
    [void]$starter.EndInvoke($startHandle)
    Assert ($starter.Streams.Error.Count -eq 0 -and $closer.Streams.Error.Count -eq 0) 'runspaces completed with only the expected close timeout'
    $report.Before=Read-PublicTunnelRuntimeRecord -Context $context -TunnelId $id
    Assert ($report.Before.PendingClose -and $report.Before.Running -and $report.Before.Operation -eq 'stopping') 'late start preserves actual mapping and pending close'
    $lateCheck=Copy-PublicTunnelRuntimeData $report.Before
    $lateCheck.OperationKind='check';$lateCheck.PendingClose=$false;$lateCheck.Operation='idle';$lateCheck.ObservationStartedUtc=[DateTime]::UtcNow.ToString('o')
    Write-PublicTunnelItemRuntimeFile -Context $context -TunnelId $id -StateData $lateCheck
    Assert ((Read-PublicTunnelRuntimeRecord -Context $context -TunnelId $id).PendingClose) 'same-version delayed check cannot erase compensation'
    $now=Get-PublicTunnelUtcNow
    $report.CandidateFacts=@(foreach($item in (Get-PublicTunnelsPool -Context $context).Items){
        $rt=Get-PublicTunnelItemRuntimeState -Context $context -Item $item
        $rec=Read-PublicTunnelRuntimeRecord -Context $context -TunnelId $item.Id
        $next=ConvertTo-InvariantDateTimeOffset $rt.NextCheckUtc
        [pscustomobject]@{Id=$item.Id;Desired=$item.DesiredRunning;IntentKnown=$item.IntentKnown;PendingClose=[bool](Get-PublicTunnelField $rec 'PendingClose' $false);NextUtc=$rt.NextCheckUtc;NowUtc=$now.ToString('o');Future=($null -ne $next -and $next -gt $now)}
    })
    if($InjectFirstStatusFailure){
        & $module {$script:PendingCloseInjectStatusFailure=$true}
        $report.InjectedMaintenance=Invoke-PublicTunnelMaintenance -Context $context -AllowRecovery $false
        $report.RetryRecord=Read-PublicTunnelRuntimeRecord -Context $context -TunnelId $id
        $report.ConfigAfterFailure=[IO.File]::ReadAllText($cfg)
        $retryItem=(Get-PublicTunnelsPool -Context $context).Items | Where-Object Id -eq $id
        Assert ($report.InjectedMaintenance.CheckedCount -eq 0 -and $report.InjectedMaintenance.Errors.Count -eq 1 -and $report.RetryRecord.PendingClose) 'one CLI failure preserves pending compensation with a visible error'
        Assert (-not $retryItem.DesiredRunning -and -not $retryItem.AutoRecover -and -not ([IO.File]::ReadAllText($log).Contains(' off')) -and $report.ConfigAfterFailure -eq $map) 'failed ownership read keeps closed intent and never issues unsafe off'
        $retryAt=ConvertTo-InvariantDateTimeOffset $report.RetryRecord.NextCheckUtc
        Assert ($null -ne $retryAt -and $retryAt.UtcDateTime -gt [DateTime]::UtcNow) 'failed compensation persists a finite retry time'
        $pendingRetryClock=$retryAt.UtcDateTime.AddSeconds(1)
        Set-PublicTunnelProbeTestOverrides -Clock ({$pendingRetryClock}.GetNewClosure())
        $report.RetryClockUtc=$pendingRetryClock.ToString('o')
    }
    $report.Maintenance=Invoke-PublicTunnelMaintenance -Context $context -AllowRecovery $false
    $report.After=Read-PublicTunnelRuntimeRecord -Context $context -TunnelId $id
    $report.Physical=Read-PublicTunnelPhysicalRecord -Context $context -ResourceKey $report.Before.ResourceKey
    $report.FakeConfig=[IO.File]::ReadAllText($cfg)
    Assert ($report.Maintenance.CheckedCount -eq 1 -and $report.Maintenance.Errors.Count -eq 0 -and -not $report.After.PendingClose) 'guardian closes pending late start even when automatic recovery is disabled'
    Assert ($report.After.MappingState -eq 'closed' -and -not $report.Physical.Running -and $report.FakeConfig.Trim() -eq '{}') 'physical mapping and saved state are closed'
    $report.Result='PASS'
} catch {
    $report.Failure=[ordered]@{Message=$_.Exception.Message;Stack=$_.ScriptStackTrace}
} finally {
    if(-not(Test-Path $release)){[IO.File]::WriteAllText($release,'release')}
    if($starter){$starter.Dispose()}
    if($closer){$closer.Dispose()}
    $report.CliTrace=@(& $module { $script:PendingCloseCliTrace.ToArray() })
    $report.WriteTrace=@(& $module { $script:PendingCloseWriteTrace.ToArray() })
    if(Test-Path $log){$report.CommandLog=[IO.File]::ReadAllText($log)}
    $report.Passed=$checks.Count;$report.Checks=@($checks.ToArray())
    $report.SourceSHA256=(Get-FileHash -LiteralPath $modulePath -Algorithm SHA256).Hash
    $report.ReliabilitySHA256=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot '..\PublicTunnelReliability.ps1') -Algorithm SHA256).Hash
    $out=Join-Path $EvidenceRoot ($EvidenceName+'-ps'+$PSVersionTable.PSVersion.Major+'.json')
    [IO.File]::WriteAllText($out,(ConvertTo-Json -InputObject $report -Depth 16),(New-Object Text.UTF8Encoding($false)))
    Set-PublicTunnelProbeTestOverrides -Clock $null
    Set-TailscaleTestOverrides -ClientPathOverride $null -ControlPlaneIpsOverride $null
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output (ConvertTo-Json -InputObject ([ordered]@{Result=$report.Result;Passed=$report.Passed;Failure=$report['Failure'];Maintenance=$report['Maintenance'];Evidence=$out}) -Depth 8)
if($report.Result -ne 'PASS'){exit 1}
