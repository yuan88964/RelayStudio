param([string]$RepoRoot, [string]$Installer = '')

# Source-only preflight. Never invoke the build scripts or the candidate.
$checker = Join-Path $PSScriptRoot 'package_preflight.py'
$arguments = @('-I', '-X', 'utf8', '-B', $checker, '--repo-root', $RepoRoot)
if ($Installer) { $arguments += @('--installer', $Installer) }
$raw = & python @arguments
$checkerExit = $LASTEXITCODE
Assert-Standalone ($checkerExit -in @(0, 1)) 'Offline package checker could not execute.'
$report = ($raw -join "`n") | ConvertFrom-Json
Assert-Standalone ($report.schema -eq 1) 'Unsupported package preflight report.'
Assert-Standalone ($report.checks_run -gt 0) 'Package preflight executed no checks.'
Assert-Standalone ($report.scope -eq 'offline-source-preflight-not-package-acceptance') 'Unexpected checker scope.'
$reasons = @($report.blockers)
foreach ($reason in $reasons) {
    Write-Host ('BLOCKED [{0}] {1}' -f $reason.code, $reason.detail)
}
Assert-Standalone ($checkerExit -eq 0 -and $report.candidate_verified -eq $true -and $reasons.Count -eq 0) ('Candidate package NOT verified; {0} blocker(s). Passing checker unit tests does not mean a candidate passed.' -f $reasons.Count)
