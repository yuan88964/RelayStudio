param([int]$Stage = 1)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $repo 'HostBridge.ps1')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-public-host-' + [Guid]::NewGuid().ToString('N'))
$oldToken = $env:RELAYSTUDIO_LOCAL_TOKEN
$passed = 0
$global:PublicHostProbeCount = 0
function Assert-PublicHost([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:passed++
    Write-Output "PASS: $Message"
}
try {
    $null = Initialize-RelayHostBridge -BaseDirectory $repo -DataRoot $testRoot -Isolated -SkipBootServices
    $null = Invoke-RelayHostRpcObject -Method 'public_tunnel_item_connect' -Params @{ tunnelId='pub_builtin_quick' }
    Set-PublicMcpEdgeProbeOverride {
        param($Url,$Context,$TimeoutMs,$SlowThresholdMs)
        $global:PublicHostProbeCount++
        [pscustomobject]@{ Reachable=$false; Phase='Offline'; PublicRttMs=0; IngressIp='' }
    }
    $res = Invoke-RelayHostRpcObject -Method 'public_tunnel_item_check' -Params @{ tunnelId='pub_builtin_quick' }
    $row = @($res.publicTunnels | Where-Object Id -eq 'pub_builtin_quick')[0]
    Assert-PublicHost ($row.Running -and $row.MappingState -eq 'open') 'host keeps mapping open after failed check'
    Assert-PublicHost ($row.AccessState -eq 'unreachable' -and $row.CanStop) 'host exposes failed access with close action'
    Assert-PublicHost ($row.Status -eq '已开启 · 待外部访问验证' -and $row.LastCheckedUtc -and $row.CheckSource) 'host exposes calm status and check provenance'
    $before = $global:PublicHostProbeCount
    for ($i=0; $i -lt 3; $i++) { $null = Invoke-RelayHostRpcObject -Method 'get_infra_bundle' }
    Assert-PublicHost ($global:PublicHostProbeCount -eq $before) 'ordinary host reads do not probe the public network'
    Assert-PublicHost ($global:PublicHostProbeCount -eq 1) 'single explicit check produces one probe'
    if ($Stage -ge 2) {
        $res = Invoke-RelayHostRpcObject -Method 'public_tunnel_item_set_auto_recover' -Params @{ tunnelId='pub_builtin_quick'; enabled=$false }
        $row = @($res.publicTunnels | Where-Object Id -eq 'pub_builtin_quick')[0]
        Assert-PublicHost ((-not $row.AutoRecover) -and $row.DesiredRunning -and $row.Running) 'auto recovery is independent from desired and mapping state'
        $res = Invoke-RelayHostRpcObject -Method 'public_tunnel_item_disconnect' -Params @{ tunnelId='pub_builtin_quick' }
        $row = @($res.publicTunnels | Where-Object Id -eq 'pub_builtin_quick')[0]
        Assert-PublicHost ((-not $row.DesiredRunning) -and (-not $row.Running)) 'explicit close persists intent and mapping result'
    }
    $evidence = [pscustomobject]@{ Suite='public-tunnel-host'; Stage=$Stage; Engine=$PSVersionTable.PSVersion.ToString(); Passed=$passed; Failed=0; ProductionChanged=$false }
    $evidenceRoot = Join-Path $repo '.scratch/public-mcp-tunnel-auth-unattended/evidence'
    [IO.Directory]::CreateDirectory($evidenceRoot) | Out-Null
    $evidence | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $evidenceRoot ("host-stage$Stage-ps" + $PSVersionTable.PSVersion.Major + '.json')) -Encoding UTF8
    $evidence | ConvertTo-Json
} finally {
    Set-PublicMcpEdgeProbeOverride $null
    $env:RELAYSTUDIO_LOCAL_TOKEN = $oldToken
    Remove-Variable PublicHostProbeCount -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
