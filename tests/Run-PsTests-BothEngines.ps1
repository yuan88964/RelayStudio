#Requires -Version 5.1
param(
    [switch]$IncludeConnectionManager = $true,
    [switch]$SkipConnectionManager,
    [switch]$FullConnectionManager
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$compatPath = Join-Path $repoRoot 'RelayCompat.ps1'
if (Test-Path -LiteralPath $compatPath) {
    . $compatPath
}

$winPsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $winPsExe)) {
    $cmdWinPs = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($cmdWinPs) { $winPsExe = $cmdWinPs.Source }
}
if (-not (Test-Path -LiteralPath $winPsExe)) {
    Write-Host 'FATAL: Windows PowerShell 5.1 (powershell.exe) not found.'
    exit 1
}

$pwshCmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
if (-not $pwshCmd) { $pwshCmd = Get-Command 'pwsh' -ErrorAction SilentlyContinue }
if (-not $pwshCmd) {
    Write-Host 'FATAL: PowerShell 7 (pwsh) not found in PATH.'
    exit 1
}
$pwshExe = $pwshCmd.Source

$engines = @(
    [pscustomobject]@{ Label = 'Windows PowerShell 5.1'; Exe = $winPsExe },
    [pscustomobject]@{ Label = 'PowerShell 7 (pwsh)';    Exe = $pwshExe  }
)

$runConnMgr = ([bool]$IncludeConnectionManager) -and (-not [bool]$SkipConnectionManager)

$suites = New-Object 'System.Collections.Generic.List[object]'
[void]$suites.Add([pscustomobject]@{
    Name = 'Test-OptionalSkillStartup.ps1'
    Path = (Join-Path $PSScriptRoot 'Test-OptionalSkillStartup.ps1')
    Args = @()
})
[void]$suites.Add([pscustomobject]@{
    Name = 'Test-RpcWireContract.ps1'
    Path = (Join-Path $PSScriptRoot 'Test-RpcWireContract.ps1')
    Args = @()
})
[void]$suites.Add([pscustomobject]@{
    Name = 'Test-HostBridge.ps1'
    Path = (Join-Path $PSScriptRoot 'Test-HostBridge.ps1')
    Args = @()
})
if ($runConnMgr) {
    $cmArgs = if ($FullConnectionManager) { @() } else { @('-SkipPythonSeams') }
    $cmLabel = if ($FullConnectionManager) { 'Test-ConnectionManager.ps1 (full)' } else { 'Test-ConnectionManager.ps1 (-SkipPythonSeams)' }
    [void]$suites.Add([pscustomobject]@{
        Name = $cmLabel
        Path = (Join-Path $PSScriptRoot 'Test-ConnectionManager.ps1')
        Args = $cmArgs
    })
}

# Preflight: UTF-8 BOM check on .ps1/.psm1 files containing non-ASCII or core scripts
$bomCheckFiles = @(
    (Join-Path $repoRoot 'RelayCompat.ps1'),
    (Join-Path $repoRoot 'HostBridge.ps1'),
    (Join-Path $repoRoot 'ConnectionManager.psm1'),
    (Join-Path $repoRoot 'scripts\build-launcher.ps1'),
    (Join-Path $repoRoot 'scripts\build-release.ps1'),
    (Join-Path $PSScriptRoot 'Test-HostBridge.ps1'),
    (Join-Path $PSScriptRoot 'Test-RpcWireContract.ps1'),
    (Join-Path $PSScriptRoot 'Test-ConnectionManager.ps1'),
    $PSCommandPath
)

$preflightFailures = New-Object 'System.Collections.Generic.List[string]'
foreach ($f in $bomCheckFiles) {
    if (-not (Test-Path -LiteralPath $f)) {
        [void]$preflightFailures.Add("Missing file: $f")
        continue
    }
    $bytes = [IO.File]::ReadAllBytes($f)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    if (-not $hasBom) {
        [void]$preflightFailures.Add("Missing UTF-8 BOM (EF BB BF): $f")
    }
}

if ($preflightFailures.Count -gt 0) {
    Write-Host '=== PREFLIGHT BOM CHECK FAILED ==='
    foreach ($pf in $preflightFailures) {
        Write-Host "  - $pf"
    }
    exit 1
}

$results = New-Object 'System.Collections.Generic.List[object]'
$anyFailed = $false

foreach ($eng in $engines) {
    foreach ($suite in $suites) {
        Write-Host ''
        Write-Host ('================================================================================')
        Write-Host ("RUNNING [{0}] :: {1}" -f $eng.Label, $suite.Name)
        Write-Host ('================================================================================')

        $invokeArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $suite.Path)
        if (@($suite.Args).Count -gt 0) {
            $invokeArgs += $suite.Args
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $exitCode = 1
        try {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & $eng.Exe @invokeArgs
                $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
            } finally {
                $ErrorActionPreference = $prevEap
            }
        } catch {
            Write-Host ("RUNNER EXCEPTION: " + $_.Exception.Message)
            $exitCode = 1
        }
        $sw.Stop()

        $passed = ($exitCode -eq 0)
        if (-not $passed) { $anyFailed = $true }
        [void]$results.Add([pscustomobject]@{
            Engine    = $eng.Label
            Suite     = $suite.Name
            Passed    = $passed
            ExitCode  = $exitCode
            ElapsedMs = [int][Math]::Round($sw.Elapsed.TotalMilliseconds)
        })
    }
}

Write-Host ''
Write-Host '======================== DUAL-ENGINE TEST SUMMARY ========================'
foreach ($r in $results) {
    $tag = if ($r.Passed) { 'PASS' } else { 'FAIL' }
    Write-Host ("  [{0}] {1,-26} | {2,-46} | Exit={3} | {4}ms" -f $tag, $r.Engine, $r.Suite, $r.ExitCode, $r.ElapsedMs)
}
Write-Host '=========================================================================='

if ($anyFailed) {
    Write-Host 'DUAL-ENGINE SUITE RESULT: FAILED'
    exit 1
}
Write-Host 'DUAL-ENGINE SUITE RESULT: ALL PASSED'
exit 0
