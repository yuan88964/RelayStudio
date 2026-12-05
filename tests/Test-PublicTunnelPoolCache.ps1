param(
    [string]$EvidenceRoot = (Join-Path $PSScriptRoot '..\.scratch\public-mcp-tunnel-auth-unattended\evidence'),
    [string]$EvidenceName = 'resume-2-pool-cache',
    [string]$ModulePath = (Join-Path $PSScriptRoot '..\ConnectionManager.psm1')
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$module = Import-Module $modulePath -Force -PassThru
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-pool-cache-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($testRoot) | Out-Null
[IO.Directory]::CreateDirectory($EvidenceRoot) | Out-Null
$checks = New-Object 'System.Collections.Generic.List[string]'
$report = [ordered]@{
    Kind = 'deterministic_read_then_concurrent_close_cache_regression'
    Engine = $PSVersionTable.PSVersion.ToString()
    Utc = [DateTime]::UtcNow.ToString('o')
    SourceSha256 = (Get-FileHash -LiteralPath $modulePath -Algorithm SHA256).Hash.ToLowerInvariant()
    ProductionChanged = $false
    RealTunnelOperationsExecuted = $false
    TestSha256 = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Result = 'FAIL'
}
function Assert-PoolCache([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    [void]$checks.Add($Message)
}
function Get-FixtureItem($Context) {
    return ((Get-PublicTunnelsPool -Context $Context).Items | Where-Object Id -eq 'pub_builtin_quick' | Select-Object -First 1)
}
$readerInstalled = $false
try {
    $context = New-ConnectionContext -DataRoot $testRoot -Isolated
    $poolPath = Join-Path $testRoot 'public-tunnels.json'
    $initial = '{"schema_version":2,"items":[{"id":"pub_builtin_quick","name":"fixture","is_builtin":true,"base_url":"","key_file":"","desired_running":true,"intent_known":true,"auto_recover":true,"operation_version":7}],"selected_by_platform":{"gemini":"pub_builtin_quick","claude":"pub_builtin_quick"}}'
    $closed = $initial.Replace('"desired_running":true', '"desired_running":false').Replace('"operation_version":7', '"operation_version":8')
    Write-AtomicConnectionText -Path $poolPath -Text $initial
    & $module {
        param($FixturePath, $ClosedText)
        $script:PoolCacheFixturePath = [IO.Path]::GetFullPath($FixturePath)
        $script:PoolCacheClosedText = $ClosedText
        $script:PoolCacheReadCount = 0
        $script:PoolCacheInjectionCount = 0
        $script:PoolCacheInject = $true
        $script:PoolCacheOriginalReader = (Get-Item Function:Read-Utf8File).ScriptBlock
        function script:Read-Utf8File {
            param([Parameter(Mandatory = $true)][string]$Path)
            $text = & $script:PoolCacheOriginalReader -Path $Path
            if ([IO.Path]::GetFullPath($Path) -eq $script:PoolCacheFixturePath) {
                $script:PoolCacheReadCount++
                if ($script:PoolCacheInject) {
                    $script:PoolCacheInject = $false
                    # Emulate another process committing Close after this reader captured its bytes.
                    # Direct atomic I/O deliberately does not invalidate this reader's process-local cache.
                    $writeLock = Enter-PublicTunnelFileLock -Path (Join-Path (Split-Path $Path -Parent) 'public-tunnels.lock')
                    try { Write-AtomicConnectionText -Path $Path -Text $script:PoolCacheClosedText }
                    finally { $writeLock.Dispose() }
                    $script:PoolCacheInjectionCount++
                }
            }
            return $text
        }
    } $poolPath $closed
    $readerInstalled = $true

    $overlappedRead = Get-FixtureItem $context
    $disk = [IO.File]::ReadAllText($poolPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $diskItem = @($disk.items)[0]
    $subsequentRead = Get-FixtureItem $context
    $report.OverlappedRead = @{DesiredRunning=$overlappedRead.DesiredRunning;OperationVersion=$overlappedRead.OperationVersion}
    $report.DurableClose = @{DesiredRunning=$diskItem.desired_running;OperationVersion=$diskItem.operation_version}
    $report.SubsequentRead = @{DesiredRunning=$subsequentRead.DesiredRunning;OperationVersion=$subsequentRead.OperationVersion}
    $report.InjectionCount = & $module { $script:PoolCacheInjectionCount }
    $report.Maintenance = Invoke-PublicTunnelMaintenance -Context $context -AllowRecovery $true
    $runtimeAfter = Get-PublicTunnelItemRuntimeState -Context $context -Item (Get-FixtureItem $context)
    $report.MappingAfterMaintenance = $runtimeAfter.MappingState
    $report.SimulatedRecoveryObserved = [bool]($report.Maintenance.RecoveredCount -gt 0)
    Assert-PoolCache ($report.InjectionCount -eq 1) 'exactly one concurrent close was injected after bytes were read'
    Assert-PoolCache ($overlappedRead.DesiredRunning -and $overlappedRead.OperationVersion -eq 7) 'the overlapping read held the old open snapshot'
    Assert-PoolCache (-not $diskItem.desired_running -and $diskItem.operation_version -eq 8) 'the durable pool contains the newer closed intent'
    Assert-PoolCache (-not $subsequentRead.DesiredRunning -and $subsequentRead.OperationVersion -eq 8) 'a subsequent read observes durable closed intent and its newer operation version'
    Assert-PoolCache ($report.Maintenance.CheckedCount -eq 0 -and $report.Maintenance.RecoveredCount -eq 0 -and $report.Maintenance.Errors.Count -eq 0 -and $runtimeAfter.MappingState -eq 'closed') 'maintenance honors durable close and does not automatically reopen the isolated mapping'

    $readsBeforeStable = & $module { $script:PoolCacheReadCount }
    $stableRead = Get-FixtureItem $context
    $readsAfterStable = & $module { $script:PoolCacheReadCount }
    Assert-PoolCache (-not $stableRead.DesiredRunning -and $stableRead.OperationVersion -eq 8) 'unchanged configuration keeps the correct closed state'
    Assert-PoolCache ($readsAfterStable -eq $readsBeforeStable) 'stable configuration still reuses the cache'
    $stableRead.DesiredRunning = $true
    $independentRead = Get-FixtureItem $context
    Assert-PoolCache (-not $independentRead.DesiredRunning) 'caller mutations cannot alter cached intent'

    Set-PublicTunnelItemDesiredRunning -Context $context -TunnelId 'pub_builtin_quick' -DesiredRunning $true
    $reopened = Get-FixtureItem $context
    Assert-PoolCache ($reopened.DesiredRunning -and $reopened.OperationVersion -eq 9) 'a later explicit open advances from the actual closed version'
    Set-PublicTunnelItemDesiredRunning -Context $context -TunnelId 'pub_builtin_quick' -DesiredRunning $false
    $closedAgain = Get-FixtureItem $context
    Assert-PoolCache (-not $closedAgain.DesiredRunning -and $closedAgain.OperationVersion -eq 10) 'a later explicit close remains visible with the next version'
    $report.FinalState = @{DesiredRunning=$closedAgain.DesiredRunning;OperationVersion=$closedAgain.OperationVersion}
    $report.Result = 'PASS'
} catch {
    $report.Failure = @{Message=$_.Exception.Message;Stack=$_.ScriptStackTrace}
} finally {
    if ($readerInstalled) {
        $report.PoolReadCount = & $module { $script:PoolCacheReadCount }
        & $module { Set-Item -Path Function:script:Read-Utf8File -Value $script:PoolCacheOriginalReader }
    }
    $report.Passed = $checks.Count
    $report.Checks = @($checks.ToArray())
    $outputPath = Join-Path $EvidenceRoot ($EvidenceName + '-ps' + $PSVersionTable.PSVersion.Major + '.json')
    [IO.File]::WriteAllText($outputPath, (ConvertTo-Json -InputObject $report -Depth 8), [Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
Write-Output (ConvertTo-Json -InputObject ([ordered]@{Result=$report.Result;Passed=$report.Passed;Evidence=$outputPath;Failure=$report['Failure']}) -Depth 5)
if ($report.Result -ne 'PASS') { exit 1 }
