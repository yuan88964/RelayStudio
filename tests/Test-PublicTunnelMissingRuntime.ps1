param(
    [string]$EvidenceRoot = (Join-Path $PSScriptRoot '..\.scratch\public-mcp-tunnel-auth-unattended\evidence'),
    [string]$EvidenceName = 'resume-2-missing-runtime'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$modulePath = Join-Path $PSScriptRoot '..\ConnectionManager.psm1'
$null = Import-Module $modulePath -Force
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-missing-runtime-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($testRoot) | Out-Null
[IO.Directory]::CreateDirectory($EvidenceRoot) | Out-Null
$script:Passed = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$rows = New-Object 'System.Collections.Generic.List[object]'
$report = [ordered]@{
    Kind='missing_or_corrupt_runtime_observation_defaults'
    Engine=$PSVersionTable.PSVersion.ToString()
    Utc=[DateTime]::UtcNow.ToString('o')
    SourceSha256=(Get-FileHash -LiteralPath $modulePath -Algorithm SHA256).Hash.ToLowerInvariant()
    ReliabilitySha256=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot '..\PublicTunnelReliability.ps1') -Algorithm SHA256).Hash.ToLowerInvariant()
    TestSha256=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
    RealTunnelOperationsExecuted=$false
    ExternalNetworkUsed=$false
    ProductionChanged=$false
    Result='FAIL'
}
function Assert-Runtime([bool]$Condition,[string]$Message) {
    if ($Condition) { $script:Passed++ }
    else { [void]$script:Failures.Add($Message) }
}
$scenarios = @(
    @{Name='missing-quick-observe';Mode='quick';Record='missing';Recovery=$false;Success=$false;Mapping='closed';Access='pending';Error='';Recovered=0},
    @{Name='corrupt-quick-recover';Mode='quick';Record='corrupt';Recovery=$true;Success=$false;Mapping='open';Access='verified';Error='';Recovered=1},
    @{Name='missing-external-failure';Mode='external';Record='missing';Recovery=$false;Success=$false;Mapping='closed';Access='pending';Error='公网入口暂无法从本机检查路径访问';Recovered=0},
    @{Name='corrupt-external-success';Mode='external';Record='corrupt';Recovery=$false;Success=$true;Mapping='open';Access='verified';Error='';Recovered=0},
    @{Name='existing-error-failure';Mode='external';Record='existing';Recovery=$false;Success=$false;Mapping='open';Access='unreachable';Error='fixture_original_diagnostic';Recovered=0},
    @{Name='existing-error-success';Mode='external';Record='existing';Recovery=$false;Success=$true;Mapping='open';Access='verified';Error='';Recovered=0}
)
try {
    foreach ($scenario in $scenarios) {
        $context=New-ConnectionContext -DataRoot (Join-Path $testRoot $scenario.Name) -Isolated
        if ($scenario.Mode -eq 'external') {
            $saved=Save-PublicTunnelItem -Context $context -Name $scenario.Name -BaseUrl 'https://fixture.example.invalid/mcp'
            $id=$saved.LastSavedTunnelId
        } else {
            [void](Get-PublicTunnelsPool -Context $context)
            $id='pub_builtin_quick'
        }
        Set-PublicTunnelItemDesiredRunning -Context $context -TunnelId $id -DesiredRunning $true
        $item=(Get-PublicTunnelsPool -Context $context).Items | Where-Object Id -eq $id | Select-Object -First 1
        $path=Join-Path $context.DataRoot ("public-tunnel-rt-" + $id + ".json")
        if ($scenario.Record -eq 'corrupt') { Write-AtomicConnectionText -Path $path -Text 'not valid runtime JSON' }
        elseif ($scenario.Record -eq 'existing') {
            $initial=@{TunnelId=$id;Mode='external_url';Running=$true;MappingState='open';HealthPhase='Fault';AccessState='unreachable';ErrorReason='fixture_original_diagnostic';OperationVersion=[long]$item.OperationVersion;Operation='idle';OperationKind='check';LastCheckedUtc='';NextCheckUtc='';ProcessId=0}
            Write-AtomicConnectionText -Path $path -Text (ConvertTo-Json -InputObject $initial -Depth 5)
        }
        $fixtureReachable=[bool]$scenario.Success
        $probe={
            [pscustomobject]@{Reachable=$fixtureReachable;Phase=$(if($fixtureReachable){'Online'}else{'Fault'});PublicRttMs=1;IngressIp='203.0.113.1';FailureStage=$(if($fixtureReachable){''}else{'fixture_unreachable'})}
        }.GetNewClosure()
        Set-PublicMcpEdgeProbeOverride $probe
        $maintenance=Invoke-PublicTunnelMaintenance -Context $context -AllowRecovery ([bool]$scenario.Recovery)
        $runtime=Get-PublicTunnelItemRuntimeState -Context $context -Item $item
        $disk=Read-PublicTunnelRuntimeRecord -Context $context -TunnelId $id
        $diskError=[string](Get-PublicTunnelField $disk 'ErrorReason' '')
        [void]$rows.Add([pscustomobject]@{Name=$scenario.Name;InitialRecord=$scenario.Record;Maintenance=$maintenance;Mapping=$runtime.MappingState;Access=$runtime.AccessState;Error=$diskError;DesiredRunning=$runtime.DesiredRunning;OperationVersion=$runtime.OperationVersion;RuntimeWritten=[bool]$disk})
        Assert-Runtime ($maintenance.CheckedCount -eq 1 -and $maintenance.Errors.Count -eq 0) ($scenario.Name + ': observation completes without a missing-property error')
        Assert-Runtime ($runtime.MappingState -eq $scenario.Mapping -and $runtime.AccessState -eq $scenario.Access -and $maintenance.RecoveredCount -eq $scenario.Recovered) ($scenario.Name + ': observed/recovered state matches the actual fixture outcome')
        Assert-Runtime ($diskError -ceq [string]$scenario.Error) ($scenario.Name + ': diagnostic is populated, preserved or cleared only by its explicit outcome')
        Assert-Runtime ($runtime.DesiredRunning -and $runtime.OperationVersion -eq $item.OperationVersion -and [bool]$disk) ($scenario.Name + ': observation persists state without changing the requested intent/version')
    }
    if ($script:Failures.Count -eq 0) { $report.Result='PASS' }
} catch {
    [void]$script:Failures.Add($_.Exception.Message)
    $report.UnexpectedFailure=@{Message=$_.Exception.Message;Stack=$_.ScriptStackTrace}
} finally {
    Set-PublicMcpEdgeProbeOverride $null
    $report.Passed=$script:Passed
    $report.Failures=@($script:Failures.ToArray())
    $report.Scenarios=@($rows.ToArray())
    $outputPath=Join-Path $EvidenceRoot ($EvidenceName + '-ps' + $PSVersionTable.PSVersion.Major + '.json')
    [IO.File]::WriteAllText($outputPath,(ConvertTo-Json -InputObject $report -Depth 10),[Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
Write-Output (ConvertTo-Json -InputObject ([ordered]@{Result=$report.Result;Passed=$report.Passed;Failures=$report.Failures;Evidence=$outputPath}) -Depth 5)
if ($report.Result -ne 'PASS') { exit 1 }
