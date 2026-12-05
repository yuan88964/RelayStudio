param(
    [string]$EvidencePath = '',
    [switch]$Unprofiled
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repoRoot = Split-Path $PSScriptRoot -Parent
$hostPath = Join-Path $repoRoot 'HostBridge.ps1'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-bootstrap-measure-' + [Guid]::NewGuid().ToString('N'))
$dataRoot = Join-Path $tempRoot 'data'
$previousToken = $env:RELAYSTUDIO_LOCAL_TOKEN
$script:PerfOriginals = @{}
$script:PerfStack = New-Object 'System.Collections.Generic.List[object]'
$script:PerfSamples = New-Object 'System.Collections.Generic.List[object]'
$measurements = New-Object 'System.Collections.Generic.List[object]'
try {
    [IO.Directory]::CreateDirectory($dataRoot) | Out-Null
    . $hostPath
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $dataRoot -Isolated -SkipBootServices)
    # Match the original regression's second initialization without invoking any RPC.
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $dataRoot -Isolated -SkipBootServices)
    if (-not $Unprofiled) {
        $names = @(
            'Invoke-RelayHostRpc','Invoke-RelayHostRpcObject','Get-RelayHostInfraBundle',
            'Ensure-RelayStudioToken','Read-ConnectionSettings','Get-WindowLayoutMemory',
            'ConvertTo-SerializableLayout','Get-ConnectionProfiles','ConvertTo-SafeProfilesBundle',
            'Get-PublicTunnelItemsWithRuntime','Get-PublicMcpTunnelState','Get-FastConnectionDisplaySummary',
            'Get-CoreEngineConfig','Get-CachedHostBrowserProfiles','Get-CachedHostCliAgents',
            'Get-SystemThemePreference','Resolve-EffectiveTheme','ConvertFrom-JsonCompat','ConvertTo-JsonSafe'
        )
        foreach ($name in $names) {
            $command = Get-Command $name -CommandType Function
            $script:PerfOriginals[$name] = $command.ScriptBlock
            $bodyAst = $command.ScriptBlock.Ast
            if ($bodyAst -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $bodyAst = $bodyAst.Body }
            $paramText = if ($bodyAst.ParamBlock) { $bodyAst.ParamBlock.Extent.Text } else { 'param()' }
            $wrapper = $paramText + @'

$entry = @{ Name='__NAME__'; ChildMs=0.0 }
[void]$script:PerfStack.Add($entry)
$watch = [Diagnostics.Stopwatch]::StartNew()
try {
    & $script:PerfOriginals['__NAME__'] @PSBoundParameters @args
} finally {
    $elapsed = $watch.Elapsed.TotalMilliseconds
    $script:PerfStack.RemoveAt($script:PerfStack.Count-1)
    if ($script:PerfStack.Count -gt 0) { $script:PerfStack[$script:PerfStack.Count-1].ChildMs += $elapsed }
    [void]$script:PerfSamples.Add([pscustomobject]@{
        Name='__NAME__'; InclusiveMs=$elapsed; ExclusiveMs=($elapsed-$entry.ChildMs)
    })
}
'@
            Set-Item -LiteralPath ("Function:script:" + $name) -Value ([scriptblock]::Create($wrapper.Replace('__NAME__',$name)))
        }
    }
    foreach ($phase in @('cold','warm')) {
        $script:PerfSamples.Clear()
        if ($phase -eq 'warm') { $script:StudioToken = '' }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $request = [ordered]@{type='rpc_request';id=('measure_' + $phase);method='get_fast_bootstrap';params=@{}} | ConvertTo-Json -Depth 10 -Compress
        $raw = Invoke-RelayHostRpc -RequestJson $request
        $response = $raw | ConvertFrom-Json
        $watch.Stop()
        if (-not $response.ok) { throw "Isolated bootstrap failed: $($response.error)" }
        $timings = @(foreach ($group in ($script:PerfSamples | Group-Object Name)) {
            [pscustomobject]@{
                Function=$group.Name; Calls=$group.Count
                InclusiveMs=[Math]::Round(($group.Group | Measure-Object InclusiveMs -Sum).Sum,3)
                ExclusiveMs=[Math]::Round(($group.Group | Measure-Object ExclusiveMs -Sum).Sum,3)
            }
        })
        [void]$measurements.Add([pscustomobject]@{
            Phase=$phase; TotalMs=[Math]::Round($watch.Elapsed.TotalMilliseconds,3)
            ContractValid=([bool]$response.ok -and $null -ne $response.result.profiles -and $null -ne $response.result.layout)
            Timings=@($timings | Sort-Object InclusiveMs -Descending)
        })
    }
    $report=[pscustomobject]@{
        Kind='isolated_bootstrap_diagnostic'; Engine=[string]$PSVersionTable.PSVersion
        Profiled=(-not $Unprofiled); Utc=[DateTime]::UtcNow.ToString('o')
        HostSourceSha256=(Get-FileHash -LiteralPath $hostPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Measurements=@($measurements.ToArray())
        ProductionServicesChanged=$false; CredentialsWrittenOutsideTemporaryDataRoot=$false; SecretValuesIncluded=$false
    }
    $json=$report | ConvertTo-Json -Depth 8
    if ($EvidencePath) {
        [IO.Directory]::CreateDirectory((Split-Path $EvidencePath -Parent)) | Out-Null
        [IO.File]::WriteAllText($EvidencePath,$json,[Text.UTF8Encoding]::new($false))
    }
    $json
} finally {
    $env:RELAYSTUDIO_LOCAL_TOKEN = $previousToken
    if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
