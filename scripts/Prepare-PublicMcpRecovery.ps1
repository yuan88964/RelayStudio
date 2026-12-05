<#
.SYNOPSIS
Check or stage the exact source recovery materials recorded by this task's manifest.
.DESCRIPTION
Check is read-only. Stage writes only a new package directory. There is deliberately
no Apply, restart, tunnel, credential, scheduler, or production-file mutation mode.
A package is not an independent management connection or a running-service snapshot.
#>
[CmdletBinding()]
param(
    [ValidateSet('Check', 'Stage')]
    [string]$Mode = 'Check',
    [string]$RepositoryRoot = (Split-Path $PSScriptRoot -Parent),
    [string]$ManifestPath = '',
    [string]$OutputDirectory = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Bind built-in commands to this engine, even when the inherited PSModulePath lists another edition.
Import-Module ([IO.Path]::Combine($PSHOME, 'Modules', 'Microsoft.PowerShell.Utility', 'Microsoft.PowerShell.Utility.psd1')) -Force

function Stop-RecoveryPreparation {
    param([string]$Code, [string]$Detail)
    throw ("RecoveryPreparation[" + $Code + "]: " + $Detail)
}

function Get-RecoveryHash {
    param([byte[]]$Bytes)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($algorithm.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}

function Assert-RecoveryPathChain {
    param([string]$Path)
    $cursor = [IO.Path]::GetFullPath($Path)
    while ($cursor) {
        $attributes = [IO.File]::GetAttributes($cursor)
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Stop-RecoveryPreparation 'reparse_point' 'A source, backup, or output ancestor is a reparse point.'
        }
        $parent = [IO.Directory]::GetParent($cursor)
        if ($null -eq $parent) { break }
        $cursor = $parent.FullName
    }
}

function ConvertTo-RecoveryRelativePath {
    param($Value)
    if ($Value -isnot [string] -or -not $Value -or $Value -ne $Value.Trim()) {
        Stop-RecoveryPreparation 'unsafe_relative_path' 'A manifest path is empty or not a plain relative path.'
    }
    $normal = $Value.Replace('\', '/')
    if ([IO.Path]::IsPathRooted($Value) -or $normal.StartsWith('/') -or $normal -match '[\x00-\x1f\x7f:"<>|?*]') {
        Stop-RecoveryPreparation 'unsafe_relative_path' 'Absolute, device, stream, wildcard, and control-character paths are not accepted.'
    }
    foreach ($part in $normal.Split('/')) {
        if (-not $part -or $part -in @('.', '..') -or $part -ne $part.Trim() -or $part.EndsWith('.') -or
            $part -match '^(?i:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)') {
            Stop-RecoveryPreparation 'unsafe_relative_path' 'A manifest path contains an ambiguous or reserved component.'
        }
    }
    return $normal
}

function Get-RecoveryScopedPath {
    param([string]$Root, [string]$Relative)
    $full = [IO.Path]::GetFullPath([IO.Path]::Combine($Root, $Relative.Replace('/', [IO.Path]::DirectorySeparatorChar)))
    $prefix = $Root.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-RecoveryPreparation 'outside_repository' 'A manifest path escapes the repository.'
    }
    return $full
}

function ConvertTo-RecoveryLocalAbsolutePath {
    param([string]$Value)
    if (-not $Value -or $Value -notmatch '^[a-zA-Z]:[\\/]' -or $Value -match '[\x00-\x1f\x7f]' -or
        $Value.StartsWith('\\') -or $Value.StartsWith('//')) {
        Stop-RecoveryPreparation 'unsafe_absolute_path' 'Use an absolute local drive path, without device or UNC prefixes.'
    }
    $full = [IO.Path]::GetFullPath($Value)
    if ($full.Length -le [IO.Path]::GetPathRoot($full).Length) {
        Stop-RecoveryPreparation 'unsafe_absolute_path' 'A drive root cannot be used as a repository or output directory.'
    }
    $relative = $full.Substring([IO.Path]::GetPathRoot($full).Length)
    [void](ConvertTo-RecoveryRelativePath $relative)
    return $full.TrimEnd([char[]]@('\', '/'))
}

function Read-RecoveryBytes {
    param([string]$Path)
    Assert-RecoveryPathChain $Path
    $attributes = [IO.File]::GetAttributes($Path)
    if (($attributes -band [IO.FileAttributes]::Directory) -ne 0) {
        Stop-RecoveryPreparation 'not_a_file' 'A manifest entry must name a regular file.'
    }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ($stream.Length -gt 33554432) { Stop-RecoveryPreparation 'file_size_limit' 'A source file exceeds the 32 MiB material limit.' }
        $memory = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($memory)
            $bytes = $memory.ToArray()
        } finally { $memory.Dispose() }
        Assert-RecoveryPathChain $Path
        return ,$bytes
    } finally { $stream.Dispose() }
}

function Get-RecoveryProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object -or $null -eq $Object.PSObject.Properties[$Name]) {
        Stop-RecoveryPreparation 'manifest_schema' ("Required manifest field is missing: " + $Name)
    }
    return ,$Object.$Name
}

function Get-RecoveryExpectedHash {
    param($Value)
    if ($Value -isnot [string] -or $Value -notmatch '^[0-9a-fA-F]{64}$') {
        Stop-RecoveryPreparation 'manifest_hash_format' 'Manifest SHA256 values must have 64 hexadecimal characters.'
    }
    return $Value.ToLowerInvariant()
}

function Assert-RecoveryNewOutput {
    param([string]$Path)
    $parent = [IO.Directory]::GetParent($Path)
    if ($null -eq $parent -or -not [IO.Directory]::Exists($parent.FullName)) {
        Stop-RecoveryPreparation 'output_parent_missing' 'The output parent must already exist.'
    }
    Assert-RecoveryPathChain $parent.FullName
    foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($parent.FullName)) {
        if ([string]::Equals([IO.Path]::GetFullPath($entry), $Path, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-RecoveryPreparation 'output_exists' 'Stage requires a new output directory and never overwrites one.'
        }
    }
}

$repo = ConvertTo-RecoveryLocalAbsolutePath $RepositoryRoot
if (-not [IO.Directory]::Exists($repo)) { Stop-RecoveryPreparation 'repository_missing' 'The repository directory does not exist.' }
Assert-RecoveryPathChain $repo

if (-not $ManifestPath) {
    $ManifestPath = '.scratch/public-mcp-tunnel-auth-unattended/implementation-manifest.json'
}
if ([IO.Path]::IsPathRooted($ManifestPath)) {
    $manifestFull = ConvertTo-RecoveryLocalAbsolutePath $ManifestPath
    $prefix = $repo + [IO.Path]::DirectorySeparatorChar
    if (-not $manifestFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-RecoveryPreparation 'outside_repository' 'The manifest must be inside the selected repository.'
    }
} else {
    $manifestFull = Get-RecoveryScopedPath $repo (ConvertTo-RecoveryRelativePath $ManifestPath)
}

$target = ''
if ($Mode -eq 'Check' -and $OutputDirectory) {
    Stop-RecoveryPreparation 'output_requires_stage' 'OutputDirectory is only accepted with Mode Stage.'
}
if ($Mode -eq 'Stage') {
    if (-not $OutputDirectory) { Stop-RecoveryPreparation 'output_required' 'Mode Stage requires an explicit OutputDirectory.' }
    $target = ConvertTo-RecoveryLocalAbsolutePath $OutputDirectory
    Assert-RecoveryNewOutput $target
}

[byte[]]$manifestBytes = Read-RecoveryBytes $manifestFull
$manifestHash = Get-RecoveryHash $manifestBytes
try { $manifest = ([Text.UTF8Encoding]::new($false, $true)).GetString($manifestBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json }
catch { Stop-RecoveryPreparation 'manifest_json' 'The manifest must contain valid UTF-8 JSON.' }
$taskId = Get-RecoveryProperty $manifest 'task_id'
if ($taskId -isnot [string] -or $taskId -notmatch '^tsk_[0-9a-fA-F]{16,64}$') {
    Stop-RecoveryPreparation 'manifest_schema' 'The manifest task_id is not a task identifier.'
}
$declaredRepo = ConvertTo-RecoveryLocalAbsolutePath ([string](Get-RecoveryProperty $manifest 'repository'))
if (-not [string]::Equals($declaredRepo, $repo, [StringComparison]::OrdinalIgnoreCase)) {
    Stop-RecoveryPreparation 'repository_mismatch' 'The manifest belongs to another repository.'
}
$entries = Get-RecoveryProperty $manifest 'files'
if ($entries -isnot [array] -or $entries.Count -lt 1 -or $entries.Count -gt 512) {
    Stop-RecoveryPreparation 'manifest_schema' 'files must be an array containing 1 to 512 entries.'
}

$sourceSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$backupSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$records = [Collections.ArrayList]::new()
$allowedExtensions = @('.ps1', '.psm1', '.psd1', '.py', '.ts', '.tsx', '.js', '.jsx', '.cjs', '.mjs', '.md', '.css', '.scss', '.html', '.htm', '.cs')
$initialBackupPrefix = '.scratch/public-mcp-tunnel-auth-unattended/implementation-backup/'
foreach ($entry in $entries) {
    $relative = ConvertTo-RecoveryRelativePath (Get-RecoveryProperty $entry 'path')
    if (-not $sourceSet.Add($relative)) {
        Stop-RecoveryPreparation 'duplicate_source_path' 'Source paths must be unique, including case-insensitive aliases.'
    }
    $extension = [IO.Path]::GetExtension($relative).ToLowerInvariant()
    if ($extension -notin $allowedExtensions -or $relative -match '^(?i:data|engine-data|workspace|tunnel|\.git|\.ssh|\.codex|\.scratch)(/|$)') {
        Stop-RecoveryPreparation 'not_source_material' 'Runtime data, credentials, binaries, and unsupported file types are not source recovery materials.'
    }
    $kind = Get-RecoveryProperty $entry 'kind'
    if ($kind -notin @('modified', 'added_in_this_task')) {
        Stop-RecoveryPreparation 'manifest_schema' 'Only modified and added_in_this_task entries are supported.'
    }
    $row = [pscustomobject]@{
        Path = $relative
        FullPath = (Get-RecoveryScopedPath $repo $relative)
        Kind = $kind
        AfterHash = (Get-RecoveryExpectedHash (Get-RecoveryProperty $entry 'after_sha256'))
        Backup = ''
        BackupFullPath = ''
        BeforeHash = ''
        CurrentBytes = $null
        BeforeBytes = $null
    }
    if ($kind -eq 'modified') {
        $row.Backup = ConvertTo-RecoveryRelativePath (Get-RecoveryProperty $entry 'backup')
        if (-not $backupSet.Add($row.Backup)) {
            Stop-RecoveryPreparation 'duplicate_backup_path' 'Backup paths must be unique, including case-insensitive aliases.'
        }
        if (-not $row.Backup.StartsWith($initialBackupPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-RecoveryPreparation 'backup_outside_initial_root' 'A backup must be inside this task''s controlled implementation-backup directory.'
        }
        $backupExtension = [IO.Path]::GetExtension($row.Backup).ToLowerInvariant()
        if ($backupExtension -notin $allowedExtensions -or $backupExtension -ne $extension) {
            Stop-RecoveryPreparation 'backup_not_source_material' 'A backup must have the same supported source extension as its target.'
        }
        $row.BackupFullPath = Get-RecoveryScopedPath $repo $row.Backup
        $row.BeforeHash = Get-RecoveryExpectedHash (Get-RecoveryProperty $entry 'before_sha256')
    }
    [void]$records.Add($row)
}
foreach ($row in $records) {
    if ($row.Backup -and $sourceSet.Contains($row.Backup)) {
        Stop-RecoveryPreparation 'backup_source_overlap' 'A backup must not alias a current source file.'
    }
}

[long]$totalBytes = $manifestBytes.Length
foreach ($row in $records) {
    $row.CurrentBytes = Read-RecoveryBytes $row.FullPath
    if ((Get-RecoveryHash $row.CurrentBytes) -ne $row.AfterHash) {
        Stop-RecoveryPreparation 'current_hash_mismatch' ("Current source changed since the manifest: " + $row.Path)
    }
    $totalBytes += $row.CurrentBytes.Length
    if ($row.Kind -eq 'modified') {
        $row.BeforeBytes = Read-RecoveryBytes $row.BackupFullPath
        if ((Get-RecoveryHash $row.BeforeBytes) -ne $row.BeforeHash) {
            Stop-RecoveryPreparation 'backup_hash_mismatch' ("The initial backup failed its hash check: " + $row.Path)
        }
        $totalBytes += $row.BeforeBytes.Length
    }
    if ($totalBytes -gt 134217728) {
        Stop-RecoveryPreparation 'package_size_limit' 'Recovery materials exceed the 128 MiB package limit.'
    }
}

$planFiles = @($records | ForEach-Object {
    [pscustomobject]@{
        path = $_.Path
        kind = $_.Kind
        current_sha256 = $_.AfterHash
        current_snapshot = ('current/' + $_.Path)
        before_sha256 = $(if ($_.Kind -eq 'modified') { $_.BeforeHash } else { $null })
        before_snapshot = $(if ($_.Kind -eq 'modified') { 'before/' + $_.Path } else { $null })
        manual_action = $(if ($_.Kind -eq 'modified') { 'Preserve later edits, then restore the verified before snapshot only from an independent management entry.' } else { 'After preserving later edits, archive this task-added file; no previous file exists.' })
    }
})
$plan = [pscustomobject]@{
    schema_version = 1
    task_id = $taskId
    prepared_utc = [DateTime]::UtcNow.ToString('o')
    repository = $repo
    source_manifest_sha256 = $manifestHash
    material_scope = 'Manifest-selected source files and their exact initial backups only.'
    independent_management_entry_established = $false
    production_actions_performed = $false
    apply_supported = $false
    excludes = @('active binaries and UI assets', 'settings and credentials', 'authorization/revocation stores', 'running process memory and service state')
    files = $planFiles
}

if ($Mode -eq 'Stage') {
    Assert-RecoveryNewOutput $target
    $temporary = [IO.Path]::Combine(([IO.Directory]::GetParent($target)).FullName, ('.recovery-stage-' + [Guid]::NewGuid().ToString('N')))
    $temporaryOwned = $false
    try {
        Assert-RecoveryNewOutput $temporary
        [void][IO.Directory]::CreateDirectory($temporary)
        $temporaryOwned = $true
        foreach ($row in $records) {
            $current = [IO.Path]::Combine($temporary, 'current', $row.Path.Replace('/', [IO.Path]::DirectorySeparatorChar))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($current))
            [IO.File]::WriteAllBytes($current, $row.CurrentBytes)
            if ((Get-RecoveryHash (Read-RecoveryBytes $current)) -ne $row.AfterHash) { Stop-RecoveryPreparation 'staged_hash_mismatch' 'A current snapshot failed verification after copying.' }
            if ($row.Kind -eq 'modified') {
                $before = [IO.Path]::Combine($temporary, 'before', $row.Path.Replace('/', [IO.Path]::DirectorySeparatorChar))
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($before))
                [IO.File]::WriteAllBytes($before, $row.BeforeBytes)
                if ((Get-RecoveryHash (Read-RecoveryBytes $before)) -ne $row.BeforeHash) { Stop-RecoveryPreparation 'staged_hash_mismatch' 'An initial snapshot failed verification after copying.' }
            }
        }
        [IO.File]::WriteAllBytes([IO.Path]::Combine($temporary, 'input-manifest.json'), $manifestBytes)
        [IO.File]::WriteAllText([IO.Path]::Combine($temporary, 'recovery-plan.json'), ($plan | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
        $instructions = @'
# Source recovery materials — manual use only

This directory contains exact source snapshots selected by input-manifest.json.
It is not a runnable release, a full-machine backup, or an independent management connection.
This preparer has no Apply mode and has not changed any original source or service.

Before any recovery:
1. Establish and verify a local console or another management route that does not use the gateway being replaced.
2. Keep the current instance and its settings, credential, grant and revocation data available. This package does not include those data.
3. Compare every current source file with recovery-plan.json again. Preserve and merge any later edits before proceeding.
4. Only with a verified independent entry, restore modified files from before/ as a coherent source set. For task-added files, preserve then archive them; there is no previous file to restore.
5. Do not expose old automatic OAuth approval or legacy trust exceptions to a public entry. Do not restore revoked access by replacing authorization records.
6. Use an isolated candidate to verify the chosen source set. Perform service changes only under a separate reviewed switch/recovery procedure.
7. Preserve task issues, evidence, manifests and both generations of source snapshots. Never use git reset --hard or git clean for this recovery.

No service has been started or stopped, no tunnel has been changed, and no timed rollback has been registered.
Package preparation does not complete real-platform acceptance or release/rollback rehearsal.
'@
        [IO.File]::WriteAllText([IO.Path]::Combine($temporary, 'RECOVERY-PLAN.md'), $instructions, [Text.UTF8Encoding]::new($false))
        foreach ($row in $records) {
            if ((Get-RecoveryHash (Read-RecoveryBytes $row.FullPath)) -ne $row.AfterHash) { Stop-RecoveryPreparation 'current_changed_during_stage' 'A source changed while preparing the package; no package was published.' }
            if ($row.Kind -eq 'modified' -and (Get-RecoveryHash (Read-RecoveryBytes $row.BackupFullPath)) -ne $row.BeforeHash) { Stop-RecoveryPreparation 'backup_changed_during_stage' 'A backup changed while preparing the package; no package was published.' }
        }
        if ((Get-RecoveryHash (Read-RecoveryBytes $manifestFull)) -ne $manifestHash) { Stop-RecoveryPreparation 'manifest_changed_during_stage' 'The manifest changed while preparing the package.' }
        Assert-RecoveryNewOutput $target
        Assert-RecoveryPathChain ([IO.Directory]::GetParent($target)).FullName
        [IO.Directory]::Move($temporary, $target)
        $temporaryOwned = $false
    } finally {
        if ($temporaryOwned -and [IO.Directory]::Exists($temporary)) {
            Assert-RecoveryPathChain $temporary
            [IO.Directory]::Delete($temporary, $true)
        }
    }
}

[pscustomobject]@{
    Ok = $true
    Mode = $Mode
    TaskId = $taskId
    FileCount = $records.Count
    ModifiedCount = @($records | Where-Object Kind -eq 'modified').Count
    AddedCount = @($records | Where-Object Kind -eq 'added_in_this_task').Count
    VerifiedBytes = $totalBytes
    ManifestSha256 = $manifestHash
    OutputDirectory = $(if ($Mode -eq 'Stage') { $target } else { '' })
    SourceWriteOperations = 0
    ProductionActionsPerformed = $false
    IndependentManagementEntryEstablished = $false
}
