param([Parameter(Mandatory=$true)][string]$Destination, [string]$PackageFile)
$ErrorActionPreference = 'Stop'
# Build-time SDK only. This package does not install the end user's Evergreen Runtime.
$metadata = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'webview2-sdk.lock.json') | ConvertFrom-Json
$files = @($metadata.files)
function Test-SdkContents([string]$Root) {
    foreach ($file in $files) {
        $path = Join-Path $Root $file.name
        if (-not [IO.File]::Exists($path) -or (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash -ne $file.sha256) { return $false }
    }
    return $true
}
if ((-not $PackageFile) -and (Test-SdkContents $Destination)) { return }
$stage = Join-Path ([IO.Path]::GetTempPath()) ('relaystudio-sdk-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stage)
try {
    if (-not $PackageFile) {
        $PackageFile = Join-Path $stage 'sdk.nupkg'
        Invoke-WebRequest -UseBasicParsing -Uri $metadata.source -OutFile $PackageFile -TimeoutSec 90
    }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $PackageFile).Hash -ne $metadata.sha256) { throw 'WebView2 SDK package SHA-256 mismatch.' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead((Get-Item -LiteralPath $PackageFile).FullName)
    try {
        foreach ($file in $files) {
            $entry = $zip.GetEntry($file.entry)
            if (-not $entry) { throw "Missing SDK entry: $($file.entry)" }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,(Join-Path $stage $file.name),$false)
        }
    } finally { $zip.Dispose() }
    if (-not (Test-SdkContents $stage)) { throw 'Extracted WebView2 SDK files failed verification.' }
    [void][IO.Directory]::CreateDirectory($Destination)
    foreach ($file in $files) { [IO.File]::Copy((Join-Path $stage $file.name),(Join-Path $Destination $file.name),$true) }
} finally {
    # Delete only the individually named files created in our fresh temporary directory.
    foreach ($leaf in (@('sdk.nupkg') + @($files | ForEach-Object { $_.name }))) {
        $tempFile = Join-Path $stage $leaf
        if ([IO.File]::Exists($tempFile)) { [IO.File]::Delete($tempFile) }
    }
    [IO.Directory]::Delete($stage,$false)
}
