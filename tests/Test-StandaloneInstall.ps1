[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Baseline', 'Paths', 'Configuration', 'Package', 'Installed')]
    [string]$Suite,
    [string]$Installer = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:StandaloneAssertions = 0

# Suite scripts receive only this checkout and an explicitly supplied installer.
# They must use this assertion function; an empty suite cannot report success.
function Assert-Standalone {
    param([Parameter(Mandatory = $true)][bool]$Condition,
          [Parameter(Mandatory = $true)][string]$Message)
    $script:StandaloneAssertions++
    if (-not $Condition) { throw $Message }
}

try {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $suitePath = Join-Path $PSScriptRoot ('standalone/' + $Suite + '.ps1')
    if (-not (Test-Path -LiteralPath $suitePath -PathType Leaf)) {
        throw "Suite '$Suite' is not implemented."
    }
    . $suitePath -RepoRoot $repoRoot -Installer $Installer
    if ($script:StandaloneAssertions -le 0) { throw 'No assertions executed.' }
    Write-Host ("PASS {0}: {1} assertions" -f $Suite, $script:StandaloneAssertions)
    exit 0
} catch {
    Write-Host ("FAIL {0}: {1} assertions; {2}" -f $Suite, $script:StandaloneAssertions, $_.Exception.Message)
    exit 1
}
