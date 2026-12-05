param([string]$EvidencePath = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repoRoot = Split-Path $PSScriptRoot -Parent
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-bootstrap-discovery-' + [Guid]::NewGuid().ToString('N'))
$dataRoot = Join-Path $tempRoot 'data'
$originalToken = $env:RELAYSTUDIO_LOCAL_TOKEN
$script:PassCount = 0

function Assert-Bootstrap {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
    $script:PassCount++
}
function Invoke-BootstrapRpc {
    param([string]$Method)
    $request = @{type='rpc_request';id=('discovery_' + $Method);method=$Method;params=@{}} | ConvertTo-Json -Depth 10 -Compress
    $response = (Invoke-RelayHostRpc -RequestJson $request) | ConvertFrom-Json
    Assert-Bootstrap ([bool]$response.ok) "$Method succeeds"
    return $response.result
}
function Set-TestDefaultBrowser {
    param([string]$Profile)
    $settings = Read-ConnectionSettings $script:HostContext
    $settings | Add-Member -NotePropertyName default_browser_profile -NotePropertyValue $Profile -Force
    Write-AtomicConnectionText $script:HostContext.SettingsPath (ConvertTo-Json -InputObject $settings -Depth 32)
}

try {
    [IO.Directory]::CreateDirectory($dataRoot) | Out-Null
    . (Join-Path $repoRoot 'HostBridge.ps1')
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $dataRoot -Isolated -SkipBootServices)
    $script:BrowserDiscoveryCalls = 0
    $script:CliDiscoveryCalls = 0

    # Process-local scanner replacements: this test never launches browsers, agents, or services.
    function script:Get-AvailableBrowserProfiles {
        param([switch]$ForceRefresh, $Context)
        $script:BrowserDiscoveryCalls++
        [pscustomobject]@{Id='Desktop:ChatGPT';Label='Desktop fixture';UserName='';IsDefault=$false}
        [pscustomobject]@{Id='Chrome:Profile 42';Label='Discovered browser fixture';UserName='fixture';IsDefault=$true}
    }
    function script:Get-DetectedCliAgents {
        param([switch]$ForceRescan, $Settings, $Context)
        $script:CliDiscoveryCalls++
        [pscustomobject]@{id='fixture_cli';display_name='Discovered CLI fixture';kind='fixture';command='fixture-only.exe';args=@('--fixture');is_custom=$true}
    }

    Set-TestDefaultBrowser 'Desktop:ChatGPT'
    $fast = Invoke-BootstrapRpc 'get_fast_bootstrap'
    Assert-Bootstrap ($script:BrowserDiscoveryCalls -eq 0 -and $script:CliDiscoveryCalls -eq 0) 'first paint does not perform discovery'
    Assert-Bootstrap (@($fast.browserProfiles).Count -eq 1 -and $fast.browserProfiles[0].Id -eq 'Desktop:ChatGPT') 'first paint contains the configured desktop profile'
    Assert-Bootstrap ($fast.cliAgents -is [array] -and $fast.cliAgents.Count -eq 0) 'undiscovered CLI inventory is an empty JSON array'
    Assert-Bootstrap ($null -eq $script:CachedBrowserProfiles -and $null -eq $script:CachedCliAgents) 'first-paint fallback is not stored as a completed discovery cache'
    foreach ($name in @('shieldBaseUrl','studioToken','profiles','publicTunnel','publicTunnels','selectedPublicTunnelByPlatform','display','layout','engineConfig','browserProfiles','cliAgents','themeMode','systemTheme','effectiveTheme','windowMaximized')) {
        Assert-Bootstrap ($fast.PSObject.Properties.Name -contains $name) "first paint preserves field $name"
    }

    Set-TestDefaultBrowser 'Chrome:Profile 42'
    $configuredFast = Invoke-BootstrapRpc 'get_fast_bootstrap'
    Assert-Bootstrap (@($configuredFast.browserProfiles).Count -eq 1 -and $configuredFast.browserProfiles[0].Id -eq 'Chrome:Profile 42') 'first paint preserves a non-default saved browser selection'
    Assert-Bootstrap ([bool]$configuredFast.browserProfiles[0].IsDefault) 'saved browser selection remains the default'
    Assert-Bootstrap ($script:BrowserDiscoveryCalls -eq 0 -and $script:CliDiscoveryCalls -eq 0) 'saved selection does not trigger discovery'

    $full = Invoke-BootstrapRpc 'boot_init'
    Assert-Bootstrap ($script:BrowserDiscoveryCalls -eq 1 -and $script:CliDiscoveryCalls -eq 1) 'background boot_init performs both discovery operations'
    Assert-Bootstrap (@($full.browserProfiles).Count -eq 2 -and $full.browserProfiles[1].Label -eq 'Discovered browser fixture') 'background boot_init returns the discovered browser inventory'
    Assert-Bootstrap (@($full.cliAgents).Count -eq 1 -and $full.cliAgents[0].id -eq 'fixture_cli') 'background boot_init returns the discovered CLI inventory'

    $cachedFast = Invoke-BootstrapRpc 'get_fast_bootstrap'
    Assert-Bootstrap (@($cachedFast.browserProfiles).Count -eq 2 -and @($cachedFast.cliAgents).Count -eq 1) 'later first-paint requests use the actual discovery cache'
    Assert-Bootstrap ($script:BrowserDiscoveryCalls -eq 1 -and $script:CliDiscoveryCalls -eq 1) 'later first-paint requests do not rescan'

    $script:CachedBrowserProfilesUtc = [DateTime]::MinValue
    $script:CachedCliAgentsUtc = [DateTime]::MinValue
    $refreshed = Invoke-BootstrapRpc 'get_infra_bundle'
    Assert-Bootstrap ($script:BrowserDiscoveryCalls -eq 2 -and $script:CliDiscoveryCalls -eq 2) 'full infra refresh still expires and refreshes both discovery caches'
    Assert-Bootstrap (@($refreshed.browserProfiles).Count -eq 2 -and @($refreshed.cliAgents).Count -eq 1) 'refreshed full infra preserves actual inventory'

    $report = [pscustomobject]@{
        Kind='isolated_bootstrap_discovery_regression'
        Engine=[string]$PSVersionTable.PSVersion
        Passed=$script:PassCount
        Utc=[DateTime]::UtcNow.ToString('o')
        HostSourceSha256=(Get-FileHash -LiteralPath (Join-Path $repoRoot 'HostBridge.ps1') -Algorithm SHA256).Hash.ToLowerInvariant()
        ProductionServicesChanged=$false
        TestEnvironment='temporary DataRoot, Isolated, SkipBootServices, process-local inventory fixtures'
    }
    if ($EvidencePath) {
        [IO.Directory]::CreateDirectory((Split-Path $EvidencePath -Parent)) | Out-Null
        [IO.File]::WriteAllText($EvidencePath,($report | ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))
    }
    Write-Host ("PASS fast bootstrap discovery: " + $script:PassCount)
} finally {
    $env:RELAYSTUDIO_LOCAL_TOKEN = $originalToken
    if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
