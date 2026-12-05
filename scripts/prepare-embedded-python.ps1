<#
.SYNOPSIS
Prepare the pinned, isolated Windows x64 Python runtime without running application code.
.DESCRIPTION
Build-time tool. Destination must be absent or empty. With ArchiveFile, no download
is attempted; missing or incorrect archives fail. Without it, download once from
the locked python.org URL. All official files, including LICENSE.txt and ._pth,
are preserved unchanged. No installer, pip, registry, or PATH modification occurs.
#>
param(
    [Parameter(Mandatory=$true)][string]$Destination,
    [string]$ArchiveFile
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$metadata = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'python-runtime.lock.json') | ConvertFrom-Json
$destinationPath = [IO.Path]::GetFullPath($Destination)
$stage = Join-Path ([IO.Path]::GetTempPath()) ('embedded-python-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stage)
try {
    if ($ArchiveFile) {
        if (-not [IO.File]::Exists($ArchiveFile)) { throw 'Archive file not found.' }
        $archivePath = [IO.Path]::GetFullPath($ArchiveFile)
    } else {
        $archivePath = Join-Path $stage 'python-embed.zip'
        Invoke-WebRequest -UseBasicParsing -Uri $metadata.source -OutFile $archivePath -TimeoutSec 60
    }
    $hasher = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($archivePath)
    try { $archiveHash = [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $hasher.Dispose() }
    if ($archiveHash -ne $metadata.sha256) {
        throw 'Embedded Python archive SHA-256 mismatch.'
    }
    if ([IO.File]::Exists($destinationPath) -or
        ([IO.Directory]::Exists($destinationPath) -and
         [IO.Directory]::GetFileSystemEntries($destinationPath).Length -gt 0)) {
        throw 'Destination must be empty; existing runtime or unrelated files were not changed.'
    }
    $unpacked = Join-Path $stage 'runtime'
    [void][IO.Directory]::CreateDirectory($unpacked)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        foreach ($entry in $zip.Entries) {
            # The official embed ZIP is flat. Never accept rooted/nested paths.
            if ($entry.FullName -match '[/\\:]' -or $entry.FullName -in @('.', '..', '')) {
                throw 'Unexpected embedded Python archive entry.'
            }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $unpacked $entry.FullName), $false)
        }
    } finally { $zip.Dispose() }
    foreach ($name in $metadata.requiredFiles) {
        if (-not [IO.File]::Exists((Join-Path $unpacked $name))) { throw "Runtime file missing: $name" }
    }
    $parent = [IO.Path]::GetDirectoryName($destinationPath)
    [void][IO.Directory]::CreateDirectory($parent)
    if ([IO.Directory]::Exists($destinationPath)) { [IO.Directory]::Delete($destinationPath, $false) }
    # Directory.Move only supports a single volume. Copy from our fully verified
    # private stage; nothing is extracted directly into the requested destination.
    [void][IO.Directory]::CreateDirectory($destinationPath)
    foreach ($file in [IO.Directory]::GetFiles($unpacked)) {
        [IO.File]::Copy($file, (Join-Path $destinationPath ([IO.Path]::GetFileName($file))), $false)
    }
    [pscustomobject]@{ Version=$metadata.version; Source=$metadata.source; Sha256=$metadata.sha256; Destination=$destinationPath } | ConvertTo-Json
} finally {
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $resolvedStage = [IO.Path]::GetFullPath($stage)
    if (-not $resolvedStage.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing cleanup outside temporary directory.'
    }
    if ([IO.Directory]::Exists($resolvedStage)) { [IO.Directory]::Delete($resolvedStage, $true) }
}
