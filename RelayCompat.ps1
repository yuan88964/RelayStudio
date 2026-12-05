# RelayCompat.ps1 -- PowerShell 5.1 / 7 dual-engine compat helpers (ASCII only on purpose).
# Dot-source: . "$PSScriptRoot\RelayCompat.ps1"

if ($PSVersionTable.PSVersion.Major -le 5 -and $null -eq ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) {
    Add-Type -AssemblyName System.Web.Extensions
}
$script:RelayHasDateKind = ($PSVersionTable.PSVersion.Major -ge 6) -and ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind'))

function Invoke-DeserializeJsonRaw {
    param([AllowEmptyString()][AllowNull()][string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $null }
    if ($PSVersionTable.PSVersion.Major -le 5) {
        if ($null -eq ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) {
            Add-Type -AssemblyName System.Web.Extensions
        }
        $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $js.MaxJsonLength = [int]::MaxValue
        $js.RecursionLimit = 256
        return , ($js.DeserializeObject($Json))
    }
    $p = @{ AsHashtable = $true; NoEnumerate = $true; Depth = 256 }
    if ($script:RelayHasDateKind) { $p['DateKind'] = 'String' }
    return , (ConvertFrom-Json -InputObject $Json @p)
}

function ConvertTo-OrdinalTree {
    # Recursively normalise parser output into: OrderedDictionary (case-SENSITIVE, ordinal) / object[] / scalar
    param([AllowNull()]$Node)
    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Collections.IDictionary]) {
        $d = New-Object System.Collections.Specialized.OrderedDictionary ([StringComparer]::Ordinal)
        foreach ($k in @($Node.Keys)) { $d[[string]$k] = ConvertTo-OrdinalTree $Node[$k] }
        return , $d
    }
    if ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
        $list = New-Object 'System.Collections.Generic.List[object]'
        foreach ($i in $Node) { $list.Add((ConvertTo-OrdinalTree $i)) }
        return , $list.ToArray()
    }
    return $Node
}

function ConvertFrom-JsonSafe {
    <#
      Tolerant JSON parse that behaves the same in Windows PowerShell 5.1 and PowerShell 7:
      - keys differing only by case (profileId / ProfileId) are both kept (no exception)
      - no 2 MB / depth-2 style limits (MaxJsonLength = Int32.MaxValue)
      - top-level arrays stay arrays ('[]' -> empty object[], never $null)
      - ISO date strings stay strings where the engine allows it (5.1 always; 7.5+ via -DateKind String)
      Result: OrderedDictionary(ordinal) / object[] / scalar.  Read fields with Get-JsonField.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][AllowNull()][string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $null }
    $raw = Invoke-DeserializeJsonRaw -Json $Json
    return , (ConvertTo-OrdinalTree $raw)
}

function Get-JsonField {
    # Exact-case match first, then a case-insensitive fallback. Works on dictionaries and PSCustomObject.
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()]$Default = $null
    )
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($k in @($Object.Keys)) { if ([string]::Equals([string]$k, $Name, [StringComparison]::Ordinal)) { return , $Object[$k] } }
        foreach ($k in @($Object.Keys)) { if ([string]::Equals([string]$k, $Name, [StringComparison]::OrdinalIgnoreCase)) { return , $Object[$k] } }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return , $prop.Value }
    return $Default
}

function ConvertTo-JsonSafe {
    # Always pass -InputObject (no pipeline unwrapping), always an explicit -Depth, always -Compress.
    param([AllowNull()]$InputObject, [int]$Depth = 32)
    if ($null -eq $InputObject) { return 'null' }
    return (ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress)
}

function Resolve-FullPath {
    # .NET APIs resolve relative paths against [Environment]::CurrentDirectory, NOT PowerShell's $PWD.
    param([Parameter(Mandatory = $true)][string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Read-Utf8File {
    # BOM is detected and stripped if present; BOM-less files are read as UTF-8 (never the ANSI code page).
    param([Parameter(Mandatory = $true)][string]$Path)
    return [IO.File]::ReadAllText((Resolve-FullPath $Path), (New-Object System.Text.UTF8Encoding($false)))
}

function Write-Utf8File {
    # Default: UTF-8 WITHOUT BOM (JSON, data, .md). Use -Bom for .ps1/.psm1/.psd1 containing non-ASCII.
    param([Parameter(Mandatory = $true)][string]$Path, [AllowEmptyString()][string]$Text, [switch]$Bom)
    $enc = New-Object System.Text.UTF8Encoding($Bom.IsPresent)
    [IO.File]::WriteAllText((Resolve-FullPath $Path), $Text, $enc)
}

function ConvertTo-NativeArgument {
    # Quote one argument per the MSVC / CommandLineToArgvW rules (net4x has no ProcessStartInfo.ArgumentList).
    param([AllowEmptyString()][string]$Arg)
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($c in $Arg.ToCharArray()) {
        if ($c -eq [char]'\') { $bs++; continue }
        if ($c -eq [char]'"') { [void]$sb.Append([char]'\', (2 * $bs + 1)); [void]$sb.Append([char]'"'); $bs = 0; continue }
        if ($bs -gt 0) { [void]$sb.Append([char]'\', $bs); $bs = 0 }
        [void]$sb.Append($c)
    }
    if ($bs -gt 0) { [void]$sb.Append([char]'\', (2 * $bs)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-NativeCommand {
    <#
      Run an exe, capture stdout / stderr / exit code separately, never throw because of stderr text,
      independent of $ErrorActionPreference, console code page and PS 7.3 argument-passing changes.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$InputText = $null,
        [System.Text.Encoding]$Encoding = (New-Object System.Text.UTF8Encoding($false)),
        [int]$TimeoutMs = 60000,
        [string]$WorkingDirectory = $null
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($ArgumentList | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = $Encoding
    $psi.StandardErrorEncoding = $Encoding
    if ($WorkingDirectory) { $psi.WorkingDirectory = (Resolve-FullPath $WorkingDirectory) } else { $psi.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($InputText) {
        # net4x has no StandardInputEncoding: write raw bytes so the encoding is explicit
        $bytes = $Encoding.GetBytes($InputText)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.BaseStream.Flush()
    }
    $p.StandardInput.Close()
    $timedOut = -not $p.WaitForExit($TimeoutMs)
    if ($timedOut) { try { $p.Kill() } catch { } ; $p.WaitForExit() }
    $result = [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode })
        StdOut   = $outTask.Result
        StdErr   = $errTask.Result
        TimedOut = $timedOut
    }
    $p.Dispose()
    return $result
}

function Enable-Tls12 {
    # Only affects .NET Framework WebRequest stack (Invoke-WebRequest/RestMethod in 5.1, WebClient, HttpWebRequest).
    # SystemDefault (0) means "let the OS decide" (TLS 1.2/1.3 on Win10+) -> keep it; otherwise OR-in Tls12.
    $cur = [Net.ServicePointManager]::SecurityProtocol
    if ([int]$cur -ne 0) {
        [Net.ServicePointManager]::SecurityProtocol = $cur -bor [Net.SecurityProtocolType]::Tls12
    }
    return [Net.ServicePointManager]::SecurityProtocol
}

function ConvertTo-Array {
    # $null -> empty array; scalar -> 1-element array; array/list -> object[]. Call as: $a = ConvertTo-Array $x
    param([AllowNull()]$InputObject)
    # (note: @($null) would be a 1-element array holding $null, hence the explicit check)
    if ($null -eq $InputObject) { return , @() }
    return , @($InputObject)
}

function ConvertTo-PSObjectTree {
    <#
      Convert ConvertFrom-JsonSafe output (OrderedDictionary / object[] / scalar) into the same shape that
      plain ConvertFrom-Json produces (PSCustomObject / object[] / scalar), so existing callers that use
      $obj.Prop or $obj.PSObject.Properties keep working.
      Keys that differ only by case (profileId / ProfileId) are COLLAPSED into one property:
      the first key seen wins (PSCustomObject property names are case-insensitive anyway).
    #>
    param([AllowNull()]$Node)
    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Collections.IDictionary]) {
        $ordered = [ordered]@{}
        foreach ($k in @($Node.Keys)) {
            $key = [string]$k
            if (-not $ordered.Contains($key)) {
                $ordered[$key] = ConvertTo-PSObjectTree $Node[$k]
            }
        }
        return , ([pscustomobject]$ordered)
    }
    if ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
        $list = New-Object 'System.Collections.Generic.List[object]'
        foreach ($i in $Node) { $list.Add((ConvertTo-PSObjectTree $i)) }
        return , $list.ToArray()
    }
    return $Node
}

function ConvertFrom-JsonCompat {
    <#
      Drop-in replacement for "$text | ConvertFrom-Json" on EXTERNAL input (RPC, files, HTTP):
      never throws on case-duplicate keys, no size/depth limits, same result shape in 5.1 and 7
      (PSCustomObject / object[] / scalar; ISO date strings stay strings).
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][AllowNull()][string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $null }
    $raw = Invoke-DeserializeJsonRaw -Json $Json
    return , (ConvertTo-PSObjectTree $raw)
}
