[CmdletBinding()]
param(
    [string]$DependencyDirectory = (Join-Path $PSScriptRoot '..\.scratch\windows-standalone-install\compiler-deps'),
    [switch]$Download,
    [switch]$VerifyOnly
)
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$lock = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'tunnel-dependencies.lock.json') -Raw | ConvertFrom-Json
function Assert-Hash([string]$Path, [string]$Expected) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Missing dependency: $Path" }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $Expected) { throw "SHA256 mismatch: $Path (expected $Expected; actual $actual)" }
}
foreach ($notice in $lock.noticeFiles) {
    Assert-Hash (Join-Path $repoRoot $notice.path) $notice.sha256
}
New-Item -ItemType Directory -Force -Path $DependencyDirectory | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
foreach ($dependency in $lock.dependencies) {
    $source = Join-Path $DependencyDirectory $dependency.fileName
    if ($Download -and -not (Test-Path -LiteralPath $source -PathType Leaf)) {
        $partial = "$source.download"
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $dependency.url -OutFile $partial -TimeoutSec 600
            Assert-Hash $partial $dependency.sha256
            Move-Item -LiteralPath $partial -Destination $source -Force
        } finally {
            if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
        }
    }
    Assert-Hash $source $dependency.sha256
    if ($VerifyOnly) { Write-Output "Verified source: $($dependency.name) $($dependency.version)"; continue }
    $target = Join-Path $repoRoot $dependency.installPath
    New-Item -ItemType Directory -Force -Path (Split-Path $target -Parent) | Out-Null
    if ($dependency.archiveEntry) {
        $archive = [IO.Compression.ZipFile]::OpenRead($source)
        try {
            $entry = $archive.GetEntry($dependency.archiveEntry)
            if ($null -eq $entry) { throw "Missing ZIP entry: $($dependency.archiveEntry)" }
            $buffer = New-Object IO.MemoryStream
            $stream = $entry.Open()
            try { $stream.CopyTo($buffer) } finally { $stream.Dispose() }
            $bytes = $buffer.ToArray()
            $buffer.Dispose()
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actual = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
            if ($actual -ne $dependency.binarySha256) { throw "Binary SHA256 mismatch: $($dependency.name)" }
            [IO.File]::WriteAllBytes($target, $bytes)
        } finally { $archive.Dispose() }
    } else {
        Copy-Item -LiteralPath $source -Destination $target -Force
    }
    Assert-Hash $target $dependency.binarySha256
    Write-Output "Prepared: $($dependency.installPath) ($($dependency.version)); binary not executed"
}
