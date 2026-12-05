param([string]$RepoRoot, [string]$Installer = '')

# Source-only preflight. Never invoke the build scripts or the candidate.
$checker = Join-Path $PSScriptRoot 'package_preflight.py'
$arguments = @('-I', '-X', 'utf8', '-B', $checker, '--repo-root', $RepoRoot)
if ($Installer) { $arguments += @('--installer', $Installer) }
$raw = & python @arguments
$checkerExit = $LASTEXITCODE
Assert-Standalone ($checkerExit -in @(0, 1)) 'Offline package checker could not execute.'
$report = ($raw -join "`n") | ConvertFrom-Json
Assert-Standalone ($report.schema -eq 2) 'Unsupported package preflight report.'
Assert-Standalone ($report.checks_run -gt 0) 'Package preflight executed no checks.'
Assert-Standalone ($report.stage -eq 'offline-preflight') 'Unexpected checker stage.'
Write-Host ('STAGE {0}; type={1}; status={2}; NOT Windows installer acceptance.' -f $report.stage, $report.artifact_type, $report.status)
$reasons = @($report.blockers)
foreach ($reason in $reasons) {
    Write-Host ('BLOCKED [{0}] {1}' -f $reason.code, $reason.detail)
}
Assert-Standalone ($checkerExit -eq 0 -and $report.status -eq 'passed' -and $reasons.Count -eq 0) ('Offline preflight NOT passed; {0} blocker(s). This is not Installed acceptance.' -f $reasons.Count)
