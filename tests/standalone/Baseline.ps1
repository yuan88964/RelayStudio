param([string]$RepoRoot, [string]$Installer = '')

$receipt = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'source-baseline.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-Standalone ($receipt.schema -eq 1) 'Unsupported baseline receipt schema.'
Assert-Standalone ($receipt.commit -cmatch '^[0-9a-f]{40}$') 'Invalid baseline commit.'
Assert-Standalone ($receipt.file_count -eq 69) 'The approved baseline must contain 69 files.'
Assert-Standalone (@($receipt.files).Count -eq 69) 'Incomplete baseline receipt.'
Assert-Standalone ($receipt.excluded_generated_count -eq 5) 'Expected five excluded frontend outputs.'
Assert-Standalone ($receipt.excluded_binary_count -eq 8) 'Expected eight excluded binary references.'
Assert-Standalone (@($receipt.files.path | Select-Object -Unique).Count -eq 69) 'Duplicate receipt paths.'

& git --no-optional-locks -C $RepoRoot merge-base --is-ancestor $receipt.commit HEAD
Assert-Standalone ($LASTEXITCODE -eq 0) 'Baseline commit is not an ancestor of this checkout.'

foreach ($file in $receipt.files) {
    $relative = [string]$file.path
    Assert-Standalone ($relative -cmatch '^[a-zA-Z0-9_./-]+$' -and $relative -notmatch '(^|/)\.\.(/|$)' -and $relative -notmatch '^/' -and $relative -notmatch '(?i)\.(exe|dll)$' -and $relative -notmatch '^ui/') ("Unapproved source path: " + $relative)
    Assert-Standalone ($file.sha256 -cmatch '^[0-9a-f]{64}$') ("Invalid source fingerprint: " + $relative)

    # Read raw committed bytes, not current files: later scoped edits must not
    # invalidate proof of the frozen import. No original installation is needed.
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = 'git'
    $start.WorkingDirectory = $RepoRoot
    $start.Arguments = '--no-optional-locks show ' + $receipt.commit + ':' + $relative
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    $bytes = New-Object IO.MemoryStream
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        [void]$process.Start()
        $process.StandardOutput.BaseStream.CopyTo($bytes)
        $process.WaitForExit()
        Assert-Standalone ($process.ExitCode -eq 0) ("Missing baseline blob: " + $relative)
        $actual = ([BitConverter]::ToString($sha.ComputeHash($bytes.ToArray()))).Replace('-', '').ToLowerInvariant()
        Assert-Standalone ($actual -ceq $file.sha256) ("Baseline fingerprint mismatch: " + $relative)
    } finally {
        $sha.Dispose()
        $bytes.Dispose()
        $process.Dispose()
    }
}
