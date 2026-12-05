Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security
. (Join-Path $PSScriptRoot 'RelayCompat.ps1')
# N1 / A12: make sure TLS 1.2 is available to HttpWebRequest (no-op when the host uses SystemDefault).
try { [void](Enable-Tls12) } catch { }

# ---------------- PS 5.1 / 7 dual-engine helpers (module-local) ----------------

function ConvertTo-InvariantDateTimeOffset {
    # Engine-neutral date reader: accepts DateTimeOffset / DateTime (pwsh 7 ConvertFrom-Json output) / ISO string
    # (5.1 output or ConvertFrom-JsonCompat). Zone-less values are treated as UTC. Returns $null when unparsable.
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Local) { return ([DateTimeOffset]$Value).ToUniversalTime() }
        return [DateTimeOffset]::new([DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc), [TimeSpan]::Zero)
    }
    $s = ([string]$Value).Trim()
    if (-not $s) { return $null }
    $dto = [DateTimeOffset]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([DateTimeOffset]::TryParse($s, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dto)) { return $dto }
    return $null
}

function ConvertTo-IsoDateText {
    # Engine-neutral "[string]$date": ISO strings pass through untouched; DateTime / DateTimeOffset become ISO-8601 UTC ('o').
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTimeOffset] -or $Value -is [DateTime]) {
        $dto = ConvertTo-InvariantDateTimeOffset $Value
        if ($null -ne $dto) { return $dto.UtcDateTime.ToString('o', [Globalization.CultureInfo]::InvariantCulture) }
    }
    return [string]$Value
}

function ConvertTo-StableJsonString {
    # Deterministic JSON string literal (same bytes in 5.1 and 7: only quote, backslash and control chars are escaped).
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $sb = New-Object System.Text.StringBuilder ($Text.Length + 2)
    [void]$sb.Append([char]'"')
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if ($ch -eq [char]'"') { [void]$sb.Append('\"') }
        elseif ($ch -eq [char]'\') { [void]$sb.Append('\\') }
        elseif ($code -eq 10) { [void]$sb.Append('\n') }
        elseif ($code -eq 13) { [void]$sb.Append('\r') }
        elseif ($code -eq 9) { [void]$sb.Append('\t') }
        elseif ($code -lt 32) { [void]$sb.Append('\u').Append($code.ToString('x4', [Globalization.CultureInfo]::InvariantCulture)) }
        else { [void]$sb.Append($ch) }
    }
    [void]$sb.Append([char]'"')
    return $sb.ToString()
}

function ConvertTo-CanonicalSignatureText {
    # A8: canonical, engine-independent text form of a settings tree (sorted keys, invariant numbers, ISO dates, explicit depth).
    param([AllowNull()]$Value, [int]$Depth = 0)
    if ($Depth -gt 32) { return '"<depth>"' }
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return (ConvertTo-StableJsonString $Value) }
    if ($Value -is [char]) { return (ConvertTo-StableJsonString ([string]$Value)) }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [DateTime] -or $Value -is [DateTimeOffset]) { return (ConvertTo-StableJsonString (ConvertTo-IsoDateText $Value)) }
    if ($Value -is [enum]) { return (ConvertTo-StableJsonString ([string]$Value)) }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64]) {
        return ([decimal]$Value).ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        # 5.1 (JavaScriptSerializer) yields decimal 5.0 where pwsh 7 yields double 5 -> normalise integral values first.
        $d = [double]$Value
        if (-not [double]::IsNaN($d) -and -not [double]::IsInfinity($d) -and [Math]::Floor($d) -eq $d -and [Math]::Abs($d) -lt 1e15) {
            return ([long]$d).ToString([Globalization.CultureInfo]::InvariantCulture)
        }
        return $d.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = [string[]]@(foreach ($k in $Value.Keys) { [string]$k })
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        $parts = foreach ($k in $keys) { (ConvertTo-StableJsonString $k) + ':' + (ConvertTo-CanonicalSignatureText $Value[$k] ($Depth + 1)) }
        return '{' + (@($parts) -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = foreach ($item in $Value) { ConvertTo-CanonicalSignatureText $item ($Depth + 1) }
        return '[' + (@($parts) -join ',') + ']'
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $props = @($Value.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' -or $_.MemberType -eq 'Property' })
        $names = [string[]]@(foreach ($p in $props) { [string]$p.Name })
        [Array]::Sort($names, [StringComparer]::Ordinal)
        $parts = foreach ($n in $names) { (ConvertTo-StableJsonString $n) + ':' + (ConvertTo-CanonicalSignatureText $Value.PSObject.Properties[$n].Value ($Depth + 1)) }
        return '{' + (@($parts) -join ',') + '}'
    }
    return (ConvertTo-StableJsonString ([string]$Value))
}

function Read-Utf8TailLines {
    # A5: UTF-8 replacement for "Get-Content -Tail N" (never uses the ANSI code page). Opens with ReadWrite|Delete sharing
    # because the writer (cmd redirection) may still hold the log open. Splits only on LF (0x0A never occurs inside a
    # UTF-8 multi-byte sequence), strips CR, ignores the empty segment after a trailing newline.
    param([Parameter(Mandatory = $true)][string]$Path, [int]$Count = 10)
    $full = Resolve-FullPath $Path
    if ($Count -le 0 -or -not [IO.File]::Exists($full)) { return @() }
    $fs = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $len = $fs.Length
        if ($len -le 0) { return @() }
        $chunk = 65536
        $start = $len
        $newlines = 0
        $buf = New-Object byte[] $chunk
        while ($start -gt 0 -and $newlines -le $Count) {
            $readSize = [int][Math]::Min([long]$chunk, $start)
            $start -= $readSize
            [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
            $got = 0
            while ($got -lt $readSize) { $n = $fs.Read($buf, $got, $readSize - $got); if ($n -le 0) { break }; $got += $n }
            for ($i = 0; $i -lt $got; $i++) { if ($buf[$i] -eq 10) { $newlines++ } }
        }
        $tailLen = [int]($len - $start)
        $bytes = New-Object byte[] $tailLen
        [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
        $got = 0
        while ($got -lt $tailLen) { $n = $fs.Read($bytes, $got, $tailLen - $got); if ($n -le 0) { break }; $got += $n }
    } finally { $fs.Dispose() }
    $offset = 0
    if ($start -eq 0 -and $got -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $offset = 3 }
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes, $offset, $got - $offset)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($seg in $text.Split([char]10)) { $lines.Add($seg.TrimEnd([char]13)) }
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }
    # when we did not reach the file start, the first segment may be a partial line -> drop it if we have more than enough
    if ($start -gt 0 -and $lines.Count -gt $Count) { $lines.RemoveAt(0) }
    $skip = [Math]::Max(0, $lines.Count - $Count)
    return ([string[]]@($lines.GetRange($skip, $lines.Count - $skip).ToArray()))
}

function Limit-Utf8LogFile {
    # A5: UTF-8 log rotation/trimming without BOM or ANSI code page corruption.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [long]$MaxBytes = 2097152,
        [int]$TailCount = 1000
    )
    $full = Resolve-FullPath $Path
    if (-not [IO.File]::Exists($full)) { return $false }
    $fi = [IO.FileInfo]::new($full)
    if ($fi.Length -le $MaxBytes) { return $false }
    $tailLines = @(Read-Utf8TailLines -Path $full -Count $TailCount)
    [IO.File]::WriteAllLines($full, [string[]]$tailLines, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

function Invoke-LocalHttpJson {
    # A20: loopback HTTP call with explicit UTF-8 on both directions (request body bytes + response bytes decoded as UTF-8),
    # independent of the server's charset header. Returns the parsed JSON (same shape Invoke-RestMethod produced) or $null
    # on transport / non-2xx / parse failure (callers already treated every failure as $null).
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$Method = 'GET',
        [hashtable]$Headers = @{},
        [string]$JsonBody = $null,
        [int]$TimeoutMs = 2000
    )
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create($Uri)
        $req.Method = $Method
        $req.Proxy = $null
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Accept = 'application/json'
        foreach ($hk in @($Headers.Keys)) { $req.Headers[[string]$hk] = [string]$Headers[$hk] }
        if ($null -ne $JsonBody -and $Method -ne 'GET') {
            $bodyBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($JsonBody)
            $req.ContentType = 'application/json; charset=utf-8'
            $req.ContentLength = $bodyBytes.Length
            $rs = $req.GetRequestStream()
            try { $rs.Write($bodyBytes, 0, $bodyBytes.Length) } finally { $rs.Dispose() }
        }
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        if ($code -lt 200 -or $code -ge 300) { return $null }
        $ms = New-Object IO.MemoryStream
        $st = $resp.GetResponseStream()
        try { $st.CopyTo($ms) } finally { $st.Dispose() }
        $text = (New-Object System.Text.UTF8Encoding($false)).GetString($ms.ToArray())
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return (ConvertFrom-JsonCompat -Json $text)
    } catch {
        return $null
    } finally {
        if ($resp) { try { $resp.Dispose() } catch { } }
    }
}

function New-ConnectionContext {
    param([string]$DataRoot = (Join-Path $PSScriptRoot 'data'), [string]$ReleaseRoot = (Split-Path $PSScriptRoot -Parent), [switch]$Isolated)
    [pscustomobject]@{
        DataRoot = [IO.Path]::GetFullPath($DataRoot)
        ReleaseRoot = [IO.Path]::GetFullPath($ReleaseRoot)
        SettingsPath = Join-Path $DataRoot 'settings.json'
        KeyPath = Join-Path $DataRoot 'openai-key.dpapi'
        TokenPath = Join-Path $DataRoot 'relay-token.dpapi'
        ProfilePath = Join-Path $DataRoot 'profiles\relay-tunnel.yaml'
        StatePath = Join-Path $DataRoot 'runtime.json'
        SessionAliasesPath = Join-Path $DataRoot 'session-aliases.json'
        ProfilesStorePath = Join-Path $DataRoot 'credential-profiles.json'
        TaskArchivesPath = Join-Path $DataRoot 'task-archives.json'
        WindowLayoutPath = Join-Path $DataRoot 'window-layout.json'
        TasksRoot = ''
        ShieldScriptPath = Join-Path $PSScriptRoot 'McpReadOnlyShield.py'
        LegacyKeyPath = if ($Isolated) { '' } else { Join-Path $ReleaseRoot 'openai-tunnel-key.dpapi' }
        LegacyProfilePath = if ($Isolated) { '' } else { Join-Path $ReleaseRoot 'tunnel\profiles\local-coding-agent.yaml' }
        Isolated = [bool]$Isolated
    }
}

function ConvertTo-TunnelId {
    param([string]$Text)
    $decoded = [Uri]::UnescapeDataString($Text.Trim())
    $found = [regex]::Matches($decoded, '(?<![A-Za-z0-9_])tunnel_(?:[a-z0-9]{4}_)?[a-z0-9]{32}(?![A-Za-z0-9_])')
    $ids = @($found | ForEach-Object Value | Select-Object -Unique)
    if ($ids.Count -ne 1) { throw '请粘贴完整的 tunnel_ 开头的隧道编号，或包含该编号的链接。普通隧道列表页不包含编号。' }
    return $ids[0]
}

function Get-DefaultConnectionSettings {
    param($Context)
    $relRoot = if ($Context -and $Context.PSObject.Properties['ReleaseRoot'] -and $Context.ReleaseRoot) { [string]$Context.ReleaseRoot } elseif ($PSScriptRoot) { Split-Path $PSScriptRoot -Parent } else { '' }
    $legProf = if ($Context -and $Context.PSObject.Properties['LegacyProfilePath'] -and $Context.LegacyProfilePath) { [string]$Context.LegacyProfilePath } else { '' }
    $root = if ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'bin\relaystudio-core.exe'))) {
        $PSScriptRoot
    } elseif ($relRoot -and (Test-Path -LiteralPath (Join-Path $relRoot 'bin\relaystudio-core.exe'))) {
        $relRoot
    } elseif ($PSScriptRoot) {
        $PSScriptRoot
    } else {
        Join-Path $env:LOCALAPPDATA 'RelayStudio'
    }
    $id = ''; $base = 'https://api.openai.com'
    if ($legProf -and (Test-Path -LiteralPath $legProf)) {
        $text = Read-Utf8File -Path $legProf
        if ($text -match 'tunnel_id:\s*"?([^"\s]+)') { $id = $Matches[1] }
        if ($text -match 'base_url:\s*"?([^"\s]+)') { $base = $Matches[1] }
    }
    $tunBin = if ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'bin\tunnel-client.exe'))) {
        Join-Path $PSScriptRoot 'bin\tunnel-client.exe'
    } elseif ($relRoot -and (Test-Path -LiteralPath (Join-Path $relRoot 'bin\tunnel-client.exe'))) {
        Join-Path $relRoot 'bin\tunnel-client.exe'
    } elseif ($relRoot) {
        Join-Path $relRoot 'tunnel\tunnel-client.exe'
    } else { '' }
    [pscustomobject]@{
        schema_version = 1; tunnel_id = $id; api_base_url = $base
        runtime_root = $root; tunnel_client = $tunBin
        health_port = 8789; credential_revision = 'legacy'
        readonly_shield = $true; shield_port = 8766
        core_port = 8765
        outbound_proxy = 'auto'
        acp_max_concurrent_prompts = 4
        acp_default_profile = 'codex'
        browser_enabled = $true
        startup_mode = 'tray'
        auto_archive_completed_mode = '3d'
    }
}

function Read-ConnectionSettings {
    param($Context)
    $defaultSettings = Get-DefaultConnectionSettings $Context
    $settings = Get-DefaultConnectionSettings $Context
    $setPath = if ($Context -and $Context.PSObject.Properties['SettingsPath'] -and $Context.SettingsPath) {
        [string]$Context.SettingsPath
    } elseif ($Context -and $Context.PSObject.Properties['DataRoot'] -and $Context.DataRoot) {
        Join-Path $Context.DataRoot 'settings.json'
    } else { '' }
    if ($setPath -and (Test-Path -LiteralPath $setPath)) {
        $saved = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $setPath)
        if (-not $saved -or -not $saved.PSObject.Properties['schema_version'] -or [int]$saved.schema_version -ne 1) { throw '配置版本不兼容，请保留现有文件并查看使用说明。' }
        foreach ($prop in $saved.PSObject.Properties) {
            if ($settings.PSObject.Properties.Name -contains $prop.Name) {
                $settings.($prop.Name) = $prop.Value
            } else {
                $settings | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
            }
        }
        if (-not $settings.runtime_root -or -not (Test-Path -LiteralPath $settings.runtime_root)) {
            $settings.runtime_root = $defaultSettings.runtime_root
        }
        if (-not $settings.tunnel_client -or -not (Test-Path -LiteralPath $settings.tunnel_client)) {
            $settings.tunnel_client = $defaultSettings.tunnel_client
        }
        if (-not $settings.api_base_url) {
            $settings.api_base_url = 'https://api.openai.com'
        }
    }
    return $settings
}

function Test-SavedOpenAIKey {
    param($Context)
    return ((Test-Path -LiteralPath $Context.KeyPath) -or ($Context.LegacyKeyPath -and (Test-Path -LiteralPath $Context.LegacyKeyPath)))
}

function Protect-ConnectionSecret {
    param([string]$Secret, [string]$Entropy = 'relaystudio.connection.v1')
    $bytes = [Text.Encoding]::UTF8.GetBytes($Secret)
    $entropyBytes = [Text.Encoding]::UTF8.GetBytes($Entropy)
    try {
        $cipher = [Security.Cryptography.ProtectedData]::Protect($bytes, $entropyBytes, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        return [Convert]::ToBase64String($cipher)
    } finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        [Array]::Clear($entropyBytes, 0, $entropyBytes.Length)
    }
}

function Read-ConnectionSecret {
    param([string]$Path, [string]$Entropy = 'relaystudio.connection.v1')
    $cipher = [Convert]::FromBase64String((Read-Utf8File -Path $Path).Trim())
    $entropyBytes = [Text.Encoding]::UTF8.GetBytes($Entropy)
    try {
        $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher, $entropyBytes, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        try { return [Text.Encoding]::UTF8.GetString($plain) } finally { [Array]::Clear($plain, 0, $plain.Length) }
    } finally {
        [Array]::Clear($entropyBytes, 0, $entropyBytes.Length)
    }
}

function Write-AtomicConnectionText {
    param([string]$Path, [string]$Text)
    $fullPath = Resolve-FullPath $Path
    [IO.Directory]::CreateDirectory((Split-Path $fullPath -Parent)) | Out-Null
    $temporary = $fullPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        Write-Utf8File -Path $temporary -Text $Text
        if (Test-Path -LiteralPath $fullPath) { [IO.File]::Replace($temporary, $fullPath, [System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temporary, $fullPath) }
    } finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force } }
}

function Save-ConnectionSettings {
    param($Context, $Settings, [string]$ApiKey = '', [string]$RelayToken = '', [scriptblock]$BeforeCommit)
    $Settings.tunnel_id = ConvertTo-TunnelId $Settings.tunnel_id
    $base = $null
    if (-not [Uri]::TryCreate($Settings.api_base_url, [UriKind]::Absolute, [ref]$base) -or $base.Scheme -ne 'https' -or $base.UserInfo -or $base.Query -or $base.Fragment) {
        throw 'OpenAI 服务地址须为完整的 HTTPS 地址，不能包含密钥、查询参数或登录信息。'
    }
    $Settings.api_base_url = $base.AbsoluteUri.TrimEnd('/')
    $Settings.runtime_root = [IO.Path]::GetFullPath($Settings.runtime_root.Trim())
    $Settings.tunnel_client = [IO.Path]::GetFullPath($Settings.tunnel_client.Trim())
    $ApiKey = $ApiKey.Trim(); $RelayToken = $RelayToken.Trim()
    if ($ApiKey -and ($ApiKey -match '^[a-z]+://' -or $ApiKey -match '\s' -or $ApiKey.Length -lt 12)) { throw 'API Key 栏请粘贴密钥本身，不是网页链接；密钥中不能有空格或换行。' }
    if ($RelayToken -match '^Bearer\s+(.+)$') { $RelayToken = $Matches[1] }
    if ($RelayToken -match '\s') { throw 'RelayStudio 访问令牌中不能有空格或换行。' }
    if (-not $ApiKey -and -not (Test-SavedOpenAIKey $Context)) { throw '请先粘贴 OpenAI API Key，再保存。' }
    $writes = [ordered]@{}
    if ($ApiKey) { $writes[$Context.KeyPath] = Protect-ConnectionSecret $ApiKey }
    if ($RelayToken) { $writes[$Context.TokenPath] = Protect-ConnectionSecret $RelayToken }
    if ($ApiKey -or $RelayToken) { $Settings.credential_revision = [Guid]::NewGuid().ToString('N') }
    $mergedSettings = [ordered]@{}
    if ($Context.SettingsPath -and (Test-Path -LiteralPath $Context.SettingsPath)) {
        try {
            $diskSaved = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $Context.SettingsPath)
            if ($null -ne $diskSaved) {
                foreach ($dp in $diskSaved.PSObject.Properties) {
                    $mergedSettings[$dp.Name] = $dp.Value
                }
            }
        } catch {}
    }
    foreach ($sp in $Settings.PSObject.Properties) {
        $mergedSettings[$sp.Name] = $sp.Value
    }
    foreach ($mk in @($mergedSettings.Keys)) {
        if (-not ($Settings.PSObject.Properties.Name -contains $mk)) {
            $Settings | Add-Member -NotePropertyName $mk -NotePropertyValue $mergedSettings[$mk] -Force
        }
    }
    $writes[$Context.SettingsPath] = ConvertTo-Json -InputObject ([pscustomobject]$mergedSettings) -Depth 32
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $lock = [IO.File]::Open((Join-Path $Context.DataRoot 'save.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $before = @{}; $committed = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($path in $writes.Keys) { $before[$path] = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllBytes($path) } else { $null } }
        if ($BeforeCommit) { & $BeforeCommit }
        foreach ($path in $writes.Keys) { Write-AtomicConnectionText $path $writes[$path]; $committed.Add($path) }
    } catch {
        foreach ($path in $committed) {
            if ($null -ne $before[$path]) { [IO.File]::WriteAllBytes($path, $before[$path]) }
            elseif (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
        throw
    } finally { $lock.Dispose() }
    if ($script:ConnectionProfilesCache) { $script:ConnectionProfilesCache.Clear() }
}

function Get-OfficialCoreEndpoint {
    param($Settings)
    $port = if ($Settings -and ($Settings.PSObject.Properties.Name -contains 'core_port') -and [int]$Settings.core_port -gt 0) { [int]$Settings.core_port } else { 8765 }
    $manifestPath = if ($Settings -and $Settings.runtime_root) { Join-Path $Settings.runtime_root 'runtime.json' } else { '' }
    $standaloneBin = if ($Settings -and $Settings.runtime_root) { Join-Path $Settings.runtime_root 'bin\relaystudio-core.exe' } else { '' }
    if ($manifestPath -and (Test-Path -LiteralPath $manifestPath)) {
        $manifest = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $manifestPath)
        if ($manifest.PSObject.Properties.Name -contains 'port' -and $manifest.port) { $port = [int]$manifest.port }
        $cpPath = Join-Path $Settings.runtime_root 'control-panel-settings.json'
        if (Test-Path -LiteralPath $cpPath) {
            $cp = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $cpPath)
            if ($cp.PSObject.Properties.Name -contains 'port' -and $cp.port) { $port = [int]$cp.port }
        }
    } elseif ($standaloneBin -and (Test-Path -LiteralPath $standaloneBin)) {
        # Standalone RelayStudio engine directory
    } elseif ($Settings -and $Settings.runtime_root -and (Test-Path -LiteralPath $Settings.runtime_root)) {
        # Valid RelayStudio directory
    } else {
        throw '找不到 RelayStudio 本地内核目录。请在高级设置中检查内核文件夹路径。'
    }
    if ($port -lt 1 -or $port -gt 65535) { throw '配置中的内核端口无效。' }
    return "http://127.0.0.1:$port/mcp"
}

function Get-LocalCoreEndpoint {
    param($Settings)
    return (Get-OfficialCoreEndpoint $Settings)
}

function Test-LocalTcpPortOpen {
    param([int]$Port)
    if ($Port -le 0) { return $false }
    try {
        foreach ($ep in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            if ($ep.Port -eq $Port) { return $true }
        }
        return $false
    } catch {
        return $true
    }
}

function Test-LocalUrlPortOpen {
    param([string]$Url)
    if (-not $Url) { return $false }
    $parsed = $null
    if ([Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsed)) {
        if ($parsed.Host -in @('127.0.0.1', 'localhost', '::1')) {
            return (Test-LocalTcpPortOpen -Port $parsed.Port)
        }
    }
    return $true
}

function ConvertTo-NormalizedProxyUrl {
    param([string]$RawProxy)
    if (-not $RawProxy) { return '' }
    $clean = $RawProxy.Trim()
    if (-not $clean -or $clean -match '^(?i)(auto|direct|none|off)$') { return '' }
    if ($clean -match '(?i)(?:https|http)=([^;,\s]+)') {
        $clean = $Matches[1].Trim()
    } elseif ($clean -match ';') {
        $clean = ($clean -split ';')[0].Trim()
    }
    if ($clean -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        $clean = "http://$clean"
    }
    return $clean
}

function Get-WindowsSystemProxyUrl {
    try {
        $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
        if (Test-Path -LiteralPath $regPath) {
            $props = Get-ItemProperty -LiteralPath $regPath -Name ProxyEnable, ProxyServer -ErrorAction SilentlyContinue
            if ($props -and [int]$props.ProxyEnable -eq 1 -and $props.ProxyServer) {
                return (ConvertTo-NormalizedProxyUrl ([string]$props.ProxyServer))
            }
        }
    } catch { }
    return ''
}

$script:OutboundProxyFallbackPortsOverride = $null

function Set-OutboundProxyFallbackPortsOverride {
    param([string[]]$CandidateUrls = $null)
    $script:OutboundProxyFallbackPortsOverride = $CandidateUrls
}

function Resolve-EffectiveOutboundProxyEnv {
    param(
        $Context = $null,
        $Settings = $null,
        [Alias('BaseEnv')]
        $BaseEnvironment = $null,
        [string]$ExplicitProxy = '',
        [string]$SystemProxyOverride = $null
    )
    $envMap = @{}
    $sourceEnv = if ($null -ne $BaseEnvironment) { $BaseEnvironment } else { [Environment]::GetEnvironmentVariables() }
    foreach ($k in $sourceEnv.Keys) {
        $envMap[[string]$k] = [string]$sourceEnv[$k]
    }
    $cfgMode = if ($ExplicitProxy) {
        $ExplicitProxy.Trim()
    } elseif ($Context -and $Context.PSObject.Properties['OutboundProxy'] -and $Context.OutboundProxy) {
        ([string]$Context.OutboundProxy).Trim()
    } elseif ($Settings -and $Settings.PSObject.Properties['outbound_proxy'] -and $Settings.outbound_proxy) {
        ([string]$Settings.outbound_proxy).Trim()
    } else {
        'auto'
    }

    $effectiveProxy = ''
    $hadCandidates = $false
    if ($cfgMode -match '^(?i)(direct|none|off)$') {
        $effectiveProxy = ''
        $modeVal = 'direct'
    } else {
        $candidates = New-Object 'System.Collections.Generic.List[string]'
        if ($cfgMode -and $cfgMode -notmatch '^(?i)auto$') {
            [void]$candidates.Add((ConvertTo-NormalizedProxyUrl $cfgMode))
        }
        $sysProxy = if ($PSBoundParameters.ContainsKey('SystemProxyOverride')) {
            ConvertTo-NormalizedProxyUrl $SystemProxyOverride
        } else {
            Get-WindowsSystemProxyUrl
        }
        if ($sysProxy) { [void]$candidates.Add($sysProxy) }
        foreach ($envKey in @('HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy')) {
            if ($envMap.ContainsKey($envKey) -and $envMap[$envKey]) {
                $normEnv = ConvertTo-NormalizedProxyUrl ([string]$envMap[$envKey])
                if ($normEnv) { [void]$candidates.Add($normEnv) }
            }
        }
        foreach ($cand in $candidates) {
            if (-not $cand) { continue }
            $hadCandidates = $true
            if (Test-LocalUrlPortOpen $cand) {
                $effectiveProxy = $cand
                break
            }
        }
        if (-not $effectiveProxy -and $cfgMode -match '^(?i)auto$' -and $null -eq $BaseEnvironment -and (-not $PSBoundParameters.ContainsKey('SystemProxyOverride')) -and (-not ($Context -and ($Context.Isolated -or ([string]$Context.DataRoot -match 'connection-test-'))))) {
            $fallbackPorts = if ($null -ne $script:OutboundProxyFallbackPortsOverride) {
                @($script:OutboundProxyFallbackPortsOverride)
            } else {
                @('http://127.0.0.1:7897', 'http://127.0.0.1:7898', 'http://127.0.0.1:7890')
            }
            foreach ($fbCand in $fallbackPorts) {
                if ($fbCand -and (Test-LocalUrlPortOpen $fbCand)) {
                    $effectiveProxy = $fbCand
                    break
                }
            }
        }
        $modeVal = if ($effectiveProxy) { 'proxy' } elseif ($hadCandidates) { 'direct_fallback' } else { 'direct' }
    }

    if ($effectiveProxy) {
        $envMap['HTTP_PROXY'] = $effectiveProxy
        $envMap['HTTPS_PROXY'] = $effectiveProxy
        $envMap['http_proxy'] = $effectiveProxy
        $envMap['https_proxy'] = $effectiveProxy
    } else {
        foreach ($deadKey in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
            $envMap[$deadKey] = ''
        }
    }

    $existingNoProxy = if ($envMap.ContainsKey('NO_PROXY') -and $envMap['NO_PROXY']) {
        [string]$envMap['NO_PROXY']
    } elseif ($envMap.ContainsKey('no_proxy') -and $envMap['no_proxy']) {
        [string]$envMap['no_proxy']
    } else { '' }
    $noProxyItems = New-Object 'System.Collections.Generic.List[string]'
    foreach ($item in (($existingNoProxy -split ',') + @('localhost', '127.0.0.1', '::1', '100.64.0.0/10', '100.*', '*.ts.net', '*.tailscale.com'))) {
        $trimmed = ([string]$item).Trim()
        if ($trimmed -and -not $noProxyItems.Contains($trimmed)) {
            [void]$noProxyItems.Add($trimmed)
        }
    }
    $mergedNoProxy = $noProxyItems -join ','
    $envMap['NO_PROXY'] = $mergedNoProxy
    $envMap['no_proxy'] = $mergedNoProxy

    return [pscustomobject]@{
        Mode           = $modeVal
        ProxyUrl       = $effectiveProxy
        EffectiveProxy = $effectiveProxy
        NoProxy        = $mergedNoProxy
        Env            = $envMap
        Environment    = $envMap
    }
}

function Get-StudioHubBaseUrl {
    param($Context, $Settings = $null)
    if (-not $Context) { return '' }
    if ($Context.PSObject.Properties['HubUrl'] -and $Context.HubUrl) {
        return ([string]$Context.HubUrl).TrimEnd('/')
    }
    if (-not $PSBoundParameters.ContainsKey('Settings') -and ($Context.Isolated -or ([string]$Context.DataRoot -match 'connection-test-'))) {
        return ''
    }
    $port = 8766
    if ($Settings -and ($Settings.PSObject.Properties.Name -contains 'shield_port') -and [int]$Settings.shield_port -gt 0) {
        $port = [int]$Settings.shield_port
    } elseif ($Context.PSObject.Properties['ShieldPort'] -and [int]$Context.ShieldPort -gt 0) {
        $port = [int]$Context.ShieldPort
    } else {
        $setPath = if ($Context.PSObject.Properties['SettingsPath'] -and $Context.SettingsPath) { [string]$Context.SettingsPath } elseif ($Context.DataRoot) { Join-Path $Context.DataRoot 'settings.json' } else { '' }
        if ($setPath -and (Test-Path -LiteralPath $setPath)) {
            try {
                $raw = Read-Utf8File -Path $setPath
                if ($raw -match '"shield_port"\s*:\s*(\d+)') {
                    $parsedPort = [int]$Matches[1]
                    if ($parsedPort -gt 0 -and $parsedPort -le 65535) { $port = $parsedPort }
                }
            } catch { }
        }
    }
    return "http://127.0.0.1:$port"
}

function Invoke-ConnectionProbe {
    param([string]$Url, [string]$Authorization = '', [switch]$HeadersOnly, [int]$TimeoutMs = 900)
    if (-not (Test-LocalUrlPortOpen $Url)) {
        return [pscustomobject]@{Status=0; Body=''}
    }
    $effTimeout = if ($TimeoutMs -gt 0) { $TimeoutMs } else { 900 }
    $request = [Net.HttpWebRequest]::Create($Url)
    $request.Proxy = $null
    $request.Timeout = $effTimeout; $request.ReadWriteTimeout = $effTimeout; $request.AllowAutoRedirect = $false
    if ($Authorization) { $request.Headers['Authorization'] = $Authorization }
    $response = $null
    try {
        try { $response = $request.GetResponse() }
        catch [Net.WebException] { if ($_.Exception.Response) { $response = $_.Exception.Response } else { return [pscustomobject]@{Status=0; Body=''} } }
        $body = ''
        if (-not $HeadersOnly) {
            $reader = New-Object IO.StreamReader($response.GetResponseStream(), (New-Object System.Text.UTF8Encoding($false)))
            try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
        return [pscustomobject]@{Status=[int]$response.StatusCode; Body=$body}
    } finally { if ($response) { $response.Dispose() } }
}

$script:cachedTunnelPidSig = ''
$script:cachedTunnelProcList = @()

function Get-RelatedTunnelProcesses {
    param($Context, $Settings)
    if ($Context.Isolated) { return @() }
    $fastProcs = @(Get-Process -Name 'tunnel-client' -ErrorAction SilentlyContinue)
    if ($fastProcs.Count -eq 0) {
        if (Test-Path -LiteralPath $Context.StatePath) {
            $healthPort = if ($Settings -and ($Settings.PSObject.Properties['health_port']) -and [int]$Settings.health_port -gt 0) { [int]$Settings.health_port } else { 8789 }
            $readyProbe = Invoke-ConnectionProbe "http://127.0.0.1:$healthPort/readyz"
            if ($readyProbe.Status -eq 200) {
                $st = try { ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $Context.StatePath) } catch { $null }
                $wPid = if ($st -and $st.PSObject.Properties['wrapper_pid']) { [int]$st.wrapper_pid } else { 99999 }
                return @([pscustomobject]@{Id=$wPid; Created=$null; Kind='Managed'; Path=$Settings.tunnel_client; CommandLine='--config'})
            }
        }
        $script:cachedTunnelPidSig = ''
        $script:cachedTunnelProcList = @()
        return @()
    }
    $pidSig = (($fastProcs | Select-Object -ExpandProperty Id | Sort-Object) -join ',') + '|' + $Context.ProfilePath
    if ($pidSig -eq $script:cachedTunnelPidSig -and $script:cachedTunnelProcList.Count -gt 0) {
        return $script:cachedTunnelProcList
    }
    $legacyDir = Join-Path $Context.ReleaseRoot 'tunnel\profiles'
    $allowed = @($Settings.tunnel_client, (Join-Path $Context.ReleaseRoot 'tunnel\tunnel-client.exe'))
    if (Test-Path -LiteralPath $Context.StatePath) {
        $state = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $Context.StatePath)
        if ($state.PSObject.Properties.Name -contains 'client_path') { $allowed += $state.client_path }
    }
    $profilePattern = '(?:^|\s)--config\s+(?:"' + [regex]::Escape($Context.ProfilePath) + '"|' + [regex]::Escape($Context.ProfilePath) + ')(?:\s|$)'
    $legacyPattern = '(?:^|\s)--profile-dir\s+(?:"' + [regex]::Escape($legacyDir) + '"|' + [regex]::Escape($legacyDir) + ')(?:\s|$)'
    $result = @(foreach ($proc in @(Get-CimInstance Win32_Process -Filter "Name='tunnel-client.exe'" -ErrorAction SilentlyContinue)) {
        if (-not $proc.ExecutablePath -or -not $proc.CommandLine) { continue }
        if ([IO.Path]::GetFullPath($proc.ExecutablePath) -notin $allowed) { continue }
        $kind = ''
        if ($proc.CommandLine -match $profilePattern) { $kind = 'Managed' }
        elseif ($proc.CommandLine -match $legacyPattern -and $proc.CommandLine -match '--profile\s+local-coding-agent\b') { $kind = 'Legacy' }
        if ($kind) { [pscustomobject]@{Id=[int]$proc.ProcessId; Created=$proc.CreationDate; Kind=$kind; Path=$proc.ExecutablePath; CommandLine=$proc.CommandLine} }
    })
    if ($result.Count -eq 0 -and (Test-Path -LiteralPath $Context.StatePath)) {
        $healthPort = if ($Settings -and ($Settings.PSObject.Properties['health_port']) -and [int]$Settings.health_port -gt 0) { [int]$Settings.health_port } else { 8789 }
        $readyProbe = Invoke-ConnectionProbe "http://127.0.0.1:$healthPort/readyz"
        if ($readyProbe.Status -eq 200) {
            $result = @([pscustomobject]@{Id=[int]$fastProcs[0].Id; Created=$null; Kind='Managed'; Path=$Settings.tunnel_client; CommandLine='--config'})
        }
    }
    $script:cachedTunnelPidSig = $pidSig
    $script:cachedTunnelProcList = @($result)
    return $script:cachedTunnelProcList
}

$script:CachedShieldPort = 0

function Get-EffectiveShieldPort {
    param($Context = $null, $Settings = $null)
    if ($Settings -and ($Settings.PSObject.Properties.Name -contains 'shield_port') -and [int]$Settings.shield_port -gt 0) {
        $script:CachedShieldPort = [int]$Settings.shield_port
        return $script:CachedShieldPort
    }
    if ($script:CachedShieldPort -gt 0) {
        return [int]$script:CachedShieldPort
    }
    if ($Context -and $Context.SettingsPath -and (Test-Path -LiteralPath $Context.SettingsPath)) {
        try {
            $raw = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $Context.SettingsPath)
            if ($raw -and ($raw.PSObject.Properties.Name -contains 'shield_port') -and [int]$raw.shield_port -gt 0) {
                $script:CachedShieldPort = [int]$raw.shield_port
                return $script:CachedShieldPort
            }
        } catch {}
    }
    return 8766
}

$script:ActivePrivateShieldMap = @{}

function New-PrivateTransportToken {
    $randBytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($randBytes)
        $b64 = [Convert]::ToBase64String($randBytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
        return ('rs_pt1_' + $b64)
    } finally {
        [Array]::Clear($randBytes, 0, $randBytes.Length)
        try { $rng.Dispose() } catch {}
    }
}

function Protect-PrivateTransportInMemory {
    param([string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return '' }
    return (Protect-ConnectionSecret -Secret $Token -Entropy 'relaystudio.private-transport.v1')
}

function Unprotect-PrivateTransportInMemory {
    param([string]$ProtectedToken)
    if ([string]::IsNullOrWhiteSpace($ProtectedToken)) { return '' }
    $cipher = [Convert]::FromBase64String($ProtectedToken.Trim())
    $entropyBytes = [Text.Encoding]::UTF8.GetBytes('relaystudio.private-transport.v1')
    try {
        $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher, $entropyBytes, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        try { return [Text.Encoding]::UTF8.GetString($plain) } finally { [Array]::Clear($plain, 0, $plain.Length) }
    } finally {
        [Array]::Clear($entropyBytes, 0, $entropyBytes.Length)
    }
}

function Select-FreeLoopbackPort {
    param([int[]]$ExcludePorts = @())
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            $picked = [int]$listener.LocalEndpoint.Port
        } finally {
            try { $listener.Stop() } catch {}
        }
        if ($picked -gt 0 -and ($ExcludePorts -notcontains $picked)) {
            return $picked
        }
    }
    throw '无法分配可用的本地回环私有端口。'
}

function Invoke-PrivateTransportProbe {
    param(
        [Parameter(Mandatory = $true)][int]$PrivatePort,
        [string]$Token = '',
        [int]$TimeoutMs = 1500
    )
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create("http://127.0.0.1:$PrivatePort/mcp")
        $req.Method = 'OPTIONS'
        $req.Proxy = $null
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        if ($Token) {
            $req.Headers['X-Relay-Private-Transport'] = $Token
        }
        $resp = $req.GetResponse()
        return [int]$resp.StatusCode
    } catch [Net.WebException] {
        if ($_.Exception.Response) {
            try { return [int]$_.Exception.Response.StatusCode } catch {}
        }
        return 0
    } catch {
        return 0
    } finally {
        if ($resp) { try { $resp.Dispose() } catch {} }
    }
}

function Test-PrivateShieldEndpointReady {
    param(
        [Parameter(Mandatory = $true)][int]$PrivatePort,
        [Parameter(Mandatory = $true)][string]$Token
    )
    if ($PrivatePort -le 0 -or [string]::IsNullOrWhiteSpace($Token)) { return $false }
    $authStatus = Invoke-PrivateTransportProbe -PrivatePort $PrivatePort -Token $Token
    if ($authStatus -ne 200 -and $authStatus -ne 204) { return $false }
    $unauthStatus = Invoke-PrivateTransportProbe -PrivatePort $PrivatePort -Token ''
    return ($unauthStatus -eq 401)
}

function Get-ProcessStartTicksSafe {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return 0L }
    try {
        $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($proc -and $proc.StartTime) {
            return [long]$proc.StartTime.ToUniversalTime().Ticks
        }
    } catch {}
    return 0L
}

function Stop-OwnedProcessByTicks {
    param(
        [int]$ProcessId,
        [long]$StartTicks
    )
    if ($ProcessId -le 0 -or $StartTicks -le 0) { return $false }
    try {
        $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if (-not $proc) { return $false }
        if ($proc.StartTime.ToUniversalTime().Ticks -ne $StartTicks) { return $false }
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Resolve-ShieldRuntimePaths {
    param($Context, $Settings = $null)
    $dataRoot = if ($Context -and $Context.DataRoot) { Resolve-FullPath $Context.DataRoot } else { '' }
    $tasksRoot = ''
    if ($Context -and ($Context.PSObject.Properties.Name -contains 'TasksRoot') -and $Context.TasksRoot) {
        $tasksRoot = Resolve-FullPath $Context.TasksRoot
    } elseif ($Context -and (-not $Context.Isolated) -and $Settings -and ($Settings.PSObject.Properties.Name -contains 'runtime_root') -and $Settings.runtime_root) {
        foreach ($cand in @(
            (Join-Path $Settings.runtime_root 'engine-data\tasks'),
            (Join-Path $Settings.runtime_root 'data\tasks'),
            $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'engine-data\tasks' } else { '' })
        )) {
            if ($cand -and (Test-Path -LiteralPath $cand)) { $tasksRoot = Resolve-FullPath $cand; break }
        }
        if (-not $tasksRoot) {
            $tasksRoot = Resolve-FullPath (Join-Path $Settings.runtime_root 'engine-data\tasks')
        }
    } elseif ($Context -and (-not $Context.Isolated) -and $PSScriptRoot) {
        $tasksRoot = Resolve-FullPath (Join-Path $PSScriptRoot 'engine-data\tasks')
    } elseif ($dataRoot) {
        $tasksRoot = Resolve-FullPath (Join-Path $dataRoot 'tasks')
    }

    $activityFile = if ($dataRoot) { Resolve-FullPath (Join-Path (Join-Path $dataRoot 'logs') 'shield-activity.json') } else { '' }
    $workspaceDir = ''
    if ($Settings -and ($Settings.PSObject.Properties.Name -contains 'runtime_root') -and $Settings.runtime_root) {
        $workspaceDir = Resolve-FullPath (Join-Path $Settings.runtime_root 'workspace')
    } elseif ($Context -and $Context.ReleaseRoot) {
        $workspaceDir = Resolve-FullPath (Join-Path $Context.ReleaseRoot 'workspace')
    } elseif ($PSScriptRoot) {
        $workspaceDir = Resolve-FullPath (Join-Path $PSScriptRoot 'workspace')
    }

    return [pscustomobject]@{
        DataRoot     = $dataRoot
        TasksRoot    = $tasksRoot
        ActivityFile = $activityFile
        WorkspaceDir = $workspaceDir
    }
}

function Get-PrivateShieldRegistryKey {
    param($Context)
    if ($Context -and $Context.DataRoot) { return ([string](Resolve-FullPath $Context.DataRoot)).ToLowerInvariant() }
    return '__default__'
}

function Assert-ConnectionTunnelReadyToStart {
    param(
        $Context,
        $Settings = $null,
        [switch]$IgnoreOwnedTunnelPort,
        [switch]$SkipCoreProbe
    )
    if ($Context.Isolated) { throw '隔离检查禁止启动真实连接。' }
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    [void](ConvertTo-TunnelId ([string]$Settings.tunnel_id))
    if (-not $Settings.tunnel_client -or -not (Test-Path -LiteralPath $Settings.tunnel_client)) {
        throw '找不到 OpenAI 连接程序。请检查高级设置中的程序位置。'
    }
    if (-not (Test-SavedOpenAIKey $Context)) {
        throw '尚未保存 OpenAI API Key。'
    }
    if ($Settings.readonly_shield) {
        if (-not $Context.ShieldScriptPath -or -not (Test-Path -LiteralPath $Context.ShieldScriptPath)) {
            throw '找不到本地桥接内核脚本。'
        }
        [void](Resolve-PythonExePath -Settings $Settings)
    }
    $related = @(Get-RelatedTunnelProcesses $Context $Settings)
    if (@($related | Where-Object Kind -eq 'Legacy').Count -gt 0) {
        throw '旧脚本的隧道仍在运行，目标是 8787。请先点击“断开”，再连接到本地内核。'
    }
    $ownedPids = @($related | ForEach-Object { [int]$_.Id })
    $portListeners = @(Get-NetTCPConnection -State Listen -LocalPort ([int]$Settings.health_port) -ErrorAction SilentlyContinue)
    foreach ($conn in $portListeners) {
        $pidVal = [int]$conn.OwningProcess
        if (-not $IgnoreOwnedTunnelPort -or ($ownedPids -notcontains $pidVal)) {
            throw "状态端口 $($Settings.health_port) 已被其他程序占用，请查看诊断。"
        }
    }
    if (-not $SkipCoreProbe) {
        $coreEndpoint = Get-OfficialCoreEndpoint $Settings
        $health = Invoke-ConnectionProbe ($coreEndpoint -replace '/mcp$', '/healthz')
        if ($health.Status -ne 200 -or $health.Body -notmatch '"ok"\s*:\s*true') {
            [void](Start-OfficialCoreIfNeeded $Context $Settings)
            $health = Invoke-ConnectionProbe ($coreEndpoint -replace '/mcp$', '/healthz')
        }
        if ($health.Status -ne 200 -or $health.Body -notmatch '"ok"\s*:\s*true') {
            $diagTail = if ($script:LastCoreStartError) { "（底层日志：$($script:LastCoreStartError)）" } else { '' }
            throw ('本地 RelayStudio 内核尚未准备好。请点击配置面板中的“重启内核”，再重新连接。' + $diagTail)
        }
    }
}

function Get-EffectiveTunnelEndpoint {
    param($Settings, [string]$CoreEndpoint, [int]$PrivateShieldPort = 0)
    $useShield = ($Settings.PSObject.Properties.Name -contains 'readonly_shield') -and [bool]$Settings.readonly_shield
    if ($useShield -and $PrivateShieldPort -gt 0) { return "http://127.0.0.1:$PrivateShieldPort/mcp" }
    $shieldPort = Get-EffectiveShieldPort -Settings $Settings
    if ($useShield) { return "http://127.0.0.1:$shieldPort/mcp" }
    return $CoreEndpoint
}

function Get-RelatedShieldProcesses {
    param($Context, $Settings = $null)
    if ($Context.Isolated) { return @() }
    $shieldPort = Get-EffectiveShieldPort -Context $Context -Settings $Settings
    $scriptPattern = [regex]::Escape($Context.ShieldScriptPath)
    $tagPattern = '--profile-tag\s+(?:"' + [regex]::Escape($Context.ProfilePath) + '"|' + [regex]::Escape($Context.ProfilePath) + ')(?:\s|$)'
    $portPattern = '--listen-port\s+' + $shieldPort + '(?:\s|$)'
    $portPids = @(Get-NetTCPConnection -State Listen -LocalPort $shieldPort -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)
    $result = foreach ($proc in @(Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue)) {
        if (-not $proc.CommandLine) { continue }
        if ($proc.CommandLine -match $scriptPattern -and ($proc.CommandLine -match $tagPattern -or $proc.CommandLine -match $portPattern -or ($portPids -contains [int]$proc.ProcessId))) {
            [pscustomobject]@{Id=[int]$proc.ProcessId; Created=$proc.CreationDate; Path=$proc.ExecutablePath; CommandLine=$proc.CommandLine}
        }
    }
    return @($result)
}

function Stop-ReadOnlyShield {
    param($Context, $Settings = $null)
    $count = 0
    if ($Context) {
        $regKey = Get-PrivateShieldRegistryKey $Context
        if ($script:ActivePrivateShieldMap.ContainsKey($regKey)) {
            [void]$script:ActivePrivateShieldMap.Remove($regKey)
        }
    }
    foreach ($proc in @(Get-RelatedShieldProcesses -Context $Context -Settings $Settings)) {
        $current = Get-CimInstance Win32_Process -Filter "ProcessId=$($proc.Id)" -ErrorAction SilentlyContinue
        if ($current -and $current.CreationDate -eq $proc.Created -and $current.CommandLine -eq $proc.CommandLine) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; $count++
        }
    }
    if ($count -gt 0 -and (-not $Context.Isolated)) {
        $shieldPort = Get-EffectiveShieldPort -Context $Context -Settings $Settings
        for ($w = 0; $w -lt 10; $w++) {
            if (-not (Get-NetTCPConnection -State Listen -LocalPort $shieldPort -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 100
        }
    }
    return $count
}

function Start-InteractiveHiddenCmd {
    param(
        [string]$CommandLine,
        [string]$WorkingDirectory,
        $EnvironmentOverrides = $null
    )
    $cmdArgs = if ($CommandLine -match '^cmd(?:\.exe)?\s+(.*)$') { $matches[1] } else { "/d /s /c `"$CommandLine`"" }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = $cmdArgs
    if ($WorkingDirectory -and (Test-Path -LiteralPath $WorkingDirectory)) {
        $psi.WorkingDirectory = Resolve-FullPath $WorkingDirectory
    }
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $psi.UseShellExecute = $false
    if ($EnvironmentOverrides) {
        foreach ($k in $EnvironmentOverrides.Keys) {
            $valStr = [string]$EnvironmentOverrides[$k]
            if ($valStr -eq '') {
                [void]$psi.EnvironmentVariables.Remove([string]$k)
            } else {
                $psi.EnvironmentVariables[[string]$k] = $valStr
            }
        }
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not $proc) {
        return [pscustomobject]@{ ReturnValue = 1; ProcessId = 0 }
    }
    return [pscustomobject]@{ ReturnValue = 0; ProcessId = [int]$proc.Id }
}

function Test-IsUsablePythonBinary {
    param([string]$CandidatePath)
    if (-not $CandidatePath -or -not $CandidatePath.Trim()) { return $false }
    $clean = $CandidatePath.Trim()
    if ($clean -like '*\Microsoft\WindowsApps\*' -or $clean -like '*/Microsoft/WindowsApps/*') {
        return $false
    }
    try {
        $fi = [IO.FileInfo]::new($clean)
        if (-not $fi.Exists) { return $false }
        if ($fi.Length -le 0) { return $false }
        return $true
    } catch {
        return $false
    }
}

function Resolve-PythonExePath {
    param(
        $Settings = $null,
        [string[]]$CandidatePathsOverride = $null,
        [switch]$NoThrow
    )
    if ($null -ne $CandidatePathsOverride) {
        foreach ($cand in $CandidatePathsOverride) {
            if (Test-IsUsablePythonBinary $cand) {
                return [IO.Path]::GetFullPath($cand)
            }
        }
        if ($NoThrow) { return '' }
        throw '未检测到可用的 Python 3.11+ 环境（已跳过微软商店空壳别名），请先安装官方 Python 3.11+ 并勾选 Add to PATH。'
    }

    if ($Settings -and $Settings.PSObject.Properties['python_path'] -and $Settings.python_path) {
        $customPy = ([string]$Settings.python_path).Trim()
        if (Test-IsUsablePythonBinary $customPy) {
            return $customPy
        }
    }

    foreach ($cmdObj in @(Get-Command python.exe -All -ErrorAction SilentlyContinue)) {
        $src = if ($cmdObj.PSObject.Properties['Source'] -and $cmdObj.Source) { [string]$cmdObj.Source } elseif ($cmdObj.PSObject.Properties['Path'] -and $cmdObj.Path) { [string]$cmdObj.Path } else { '' }
        if (Test-IsUsablePythonBinary $src) {
            return $src
        }
    }

    $globPatterns = New-Object 'System.Collections.Generic.List[string]'
    if ($env:LOCALAPPDATA) {
        [void]$globPatterns.Add((Join-Path $env:LOCALAPPDATA 'Programs\Python\Python*\python.exe'))
    }
    if (${env:ProgramFiles}) {
        [void]$globPatterns.Add((Join-Path ${env:ProgramFiles} 'Python*\python.exe'))
    }
    if (${env:ProgramFiles(x86)}) {
        [void]$globPatterns.Add((Join-Path ${env:ProgramFiles(x86)} 'Python*\python.exe'))
    }
    [void]$globPatterns.Add('C:\Python*\python.exe')
    [void]$globPatterns.Add('D:\Python*\python.exe')

    foreach ($pat in $globPatterns) {
        $foundFiles = @(Get-ChildItem -Path $pat -File -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)
        foreach ($ff in $foundFiles) {
            if (Test-IsUsablePythonBinary $ff.FullName) {
                return $ff.FullName
            }
        }
    }

    foreach ($pyCmd in @(Get-Command py.exe -All -ErrorAction SilentlyContinue)) {
        $src = if ($pyCmd.PSObject.Properties['Source'] -and $pyCmd.Source) { [string]$pyCmd.Source } elseif ($pyCmd.PSObject.Properties['Path'] -and $pyCmd.Path) { [string]$pyCmd.Path } else { '' }
        if (Test-IsUsablePythonBinary $src) {
            return $src
        }
    }

    if ($NoThrow) { return '' }
    throw '未检测到可用的 Python 3.11+ 环境（已跳过微软商店空壳别名），请先安装官方 Python 3.11+ 并勾选 Add to PATH。'
}

function Get-PythonLauncherPath {
    param($Settings = $null)
    return (Resolve-PythonExePath -Settings $Settings -NoThrow)
}

function Start-ReadOnlyShield {
    param(
        $Context,
        $Settings,
        [string]$CoreEndpoint,
        [switch]$ForceRestart,
        [switch]$RequirePrivateTransport
    )
    if ($Context.Isolated) { throw '隔离检查禁止启动真实桥接内核。' }
    $shieldPort = Get-EffectiveShieldPort -Context $Context -Settings $Settings
    $shieldHealthUrl = "http://127.0.0.1:$shieldPort/shieldz"
    $paths = Resolve-ShieldRuntimePaths -Context $Context -Settings $Settings
    $regKey = Get-PrivateShieldRegistryKey $Context

    if (-not $ForceRestart) {
        $runawayThreadDetected = $false
        foreach ($sp in @(Get-RelatedShieldProcesses -Context $Context -Settings $Settings)) {
            $liveProc = Get-Process -Id $sp.Id -ErrorAction SilentlyContinue
            if ($liveProc -and $liveProc.Threads.Count -gt 150) {
                $runawayThreadDetected = $true
                break
            }
        }
        if (-not $runawayThreadDetected) {
            for ($strike = 0; $strike -lt 3; $strike++) {
                $existingProbe = Invoke-ConnectionProbe $shieldHealthUrl -TimeoutMs 2000
                if ($existingProbe.Status -eq 200 -and $existingProbe.Body -match '"ok"\s*:\s*true') {
                    $upstreamMatches = (-not $CoreEndpoint) -or ($existingProbe.Body -match [regex]::Escape($CoreEndpoint))
                    if ($upstreamMatches) {
                        if (-not $RequirePrivateTransport) {
                            return "http://127.0.0.1:$shieldPort/mcp"
                        }
                        $hasPrivate = ($existingProbe.Body -match '"private_transport"\s*:\s*true')
                        if ($hasPrivate -and $script:ActivePrivateShieldMap.ContainsKey($regKey)) {
                            $entry = $script:ActivePrivateShieldMap[$regKey]
                            $liveTicks = if ($entry.ShieldPid -gt 0) { Get-ProcessStartTicksSafe -ProcessId ([int]$entry.ShieldPid) } else { 0L }
                            if ($entry.PrivatePort -gt 0 -and $liveTicks -gt 0 -and $liveTicks -eq [long]$entry.ShieldStartTicks) {
                                $reusedToken = ''
                                try {
                                    $reusedToken = Unprotect-PrivateTransportInMemory -ProtectedToken ([string]$entry.ProtectedToken)
                                    if (Test-PrivateShieldEndpointReady -PrivatePort ([int]$entry.PrivatePort) -Token $reusedToken) {
                                        return "http://127.0.0.1:$($entry.PrivatePort)/mcp"
                                    }
                                } catch {
                                } finally {
                                    $reusedToken = $null
                                }
                            }
                        }
                    }
                    break
                }
                if ($strike -lt 2) { Start-Sleep -Milliseconds 300 }
            }
        }
    }

    Stop-ReadOnlyShield -Context $Context -Settings $Settings | Out-Null
    if (Get-NetTCPConnection -State Listen -LocalPort $shieldPort -ErrorAction SilentlyContinue) {
        throw "本地桥接内核端口 $shieldPort 已被其他程序占用，请检查或关闭冲突进程。"
    }

    $pythonExe = Resolve-PythonExePath -Settings $Settings
    $logs = Join-Path $paths.DataRoot 'logs'
    [IO.Directory]::CreateDirectory($paths.DataRoot) | Out-Null
    [IO.Directory]::CreateDirectory($logs) | Out-Null
    $out = Join-Path $logs 'shield.out.log'; $err = Join-Path $logs 'shield.err.log'
    foreach ($p in @($pythonExe, $Context.ShieldScriptPath, $CoreEndpoint, $Context.ProfilePath, $paths.DataRoot, $paths.TasksRoot, $paths.ActivityFile, $out, $err)) {
        if ($p -and ($p -match '["%\r\n]')) {
            throw '本地桥接内核启动路径包含不支持的字符。'
        }
    }

    $privatePort = 0
    $privateToken = ''
    $startedPid = 0
    $startedTicks = 0L
    $shieldEnv = @{}
    if ($paths.WorkspaceDir) { $shieldEnv['RELAYCORE_DEFAULT_DIR'] = $paths.WorkspaceDir }
    if ($env:RELAYSTUDIO_LOCAL_TOKEN -and ([string]$env:RELAYSTUDIO_LOCAL_TOKEN).Trim()) {
        $shieldEnv['RELAYSTUDIO_LOCAL_TOKEN'] = ([string]$env:RELAYSTUDIO_LOCAL_TOKEN).Trim()
    }

    try {
        $argParts = @(
            '"' + $pythonExe + '"',
            '"' + $Context.ShieldScriptPath + '"',
            '--listen-port', "$shieldPort",
            '--upstream-url', ('"' + $CoreEndpoint + '"'),
            '--profile-tag', ('"' + $Context.ProfilePath + '"'),
            '--data-root', ('"' + $paths.DataRoot + '"'),
            '--tasks-root', ('"' + $paths.TasksRoot + '"'),
            '--activity-file', ('"' + $paths.ActivityFile + '"')
        )
        if ($RequirePrivateTransport) {
            $excludedPorts = @($shieldPort, 8765, 8766)
            if ($Settings -and ($Settings.PSObject.Properties.Name -contains 'health_port') -and [int]$Settings.health_port -gt 0) {
                $excludedPorts += [int]$Settings.health_port
            }
            $privatePort = Select-FreeLoopbackPort -ExcludePorts $excludedPorts
            $privateToken = New-PrivateTransportToken
            $shieldEnv['RELAYSTUDIO_PRIVATE_MCP_TOKEN'] = $privateToken
            $argParts += @('--private-listen-port', "$privatePort", '--private-token-env', 'RELAYSTUDIO_PRIVATE_MCP_TOKEN')
        } else {
            $shieldEnv['RELAYSTUDIO_PRIVATE_MCP_TOKEN'] = ''
        }

        $command = 'cmd.exe /d /s /c "' + ($argParts -join ' ') + ' 1>"' + $out + '" 2>"' + $err + '""'
        $result = Start-InteractiveHiddenCmd -CommandLine $command -WorkingDirectory (Split-Path $Context.ShieldScriptPath -Parent) -EnvironmentOverrides $shieldEnv
        if ($result.ReturnValue -ne 0) { throw '无法启动本地桥接内核进程。' }

        for ($i = 0; $i -lt 25; $i++) {
            Start-Sleep -Milliseconds 150
            $probe = Invoke-ConnectionProbe $shieldHealthUrl
            if ($probe.Status -ne 200 -or $probe.Body -notmatch '"ok"\s*:\s*true') { continue }

            $relatedIds = @(Get-RelatedShieldProcesses -Context $Context -Settings $Settings | ForEach-Object { [int]$_.Id })
            $pubPid = 0
            $pubConn = @(Get-NetTCPConnection -State Listen -LocalPort $shieldPort -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($pubConn.Count -gt 0) { $pubPid = [int]$pubConn[0].OwningProcess }

            if (-not $RequirePrivateTransport) {
                return "http://127.0.0.1:$shieldPort/mcp"
            }

            if ($probe.Body -notmatch '"private_transport"\s*:\s*true') { continue }
            $privConn = @(Get-NetTCPConnection -State Listen -LocalPort $privatePort -ErrorAction SilentlyContinue | Select-Object -First 1)
            $privPid = if ($privConn.Count -gt 0) { [int]$privConn[0].OwningProcess } else { 0 }
            if ($pubPid -le 0 -or $privPid -ne $pubPid -or ($relatedIds -notcontains $pubPid)) { continue }

            $candidateTicks = Get-ProcessStartTicksSafe -ProcessId $pubPid
            if ($candidateTicks -le 0) { continue }
            $startedPid = $pubPid
            $startedTicks = $candidateTicks

            if (-not (Test-PrivateShieldEndpointReady -PrivatePort $privatePort -Token $privateToken)) {
                throw '本地桥接内核私有传输鉴权校验失败。'
            }

            $script:ActivePrivateShieldMap[$regKey] = [pscustomobject]@{
                PrivatePort      = [int]$privatePort
                ShieldPid        = [int]$startedPid
                ShieldStartTicks = [long]$startedTicks
                ProtectedToken   = (Protect-PrivateTransportInMemory -Token $privateToken)
            }
            return "http://127.0.0.1:$privatePort/mcp"
        }

        if ($startedPid -gt 0 -and $startedTicks -gt 0) {
            [void](Stop-OwnedProcessByTicks -ProcessId $startedPid -StartTicks $startedTicks)
        }
        Stop-ReadOnlyShield $Context $Settings | Out-Null
        if ($RequirePrivateTransport) {
            throw '本地桥接内核私有通道启动超时，请查看配置与诊断文件夹中的 shield.err.log。'
        }
        throw '本地桥接内核启动超时，请查看配置与诊断文件夹中的 shield.err.log。'
    } catch {
        if ($startedPid -gt 0 -and $startedTicks -gt 0) {
            [void](Stop-OwnedProcessByTicks -ProcessId $startedPid -StartTicks $startedTicks)
        }
        Stop-ReadOnlyShield $Context $Settings | Out-Null
        throw
    } finally {
        $privateToken = $null
        if ($shieldEnv) {
            $shieldEnv['RELAYSTUDIO_PRIVATE_MCP_TOKEN'] = $null
            $shieldEnv['RELAYSTUDIO_LOCAL_TOKEN'] = $null
        }
        $shieldEnv = $null
    }
}

function Get-ConnectionSignature {
    param($Settings, [string]$Endpoint)
    $canonical = (ConvertTo-CanonicalSignatureText -Value $Settings) + '|' + [string]$Endpoint
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($sha.ComputeHash((New-Object System.Text.UTF8Encoding($false)).GetBytes($canonical))) }
    finally { $sha.Dispose() }
}

function ConvertTo-YamlQuoted { param([string]$Text); return (ConvertTo-StableJsonString $Text) }

function New-TunnelProfileText {
    param($Settings, [string]$Endpoint)
    $base = ConvertTo-YamlQuoted $Settings.api_base_url
    $id = ConvertTo-YamlQuoted $Settings.tunnel_id
    $target = ConvertTo-YamlQuoted $Endpoint
    return @"
config_version: 1
control_plane:
  base_url: $base
  tunnel_id: $id
  api_key: "env:CONTROL_PLANE_API_KEY"
health:
  listen_addr: "127.0.0.1:$($Settings.health_port)"
admin_ui:
  open_browser: false
log:
  level: info
  format: json
mcp:
  server_urls:
    - channel: main
      url: $target
"@
}

function Normalize-SafeCliAgentId {
    param(
        [string]$RawId,
        [switch]$AllowBuiltin
    )
    $cleanId = ([regex]::Replace(([string]$RawId).Trim().ToLowerInvariant(), '[^a-z0-9._-]+', '-')).Trim('-', '.', '_')
    if (-not $cleanId) { return '' }
    if ($cleanId.Length -gt 64) { $cleanId = $cleanId.Substring(0, 64).TrimEnd('-', '.', '_') }
    if (-not $AllowBuiltin -and $cleanId -in @('codex', 'claude')) {
        return "custom-$cleanId"
    }
    return $cleanId
}

function Resolve-SafeAcpCoreConfig {
    param(
        $DetectedAgents = @(),
        $Settings = $null
    )
    $acpDef = if ($Settings -and $Settings.PSObject.Properties['acp_default_profile'] -and $Settings.acp_default_profile) { [string]$Settings.acp_default_profile } else { 'codex' }
    $acpLim = if ($Settings -and $Settings.PSObject.Properties['acp_max_concurrent_prompts'] -and $null -ne $Settings.acp_max_concurrent_prompts) { [int]$Settings.acp_max_concurrent_prompts } else { 4 }
    $acpList = @(foreach ($ag in @($DetectedAgents)) {
        if (-not $ag) { continue }
        $rawKind = if ($ag.PSObject.Properties['kind'] -and $ag.kind) { ([string]$ag.kind).Trim().ToLowerInvariant() } else { 'custom' }
        $isCustomEntry = ($ag.PSObject.Properties['is_custom'] -and [bool]$ag.is_custom)
        $cleanBuiltin = Normalize-SafeCliAgentId -RawId ([string]$ag.id) -AllowBuiltin
        if (-not $cleanBuiltin) { continue }
        if ($cleanBuiltin -eq 'codex' -and $rawKind -eq 'codex' -and -not $isCustomEntry) {
            $safeId = 'codex'
            $safeKind = 'codex'
        } elseif ($cleanBuiltin -eq 'claude' -and $rawKind -eq 'claude' -and -not $isCustomEntry) {
            $safeId = 'claude'
            $safeKind = 'claude'
        } else {
            $safeId = Normalize-SafeCliAgentId -RawId $cleanBuiltin
            $safeKind = 'custom'
        }
        @{
            id = $safeId
            display_name = $(if ($ag.PSObject.Properties['display_name'] -and [string]$ag.display_name) { ([string]$ag.display_name).Trim() } else { $safeId })
            kind = $safeKind
            command = $(if ($ag.PSObject.Properties['command'] -and [string]$ag.command) { ([string]$ag.command).Trim() } else { '' })
            args = @(if ($ag.PSObject.Properties['args'] -and $ag.args) { $ag.args | ForEach-Object { [string]$_ } })
            enabled = $true
        }
    })
    $acpIds = @($acpList | ForEach-Object { [string]$_.id })
    if ($acpList.Count -gt 0 -and $acpDef -notin $acpIds) {
        $acpDef = [string]$acpList[0].id
    }
    $clampedAcpLim = [Math]::Min(8, [Math]::Max(1, [int]$(if ($acpLim -gt 0) { $acpLim } else { 1 })))
    $acpProfilesJson = if ($acpList.Count -gt 0) { ConvertTo-Json -InputObject @($acpList) -Depth 32 -Compress } else { '[]' }
    if ($acpList.Count -eq 1 -and -not $acpProfilesJson.StartsWith('[')) {
        $acpProfilesJson = '[' + $acpProfilesJson + ']'
    }
    return [pscustomobject]@{
        AcpEnabled = $(if ($acpList.Count -gt 0 -and $acpLim -gt 0) { 'true' } else { 'false' })
        AcpDefaultProfile = $acpDef
        AcpMaxConcurrentPrompts = $clampedAcpLim
        AcpProfiles = $acpList
        AcpProfilesJson = $acpProfilesJson
    }
}

function Start-OfficialCoreIfNeeded {
    param($Context, $Settings = $null)
    if ($null -eq $Settings -and $null -ne $Context -and $Context.PSObject.Properties['runtime_root']) {
        $Settings = $Context
        $Context = New-ConnectionContext
    }
    if ($Context.Isolated) { return $false }
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $coreEndpoint = try { Get-OfficialCoreEndpoint $Settings } catch { '' }
    if (-not $coreEndpoint) { return $false }
    $healthUrl = ($coreEndpoint -replace '/mcp$', '/healthz')
    $health = Invoke-ConnectionProbe $healthUrl
    if ($health.Status -eq 200 -and $health.Body -match '"ok"\s*:\s*true') {
        [void](Repair-RelayProcessPriority $Context $Settings)
        return $true
    }
    $standaloneCore = ''
    foreach ($cand in @(
        $(if ($Settings.runtime_root) { Join-Path $Settings.runtime_root 'bin\relaystudio-core.exe' } else { '' }),
        $(if ($Context.ReleaseRoot) { Join-Path $Context.ReleaseRoot 'bin\relaystudio-core.exe' } else { '' }),
        $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'bin\relaystudio-core.exe' } else { '' })
    )) {
        if ($cand -and (Test-Path -LiteralPath $cand)) { $standaloneCore = $cand; break }
    }
    if ($standaloneCore) {
        try {
            $rootDir = Split-Path (Split-Path $standaloneCore -Parent) -Parent
            $engineHome = Join-Path $rootDir 'engine-data'
            $wsDir = Join-Path $rootDir 'workspace'
            $logsDir = Join-Path $Context.DataRoot 'logs'
            [IO.Directory]::CreateDirectory($engineHome) | Out-Null
            [IO.Directory]::CreateDirectory($wsDir) | Out-Null
            [IO.Directory]::CreateDirectory($logsDir) | Out-Null
            $port = if ($Settings.PSObject.Properties['core_port'] -and [int]$Settings.core_port -gt 0) { [int]$Settings.core_port } else { 8765 }
            $agentsMdPath = Join-Path $engineHome 'AGENTS.md'
            if ($Settings.PSObject.Properties['agents_md_target'] -and $Settings.agents_md_target) {
                $agentsTarget = [string]$Settings.agents_md_target
                if (Test-Path -LiteralPath $agentsTarget) {
                    $needRefreshLink = -not (Test-Path -LiteralPath $agentsMdPath)
                    if (-not $needRefreshLink) {
                        try {
                            $srcHash = (Get-FileHash -LiteralPath $agentsTarget -Algorithm SHA256 -ErrorAction Stop).Hash
                            $dstHash = (Get-FileHash -LiteralPath $agentsMdPath -Algorithm SHA256 -ErrorAction Stop).Hash
                            if ($srcHash -ne $dstHash) { $needRefreshLink = $true }
                        } catch { $needRefreshLink = $true }
                    }
                    if ($needRefreshLink) {
                        try {
                            if (Test-Path -LiteralPath $agentsMdPath) { Remove-Item -LiteralPath $agentsMdPath -Force -ErrorAction SilentlyContinue }
                            New-Item -ItemType HardLink -Path $agentsMdPath -Target $agentsTarget -ErrorAction Stop | Out-Null
                        } catch {
                            try { Copy-Item -LiteralPath $agentsTarget -Destination $agentsMdPath -Force -ErrorAction SilentlyContinue } catch {}
                        }
                    }
                }
            } else {
                $builtinAgentsMd = Join-Path $rootDir 'builtin-skills\AGENTS.md'
                if ((Test-Path -LiteralPath $builtinAgentsMd) -and -not (Test-Path -LiteralPath $agentsMdPath)) {
                    try { Copy-Item -LiteralPath $builtinAgentsMd -Destination $agentsMdPath -Force -ErrorAction SilentlyContinue } catch {}
                }
            }
            $browserEn = if ($Settings.PSObject.Properties['browser_enabled']) { [bool]$Settings.browser_enabled } else { $true }
            $detectedAgents = @(Get-DetectedCliAgents -ForceRescan -Settings $Settings -Context $Context)
            $safeAcp = Resolve-SafeAcpCoreConfig -DetectedAgents $detectedAgents -Settings $Settings
            $environment = [Environment]::GetEnvironmentVariables()
            $environment['GODEBUG'] = 'winsymlink=0'
            $environment['RELAYCORE_HOME'] = $engineHome
            # Pass the optional source through untouched, including when it is offline.
            # An empty override removes an inherited value in Start-InteractiveHiddenCmd.
            $environment['RELAYCORE_EXTERNAL_SKILLS_DIR'] = if ($Settings.PSObject.Properties['skills_junction_target']) {
                [string]$Settings.skills_junction_target
            } else { '' }
            $environment['RELAYCORE_DEFAULT_DIR'] = $wsDir
            $environment['RELAYCORE_PORT'] = "$port"
            $environment['RELAYCORE_MCP_APPS_MODE'] = 'off'
            $environment['RELAYCORE_BROWSER_ENABLED'] = $(if ($browserEn) { 'true' } else { 'false' })
            $environment['RELAYCORE_BROWSER_REUSE_EXISTING_CDP'] = 'true'
            $environment['RELAYCORE_ACP_ENABLED'] = [string]$safeAcp.AcpEnabled
            $environment['RELAYCORE_ACP_DEFAULT_PROFILE'] = [string]$safeAcp.AcpDefaultProfile
            $environment['RELAYCORE_ACP_MAX_CONCURRENT_PROMPTS'] = "$($safeAcp.AcpMaxConcurrentPrompts)"
            $environment['RELAYCORE_ACP_PROFILES_JSON'] = [string]$safeAcp.AcpProfilesJson
            $list = @($environment.Keys | ForEach-Object { "$_=$($environment[$_])" })
            $outLog = Join-Path $logsDir 'core.out.log'
            $errLog = Join-Path $logsDir 'core.err.log'
            $cmdLine = 'cmd.exe /d /s /c ""' + $standaloneCore + '" -host 127.0.0.1 -port ' + $port + ' -mcp-apps-mode off 1>>"' + $outLog + '" 2>>"' + $errLog + '""'
            [void](Start-InteractiveHiddenCmd -CommandLine $cmdLine -WorkingDirectory $rootDir -EnvironmentOverrides $environment)
        } catch {}
    }
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 200
        $probe = Invoke-ConnectionProbe $healthUrl
        if ($probe.Status -eq 200 -and $probe.Body -match '"ok"\s*:\s*true') {
            $script:LastCoreStartError = ''
            [void](Repair-RelayProcessPriority $Context $Settings)
            return $true
        }
    }
    if ($standaloneCore) {
        $errLogPath = Join-Path (Join-Path $Context.DataRoot 'logs') 'core.err.log'
        if (Test-Path -LiteralPath $errLogPath) {
            try {
                $errTail = @(Read-Utf8TailLines -Path $errLogPath -Count 8 | Where-Object { $_ -and $_.Trim() })
                if ($errTail.Count -gt 0) {
                    $script:LastCoreStartError = ($errTail -join ' | ')
                }
            } catch {}
        }
    }
    return $false
}

function Start-LocalCoreIfNeeded {
    param($Context, $Settings)
    return (Start-OfficialCoreIfNeeded $Context $Settings)
}

$script:InfraProbeCache = @{}
$script:StudioHubSnapshotCache = @{}
$script:WorkspaceCommitsCache = @{}

function Reset-ConnectionInfraCache {
    $script:InfraProbeCache = @{}
    $script:StudioHubSnapshotCache = @{}
}

function Restart-LocalCoreEngine {
    param($Context, $Settings = $null)
    Reset-ConnectionInfraCache
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $endpoint = try { Get-OfficialCoreEndpoint $Settings } catch { 'http://127.0.0.1:8765/mcp' }
    if ($Context.Isolated) {
        return [pscustomobject]@{ Restarted = $false; Isolated = $true; Endpoint = $endpoint }
    }
    Get-Process -Name 'relaystudio-core' -ErrorAction SilentlyContinue | ForEach-Object {
        try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    Start-Sleep -Milliseconds 250
    $ok = Start-OfficialCoreIfNeeded $Context $Settings
    Reset-ConnectionInfraCache
    return [pscustomobject]@{ Restarted = [bool]$ok; Isolated = $false; Endpoint = $endpoint; LastError = [string]$script:LastCoreStartError }
}

function Start-ConnectionTunnel {
    param($Context, $Settings)
    if ($Context.Isolated) { throw '隔离检查禁止启动真实连接。' }
    $Settings = Read-ConnectionSettings $Context
    $coreEndpoint = Get-OfficialCoreEndpoint $Settings
    $tunnelEndpoint = Get-EffectiveTunnelEndpoint $Settings $coreEndpoint
    $related = @(Get-RelatedTunnelProcesses $Context $Settings)
    if (@($related | Where-Object Kind -eq 'Legacy').Count) { throw '旧脚本的隧道仍在运行，目标是 8787。请先点击“断开”，再连接到本地内核。' }
    if ($related.Count) {
        if (Test-Path -LiteralPath $Context.StatePath) {
            $state = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $Context.StatePath)
            $existingPrivatePort = if ($state -and ($state.PSObject.Properties.Name -contains 'private_shield_port')) { [int]$state.private_shield_port } else { 0 }
            $existingShieldPid = if ($state -and ($state.PSObject.Properties.Name -contains 'shield_pid')) { [int]$state.shield_pid } else { 0 }
            $existingShieldTicks = if ($state -and ($state.PSObject.Properties.Name -contains 'shield_start_ticks')) { [long]$state.shield_start_ticks } else { 0L }
            $checkEndpoint = Get-EffectiveTunnelEndpoint $Settings $coreEndpoint -PrivateShieldPort $existingPrivatePort
            $shieldStillValid = $true
            if ($Settings.readonly_shield) {
                $shieldStillValid = ($existingPrivatePort -gt 0) -and (Test-LocalTcpPortOpen -Port $existingPrivatePort)
                if ($shieldStillValid -and $existingShieldPid -gt 0 -and $existingShieldTicks -gt 0) {
                    $shieldStillValid = ((Get-ProcessStartTicksSafe -ProcessId $existingShieldPid) -eq $existingShieldTicks)
                }
            }
            if ($shieldStillValid -and $state.signature -eq (Get-ConnectionSignature $Settings $checkEndpoint)) { return '已有连接正在运行，没有重新启动。' }
        }
        throw '连接配置已改变。请先断开，再按新配置连接。'
    }
    Assert-ConnectionTunnelReadyToStart -Context $Context -Settings $Settings
    $auth = ''
    if (Test-Path -LiteralPath $Context.TokenPath) { $auth = 'Bearer ' + (Read-ConnectionSecret $Context.TokenPath) }
    $mcp = Invoke-ConnectionProbe $coreEndpoint $auth -HeadersOnly
    if ($mcp.Status -eq 401 -or $mcp.Status -eq 403) { throw '本地内核需要有效的访问令牌。请在“高级设置 → RelayStudio 访问令牌”中检查或清空，保存后再连接。' }
    $key = if (Test-Path -LiteralPath $Context.KeyPath) { Read-ConnectionSecret $Context.KeyPath }
        else { throw '尚未保存 OpenAI API Key。' }
    $privToken = ''
    $privPort = 0
    $shieldPid = 0
    $shieldTicks = 0L
    $environment = $null
    try {
        if ($Settings.readonly_shield) {
            $tunnelEndpoint = Start-ReadOnlyShield $Context $Settings $coreEndpoint -RequirePrivateTransport
            $regKey = Get-PrivateShieldRegistryKey $Context
            if (-not $script:ActivePrivateShieldMap.ContainsKey($regKey)) {
                throw '本地桥接内核私有通道状态缺失，无法建立加密认证连接。'
            }
            $privMeta = $script:ActivePrivateShieldMap[$regKey]
            $privPort = [int]$privMeta.PrivatePort
            $shieldPid = [int]$privMeta.ShieldPid
            $shieldTicks = [long]$privMeta.ShieldStartTicks
            $privToken = Unprotect-PrivateTransportInMemory -ProtectedToken ([string]$privMeta.ProtectedToken)
            if ($privPort -le 0 -or [string]::IsNullOrWhiteSpace($privToken)) {
                throw '本地桥接内核私有传输凭据无效，无法建立连接。'
            }
        } else {
            Stop-ReadOnlyShield $Context $Settings | Out-Null
            $tunnelEndpoint = $coreEndpoint
        }
        $logs = Join-Path $Context.DataRoot 'logs'
        [IO.Directory]::CreateDirectory($logs) | Out-Null
        Write-AtomicConnectionText $Context.ProfilePath (New-TunnelProfileText $Settings $tunnelEndpoint)
        $out = Join-Path $logs 'tunnel.out.log'; $err = Join-Path $logs 'tunnel.err.log'
        try {
            Get-ChildItem -Path $logs -Filter 'tunnel.out.log.*.tmp' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            [void](Limit-Utf8LogFile -Path $out -MaxBytes 2097152 -TailCount 1000)
        } catch {}
        foreach ($path in @($Settings.tunnel_client, $Context.ProfilePath, $out, $err)) {
            if ($path -match '["%\r\n]') { throw '程序或配置路径包含不支持的字符。请选择不含双引号或百分号的路径。' }
        }
        $tunnelCliArgs = 'run --config "' + $Context.ProfilePath + '"'
        if ($privToken) {
            $tunnelCliArgs += ' --mcp.extra-headers "X-Relay-Private-Transport: env:RELAYSTUDIO_PRIVATE_MCP_TOKEN" --mcp.discovery-extra-headers "X-Relay-Private-Transport: env:RELAYSTUDIO_PRIVATE_MCP_TOKEN"'
        }
        if ($auth) { $tunnelCliArgs += ' --mcp.extra-headers "Authorization: env:RELAY_AUTHORIZATION" --mcp.discovery-extra-headers "Authorization: env:RELAY_AUTHORIZATION"' }
        $command = 'cmd.exe /d /s /c ""' + $Settings.tunnel_client + '" ' + $tunnelCliArgs + ' 1>>"' + $out + '" 2>>"' + $err + '""'
        $proxyResolution = Resolve-EffectiveOutboundProxyEnv -Context $Context -Settings $Settings
        $environment = $proxyResolution.Environment
        $environment['CONTROL_PLANE_API_KEY'] = $key
        $environment['CONTROL_PLANE_TUNNEL_ID'] = $Settings.tunnel_id
        if ($auth) { $environment['RELAY_AUTHORIZATION'] = $auth }
        if ($privToken) { $environment['RELAYSTUDIO_PRIVATE_MCP_TOKEN'] = $privToken } else { $environment['RELAYSTUDIO_PRIVATE_MCP_TOKEN'] = '' }
        $list = @($environment.Keys | ForEach-Object { "$_=$($environment[$_])" })
        $result = Start-InteractiveHiddenCmd -CommandLine $command -WorkingDirectory (Split-Path $Settings.tunnel_client -Parent) -EnvironmentOverrides $environment
        if ($result.ReturnValue -ne 0) { throw '无法启动连接程序，请检查 Windows 的进程启动权限。' }
        Write-AtomicConnectionText $Context.StatePath (ConvertTo-Json -InputObject ([pscustomobject]@{
            signature=(Get-ConnectionSignature $Settings $tunnelEndpoint)
            tunnel_id=[string]$Settings.tunnel_id
            endpoint=$tunnelEndpoint
            core_endpoint=$coreEndpoint
            readonly_shield=[bool]$Settings.readonly_shield
            private_shield_port=[int]$privPort
            shield_pid=[int]$shieldPid
            shield_start_ticks=[long]$shieldTicks
            client_path=$Settings.tunnel_client
            wrapper_pid=$result.ProcessId
            started_at=[DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }) -Depth 32)
    } finally {
        $key = $null
        $auth = $null
        $privToken = $null
        if ($environment) {
            $environment['CONTROL_PLANE_API_KEY'] = $null
            $environment['RELAY_AUTHORIZATION'] = $null
            $environment['RELAYSTUDIO_PRIVATE_MCP_TOKEN'] = $null
        }
        $environment = $null
        $list = $null
        $startup = $null
    }
    Reset-ConnectionInfraCache
    return '连接程序已启动，正在检查隧道就绪状态。'
}

function Stop-ConnectionTunnel {
    param($Context, $Settings)
    $count = 0
    foreach ($proc in @(Get-RelatedTunnelProcesses $Context $Settings)) {
        $current = Get-CimInstance Win32_Process -Filter "ProcessId=$($proc.Id)" -ErrorAction SilentlyContinue
        if ($current -and $current.CreationDate -eq $proc.Created -and $current.ExecutablePath -eq $proc.Path -and $current.CommandLine -eq $proc.CommandLine) {
            Stop-Process -Id $proc.Id -ErrorAction Stop; $count++
        }
    }
    Reset-ConnectionInfraCache
    return "已断开 $count 个对应的隧道连接。RelayStudio 本地内核保持运行。"
}

function Format-MaskedApiKey {
    param([string]$ApiKey)
    if (-not $ApiKey) { return '尚未保存密钥' }
    $clean = $ApiKey.Trim()
    if ($clean.Length -le 16) {
        return ($clean.Substring(0, [Math]::Min(4, $clean.Length)) + '••••••••••••')
    }
    return ($clean.Substring(0, 12) + '••••••••••••••••••••••••••••••••' + $clean.Substring($clean.Length - 4))
}

function Get-SavedOpenAIKeyPlaintext {
    param($Context)
    try {
        if (Test-Path -LiteralPath $Context.KeyPath) { return (Read-ConnectionSecret $Context.KeyPath) }
    } catch { }
    return ''
}

$script:AllowedPlatforms = @('chatgpt', 'gemini', 'claude')

function Resolve-CanonicalPlatform {
    param([string]$Platform = 'chatgpt')
    $raw = if ($null -ne $Platform) { $Platform.Trim().ToLowerInvariant() } else { '' }
    if (-not $raw -or $raw -eq 'openai' -or $raw -eq 'chatgpt') { return 'chatgpt' }
    return $raw
}

function Get-StudioPlatformDefinitions {
    return @(
        [pscustomobject]@{ Code = 'chatgpt'; Name = 'ChatGPT'; Kind = 'tunnel'; DefaultUrl = 'https://api.openai.com' },
        [pscustomobject]@{ Code = 'gemini';  Name = 'Gemini';  Kind = 'public_tunnel'; DefaultUrl = '' },
        [pscustomobject]@{ Code = 'claude';  Name = 'Claude';  Kind = 'public_tunnel'; DefaultUrl = '' }
    )
}

function Get-DefaultPlatformBaseUrl {
    param([string]$Platform = 'chatgpt', $Settings = $null)
    $plat = Resolve-CanonicalPlatform $Platform
    switch ($plat) {
        'chatgpt'  { return $(if ($Settings -and $Settings.PSObject.Properties['api_base_url'] -and $Settings.api_base_url) { [string]$Settings.api_base_url } else { 'https://api.openai.com' }) }
        'claude'   { return '' }
        'gemini'   { return '' }
        default    { return 'https://api.openai.com' }
    }
}

$script:ConnectionProfilesCache = @{}
$script:ConnectionProfilesCacheStats = [pscustomobject]@{
    Hits = 0
    Misses = 0
}

function Clear-ConnectionProfilesCache {
    $script:ConnectionProfilesCache = @{}
    $script:ConnectionProfilesCacheStats = [pscustomobject]@{
        Hits = 0
        Misses = 0
    }
}

function Get-ConnectionProfilesCacheStats {
    return [pscustomobject]@{
        Hits = [int]$script:ConnectionProfilesCacheStats.Hits
        Misses = [int]$script:ConnectionProfilesCacheStats.Misses
        Entries = $script:ConnectionProfilesCache.Count
    }
}

function Get-FileStatToken {
    param([string]$FilePath)
    if (-not $FilePath) { return '0:0:0' }
    try {
        $fi = [IO.FileInfo]::new($FilePath)
        if ($fi.Exists) {
            return "1:$($fi.Length):$($fi.LastWriteTimeUtc.Ticks)"
        }
    } catch { }
    return '0:0:0'
}

function Get-ConnectionProfilesCacheSignature {
    param($Context, $Settings = $null, [string]$StorePath = '')
    $dataRoot = if ($Context -and $Context.DataRoot) { [string]$Context.DataRoot } else { '' }
    if (-not $StorePath -and $dataRoot) {
        $StorePath = if ($Context.PSObject.Properties.Name -contains 'ProfilesStorePath' -and $Context.ProfilesStorePath) {
            [string]$Context.ProfilesStorePath
        } else {
            Join-Path $dataRoot 'credential-profiles.json'
        }
    }
    $settingsPath = if ($Context -and $Context.PSObject.Properties['SettingsPath'] -and $Context.SettingsPath) { [string]$Context.SettingsPath } else { '' }
    $keyPath = if ($Context -and $Context.PSObject.Properties['KeyPath'] -and $Context.KeyPath) { [string]$Context.KeyPath } else { '' }
    $legacyKeyPath = if ($Context -and $Context.PSObject.Properties['LegacyKeyPath'] -and $Context.LegacyKeyPath) { [string]$Context.LegacyKeyPath } else { '' }
    $dpapiSig = ''
    if ($dataRoot) {
        try {
            $di = [IO.DirectoryInfo]::new($dataRoot)
            if ($di.Exists) {
                $dpapiFiles = @($di.GetFiles('*.dpapi') | Sort-Object Name)
                $dpapiSig = @(foreach ($df in $dpapiFiles) { "$($df.Name):$($df.Length):$($df.LastWriteTimeUtc.Ticks)" }) -join ';'
            }
        } catch { }
    }
    $memSettingsSig = if ($Settings) {
        $tid = if ($Settings.PSObject.Properties['tunnel_id']) { [string]$Settings.tunnel_id } else { '' }
        $abu = if ($Settings.PSObject.Properties['api_base_url']) { [string]$Settings.api_base_url } else { '' }
        $eps = if ($Settings.PSObject.Properties['enabled_platforms'] -and $Settings.enabled_platforms) { (@($Settings.enabled_platforms) -join ',') } else { '' }
        "S:$tid|$abu|$eps"
    } else { 'S:disk' }
    return "$dataRoot|$(Get-FileStatToken $StorePath)|$(Get-FileStatToken $settingsPath)|$(Get-FileStatToken $keyPath)|$(Get-FileStatToken $legacyKeyPath)|$dpapiSig|$memSettingsSig"
}

function Copy-ConnectionProfilesState {
    param($State)
    if (-not $State) { return $null }
    $clonedActiveByPlat = [ordered]@{}
    if ($State.ActiveProfileByPlatform) {
        foreach ($k in $State.ActiveProfileByPlatform.Keys) {
            $clonedActiveByPlat[[string]$k] = [string]$State.ActiveProfileByPlatform[$k]
        }
    }
    $clonedProfiles = @(foreach ($p in @($State.Profiles)) {
        [pscustomobject]@{
            Id = [string]$p.Id
            Name = [string]$p.Name
            Platform = [string]$p.Platform
            Kind = [string]$p.Kind
            TunnelId = [string]$p.TunnelId
            BaseUrl = [string]$p.BaseUrl
            ApiBaseUrl = [string]$p.ApiBaseUrl
            KeyFile = [string]$p.KeyFile
            HasKey = [bool]$p.HasKey
            PlainKey = [string]$p.PlainKey
            MaskedKey = [string]$p.MaskedKey
            Enabled = [bool]$p.Enabled
            IsActive = [bool]$p.IsActive
        }
    })
    return [pscustomobject]@{
        ActiveProfileId = [string]$State.ActiveProfileId
        EnabledPlatforms = @($State.EnabledPlatforms)
        ActiveProfileByPlatform = $clonedActiveByPlat
        Profiles = $clonedProfiles
    }
}

function Get-ConnectionProfiles {
    param($Context, $Settings = $null)
    $storePath = if ($Context.PSObject.Properties.Name -contains 'ProfilesStorePath' -and $Context.ProfilesStorePath) {
        $Context.ProfilesStorePath
    } else {
        Join-Path $Context.DataRoot 'credential-profiles.json'
    }
    $cacheKey = if ($Context -and $Context.DataRoot) { [IO.Path]::GetFullPath([string]$Context.DataRoot).TrimEnd('\','/').ToLowerInvariant() } else { 'default' }
    $preSig = Get-ConnectionProfilesCacheSignature -Context $Context -Settings $Settings -StorePath $storePath
    if ($script:ConnectionProfilesCache.ContainsKey($cacheKey)) {
        $cachedEntry = $script:ConnectionProfilesCache[$cacheKey]
        if ($cachedEntry.Signature -eq $preSig -or $cachedEntry.RawSignature -eq $preSig) {
            $script:ConnectionProfilesCacheStats.Hits++
            return (Copy-ConnectionProfilesState $cachedEntry.State)
        }
    }
    $script:ConnectionProfilesCacheStats.Misses++
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $activeId = 'prof_primary'
    $rawItems = @()
    $enabledPlatforms = New-Object 'System.Collections.Generic.List[string]'
    $activeByPlatform = [ordered]@{}
    $storeObj = $null
    $hasExplicitProfilesStore = $false
    $hadLegacyStoreEntries = $false
    if (Test-Path -LiteralPath $storePath) {
        try {
            $storeObj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $storePath)
            if ($null -ne $storeObj -and ($storeObj.PSObject.Properties.Name -contains 'profiles')) {
                $hasExplicitProfilesStore = $true
            }
            if ($storeObj.PSObject.Properties.Name -contains 'active_profile_id' -and $storeObj.active_profile_id) {
                $activeId = [string]$storeObj.active_profile_id
            }
            if ($storeObj.PSObject.Properties.Name -contains 'enabled_platforms' -and $storeObj.enabled_platforms) {
                foreach ($ep in @($storeObj.enabled_platforms)) {
                    $epRaw = ([string]$ep).Trim().ToLowerInvariant()
                    if ($epRaw -eq 'openai' -or $epRaw -notin $script:AllowedPlatforms) { $hadLegacyStoreEntries = $true }
                    $epNorm = if ($epRaw -eq 'openai') { 'chatgpt' } else { $epRaw }
                    if ($epNorm -in $script:AllowedPlatforms -and -not $enabledPlatforms.Contains($epNorm)) {
                        [void]$enabledPlatforms.Add($epNorm)
                    }
                }
            }
            if ($storeObj.PSObject.Properties.Name -contains 'active_profile_by_platform' -and $storeObj.active_profile_by_platform) {
                foreach ($prop in $storeObj.active_profile_by_platform.PSObject.Properties) {
                    $kRaw = ([string]$prop.Name).Trim().ToLowerInvariant()
                    if ($kRaw -eq 'openai' -or $kRaw -notin $script:AllowedPlatforms) { $hadLegacyStoreEntries = $true }
                    $kNorm = if ($kRaw -eq 'openai') { 'chatgpt' } else { $kRaw }
                    if ($kNorm -in $script:AllowedPlatforms -and $prop.Value) {
                        $activeByPlatform[$kNorm] = [string]$prop.Value
                    }
                }
            }
            if ($storeObj.PSObject.Properties.Name -contains 'profiles' -and $storeObj.profiles) {
                $rawItems = @($storeObj.profiles)
            }
        } catch { $rawItems = @() }
    }
    if ($enabledPlatforms.Count -eq 0) {
        if ($Settings -and $Settings.PSObject.Properties.Name -contains 'enabled_platforms' -and $Settings.enabled_platforms) {
            foreach ($ep in @($Settings.enabled_platforms)) {
                $epRaw = ([string]$ep).Trim().ToLowerInvariant()
                $epNorm = if ($epRaw -eq 'openai') { 'chatgpt' } else { $epRaw }
                if ($epNorm -in $script:AllowedPlatforms -and -not $enabledPlatforms.Contains($epNorm)) {
                    [void]$enabledPlatforms.Add($epNorm)
                }
            }
        }
        if ($enabledPlatforms.Count -eq 0) {
            [void]$enabledPlatforms.Add('chatgpt')
        }
    }
    if (-not $enabledPlatforms.Contains('chatgpt')) {
        $enabledPlatforms.Insert(0, 'chatgpt')
    }

    if ($rawItems.Count -eq 0 -and -not $hasExplicitProfilesStore) {
        $currentKey = Get-SavedOpenAIKeyPlaintext $Context
        $primKeyFile = 'openai-key-prof_primary.dpapi'
        $primKeyPath = Join-Path $Context.DataRoot $primKeyFile
        if ($currentKey -and -not (Test-Path -LiteralPath $primKeyPath)) {
            try { Write-AtomicConnectionText $primKeyPath (Protect-ConnectionSecret $currentKey) } catch { }
        }
        $rawItems = @(
            [pscustomobject]@{
                id = 'prof_primary'
                name = '主工作台隧道'
                platform = 'chatgpt'
                kind = 'tunnel'
                tunnel_id = [string]$Settings.tunnel_id
                base_url = [string]$Settings.api_base_url
                api_base_url = [string]$Settings.api_base_url
                key_file = $primKeyFile
                enabled = $true
            }
        )
    }

    $activeByPlatform['chatgpt'] = $activeId
    $profiles = @(foreach ($item in $rawItems) {
        $pidStr = [string]$item.id
        $platRaw = if ($item.PSObject.Properties.Name -contains 'platform' -and $item.platform) { ([string]$item.platform).Trim().ToLowerInvariant() } else { 'chatgpt' }
        if ($platRaw -eq 'openai' -or $platRaw -notin $script:AllowedPlatforms) { $hadLegacyStoreEntries = $true }
        $plat = if ($platRaw -eq 'openai') { 'chatgpt' } else { $platRaw }
        if ($plat -notin $script:AllowedPlatforms) { continue }
        $kind = if ($plat -ne 'chatgpt') { 'public_tunnel' } elseif ($item.PSObject.Properties.Name -contains 'kind' -and $item.kind) { ([string]$item.kind).Trim().ToLowerInvariant() } else { 'tunnel' }
        $defaultKeyFile = if ($plat -eq 'chatgpt') { "openai-key-$pidStr.dpapi" } else { "credential-$pidStr.dpapi" }
        $keyFile = if ($item.PSObject.Properties.Name -contains 'key_file' -and $item.key_file) { [string]$item.key_file } else { $defaultKeyFile }
        $keyFullPath = Join-Path $Context.DataRoot $keyFile
        $plain = ''
        if (Test-Path -LiteralPath $keyFullPath) {
            try { $plain = Read-ConnectionSecret $keyFullPath } catch { $plain = '' }
        } elseif ($plat -eq 'chatgpt' -and $kind -eq 'tunnel' -and $pidStr -eq $activeId) {
            $plain = Get-SavedOpenAIKeyPlaintext $Context
        }
        $tunId = if ($item.PSObject.Properties.Name -contains 'tunnel_id' -and $item.tunnel_id) {
            [string]$item.tunnel_id
        } elseif ($plat -eq 'chatgpt' -and $kind -eq 'tunnel' -and $pidStr -eq $activeId) {
            [string]$Settings.tunnel_id
        } else { '' }
        $baseUrl = if ($item.PSObject.Properties.Name -contains 'base_url' -and $item.base_url) {
            [string]$item.base_url
        } elseif ($item.PSObject.Properties.Name -contains 'api_base_url' -and $item.api_base_url) {
            [string]$item.api_base_url
        } else {
            Get-DefaultPlatformBaseUrl $plat $Settings
        }
        if ($plat -ne 'chatgpt' -and $item.PSObject.Properties['kind'] -and $item.kind -eq 'apikey') {
            # Platform API credentials are not Cloudflare credentials; upgrade to quick mode.
            $plain = ''; $baseUrl = ''; $keyFile = "public-tunnel-$pidStr.dpapi"
            $hadLegacyStoreEntries = $true
        }
        $enabledFlag = if ($item.PSObject.Properties.Name -contains 'enabled' -and $null -ne $item.enabled) { [bool]$item.enabled } else { $true }
        if ($pidStr -eq 'prof_business' -and [string]$item.name -eq 'Business 席位号' -and (-not $tunId) -and (-not $plain) -and ($pidStr -ne $activeId)) {
            continue
        }
        if ($plat -ne 'chatgpt' -and (-not $activeByPlatform.Contains($plat) -or -not $activeByPlatform[$plat])) {
            $activeByPlatform[$plat] = $pidStr
        }
        $isAct = if ($plat -eq 'chatgpt') { ($pidStr -eq $activeId) } else { ($activeByPlatform[$plat] -eq $pidStr) }
        $displayName = if ([string]$item.name -eq '个人主力号') { '主工作台隧道' } else { [string]$item.name }
        [pscustomobject]@{
            Id = $pidStr
            Name = $displayName
            Platform = $plat
            Kind = $kind
            TunnelId = $tunId
            BaseUrl = $baseUrl
            ApiBaseUrl = $baseUrl
            KeyFile = $keyFile
            HasKey = [bool]($plain.Length -gt 0)
            PlainKey = $plain
            MaskedKey = (Format-MaskedApiKey $plain)
            Enabled = $enabledFlag
            IsActive = [bool]$isAct
        }
    })
    if ($hadLegacyStoreEntries) {
        Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $activeId -EnabledPlatforms $enabledPlatforms.ToArray() -ActiveProfileByPlatform $activeByPlatform -SerializedProfiles @(foreach ($profile in $profiles) { ConvertTo-SerializedProfileEntry $profile })
    }
    $resultState = [pscustomobject]@{
        ActiveProfileId = $activeId
        EnabledPlatforms = @($enabledPlatforms.ToArray())
        ActiveProfileByPlatform = $activeByPlatform
        Profiles = $profiles
    }
    $postSigWithSettings = Get-ConnectionProfilesCacheSignature -Context $Context -Settings $Settings -StorePath $storePath
    $postSigNoSettings = Get-ConnectionProfilesCacheSignature -Context $Context -Settings $null -StorePath $storePath
    $script:ConnectionProfilesCache[$cacheKey] = @{
        Signature = $postSigWithSettings
        RawSignature = $postSigNoSettings
        State = (Copy-ConnectionProfilesState $resultState)
    }
    return $resultState
}

function ConvertTo-SerializedProfileEntry {
    param(
        $ProfileObj,
        [Nullable[bool]]$EnabledOverride = $null
    )
    $enVal = if ($null -ne $EnabledOverride) { [bool]$EnabledOverride } elseif ($ProfileObj.PSObject.Properties['Enabled']) { [bool]$ProfileObj.Enabled } elseif ($ProfileObj.PSObject.Properties['enabled']) { [bool]$ProfileObj.enabled } else { $true }
    $rawPlat = if ($ProfileObj.PSObject.Properties['Platform']) { [string]$ProfileObj.Platform } elseif ($ProfileObj.PSObject.Properties['platform']) { [string]$ProfileObj.platform } else { 'chatgpt' }
    $plat = Resolve-CanonicalPlatform $rawPlat
    return [pscustomobject]@{
        id = $(if ($ProfileObj.PSObject.Properties['Id']) { $ProfileObj.Id } else { $ProfileObj.id })
        name = $(if ($ProfileObj.PSObject.Properties['Name']) { $ProfileObj.Name } else { $ProfileObj.name })
        platform = $plat
        kind = $(if ($ProfileObj.PSObject.Properties['Kind']) { $ProfileObj.Kind } else { $ProfileObj.kind })
        tunnel_id = $(if ($ProfileObj.PSObject.Properties['TunnelId']) { $ProfileObj.TunnelId } else { $ProfileObj.tunnel_id })
        base_url = $(if ($ProfileObj.PSObject.Properties['BaseUrl']) { $ProfileObj.BaseUrl } else { $ProfileObj.base_url })
        api_base_url = $(if ($ProfileObj.PSObject.Properties['ApiBaseUrl']) { $ProfileObj.ApiBaseUrl } else { $ProfileObj.api_base_url })
        key_file = $(if ($ProfileObj.PSObject.Properties['KeyFile']) { $ProfileObj.KeyFile } else { $ProfileObj.key_file })
        enabled = $enVal
    }
}

function Write-ConnectionProfilesStorePayload {
    param(
        $Context,
        [string]$ActiveProfileId,
        $EnabledPlatforms,
        $ActiveProfileByPlatform,
        $SerializedProfiles
    )
    $storePath = if ($Context.PSObject.Properties.Name -contains 'ProfilesStorePath' -and $Context.ProfilesStorePath) {
        $Context.ProfilesStorePath
    } else {
        Join-Path $Context.DataRoot 'credential-profiles.json'
    }
    $normEnabled = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ep in @($EnabledPlatforms)) {
        if (-not $ep) { continue }
        $epNorm = Resolve-CanonicalPlatform ([string]$ep)
        if ($epNorm -in $script:AllowedPlatforms -and -not $normEnabled.Contains($epNorm)) {
            [void]$normEnabled.Add($epNorm)
        }
    }
    if ($normEnabled.Count -eq 0) { [void]$normEnabled.Add('chatgpt') }
    $normActiveByPlat = [ordered]@{}
    if ($ActiveProfileByPlatform) {
        foreach ($k in $ActiveProfileByPlatform.Keys) {
            $kNorm = Resolve-CanonicalPlatform ([string]$k)
            if ($kNorm -in $script:AllowedPlatforms -and $ActiveProfileByPlatform[$k]) {
                $normActiveByPlat[$kNorm] = [string]$ActiveProfileByPlatform[$k]
            }
        }
    }
    $storePayload = ConvertTo-Json -InputObject ([pscustomobject]@{
        schema_version = 1
        active_profile_id = $ActiveProfileId
        enabled_platforms = @($normEnabled.ToArray())
        active_profile_by_platform = $normActiveByPlat
        profiles = @($SerializedProfiles)
    }) -Depth 32
    Write-AtomicConnectionText $storePath $storePayload
    if ($script:ConnectionProfilesCache) { $script:ConnectionProfilesCache.Clear() }
}

function Save-ConnectionProfile {
    param(
        $Context,
        $Settings = $null,
        [string]$ProfileId = '',
        [string]$Name = '',
        [string]$TunnelId = '',
        [string]$ApiKey = '',
        [string]$Platform = '',
        [string]$Kind = '',
        [string]$BaseUrl = '',
        $Enabled = $null,
        [switch]$SetActive
    )
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    if (-not $ProfileId -or $ProfileId -eq 'new') {
        $ProfileId = 'prof_' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }
    $state = Get-ConnectionProfiles $Context $Settings
    $existingProf = $state.Profiles | Where-Object { $_.Id -eq $ProfileId } | Select-Object -First 1
    $effPlatform = if ($Platform -and $Platform.Trim()) {
        Resolve-CanonicalPlatform $Platform
    } elseif ($existingProf -and $existingProf.PSObject.Properties['Platform'] -and $existingProf.Platform) {
        Resolve-CanonicalPlatform ([string]$existingProf.Platform)
    } else { 'chatgpt' }
    $effKind = if ($Kind -and $Kind.Trim()) {
        $Kind.Trim().ToLowerInvariant()
    } elseif ($existingProf -and $existingProf.PSObject.Properties['Kind'] -and $existingProf.Kind) {
        ([string]$existingProf.Kind).Trim().ToLowerInvariant()
    } elseif ($effPlatform -eq 'chatgpt') {
        'tunnel'
    } else {
        'apikey'
    }
    if ($effPlatform -notin $script:AllowedPlatforms) { throw '不支持的平台标识。' }
    if ($effPlatform -ne 'chatgpt') { $effKind = 'public_tunnel' }
    $cleanTun = if ($effKind -eq 'tunnel' -and $TunnelId.Trim()) { ConvertTo-TunnelId $TunnelId } else { '' }
    $cleanKey = $ApiKey.Trim()
    if ($effPlatform -eq 'chatgpt' -and $cleanKey -and ($cleanKey -match '^[a-z]+://' -or $cleanKey -match '\s' -or $cleanKey.Length -lt 12)) {
        throw 'API Key 栏请粘贴密钥本身，不是网页链接；密钥中不能有空格或换行。'
    }
    $activeId = $state.ActiveProfileId
    $activeByPlat = [ordered]@{}
    if ($state.PSObject.Properties['ActiveProfileByPlatform'] -and $state.ActiveProfileByPlatform) {
        foreach ($k in $state.ActiveProfileByPlatform.Keys) {
            $activeByPlat[(Resolve-CanonicalPlatform ([string]$k))] = [string]$state.ActiveProfileByPlatform[$k]
        }
    }
    if ($effPlatform -eq 'chatgpt' -and $effKind -eq 'tunnel') {
        if ($SetActive -or -not $activeId) { $activeId = $ProfileId }
        $activeByPlat['chatgpt'] = $activeId
    } else {
        if ($SetActive -or -not $activeByPlat.Contains($effPlatform) -or -not $activeByPlat[$effPlatform]) {
            $activeByPlat[$effPlatform] = $ProfileId
        }
    }

    $updatedList = New-Object 'System.Collections.Generic.List[object]'
    $found = $false
    foreach ($p in $state.Profiles) {
        if ($p.Id -eq $ProfileId) {
            $found = $true
            $origPlat = if ($p.PSObject.Properties['Platform'] -and $p.Platform) { Resolve-CanonicalPlatform ([string]$p.Platform) } else { 'chatgpt' }
            $origKind = if ($p.PSObject.Properties['Kind'] -and $p.Kind) { ([string]$p.Kind).ToLowerInvariant() } elseif ($origPlat -eq 'chatgpt') { 'tunnel' } else { 'public_tunnel' }
            if ($origPlat -eq 'chatgpt' -and $origKind -eq 'tunnel' -and ($effPlatform -ne 'chatgpt' -or $effKind -ne 'tunnel')) {
                throw "不能将现有的 OpenAI 隧道配置 ($ProfileId) 变更为其他平台类型。"
            }
            $newName = if ($Name.Trim()) { $Name.Trim() } else { $p.Name }
            $newTun = if ($effKind -eq 'tunnel') { $(if ($cleanTun) { $cleanTun } else { $p.TunnelId }) } else { '' }
            $newBaseUrl = if ($effPlatform -ne 'chatgpt') { $BaseUrl.Trim() } elseif ($BaseUrl -and $BaseUrl.Trim()) { $BaseUrl.Trim() } elseif ($p.BaseUrl) { $p.BaseUrl } else { Get-DefaultPlatformBaseUrl $effPlatform $Settings }
            $newEnabled = if ($null -ne $Enabled) { [bool]$Enabled } else { [bool]$p.Enabled }
            $keyFile = if ($effPlatform -eq 'chatgpt' -and $effKind -eq 'tunnel') {
                if ($p.KeyFile) { $p.KeyFile } else { "openai-key-$($p.Id).dpapi" }
            } else {
                if ($p.KeyFile -and $p.KeyFile -notmatch '^openai-') { $p.KeyFile } else { "credential-$($p.Id).dpapi" }
            }
            if ($cleanKey) {
                Write-AtomicConnectionText (Join-Path $Context.DataRoot $keyFile) (Protect-ConnectionSecret $cleanKey)
            } elseif ($effPlatform -ne 'chatgpt' -and $PSBoundParameters.ContainsKey('ApiKey')) {
                $existingKeyPath = Join-Path $Context.DataRoot $keyFile
                if (Test-Path -LiteralPath $existingKeyPath) {
                    Remove-Item -LiteralPath $existingKeyPath -Force -ErrorAction SilentlyContinue
                }
            }
            $updatedList.Add([pscustomobject]@{
                id = $p.Id
                name = $newName
                platform = $effPlatform
                kind = $effKind
                tunnel_id = $newTun
                base_url = $newBaseUrl
                api_base_url = $newBaseUrl
                key_file = $keyFile
                enabled = $newEnabled
            })
        } else {
            $updatedList.Add((ConvertTo-SerializedProfileEntry $p))
        }
    }
    if (-not $found) {
        $keyFile = if ($effPlatform -eq 'chatgpt') { "openai-key-$ProfileId.dpapi" } else { "credential-$ProfileId.dpapi" }
        if ($cleanKey) {
            Write-AtomicConnectionText (Join-Path $Context.DataRoot $keyFile) (Protect-ConnectionSecret $cleanKey)
        }
        $idxNum = @($updatedList | Where-Object { $_.platform -eq $effPlatform }).Count + 1
        $defBaseUrl = if ($BaseUrl -and $BaseUrl.Trim()) { $BaseUrl.Trim() } else { Get-DefaultPlatformBaseUrl $effPlatform $Settings }
        $newEnabled = if ($null -ne $Enabled) { [bool]$Enabled } elseif ($cleanKey) { $true } else { $false }
        $updatedList.Add([pscustomobject]@{
            id = $ProfileId
            name = $(if ($Name.Trim()) { $Name.Trim() } elseif ($effKind -eq 'tunnel') { "自定义隧道配置 #$idxNum" } else { "配置 #$idxNum" })
            platform = $effPlatform
            kind = $effKind
            tunnel_id = $cleanTun
            base_url = $defBaseUrl
            api_base_url = $defBaseUrl
            key_file = $keyFile
            enabled = $newEnabled
        })
    }
    $enabledPlats = @($state.EnabledPlatforms)
    if ($enabledPlats -notcontains $effPlatform) {
        $enabledPlats = @($enabledPlats) + @($effPlatform)
    }
    Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $activeId -EnabledPlatforms $enabledPlats -ActiveProfileByPlatform $activeByPlat -SerializedProfiles ($updatedList.ToArray())

    $savedTun = if ($found) { [string]$newTun } else { [string]$cleanTun }
    if ($effPlatform -eq 'chatgpt' -and $effKind -eq 'tunnel' -and $activeId -eq $ProfileId -and $savedTun) {
        $Settings.tunnel_id = $savedTun
        $effectiveKey = $cleanKey
        if (-not $effectiveKey) {
            $keyFilePath = Join-Path $Context.DataRoot "openai-key-$ProfileId.dpapi"
            if (Test-Path -LiteralPath $keyFilePath) { $effectiveKey = Read-ConnectionSecret $keyFilePath }
        }
        if ($effectiveKey -or (Test-SavedOpenAIKey $Context)) {
            Save-ConnectionSettings -Context $Context -Settings $Settings -ApiKey $effectiveKey
        }
    }
    $retState = Get-ConnectionProfiles $Context (Read-ConnectionSettings $Context)
    $retState | Add-Member -NotePropertyName 'LastSavedProfileId' -NotePropertyValue $ProfileId -Force
    return $retState
}

function Remove-ConnectionProfile {
    param($Context, $Settings = $null, [string]$ProfileId)
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $state = Get-ConnectionProfiles $Context $Settings
    $targetProf = $state.Profiles | Where-Object { $_.Id -eq $ProfileId } | Select-Object -First 1
    $remaining = @($state.Profiles | Where-Object { $_.Id -ne $ProfileId })
    if ($remaining.Count -eq @($state.Profiles).Count) {
        throw "找不到要删除的配置 ($ProfileId)。"
    }
    if ($targetProf -and $targetProf.KeyFile) {
        $delKeyPath = Join-Path $Context.DataRoot $targetProf.KeyFile
        if (Test-Path -LiteralPath $delKeyPath) {
            Remove-Item -LiteralPath $delKeyPath -Force -ErrorAction SilentlyContinue
        }
    }
    $targetPlat = if ($targetProf -and $targetProf.Platform) { Resolve-CanonicalPlatform ([string]$targetProf.Platform) } else { 'chatgpt' }
    $newActiveId = $state.ActiveProfileId
    $chatgptRemaining = @($remaining | Where-Object { (Resolve-CanonicalPlatform ([string]$_.Platform)) -eq 'chatgpt' })
    if ($targetPlat -eq 'chatgpt') {
        if ($chatgptRemaining.Count -eq 0) {
            $newActiveId = ''
        } elseif ($newActiveId -eq $ProfileId) {
            $newActiveId = $chatgptRemaining[0].Id
        }
    }
    $activeByPlat = [ordered]@{}
    if ($state.PSObject.Properties['ActiveProfileByPlatform'] -and $state.ActiveProfileByPlatform) {
        foreach ($k in $state.ActiveProfileByPlatform.Keys) {
            $activeByPlat[(Resolve-CanonicalPlatform ([string]$k))] = [string]$state.ActiveProfileByPlatform[$k]
        }
    }
    $activeByPlat['chatgpt'] = $newActiveId
    if ($targetPlat -ne 'chatgpt') {
        $platRem = @($remaining | Where-Object { (Resolve-CanonicalPlatform ([string]$_.Platform)) -eq $targetPlat })
        if ($platRem.Count -eq 0) {
            $activeByPlat.Remove($targetPlat)
        } elseif ($activeByPlat[$targetPlat] -eq $ProfileId) {
            $activeByPlat[$targetPlat] = [string]$platRem[0].Id
        }
    }
    $rawProfiles = @(foreach ($p in $remaining) { ConvertTo-SerializedProfileEntry $p })
    Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $newActiveId -EnabledPlatforms $state.EnabledPlatforms -ActiveProfileByPlatform $activeByPlat -SerializedProfiles $rawProfiles
    return (Get-ConnectionProfiles $Context $Settings)
}

function Select-ConnectionProfile {
    param($Context, $Settings = $null, [string]$ProfileId, [switch]$AutoReconnect)
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $state = Get-ConnectionProfiles $Context $Settings
    $target = $state.Profiles | Where-Object { $_.Id -eq $ProfileId } | Select-Object -First 1
    if (-not $target) { throw "找不到指定的连接配置 ($ProfileId)。" }
    $targetPlat = if ($target.PSObject.Properties['Platform'] -and $target.Platform) { Resolve-CanonicalPlatform ([string]$target.Platform) } else { 'chatgpt' }
    $targetKind = if ($target.PSObject.Properties['Kind'] -and $target.Kind) { ([string]$target.Kind).ToLowerInvariant() } elseif ($targetPlat -eq 'chatgpt') { 'tunnel' } else { 'public_tunnel' }

    $activeByPlat = [ordered]@{}
    if ($state.PSObject.Properties['ActiveProfileByPlatform'] -and $state.ActiveProfileByPlatform) {
        foreach ($k in $state.ActiveProfileByPlatform.Keys) {
            $activeByPlat[(Resolve-CanonicalPlatform ([string]$k))] = [string]$state.ActiveProfileByPlatform[$k]
        }
    }

    if (-not ($targetPlat -eq 'chatgpt' -and $targetKind -eq 'tunnel')) {
        if ($targetKind -ne 'public_tunnel' -and -not $target.HasKey) {
            throw "配置「$($target.Name)」尚未填写 API Key，请先点击修改并粘贴凭据。"
        }
        $activeByPlat[$targetPlat] = $ProfileId
        $rawProfiles = @(foreach ($p in $state.Profiles) {
            $enOverride = if ($p.Id -eq $ProfileId) { $true } else { [bool]$p.Enabled }
            ConvertTo-SerializedProfileEntry -ProfileObj $p -EnabledOverride $enOverride
        })
        Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $state.ActiveProfileId -EnabledPlatforms $state.EnabledPlatforms -ActiveProfileByPlatform $activeByPlat -SerializedProfiles $rawProfiles
        $updatedState = Get-ConnectionProfiles $Context $Settings
        $updatedTarget = $updatedState.Profiles | Where-Object { $_.Id -eq $ProfileId } | Select-Object -First 1
        return [pscustomobject]@{
            ActiveProfile = $updatedTarget
            ProfilesState = $updatedState
            Settings = $Settings
            Message = "已启用「$($target.Name)」配置。"
        }
    }

    if (-not $target.TunnelId -or -not $target.HasKey) {
        throw "配置「$($target.Name)」尚未填写隧道编号或 API Key，请先点击修改并粘贴凭据。"
    }
    $activeByPlat['chatgpt'] = $ProfileId
    $rawProfiles = @(foreach ($p in $state.Profiles) {
        $enOverride = if ($p.Id -eq $ProfileId) { $true } else { [bool]$p.Enabled }
        ConvertTo-SerializedProfileEntry -ProfileObj $p -EnabledOverride $enOverride
    })
    Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $ProfileId -EnabledPlatforms $state.EnabledPlatforms -ActiveProfileByPlatform $activeByPlat -SerializedProfiles $rawProfiles

    $Settings.tunnel_id = $target.TunnelId
    Save-ConnectionSettings -Context $Context -Settings $Settings -ApiKey $target.PlainKey
    $newSettings = Read-ConnectionSettings $Context
    Reset-ConnectionInfraCache
    $reconnectMsg = "已切换至「$($target.Name)」配置。"
    if ($AutoReconnect -and -not $Context.Isolated) {
        Assert-ConnectionTunnelReadyToStart -Context $Context -Settings $newSettings -IgnoreOwnedTunnelPort
        Stop-ConnectionTunnel $Context $newSettings | Out-Null
        $startMsg = Start-ConnectionTunnel $Context $newSettings
        $reconnectMsg = "已自动切换至「$($target.Name)」并重新建立隧道连接（$startMsg）"
    }
    $updatedState = Get-ConnectionProfiles $Context $newSettings
    return [pscustomobject]@{
        ActiveProfile = $target
        ProfilesState = $updatedState
        Settings = $newSettings
        Message = $reconnectMsg
    }
}

function Add-CapsulePlatform {
    param(
        $Context,
        [string]$Platform,
        $Settings = $null
    )
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $rawPlat = if ($Platform) { $Platform.Trim().ToLowerInvariant() } else { '' }
    $plat = if ($rawPlat -eq 'openai') { 'chatgpt' } else { $rawPlat }
    if ($plat -notin $script:AllowedPlatforms) {
        throw "不支持的平台标识：$Platform"
    }
    $state = Get-ConnectionProfiles $Context $Settings
    $enabled = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ep in @($state.EnabledPlatforms)) {
        $epNorm = Resolve-CanonicalPlatform ([string]$ep)
        if ($epNorm -in $script:AllowedPlatforms -and -not $enabled.Contains($epNorm)) { [void]$enabled.Add($epNorm) }
    }
    if (-not $enabled.Contains($plat)) {
        [void]$enabled.Add($plat)
    }
    $activeByPlat = [ordered]@{}
    if ($state.PSObject.Properties['ActiveProfileByPlatform'] -and $state.ActiveProfileByPlatform) {
        foreach ($k in $state.ActiveProfileByPlatform.Keys) {
            $activeByPlat[(Resolve-CanonicalPlatform ([string]$k))] = [string]$state.ActiveProfileByPlatform[$k]
        }
    }
    $platProfiles = @($state.Profiles | Where-Object { (Resolve-CanonicalPlatform ([string]$_.Platform)) -eq $plat })
    $rawProfiles = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in $state.Profiles) {
        $rawProfiles.Add((ConvertTo-SerializedProfileEntry $p))
    }
    if ($platProfiles.Count -eq 0) {
        $newId = "prof_${plat}_default"
        $defUrl = Get-DefaultPlatformBaseUrl $plat $Settings
        $defKind = if ($plat -eq 'chatgpt') { 'tunnel' } else { 'public_tunnel' }
        $defKeyFile = if ($plat -eq 'chatgpt') { "openai-key-$newId.dpapi" } else { "credential-$newId.dpapi" }
        $rawProfiles.Add([pscustomobject]@{
            id = $newId
            name = '默认'
            platform = $plat
            kind = $defKind
            tunnel_id = ''
            base_url = $defUrl
            api_base_url = $defUrl
            key_file = $defKeyFile
            enabled = $false
        })
        $activeByPlat[$plat] = $newId
    } elseif (-not $activeByPlat.Contains($plat) -or -not $activeByPlat[$plat]) {
        $activeByPlat[$plat] = [string]$platProfiles[0].Id
    }
    Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $state.ActiveProfileId -EnabledPlatforms ($enabled.ToArray()) -ActiveProfileByPlatform $activeByPlat -SerializedProfiles ($rawProfiles.ToArray())
    return (Get-ConnectionProfiles $Context $Settings)
}

function Set-ConnectionProfileEnabled {
    param(
        $Context,
        $Settings = $null,
        [string]$ProfileId,
        [bool]$Enabled = $false
    )
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $state = Get-ConnectionProfiles $Context $Settings
    $target = $state.Profiles | Where-Object { $_.Id -eq $ProfileId } | Select-Object -First 1
    if (-not $target) { throw "找不到指定的平台配置 ($ProfileId)。" }
    $activeByPlat = [ordered]@{}
    if ($state.PSObject.Properties['ActiveProfileByPlatform'] -and $state.ActiveProfileByPlatform) {
        foreach ($k in $state.ActiveProfileByPlatform.Keys) {
            $activeByPlat[(Resolve-CanonicalPlatform ([string]$k))] = [string]$state.ActiveProfileByPlatform[$k]
        }
    }
    $targetPlat = if ($target.PSObject.Properties['Platform'] -and $target.Platform) { Resolve-CanonicalPlatform ([string]$target.Platform) } else { 'chatgpt' }
    if ($Enabled -and $targetPlat -ne 'chatgpt') {
        $activeByPlat[$targetPlat] = $ProfileId
    }
    $rawProfiles = @(foreach ($p in $state.Profiles) {
        $enOverride = if ($p.Id -eq $ProfileId) { [bool]$Enabled } else { [bool]$p.Enabled }
        ConvertTo-SerializedProfileEntry -ProfileObj $p -EnabledOverride $enOverride
    })
    Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $state.ActiveProfileId -EnabledPlatforms $state.EnabledPlatforms -ActiveProfileByPlatform $activeByPlat -SerializedProfiles $rawProfiles
    return (Get-ConnectionProfiles $Context $Settings)
}

function Test-PlatformConnectionProfile {
    param(
        $Context,
        $Settings = $null,
        [string]$ProfileId
    )
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $state = Get-ConnectionProfiles $Context $Settings
    $target = $state.Profiles | Where-Object { $_.Id -eq $ProfileId } | Select-Object -First 1
    if (-not $target) { throw "找不到指定的平台配置 ($ProfileId)。" }
    $rawKey = [string]$target.PlainKey
    if (-not $target.HasKey -or [string]::IsNullOrWhiteSpace($rawKey)) {
        throw "配置「$($target.Name)」尚未填写 API Key，请先点击右侧箭头展开并粘贴密钥。"
    }
    $effUrl = if ($target.BaseUrl -and $target.BaseUrl.Trim()) { $target.BaseUrl.Trim() } else { Get-DefaultPlatformBaseUrl $target.Platform $Settings }
    if ($effUrl -notmatch '^https?://') {
        throw "接入点地址 ($effUrl) 格式不正确，请填写以 https:// 开头的接口地址。"
    }
    $plat = Resolve-CanonicalPlatform ([string]$target.Platform)
    $trimmedBase = $effUrl.TrimEnd('/')
    $probeUrl = if ($trimmedBase -match '/(models|healthz)$') {
        $trimmedBase
    } elseif ($plat -eq 'gemini') {
        if ($trimmedBase -match '/v1beta$') { "$trimmedBase/models" } else { "$trimmedBase/v1beta/models" }
    } else {
        if ($trimmedBase -match '/v1$') { "$trimmedBase/models" } else { "$trimmedBase/v1/models" }
    }
    $statusCode = 0
    try {
        $req = [System.Net.HttpWebRequest]::Create($probeUrl)
        $req.Method = 'GET'
        $req.Timeout = 4500
        $req.ReadWriteTimeout = 4500
        $req.UserAgent = 'RelayStudio-ConnectivityProbe/1.0'
        if ($plat -eq 'claude') {
            $req.Headers.Add('x-api-key', $rawKey.Trim())
            $req.Headers.Add('anthropic-version', '2023-06-01')
        } elseif ($plat -eq 'gemini') {
            $req.Headers.Add('x-goog-api-key', $rawKey.Trim())
        } else {
            $req.Headers.Add('Authorization', 'Bearer ' + $rawKey.Trim())
        }
        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        try {
            $statusCode = [int]$resp.StatusCode
        } finally {
            $resp.Close()
        }
    } catch [System.Net.WebException] {
        $webEx = $_.Exception
        if ($webEx.Response -is [System.Net.HttpWebResponse]) {
            $errResp = [System.Net.HttpWebResponse]$webEx.Response
            $statusCode = [int]$errResp.StatusCode
            $errResp.Close()
            throw "「$($target.Name)」接口连接未通过 (HTTP $statusCode)：请检查 API Key 权限或接口地址 ($effUrl)。"
        }
        throw "无法连接到「$($target.Name)」接口 ($effUrl)：$($webEx.Message)"
    } catch {
        throw "无法连接到「$($target.Name)」接口 ($effUrl)：$($_.Exception.Message)"
    }
    if ($statusCode -lt 200 -or $statusCode -ge 300) {
        throw "「$($target.Name)」接口返回异常状态码 (HTTP $statusCode · $effUrl)。"
    }
    return [pscustomobject]@{
        Ok = $true
        StatusCode = $statusCode
        ProfileId = $target.Id
        Platform = $target.Platform
        BaseUrl = $effUrl
        ProbeUrl = $probeUrl
        Message = "✓ 「$($target.Name)」接口连通正常 (HTTP $statusCode · $effUrl)"
    }
}

function Remove-CapsulePlatform {
    param(
        $Context,
        [string]$Platform,
        $Settings = $null
    )
    if (-not $Settings) { $Settings = Read-ConnectionSettings $Context }
    $rawPlat = if ($Platform) { $Platform.Trim().ToLowerInvariant() } else { '' }
    $plat = if ($rawPlat -eq 'openai') { 'chatgpt' } else { $rawPlat }
    $state = Get-ConnectionProfiles $Context $Settings
    if (-not $plat -or $plat -eq 'chatgpt') {
        return $state
    }
    $enabled = @($state.EnabledPlatforms | Where-Object { (Resolve-CanonicalPlatform ([string]$_)) -ne $plat })
    if ($enabled.Count -eq 0) { $enabled = @('chatgpt') }
    $activeByPlat = [ordered]@{}
    if ($state.PSObject.Properties['ActiveProfileByPlatform'] -and $state.ActiveProfileByPlatform) {
        foreach ($k in $state.ActiveProfileByPlatform.Keys) {
            $activeByPlat[(Resolve-CanonicalPlatform ([string]$k))] = [string]$state.ActiveProfileByPlatform[$k]
        }
    }
    $rawProfiles = @(foreach ($p in $state.Profiles) { ConvertTo-SerializedProfileEntry $p })
    Write-ConnectionProfilesStorePayload -Context $Context -ActiveProfileId $state.ActiveProfileId -EnabledPlatforms $enabled -ActiveProfileByPlatform $activeByPlat -SerializedProfiles $rawProfiles
    return (Get-ConnectionProfiles $Context $Settings)
}

function Get-StudioHubAuthHeaders {
    param($Context)
    $tok = if ($env:RELAYSTUDIO_LOCAL_TOKEN) { ([string]$env:RELAYSTUDIO_LOCAL_TOKEN).Trim() } else { '' }
    if (-not $tok -and $Context -and $Context.PSObject.Properties['DataRoot'] -and $Context.DataRoot) {
        $tokFile = Join-Path $Context.DataRoot 'studio-local.token'
        if (Test-Path -LiteralPath $tokFile) {
            try { $tok = (Read-Utf8File -Path $tokFile).Trim() } catch { $tok = '' }
        }
    }
    if ($tok) { return @{ 'X-Studio-Token' = $tok } }
    return @{}
}

function Invoke-StudioHubSnapshot {
    param($Context, [string]$SinceRev = '')
    if (-not $Context) { return $null }
    $baseUri = Get-StudioHubBaseUrl $Context
    if (-not $baseUri) { return $null }
    if (-not (Test-LocalUrlPortOpen $baseUri)) { return $null }
    $snapUri = if ($SinceRev) {
        "$baseUri/studio/snapshot?since_sig=$([Uri]::EscapeDataString($SinceRev))"
    } else {
        "$baseUri/studio/snapshot"
    }
    $hdrs = Get-StudioHubAuthHeaders $Context
    $resp = Invoke-LocalHttpJson -Uri $snapUri -Method 'GET' -Headers $hdrs -TimeoutMs 2000
    if ($resp -and $resp.PSObject.Properties['ok'] -and $resp.ok) { return $resp }
    return $null
}

function Invoke-StudioHubQueueDigest {
    param($Context, [string]$SinceRev = '')
    if (-not $Context) { return $null }
    $baseUri = Get-StudioHubBaseUrl $Context
    if (-not $baseUri) { return $null }
    if (-not (Test-LocalUrlPortOpen $baseUri)) { return $null }
    $digestUri = if ($SinceRev) {
        "$baseUri/studio/queue-digest?since_rev=$([Uri]::EscapeDataString($SinceRev))"
    } else {
        "$baseUri/studio/queue-digest"
    }
    $hdrs = Get-StudioHubAuthHeaders $Context
    $resp = Invoke-LocalHttpJson -Uri $digestUri -Method 'GET' -Headers $hdrs -TimeoutMs 1000
    if ($resp -and $resp.PSObject.Properties['ok'] -and $resp.ok) { return $resp }
    return $null
}

function Invoke-StudioHubAction {
    param($Context, [hashtable]$Payload)
    if (-not $Context) { return $null }
    $baseUri = Get-StudioHubBaseUrl $Context
    if (-not $baseUri) { return $null }
    if (-not (Test-LocalUrlPortOpen $baseUri)) { return $null }
    $hdrs = Get-StudioHubAuthHeaders $Context
    try {
        $json = ConvertTo-JsonSafe -InputObject $Payload -Depth 32
        $resp = Invoke-LocalHttpJson -Uri "$baseUri/studio/action" -Method 'POST' -Headers $hdrs -JsonBody $json -TimeoutMs 3000
        if ($resp -and $resp.PSObject.Properties['ok'] -and $resp.ok) { return $resp }
    } catch { }
    return $null
}

function Get-TaskRegistryPath {
    param($Context)
    if ($Context -and $Context.PSObject.Properties['TaskRegistryPath'] -and $Context.TaskRegistryPath) {
        return [string]$Context.TaskRegistryPath
    }
    return (Join-Path $Context.DataRoot 'task-registry.json')
}

function Get-LocalTaskRegistry {
    param($Context)
    $path = Get-TaskRegistryPath $Context
    if ($path -and (Test-Path -LiteralPath $path)) {
        try {
            $obj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
            if ($obj -and $obj.PSObject.Properties['tasks'] -and $obj.tasks) {
                return $obj
            }
        } catch { }
    }
    return [pscustomobject]@{
        schema_version = 1
        tasks = [pscustomobject]@{}
    }
}

function Save-LocalTaskRegistry {
    param($Context, $Registry)
    $path = Get-TaskRegistryPath $Context
    if (-not $path) { return }
    $json = ConvertTo-Json -InputObject $Registry -Depth 32
    Write-AtomicConnectionText $path $json
}

function Add-LocalRetireAction {
    param(
        $Context,
        [string]$TaskId,
        [string]$ConvUuid,
        [string]$BrowserProfile = '',
        [string]$ProjectPrefix = '',
        [ValidateSet('archive','unarchive','delete')][string]$Operation = 'archive',
        [switch]$StopBeforeAction,
        [switch]$CloseTab
    )
    if (-not $Context -or -not $ConvUuid) { return }
    try {
        $state = Get-WebBridgeState $Context
        $actions = New-Object 'System.Collections.Generic.List[object]'
        $alreadyQueued = $false
        if ($state.PSObject.Properties['retire_actions'] -and $state.retire_actions) {
            foreach ($ra in @($state.retire_actions)) {
                if (-not $ra) { continue }
                $raOp = if ($ra.PSObject.Properties['operation'] -and $ra.operation) { [string]$ra.operation } else { 'archive' }
                if ([string]$ra.conv_uuid -eq $ConvUuid -and [string]$ra.status -eq 'pending' -and $raOp -eq $Operation) {
                    $alreadyQueued = $true
                }
                [void]$actions.Add($ra)
            }
        }
        if (-not $alreadyQueued) {
            [void]$actions.Add([pscustomobject]@{
                id = 'ret_' + ([guid]::NewGuid().ToString('N').Substring(0, 10))
                session_key = $TaskId
                conv_uuid = $ConvUuid
                browser_profile = $BrowserProfile
                project_prefix = $ProjectPrefix
                operation = $Operation
                stop_before_archive = [bool]$StopBeforeAction
                stop_before_action = [bool]$StopBeforeAction
                close_tab = [bool]$CloseTab
                status = 'pending'
                created_at = [DateTimeOffset]::UtcNow.ToString('o')
            })
            if ($actions.Count -gt 50) {
                $actions = New-Object 'System.Collections.Generic.List[object]' (,($actions | Select-Object -Last 50))
            }
            $state | Add-Member -NotePropertyName 'retire_actions' -NotePropertyValue $actions.ToArray() -Force
            Save-WebBridgeState $Context $state
        }
    } catch { }
}

function Get-TaskArchiveOverrides {
    param($Context)
    $result = @{}
    $path = if ($Context.PSObject.Properties.Name -contains 'TaskArchivesPath' -and $Context.TaskArchivesPath) {
        $Context.TaskArchivesPath
    } else {
        Join-Path $Context.DataRoot 'task-archives.json'
    }
    if (Test-Path -LiteralPath $path) {
        try {
            $obj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
            if ($obj -and $obj.PSObject.Properties.Name -contains 'overrides' -and $obj.overrides) {
                foreach ($p in $obj.overrides.PSObject.Properties) {
                    if ($p.Value -and [string]$p.Value -ne 'deleted') { $result[$p.Name] = [string]$p.Value }
                }
            }
        } catch { }
    }
    $reg = Get-LocalTaskRegistry $Context
    if ($reg -and $reg.tasks) {
        foreach ($tp in $reg.tasks.PSObject.Properties) {
            if ($tp.Value -and $tp.Value.PSObject.Properties['lifecycle'] -and $tp.Value.lifecycle) {
                $lc = [string]$tp.Value.lifecycle
                if ($lc -eq 'archived') {
                    $result[$tp.Name] = 'archived'
                } elseif ($lc -in @('active', 'completed') -and (-not $result.ContainsKey($tp.Name))) {
                    $result[$tp.Name] = $lc
                }
            }
        }
    }
    return $result
}

function Get-TaskArchiveTimestamps {
    param($Context)
    $result = @{}
    $path = if ($Context.PSObject.Properties.Name -contains 'TaskArchivesPath' -and $Context.TaskArchivesPath) {
        $Context.TaskArchivesPath
    } else {
        Join-Path $Context.DataRoot 'task-archives.json'
    }
    if (Test-Path -LiteralPath $path) {
        try {
            $obj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
            if ($obj -and $obj.PSObject.Properties.Name -contains 'archived_at' -and $obj.archived_at) {
                foreach ($p in $obj.archived_at.PSObject.Properties) {
                    if ($p.Value) {
                        $dto = ConvertTo-LocalDateTimeOffset $p.Value $null
                        if ($dto) { $result[$p.Name] = $dto }
                    }
                }
            }
        } catch { }
    }
    return $result
}

function Set-TaskArchiveState {
    param($Context, [string]$TaskId, [ValidateSet('archived','active','completed','auto')][string]$State)
    if (-not $TaskId) { return }
    $effState = if ($State -eq 'auto') { 'active' } else { $State }
    $hubResp = Invoke-StudioHubAction -Context $Context -Payload @{ action = 'set_archive_state'; task_id = $TaskId; session_key = $TaskId; state = $effState }
    if ($hubResp -and $hubResp.ok) { return }
    $nowIso = [DateTimeOffset]::UtcNow.ToString('o')
    $path = if ($Context.PSObject.Properties.Name -contains 'TaskArchivesPath' -and $Context.TaskArchivesPath) {
        $Context.TaskArchivesPath
    } else {
        Join-Path $Context.DataRoot 'task-archives.json'
    }
    $overrides = Get-TaskArchiveOverrides $Context
    $archivedAtRaw = @{}
    if (Test-Path -LiteralPath $path) {
        try {
            $obj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
            if ($obj -and $obj.PSObject.Properties.Name -contains 'archived_at' -and $obj.archived_at) {
                foreach ($p in $obj.archived_at.PSObject.Properties) {
                    if ($p.Value) { $archivedAtRaw[$p.Name] = ConvertTo-IsoDateText $p.Value }
                }
            }
        } catch { }
    }
    if ($State -eq 'auto') {
        [void]$overrides.Remove($TaskId)
        [void]$archivedAtRaw.Remove($TaskId)
    } else {
        $overrides[$TaskId] = $effState
        if ($effState -eq 'archived') {
            $archivedAtRaw[$TaskId] = $nowIso
        } else {
            [void]$archivedAtRaw.Remove($TaskId)
        }
    }
    $ordered = [ordered]@{}
    foreach ($k in ($overrides.Keys | Sort-Object)) { $ordered[$k] = $overrides[$k] }
    $orderedTs = [ordered]@{}
    foreach ($k in ($archivedAtRaw.Keys | Sort-Object)) { $orderedTs[$k] = $archivedAtRaw[$k] }
    $payload = ConvertTo-Json -InputObject ([pscustomobject]@{
        schema_version = 2
        overrides = [pscustomobject]$ordered
        archived_at = [pscustomobject]$orderedTs
    }) -Depth 32
    Write-AtomicConnectionText $path $payload

    # Sync Ledger 1 (data\task-registry.json) & cloud retire_actions in offline fallback
    $reg = Get-LocalTaskRegistry $Context
    if (-not ($reg.PSObject.Properties['tasks'] -and $reg.tasks)) {
        $reg | Add-Member -NotePropertyName 'tasks' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $entry = if ($reg.tasks.PSObject.Properties[$TaskId]) { $reg.tasks.$TaskId } else { $null }
    if (-not $entry) {
        $entry = [pscustomobject]@{
            task_id = $TaskId
            title = ''
            lifecycle = $effState
            created_at = $nowIso
            updated_at = $nowIso
            completed_at = $null
            archived_at = $null
            archive_reason = $null
            active_binding = $null
            retired_sessions = @()
        }
        $reg.tasks | Add-Member -NotePropertyName $TaskId -NotePropertyValue $entry -Force
    }
    $entry | Add-Member -NotePropertyName 'lifecycle' -NotePropertyValue $effState -Force
    $entry | Add-Member -NotePropertyName 'updated_at' -NotePropertyValue $nowIso -Force
    if ($effState -eq 'archived') {
        $entry | Add-Member -NotePropertyName 'archived_at' -NotePropertyValue $nowIso -Force
        $entry | Add-Member -NotePropertyName 'archive_reason' -NotePropertyValue 'manual' -Force
    } elseif ($effState -eq 'completed') {
        $entry | Add-Member -NotePropertyName 'completed_at' -NotePropertyValue $nowIso -Force
    } else {
        $entry | Add-Member -NotePropertyName 'archived_at' -NotePropertyValue $null -Force
        $entry | Add-Member -NotePropertyName 'archive_reason' -NotePropertyValue $null -Force
    }
    Save-LocalTaskRegistry $Context $reg

    try {
        $wb = Get-WebBridgeState $Context
        $bind = if ($wb.PSObject.Properties['session_bindings'] -and $wb.session_bindings -and $wb.session_bindings.PSObject.Properties[$TaskId]) { $wb.session_bindings.$TaskId } else { $null }
        $primaryUuid = if ($entry.active_binding -and $entry.active_binding.PSObject.Properties['conv_uuid'] -and $entry.active_binding.conv_uuid) {
            [string]$entry.active_binding.conv_uuid
        } elseif ($bind -and $bind.PSObject.Properties['conv_uuid'] -and $bind.conv_uuid) {
            [string]$bind.conv_uuid
        } else { '' }
        $bProf = if ($bind -and $bind.PSObject.Properties['browser_profile'] -and $bind.browser_profile) { [string]$bind.browser_profile } else { '' }
        $pPref = if ($bind -and $bind.PSObject.Properties['project_prefix'] -and $bind.project_prefix) { [string]$bind.project_prefix } else { '' }
        if ($effState -eq 'archived') {
            if ($primaryUuid) {
                Add-LocalRetireAction -Context $Context -TaskId $TaskId -ConvUuid $primaryUuid -BrowserProfile $bProf -ProjectPrefix $pPref -Operation 'archive' -StopBeforeAction -CloseTab
            }
            if ($bind -and $bind.PSObject.Properties['retired_uuids'] -and $bind.retired_uuids) {
                foreach ($ru in @($bind.retired_uuids)) {
                    if ($ru) {
                        Add-LocalRetireAction -Context $Context -TaskId $TaskId -ConvUuid ([string]$ru) -BrowserProfile $bProf -ProjectPrefix $pPref -Operation 'archive' -StopBeforeAction -CloseTab
                    }
                }
            }
        } elseif ($effState -eq 'active' -and $primaryUuid) {
            Add-LocalRetireAction -Context $Context -TaskId $TaskId -ConvUuid $primaryUuid -BrowserProfile $bProf -ProjectPrefix $pPref -Operation 'unarchive'
        }
    } catch { }
}

function Remove-ArchivedTaskSession {
    param($Context, [string]$SessionKey, [switch]$PhysicalPurge, $Settings = $null)
    if (-not $SessionKey) {
        return [pscustomobject]@{ SessionKey = ''; PurgedTaskFile = $false; CleanedState = $false }
    }
    $hubResp = Invoke-StudioHubAction -Context $Context -Payload @{ action = 'delete_session'; session_key = $SessionKey; physical_purge = $true }
    if ($hubResp -and $hubResp.ok) {
        $purged = if ($hubResp.PSObject.Properties['purged_task_file']) {
            [bool]$hubResp.purged_task_file
        } elseif ($hubResp.PSObject.Properties['purged_files']) {
            (@($hubResp.purged_files).Count -gt 0)
        } else { $true }
        return [pscustomobject]@{
            SessionKey = $SessionKey
            PurgedTaskFile = $purged
            CleanedState = $true
        }
    }
    $tasksDir = ''
    if ($Context.PSObject.Properties.Name -contains 'TasksRoot' -and $Context.TasksRoot) {
        $tasksDir = $Context.TasksRoot
    } elseif (-not $Context.Isolated -and $Settings -and ($Settings.PSObject.Properties.Name -contains 'runtime_root') -and $Settings.runtime_root) {
        foreach ($cand in @(
            (Join-Path $Settings.runtime_root 'engine-data\tasks'),
            (Join-Path $Settings.runtime_root 'data\tasks'),
            $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'engine-data\tasks' } else { '' })
        )) {
            if ($cand -and (Test-Path -LiteralPath $cand)) { $tasksDir = $cand; break }
        }
    } elseif (-not $Context.Isolated -and $PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'engine-data\tasks'))) {
        $tasksDir = Join-Path $PSScriptRoot 'engine-data\tasks'
    }

    $purgedTaskFile = $false
    if ($tasksDir -and (Test-Path -LiteralPath $tasksDir)) {
        $tFile = Join-Path $tasksDir "$SessionKey.json"
        if (Test-Path -LiteralPath $tFile) {
            try {
                Remove-Item -LiteralPath $tFile -Force -ErrorAction Stop
                $purgedTaskFile = $true
            } catch { }
        }
    }

    # Collect bound and retired conv_uuids before removing registry/binding entries so we can enqueue cloud delete
    $uuidsToDelete = New-Object 'System.Collections.Generic.List[object]'
    $reg = Get-LocalTaskRegistry $Context
    if ($reg -and $reg.tasks -and $reg.tasks.PSObject.Properties[$SessionKey]) {
        $tEntry = $reg.tasks.$SessionKey
        if ($tEntry.PSObject.Properties['active_binding'] -and $tEntry.active_binding -and $tEntry.active_binding.PSObject.Properties['conv_uuid'] -and $tEntry.active_binding.conv_uuid) {
            [void]$uuidsToDelete.Add([pscustomobject]@{
                ConvUuid = [string]$tEntry.active_binding.conv_uuid
                BrowserProfile = $(if ($tEntry.active_binding.PSObject.Properties['browser_profile']) { [string]$tEntry.active_binding.browser_profile } else { '' })
                ProjectPrefix = $(if ($tEntry.active_binding.PSObject.Properties['project_prefix']) { [string]$tEntry.active_binding.project_prefix } else { '' })
            })
        }
        if ($tEntry.PSObject.Properties['retired_sessions'] -and $tEntry.retired_sessions) {
            foreach ($rs in @($tEntry.retired_sessions)) {
                if ($rs -and $rs.PSObject.Properties['conv_uuid'] -and $rs.conv_uuid) {
                    [void]$uuidsToDelete.Add([pscustomobject]@{
                        ConvUuid = [string]$rs.conv_uuid
                        BrowserProfile = $(if ($rs.PSObject.Properties['browser_profile']) { [string]$rs.browser_profile } else { '' })
                        ProjectPrefix = $(if ($rs.PSObject.Properties['project_prefix']) { [string]$rs.project_prefix } else { '' })
                    })
                }
            }
        }
        $reg.tasks.PSObject.Properties.Remove($SessionKey)
        Save-LocalTaskRegistry $Context $reg
    }

    $archPath = if ($Context.PSObject.Properties.Name -contains 'TaskArchivesPath' -and $Context.TaskArchivesPath) {
        $Context.TaskArchivesPath
    } else {
        Join-Path $Context.DataRoot 'task-archives.json'
    }
    $overrides = @{}
    $archivedAtRaw = @{}
    if (Test-Path -LiteralPath $archPath) {
        try {
            $obj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $archPath)
            if ($obj -and $obj.PSObject.Properties.Name -contains 'overrides' -and $obj.overrides) {
                foreach ($p in $obj.overrides.PSObject.Properties) {
                    if ($p.Value -and [string]$p.Value -ne 'deleted') { $overrides[$p.Name] = [string]$p.Value }
                }
            }
            if ($obj -and $obj.PSObject.Properties.Name -contains 'archived_at' -and $obj.archived_at) {
                foreach ($p in $obj.archived_at.PSObject.Properties) {
                    if ($p.Value) { $archivedAtRaw[$p.Name] = ConvertTo-IsoDateText $p.Value }
                }
            }
        } catch { }
    }
    [void]$overrides.Remove($SessionKey)
    [void]$archivedAtRaw.Remove($SessionKey)
    $ordered = [ordered]@{}
    foreach ($k in ($overrides.Keys | Sort-Object)) { $ordered[$k] = $overrides[$k] }
    $orderedTs = [ordered]@{}
    foreach ($k in ($archivedAtRaw.Keys | Sort-Object)) { $orderedTs[$k] = $archivedAtRaw[$k] }
    Write-AtomicConnectionText $archPath (ConvertTo-Json -InputObject ([pscustomobject]@{
        schema_version = 2
        overrides = [pscustomobject]$ordered
        archived_at = [pscustomobject]$orderedTs
    }) -Depth 32)

    Set-SessionAlias -Context $Context -SessionKey $SessionKey -Title ''

    try {
        $state = Get-WebBridgeState $Context
        $wbChanged = $false
        if ($state.PSObject.Properties['session_bindings'] -and $state.session_bindings -and $state.session_bindings.PSObject.Properties[$SessionKey]) {
            $bind = $state.session_bindings.$SessionKey
            $bProf = if ($bind -and $bind.PSObject.Properties['browser_profile'] -and $bind.browser_profile) { [string]$bind.browser_profile } else { '' }
            $pPref = if ($bind -and $bind.PSObject.Properties['project_prefix'] -and $bind.project_prefix) { [string]$bind.project_prefix } else { '' }
            if ($bind -and $bind.PSObject.Properties['conv_uuid'] -and $bind.conv_uuid) {
                [void]$uuidsToDelete.Add([pscustomobject]@{ ConvUuid = [string]$bind.conv_uuid; BrowserProfile = $bProf; ProjectPrefix = $pPref })
            }
            if ($bind -and $bind.PSObject.Properties['retired_uuids'] -and $bind.retired_uuids) {
                foreach ($ru in @($bind.retired_uuids)) {
                    if ($ru) {
                        [void]$uuidsToDelete.Add([pscustomobject]@{ ConvUuid = [string]$ru; BrowserProfile = $bProf; ProjectPrefix = $pPref })
                    }
                }
            }
            $state.session_bindings.PSObject.Properties.Remove($SessionKey)
            $wbChanged = $true
        }
        if ($state.PSObject.Properties['breakers'] -and $state.breakers -and $state.breakers.PSObject.Properties[$SessionKey]) {
            $state.breakers.PSObject.Properties.Remove($SessionKey)
            $wbChanged = $true
        }
        if ($state.PSObject.Properties['breaker'] -and $state.breaker -and $state.breaker.PSObject.Properties[$SessionKey]) {
            $state.breaker.PSObject.Properties.Remove($SessionKey)
            $wbChanged = $true
        }
        if ($state.PSObject.Properties['queue'] -and $state.queue) {
            $filteredQ = @($state.queue | Where-Object { $_ -and $_.session_key -ne $SessionKey })
            if ($filteredQ.Count -ne @($state.queue).Count) {
                $state.queue = $filteredQ
                $wbChanged = $true
            }
        }
        if ($state.PSObject.Properties['outbox'] -and $state.outbox) {
            $filteredO = @($state.outbox | Where-Object { $_ -and $_.session_key -ne $SessionKey })
            if ($filteredO.Count -ne @($state.outbox).Count) {
                $state.outbox = $filteredO
                $wbChanged = $true
            }
        }
        if ($wbChanged) { Save-WebBridgeState $Context $state }
        foreach ($ud in $uuidsToDelete) {
            if ($ud -and $ud.ConvUuid) {
                Add-LocalRetireAction -Context $Context -TaskId $SessionKey -ConvUuid $ud.ConvUuid -BrowserProfile $ud.BrowserProfile -ProjectPrefix $ud.ProjectPrefix -Operation 'delete' -StopBeforeAction -CloseTab
            }
        }
    } catch { }

    $logPath = Join-Path (Join-Path $Context.DataRoot 'logs') 'tunnel.out.log'
    if (Test-Path -LiteralPath $logPath) {
        try {
            $fullLogPath = Resolve-FullPath $logPath
            $lines = @([IO.File]::ReadAllLines($fullLogPath, (New-Object System.Text.UTF8Encoding($false))) | Where-Object { $_ -notmatch [regex]::Escape($SessionKey) })
            Write-AtomicConnectionText $fullLogPath (($lines -join "`r`n") + $(if ($lines.Count -gt 0) { "`r`n" } else { '' }))
            if ((Get-Variable -Name 'TunnelLogTailCache' -Scope Script -ErrorAction SilentlyContinue) -and $script:TunnelLogTailCache -and $script:TunnelLogTailCache.ContainsKey($logPath)) {
                [void]$script:TunnelLogTailCache.Remove($logPath)
            }
        } catch { }
    }

    return [pscustomobject]@{
        SessionKey = $SessionKey
        PurgedTaskFile = $purgedTaskFile
        CleanedState = $true
    }
}

function Invoke-PurgeArchivedSession {
    param($Context, [string]$SessionKey, [switch]$PhysicalPurge, $Settings = $null)
    return (Remove-ArchivedTaskSession -Context $Context -SessionKey $SessionKey -PhysicalPurge -Settings $Settings)
}

function Clear-AllArchivedSessions {
    param($Context, $ArchivedSessions = @(), [switch]$PhysicalPurge, $Settings = $null)
    $overrides = Get-TaskArchiveOverrides $Context
    $clearedKeys = New-Object 'System.Collections.Generic.List[string]'
    $previousStates = @{}
    foreach ($ar in @($ArchivedSessions)) {
        $k = if ($ar -is [string]) { $ar } elseif ($ar -and $ar.PSObject.Properties['SessionKey']) { [string]$ar.SessionKey } else { '' }
        if ($k) {
            $previousStates[$k] = if ($overrides.ContainsKey($k)) { $overrides[$k] } else { 'archived' }
            if (-not $clearedKeys.Contains($k)) { $clearedKeys.Add($k) }
        }
    }
    foreach ($existingKey in @($overrides.Keys)) {
        if ($overrides[$existingKey] -eq 'archived' -and -not $clearedKeys.Contains($existingKey)) {
            $previousStates[$existingKey] = 'archived'
            $clearedKeys.Add($existingKey)
        }
    }
    $hubClearResp = Invoke-StudioHubAction -Context $Context -Payload @{
        action = 'clear_archived'
        physical_purge = $true
        session_keys = $clearedKeys.ToArray()
    }
    if ($hubClearResp -and $hubClearResp.ok) {
        $purgedCnt = if ($hubClearResp.PSObject.Properties['purged']) { @($hubClearResp.purged).Count } else { $clearedKeys.Count }
        return [pscustomobject]@{
            ClearedCount = [Math]::Max($clearedKeys.Count, $purgedCnt)
            ClearedKeys = $clearedKeys.ToArray()
            PreviousStates = $previousStates
            PurgedFileCount = $purgedCnt
        }
    }
    $purgedFiles = 0
    foreach ($ck in $clearedKeys) {
        $pr = Remove-ArchivedTaskSession -Context $Context -SessionKey $ck -PhysicalPurge -Settings $Settings
        if ($pr.PurgedTaskFile) { $purgedFiles++ }
    }
    return [pscustomobject]@{
        ClearedCount = $clearedKeys.Count
        ClearedKeys = $clearedKeys.ToArray()
        PreviousStates = $previousStates
        PurgedFileCount = $purgedFiles
    }
}

function Invoke-PurgeAllArchivedSessions {
    param($Context, $ArchivedSessions = @(), [switch]$PhysicalPurge, $Settings = $null)
    return (Clear-AllArchivedSessions -Context $Context -ArchivedSessions $ArchivedSessions -PhysicalPurge -Settings $Settings)
}

function Get-ProviderAvailableModels {
    param($State, [string]$Provider = 'chatgpt')
    $Provider = Resolve-CanonicalPlatform $Provider
    if ($State -and $State.PSObject.Properties['available_models_by_provider'] -and $State.available_models_by_provider) {
        if ($State.available_models_by_provider.PSObject.Properties[$Provider]) { return @($State.available_models_by_provider.$Provider) }
        return @()
    }
    if ($Provider -eq 'chatgpt' -and $State) { return @($State.available_models) }
    return @()
}

function Get-WebRoomProvider {
    param($Record)
    if ($Record -and $Record.PSObject.Properties['provider'] -and $Record.provider) {
        return (Resolve-CanonicalPlatform ([string]$Record.provider))
    }
    if ($Record -and $Record.PSObject.Properties['url']) {
        if ([string]$Record.url -match '^https://gemini\.google\.com/') { return 'gemini' }
        if ([string]$Record.url -match '^https://claude\.ai/') { return 'claude' }
    }
    return 'chatgpt'
}

function Get-WebRoomUrl {
    param($Record, [string]$Room = '', [string]$ProjectPrefix = '')
    $provider = Get-WebRoomProvider $Record
    $roomPart = [uri]::EscapeDataString($Room)
    switch ($provider) {
        'gemini' { if ($Room) { return "https://gemini.google.com/app/$roomPart" }; return 'https://gemini.google.com/app' }
        'claude' { if ($Room) { return "https://claude.ai/chat/$roomPart" }; return 'https://claude.ai/new' }
        default { $base = if ($ProjectPrefix) { $ProjectPrefix.TrimEnd('/') } else { 'https://chatgpt.com' }; if ($Room) { return "$base/c/$roomPart" }; return $base }
    }
}

function Format-RelayLandingUrl {
    param(
        [string]$BaseUrl = '',
        [string]$Provider = '',
        [string]$ProjectPrefix = ''
    )
    if (-not $BaseUrl) {
        if ($Provider) {
            $BaseUrl = Get-WebRoomUrl -Record ([pscustomobject]@{ provider = $Provider }) -ProjectPrefix $ProjectPrefix
        } else {
            $BaseUrl = 'https://chatgpt.com'
        }
    }
    $clean = ([string]$BaseUrl).Trim().TrimEnd('/')
    if (-not $clean) { return 'https://chatgpt.com/' }
    if ($clean -match '^https://chatgpt\.com$' -or $clean -match '/g/g-p-[a-zA-Z0-9_-]+$') {
        return "$clean/"
    }
    return $clean
}

function Format-RelayHandoverUrl {
    param(
        [string]$BaseUrl = '',
        [string]$MsgId = '',
        [string]$ModelSlug = '',
        [string]$BrowserProfile = '',
        [string]$Provider = '',
        [string]$SessionKey = '',
        [string]$TargetModel = ''
    )
    if (-not $BaseUrl) {
        if ($Provider) {
            $BaseUrl = Get-WebRoomUrl -Record ([pscustomobject]@{ provider = $Provider })
        } else {
            $BaseUrl = 'https://chatgpt.com'
        }
    }
    $prefix = Format-RelayLandingUrl $BaseUrl
    $effModel = if ($ModelSlug) { $ModelSlug } elseif ($TargetModel -and $TargetModel -notin @('inherit', 'auto')) { $TargetModel } else { '' }
    $qs = New-Object 'System.Collections.Generic.List[string]'
    if ($effModel -and -not $MsgId -and $SessionKey) {
        $qs.Add("model=$effModel")
    }
    $qs.Add('relay_handover=1')
    if ($MsgId) { $qs.Add("msg_id=$MsgId") }
    if ($SessionKey) { $qs.Add("session_key=$SessionKey") }
    if ($effModel -and ($MsgId -or -not $SessionKey)) { $qs.Add("model=$effModel") }
    if ($BrowserProfile) { $qs.Add('relay_profile=' + [Uri]::EscapeDataString($BrowserProfile)) }
    return "$($prefix)?" + ($qs -join '&')
}

function Get-VerifiedBindingConvUuid {
    param($State, $Binding, [string]$WfrId = '')
    if (-not $Binding -or -not $Binding.PSObject.Properties['conv_uuid'] -or -not $Binding.conv_uuid) { return '' }
    $cand = [string]$Binding.conv_uuid
    $retired = @(if ($Binding.PSObject.Properties['retired_uuids'] -and $Binding.retired_uuids) { @($Binding.retired_uuids) })
    if ($retired -contains $cand) { return '' }
    if ($State -and $State.tabs) {
        foreach ($tp in $State.tabs.PSObject.Properties) {
            $tVal = $tp.Value
            if ($tVal -and (Get-WebRoomProvider $tVal) -eq (Get-WebRoomProvider $Binding) -and $tVal.PSObject.Properties['conv_uuid'] -and [string]$tVal.conv_uuid -eq $cand) { return $cand }
        }
    }
    if ((Get-WebRoomProvider $Binding) -eq 'gemini' -and $cand -match '^[a-zA-Z0-9_-]+$' -and $cand -ne $WfrId) { return $cand }
    if ($cand -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' -and $cand -ne $WfrId) {
        return $cand
    }
    return ''
}

function Initialize-RelayWindowWake {
    # Loads the Win32 helper used to find / restore / focus a top-level window. Returns $true when the type is usable.
    if ('Win32.RelayWindowWake' -as [type]) { return $true }
    $src = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
namespace Win32 {
    public static class RelayWindowWake {
        public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
        [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] public struct WINDOWPLACEMENT {
            public int length; public int flags; public int showCmd;
            public POINT ptMinPosition; public POINT ptMaxPosition; public RECT rcNormalPosition;
        }
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
        [DllImport("user32.dll")] static extern bool GetWindowPlacement(IntPtr hWnd, ref WINDOWPLACEMENT wp);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextLength(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr hWnd);
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
        [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

        // Largest top-level window (visible OR hidden) with a non-empty title owned by any of the given PIDs.
        public static IntPtr FindMainWindow(int[] pids, string className) {
            IntPtr best = IntPtr.Zero;
            long bestArea = -1;
            if (pids == null || pids.Length == 0) return best;
            EnumWindows(delegate(IntPtr h, IntPtr l) {
                uint pid;
                GetWindowThreadProcessId(h, out pid);
                if (Array.IndexOf(pids, (int)pid) < 0) return true;
                if (!string.IsNullOrEmpty(className)) {
                    StringBuilder sb = new StringBuilder(256);
                    GetClassName(h, sb, 256);
                    if (sb.ToString() != className) return true;
                }
                if (GetWindowTextLength(h) <= 0) return true;
                RECT r = new RECT();
                if (IsIconic(h)) {
                    WINDOWPLACEMENT wp = new WINDOWPLACEMENT();
                    wp.length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
                    if (GetWindowPlacement(h, ref wp)) r = wp.rcNormalPosition;
                } else {
                    GetWindowRect(h, out r);
                }
                long area = (long)Math.Max(0, r.Right - r.Left) * (long)Math.Max(0, r.Bottom - r.Top);
                if (area > bestArea) { bestArea = area; best = h; }
                return true;
            }, IntPtr.Zero);
            return best;
        }

        public static bool IsShown(IntPtr h) {
            if (h == IntPtr.Zero) return false;
            if (!IsWindowVisible(h) || IsIconic(h)) return false;
            RECT r;
            if (!GetWindowRect(h, out r)) return false;
            return (r.Right - r.Left) > 0 && (r.Bottom - r.Top) > 0;
        }

        public static bool Wake(IntPtr h) {
            if (h == IntPtr.Zero) return false;
            bool minimized = IsIconic(h);
            if (minimized) ShowWindow(h, 9);            // SW_RESTORE
            else if (!IsWindowVisible(h)) ShowWindow(h, 5); // SW_SHOW
            uint dummy;
            IntPtr fg = GetForegroundWindow();
            uint fgThread = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out dummy) : 0;
            uint tgtThread = GetWindowThreadProcessId(h, out dummy);
            bool attached = false;
            if (fgThread != 0 && tgtThread != 0 && fgThread != tgtThread) attached = AttachThreadInput(fgThread, tgtThread, true);
            keybd_event(0x12, 0, 0, UIntPtr.Zero);       // VK_MENU down
            keybd_event(0x12, 0, 2, UIntPtr.Zero);       // VK_MENU up
            bool ok = SetForegroundWindow(h);
            if (!ok || GetForegroundWindow() != h) {
                const uint flags = 0x0001 | 0x0002 | 0x0040; // NOSIZE | NOMOVE | SHOWWINDOW
                SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, flags); // HWND_TOPMOST
                SetWindowPos(h, new IntPtr(-2), 0, 0, 0, 0, flags); // HWND_NOTOPMOST
                BringWindowToTop(h);
                SetForegroundWindow(h);
            }
            if (attached) AttachThreadInput(fgThread, tgtThread, false);
            return IsShown(h);
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop
        $script:LastWindowWakeCompileError = ''
    } catch {
        $script:LastWindowWakeCompileError = [string]$_.Exception.Message
        Write-Verbose "Win32.RelayWindowWake Add-Type failed: $($script:LastWindowWakeCompileError)"
    }
    return [bool]('Win32.RelayWindowWake' -as [type])
}

function Wait-RelayWindowShown {
    # Polls until the given HWND is visible, non-minimized and has a real size. Never throws.
    param([IntPtr]$Handle, [int]$TimeoutMs = 2500)
    try {
        if ($Handle -eq [IntPtr]::Zero -or -not (Initialize-RelayWindowWake)) { return $false }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            if ([Win32.RelayWindowWake]::IsShown($Handle)) { return $true }
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) { return $false }
            Start-Sleep -Milliseconds 100
        }
    } catch { return $false }
}

function Show-RelayProcessMainWindow {
    # Finds the main window (hidden ones included) of the given process names, restores it, unlocks foreground focus
    # and verifies it is really visible on screen. Never kills processes. Returns [bool]; $false when no such process/window.
    # -Focus: always run the wake sequence (bring to front). Without it, an already visible window is accepted as-is
    # and the wake sequence only starts after -WakeDelayMs.
    param(
        [string[]]$ProcessName = @('ChatGPT'),
        [string]$ClassName = 'Chrome_WidgetWin_1',
        [int]$TimeoutMs = 2500,
        [int]$WakeDelayMs = 0,
        [switch]$Focus
    )
    try {
        if (-not $ProcessName -or -not (Initialize-RelayWindowWake)) { return $false }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $lastWake = -100000
        while ($true) {
            $pids = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
            if ($pids.Count -gt 0) {
                $h = [Win32.RelayWindowWake]::FindMainWindow([int[]]$pids, $ClassName)
                if ($h -ne [IntPtr]::Zero) {
                    if ((-not $Focus) -and [Win32.RelayWindowWake]::IsShown($h)) { return $true }
                    $elapsed = [int]$sw.ElapsedMilliseconds
                    if ($elapsed -ge $WakeDelayMs -and ($elapsed - $lastWake) -ge 600) {
                        $lastWake = $elapsed
                        if ([Win32.RelayWindowWake]::Wake($h)) { return $true }
                    }
                }
            }
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) { return $false }
            Start-Sleep -Milliseconds 100
        }
    } catch { return $false }
}

function Invoke-ForegroundBrowserWindowActivate {
    # Restores + focuses an existing browser window and returns $true only when it is verified visible on screen.
    param([string]$BrowserExeName = 'chrome', [string]$TitleHint = '')
    $procs = @(Get-Process -Name $BrowserExeName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
    if ($procs.Count -eq 0) { return $false }
    try {
        if (-not (Initialize-RelayWindowWake)) { return $false }
        $target = $null
        if ($TitleHint) {
            $target = $procs | Where-Object { $_.MainWindowTitle -and $_.MainWindowTitle.IndexOf($TitleHint, [StringComparison]::OrdinalIgnoreCase) -ge 0 } | Select-Object -First 1
        }
        if (-not $target) {
            $target = $procs | Where-Object { $_.MainWindowTitle -match 'ChatGPT' } | Select-Object -First 1
        }
        if (-not $target) { $target = $procs[0] }
        $hwnd = $target.MainWindowHandle
        [void][Win32.RelayWindowWake]::Wake($hwnd)
        return (Wait-RelayWindowShown -Handle $hwnd -TimeoutMs 2000)
    } catch {
        return $false
    }
}

function Open-SessionWebPage {
    param(
        $Context,
        $Session,
        [string]$Provider = '',
        [switch]$NoLaunchBrowser,
        [switch]$RequireBoundConversation
    )
    if (-not $Session) { throw '未指定会话，无法打开对应网页。' }
    $sKey = [string]$Session.SessionKey
    $wfrId = if ($Session.PSObject.Properties['WfrId'] -and $Session.WfrId) { [string]$Session.WfrId } else { '' }
    $sTitle = if ($Session.PSObject.Properties['ShortTitle'] -and $Session.ShortTitle) { [string]$Session.ShortTitle } elseif ($Session.PSObject.Properties['Title']) { [string]$Session.Title } else { '' }
    $sessProf = if ($Session.PSObject.Properties['BrowserProfile'] -and $Session.BrowserProfile) { Resolve-RelayBrowserProfile ([string]$Session.BrowserProfile) $Context } else { '' }
    $effProvider = if ($Provider) {
        Resolve-CanonicalPlatform $Provider
    } elseif ($Session.PSObject.Properties['Provider'] -and $Session.Provider) {
        Resolve-CanonicalPlatform ([string]$Session.Provider)
    } else { '' }
    $doForegroundLaunch = (-not $NoLaunchBrowser) -and (-not $Context.Isolated)
    # Only a real foreground launch is verified against the screen; isolated / no-launch runs report $true.
    $windowOk = $true
    $hubPayload = @{
        action = 'open_tab'
        session_key = $sKey
        wfr_id = $wfrId
        title = $sTitle
        require_bound = [bool]$RequireBoundConversation
        no_launch = $true
    }
    if ($effProvider) {
        $hubPayload['provider'] = $effProvider
    }
    if ($sessProf) {
        $hubPayload['browser_profile'] = $sessProf
        $hubPayload['browser'] = ($sessProf -split ':')[0]
    }
    $hubOpenResp = Invoke-StudioHubAction -Context $Context -Payload $hubPayload
    if ($hubOpenResp -and $hubOpenResp.ok) {
        $resAction = if ($hubOpenResp.PSObject.Properties['action'] -and $hubOpenResp.action) { [string]$hubOpenResp.action } else { 'OpenedBrowserUrl' }
        $resTabId = if ($hubOpenResp.PSObject.Properties['tab_id']) { [string]$hubOpenResp.tab_id } else { '' }
        $resConv = if ($hubOpenResp.PSObject.Properties['conv_uuid']) { [string]$hubOpenResp.conv_uuid } else { '' }
        $resBrowser = if ($hubOpenResp.PSObject.Properties['browser'] -and $hubOpenResp.browser) { [string]$hubOpenResp.browser } else { 'Chrome' }
        $resProf = if ($hubOpenResp.PSObject.Properties['browser_profile'] -and $hubOpenResp.browser_profile) { [string]$hubOpenResp.browser_profile } elseif ($sessProf) { $sessProf } else { Resolve-RelayBrowserProfile '' $Context }
        $resUrl = if ($hubOpenResp.PSObject.Properties['url'] -and $hubOpenResp.url) { [string]$hubOpenResp.url } elseif ($resAction -eq 'UnboundConversation') { '' } else { 'https://chatgpt.com/' }

        if ($doForegroundLaunch -and $resAction -ne 'UnboundConversation') {
            if ($resAction -eq 'FocusedDesktopApp') {
                $windowOk = [bool](Open-BridgeHandoverWindow -Url $resUrl -BrowserProfile 'Desktop:ChatGPT' -Context $Context)
                [void](Invoke-StudioHubAction -Context $Context -Payload @{
                    action = 'open_tab'
                    session_key = $sKey
                    conv_uuid = $resConv
                    browser_profile = 'Desktop:ChatGPT'
                    desktop_navigate_only = $true
                    no_launch = $true
                })
            } elseif ($resAction -eq 'FocusedExistingTab') {
                $bExeName = if ($resBrowser -match 'Edge' -or $resProf -match '^Edge:') { 'msedge' } else { 'chrome' }
                if (-not (Invoke-ForegroundBrowserWindowActivate -BrowserExeName $bExeName -TitleHint $sTitle)) {
                    $resAction = 'OpenedBrowserUrl'
                    $resBrowser = $resProf
                    $windowOk = [bool](Open-BridgeHandoverWindow -Url $resUrl -BrowserProfile $resProf -Context $Context)
                }
            } else {
                $windowOk = [bool](Open-BridgeHandoverWindow -Url $resUrl -BrowserProfile $resProf -Context $Context)
            }
        }
        return [pscustomobject]@{
            Action = $resAction
            TabId = $resTabId
            ConvUuid = $resConv
            Browser = $resBrowser
            BrowserProfile = $resProf
            Url = $resUrl
            WindowVerifiedVisible = $windowOk
        }
    }
    $state = Get-WebBridgeState $Context

    $bEntry = if ($state.session_bindings -and $state.session_bindings.PSObject.Properties[$sKey]) {
        $state.session_bindings.$sKey
    } else { $null }
    if ($bEntry -and $effProvider) {
        $bEntry | Add-Member -NotePropertyName 'provider' -NotePropertyValue $effProvider -Force
    }
    $recordForUrl = if ($bEntry) { $bEntry } elseif ($effProvider) { [pscustomobject]@{ provider = $effProvider } } else { $null }

    $retiredUuids = @(if ($bEntry -and $bEntry.PSObject.Properties['retired_uuids'] -and $bEntry.retired_uuids) { @($bEntry.retired_uuids) })
    $projPrefix = if ($bEntry -and $bEntry.PSObject.Properties['project_prefix'] -and $bEntry.project_prefix) { ([string]$bEntry.project_prefix).TrimEnd('/') } else { '' }
    $convUuid = Get-VerifiedBindingConvUuid -State $state -Binding $bEntry -WfrId $wfrId

    $browserProf = if ($bEntry -and $bEntry.PSObject.Properties['browser_profile'] -and $bEntry.browser_profile) {
        Resolve-RelayBrowserProfile ([string]$bEntry.browser_profile) $Context
    } elseif ($sessProf) {
        Resolve-RelayBrowserProfile $sessProf $Context
    } else {
        Resolve-RelayBrowserProfile '' $Context
    }
    $boundTabId = if ($bEntry -and $bEntry.PSObject.Properties['tab_id'] -and $bEntry.tab_id) { [string]$bEntry.tab_id } else { '' }

    $sessionMsgIds = @{}
    $sessionTabIds = @{}
    $latestOfflineHandoverUrl = ''
    if ($state.PSObject.Properties['queue'] -and $state.queue) {
        foreach ($qm in @($state.queue)) {
            if ($qm -and $sKey -and [string]$qm.session_key -eq $sKey -and [string]$qm.status -notin @('superseded', 'cancelled')) {
                if ($qm.PSObject.Properties['id'] -and $qm.id) { $sessionMsgIds[[string]$qm.id] = $true }
                foreach ($tf in @('claimed_tab_id', 'delivered_tab_id')) {
                    if ($qm.PSObject.Properties[$tf] -and $qm.$tf) { $sessionTabIds[[string]$qm.$tf] = $true }
                }
                if (-not $convUuid -and $qm.PSObject.Properties['mode'] -and [string]$qm.mode -eq 'new_window_handover' -and [string]$qm.status -in @('pending', 'claimed') -and $qm.PSObject.Properties['id'] -and $qm.id) {
                    $baseU = Get-WebRoomUrl -Record $recordForUrl -ProjectPrefix $projPrefix
                    $latestOfflineHandoverUrl = Format-RelayHandoverUrl -BaseUrl $baseU -MsgId ([string]$qm.id) -BrowserProfile $browserProf
                }
            }
        }
    }

    if ($browserProf -match '^Desktop:') {
        $deskTab = if ($state.tabs -and $state.tabs.PSObject.Properties['tab_desktop_chatgpt']) { $state.tabs.tab_desktop_chatgpt } elseif ($state.tabs -and $state.tabs.PSObject.Properties['desktop_chatgpt_app']) { $state.tabs.desktop_chatgpt_app } else { $null }
        if (-not $convUuid -and $deskTab) {
            if ($deskTab.PSObject.Properties['conv_uuid'] -and $deskTab.conv_uuid) {
                $dUuid = [string]$deskTab.conv_uuid
                $dHints = @(if ($deskTab.PSObject.Properties['page_hints'] -and $deskTab.page_hints) { $deskTab.page_hints })
                if (($retiredUuids -notcontains $dUuid) -and $sKey -and ($dHints -contains $sKey)) {
                    $convUuid = $dUuid
                }
            }
            if (-not $convUuid -and $deskTab.PSObject.Properties['cabinet_drawers'] -and $deskTab.cabinet_drawers) {
                foreach ($drw in @($deskTab.cabinet_drawers)) {
                    if (-not $drw -or -not ($drw.PSObject.Properties['conv_uuid'] -and $drw.conv_uuid)) { continue }
                    $drwUuid = [string]$drw.conv_uuid
                    if ($retiredUuids -contains $drwUuid) { continue }
                    $drwHints = @(if ($drw.PSObject.Properties['task_hints'] -and $drw.task_hints) { $drw.task_hints })
                    if ($sKey -and ($drwHints -contains $sKey)) {
                        $convUuid = $drwUuid
                        break
                    }
                }
            }
        }
        if ($RequireBoundConversation -and (-not $convUuid) -and ($sessionMsgIds.Count -eq 0)) {
            return [pscustomobject]@{
                Action = 'UnboundConversation'
                TabId = ''
                ConvUuid = ''
                Browser = 'Desktop'
                BrowserProfile = $browserProf
                Url = ''
                WindowVerifiedVisible = $windowOk
            }
        }
        $deskUrl = if ($convUuid) { "app://-/index.html#c/$convUuid" } else { 'app://-/index.html' }
        if ($doForegroundLaunch) {
            $windowOk = [bool](Open-BridgeHandoverWindow -Url $deskUrl -BrowserProfile $browserProf -Context $Context)
        }
        return [pscustomobject]@{
            Action = 'FocusedDesktopApp'
            TabId = 'desktop_chatgpt_app'
            ConvUuid = $convUuid
            Browser = 'Desktop'
            BrowserProfile = $browserProf
            Url = $deskUrl
            WindowVerifiedVisible = $windowOk
        }
    }

    $nowUtc = [DateTimeOffset]::UtcNow
    $matchedLiveTab = $null

    # Pass 1: Discover conv_uuid from any same-profile tab matching session key, handover_msg_id, or wfrId (strictly excluding retired_uuids)
    if ($state.tabs) {
        foreach ($tp in $state.tabs.PSObject.Properties) {
            $tVal = $tp.Value
            if (-not $tVal -or (Get-WebRoomProvider $tVal) -ne (Get-WebRoomProvider $bEntry)) { continue }
            $tProf = if ($tVal.PSObject.Properties['browser_profile'] -and $tVal.browser_profile) { [string]$tVal.browser_profile } else { '' }
            if ($tProf -and $browserProf -and ($tProf -split ':')[0] -ne ($browserProf -split ':')[0]) { continue }
            $tUuid = if ($tVal.PSObject.Properties['conv_uuid'] -and $tVal.conv_uuid) { [string]$tVal.conv_uuid } else { '' }
            if (-not $tUuid) { continue }
            if ($retiredUuids -contains $tUuid) { continue }
            $tHmId = if ($tVal.PSObject.Properties['handover_msg_id'] -and $tVal.handover_msg_id) { [string]$tVal.handover_msg_id } else { '' }
            $hints = @(if ($tVal.PSObject.Properties['page_hints'] -and $tVal.page_hints) { $tVal.page_hints })
            $semanticMatch = ($convUuid -and $tUuid -eq $convUuid) -or
                             ($tHmId -and $sessionMsgIds.ContainsKey($tHmId)) -or
                             ($sKey -and ($hints -contains $sKey)) -or
                             ($wfrId -and ($hints -contains $wfrId))
            if ($semanticMatch) {
                if (-not $convUuid) { $convUuid = $tUuid }
                if (-not $projPrefix -and $tVal.PSObject.Properties['project_prefix'] -and $tVal.project_prefix) {
                    $projPrefix = ([string]$tVal.project_prefix).TrimEnd('/')
                } elseif (-not $projPrefix -and $tVal.PSObject.Properties['url'] -and [string]$tVal.url -match '^(https://chatgpt\.com/g/g-p-[a-zA-Z0-9_-]+)') {
                    $projPrefix = $matches[1]
                }
                break
            }
        }
    }

    # Pass 2: Find a live tab (<15s old) in strict 3-tier priority (conv_uuid -> claimed/delivered/handover_msg_id -> page_hints), zero fallbackLiveTab!
    $tier1Tab = $null; $tier2Tab = $null; $tier3Tab = $null
    if ($state.tabs) {
        foreach ($tp in $state.tabs.PSObject.Properties) {
            $tVal = $tp.Value
            if (-not $tVal -or (Get-WebRoomProvider $tVal) -ne (Get-WebRoomProvider $bEntry)) { continue }
            $tProf = if ($tVal.PSObject.Properties['browser_profile'] -and $tVal.browser_profile) { [string]$tVal.browser_profile } else { '' }
            if ($tProf -and $browserProf -and ($tProf -split ':')[0] -ne ($browserProf -split ':')[0]) { continue }
            $ageSec = 999999.0
            $lastSeenVal = if ($tVal.PSObject.Properties['last_seen_at'] -and $tVal.last_seen_at) {
                $tVal.last_seen_at
            } elseif ($tVal.PSObject.Properties['last_seen'] -and $tVal.last_seen) {
                $tVal.last_seen
            } else { $null }
            $lastSeenDto = ConvertTo-InvariantDateTimeOffset $lastSeenVal
            if ($null -ne $lastSeenDto) {
                $ageSec = ($nowUtc - $lastSeenDto).TotalSeconds
            }
            if ($ageSec -gt 15.0) { continue }
            $tUuid = if ($tVal.PSObject.Properties['conv_uuid'] -and $tVal.conv_uuid) { [string]$tVal.conv_uuid } else { '' }
            if ($tUuid -and ($retiredUuids -contains $tUuid)) { continue }
            $tId = if ($tVal.PSObject.Properties['tab_id'] -and $tVal.tab_id) { [string]$tVal.tab_id } else { [string]$tp.Name }
            $tHmId = if ($tVal.PSObject.Properties['handover_msg_id'] -and $tVal.handover_msg_id) { [string]$tVal.handover_msg_id } else { '' }
            $tUrl = if ($tVal.PSObject.Properties['url'] -and $tVal.url) { [string]$tVal.url } else { '' }
            $hints = @(if ($tVal.PSObject.Properties['page_hints'] -and $tVal.page_hints) { $tVal.page_hints })

            if ($convUuid -and $tUuid -and $tUuid -eq $convUuid) {
                $tier1Tab = $tVal
                break
            }
            $urlMatchesMsg = $false
            foreach ($mk in $sessionMsgIds.Keys) {
                if ($tUrl -match ([regex]::Escape("msg_id=$mk"))) { $urlMatchesMsg = $true; break }
            }
            if (-not $tier2Tab -and (($tId -and $sessionTabIds.ContainsKey($tId)) -or ($tHmId -and $sessionMsgIds.ContainsKey($tHmId)) -or $urlMatchesMsg -or ($boundTabId -and $tId -eq $boundTabId -and (-not $convUuid -or $tUuid -eq $convUuid)))) {
                $tier2Tab = $tVal
            }
            if (-not $tier3Tab -and (($sKey -and ($hints -contains $sKey)) -or ($wfrId -and ($hints -contains $wfrId)))) {
                $tier3Tab = $tVal
            }
        }
    }
    $matchedLiveTab = if ($tier1Tab) { $tier1Tab } elseif ($tier2Tab) { $tier2Tab } else { $tier3Tab }
    if ($matchedLiveTab) {
        if (-not $convUuid -and $matchedLiveTab.PSObject.Properties['conv_uuid'] -and $matchedLiveTab.conv_uuid) {
            $convUuid = [string]$matchedLiveTab.conv_uuid
        }
        if (-not $projPrefix -and $matchedLiveTab.PSObject.Properties['project_prefix'] -and $matchedLiveTab.project_prefix) {
            $projPrefix = ([string]$matchedLiveTab.project_prefix).TrimEnd('/')
        }
    }

    if ($convUuid) {
        [void](Set-SessionBridgeBinding -Context $Context -SessionKey $sKey -ConvUuid $convUuid -ProjectPrefix $projPrefix -TabId $(if ($matchedLiveTab -and $matchedLiveTab.PSObject.Properties['tab_id'] -and $matchedLiveTab.tab_id) { [string]$matchedLiveTab.tab_id } else { $boundTabId }) -Title $(if ($matchedLiveTab -and $matchedLiveTab.PSObject.Properties['title'] -and $matchedLiveTab.title) { [string]$matchedLiveTab.title } else { $sTitle }))
        $state = Get-WebBridgeState $Context
    }

    if ($RequireBoundConversation -and (-not $convUuid) -and (-not $projPrefix) -and (-not $matchedLiveTab) -and (-not $latestOfflineHandoverUrl)) {
        return [pscustomobject]@{
            Action = 'UnboundConversation'
            TabId = ''
            ConvUuid = ''
            Browser = ($browserProf -split ':')[0]
            BrowserProfile = $browserProf
            Url = ''
            WindowVerifiedVisible = $windowOk
        }
    }

    $baseUrl = Get-WebRoomUrl -Record $recordForUrl -ProjectPrefix $projPrefix
    $landingUrl = Format-RelayLandingUrl $baseUrl
    if ($matchedLiveTab) {
        $targetTabId = [string]$matchedLiveTab.tab_id
        $resolvedTabUrl = if ($matchedLiveTab.PSObject.Properties['url'] -and $matchedLiveTab.url -and $matchedLiveTab.url -match '/(c|app|chat)/') { [string]$matchedLiveTab.url } elseif ($convUuid) { (Get-WebRoomUrl -Record $recordForUrl -Room $convUuid -ProjectPrefix $projPrefix) } elseif ($latestOfflineHandoverUrl) { $latestOfflineHandoverUrl } else { $landingUrl }
        $bName = if (($matchedLiveTab.PSObject.Properties['browser'] -and $matchedLiveTab.browser -eq 'Edge') -or $browserProf -match '^Edge:') { 'msedge' } else { 'chrome' }
        $state | Add-Member -NotePropertyName 'focus_tab_id' -NotePropertyValue $targetTabId -Force
        Save-WebBridgeState $Context $state
        if ($doForegroundLaunch) {
            if (-not (Invoke-ForegroundBrowserWindowActivate -BrowserExeName $bName -TitleHint $sTitle)) {
                $fallbackOk = [bool](Open-BridgeHandoverWindow -Url $resolvedTabUrl -BrowserProfile $browserProf -Context $Context)
                return [pscustomobject]@{
                    Action = 'OpenedBrowserUrl'
                    TabId = ''
                    ConvUuid = $convUuid
                    Browser = $browserProf
                    BrowserProfile = $browserProf
                    Url = $resolvedTabUrl
                    WindowVerifiedVisible = $fallbackOk
                }
            }
        }
        return [pscustomobject]@{
            Action = 'FocusedExistingTab'
            TabId = $targetTabId
            ConvUuid = $convUuid
            Browser = $(if ($matchedLiveTab.PSObject.Properties['browser'] -and $matchedLiveTab.browser) { [string]$matchedLiveTab.browser } else { 'Chrome' })
            BrowserProfile = $browserProf
            Url = $resolvedTabUrl
            WindowVerifiedVisible = $windowOk
        }
    }

    $targetUrl = if ($convUuid) { (Get-WebRoomUrl -Record $recordForUrl -Room $convUuid -ProjectPrefix $projPrefix) } elseif ($latestOfflineHandoverUrl) { $latestOfflineHandoverUrl } else { $landingUrl }
    if ($doForegroundLaunch) {
        $windowOk = [bool](Open-BridgeHandoverWindow -Url $targetUrl -BrowserProfile $browserProf -Context $Context)
    }
    return [pscustomobject]@{
        Action = 'OpenedBrowserUrl'
        TabId = ''
        ConvUuid = $convUuid
        Browser = $browserProf
        BrowserProfile = $browserProf
        Url = $targetUrl
        WindowVerifiedVisible = $windowOk
    }
}

function Get-OpenWebPageToastText {
    # Pure text router for the "打开网页 ↗" toast: success copy only when the window was verified visible on screen.
    param($Result)
    if (-not $Result) { return '' }
    $action = [string]$Result.Action
    if ($action -eq 'UnboundConversation') { return '该任务尚未关联网页对话' }
    $verified = [bool]($Result.PSObject.Properties['WindowVerifiedVisible'] -and $Result.WindowVerifiedVisible -eq $true)
    if (-not $verified) { return '⚠ 已请求打开窗口，但屏幕上未检测到可见窗口（可能仍在后台托盘），请从任务栏/托盘手动恢复' }
    $hasRoom = [bool]($Result.PSObject.Properties['ConvUuid'] -and [string]$Result.ConvUuid)
    if ($action -eq 'FocusedDesktopApp') {
        if ($hasRoom) { return '↗ 已激活并切到 ChatGPT 桌面端对应对话' }
        return '↗ 已为您打开 ChatGPT 窗口'
    }
    if ($action -eq 'FocusedExistingTab') {
        if ($hasRoom) { return "↗ 已激活并切到 $($Result.Browser) 中对应的 ChatGPT 网页标签页" }
        return '↗ 已为您打开 ChatGPT 窗口'
    }
    return "↗ 已在 $($Result.Browser) 打开对应的 ChatGPT 网页（$($Result.Url)）"
}

function New-StallWakeupPrompt {
    param($Session, [string]$CustomUserText = '')
    if (-not $Session) { return $(if ($CustomUserText) { $CustomUserText } else { '请继续推进当前未完成步骤。' }) }
    $steps = @(if ($Session.PSObject.Properties.Name -contains 'Steps' -and $Session.Steps) { $Session.Steps })
    $totSteps = $steps.Count
    $compSteps = @($steps | Where-Object { $_.Status -in @('completed', 'quarantined') }).Count
    $inProg = $steps | Where-Object { $_.Status -eq 'in_progress' } | Select-Object -First 1
    $curStepLabel = if ($inProg) { "步骤 $($inProg.Id)：$($inProg.Title)" } elseif ($Session.ActionText) { $Session.ActionText } else { '当前未完步骤' }
    $ckpts = @(if ($Session.PSObject.Properties.Name -contains 'ReadableCheckpoints' -and $Session.ReadableCheckpoints) { $Session.ReadableCheckpoints })
    $latestCkpt = if ($ckpts.Count -gt 0) { "$($ckpts[0].Title)（$($ckpts[0].Prose)）" } elseif ($Session.LatestSummary) { $Session.LatestSummary } else { '无额外检查点文字' }
    $commits = @(if ($Session.PSObject.Properties.Name -contains 'RecentCommits' -and $Session.RecentCommits) { $Session.RecentCommits })
    $commitInfo = if ($commits.Count -gt 0) { "[$($commits[0].Sha)] $($commits[0].Message)（$($commits[0].AgoText)）" } else { '暂无近期 Git 提交记录' }

    $lines = New-Object 'System.Collections.Generic.List[string]'
    if ($totSteps -gt 0 -or ($Session.SessionKey -and $Session.SessionKey -match '^tsk_')) {
        $lines.Add("【本机进度同步与续跑指令】")
        $lines.Add("- 任务契约：$($Session.Title)（编号：$($Session.SessionKey)）")
        $lines.Add("- 当前阶段：$curStepLabel（已完成 $compSteps / $totSteps 步，进度 $($Session.ProgressPercent)%）")
        $lines.Add("- 最近检查点：$latestCkpt")
        $lines.Add("- 最近 Git 提交：$commitInfo")
        if ($CustomUserText.Trim()) {
            $lines.Add("- 用户补充指令：$($CustomUserText.Trim())")
        } else {
            $lines.Add("- 续跑要求：本机 MCP 隧道与本机工具（含 task_manage 接口）正常在线，后台无卡死进程。请核对上述本机最新进度，直接从【$curStepLabel】剩余部分继续推进，严禁重复前面已完成步骤。")
        }
    } else {
        if ($CustomUserText.Trim()) {
            $lines.Add("【本机状态同步】当前会话（$($Session.Title)，尾号 $($Session.ShortId)）已累计调用 $($Session.CommandCount) 次本机工具。最近 Git 提交：$commitInfo。")
            $lines.Add("用户指令：$($CustomUserText.Trim())")
        } else {
            $lines.Add("【本机状态同步】当前会话（$($Session.Title)，尾号 $($Session.ShortId)）本机 MCP 隧道畅通（累计已执行 $($Session.CommandCount) 次工具调用，最近 Git 提交：$commitInfo）。请按刚才的上下文直接继续推进剩余步骤。")
        }
    }
    return ($lines.ToArray() -join "`n")
}

function New-HandoverPrompt {
    param($Session, [string]$CustomUserText = '')
    if (-not $Session) { return '请调用当前已连接的本机 MCP 工具（含 task_manage 接口）读取本机当前任务状态并继续执行。' }
    $steps = @(if ($Session.PSObject.Properties.Name -contains 'Steps' -and $Session.Steps) { $Session.Steps })
    $totSteps = $steps.Count
    $compList = @($steps | Where-Object { $_.Status -in @('completed', 'quarantined') })
    $compSteps = $compList.Count
    $compSummary = if ($compSteps -gt 0) {
        (($compList | Select-Object -Last 6 | ForEach-Object { "步骤$($_.Id)($($_.Title))" }) -join '、')
    } else { '尚无标记完成的步骤' }
    $inProg = $steps | Where-Object { $_.Status -eq 'in_progress' } | Select-Object -First 1
    $curStepLabel = if ($inProg) { "步骤 $($inProg.Id)：$($inProg.Title)" } else { '当前进行中阶段' }
    $ckpts = @(if ($Session.PSObject.Properties.Name -contains 'ReadableCheckpoints' -and $Session.ReadableCheckpoints) { $Session.ReadableCheckpoints })
    $latestCkpt = if ($ckpts.Count -gt 0) { "$($ckpts[0].Title) —— $($ckpts[0].Prose)" } elseif ($Session.PSObject.Properties['LatestSummary'] -and $Session.LatestSummary) { [string]$Session.LatestSummary } else { '请直接通过 task_manage 查询' }
    $commits = @(if ($Session.PSObject.Properties.Name -contains 'RecentCommits' -and $Session.RecentCommits) { $Session.RecentCommits })
    $commitInfo = if ($commits.Count -gt 0) { "[$($commits[0].Sha)] $($commits[0].Message)（$($commits[0].TimeText) · $($commits[0].AgoText)）" } else { '请执行 git log -n 3 查看' }
    $goalVal = if ($Session.PSObject.Properties['Goal'] -and $Session.Goal) { [string]$Session.Goal } else { [string]$Session.Title }
    $progVal = if ($Session.PSObject.Properties['ProgressPercent'] -and $null -ne $Session.ProgressPercent) { [int]$Session.ProgressPercent } else { 0 }

    $lines = @(
        "【RelayStudio 跨窗口无缝交接指令】",
        "原 ChatGPT 网页会话因超长或超时中断，现开启新窗口接力续跑。请立即通过当前已连接的本机 MCP 工具（含 `task_manage` 接口）接管本机现场，严禁从头重做：",
        "1. 任务契约编号：$($Session.SessionKey)（任务标题：$($Session.Title)）",
        "2. 任务总目标：$goalVal",
        "3. 已完成阶段（$compSteps / $totSteps 步，$progVal%）：$compSummary",
        "4. 当前接力起点：【$curStepLabel】",
        "5. 本机最近检查点：$latestCkpt",
        "6. 本机最近 Git 提交：$commitInfo",
        "7. 接力执行铁律：请先调用 `task_manage`（读取任务 $($Session.SessionKey)）与 `exec_command`（核对工作区 git status），确认上述本机现场后，直接从【$curStepLabel】未完成处继续往下推进！"
    )
    if ($CustomUserText.Trim()) {
        $lines += "8. 用户附加要求：$($CustomUserText.Trim())"
    }
    return ($lines -join "`n")
}

function Get-CodexCachedAvailableModels {
    param([string]$ConfigPath = '')
    $targetPath = if ($ConfigPath) { $ConfigPath } else { Join-Path (Join-Path $HOME '.codex') '.codex-global-state.json' }
    if (-not $targetPath -or -not (Test-Path -LiteralPath $targetPath)) { return @() }
    try {
        $raw = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $targetPath)
        if ($raw -and $raw.PSObject.Properties['models'] -and $raw.models) { return @($raw.models) }
    } catch {}
    return @()
}

function Get-WebBridgeState {
    param($Context)
    $logDir = Join-Path $Context.DataRoot 'logs'
    [IO.Directory]::CreateDirectory($logDir) | Out-Null
    $bpath = Join-Path $logDir 'web-bridge-state.json'
    if (Test-Path -LiteralPath $bpath) {
        try {
            $raw = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $bpath)
            if ($raw) {
                if (-not ($raw.PSObject.Properties.Name -contains 'available_models') -or $null -eq $raw.available_models) {
                    $raw | Add-Member -NotePropertyName 'available_models' -NotePropertyValue @() -Force
                }
                return $raw
            }
        } catch { }
    }
    return [pscustomobject]@{
        schema_version = 1
        updated_at = [DateTimeOffset]::UtcNow.ToString('o')
        tabs = [pscustomobject]@{}
        session_bindings = [pscustomobject]@{}
        queue = @()
        breakers = [pscustomobject]@{}
        available_models = @()
    }
}

function Save-WebBridgeState {
    param($Context, $State)
    if (-not $State) { return }
    $logDir = Join-Path $Context.DataRoot 'logs'
    [IO.Directory]::CreateDirectory($logDir) | Out-Null
    $bpath = Join-Path $logDir 'web-bridge-state.json'
    if ($State.PSObject.Properties.Name -contains 'updated_at') {
        $State.updated_at = [DateTimeOffset]::UtcNow.ToString('o')
    }
    $json = ConvertTo-Json -InputObject $State -Depth 32
    Write-AtomicConnectionText $bpath $json
}

$script:BrowserProfilesCache = $null
$script:BrowserProfilesCacheUtc = [DateTime]::MinValue

function Resolve-RelayBrowserProfile {
    param(
        [string]$ProfileSpec = '',
        $Context = $null
    )
    $raw = if ($null -ne $ProfileSpec) { $ProfileSpec.Trim() } else { '' }
    if ($raw -match '^Profile\s+\d+$' -or $raw -eq 'Default') {
        return "Chrome:$raw"
    }
    if ($raw) {
        return $raw
    }
    try {
        $s = if ($Context) { Read-ConnectionSettings $Context } else { $null }
        if ($s -and $s.PSObject.Properties['default_browser_profile'] -and $s.default_browser_profile) {
            $cfgProf = ([string]$s.default_browser_profile).Trim()
            if ($cfgProf -match '^Profile\s+\d+$' -or $cfgProf -eq 'Default') { return "Chrome:$cfgProf" }
            return $cfgProf
        }
        $defSettingsPath = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'data\settings.json' } else { '' }
        if ($defSettingsPath -and (Test-Path -LiteralPath $defSettingsPath)) {
            $rawSet = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $defSettingsPath)
            if ($rawSet -and $rawSet.PSObject.Properties['default_browser_profile'] -and $rawSet.default_browser_profile) {
                $cfgProf2 = ([string]$rawSet.default_browser_profile).Trim()
                if ($cfgProf2 -match '^Profile\s+\d+$' -or $cfgProf2 -eq 'Default') { return "Chrome:$cfgProf2" }
                return $cfgProf2
            }
        }
        $avail = @(Get-AvailableBrowserProfiles -Context $Context)
        $defObj = $avail | Where-Object { $_.IsDefault } | Select-Object -First 1
        if ($defObj -and $defObj.Id) {
            return [string]$defObj.Id
        }
    } catch {}
    return 'Desktop:ChatGPT'
}

$script:BrowserProfilesCacheSignature = ''
$script:BrowserProfilesCacheStats = [pscustomobject]@{
    Hits = 0
    Misses = 0
}

function Clear-BrowserProfilesCache {
    $script:BrowserProfilesCache = $null
    $script:BrowserProfilesCacheUtc = [DateTime]::MinValue
    $script:BrowserProfilesCacheSignature = ''
    $script:BrowserProfilesCacheStats = [pscustomobject]@{
        Hits = 0
        Misses = 0
    }
}

function Get-BrowserProfilesCacheStats {
    return [pscustomobject]@{
        Hits = [int]$script:BrowserProfilesCacheStats.Hits
        Misses = [int]$script:BrowserProfilesCacheStats.Misses
        Signature = [string]$script:BrowserProfilesCacheSignature
    }
}

function Get-AvailableBrowserProfiles {
    param(
        [switch]$ForceRefresh,
        $Context = $null
    )
    $ctxSettingsPath = if ($Context -and $Context.PSObject.Properties['SettingsPath'] -and $Context.SettingsPath) { [string]$Context.SettingsPath } else { '' }
    $defSettingsPath = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'data\settings.json' } else { '' }
    $chromeLsPath = "$env:LOCALAPPDATA\Google\Chrome\User Data\Local State"
    $edgeLsPath = "$env:LOCALAPPDATA\Microsoft\Edge\User Data\Local State"
    $cacheSig = "$(Get-FileStatToken $ctxSettingsPath)|$(Get-FileStatToken $defSettingsPath)|$(Get-FileStatToken $chromeLsPath)|$(Get-FileStatToken $edgeLsPath)"
    if ((-not $ForceRefresh) -and $null -ne $script:BrowserProfilesCache -and $script:BrowserProfilesCacheSignature -eq $cacheSig -and (([DateTime]::UtcNow - $script:BrowserProfilesCacheUtc).TotalSeconds -lt 30.0)) {
        $script:BrowserProfilesCacheStats.Hits++
        return $script:BrowserProfilesCache
    }
    $script:BrowserProfilesCacheStats.Misses++
    $configuredDefault = ''
    $preferredIds = @()
    try {
        if ($ctxSettingsPath -and (Test-Path -LiteralPath $ctxSettingsPath)) {
            $ctxSet = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $ctxSettingsPath)
            if ($ctxSet -and $ctxSet.PSObject.Properties['default_browser_profile'] -and $ctxSet.default_browser_profile) {
                $configuredDefault = ([string]$ctxSet.default_browser_profile).Trim()
            }
            if ($ctxSet -and $ctxSet.PSObject.Properties['preferred_browser_profiles'] -and $ctxSet.preferred_browser_profiles) {
                $preferredIds = @($ctxSet.preferred_browser_profiles | ForEach-Object { [string]$_ })
            }
        }
        if ($defSettingsPath -and (Test-Path -LiteralPath $defSettingsPath)) {
            $rawSet = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $defSettingsPath)
            if ((-not $configuredDefault) -and $rawSet -and $rawSet.PSObject.Properties['default_browser_profile'] -and $rawSet.default_browser_profile) {
                $configuredDefault = ([string]$rawSet.default_browser_profile).Trim()
            }
            if ($preferredIds.Count -eq 0 -and $rawSet -and $rawSet.PSObject.Properties['preferred_browser_profiles'] -and $rawSet.preferred_browser_profiles) {
                $preferredIds = @($rawSet.preferred_browser_profiles | ForEach-Object { [string]$_ })
            }
        }
    } catch {}
    if ($configuredDefault -match '^Profile\s+\d+$' -or $configuredDefault -eq 'Default') {
        $configuredDefault = "Chrome:$configuredDefault"
    }
    $extDetected = New-Object 'System.Collections.Generic.List[object]'
    $browsers = @(
        @{ Name = 'Chrome'; Root = "$env:LOCALAPPDATA\Google\Chrome\User Data" },
        @{ Name = 'Edge';   Root = "$env:LOCALAPPDATA\Microsoft\Edge\User Data" }
    )
    foreach ($b in $browsers) {
        $lsPath = Join-Path $b.Root 'Local State'
        if (-not (Test-Path -LiteralPath $lsPath)) { continue }
        try {
            $ls = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $lsPath)
            $cache = $ls.profile.info_cache
            if (-not $cache) { continue }
            foreach ($prop in $cache.PSObject.Properties) {
                $profDir = [string]$prop.Name
                $info = $prop.Value
                $pFolder = Join-Path $b.Root $profDir
                $hasExt = $false
                foreach ($prefFile in @('Preferences', 'Secure Preferences')) {
                    $pf = Join-Path $pFolder $prefFile
                    if (Test-Path -LiteralPath $pf) {
                        $rawPref = Read-Utf8File -Path $pf
                        if ($rawPref -match 'browser-bridge|RelayStudio') {
                            $hasExt = $true
                            break
                        }
                    }
                }
                if (-not $hasExt) { continue }
                $id = "$($b.Name):$profDir"
                $uName = if ($info.PSObject.Properties['user_name'] -and $info.user_name) { [string]$info.user_name } else { '' }
                $pName = if ($info.PSObject.Properties['name'] -and $info.name) { [string]$info.name } else { $profDir }
                $emailPrefix = if ($uName -match '^([^@]+)@') { $matches[1] } else { '' }
                $label = if ($emailPrefix) {
                    "$($b.Name) · $emailPrefix"
                } elseif ($pName) {
                    "$($b.Name) · $pName"
                } else {
                    "$($b.Name) · $profDir"
                }
                $prefIdx = [Array]::IndexOf($preferredIds, $id)
                $priority = if ($prefIdx -ge 0) { $prefIdx + 1 } else { 10 }
                $extDetected.Add([pscustomobject]@{
                    Id = $id
                    Label = $label
                    UserName = $uName
                    IsDefault = $false
                    SortOrder = $priority
                })
            }
        } catch { }
    }
    $detected = New-Object 'System.Collections.Generic.List[object]'
    foreach ($ep in ($extDetected | Sort-Object SortOrder, Label)) {
        $detected.Add($ep)
    }
    $detected.Add([pscustomobject]@{
        Id = 'Desktop:ChatGPT'
        Label = 'ChatGPT 桌面端'
        UserName = 'ChatGPT Desktop App'
        IsDefault = $false
        SortOrder = 20
    })
    if ($extDetected.Count -eq 0) {
        $detected.Add([pscustomobject]@{ Id = 'Chrome:Default'; Label = 'Chrome · Default'; UserName = ''; IsDefault = $false; SortOrder = 21 })
        $detected.Add([pscustomobject]@{ Id = 'Edge:Default';   Label = 'Edge · Default';   UserName = ''; IsDefault = $false; SortOrder = 22 })
    }
    if ($configuredDefault) {
        $existingMatch = $detected | Where-Object { $_.Id -eq $configuredDefault } | Select-Object -First 1
        if (-not $existingMatch) {
            $cfgLabel = ($configuredDefault -replace ':', ' · ')
            $detected.Insert(0, [pscustomobject]@{
                Id = $configuredDefault
                Label = $cfgLabel
                UserName = ''
                IsDefault = $true
                SortOrder = 0
            })
        } else {
            $existingMatch.IsDefault = $true
            $existingMatch.SortOrder = 0
        }
    } elseif ($extDetected.Count -gt 0) {
        $detected[0].IsDefault = $true
    } else {
        $deskItem = $detected | Where-Object { $_.Id -eq 'Desktop:ChatGPT' } | Select-Object -First 1
        if ($deskItem) { $deskItem.IsDefault = $true }
    }
    $sortedProfs = @($detected | Sort-Object SortOrder, Label)
    if (-not ($sortedProfs | Where-Object { $_.IsDefault })) {
        $sortedProfs[0].IsDefault = $true
    }
    $finalProfs = @($sortedProfs | ForEach-Object {
        [pscustomobject]@{
            Id = $_.Id
            Label = $_.Label
            UserName = $_.UserName
            IsDefault = [bool]$_.IsDefault
        }
    })
    $script:BrowserProfilesCache = $finalProfs
    $script:BrowserProfilesCacheUtc = [DateTime]::UtcNow
    $script:BrowserProfilesCacheSignature = $cacheSig
    return $finalProfs
}

function Set-SessionBridgeBinding {
    param(
        $Context,
        [string]$SessionKey,
        [string]$ConvUuid = '',
        [string]$TabId = '',
        [string]$Title = '',
        [string]$BrowserProfile = '',
        [string]$TargetMode = '',
        [string]$ProjectPrefix = '',
        [string]$TargetModel = '',
        [string]$Provider = '',
        [string]$ReasoningEffort = '',
        [hashtable]$CarrierByProvider = $null
    )
    if (-not $SessionKey) { return $null }
    $fwd = @{
        Context = $Context
        SessionKey = $SessionKey
        HubAction = 'bind_session'
    }
    foreach ($k in @('ConvUuid','TabId','Title','BrowserProfile','TargetMode','ProjectPrefix','TargetModel','Provider','ReasoningEffort','CarrierByProvider')) {
        if ($PSBoundParameters.ContainsKey($k)) { $fwd[$k] = $PSBoundParameters[$k] }
    }
    $res = Set-TaskComposerConfig @fwd
    if ($res -and $res.PSObject.Properties['binding'] -and $res.binding) { return $res.binding }
    return $res
}

function Set-TaskComposerConfig {
    param(
        $Context,
        [Parameter(Mandatory)][string]$SessionKey,
        [string]$TargetMode = '',
        [string]$BrowserProfile = '',
        [string]$TargetModel = '',
        [string]$Provider = '',
        [string]$ReasoningEffort = '',
        [hashtable]$CarrierByProvider = $null,
        $AutoResendEnabled = $null,
        [int]$StallSeconds = 0,
        [double]$StallMinutes = 0,
        [int]$MaxRetries = 0,
        [string]$ConvUuid = '',
        [string]$TabId = '',
        [string]$Title = '',
        [string]$ProjectPrefix = '',
        [string]$HubAction = 'set_task_composer_config'
    )
    if (-not $SessionKey) { return $null }
    $payload = @{
        action = $(if ($HubAction) { $HubAction } else { 'set_task_composer_config' })
        session_key = $SessionKey
    }
    if ($TargetMode) { $payload['target_mode'] = $TargetMode }
    if ($BrowserProfile) { $payload['browser_profile'] = $BrowserProfile }
    if ($Provider) {
        $Provider = Resolve-CanonicalPlatform $Provider
        $payload['provider'] = $Provider
    }
    if ($CarrierByProvider -and $CarrierByProvider.Count -gt 0) {
        $normCbpPayload = @{}
        foreach ($ck in @($CarrierByProvider.Keys)) {
            $cv = [string]$CarrierByProvider[$ck]
            if (-not $cv) { continue }
            $cpk = Resolve-CanonicalPlatform ([string]$ck)
            if ($cpk -in @('gemini', 'claude') -and $cv -like 'Desktop:*') { continue }
            $normCbpPayload[$cpk] = $cv
        }
        if ($normCbpPayload.Count -gt 0) {
            $payload['carrier_by_provider'] = $normCbpPayload
        }
    }
    if ($TargetModel) { $payload['target_model'] = $TargetModel }
    if ($ReasoningEffort) { $payload['reasoning_effort'] = $ReasoningEffort }
    if ($null -ne $AutoResendEnabled) { $payload['auto_resend_enabled'] = [bool]$AutoResendEnabled }
    if ($StallSeconds -gt 0) {
        $payload['stall_seconds'] = $StallSeconds
        $payload['stall_minutes'] = if ($StallSeconds -lt 60) { [Math]::Round($StallSeconds / 60.0, 2) } else { [int][Math]::Round($StallSeconds / 60.0) }
    } elseif ($StallMinutes -gt 0) {
        $payload['stall_minutes'] = $StallMinutes
        $payload['stall_seconds'] = [int][Math]::Round($StallMinutes * 60)
    }
    if ($MaxRetries -gt 0) { $payload['max_retries'] = $MaxRetries }
    if ($PSBoundParameters.ContainsKey('ConvUuid')) { $payload['conv_uuid'] = $ConvUuid }
    if ($PSBoundParameters.ContainsKey('TabId')) { $payload['tab_id'] = $TabId }
    if ($PSBoundParameters.ContainsKey('Title')) { $payload['title'] = $Title }
    if ($PSBoundParameters.ContainsKey('ProjectPrefix')) { $payload['project_prefix'] = $ProjectPrefix }

    $hubResp = Invoke-StudioHubAction -Context $Context -Payload $payload
    if ($hubResp -and $hubResp.ok) {
        return $hubResp
    }

    $state = Get-WebBridgeState $Context
    if (-not $state.session_bindings) {
        $state | Add-Member -NotePropertyName 'session_bindings' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    if (-not $state.breakers) {
        $state | Add-Member -NotePropertyName 'breakers' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $existing = if ($state.session_bindings.PSObject.Properties[$SessionKey]) { $state.session_bindings.$SessionKey } else { $null }
    $oldProfile = if ($existing -and $existing.PSObject.Properties['browser_profile'] -and $existing.browser_profile) { [string]$existing.browser_profile } else { Resolve-RelayBrowserProfile '' $Context }
    $oldUuid = if ($existing -and $existing.PSObject.Properties['conv_uuid'] -and $existing.conv_uuid) { [string]$existing.conv_uuid } else { '' }
    $oldLocked = if ($existing -and $existing.PSObject.Properties['user_locked_browser']) { [bool]$existing.user_locked_browser } else { $false }
    $retiredList = New-Object 'System.Collections.Generic.List[string]'
    if ($existing -and $existing.PSObject.Properties['retired_uuids'] -and $existing.retired_uuids) {
        foreach ($ru in @($existing.retired_uuids)) {
            if ($ru -and -not $retiredList.Contains([string]$ru)) {
                $retiredList.Add([string]$ru)
            }
        }
    }

    $prevProvider = if ($existing) { Get-WebRoomProvider $existing } else { 'chatgpt' }
    $effProvider = if ($Provider) { Resolve-CanonicalPlatform $Provider } else { $prevProvider }
    $cbpMap = [ordered]@{}
    if ($existing -and $existing.PSObject.Properties['carrier_by_provider'] -and $existing.carrier_by_provider) {
        if ($existing.carrier_by_provider -is [System.Collections.IDictionary]) {
            foreach ($ek in @($existing.carrier_by_provider.Keys)) {
                $ev = [string]$existing.carrier_by_provider[$ek]
                $epk = Resolve-CanonicalPlatform ([string]$ek)
                if ($ev -and -not ($epk -in @('gemini', 'claude') -and $ev -like 'Desktop:*')) {
                    $cbpMap[$epk] = $ev
                }
            }
        } else {
            foreach ($ep in $existing.carrier_by_provider.PSObject.Properties) {
                $ev = [string]$ep.Value
                $epk = Resolve-CanonicalPlatform ([string]$ep.Name)
                if ($ev -and -not ($epk -in @('gemini', 'claude') -and $ev -like 'Desktop:*')) {
                    $cbpMap[$epk] = $ev
                }
            }
        }
    }
    if ($oldProfile -and -not ($prevProvider -in @('gemini', 'claude') -and $oldProfile -like 'Desktop:*')) {
        $cbpMap[$prevProvider] = $oldProfile
    }
    if ($CarrierByProvider -and $CarrierByProvider.Count -gt 0) {
        foreach ($ck in @($CarrierByProvider.Keys)) {
            $cv = [string]$CarrierByProvider[$ck]
            $cpk = Resolve-CanonicalPlatform ([string]$ck)
            if ($cv -and -not ($cpk -in @('gemini', 'claude') -and $cv -like 'Desktop:*')) {
                $cbpMap[$cpk] = $cv
            }
        }
    }
    if ($BrowserProfile -like 'Desktop:*' -and ($prevProvider -eq 'chatgpt' -or -not $cbpMap.Contains('chatgpt'))) {
        $cbpMap['chatgpt'] = $BrowserProfile
    }
    $resolvedConvUuid = if ($PSBoundParameters.ContainsKey('ConvUuid')) { $ConvUuid } else { $oldUuid }
    $resolvedTabId = if ($PSBoundParameters.ContainsKey('TabId')) { $TabId } elseif ($existing -and $existing.PSObject.Properties['tab_id']) { [string]$existing.tab_id } else { '' }
    $resolvedTitle = if ($PSBoundParameters.ContainsKey('Title')) { $Title } elseif ($existing -and $existing.PSObject.Properties['title']) { [string]$existing.title } else { '' }
    $explicitValidProf = $false
    if ($BrowserProfile) {
        if ($effProvider -in @('gemini', 'claude') -and $BrowserProfile -like 'Desktop:*') {
            if ($cbpMap.Contains($effProvider) -and $cbpMap[$effProvider] -and $cbpMap[$effProvider] -notlike 'Desktop:*') {
                $resolvedProfile = [string]$cbpMap[$effProvider]
            } elseif ($oldProfile -and $oldProfile -notlike 'Desktop:*') {
                $resolvedProfile = $oldProfile
            } else {
                $defP = Resolve-RelayBrowserProfile '' $Context
                $resolvedProfile = if ($defP -and $defP -notlike 'Desktop:*') { $defP } else { 'Chrome:Default' }
            }
        } else {
            $resolvedProfile = $BrowserProfile
            $explicitValidProf = $true
        }
    } elseif ($effProvider -ne $prevProvider -or ($effProvider -in @('gemini', 'claude') -and $oldProfile -like 'Desktop:*')) {
        if ($cbpMap.Contains($effProvider) -and $cbpMap[$effProvider] -and -not ($effProvider -in @('gemini', 'claude') -and $cbpMap[$effProvider] -like 'Desktop:*')) {
            $resolvedProfile = [string]$cbpMap[$effProvider]
        } elseif ($oldProfile -and -not ($effProvider -in @('gemini', 'claude') -and $oldProfile -like 'Desktop:*')) {
            $resolvedProfile = $oldProfile
        } else {
            $defP = Resolve-RelayBrowserProfile '' $Context
            $resolvedProfile = if ($defP -and -not ($effProvider -in @('gemini', 'claude') -and $defP -like 'Desktop:*')) { $defP } else { 'Chrome:Default' }
        }
    } else {
        $resolvedProfile = $oldProfile
    }
    $cbpMap[$effProvider] = $resolvedProfile
    $resolvedLocked = if ($explicitValidProf) { $true } else { $oldLocked }
    $resolvedProjPrefix = if ($PSBoundParameters.ContainsKey('ProjectPrefix') -and $ProjectPrefix) {
        $ProjectPrefix.TrimEnd('/')
    } elseif ($existing -and $existing.PSObject.Properties['project_prefix'] -and $existing.project_prefix) {
        ([string]$existing.project_prefix).TrimEnd('/')
    } else { '' }

    if ($BrowserProfile -and $BrowserProfile -ne $oldProfile -and -not $PSBoundParameters.ContainsKey('ConvUuid')) {
        if ($oldUuid -and -not $retiredList.Contains($oldUuid)) {
            $retiredList.Add($oldUuid)
        }
        $resolvedConvUuid = ''
        $resolvedTabId = ''
    } elseif ($PSBoundParameters.ContainsKey('ConvUuid') -and $ConvUuid -and $oldUuid -and $ConvUuid -ne $oldUuid) {
        if (-not $retiredList.Contains($oldUuid)) {
            $retiredList.Add($oldUuid)
        }
        if ($retiredList.Contains($ConvUuid)) {
            [void]$retiredList.Remove($ConvUuid)
        }
    } elseif ($PSBoundParameters.ContainsKey('ConvUuid') -and $ConvUuid -and $retiredList.Contains($ConvUuid)) {
        [void]$retiredList.Remove($ConvUuid)
    }
    if ($PSBoundParameters.ContainsKey('ConvUuid') -and $ConvUuid -and $state.PSObject.Properties['queue'] -and $state.queue) {
        foreach ($qItem in @($state.queue)) {
            if ($qItem -and [string]$qItem.session_key -eq $SessionKey -and [string]$qItem.status -eq 'pending' -and [string]$qItem.mode -eq 'new_window_handover') {
                $qItem | Add-Member -NotePropertyName 'status' -NotePropertyValue 'superseded' -Force
            }
        }
    }

    $rawMode = if ($TargetMode) { $TargetMode } elseif ($existing -and $existing.PSObject.Properties['target_mode'] -and $existing.target_mode) { [string]$existing.target_mode } else { 'follow_window' }
    $resolvedMode = if ($rawMode -eq 'new_window') { 'new_window' } else { 'follow_window' }
    $resolvedModel = if ($TargetModel) { $TargetModel } elseif ($existing -and $existing.PSObject.Properties['target_model'] -and $existing.target_model) { [string]$existing.target_model } else { 'inherit' }
    $resolvedEffort = if ($ReasoningEffort) { $ReasoningEffort } elseif ($existing -and $existing.PSObject.Properties['reasoning_effort'] -and $existing.reasoning_effort) { [string]$existing.reasoning_effort } else { 'inherit' }
    if ($ReasoningEffort) {
        if ($ReasoningEffort -in @('低', '中', '高', '轻度', '标准', '深度', '极高', '最高', '深入', '超强', '极简', 'min', 'minimal', 'light', 'low', 'standard', 'medium', 'extended', 'high', 'xhigh', 'max', 'ultra')) {
            if ($resolvedModel -in @('gpt-6', 'gpt-6-instant')) { $resolvedModel = 'gpt-6-thinking' }
            elseif ($resolvedModel -in @('gpt-5-6', 'gpt-5-6-instant')) { $resolvedModel = 'gpt-5-6-thinking' }
        } elseif ($ReasoningEffort -in @('即时', '未开启思考', 'instant', 'none')) {
            $resolvedEffort = 'none'
            if ($resolvedModel -in @('gpt-6', 'gpt-6-thinking', 'inherit')) { $resolvedModel = 'gpt-6-instant' }
            elseif ($resolvedModel -in @('gpt-5-6', 'gpt-5-6-thinking')) { $resolvedModel = 'gpt-5-6-instant' }
        }
    } elseif ($TargetModel -in @('gpt-6-instant', 'gpt-5-6-instant')) {
        $resolvedEffort = 'none'
    }
    $resolvedAuto = if ($null -ne $AutoResendEnabled) { [bool]$AutoResendEnabled } elseif ($existing -and $existing.PSObject.Properties['auto_resend_enabled'] -and $null -ne $existing.auto_resend_enabled) { [bool]$existing.auto_resend_enabled } else { $true }
    $resolvedStallSec = if ($StallSeconds -gt 0) {
        $StallSeconds
    } elseif ($StallMinutes -gt 0) {
        [int][Math]::Round($StallMinutes * 60)
    } elseif ($existing -and $existing.PSObject.Properties['stall_seconds'] -and [int]$existing.stall_seconds -gt 0) {
        [int]$existing.stall_seconds
    } elseif ($existing -and $existing.PSObject.Properties['stall_minutes'] -and [double]$existing.stall_minutes -gt 0) {
        [int][Math]::Round([double]$existing.stall_minutes * 60)
    } else { 180 }
    $resolvedStall = if ($resolvedStallSec -lt 60) { [Math]::Round($resolvedStallSec / 60.0, 2) } else { [int][Math]::Max(1, [Math]::Round($resolvedStallSec / 60.0)) }
    $resolvedRetries = if ($MaxRetries -gt 0) { $MaxRetries } elseif ($existing -and $existing.PSObject.Properties['max_retries'] -and [int]$existing.max_retries -gt 0) { [int]$existing.max_retries } else { 1 }
    $lockedModel = if ($PSBoundParameters.ContainsKey('TargetModel') -and $TargetModel) {
        $TargetModel -notin @('inherit', 'auto')
    } elseif ($existing -and $existing.PSObject.Properties['user_locked_model']) {
        [bool]$existing.user_locked_model
    } else {
        $resolvedModel -notin @('', 'inherit', 'auto')
    }
    $lockedEffort = if ($PSBoundParameters.ContainsKey('ReasoningEffort') -and $ReasoningEffort) {
        $resolvedEffort -notin @('inherit', 'auto')
    } elseif ($TargetModel -in @('gpt-6-instant', 'gpt-5-6-instant')) {
        $true
    } elseif ($existing -and $existing.PSObject.Properties['user_locked_effort']) {
        [bool]$existing.user_locked_effort
    } else {
        $resolvedEffort -notin @('', 'inherit', 'auto')
    }
    $lastLiveModel = if ($existing -and $existing.PSObject.Properties['last_live_model'] -and $existing.last_live_model) { [string]$existing.last_live_model } else { '' }
    $lastLiveEffort = if ($existing -and $existing.PSObject.Properties['last_live_effort'] -and $existing.last_live_effort) { [string]$existing.last_live_effort } else { '' }

    $newBinding = [pscustomobject]@{
        provider = $effProvider
        conv_uuid = $resolvedConvUuid
        tab_id = $resolvedTabId
        title = $resolvedTitle
        browser = ($resolvedProfile -split ':')[0]
        browser_profile = $resolvedProfile
        carrier = $resolvedProfile
        carrier_by_provider = [pscustomobject]$cbpMap
        user_locked_browser = $resolvedLocked
        target_mode = $resolvedMode
        target_model = $resolvedModel
        reasoning_effort = $resolvedEffort
        user_locked_model = $lockedModel
        user_locked_effort = $lockedEffort
        last_live_model = $lastLiveModel
        last_live_effort = $lastLiveEffort
        auto_resend_enabled = $resolvedAuto
        stall_seconds = $resolvedStallSec
        stall_minutes = $resolvedStall
        max_retries = $resolvedRetries
        project_prefix = $resolvedProjPrefix
        retired_uuids = $retiredList.ToArray()
        updated_at = [DateTimeOffset]::UtcNow.ToString('o')
    }
    $state.session_bindings | Add-Member -NotePropertyName $SessionKey -NotePropertyValue $newBinding -Force

    $curBrk = if ($state.breakers.PSObject.Properties[$SessionKey]) { $state.breakers.$SessionKey } else { [pscustomobject]@{ session_key = $SessionKey; stage = 'Idle'; retry_count = 0 } }
    $curBrk | Add-Member -NotePropertyName 'auto_enabled' -NotePropertyValue $resolvedAuto -Force
    $curBrk | Add-Member -NotePropertyName 'stall_seconds' -NotePropertyValue $resolvedStallSec -Force
    $curBrk | Add-Member -NotePropertyName 'stall_minutes' -NotePropertyValue $resolvedStall -Force
    $curBrk | Add-Member -NotePropertyName 'max_retries' -NotePropertyValue $resolvedRetries -Force
    if ($resolvedAuto -and $curBrk.PSObject.Properties['stage'] -and $curBrk.stage -eq 'Tripped') {
        $curBrk.stage = 'Idle'
        $curBrk | Add-Member -NotePropertyName 'tripped' -NotePropertyValue $false -Force
        $curBrk | Add-Member -NotePropertyName 'retry_count' -NotePropertyValue 0 -Force
    }
    $state.breakers | Add-Member -NotePropertyName $SessionKey -NotePropertyValue $curBrk -Force

    if ($Provider -and $state.session_bindings.PSObject.Properties[$SessionKey]) {
        if ($existing -and (Get-WebRoomProvider $existing) -ne $Provider) {
            foreach ($field in @('conv_uuid', 'tab_id', 'project_prefix')) { $newBinding | Add-Member $field '' -Force }
            if ($oldUuid -and $retiredList -notcontains $oldUuid) { $retiredList.Add($oldUuid) }
            $newBinding | Add-Member retired_uuids @($retiredList) -Force
        }
        $newBinding | Add-Member provider $Provider -Force
    }
    Save-WebBridgeState $Context $state
    return [pscustomobject]@{
        ok = $true
        binding = $newBinding
        breaker = $curBrk
    }
}

function Resolve-BrowserExecutablePath {
    param([string]$BrowserName = 'Chrome')
    $isEdge = ($BrowserName -match 'Edge|msedge')
    $candidates = if ($isEdge) {
        @(
            'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
            'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
            "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe"
        )
    } else {
        @(
            'C:\Program Files\Google\Chrome\Application\chrome.exe',
            'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe',
            "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
        )
    }
    foreach ($cand in $candidates) {
        if ($cand -and (Test-Path -LiteralPath $cand)) { return $cand }
    }
    $regLeaf = if ($isEdge) { 'msedge.exe' } else { 'chrome.exe' }
    foreach ($regPath in @(
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$regLeaf",
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$regLeaf"
    )) {
        try {
            $val = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).'(default)'
            if ($val) {
                $cleanVal = ([string]$val).Trim('"')
                if (Test-Path -LiteralPath $cleanVal) { return $cleanVal }
            }
        } catch { }
    }
    return ''
}

function Start-ChatGptDesktopApp {
    # Cold-start or wake the ChatGPT Desktop App (MSIX `OpenAI.Codex`). Never falls back to a browser and never kills the process
    # (it also hosts the user's local Codex tasks).
    # Non-minimized path returns [bool]: $true only when a visible, non-minimized ChatGPT window was verified on screen.
    param([switch]$Minimized, $Context = $null)
    $exe = ''
    $aumid = 'OpenAI.Codex_2p2nqsd0c76g0!App'
    try {
        $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
        if ($pkg) {
            if ($pkg.PackageFamilyName) { $aumid = "$($pkg.PackageFamilyName)!App" }
            if ($pkg.InstallLocation) {
                $candidate = Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'
                if (Test-Path -LiteralPath $candidate) { $exe = $candidate }
            }
        }
    } catch { }

    $allProcs = @(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue)
    if ($Minimized) {
        if ($allProcs.Count -gt 0) { return }
        if ($exe) {
            Start-Process -FilePath $exe -ArgumentList '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=9222' -WindowStyle Minimized | Out-Null
        } else {
            Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$aumid" | Out-Null
        }
        return
    }

    if ($allProcs.Count -gt 0) {
        # a) Ask the desktop app itself (through the hub / CDP) to run its built-in open-current-main-window + stealFocus. Silent on failure.
        try { [void](Invoke-StudioHubAction -Context $Context -Payload @{ action = 'desktop_wake_main_window' }) } catch { }
        # b-d) Enumerate every ChatGPT.exe top-level window (hidden ones included), restore + focus-unlock, verify within 2.5s.
        if (Show-RelayProcessMainWindow -ProcessName @('ChatGPT') -TimeoutMs 2500 -Focus) { return $true }
        # Still no visible window (tray-only): MSIX shell activation re-opens the main window of the SAME process (keeps CDP alive).
        try { Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$aumid" | Out-Null } catch { }
        return [bool](Show-RelayProcessMainWindow -ProcessName @('ChatGPT') -TimeoutMs 2500 -Focus)
    }

    # Completely closed: cold-start with remote-debugging-port=9222 in normal foreground mode, then verify within 8s.
    try {
        if ($exe) {
            Start-Process -FilePath $exe -ArgumentList '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=9222' -WindowStyle Normal | Out-Null
        } else {
            Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$aumid" | Out-Null
        }
    } catch { return $false }
    return [bool](Show-RelayProcessMainWindow -ProcessName @('ChatGPT') -TimeoutMs 8000 -Focus)
}

function Open-BridgeHandoverWindow {
    # Opens (or wakes) the handover window. Returns [bool]: whether a visible, non-minimized window was verified on screen.
    param(
        [string]$Url = 'https://chatgpt.com/?relay_handover=1',
        [string]$BrowserProfile = '',
        $Context = $null
    )
    $BrowserProfile = Resolve-RelayBrowserProfile $BrowserProfile $Context
    if ($BrowserProfile -match '^Desktop:') {
        return [bool](Start-ChatGptDesktopApp -Context $Context)
    }
    if ($BrowserProfile -match '^Edge:(.+)$') {
        $edgeProf = $matches[1]
        $edgeExe = Resolve-BrowserExecutablePath -BrowserName 'Edge'
        if ($edgeExe) {
            Start-Process -FilePath $edgeExe -ArgumentList "--profile-directory=`"$edgeProf`"", "`"$Url`"" -WindowStyle Normal | Out-Null
            return [bool](Show-RelayProcessMainWindow -ProcessName @('msedge') -TimeoutMs 4000 -WakeDelayMs 1500)
        }
    }
    $chromeProf = if ($BrowserProfile -match '^Chrome:(.+)$') { $matches[1] } elseif ($BrowserProfile) { $BrowserProfile } else { 'Default' }
    $chromeExe = Resolve-BrowserExecutablePath -BrowserName 'Chrome'
    if ($chromeExe) {
        Start-Process -FilePath $chromeExe -ArgumentList "--profile-directory=`"$chromeProf`"", "`"$Url`"" -WindowStyle Normal | Out-Null
        return [bool](Show-RelayProcessMainWindow -ProcessName @('chrome') -TimeoutMs 4000 -WakeDelayMs 1500)
    }
    Start-Process $Url | Out-Null
    return [bool](Show-RelayProcessMainWindow -ProcessName @('chrome', 'msedge', 'firefox') -ClassName '' -TimeoutMs 4000 -WakeDelayMs 1500)
}

function Build-OfflineSessionQueueSlice {
    param($State, [string]$SessionKey)
    if (-not $SessionKey) {
        return [pscustomobject]@{
            PendingQueue = @()
            PendingQueueCount = 0
            SentWebMessages = @()
            HasInFlightQueue = $false
        }
    }
    $qArr = @(if ($State -and $State.PSObject.Properties['queue'] -and $State.queue) { $State.queue })
    $pendingOnly = @(foreach ($qItem in @($qArr | Where-Object { $_ -and [string]$_.session_key -eq $SessionKey -and [string]$_.status -eq 'pending' })) {
        $dtQ = ConvertTo-LocalDateTimeOffset $qItem.created_at $null
        $tStr = if ($dtQ) { $dtQ.ToString('MM-dd HH:mm:ss') } else { '刚刚' }
        $dTxt = if ($qItem.PSObject.Properties['display_text'] -and $qItem.display_text) { [string]$qItem.display_text } elseif ($qItem.PSObject.Properties['prompt'] -and $qItem.prompt) { [string]$qItem.prompt } else { '' }
        [pscustomobject]@{
            Id = $(if ($qItem.PSObject.Properties['id']) { [string]$qItem.id } else { '' })
            TimeText = $tStr
            CreatedAt = $(if ($qItem.PSObject.Properties['created_at']) { ConvertTo-IsoDateText $qItem.created_at } else { '' })
            Text = $dTxt
            Prompt = $(if ($qItem.PSObject.Properties['prompt']) { [string]$qItem.prompt } else { $dTxt })
            Status = [string]$qItem.status
            Mode = $(if ($qItem.PSObject.Properties['mode']) { [string]$qItem.mode } else { '' })
            DeferUntilStopped = [bool]($qItem.PSObject.Properties['defer_until_stopped'] -and $qItem.defer_until_stopped)
            BrowserProfile = $(if ($qItem.PSObject.Properties['browser_profile']) { [string]$qItem.browser_profile } else { '' })
            TargetModel = $(if ($qItem.PSObject.Properties['target_model']) { [string]$qItem.target_model } else { 'inherit' })
            ReasoningEffort = $(if ($qItem.PSObject.Properties['reasoning_effort']) { [string]$qItem.reasoning_effort } else { 'inherit' })
        }
    })
    $rawMsgs = @(foreach ($qItem in @($qArr | Where-Object { $_ -and [string]$_.session_key -eq $SessionKey -and [string]$_.status -notin @('superseded', 'cancelled') })) {
        $dtQ = ConvertTo-LocalDateTimeOffset $qItem.created_at $null
        $tStr = if ($dtQ) { $dtQ.ToString('MM-dd HH:mm:ss') } else { '刚刚' }
        $dTxt = if ($qItem.PSObject.Properties['display_text'] -and $qItem.display_text) { [string]$qItem.display_text } elseif ($qItem.PSObject.Properties['prompt'] -and $qItem.prompt) { [string]$qItem.prompt } else { '' }
        [pscustomobject]@{
            Id = $(if ($qItem.PSObject.Properties['id']) { [string]$qItem.id } else { '' })
            TimeText = $tStr
            CreatedAt = $(if ($qItem.PSObject.Properties['created_at']) { ConvertTo-IsoDateText $qItem.created_at } else { '' })
            Text = $dTxt
            Prompt = $(if ($qItem.PSObject.Properties['prompt']) { [string]$qItem.prompt } else { $dTxt })
            Status = [string]$qItem.status
            Mode = $(if ($qItem.PSObject.Properties['mode']) { [string]$qItem.mode } else { '' })
            DeferUntilStopped = [bool]($qItem.PSObject.Properties['defer_until_stopped'] -and $qItem.defer_until_stopped)
            BrowserProfile = $(if ($qItem.PSObject.Properties['browser_profile']) { [string]$qItem.browser_profile } else { '' })
            TargetModel = $(if ($qItem.PSObject.Properties['target_model']) { [string]$qItem.target_model } else { 'inherit' })
            ReasoningEffort = $(if ($qItem.PSObject.Properties['reasoning_effort']) { [string]$qItem.reasoning_effort } else { 'inherit' })
        }
    })
    if ($rawMsgs.Count -gt 1) { [Array]::Reverse($rawMsgs) }
    $hasClaimed = @($rawMsgs | Where-Object { $_.Status -eq 'claimed' }).Count -gt 0
    return [pscustomobject]@{
        PendingQueue = $pendingOnly
        PendingQueueCount = $pendingOnly.Count
        SentWebMessages = @($rawMsgs | Select-Object -First 20)
        HasInFlightQueue = ($pendingOnly.Count -gt 0 -or $hasClaimed)
    }
}

function Send-WebBridgeMessage {
    param(
        $Context,
        $Session,
        [ValidateSet('in_place_wakeup','new_window_handover','custom_message','follow_window')][string]$Mode = 'in_place_wakeup',
        [string]$CustomUserText = '',
        [string]$BrowserProfile = '',
        [string]$TargetModel = '',
        [string]$Provider = '',
        [string]$ReasoningEffort = '',
        [switch]$DeferUntilStopped,
        [switch]$StopAndRetire,
        [switch]$OpenBrowserOnHandover,
        [bool]$IsSinglePaneReplace = $true
    )
    if (-not $Session) {
        $Session = [pscustomobject]@{
            SessionKey = '__new_task__'
            WfrId = '__new_task__'
            Title = '新发起任务'
            ShortTitle = '新发起任务'
            StepCountText = '0 / 0 步'
            CommandCount = 0
            ProgressPercent = 0
        }
        $Mode = 'new_window_handover'
    }
    $wfrId = if ($Session.PSObject.Properties['WfrId'] -and $Session.WfrId) { [string]$Session.WfrId } else { [string]$Session.SessionKey }
    $shortTitle = if ($Session.PSObject.Properties['ShortTitle'] -and $Session.ShortTitle) { [string]$Session.ShortTitle } else { [string]$Session.Title }

    # Primary Path (Cleanup 2): Delegate directly to Python Hub (:8766) first without duplicate local disk reads!
    $hubPayload = @{
        action = 'enqueue_message'
        session_key = [string]$Session.SessionKey
        wfr_id = $wfrId
        target_title = $shortTitle
        mode = $(if ($Mode -eq 'follow_window') { '' } else { $Mode })
        user_text = $CustomUserText
        command_count = [int]$Session.CommandCount
        progress_percent = [int]$Session.ProgressPercent
        defer_until_stopped = [bool]$DeferUntilStopped
        stop_and_retire = [bool]$StopAndRetire
        open_browser = [bool]($OpenBrowserOnHandover -and (-not $DeferUntilStopped) -and (-not $Context.Isolated))
        is_single_pane_replace = [bool]$IsSinglePaneReplace
    }
    $effMsgProvider = if ($Provider) {
        Resolve-CanonicalPlatform $Provider
    } elseif ($Session.PSObject.Properties['Provider'] -and $Session.Provider) {
        Resolve-CanonicalPlatform ([string]$Session.Provider)
    } else { '' }
    if ($effMsgProvider) { $hubPayload['provider'] = $effMsgProvider }
    if ($BrowserProfile) { $hubPayload['browser_profile'] = $BrowserProfile }
    if ($TargetModel) { $hubPayload['target_model'] = $TargetModel }
    if ($ReasoningEffort) { $hubPayload['reasoning_effort'] = $ReasoningEffort }

    $hubMsgResp = Invoke-StudioHubAction -Context $Context -Payload $hubPayload
    if ($hubMsgResp -and $hubMsgResp.ok) {
        $mObj = if ($hubMsgResp.PSObject.Properties['message'] -and $hubMsgResp.message) { $hubMsgResp.message } else { $null }
        $retMsgId = if ($hubMsgResp.PSObject.Properties['message_id'] -and $hubMsgResp.message_id) { [string]$hubMsgResp.message_id } elseif ($mObj -and $mObj.id) { [string]$mObj.id } else { '' }
        $retMode = if ($mObj -and $mObj.PSObject.Properties['mode'] -and $mObj.mode) { [string]$mObj.mode } else { $Mode }
        $retPrompt = if ($mObj -and $mObj.PSObject.Properties['prompt'] -and $mObj.prompt) { [string]$mObj.prompt } else { $CustomUserText }
        $retHandoverUrl = if ($hubMsgResp.PSObject.Properties['handover_url'] -and $hubMsgResp.handover_url) { [string]$hubMsgResp.handover_url } else { '' }
        $retProf = if ($mObj -and $mObj.PSObject.Properties['browser_profile'] -and $mObj.browser_profile) { [string]$mObj.browser_profile } elseif ($BrowserProfile) { $BrowserProfile } else { '' }
        $retModel = if ($mObj -and $mObj.PSObject.Properties['target_model'] -and $mObj.target_model) { [string]$mObj.target_model } elseif ($TargetModel) { $TargetModel } else { 'inherit' }
        $retEffort = if ($mObj -and $mObj.PSObject.Properties['reasoning_effort'] -and $mObj.reasoning_effort) { [string]$mObj.reasoning_effort } elseif ($ReasoningEffort) { $ReasoningEffort } else { 'inherit' }
        $retStage = if ($hubMsgResp.PSObject.Properties['stage'] -and $hubMsgResp.stage) { [string]$hubMsgResp.stage } else { 'WakeupSent' }
        # Spec v4.1: a send from the launchpad makes the hub mint the formal tsk_<16hex> task; report its real key.
        $retSessionKey = if ($hubMsgResp.PSObject.Properties['session_key'] -and $hubMsgResp.session_key) { [string]$hubMsgResp.session_key } else { [string]$Session.SessionKey }
        $retCreated = [bool]($hubMsgResp.PSObject.Properties['created_task'] -and $hubMsgResp.created_task)
        $retQueueSlice = if ($hubMsgResp.PSObject.Properties['queue_slice']) { $hubMsgResp.queue_slice } else { $null }
        return [pscustomobject]@{
            MessageId = $retMsgId
            SessionKey = $retSessionKey
            CreatedTask = $retCreated
            Mode = $retMode
            Prompt = $retPrompt
            HandoverUrl = $retHandoverUrl
            BrowserProfile = $retProf
            TargetModel = $retModel
            ReasoningEffort = $retEffort
            StatusText = $(if ($retMode -eq 'new_window_handover') { '已触发新窗口接力交接' } else { '已向网页端投递消息' })
            Stage = $retStage
            QueueSlice = $retQueueSlice
            queue_slice = $retQueueSlice
        }
    }

    # Offline Fallback (only used when :8766 Hub is not running, e.g., isolated unit tests)
    $state = Get-WebBridgeState $Context
    $bEntry = if ($state.session_bindings -and $state.session_bindings.PSObject.Properties[$Session.SessionKey]) {
        $state.session_bindings.$($Session.SessionKey)
    } else { $null }
    if ($bEntry -and $effMsgProvider) {
        $bEntry | Add-Member -NotePropertyName 'provider' -NotePropertyValue $effMsgProvider -Force
    }
    $recordForMsgUrl = if ($bEntry) { $bEntry } elseif ($effMsgProvider) { [pscustomobject]@{ provider = $effMsgProvider } } else { $null }
    $browserProf = if ($BrowserProfile) { Resolve-RelayBrowserProfile $BrowserProfile $Context } elseif ($bEntry -and $bEntry.PSObject.Properties['browser_profile'] -and $bEntry.browser_profile) { Resolve-RelayBrowserProfile ([string]$bEntry.browser_profile) $Context } else { Resolve-RelayBrowserProfile '' $Context }
    $projPrefix = if ($bEntry -and $bEntry.PSObject.Properties['project_prefix'] -and $bEntry.project_prefix) { ([string]$bEntry.project_prefix).TrimEnd('/') } else { '' }
    $effModel = if ($TargetModel) { $TargetModel } elseif ($bEntry -and $bEntry.PSObject.Properties['target_model'] -and $bEntry.target_model) { [string]$bEntry.target_model } else { 'inherit' }
    $effEffort = if ($ReasoningEffort) { $ReasoningEffort } elseif ($bEntry -and $bEntry.PSObject.Properties['reasoning_effort'] -and $bEntry.reasoning_effort) { [string]$bEntry.reasoning_effort } else { 'inherit' }

    $convUuid = Get-VerifiedBindingConvUuid -State $state -Binding $bEntry -WfrId $wfrId
    $retiredUuids = @(if ($bEntry -and $bEntry.PSObject.Properties['retired_uuids'] -and $bEntry.retired_uuids) { @($bEntry.retired_uuids) })

    # Spec v4.4 Batch Follow Queueing + Cross-Browser Auto-Upgrade
    $existingPioneer = $null
    foreach ($qi in @($state.queue)) {
        if ($qi -and [string]$qi.session_key -eq [string]$Session.SessionKey -and [string]$qi.mode -eq 'new_window_handover' -and [string]$qi.status -in @('pending', 'claimed')) {
            $existingPioneer = $qi
            break
        }
    }
    $wouldHandover = ($Mode -eq 'new_window_handover') -or ($bEntry -and $bEntry.PSObject.Properties['target_mode'] -and $bEntry.target_mode -eq 'new_window') -or ((-not $convUuid) -and ($retiredUuids.Count -gt 0))
    if ($existingPioneer -and $wouldHandover -and (-not $StopAndRetire) -and [string]$Session.SessionKey -ne '__new_task__') {
        if (-not $CustomUserText.Trim()) {
            if ((-not $DeferUntilStopped) -and $existingPioneer.PSObject.Properties['defer_until_stopped'] -and [bool]$existingPioneer.defer_until_stopped) {
                $existingPioneer | Add-Member -NotePropertyName 'defer_until_stopped' -NotePropertyValue $false -Force
                Save-WebBridgeState $Context $state
            }
            return [pscustomobject]@{
                MessageId = [string]$existingPioneer.id
                SessionKey = [string]$Session.SessionKey
                CreatedTask = $false
                Mode = 'new_window_handover'
                Prompt = [string]$existingPioneer.prompt
                HandoverUrl = [string]$existingPioneer.handover_url
                BrowserProfile = $browserProf
                TargetModel = $effModel
                ReasoningEffort = $effEffort
                StatusText = '已复用在途新窗口接力交接'
                Stage = 'HandoverSent'
            }
        }
        $Mode = 'custom_message'
        $convUuid = ''
        $DeferUntilStopped = $false
        $OpenBrowserOnHandover = $false
    } elseif ($bEntry -and $bEntry.PSObject.Properties['target_mode'] -and $bEntry.target_mode -eq 'new_window' -and $Mode -ne 'new_window_handover') {
        $Mode = 'new_window_handover'
        $OpenBrowserOnHandover = (-not $DeferUntilStopped)
    } elseif ((-not $convUuid) -and ($retiredUuids.Count -gt 0) -and $Mode -ne 'new_window_handover') {
        $Mode = 'new_window_handover'
        $OpenBrowserOnHandover = (-not $DeferUntilStopped)
    }

    $liveMod = ''
    $liveEff = ''
    if ($Mode -eq 'new_window_handover' -and $state.PSObject.Properties['tabs'] -and $state.tabs) {
        $matchConv = if ($bEntry -and $bEntry.PSObject.Properties['conv_uuid'] -and $bEntry.conv_uuid) { [string]$bEntry.conv_uuid } else { $convUuid }
        $matchTab = if ($bEntry -and $bEntry.PSObject.Properties['tab_id'] -and $bEntry.tab_id) { [string]$bEntry.tab_id } else { '' }
        foreach ($tpLive in $state.tabs.PSObject.Properties) {
            $tvLive = $tpLive.Value
            if (-not $tvLive -or (Get-WebRoomProvider $tvLive) -ne (Get-WebRoomProvider $bEntry)) { continue }
            $tvConv = if ($tvLive.PSObject.Properties['conv_uuid']) { [string]$tvLive.conv_uuid } else { '' }
            $tvId = if ($tvLive.PSObject.Properties['tab_id']) { [string]$tvLive.tab_id } else { [string]$tpLive.Name }
            if (($matchConv -and $tvConv -eq $matchConv) -or ($matchTab -and $tvId -eq $matchTab)) {
                if ($tvLive.PSObject.Properties['current_model'] -and $tvLive.current_model -and [string]$tvLive.current_model -notin @('inherit', 'auto')) {
                    $liveMod = [string]$tvLive.current_model
                    if ($bEntry) { $bEntry | Add-Member -NotePropertyName 'last_live_model' -NotePropertyValue $liveMod -Force }
                }
                if ($tvLive.PSObject.Properties['current_effort'] -and $tvLive.current_effort -and [string]$tvLive.current_effort -notin @('inherit', 'auto')) {
                    $liveEff = [string]$tvLive.current_effort
                    if ($bEntry) { $bEntry | Add-Member -NotePropertyName 'last_live_effort' -NotePropertyValue $liveEff -Force }
                }
                break
            }
        }
    }

    if ($Mode -eq 'new_window_handover' -and $StopAndRetire) {
        $oldConvToStop = if ($bEntry -and $bEntry.PSObject.Properties['conv_uuid'] -and $bEntry.conv_uuid) { [string]$bEntry.conv_uuid } else { $convUuid }
        if ($oldConvToStop) {
            $retList = New-Object 'System.Collections.Generic.List[object]'
            if ($state.PSObject.Properties['retire_actions'] -and $state.retire_actions) {
                foreach ($ra in @($state.retire_actions)) {
                    if ($ra) { $retList.Add($ra) }
                }
            }
            $retList.Add([pscustomobject]@{
                id = 'ret_' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
                session_key = [string]$Session.SessionKey
                conv_uuid = $oldConvToStop
                tab_id = $(if ($bEntry -and $bEntry.PSObject.Properties['tab_id']) { [string]$bEntry.tab_id } else { '' })
                browser_profile = $browserProf
                project_prefix = $projPrefix
                reason = 'manual_stop_and_retire'
                stop_before_archive = $true
                status = 'pending'
                attempts = 0
                created_at = [DateTimeOffset]::UtcNow.ToString('o')
            })
            while ($retList.Count -gt 50) { $retList.RemoveAt(0) }
            $state | Add-Member -NotePropertyName 'retire_actions' -NotePropertyValue $retList.ToArray() -Force
            if ($bEntry) {
                if ($oldConvToStop -notin $retiredUuids) {
                    $retiredUuids = @($retiredUuids) + @($oldConvToStop)
                    $bEntry | Add-Member -NotePropertyName 'retired_uuids' -NotePropertyValue $retiredUuids -Force
                }
                $bEntry | Add-Member -NotePropertyName 'conv_uuid' -NotePropertyValue '' -Force
                $bEntry | Add-Member -NotePropertyName 'tab_id' -NotePropertyValue '' -Force
            }
            $convUuid = ''
        }
    }

    if ($Mode -eq 'new_window_handover') {
        if ((-not $TargetModel) -and $effModel -in @('', 'inherit', 'auto')) {
            if ($liveMod) { $effModel = $liveMod }
            elseif ($bEntry -and $bEntry.PSObject.Properties['last_live_model'] -and $bEntry.last_live_model -and [string]$bEntry.last_live_model -notin @('inherit', 'auto')) {
                $effModel = [string]$bEntry.last_live_model
            }
        }
        if ((-not $ReasoningEffort) -and $effEffort -in @('', 'inherit', 'auto')) {
            if ($liveEff) { $effEffort = $liveEff }
            elseif ($bEntry -and $bEntry.PSObject.Properties['last_live_effort'] -and $bEntry.last_live_effort -and [string]$bEntry.last_live_effort -notin @('inherit', 'auto')) {
                $effEffort = [string]$bEntry.last_live_effort
            }
        }
    } elseif ($bEntry) {
        if ((-not $TargetModel) -and $bEntry.PSObject.Properties['user_locked_model'] -and (-not [bool]$bEntry.user_locked_model)) {
            $effModel = 'inherit'
        }
        if ((-not $ReasoningEffort) -and $bEntry.PSObject.Properties['user_locked_effort'] -and (-not [bool]$bEntry.user_locked_effort)) {
            $effEffort = 'inherit'
        }
    }

    $autoCfg = Get-AutoResendConfig $Context
    $prompt = if ($Session.SessionKey -eq '__new_task__') {
        if ($CustomUserText.Trim()) { $CustomUserText.Trim() } else { '请调用当前已连接的本机 MCP 工具（含 task_manage 接口）接管并开始新任务。' }
    } elseif ($Mode -eq 'new_window_handover') {
        $baseHandover = New-HandoverPrompt -Session $Session -CustomUserText ''
        if ($CustomUserText.Trim()) {
            "$baseHandover`n`n【用户追加指令】：`n$($CustomUserText.Trim())"
        } else {
            $baseHandover
        }
    } elseif ($Mode -in @('follow_window', 'custom_message')) {
        if ($CustomUserText.Trim()) {
            $CustomUserText.Trim()
        } else {
            '请继续'
        }
    } else {
        New-StallWakeupPrompt -Session $Session -CustomUserText $CustomUserText
    }

    $displayText = if ($Session.SessionKey -eq '__new_task__') {
        $prompt
    } elseif ($Mode -eq 'new_window_handover') {
        if ($CustomUserText.Trim()) {
            "【新窗交接 + 追加指令】$($CustomUserText.Trim())"
        } else {
            $prompt
        }
    } elseif ($CustomUserText.Trim()) {
        $CustomUserText.Trim()
    } elseif ($Mode -eq 'follow_window') {
        '请继续'
    } else {
        "请核对本机最新进度（$($Session.StepCountText)），继续推进当前未完成步骤。"
    }

    $modelSlug = ''
    if ($effModel -and $effModel -notin @('inherit', 'auto') -and $effModel -notmatch '网页当前|跟随') {
        $availModels = @(Get-ProviderAvailableModels $state (Get-WebRoomProvider $bEntry))
        foreach ($am in $availModels) {
            if ($am -and $am.PSObject.Properties['slug'] -and $am.slug) {
                $amSlug = [string]$am.slug
                $amTitle = if ($am.PSObject.Properties['title']) { [string]$am.title } else { '' }
                if ($effModel -ieq $amSlug -or ($amTitle -and $effModel -ieq $amTitle)) {
                    $modelSlug = $amSlug
                    break
                }
            }
        }
        if (-not $modelSlug) {
            $modelSlug = ([regex]::Replace($effModel.ToLowerInvariant().Replace('.', '-'), '[^a-z0-9_-]+', '-')).Trim('-')
        }
    }

    $msgId = 'msg_' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + '_' + [Guid]::NewGuid().ToString('N').Substring(0, 4)
    $baseUrl = Get-WebRoomUrl -Record $recordForMsgUrl -ProjectPrefix $projPrefix
    $handoverUrl = Format-RelayHandoverUrl -BaseUrl $baseUrl -MsgId $msgId -ModelSlug $modelSlug

    $effDefer = [bool]($DeferUntilStopped -and [string]$Session.SessionKey -ne '__new_task__')
    $newItem = [pscustomobject]@{
        id = $msgId
        provider = (Get-WebRoomProvider $recordForMsgUrl)
        session_key = [string]$Session.SessionKey
        wfr_id = $wfrId
        conv_uuid = $(if ($Mode -eq 'new_window_handover') { '' } else { $convUuid })
        browser_profile = $browserProf
        project_prefix = $projPrefix
        target_title = $shortTitle
        mode = $Mode
        target_model = $effModel
        reasoning_effort = $effEffort
        handover_url = $handoverUrl
        display_text = $displayText
        prompt = $prompt
        text = $prompt
        status = 'pending'
        defer_until_stopped = $effDefer
        manual_send = $true
        has_user_text = [bool]$CustomUserText.Trim()
        is_auto_wakeup = $false
        created_at = [DateTimeOffset]::UtcNow.ToString('o')
        delivered_at = ''
        delivered_tab_id = ''
    }

    $qList = New-Object 'System.Collections.Generic.List[object]'
    foreach ($existingItem in @($state.queue)) {
        if (-not $existingItem) { continue }
        if ([string]$existingItem.session_key -eq [string]$Session.SessionKey -and [string]$existingItem.status -eq 'pending') {
            $isAutoWake = ($existingItem.PSObject.Properties['is_auto_wakeup'] -and [bool]$existingItem.is_auto_wakeup) -or ([string]$existingItem.mode -eq 'in_place_wakeup')
            $existingHasUserText = ($existingItem.PSObject.Properties['has_user_text'] -and [bool]$existingItem.has_user_text)
            if ($isAutoWake -or ($Mode -eq 'new_window_handover' -and [string]$existingItem.mode -eq 'new_window_handover' -and ($StopAndRetire -or (-not $existingHasUserText)))) {
                $existingItem | Add-Member -NotePropertyName 'status' -NotePropertyValue 'superseded' -Force
            }
        }
        $qList.Add($existingItem)
    }
    $qList.Add($newItem)
    while ($qList.Count -gt 40) { $qList.RemoveAt(0) }
    $state.queue = $qList.ToArray()

    if (-not $state.breakers) {
        $state | Add-Member -NotePropertyName 'breakers' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $fp = "$($Session.SessionKey)|$($Session.CommandCount)|$($Session.ProgressPercent)"
    $nowIso = [DateTimeOffset]::UtcNow.ToString('o')
    $curBreaker = if ($state.breakers -and $state.breakers.PSObject.Properties[$Session.SessionKey]) {
        $state.breakers.$($Session.SessionKey)
    } else { $null }
    $autoEn = if ($curBreaker -and $curBreaker.PSObject.Properties['auto_enabled']) { [bool]$curBreaker.auto_enabled } else { [bool]$autoCfg.Enabled }
    $prevRetries = if ($curBreaker -and $curBreaker.PSObject.Properties['retry_count']) { [int]$curBreaker.retry_count } else { 0 }
    $newRetryCount = if ($Mode -in @('custom_message', 'follow_window')) { $prevRetries } elseif ($Mode -eq 'new_window_handover') { 0 } else { [Math]::Min([int]$autoCfg.MaxRetries, $prevRetries + 1) }

    $newStage = if ($Mode -eq 'new_window_handover') { 'HandoverSent' } else { 'WakeupSent' }
    $statusNote = if ($Mode -eq 'new_window_handover') {
        if ($effDefer) { '已加入待发队列（等原网页本轮停稳后自动换新窗接力）' } else { "已发起新窗口接力交接" }
    } elseif ($Mode -in @('custom_message', 'follow_window')) {
        '已向网页端投递自定义消息（等待网页响应）'
    } else {
        "已自动重发 $newRetryCount/$($autoCfg.MaxRetries) 次"
    }

    $prevHandoverFp = if ($curBreaker -and $curBreaker.PSObject.Properties['handover_fingerprint'] -and $curBreaker.handover_fingerprint) { [string]$curBreaker.handover_fingerprint } else { '' }
    $bObj = [pscustomobject]@{
        session_key = [string]$Session.SessionKey
        fingerprint = $fp
        handover_fingerprint = $(if ($Mode -eq 'new_window_handover') { $fp } else { $prevHandoverFp })
        baseline_command_count = [int]$Session.CommandCount
        stage = $newStage
        retry_count = $newRetryCount
        max_retries = [int]$autoCfg.MaxRetries
        wakeup_sent_at = $(if ($Mode -ne 'new_window_handover') { $nowIso } elseif ($curBreaker -and $curBreaker.PSObject.Properties['wakeup_sent_at']) { ConvertTo-IsoDateText $curBreaker.wakeup_sent_at } else { '' })
        handover_sent_at = $(if ($Mode -eq 'new_window_handover') { $nowIso } else { '' })
        tripped_at = ''
        last_message = $statusNote
        auto_enabled = $autoEn
    }
    $state.breakers | Add-Member -NotePropertyName $Session.SessionKey -NotePropertyValue $bObj -Force
    Save-WebBridgeState $Context $state

    if ($Mode -eq 'new_window_handover' -and $OpenBrowserOnHandover -and (-not $effDefer) -and (-not $Context.Isolated)) {
        $hasLiveConnectedTab = $false
        $nowUtc = [DateTimeOffset]::UtcNow
        $targetFam = ($browserProf -split ':')[0]
        if ($state.tabs) {
            foreach ($tp in $state.tabs.PSObject.Properties) {
                $tVal = $tp.Value
                if ($tVal -and $tVal.PSObject.Properties['last_seen_at'] -and $tVal.last_seen_at) {
                    $seenDto = ConvertTo-LocalDateTimeOffset $tVal.last_seen_at $null
                    if ($seenDto -and ($nowUtc.ToLocalTime() - $seenDto).TotalSeconds -le 6.0) {
                        $tProf = if ($tVal.PSObject.Properties['browser_profile'] -and $tVal.browser_profile) { [string]$tVal.browser_profile } else { '' }
                        $tFam = ($tProf -split ':')[0]
                        if ($tFam -eq $targetFam -and (-not $tProf -or $tProf -eq $browserProf)) {
                            $hasLiveConnectedTab = $true
                            break
                        }
                    }
                }
            }
        }
        if (-not $hasLiveConnectedTab) {
            [void](Open-BridgeHandoverWindow -Url $handoverUrl -BrowserProfile $browserProf -Context $Context)
        }
    }
    $offQueueSlice = Build-OfflineSessionQueueSlice -State $state -SessionKey ([string]$Session.SessionKey)
    return [pscustomobject]@{
        MessageId = $msgId
        SessionKey = [string]$Session.SessionKey
        Mode = $Mode
        Prompt = $prompt
        HandoverUrl = $handoverUrl
        BrowserProfile = $browserProf
        TargetModel = $effModel
        ReasoningEffort = $effEffort
        StatusText = $statusNote
        Stage = $newStage
        QueueSlice = $offQueueSlice
        queue_slice = $offQueueSlice
    }
}

function Remove-WebBridgeQueuedMessage {
    param(
        $Context,
        [string]$SessionKey = '',
        [string]$MessageId = '',
        [switch]$CancelAllPending
    )
    $hubResp = Invoke-StudioHubAction -Context $Context -Payload @{
        action = 'delete_queued_message'
        session_key = $SessionKey
        msg_id = $MessageId
        cancel_all_pending = [bool]$CancelAllPending
    }
    if ($hubResp -and $hubResp.ok) {
        return $hubResp
    }
    $state = Get-WebBridgeState $Context
    $deletedCount = 0
    $resolvedSk = $SessionKey
    $nowIso = [DateTimeOffset]::UtcNow.ToString('o')
    foreach ($qi in @($state.queue)) {
        if (-not $qi -or [string]$qi.status -ne 'pending') { continue }
        if ($SessionKey -and [string]$qi.session_key -ne $SessionKey) { continue }
        if ($CancelAllPending -or ($MessageId -and [string]$qi.id -eq $MessageId)) {
            if (-not $resolvedSk -and $qi.PSObject.Properties['session_key'] -and $qi.session_key) {
                $resolvedSk = [string]$qi.session_key
            }
            $qi | Add-Member -NotePropertyName 'status' -NotePropertyValue 'cancelled' -Force
            $qi | Add-Member -NotePropertyName 'cancelled_at' -NotePropertyValue $nowIso -Force
            $deletedCount++
        }
    }
    if ($deletedCount -gt 0) {
        Save-WebBridgeState $Context $state
    }
    $offSlice = if ($resolvedSk) { Build-OfflineSessionQueueSlice -State $state -SessionKey $resolvedSk } else { $null }
    return [pscustomobject]@{
        ok = $true
        action = 'delete_queued_message'
        session_key = $resolvedSk
        msg_id = $MessageId
        changed = ($deletedCount -gt 0)
        deleted_count = $deletedCount
        queue_slice = $offSlice
        QueueSlice = $offSlice
    }
}

function Move-WebBridgeQueuedMessage {
    param(
        $Context,
        [string]$SessionKey = '',
        [Parameter(Mandatory)][string]$MessageId,
        [ValidateSet('up','down')][string]$Direction = 'up'
    )
    $hubResp = Invoke-StudioHubAction -Context $Context -Payload @{
        action = 'move_queued_message'
        session_key = $SessionKey
        msg_id = $MessageId
        direction = $Direction
    }
    if ($hubResp -and $hubResp.ok) {
        return $hubResp
    }
    $state = Get-WebBridgeState $Context
    $qArr = @($state.queue)
    $targetIdx = -1
    for ($idx = 0; $idx -lt $qArr.Count; $idx++) {
        if ($qArr[$idx] -and [string]$qArr[$idx].id -eq $MessageId -and [string]$qArr[$idx].status -eq 'pending') {
            $targetIdx = $idx
            break
        }
    }
    if ($targetIdx -lt 0) {
        $emptySlice = if ($SessionKey) { Build-OfflineSessionQueueSlice -State $state -SessionKey $SessionKey } else { $null }
        return [pscustomobject]@{ ok = $true; action = 'move_queued_message'; session_key = $SessionKey; msg_id = $MessageId; direction = $Direction; changed = $false; queue_slice = $emptySlice; QueueSlice = $emptySlice }
    }
    $effSk = if ($SessionKey) { $SessionKey } else { [string]$qArr[$targetIdx].session_key }
    $pendingIndices = New-Object 'System.Collections.Generic.List[int]'
    for ($idx = 0; $idx -lt $qArr.Count; $idx++) {
        if ($qArr[$idx] -and [string]$qArr[$idx].session_key -eq $effSk -and [string]$qArr[$idx].status -eq 'pending') {
            $pendingIndices.Add($idx)
        }
    }
    $pos = $pendingIndices.IndexOf($targetIdx)
    $changed = $false
    if ($Direction -eq 'up' -and $pos -gt 0) {
        $swapIdx = $pendingIndices[$pos - 1]
        $tmp = $qArr[$targetIdx]
        $qArr[$targetIdx] = $qArr[$swapIdx]
        $qArr[$swapIdx] = $tmp
        $changed = $true
    } elseif ($Direction -eq 'down' -and $pos -ge 0 -and $pos -lt ($pendingIndices.Count - 1)) {
        $swapIdx = $pendingIndices[$pos + 1]
        $tmp = $qArr[$targetIdx]
        $qArr[$targetIdx] = $qArr[$swapIdx]
        $qArr[$swapIdx] = $tmp
        $changed = $true
    }
    if ($changed) {
        $state.queue = $qArr
        Save-WebBridgeState $Context $state
    }
    $offSlice = Build-OfflineSessionQueueSlice -State $state -SessionKey $effSk
    return [pscustomobject]@{
        ok = $true
        action = 'move_queued_message'
        session_key = $effSk
        msg_id = $MessageId
        direction = $Direction
        changed = $changed
        queue_slice = $offSlice
        QueueSlice = $offSlice
    }
}

function Get-AutoResendConfig {
    param($Context)
    $state = Get-WebBridgeState $Context
    $raw = if ($state -and $state.PSObject.Properties['auto_resend_config'] -and $state.auto_resend_config) {
        $state.auto_resend_config
    } else { $null }
    $enabled = if ($raw -and $raw.PSObject.Properties['enabled'] -and $null -ne $raw.enabled) { [bool]$raw.enabled } else { $true }
    $stallMins = if ($raw -and $raw.PSObject.Properties['stall_minutes'] -and [double]$raw.stall_minutes -gt 0) { [double]$raw.stall_minutes } else { 3 }
    $stallSecs = if ($raw -and $raw.PSObject.Properties['stall_seconds'] -and [int]$raw.stall_seconds -gt 0) { [int]$raw.stall_seconds } else { [int][Math]::Round($stallMins * 60) }
    $maxRetries = if ($raw -and $raw.PSObject.Properties['max_retries'] -and [int]$raw.max_retries -ge 1) { [int]$raw.max_retries } else { 1 }
    return [pscustomobject]@{
        Enabled = $enabled
        StallMinutes = $(if ($stallSecs -lt 60) { [Math]::Round($stallSecs / 60.0, 2) } else { [int][Math]::Round($stallSecs / 60.0) })
        StallSeconds = $stallSecs
        MaxRetries = $maxRetries
    }
}

function Set-AutoResendConfig {
    param(
        $Context,
        [bool]$Enabled = $true,
        [int]$StallMinutes = 3,
        [int]$StallSeconds = 0,
        [int]$MaxRetries = 1
    )
    $state = Get-WebBridgeState $Context
    $effSecs = if ($StallSeconds -gt 0) { [Math]::Max(30, [Math]::Min(1800, $StallSeconds)) } else { [Math]::Max(1, [Math]::Min(30, $StallMinutes)) * 60 }
    $effMins = if ($effSecs -lt 60) { [Math]::Round($effSecs / 60.0, 2) } else { [int][Math]::Round($effSecs / 60.0) }
    $cfgObj = [pscustomobject]@{
        enabled = $Enabled
        stall_minutes = $effMins
        stall_seconds = $effSecs
        max_retries = [Math]::Max(1, [Math]::Min(5, $MaxRetries))
        updated_at = [DateTimeOffset]::UtcNow.ToString('o')
    }
    $state | Add-Member -NotePropertyName 'auto_resend_config' -NotePropertyValue $cfgObj -Force
    if ($state.breakers) {
        foreach ($bp in $state.breakers.PSObject.Properties) {
            if ($bp.Value) {
                $bp.Value | Add-Member -NotePropertyName 'auto_enabled' -NotePropertyValue $Enabled -Force
                $bp.Value | Add-Member -NotePropertyName 'max_retries' -NotePropertyValue $cfgObj.max_retries -Force
                if ($Enabled -and $bp.Value.stage -eq 'Tripped') {
                    $bp.Value.stage = 'Idle'
                    $bp.Value | Add-Member -NotePropertyName 'retry_count' -NotePropertyValue 0 -Force
                }
            }
        }
    }
    $hubCfgResp = Invoke-StudioHubAction -Context $Context -Payload @{
        action = 'update_resend_config'
        enabled = $Enabled
        stall_minutes = $cfgObj.stall_minutes
        stall_seconds = $cfgObj.stall_seconds
        max_retries = $cfgObj.max_retries
    }
    if (-not ($hubCfgResp -and $hubCfgResp.ok)) {
        Save-WebBridgeState $Context $state
    }
    return (Get-AutoResendConfig $Context)
}

function Set-SessionAutoWakeup {
    param($Context, [string]$SessionKey, [bool]$Enabled)
    $hubWakeResp = Invoke-StudioHubAction -Context $Context -Payload @{
        action = 'set_auto_wakeup'
        session_key = $SessionKey
        enabled = $Enabled
    }
    if ($hubWakeResp -and $hubWakeResp.ok) { return }
    $curCfg = Get-AutoResendConfig $Context
    if (-not $SessionKey) { return }
    $state = Get-WebBridgeState $Context
    if (-not $state.breakers) {
        $state | Add-Member -NotePropertyName 'breakers' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $cur = if ($state.breakers -and $state.breakers.PSObject.Properties[$SessionKey]) { $state.breakers.$SessionKey } else { $null }
    if ($cur) {
        $cur | Add-Member -NotePropertyName 'auto_enabled' -NotePropertyValue $Enabled -Force
        if ($Enabled -and $cur.stage -eq 'Tripped') {
            $cur.stage = 'Idle'
            $cur.last_message = "自动重发守护已就绪 (>$($curCfg.StallMinutes)分钟静默触发)"
        }
    } else {
        $bObj = [pscustomobject]@{
            session_key = $SessionKey
            fingerprint = ''
            baseline_command_count = 0
            stage = 'Idle'
            retry_count = 0
            max_retries = [int]$curCfg.MaxRetries
            wakeup_sent_at = ''
            handover_sent_at = ''
            tripped_at = ''
            last_message = $(if ($Enabled) { "自动重发守护已就绪 (>$($curCfg.StallMinutes)分钟静默触发)" } else { '自动重发已关闭' })
            auto_enabled = $Enabled
        }
        $state.breakers | Add-Member -NotePropertyName $SessionKey -NotePropertyValue $bObj -Force
    }
    Save-WebBridgeState $Context $state
}

function Get-WindowLayoutMemory {
    param($Context)
    $path = if ($Context.PSObject.Properties.Name -contains 'WindowLayoutPath' -and $Context.WindowLayoutPath) {
        $Context.WindowLayoutPath
    } else {
        Join-Path $Context.DataRoot 'window-layout.json'
    }
    $defaultPanes = @(
        [pscustomobject]@{ id = 101; session_key = ''; width_weight = 54; show_summary = $false }
    )
    $result = [pscustomobject]@{
        WinWidth = 1320
        WinHeight = 840
        RailWidth = 260
        RailCollapsed = $false
        ShowArchived = $true
        ThemeMode = 'system'
        HiddenRightPane = $null
        Panes = $defaultPanes
    }
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
            if ($raw) {
                if ($raw.PSObject.Properties.Name -contains 'win_width' -and $null -ne $raw.win_width -and [double]$raw.win_width -gt 0) {
                    $result.WinWidth = [int][Math]::Min(3840, [Math]::Max(740, [int][Math]::Round([double]$raw.win_width)))
                }
                if ($raw.PSObject.Properties.Name -contains 'win_height' -and $null -ne $raw.win_height -and [double]$raw.win_height -gt 0) {
                    $result.WinHeight = [int][Math]::Min(2400, [Math]::Max(500, [int][Math]::Round([double]$raw.win_height)))
                }
                if ($raw.PSObject.Properties.Name -contains 'rail_width' -and [double]$raw.rail_width -ge 150) {
                    $result.RailWidth = [int][Math]::Min(380, [Math]::Max(150, [int]$raw.rail_width))
                }
                if ($raw.PSObject.Properties.Name -contains 'rail_collapsed') {
                    $result.RailCollapsed = [bool]$raw.rail_collapsed
                }
                if ($raw.PSObject.Properties.Name -contains 'show_archived') {
                    $result.ShowArchived = [bool]$raw.show_archived
                }
                if ($raw.PSObject.Properties.Name -contains 'theme_mode' -and $raw.theme_mode) {
                    $result.ThemeMode = Resolve-NormalizedThemeMode ([string]$raw.theme_mode)
                }
                if ($raw.PSObject.Properties.Name -contains 'hidden_right_pane' -and $raw.hidden_right_pane) {
                    $hp = $raw.hidden_right_pane
                    $result.HiddenRightPane = [pscustomobject]@{
                        id = if ($hp.id) { [int]$hp.id } else { 199 }
                        session_key = if ($hp.session_key) { [string]$hp.session_key } else { '' }
                        width_weight = if ($hp.width_weight) { [double]$hp.width_weight } else { 38 }
                        show_summary = [bool]$hp.show_summary
                    }
                }
                if ($raw.PSObject.Properties.Name -contains 'panes' -and @($raw.panes).Count -gt 0) {
                    $seenIds = @{}
                    $maxId = 100
                    $loadedPanes = New-Object 'System.Collections.Generic.List[object]'
                    foreach ($p in @($raw.panes | Select-Object -First 4)) {
                        $sKey = if ($p.session_key) { [string]$p.session_key } else { '' }
                        $candId = if ($p.id) { [int]$p.id } else { $maxId + 1 }
                        if ($seenIds.ContainsKey($candId)) {
                            $candId = $maxId + 1
                        }
                        $seenIds[$candId] = $true
                        if ($candId -gt $maxId) { $maxId = $candId }
                        $loadedPanes.Add([pscustomobject]@{
                            id = $candId
                            session_key = $sKey
                            width_weight = if ($p.width_weight -and [double]$p.width_weight -gt 5) { [double]$p.width_weight } else { 50 }
                            show_summary = [bool]$p.show_summary
                        })
                    }
                    if ($loadedPanes.Count -gt 0) { $result.Panes = $loadedPanes.ToArray() }
                }
            }
        } catch { }
    }
    return $result
}

function Save-WindowLayoutMemory {
    param($Context, $Layout)
    if (-not $Layout) { return }
    $path = if ($Context.PSObject.Properties.Name -contains 'WindowLayoutPath' -and $Context.WindowLayoutPath) {
        $Context.WindowLayoutPath
    } else {
        Join-Path $Context.DataRoot 'window-layout.json'
    }
    $panesPayload = @(foreach ($p in @($Layout.Panes | Select-Object -First 4)) {
        [pscustomobject]@{
            id = [int]$p.id
            session_key = [string]$p.session_key
            width_weight = [Math]::Round([double]$p.width_weight, 1)
            show_summary = [bool]$p.show_summary
        }
    })
    $hiddenPayload = $null
    if ($Layout.PSObject.Properties.Name -contains 'HiddenRightPane' -and $Layout.HiddenRightPane) {
        $hp = $Layout.HiddenRightPane
        $hiddenPayload = [pscustomobject]@{
            id = [int]$hp.id
            session_key = [string]$hp.session_key
            width_weight = [Math]::Round([double]$hp.width_weight, 1)
            show_summary = [bool]$hp.show_summary
        }
    }
    $themeModeVal = if ($Layout.PSObject.Properties.Name -contains 'ThemeMode') {
        Resolve-NormalizedThemeMode ([string]$Layout.ThemeMode)
    } else {
        'system'
    }
    $payload = ConvertTo-Json -InputObject ([pscustomobject]@{
        schema_version = 1
        win_width = [int][Math]::Min(3840, [Math]::Max(740, [int][Math]::Round([double]$Layout.WinWidth)))
        win_height = [int][Math]::Min(2400, [Math]::Max(500, [int][Math]::Round([double]$Layout.WinHeight)))
        rail_width = [int][Math]::Round([double]$Layout.RailWidth)
        rail_collapsed = [bool]$Layout.RailCollapsed
        show_archived = [bool]$Layout.ShowArchived
        theme_mode = $themeModeVal
        hidden_right_pane = $hiddenPayload
        panes = $panesPayload
    }) -Depth 32
    Write-AtomicConnectionText $path $payload
}

function Reset-WindowLayoutMemory {
    param($Context)
    $prevTheme = (Get-WindowLayoutMemory $Context).ThemeMode
    $path = if ($Context.PSObject.Properties.Name -contains 'WindowLayoutPath' -and $Context.WindowLayoutPath) {
        $Context.WindowLayoutPath
    } else {
        Join-Path $Context.DataRoot 'window-layout.json'
    }
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    $fresh = Get-WindowLayoutMemory $Context
    $fresh.ThemeMode = Resolve-NormalizedThemeMode ([string]$prevTheme)
    Save-WindowLayoutMemory -Context $Context -Layout $fresh
    return $fresh
}

function ConvertTo-CleanGoalSubtitle {
    param([string]$Goal, [string]$LatestSummary = '')
    if (-not $Goal) { return '通过 OpenAI 隧道转发本机 MCP 工具指令' }
    $clean = $Goal.Trim()
    # Strip raw Windows paths, repo relative paths, and hex SHAs so the subtitle stays calm and readable
    $clean = [regex]::Replace($clean, '[A-Za-z]:\\[^\s，。；、）)]+', '')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_-])(?:docs|src|tests|worktree|control)[\\/][^\s，。；、）)]+', '')
    $clean = [regex]::Replace($clean, '候选\s*[0-9a-f]{7,40}\s*干净[，、\s]*', '')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_])(?:SHA)?[0-9a-f]{7,40}(?![A-Za-z0-9_])', '')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_-])worktree(?![A-Za-z0-9_-])', '独立工作树')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_-])spec(?![A-Za-z0-9_-])', '设计规范')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_-])integration(?![A-Za-z0-9_-])', '集成')
    $clean = [regex]::Replace($clean, '\s{2,}', ' ').Trim()
    $clean = $clean -replace '在独立\s*独立工作树\s*中', '于独立工作树'
    $clean = $clean -replace '按\s*顺序', '按计划顺序'
    $clean = $clean -replace '集成\s*开发与集成', '集成开发与'
    $clean = [regex]::Replace($clean, '(?<=[\u4e00-\u9fa5])\s+(?=[\u4e00-\u9fa5])', '')
    $clean = $clean.Trim('，', '。', '；', '、', ' ')
    $firstSentence = ($clean -split '[。；\r\n]')[0].Trim()
    if ($firstSentence.Length -gt 56) {
        $clauses = @($firstSentence -split '，' | Where-Object { $_.Trim().Length -gt 0 })
        if ($clauses.Count -ge 2) {
            $short = ($clauses[0..1] -join '，')
            if ($short.Length -gt 56) { $short = $short.Substring(0, 54) + '…' }
            return $short
        }
        return ($firstSentence.Substring(0, 54) + '…')
    }
    return $firstSentence
}

function ConvertTo-ReadableMilestone {
    param(
        [Alias('RawSummary')][string]$Summary,
        [Alias('Timestamp')][string]$TimeText = '',
        $Steps = @(),
        [string]$LatestAction = ''
    )
    if (-not $Summary) {
        return [pscustomobject]@{
            Title = '阶段进展已更新'
            TimeText = $TimeText
            Prose = '已记录最新阶段检查点。'
            TraceText = ''
            RawText = ''
            IsSuccess = $true
        }
    }
    $raw = $Summary.Trim()
    $techPart = $raw
    $body = $raw
    if ($raw -match '^(.*?)\s*\|\|\s*(.+)$') {
        $body = $matches[1].Trim()
        $techPart = $matches[2].Trim()
    }

    $stepId = ''
    if ($body -match '^completed=\[([^\]]*)\],\s*current=([^:：]+)[:：]\s*(.+)$') {
        $stepId = $matches[2].Trim()
        $body = $matches[3].Trim()
    } elseif ($body -match '^([a-zA-Z0-9_-]+)=(?:in_progress|completed|pending|done|blocked|failed)[:：]\s*(.+)$') {
        $stepId = $matches[1].Trim()
        $body = $matches[2].Trim()
    }
    if ($body -match '^(?:pass|done|completed|in_progress|step\s*\d+)[:：]\s*(.+)$') {
        $body = $matches[1].Trim()
    }

    # Build a crisp, distinct 1-line headline + 2-sentence plain-Chinese prose based on key milestone patterns
    $headline = ''
    $traceLine = ''

    if ($body -match '汇总诊断及有界后续提案已交付|已完整读取.*策略交接并落实诊断优先') {
        $headline = '已完成测试策略诊断报告并同步后续方案'
        $distilledProse = '已按最新测试策略完成只读诊断，期间未改动业务代码或发起新测试批次；汇总诊断报告与分步收敛方案已生成并同步至 GitHub。'
    } elseif ($body -match '最新策略交接.*转只读诊断与重新排期方案|切换到只读诊断与测试策略设计模式') {
        $headline = '切换为只读诊断模式并重排验证计划'
        $distilledProse = '已读取最新测试策略交接文档，暂停自动打补丁与整批跑测，转为只读诊断与最小闭环方案梳理，既有工作区文件保持完好。'
    } elseif ($body -match 'shared-gc-green-\d+\s*(\d+)/(\d+)\s*ACCEPTED' -and $body -match 'layout-navigation-green-\d+\s*(\d+)=(\d+)P(\d+)F') {
        $headline = '资源回收 99 项全过，页面导航 12/17 项通过'
        $distilledProse = '共享资源回收 99/99 项测试全部通过；页面布局与导航 17 项中 12 项通过，剩余 5 项旧测试夹具正在独立分支补齐。'
    } elseif ($body -match '此前95关联ACCEPTED' -and $body -match '前端23项22绿') {
        $headline = '后端 95 项关联验证通过，前端布局完成修复'
        $distilledProse = '此前 95 项后端关联验证已通过，前端 23 项中 22 项通过；正按单槽串行规则依次运行 Python 与前端回归测试。'
    } elseif ($body -match '117既有关键门禁及本轮来源96关联已通过') {
        $headline = '117 项关键门禁与 96 项关联验证已通过'
        $distilledProse = '既有 117 项核心门禁与本轮 96 项关联测试均已通过；前端 12 项验证中 8 项通过，剩余冲突提示细节正在隔离分支修复。'
    } elseif ($body -match '改为只读架构诊断，不继续编码或启动测试') {
        $headline = '启动前后端契约与失败证据只读架构诊断'
        $distilledProse = '按最新要求暂停编码与跑测，集中核对前后端数据契约与失败证据，梳理后端优先的最小业务闭环方案。'
    } else {
        # General fallback translator for any other unseparated checkpoint string
        $readable = $body
        $readable = [regex]::Replace($readable, 'https?://[^\s，。；、）)]+', '')
        $readable = [regex]::Replace($readable, '[A-Za-z]:\\[^\s，。；、）)]+', '本地交接文档')
        $readable = [regex]::Replace($readable, '(?<![A-Za-z0-9_-])(?:docs|src|tests|worktree|control)[\\/][^\s，。；、）)]+', '本地报告')
        $readable = [regex]::Replace($readable, '[A-Za-z0-9_.-]+\.(?:md|json|py|ts|js|ps1)', '')
        $readable = [regex]::Replace($readable, 'shared-gc-green-\d+\s*(\d+)/(\d+)\s*ACCEPTED', '资源回收 $1/$2 项通过')
        $readable = [regex]::Replace($readable, 'layout-navigation-green-\d+\s*(\d+)=(\d+)P(\d+)F', '页面导航 $1 项中 $2 项通过')
        $readable = [regex]::Replace($readable, '(?<![A-Za-z0-9_])(?:SHA)?[0-9a-f]{7,40}(?![A-Za-z0-9_])', '')
        $readable = [regex]::Replace($readable, '\+[a-z]+\d+[a-f0-9]+', '')
        $readable = [regex]::Replace($readable, 'session-[0-9a-f-]*', '单槽测试队列')
        $readable = [regex]::Replace($readable, '(?<![A-Za-z0-9_])c4-[a-z0-9-]+(?![A-Za-z0-9_])', '独立分支')
        $readable = [regex]::Replace($readable, '(?<![A-Za-z0-9_])r(\d+)(?![A-Za-z0-9_])', '第 $1 轮')
        $readable = [regex]::Replace($readable, '(\d+)/(\d+)\s*(?:pass|绿|ACCEPTED)', '$1/$2 项通过')
        $readable = [regex]::Replace($readable, '(\d+)=(\d+)P(\d+)F', '$1 项中 $2 项通过、$3 项待修')
        $readable = [regex]::Replace($readable, '(\d+)P(\d+)F', '$1 项通过、$2 项待修')
        $readable = $readable -replace '0skip/(?:unknown|cancel)/(?:notexecuted/)?(?:residual|残留)', '无跳过或残留项'
        $readable = $readable -replace 'native启动|原生启动', '原生进程启动'
        $readable = $readable -replace 'Spec/Standards|Standards/Spec|Standards\+Spec|双审', '代码规范与规格审查'
        $readable = $readable -replace 'ACCEPTED', '已通过'
        $readable = $readable -replace 'REJECTED', '已退回重测'
        $readable = $readable -replace '全部绿|全绿|已真绿|全部转绿|目标绿', '全部验证通过'
        $readable = $readable -replace '真红|仍红', '待修复'
        $readable = [regex]::Replace($readable, '\([^\)]{12,}\)', '')
        $readable = [regex]::Replace($readable, '（[^）]{14,}）', '')
        $readable = [regex]::Replace($readable, '\s{2,}', ' ').Trim()

        $sentences = @(
            ($readable -split '[。；\r\n]') |
            ForEach-Object { $_.Trim() } |
            Where-Object {
                $_.Length -gt 4 -and
                $_ -notmatch '^(?:integration|主线|恢复候选|原WIP|用户两笔记|两笔记|20未|21未|无push|现场)'
            }
        )
        $distilledProse = if ($sentences.Count -ge 2) {
            "$($sentences[0])；$($sentences[1])。"
        } elseif ($sentences.Count -eq 1) {
            "$($sentences[0])。"
        } else {
            $readable
        }
        if ($distilledProse.Length -gt 92) {
            $distilledProse = $distilledProse.Substring(0, 89).TrimEnd('，', '、', '；', '。', ' ') + '…'
        }

        $firstClause = ($distilledProse -split '[，。；：]')[0].Trim()
        if ($firstClause.Length -ge 6 -and $firstClause.Length -le 22) {
            $headline = $firstClause
        } elseif ($firstClause.Length -gt 22) {
            $headline = $firstClause.Substring(0, 21) + '…'
        } else {
            $headline = '阶段验证进展更新'
        }
    }

    return [pscustomobject]@{
        Title = $headline
        TimeText = $TimeText
        Prose = $distilledProse
        TraceText = $traceLine
        RawText = $techPart
        IsSuccess = ($raw -notmatch '失败|阻塞|仍红|1fail|[1-9]F')
    }
}

function Get-SessionAliases {
    param($Context)
    $result = @{}
    $path = if ($Context.PSObject.Properties.Name -contains 'SessionAliasesPath' -and $Context.SessionAliasesPath) { $Context.SessionAliasesPath } else { Join-Path $Context.DataRoot 'session-aliases.json' }
    if (Test-Path -LiteralPath $path) {
        try {
            $obj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
            if ($obj -and $obj.PSObject.Properties.Name -contains 'aliases' -and $obj.aliases) {
                foreach ($p in $obj.aliases.PSObject.Properties) {
                    if ($p.Value) { $result[$p.Name] = [string]$p.Value }
                }
            }
        } catch { }
    }
    return $result
}

function Set-SessionAlias {
    param($Context, [string]$SessionKey, [string]$Title)
    if (-not $SessionKey) { return }
    $clean = if ($null -ne $Title) { $Title.Trim() } else { '' }
    $hubResp = Invoke-StudioHubAction -Context $Context -Payload @{ action = 'set_alias'; session_key = $SessionKey; title = $clean }
    if ($hubResp -and $hubResp.ok) { return }
    $path = if ($Context.PSObject.Properties.Name -contains 'SessionAliasesPath' -and $Context.SessionAliasesPath) { $Context.SessionAliasesPath } else { Join-Path $Context.DataRoot 'session-aliases.json' }
    $aliases = Get-SessionAliases $Context
    if ($clean.Length -gt 0) {
        $aliases[$SessionKey] = $clean
    } else {
        [void]$aliases.Remove($SessionKey)
    }
    $ordered = [ordered]@{}
    foreach ($k in ($aliases.Keys | Sort-Object)) { $ordered[$k] = $aliases[$k] }
    $payload = ConvertTo-Json -InputObject ([pscustomobject]@{ schema_version = 1; aliases = [pscustomobject]$ordered }) -Depth 32
    Write-AtomicConnectionText $path $payload
}

function ConvertTo-LocalDateTimeOffset {
    param($Value, $Fallback = $null)
    if ($null -eq $Value) { return $Fallback }
    try {
        $dto = ConvertTo-InvariantDateTimeOffset $Value
        if ($null -ne $dto) { return $dto.ToLocalTime() }
    } catch { }
    return $Fallback
}

function Get-RelayTasks {
    param($Context, $Settings = $null)
    $tasksDir = ''
    if ($Context.PSObject.Properties.Name -contains 'TasksRoot' -and $Context.TasksRoot) {
        $tasksDir = $Context.TasksRoot
    } elseif (-not $Context.Isolated -and $Settings -and ($Settings.PSObject.Properties.Name -contains 'runtime_root') -and $Settings.runtime_root) {
        foreach ($cand in @(
            (Join-Path $Settings.runtime_root 'engine-data\tasks'),
            (Join-Path $Settings.runtime_root 'data\tasks'),
            $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'engine-data\tasks' } else { '' })
        )) {
            if ($cand -and (Test-Path -LiteralPath $cand)) { $tasksDir = $cand; break }
        }
    }
    if (-not $tasksDir -or -not (Test-Path -LiteralPath $tasksDir)) { return @() }
    $tasks = @(foreach ($file in @(Get-ChildItem -LiteralPath $tasksDir -Filter 'tsk_*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 10)) {
        try {
            $raw = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $file.FullName)
            $created = ConvertTo-LocalDateTimeOffset $raw.created_at ([DateTimeOffset]$file.CreationTime)
            $updated = ConvertTo-LocalDateTimeOffset $raw.updated_at ([DateTimeOffset]$file.LastWriteTime)
            $stepText = ''
            $stepItems = @()
            $completedSteps = 0
            $totalSteps = 0
            if ($raw.PSObject.Properties.Name -contains 'steps' -and $raw.steps) {
                $rawSteps = @($raw.steps)
                $totalSteps = $rawSteps.Count
                $inProg = @($rawSteps | Where-Object { $_.status -eq 'in_progress' })
                $chosen = if ($inProg.Count -gt 0) { $inProg[0] } else { @($rawSteps | Where-Object { $_.status -in @('completed', 'quarantined') }) | Select-Object -Last 1 }
                if ($chosen) { $stepText = "步骤 $($chosen.id)：$($chosen.title)" }
                $stepItems = @(foreach ($st in $rawSteps) {
                    $stStatus = [string]$st.status
                    if ($stStatus -in @('completed', 'quarantined')) { $completedSteps++ }
                    $stUpdated = ''
                    if ($st.PSObject.Properties.Name -contains 'updated_at' -and $st.updated_at) {
                        $dtSt = ConvertTo-LocalDateTimeOffset $st.updated_at $null
                        if ($dtSt) { $stUpdated = $dtSt.ToString('HH:mm:ss') }
                    }
                    $label = if ($stStatus -eq 'completed') { '✔ 已完成' } elseif ($stStatus -eq 'quarantined') { '⊘ 已隔离' } elseif ($stStatus -eq 'in_progress') { '▶ 正在执行' } else { '○ 排队待命' }
                    $bg = if ($stStatus -eq 'completed') { '#DCFCE7' } elseif ($stStatus -eq 'quarantined') { '#FEF3C7' } elseif ($stStatus -eq 'in_progress') { '#DBEAFE' } else { '#F4F4F5' }
                    $fg = if ($stStatus -eq 'completed') { '#166534' } elseif ($stStatus -eq 'quarantined') { '#92400E' } elseif ($stStatus -eq 'in_progress') { '#1E40AF' } else { '#71717A' }
                    [pscustomobject]@{
                        Id = [string]$st.id
                        Title = [string]$st.title
                        Status = $stStatus
                        StatusLabel = $label
                        BadgeBg = $bg
                        BadgeFg = $fg
                        UpdatedText = $stUpdated
                    }
                })
            }
            $progressPct = if ($totalSteps -gt 0) { [int][Math]::Round(($completedSteps * 100.0) / $totalSteps) } else { 0 }
            $goalText = if ($raw.PSObject.Properties.Name -contains 'goal' -and $raw.goal) { [string]$raw.goal } else { '' }
            $phaseText = if ($raw.PSObject.Properties.Name -contains 'phase' -and $raw.phase) { [string]$raw.phase } else { '' }
            $summaryText = if ($raw.PSObject.Properties.Name -contains 'summary' -and $raw.summary) { [string]$raw.summary } else { '' }
            $condList = @(if ($raw.PSObject.Properties.Name -contains 'conditions' -and $raw.conditions) {
                foreach ($c in @($raw.conditions)) { if ($c.text) { [string]$c.text } }
            })
            $ckptList = @(if ($raw.PSObject.Properties.Name -contains 'events' -and $raw.events) {
                $evArr = @($raw.events | Where-Object { $_.type -eq 'checkpoint' })
                [Array]::Reverse($evArr)
                foreach ($ev in ($evArr | Select-Object -First 6)) {
                    $evTime = ''
                    if ($ev.created_at) {
                        $dtEv = ConvertTo-LocalDateTimeOffset $ev.created_at $null
                        if ($dtEv) { $evTime = $dtEv.ToString('HH:mm:ss') }
                    }
                    [pscustomobject]@{
                        TimeText = $evTime
                        Summary = [string]$ev.summary
                    }
                }
            })
            [pscustomobject]@{
                TaskId = [string]$raw.id
                Title = [string]$raw.title
                Goal = $goalText
                Phase = $phaseText
                Status = [string]$raw.status
                CreatedAt = $created
                UpdatedAt = $updated
                CurrentStep = $stepText
                Summary = $summaryText
                Steps = $stepItems
                CompletedStepCount = $completedSteps
                TotalStepCount = $totalSteps
                ProgressPercent = $progressPct
                Conditions = $condList
                Checkpoints = $ckptList
            }
        } catch { }
    })
    return @($tasks | Sort-Object { if ($_.UpdatedAt) { $_.UpdatedAt } else { [DateTimeOffset]::MinValue } } -Descending)
}

function Get-WorkspaceRecentCommits {
    # Spec v4.7 §3.1: per-session business repo attribution.
    # Priority: 1) WorkspaceRoot (+ its parent)  2) WorkspaceName under the RelayStudio parent dir / settings.workspace_roots
    #           3) RelayStudio's own repo (legacy fallback)  4) settings.workspace_roots own .git (legacy fallback)
    param($Context, [string]$WorkspaceRoot = '', [string]$WorkspaceName = '')
    if ($Context.Isolated) { return @() }
    $settingsRoots = @()
    try {
        $s = Read-ConnectionSettings $Context
        if ($s -and $s.PSObject.Properties['workspace_roots'] -and $s.workspace_roots) {
            $settingsRoots = @(@($s.workspace_roots) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        }
    } catch {}
    $candidates = @()
    if ($WorkspaceRoot) {
        try {
            $wrFull = [IO.Path]::GetFullPath($WorkspaceRoot.Trim())
            $candidates += (Join-Path $wrFull '.git\logs\HEAD')
            $wrParent = Split-Path $wrFull -Parent
            if ($wrParent) { $candidates += (Join-Path $wrParent '.git\logs\HEAD') }
        } catch {}
    }
    $wsName = ([string]$WorkspaceName).Trim()
    if ($wsName -and $wsName -notin @('General', 'RelayStudio', '.', '..') -and $wsName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -lt 0) {
        $nameRoots = @()
        if ($PSScriptRoot) { $nameRoots += (Split-Path $PSScriptRoot -Parent) }
        $nameRoots += $settingsRoots
        foreach ($nr in $nameRoots) {
            if ($nr) { try { $candidates += (Join-Path $nr "$wsName\.git\logs\HEAD") } catch {} }
        }
    }
    if ($PSScriptRoot) { $candidates += (Join-Path $PSScriptRoot '.git\logs\HEAD') }
    foreach ($wr in $settingsRoots) { try { $candidates += (Join-Path $wr '.git\logs\HEAD') } catch {} }
    foreach ($reflogPath in $candidates) {
        if (-not (Test-Path -LiteralPath $reflogPath)) { continue }
        try {
            $fullReflog = Resolve-FullPath $reflogPath
            $fs = [IO.FileStream]::new($fullReflog, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                $sr = [IO.StreamReader]::new($fs, (New-Object System.Text.UTF8Encoding($false)))
                $text = $sr.ReadToEnd()
            } finally {
                $fs.Dispose()
            }
            $lines = @($text -split "\r?\n" | Where-Object { $_ -match '\tcommit:' })
            if ($lines.Count -eq 0) { continue }
            [Array]::Reverse($lines)
            $now = [DateTimeOffset]::Now
            $commits = @(foreach ($l in ($lines | Select-Object -First 4)) {
                if ($l -match '^[0-9a-f]{40}\s+([0-9a-f]{40})\s+.*?\s+(\d+)\s+([+-]\d{4})\tcommit:\s*(.+)$') {
                    $sha = $matches[1].Substring(0, 7)
                    $epoch = [long]$matches[2]
                    $msg = $matches[4].Trim()
                    $dt = [DateTimeOffset]::FromUnixTimeSeconds($epoch).ToLocalTime()
                    $agoMin = [Math]::Max(0, [int][Math]::Floor(($now - $dt).TotalMinutes))
                    $agoStr = if ($agoMin -le 1) { '刚刚' } elseif ($agoMin -lt 60) { "${agoMin}分钟前" } else { "$([int][Math]::Floor($agoMin/60))小时前" }
                    [pscustomobject]@{
                        Sha = $sha
                        TimeText = $dt.ToString('HH:mm:ss')
                        AgoText = $agoStr
                        Message = $msg
                    }
                }
            })
            return @($commits)
        } catch { }
    }
    return @()
}

function Read-ShieldActivityMap {
    param($Context)
    $map = @{}
    $actPath = Join-Path (Join-Path $Context.DataRoot 'logs') 'shield-activity.json'
    if (Test-Path -LiteralPath $actPath) {
        try {
            $raw = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $actPath)
            if ($raw -and $raw.PSObject.Properties.Name -contains 'calls' -and $raw.calls) {
                foreach ($p in $raw.calls.PSObject.Properties) {
                    $map[$p.Name] = $p.Value
                }
            }
            if ($raw -and $raw.PSObject.Properties.Name -contains 'zero_rpc_events' -and $raw.zero_rpc_events) {
                $map['__zero_rpc_events__'] = @($raw.zero_rpc_events)
            }
            if ($raw -and $raw.PSObject.Properties.Name -contains 'in_flight_count') {
                $map['__in_flight_count__'] = [int]$raw.in_flight_count
            }
        } catch { }
    }
    return $map
}

function New-PulseResult {
    param(
        [string]$Session,
        [string]$SessionColor = '#505D70',
        [bool]$IsFault = $false,
        [int]$RecentMinuteCount = 0,
        [int]$CommandCount = 0,
        $Sessions = @(),
        $ArchivedSessions = @(),
        [int]$HiddenIdleCount = 0,
        [int]$SubagentCallCount = 0,
        $NonTaskHeartbeat = $null,
        $AvailableModels = @()
    )
    return [pscustomobject]@{
        Session = $Session
        SessionColor = $SessionColor
        IsFault = $IsFault
        RecentMinuteCount = $RecentMinuteCount
        CommandCount = $CommandCount
        Sessions = @($Sessions)
        ArchivedSessions = @($ArchivedSessions)
        HiddenIdleCount = $HiddenIdleCount
        SubagentCallCount = $SubagentCallCount
        NonTaskHeartbeat = $NonTaskHeartbeat
        AvailableModels = @($AvailableModels)
    }
}

function Add-TaskComposerMetadataToSession {
    param($SessionObj, $BridgeState, $AutoCfg)
    if (-not $SessionObj) { return }
    $sk = [string]$SessionObj.SessionKey
    $bEntry = if ($BridgeState -and $BridgeState.session_bindings -and $BridgeState.session_bindings.PSObject.Properties[$sk]) {
        $BridgeState.session_bindings.$sk
    } elseif ($BridgeState -and $BridgeState.session_bindings -and $BridgeState.session_bindings.PSObject.Properties['__new_task__']) {
        $BridgeState.session_bindings.__new_task__
    } else { $null }
    $rawMode = if ($bEntry -and $bEntry.PSObject.Properties['target_mode'] -and $bEntry.target_mode) { [string]$bEntry.target_mode } else { 'follow_window' }
    $tMode = if ($rawMode -eq 'new_window') { 'new_window' } else { 'follow_window' }
    $bProf = if ($bEntry -and $bEntry.PSObject.Properties['browser_profile'] -and $bEntry.browser_profile) { Resolve-RelayBrowserProfile ([string]$bEntry.browser_profile) } else { Resolve-RelayBrowserProfile '' }
    $uLocked = if ($bEntry -and $bEntry.PSObject.Properties['user_locked_browser']) { [bool]$bEntry.user_locked_browser } else { $false }
    $tModel = if ($bEntry -and $bEntry.PSObject.Properties['target_model'] -and $bEntry.target_model) { [string]$bEntry.target_model } else { 'inherit' }
    $rEffort = if ($bEntry -and $bEntry.PSObject.Properties['reasoning_effort'] -and $bEntry.reasoning_effort) { [string]$bEntry.reasoning_effort } else { 'inherit' }
    $sMins = if ($bEntry -and $bEntry.PSObject.Properties['stall_minutes'] -and [double]$bEntry.stall_minutes -gt 0) { [double]$bEntry.stall_minutes } elseif ($SessionObj.PSObject.Properties['StallMinutes'] -and [double]$SessionObj.StallMinutes -gt 0) { [double]$SessionObj.StallMinutes } else { 3 }
    $sSecs = if ($bEntry -and $bEntry.PSObject.Properties['stall_seconds'] -and [int]$bEntry.stall_seconds -gt 0) { [int]$bEntry.stall_seconds } elseif ($SessionObj.PSObject.Properties['StallSeconds'] -and [int]$SessionObj.StallSeconds -gt 0) { [int]$SessionObj.StallSeconds } else { [int][Math]::Round([double]$sMins * 60) }
    $mRetries = if ($bEntry -and $bEntry.PSObject.Properties['max_retries'] -and [int]$bEntry.max_retries -gt 0) { [int]$bEntry.max_retries } elseif ($SessionObj.PSObject.Properties['MaxRetries'] -and [int]$SessionObj.MaxRetries -gt 0) { [int]$SessionObj.MaxRetries } else { 1 }
    $aEnabled = if ($bEntry -and $bEntry.PSObject.Properties['auto_resend_enabled'] -and $null -ne $bEntry.auto_resend_enabled) { [bool]$bEntry.auto_resend_enabled } elseif ($SessionObj.PSObject.Properties['AutoWakeupEnabled']) { [bool]$SessionObj.AutoWakeupEnabled } else { $true }

    $webModel = ''
    $webEffort = ''
    if ($BridgeState -and $BridgeState.tabs) {
        $convUuid = if ($bEntry -and $bEntry.PSObject.Properties['conv_uuid'] -and $bEntry.conv_uuid) { [string]$bEntry.conv_uuid } else { '' }
        foreach ($tp in $BridgeState.tabs.PSObject.Properties) {
            $tv = $tp.Value
            if (-not $tv) { continue }
            if ($convUuid -and $tv.PSObject.Properties['conv_uuid'] -and [string]$tv.conv_uuid -eq $convUuid) {
                if ($tv.PSObject.Properties['current_model'] -and $tv.current_model) { $webModel = [string]$tv.current_model }
                if ($tv.PSObject.Properties['current_effort'] -and $tv.current_effort) { $webEffort = [string]$tv.current_effort }
                break
            }
        }
        if (-not $webModel -and $bProf) {
            foreach ($tp in $BridgeState.tabs.PSObject.Properties) {
                $tv = $tp.Value
                if ($tv -and (Get-WebRoomProvider $tv) -eq (Get-WebRoomProvider $bEntry) -and $tv.PSObject.Properties['browser_profile'] -and [string]$tv.browser_profile -eq $bProf -and $tv.PSObject.Properties['current_model'] -and $tv.current_model) {
                    $webModel = [string]$tv.current_model
                    if (-not $webEffort -and $tv.PSObject.Properties['current_effort'] -and $tv.current_effort) {
                        $webEffort = [string]$tv.current_effort
                    }
                    break
                }
            }
        }
        if (-not $webModel) {
            foreach ($tp in $BridgeState.tabs.PSObject.Properties) {
                $tv = $tp.Value
                if ($tv -and (Get-WebRoomProvider $tv) -eq (Get-WebRoomProvider $bEntry) -and $tv.PSObject.Properties['current_model'] -and $tv.current_model) {
                    $webModel = [string]$tv.current_model
                    if (-not $webEffort -and $tv.PSObject.Properties['current_effort'] -and $tv.current_effort) {
                        $webEffort = [string]$tv.current_effort
                    }
                    break
                }
            }
        }
    }
    $profAvailModels = @(if ($bProf -and $BridgeState -and $BridgeState.PSObject.Properties['available_models_by_profile'] -and $BridgeState.available_models_by_profile -and $BridgeState.available_models_by_profile.PSObject.Properties[$bProf]) { $BridgeState.available_models_by_profile.$bProf })
    $availModels = @(Get-ProviderAvailableModels $BridgeState (Get-WebRoomProvider $bEntry))
    $SessionObj | Add-Member AvailableModelsByProvider $(if ($BridgeState -and $BridgeState.PSObject.Properties['available_models_by_provider']) { $BridgeState.available_models_by_provider } else { $null }) -Force

    $SessionObj | Add-Member -NotePropertyName 'TargetMode' -NotePropertyValue $tMode -Force
    $SessionObj | Add-Member -NotePropertyName 'BrowserProfile' -NotePropertyValue $bProf -Force
    $SessionObj | Add-Member -NotePropertyName 'UserLockedBrowser' -NotePropertyValue $uLocked -Force
    $SessionObj | Add-Member -NotePropertyName 'TargetModel' -NotePropertyValue $tModel -Force
    $SessionObj | Add-Member -NotePropertyName 'ReasoningEffort' -NotePropertyValue $rEffort -Force
    $SessionObj | Add-Member -NotePropertyName 'WebCurrentModel' -NotePropertyValue $webModel -Force
    $SessionObj | Add-Member -NotePropertyName 'WebCurrentEffort' -NotePropertyValue $webEffort -Force
    $SessionObj | Add-Member -NotePropertyName 'AvailableModels' -NotePropertyValue $availModels -Force
    $SessionObj | Add-Member -NotePropertyName 'AutoWakeupEnabled' -NotePropertyValue $aEnabled -Force
    $SessionObj | Add-Member -NotePropertyName 'AutoResendEnabled' -NotePropertyValue $aEnabled -Force
    $SessionObj | Add-Member -NotePropertyName 'StallMinutes' -NotePropertyValue $(if ($sSecs -lt 60) { [Math]::Round($sSecs / 60.0, 2) } else { [int][Math]::Round($sSecs / 60.0) }) -Force
    $SessionObj | Add-Member -NotePropertyName 'StallSeconds' -NotePropertyValue $sSecs -Force
    $SessionObj | Add-Member -NotePropertyName 'MaxRetries' -NotePropertyValue $mRetries -Force

    $existingSent = @(if ($SessionObj.PSObject.Properties['SentWebMessages'] -and $SessionObj.SentWebMessages) { $SessionObj.SentWebMessages })
    if ($existingSent.Count -eq 0 -and $BridgeState -and $BridgeState.PSObject.Properties['queue'] -and $BridgeState.queue) {
        $pendingOnly = @(foreach ($qItem in @($BridgeState.queue | Where-Object { $_ -and $_.session_key -eq $sk -and $_.status -eq 'pending' })) {
            $dtQ = ConvertTo-LocalDateTimeOffset $qItem.created_at $null
            $tStr = if ($dtQ) { $dtQ.ToString('MM-dd HH:mm:ss') } else { '刚刚' }
            $dTxt = if ($qItem.PSObject.Properties['display_text'] -and $qItem.display_text) { [string]$qItem.display_text } else { [string]$qItem.prompt }
            [pscustomobject]@{
                Id = $(if ($qItem.PSObject.Properties['id']) { [string]$qItem.id } else { '' })
                TimeText = $tStr
                Text = $dTxt
                Prompt = [string]$qItem.prompt
                Status = [string]$qItem.status
                Mode = [string]$qItem.mode
                DeferUntilStopped = [bool]($qItem.PSObject.Properties['defer_until_stopped'] -and $qItem.defer_until_stopped)
            }
        })
        $rawMsgs = @(foreach ($qItem in @($BridgeState.queue | Where-Object { $_ -and $_.session_key -eq $sk -and $_.status -notin @('superseded', 'cancelled') })) {
            $dtQ = ConvertTo-LocalDateTimeOffset $qItem.created_at $null
            $tStr = if ($dtQ) { $dtQ.ToString('MM-dd HH:mm:ss') } else { '刚刚' }
            $dTxt = if ($qItem.PSObject.Properties['display_text'] -and $qItem.display_text) { [string]$qItem.display_text } else { [string]$qItem.prompt }
            [pscustomobject]@{
                Id = $(if ($qItem.PSObject.Properties['id']) { [string]$qItem.id } else { '' })
                TimeText = $tStr
                Text = $dTxt
                Prompt = [string]$qItem.prompt
                Status = [string]$qItem.status
                Mode = [string]$qItem.mode
                DeferUntilStopped = [bool]($qItem.PSObject.Properties['defer_until_stopped'] -and $qItem.defer_until_stopped)
            }
        })
        if ($rawMsgs.Count -gt 1) { [Array]::Reverse($rawMsgs) }
        $SessionObj | Add-Member -NotePropertyName 'PendingQueue' -NotePropertyValue $pendingOnly -Force
        $SessionObj | Add-Member -NotePropertyName 'PendingQueueCount' -NotePropertyValue $pendingOnly.Count -Force
        $SessionObj | Add-Member -NotePropertyName 'SentWebMessages' -NotePropertyValue $rawMsgs -Force
    }
}

function Set-SessionRecentCommits {
    # Spec v4.7 §3.1: fill each hub session's RecentCommits from its own WorkspaceRoot / WorkspaceName,
    # caching per (DataRoot, WorkspaceRoot, WorkspaceName) for 6s. Sessions without workspace hints share
    # the legacy global entry; hub-provided RecentCommits are never overwritten.
    param($Context, $Sessions, [string]$CacheKey = '', [bool]$CanCache = $false)
    $local = @{}
    foreach ($hs in @($Sessions)) {
        if (-not $hs) { continue }
        if ($hs.PSObject.Properties['RecentCommits'] -and $hs.RecentCommits -and @($hs.RecentCommits).Count -gt 0) { continue }
        $wsRoot = if ($hs.PSObject.Properties['WorkspaceRoot'] -and $hs.WorkspaceRoot) { [string]$hs.WorkspaceRoot } else { '' }
        $wsName = if ($hs.PSObject.Properties['WorkspaceName'] -and $hs.WorkspaceName) { [string]$hs.WorkspaceName } else { '' }
        $entryKey = if ($wsRoot -or $wsName) { "$CacheKey|$wsRoot|$wsName" } else { $CacheKey }
        if ($local.ContainsKey($entryKey)) {
            $commits = $local[$entryKey]
        } elseif ($CanCache -and $script:WorkspaceCommitsCache.ContainsKey($entryKey) -and (([DateTime]::UtcNow - $script:WorkspaceCommitsCache[$entryKey].CheckedUtc).TotalSeconds -lt 6.0)) {
            $commits = @($script:WorkspaceCommitsCache[$entryKey].Commits)
        } else {
            $commits = @(Get-WorkspaceRecentCommits -Context $Context -WorkspaceRoot $wsRoot -WorkspaceName $wsName)
            if ($CanCache) { $script:WorkspaceCommitsCache[$entryKey] = @{ Commits = $commits; CheckedUtc = [DateTime]::UtcNow } }
        }
        $local[$entryKey] = $commits
        if (@($commits).Count -gt 0) {
            $hs | Add-Member -NotePropertyName 'RecentCommits' -NotePropertyValue @($commits) -Force
        }
    }
}

function Get-TunnelActivityPulse {
    param($Context, [bool]$TunnelRunning = $true, $Settings = $null)
    if ($Context.Isolated -or -not $TunnelRunning) {
        return (New-PulseResult -Session '等待连接后显示实时脉搏')
    }
    $snapCacheKey = [string]$Context.DataRoot
    $canCacheSnap = (-not $Context.Isolated) -and ($snapCacheKey -notmatch 'connection-test-')
    $cachedSnapEntry = if ($canCacheSnap -and $script:StudioHubSnapshotCache.ContainsKey($snapCacheKey)) { $script:StudioHubSnapshotCache[$snapCacheKey] } else { $null }
    $sinceRev = if ($cachedSnapEntry -and $cachedSnapEntry.Rev) { [string]$cachedSnapEntry.Rev } else { '' }
    $hubSnap = Invoke-StudioHubSnapshot -Context $Context -SinceRev $sinceRev
    if ($hubSnap -and $hubSnap.ok) {
        if ($hubSnap.PSObject.Properties['not_modified'] -and $hubSnap.not_modified -and $cachedSnapEntry -and $cachedSnapEntry.Pulse) {
            return $cachedSnapEntry.Pulse
        }
        Set-SessionRecentCommits -Context $Context -Sessions (@($hubSnap.sessions) + @($hubSnap.archived_sessions)) -CacheKey $snapCacheKey -CanCache $canCacheSnap
        foreach ($hs in @($hubSnap.sessions) + @($hubSnap.archived_sessions)) {
            if (-not $hs) { continue }
            $autoVal = if ($hs.PSObject.Properties['AutoResendEnabled'] -and $null -ne $hs.AutoResendEnabled) {
                [bool]$hs.AutoResendEnabled
            } elseif ($hs.PSObject.Properties['AutoWakeupEnabled'] -and $null -ne $hs.AutoWakeupEnabled) {
                [bool]$hs.AutoWakeupEnabled
            } else {
                $true
            }
            $hs | Add-Member -NotePropertyName 'AutoResendEnabled' -NotePropertyValue $autoVal -Force
            $hs | Add-Member -NotePropertyName 'AutoWakeupEnabled' -NotePropertyValue $autoVal -Force
        }
        $nth = if ($hubSnap.PSObject.Properties['non_task_heartbeat']) { $hubSnap.non_task_heartbeat } else { $null }
        $availModels = @(if ($hubSnap.PSObject.Properties['web_bridge'] -and $hubSnap.web_bridge -and $hubSnap.web_bridge.PSObject.Properties['available_models'] -and $hubSnap.web_bridge.available_models) { $hubSnap.web_bridge.available_models })
        $pulseRes = (New-PulseResult `
            -Session ([string]$hubSnap.session) `
            -SessionColor ([string]$hubSnap.session_color) `
            -IsFault ([bool]$hubSnap.is_fault) `
            -RecentMinuteCount ([int]$hubSnap.recent_minute_count) `
            -CommandCount ([int]$hubSnap.command_count) `
            -Sessions @($hubSnap.sessions) `
            -ArchivedSessions @($hubSnap.archived_sessions) `
            -HiddenIdleCount ([int]$hubSnap.hidden_idle_count) `
            -SubagentCallCount ([int]$hubSnap.subagent_call_count) `
            -NonTaskHeartbeat $nth `
            -AvailableModels $availModels)
        if ($canCacheSnap) {
            $revVal = if ($hubSnap.PSObject.Properties['rev'] -and $hubSnap.rev) { [string]$hubSnap.rev } else { '' }
            $script:StudioHubSnapshotCache[$snapCacheKey] = @{ Rev = $revVal; Pulse = $pulseRes; UpdatedUtc = [DateTime]::UtcNow }
        }
        return $pulseRes
    }
    $logPath = Join-Path (Join-Path $Context.DataRoot 'logs') 'tunnel.out.log'
    if (-not (Test-Path -LiteralPath $logPath)) {
        return (New-PulseResult -Session '● 待命中 · 等待首次工具调用')
    }
    try {
        if (-not (Get-Variable -Name 'TunnelLogTailCache' -Scope Script -ErrorAction SilentlyContinue)) {
            $script:TunnelLogTailCache = @{}
        }
        $fullLogPath = Resolve-FullPath $logPath
        $fileInfo = Get-Item -LiteralPath $fullLogPath -ErrorAction Stop
        $fileLen = [long]$fileInfo.Length
        $cacheEntry = if ($script:TunnelLogTailCache.ContainsKey($logPath)) { $script:TunnelLogTailCache[$logPath] } else { $null }
        $fs = [IO.FileStream]::new($fullLogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $headCount = [int][Math]::Min([long]256, $fileLen)
            $headBuf = New-Object byte[] $headCount
            $headRead = if ($headCount -gt 0) { $fs.Read($headBuf, 0, $headCount) } else { 0 }
            $headSig = if ($headRead -gt 0) { [Convert]::ToBase64String($headBuf, 0, $headRead) } else { '' }
            if (-not $cacheEntry -or $fileLen -lt [long]$cacheEntry.ByteOffset -or $headSig -ne [string]$cacheEntry.HeadSig) {
                $cacheEntry = @{
                    ByteOffset = [long]0
                    HeadSig    = $headSig
                    Lines      = New-Object 'System.Collections.Generic.List[string]'
                }
                $script:TunnelLogTailCache[$logPath] = $cacheEntry
            }
            if ($fileLen -gt [long]$cacheEntry.ByteOffset) {
                [void]$fs.Seek([long]$cacheEntry.ByteOffset, [IO.SeekOrigin]::Begin)
                $sr = [IO.StreamReader]::new($fs, [Text.Encoding]::UTF8)
                $newChunk = $sr.ReadToEnd()
                $cacheEntry.ByteOffset = [long]$fs.Position
                foreach ($nl in @($newChunk -split "\r?\n")) {
                    if ($nl.Trim().Length -gt 0) {
                        $cacheEntry.Lines.Add($nl)
                    }
                }
            }
        } finally {
            $fs.Dispose()
        }
        $lines = @($cacheEntry.Lines.ToArray())
        if ($lines.Count -eq 0) {
            return (New-PulseResult -Session '● 待命中 · 隧道刚启动，等待指令')
        }
        if ($lines.Count -gt 2500) {
            $lines = @($lines | Select-Object -Last 2000)
            $cacheEntry.Lines.Clear()
            foreach ($kl in $lines) { $cacheEntry.Lines.Add($kl) }
            try {
                Write-AtomicConnectionText $logPath (($lines -join "`r`n") + "`r`n")
                [void]$script:TunnelLogTailCache.Remove($logPath)
            } catch { }
        }
        $dispatchLines = @($lines | Where-Object { $_ -match '"dispatcher forwarded command to MCP server"' })
        $aliases = Get-SessionAliases $Context
        $tasks = @(Get-RelayTasks $Context $Settings)
        $shieldMap = Read-ShieldActivityMap $Context

        $now = [DateTimeOffset]::Now
        $wfrStreams = [ordered]@{}
        $slashStreams = [ordered]@{}
        $subagentEvents = New-Object 'System.Collections.Generic.List[object]'
        $validToolCount = 0
        $recentMinuteCount = 0
        $zeroEvents = @(if ($shieldMap.ContainsKey('__zero_rpc_events__')) { $shieldMap['__zero_rpc_events__'] })
        $cidCounts = @{}
        $hasWfrStream = $false
        foreach ($dl in $dispatchLines) {
            if ($dl -match '"rpc_request_id":"openai-mcp-discover"') { continue }
            if ($dl -match '"cmd_request_id":"([^"]+)"') {
                $c = $matches[1]
                $cidCounts[$c] = if ($cidCounts.ContainsKey($c)) { $cidCounts[$c] + 1 } else { 1 }
                if ($c -match '^wfr_') { $hasWfrStream = $true }
            }
        }

        foreach ($line in $dispatchLines) {
            $cid = if ($line -match '"cmd_request_id":"([^"]+)"') { $matches[1] } else { '' }
            if (-not $cid) { continue }
            # Skip connector discovery probes (fired when opening ChatGPT plugin pages), not real tool calls
            if ($line -match '"rpc_request_id":"openai-mcp-discover"') { continue }
            $time = $null
            if ($line -match '"time":"([^"]+)"') {
                $time = ConvertTo-LocalDateTimeOffset $matches[1] $null
            }
            $rpcId = if ($line -match '"rpc_request_id":"([^"]+)"') { $matches[1] } else { '' }

            # Normalize wfr_<hex>/<4char> workflow calls AND pure 36-char UUID conversation streams to their base ID
            $baseWfr = ''
            if ($cid -match '^(wfr_[0-9a-zA-Z_]+)(?:/[a-z0-9]{3,6})?$') {
                $baseWfr = $matches[1]
            } elseif ($cid -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' -and ((-not $hasWfrStream) -or ($cidCounts[$cid] -ge 2) -or ($rpcId -and $shieldMap.ContainsKey($rpcId)))) {
                $baseWfr = $cid
            }
            if ($baseWfr) {
                $validToolCount++
                if ($time -and (($now - $time).TotalSeconds -le 60)) { $recentMinuteCount++ }
                if (-not $wfrStreams.Contains($baseWfr)) {
                    $wfrStreams[$baseWfr] = [pscustomobject]@{
                        WfrId = $baseWfr
                        FirstTime = $time
                        LastTime = $time
                        Count = 0
                        SubagentCount = 0
                        RpcIds = New-Object 'System.Collections.Generic.List[string]'
                        TaskId = ''
                        TitleHint = ''
                        WorkspaceHint = ''
                        LastAction = ''
                    }
                }
                $entry = $wfrStreams[$baseWfr]
                $entry.Count++
                if ($time -and (-not $entry.FirstTime -or $time -lt $entry.FirstTime)) { $entry.FirstTime = $time }
                if ($time -and (-not $entry.LastTime -or $time -gt $entry.LastTime)) { $entry.LastTime = $time }
                if ($rpcId) {
                    $entry.RpcIds.Add($rpcId)
                    if ($shieldMap.ContainsKey($rpcId)) {
                        $meta = $shieldMap[$rpcId]
                        if ($meta.PSObject.Properties.Name -contains 'task_id' -and $meta.task_id) { $entry.TaskId = [string]$meta.task_id }
                        if ($meta.PSObject.Properties.Name -contains 'title_hint' -and $meta.title_hint) { $entry.TitleHint = [string]$meta.title_hint }
                        if ($meta.PSObject.Properties.Name -contains 'workspace_hint' -and $meta.workspace_hint) { $entry.WorkspaceHint = [string]$meta.workspace_hint }
                        if ($meta.action) { $entry.LastAction = [string]$meta.action }
                    }
                } elseif ($time -and $zeroEvents.Count -gt 0) {
                    foreach ($ze in $zeroEvents) {
                        $zeTime = ConvertTo-LocalDateTimeOffset $ze.time $null
                        if ($zeTime -and [Math]::Abs(($zeTime - $time).TotalSeconds) -le 4) {
                            if ($ze.PSObject.Properties.Name -contains 'task_id' -and $ze.task_id) { $entry.TaskId = [string]$ze.task_id }
                            if ($ze.PSObject.Properties.Name -contains 'title_hint' -and $ze.title_hint) { $entry.TitleHint = [string]$ze.title_hint }
                            if ($ze.PSObject.Properties.Name -contains 'workspace_hint' -and $ze.workspace_hint) { $entry.WorkspaceHint = [string]$ze.workspace_hint }
                            if ($ze.PSObject.Properties.Name -contains 'action' -and $ze.action) { $entry.LastAction = [string]$ze.action }
                        }
                    }
                }
                continue
            }

            # Standard ChatGPT Web conversation calls use <conversation_uuid>/<4char_call_id> with rpc_request_id:0.
            # Group by <conversation_uuid>; 1-shot calls (Count == 1) are connector discovery pings, while Count >= 2 are real conversations.
            if ($cid -match '^([0-9a-fA-F-]{36})/[a-z0-9]{3,6}$') {
                $convUuid = $matches[1]
                if (-not $slashStreams.Contains($convUuid)) {
                    $slashStreams[$convUuid] = [pscustomobject]@{
                        WfrId = $convUuid
                        FirstTime = $time
                        LastTime = $time
                        Count = 0
                        RecentMinuteCount = 0
                        RpcIds = New-Object 'System.Collections.Generic.List[string]'
                        HasRealCall = $false
                        LastAction = '通过 MCP 转发本机工具指令（常规网页对话）'
                    }
                }
                $sEntry = $slashStreams[$convUuid]
                $sEntry.Count++
                if ($rpcId -and $rpcId -ne '0' -and $rpcId -ne 'openai-mcp-discover') {
                    if (-not $sEntry.RpcIds.Contains($rpcId)) { $sEntry.RpcIds.Add($rpcId) }
                    if ($shieldMap.ContainsKey($rpcId)) { $sEntry.HasRealCall = $true }
                }
                if ($time -and (($now - $time).TotalSeconds -le 60)) { $sEntry.RecentMinuteCount++ }
                if ($time -and (-not $sEntry.FirstTime -or $time -lt $sEntry.FirstTime)) { $sEntry.FirstTime = $time }
                if ($time -and (-not $sEntry.LastTime -or $time -gt $sEntry.LastTime)) { $sEntry.LastTime = $time }
                continue
            }

            # Skip any other numeric handshake pings
            if ($cid -match '/[a-z0-9]{3,6}$' -or $line -match '"rpc_request_id":\s*\d+') { continue }

            $validToolCount++
            if ($time -and (($now - $time).TotalSeconds -le 60)) { $recentMinuteCount++ }
            $subAction = ''
            if ($rpcId -and $shieldMap.ContainsKey($rpcId) -and $shieldMap[$rpcId].action) {
                $subAction = [string]$shieldMap[$rpcId].action
            }
            $subagentEvents.Add([pscustomobject]@{ Cid = $cid; Time = $time; RpcId = $rpcId; Action = $subAction })
        }

        # Match wfrStreams to RelayStudio tasks and roll up sequential turns of the same task
        $groupedSessions = [ordered]@{}
        $hiddenIdleCount = 0
        foreach ($wfr in $wfrStreams.Values) {
            $matchedTask = $null
            if ($wfr.TaskId) {
                $matchedTask = $tasks | Where-Object { $_.TaskId -eq $wfr.TaskId } | Select-Object -First 1
            }
            if (-not $matchedTask -and $wfr.WorkspaceHint -and $tasks.Count -gt 0) {
                $matchedTask = $tasks | Where-Object {
                    $_.Title -and $_.Title.IndexOf($wfr.WorkspaceHint, [StringComparison]::OrdinalIgnoreCase) -ge 0
                } | Select-Object -First 1
            }
            $isDistinctWorkspace = ($wfr.WorkspaceHint -and ($wfr.WorkspaceHint -in @('tool', 'RelayStudio', 'Obsidian Vault')))
            if (-not $matchedTask -and -not $isDistinctWorkspace -and $tasks.Count -gt 0 -and $wfr.LastTime) {
                $matchedTask = $tasks | Where-Object {
                    $wfr.FirstTime -ge $_.CreatedAt.AddMinutes(-5) -and (($now - $_.UpdatedAt).TotalHours -lt 24) -and ($_.Status -eq 'active' -or $wfr.LastTime -le $_.UpdatedAt.AddHours(6))
                } | Select-Object -First 1
            }
            if ($matchedTask) {
                $key = $matchedTask.TaskId
                if ($groupedSessions.Contains($key)) {
                    $existing = $groupedSessions[$key]
                    $existing.Count += $wfr.Count
                    if ($wfr.LastTime -and (-not $existing.LastTime -or $wfr.LastTime -gt $existing.LastTime)) {
                        $existing.LastTime = $wfr.LastTime
                        $existing.WfrId = $wfr.WfrId
                    }
                    if ($wfr.LastAction) { $existing.LastAction = $wfr.LastAction }
                    continue
                }
                $groupedSessions[$key] = [pscustomobject]@{
                    SessionKey = $key
                    WfrId = $wfr.WfrId
                    TaskId = $matchedTask.TaskId
                    TaskTitle = $matchedTask.Title
                    CurrentStep = $matchedTask.CurrentStep
                    TaskSummary = $matchedTask.Summary
                    TaskObj = $matchedTask
                    TitleHint = $wfr.TitleHint
                    LastAction = $wfr.LastAction
                    FirstTime = $wfr.FirstTime
                    LastTime = $wfr.LastTime
                    Count = $wfr.Count
                    SubagentCount = 0
                }
            } elseif ($wfr.LastTime -and (($now - $wfr.LastTime).TotalSeconds -gt 900)) {
                $hiddenIdleCount++
            }
        }

        # Roll up subagent tool calls into their parent workflow session
        $subagentTotal = $subagentEvents.Count
        if ($groupedSessions.Count -gt 0) {
            $sessionList = @($groupedSessions.Values)
            foreach ($sub in $subagentEvents) {
                $target = $null
                if ($sub.Time) {
                    $candidates = @($sessionList | Where-Object { $_.FirstTime -and $_.FirstTime -le $sub.Time.AddSeconds(5) } | Sort-Object LastTime -Descending)
                    if ($candidates.Count -gt 0) { $target = $candidates[0] }
                }
                if (-not $target) { $target = $sessionList[-1] }
                $target.Count++
                $target.SubagentCount++
                if ($sub.Time -and (-not $target.LastTime -or $sub.Time -gt $target.LastTime)) {
                    $target.LastTime = $sub.Time
                }
                if ($sub.Action) { $target.LastAction = "子代理 · $($sub.Action)" }
            }
        }

        # Handle <uuid>/<4char> streams (Count >= 2):
        # - In C4, OpenAI cloud fresh subagents use <uuid>/<4char> with rpc_request_id:0.
        # - Only promote <uuid>/<4char> to an independent main conversation if shield-activity.json confirms a non-C4 workspace_hint,
        #   or the user assigned a custom alias, or there are no wfr_ workflow sessions at all.
        # - Otherwise, roll them up into the parent wfr_ main conversation as cloud subagent calls so C4 never splits!
        $zeroEvents = @(if ($shieldMap.ContainsKey('__zero_rpc_events__')) { $shieldMap['__zero_rpc_events__'] })
        $slashGroups = New-Object 'System.Collections.Generic.List[object]'
        $archiveOverridesPre = Get-TaskArchiveOverrides $Context
        $bridgeStatePre = Get-WebBridgeState $Context
        foreach ($slash in $slashStreams.Values) {
            if ($slash.Count -ge 2 -or $slash.HasRealCall -or $aliases.ContainsKey($slash.WfrId)) {
                $validToolCount += $slash.Count
                $recentMinuteCount += $slash.RecentMinuteCount

                $slashTaskId = ''
                $slashWsHint = ''
                $slashActionHint = ''
                foreach ($rId in $slash.RpcIds) {
                    if ($shieldMap.ContainsKey($rId)) {
                        $meta = $shieldMap[$rId]
                        if ($meta.PSObject.Properties.Name -contains 'task_id' -and $meta.task_id) { $slashTaskId = [string]$meta.task_id }
                        if ($meta.PSObject.Properties.Name -contains 'workspace_hint' -and $meta.workspace_hint) {
                            $candWs = [string]$meta.workspace_hint
                            if ($candWs -notin @('tool', 'RelayStudio', 'Obsidian Vault')) {
                                $slashWsHint = $candWs
                            } elseif ($candWs -ne 'tool' -and -not $slashWsHint) {
                                $slashWsHint = $candWs
                            }
                        }
                        if ($meta.PSObject.Properties.Name -contains 'action' -and $meta.action) { $slashActionHint = [string]$meta.action }
                    }
                }
                foreach ($ze in $zeroEvents) {
                    $zeTime = ConvertTo-LocalDateTimeOffset $ze.time $null
                    if ($zeTime -and $slash.FirstTime -and $slash.LastTime -and $zeTime -ge $slash.FirstTime.AddSeconds(-5) -and $zeTime -le $slash.LastTime.AddSeconds(5)) {
                        if ($ze.PSObject.Properties.Name -contains 'task_id' -and $ze.task_id) { $slashTaskId = [string]$ze.task_id }
                        if ($ze.PSObject.Properties.Name -contains 'workspace_hint' -and $ze.workspace_hint) {
                            $candWs = [string]$ze.workspace_hint
                            if ($candWs -notin @('tool', 'RelayStudio', 'Obsidian Vault')) {
                                $slashWsHint = $candWs
                            } elseif ($candWs -ne 'tool' -and -not $slashWsHint) {
                                $slashWsHint = $candWs
                            }
                        }
                        if ($ze.PSObject.Properties.Name -contains 'action' -and $ze.action) { $slashActionHint = [string]$ze.action }
                    }
                }

                $targetSession = $null
                $skippedBoundTask = $false
                $isPrimaryWsHint = (-not $slashWsHint) -or ($slashWsHint -notin @('tool', 'RelayStudio', 'Obsidian Vault'))
                if ($slashTaskId -and $groupedSessions.Contains($slashTaskId)) {
                    $targetSession = $groupedSessions[$slashTaskId]
                } elseif ($isPrimaryWsHint) {
                    foreach ($gs in @($groupedSessions.Values | Sort-Object { if ($_.LastTime) { $_.LastTime } else { [DateTimeOffset]::MinValue } } -Descending)) {
                        $gsOv = if ($archiveOverridesPre.ContainsKey($gs.SessionKey)) { $archiveOverridesPre[$gs.SessionKey] } elseif ($archiveOverridesPre.ContainsKey($gs.WfrId)) { $archiveOverridesPre[$gs.WfrId] } else { '' }
                        if ($gsOv -ne 'archived' -and $gs.TaskId) {
                            $boundObj = if ($bridgeStatePre -and $bridgeStatePre.session_bindings -and $bridgeStatePre.session_bindings.PSObject.Properties[$gs.TaskId]) { $bridgeStatePre.session_bindings.$($gs.TaskId) } else { $null }
                            $boundUuid = if ($boundObj -and $boundObj.PSObject.Properties['conv_uuid'] -and $boundObj.conv_uuid) { [string]$boundObj.conv_uuid } else { '' }
                            if ($slash.HasRealCall -and -not $slashTaskId -and $boundUuid -and $boundUuid -ne $slash.WfrId) {
                                $skippedBoundTask = $true
                                continue
                            }
                            $targetSession = $gs
                            break
                        }
                    }
                    if (-not $targetSession -and -not $slash.HasRealCall -and -not $skippedBoundTask) {
                        foreach ($gs in @($groupedSessions.Values | Sort-Object { if ($_.LastTime) { $_.LastTime } else { [DateTimeOffset]::MinValue } } -Descending)) {
                            $gsOv = if ($archiveOverridesPre.ContainsKey($gs.SessionKey)) { $archiveOverridesPre[$gs.SessionKey] } elseif ($archiveOverridesPre.ContainsKey($gs.WfrId)) { $archiveOverridesPre[$gs.WfrId] } else { '' }
                            if ($gsOv -ne 'archived') {
                                $targetSession = $gs
                                break
                            }
                        }
                    }
                    if (-not $targetSession -and -not $skippedBoundTask -and ($slashTaskId -or ($slashWsHint -and $isPrimaryWsHint)) -and $tasks.Count -gt 0) {
                        $activeTaskCandidate = $tasks | Where-Object {
                            $tOv = if ($archiveOverridesPre.ContainsKey($_.TaskId)) { $archiveOverridesPre[$_.TaskId] } else { '' }
                            $bObj = if ($bridgeStatePre -and $bridgeStatePre.session_bindings -and $bridgeStatePre.session_bindings.PSObject.Properties[$_.TaskId]) { $bridgeStatePre.session_bindings.$($_.TaskId) } else { $null }
                            $bUuid = if ($bObj -and $bObj.PSObject.Properties['conv_uuid'] -and $bObj.conv_uuid) { [string]$bObj.conv_uuid } else { '' }
                            $notBoundToOther = (-not ($slash.HasRealCall -and -not $slashTaskId -and $bUuid -and $bUuid -ne $slash.WfrId))
                            $isRecentActive = ($_.Status -eq 'active')
                            $notBoundToOther -and (($slashTaskId -and $_.TaskId -eq $slashTaskId) -or ($tOv -eq 'active') -or ($tOv -ne 'archived' -and $isRecentActive))
                        } | Select-Object -First 1
                        if ($activeTaskCandidate) {
                            $tKey = $activeTaskCandidate.TaskId
                            $groupedSessions[$tKey] = [pscustomobject]@{
                                SessionKey = $tKey
                                WfrId = $slash.WfrId
                                TaskId = $activeTaskCandidate.TaskId
                                TaskTitle = $activeTaskCandidate.Title
                                CurrentStep = $activeTaskCandidate.CurrentStep
                                TaskSummary = $activeTaskCandidate.Summary
                                TaskObj = $activeTaskCandidate
                                TitleHint = ''
                                LastAction = $slash.LastAction
                                FirstTime = $slash.FirstTime
                                LastTime = $slash.LastTime
                                Count = 0
                                SubagentCount = 0
                            }
                            $targetSession = $groupedSessions[$tKey]
                        }
                    }
                }

                if ($targetSession -and $isPrimaryWsHint) {
                    # Roll up cloud fresh subagent / handover calls into the active main workflow session so C4 stays a single card
                    $targetSession.Count += $slash.Count
                    $targetSession.SubagentCount += $slash.Count
                    $subagentTotal += $slash.Count
                    if ($slash.LastTime -and (-not $targetSession.LastTime -or $slash.LastTime -gt $targetSession.LastTime)) {
                        $targetSession.LastTime = $slash.LastTime
                    }
                    if ($slashActionHint) { $targetSession.LastAction = "子代理 · $slashActionHint" }
                }
            }
        }

        if ($validToolCount -eq 0) {
            $validToolCount = $dispatchLines.Count
        }

        # Sort main conversations by LastTime descending and apply 15-minute (900s) auto-cleanup
        $sorted = @($groupedSessions.Values | Sort-Object { if ($_.LastTime) { $_.LastTime } else { [DateTimeOffset]::MinValue } } -Descending)
        $kept = New-Object 'System.Collections.Generic.List[object]'
        for ($i = 0; $i -lt $sorted.Count; $i++) {
            $item = $sorted[$i]
            $elapsed = if ($item.LastTime) { [Math]::Max(0, [int]($now - $item.LastTime).TotalSeconds) } else { 0 }
            if ($elapsed -le 900 -or $i -eq 0) {
                $kept.Add($item)
            } else {
                $hiddenIdleCount++
            }
        }

        $autoCfg = Get-AutoResendConfig $Context
        $stallThresholdSec = [Math]::Max(60, [int]$autoCfg.StallMinutes * 60)
        $recentCommits = @(Get-WorkspaceRecentCommits $Context)
        $archiveOverrides = Get-TaskArchiveOverrides $Context
        $archiveTimestamps = Get-TaskArchiveTimestamps $Context
        $inFlightCount = if ($shieldMap.ContainsKey('__in_flight_count__')) { [int]$shieldMap['__in_flight_count__'] } else { 0 }
        $rawFormattedSessions = @(foreach ($s in $kept) {
            $shortWfr = if ($s.WfrId -match '^wfr_') {
                'wfr_…' + $s.WfrId.Substring([Math]::Max(0, $s.WfrId.Length - 6))
            } elseif ($s.WfrId -match '^[0-9a-fA-F]{8}-') {
                $s.WfrId.Substring(0, 4) + '…' + $s.WfrId.Substring([Math]::Max(0, $s.WfrId.Length - 6))
            } else {
                $s.WfrId.Substring(0, [Math]::Min(10, $s.WfrId.Length))
            }
            $customTitle = ''
            if ($aliases.ContainsKey($s.SessionKey)) { $customTitle = $aliases[$s.SessionKey] }
            elseif ($aliases.ContainsKey($s.WfrId)) { $customTitle = $aliases[$s.WfrId] }
            $displayTitle = if ($customTitle) { $customTitle }
                elseif ($s.TaskTitle) { $s.TaskTitle }
                elseif ($s.TitleHint) { $s.TitleHint }
                else { "ChatGPT 网页主对话 ($shortWfr)" }
            $shortTitle = ($displayTitle -replace '：工单\s*\d+[–-]\d+$', '')

            $elapsedSec = if ($s.LastTime) { [Math]::Max(0, [int]($now - $s.LastTime).TotalSeconds) } else { 0 }
            $isStalled = ($elapsedSec -ge $stallThresholdSec -and $inFlightCount -eq 0)
            $stallAlertText = if ($isStalled) { '已停顿3分钟，请检查网页端' } else { '' }
            $badgeText = '● 活跃运行中'
            $badgeFg = '#166534'
            $badgeBg = '#DCFCE7'
            $badgeBorder = '#BBF7D0'
            $dotColor = '#16A34A'
            $timeLabel = '刚刚'

            if ($elapsedSec -le 90) {
                $timeLabel = if ($elapsedSec -le 3) { '刚刚' } else { "${elapsedSec} 秒前" }
            } elseif ($elapsedSec -le 300) {
                $mins = [int][Math]::Floor($elapsedSec / 60)
                $secs = $elapsedSec % 60
                $timeLabel = "${mins}分${secs}秒前"
                $badgeText = if ($isStalled) { '● 已停顿3分钟' } else { '● 思考或跑测试中' }
                $badgeFg = '#9A3412'
                $badgeBg = '#FEF3C7'
                $badgeBorder = '#FDE68A'
                $dotColor = '#D97706'
            } else {
                $mins = [int][Math]::Floor($elapsedSec / 60)
                $timeLabel = "${mins} 分钟前"
                $badgeText = '● 已停工待命'
                $badgeFg = '#9A3412'
                $badgeBg = '#FEF3C7'
                $badgeBorder = '#FDE68A'
                $dotColor = '#D97706'
            }

            $cleanAction = if ($s.LastAction) { $s.LastAction -replace '\(@''\)', '(运行诊断脚本)' } else { '' }
            $stepPart = if ($s.CurrentStep -and $cleanAction) { "$($s.CurrentStep) · $cleanAction" }
                elseif ($cleanAction) { $cleanAction }
                elseif ($s.CurrentStep) { "当前在 $($s.CurrentStep)" }
                else { '转发本机 MCP 工具指令' }

            $actionLine = if ($elapsedSec -le 300) {
                "${timeLabel}调工具 · ${stepPart}（累计 $($s.Count) 次）"
            } else {
                "上次调用在 ${timeLabel} · ${stepPart}（累计 $($s.Count) 次，请检查网页端是否停下）"
            }

            $metaTag = if ($s.SubagentCount -gt 0) {
                "会话尾号 $shortWfr · 已自动合并 $($s.SubagentCount) 次子代理调用"
            } else {
                "会话尾号 $shortWfr"
            }

            $tObj = $s.TaskObj
            $goalText = if ($tObj -and $tObj.Goal) { $tObj.Goal } else { '通过 OpenAI 隧道转发本机 MCP 工具指令' }
            $stepsArr = @(if ($tObj -and $tObj.Steps) { $tObj.Steps })
            $compSteps = if ($tObj) { [int]$tObj.CompletedStepCount } else { 0 }
            $totSteps = if ($tObj) { [int]$tObj.TotalStepCount } else { 0 }
            $progPct = if ($tObj) { [int]$tObj.ProgressPercent } else { 100 }
            $progText = if ($totSteps -gt 0) {
                "已完成 $compSteps / $totSteps 个阶段（$progPct%） · 累计 $($s.Count) 次调用（含 $($s.SubagentCount) 次子代理）"
            } else {
                "累计转发 $($s.Count) 次本机工具调用（含 $($s.SubagentCount) 次子代理）"
            }
            $stepCountText = if ($totSteps -gt 0) { "$compSteps / $totSteps 步已完成" } else { "累计 $($s.Count) 次调用" }
            $railSubtitle = if ($isStalled) { '已停顿3分钟，请检查网页端' } elseif ($s.CurrentStep) { "$($s.CurrentStep) · $timeLabel" } else { "${timeLabel}调工具 · 累计 $($s.Count) 次" }
            $curStepLabel = if ($s.CurrentStep) { $s.CurrentStep } else { '本机工具调用' }
            $diagnosis = if ($elapsedSec -le 90) {
                "结论：该对话正在持续活跃工作（${timeLabel}刚调用过本机工具）。当前正处于【$curStepLabel】，整体已完成 $compSteps / $totSteps 个阶段（$progPct%），无需人工干预。"
            } elseif ($elapsedSec -le 300) {
                "结论：距上次工具调用已过 ${timeLabel}，模型通常正在云端思考、编写长代码或等待子智能体跑测试。当前处于【$curStepLabel】（已完成 $compSteps / $totSteps 个阶段，$progPct%）。"
            } else {
                $commitHint = if ($recentCommits.Count -gt 0) { "（最近一次代码库提交在 $($recentCommits[0].TimeText) · $($recentCommits[0].AgoText)）" } else { '' }
                "结论：距上次本机工具调用已过 ${timeLabel}$commitHint。若云端子智能体仍在后台跑任务可继续观察；若 ChatGPT 网页端已停止输出，请切回网页发送『继续』。"
            }
            $latestSum = if ($s.TaskSummary) { $s.TaskSummary } elseif ($s.LastAction) { $s.LastAction } else { '暂无阶段文字摘要，请参考下方工具调用与代码库提交记录。' }
            $ckptArr = @(if ($tObj -and $tObj.Checkpoints) { $tObj.Checkpoints })
            $readableCkpts = @(foreach ($ck in $ckptArr) { ConvertTo-ReadableMilestone $ck.Summary $ck.TimeText $stepsArr })
            $condArr = @(if ($tObj -and $tObj.Conditions) { $tObj.Conditions })

            [pscustomobject]([ordered]@{
                SessionKey = $s.SessionKey
                WfrId = $s.WfrId
                ShortId = $shortWfr
                Title = $displayTitle
                ShortTitle = $shortTitle
                IsCustomTitle = [bool]$customTitle
                StatusBadge = $badgeText
                StatusFg = $badgeFg
                StatusBg = $badgeBg
                StatusBorder = $badgeBorder
                DotColor = $dotColor
                ActionText = $actionLine
                RailSubtitle = $railSubTitle
                StepCountText = $stepCountText
                IsStalled = $isStalled
                StallAlertText = $stallAlertText
                MetaText = $metaTag
                CommandCount = $s.Count
                SubagentCount = $s.SubagentCount
                ElapsedSeconds = $elapsedSec
                Goal = $goalText
                CleanGoal = (ConvertTo-CleanGoalSubtitle $goalText)
                HumanDiagnosis = $diagnosis
                ProgressText = $progText
                ProgressPercent = $progPct
                Steps = $stepsArr
                LatestSummary = $latestSum
                Checkpoints = $ckptArr
                ReadableCheckpoints = $readableCkpts
                RecentCommits = $recentCommits
                Conditions = $condArr
                IsArchived = $false
                ArchiveReason = ''
                BreakerStage = 'Idle'
                BreakerMessage = ''
                AutoWakeupEnabled = [bool]$autoCfg.Enabled
                RetryCount = 0
                MaxRetries = [int]$autoCfg.MaxRetries
                StallMinutes = [int]$autoCfg.StallMinutes
                SentWebMessages = @()
            })
        })

        $bridgeState = Get-WebBridgeState $Context
        $bridgeQueue = @(if ($bridgeState -and $bridgeState.PSObject.Properties.Name -contains 'queue' -and $bridgeState.queue) { $bridgeState.queue })
        $activeList = New-Object 'System.Collections.Generic.List[object]'
        $archivedList = New-Object 'System.Collections.Generic.List[object]'
        $seenTaskIds = @{}
        foreach ($fsItem in $rawFormattedSessions) {
            if ($fsItem.SessionKey) { $seenTaskIds[$fsItem.SessionKey] = $true }
            if ($fsItem.WfrId) { $seenTaskIds[$fsItem.WfrId] = $true }
            $ovKey = if ($archiveOverrides.ContainsKey($fsItem.SessionKey)) { $fsItem.SessionKey }
                     elseif ($archiveOverrides.ContainsKey($fsItem.WfrId)) { $fsItem.WfrId }
                     else { '' }
            $ov = if ($ovKey) { $archiveOverrides[$ovKey] } else { '' }

            # Auto-persist conv_uuid from browser tabs if not bound yet (respecting retired_uuids)
            if ($bridgeState -and $bridgeState.tabs) {
                $existingBind = if ($bridgeState.session_bindings -and $bridgeState.session_bindings.PSObject.Properties[$fsItem.SessionKey]) { $bridgeState.session_bindings.$($fsItem.SessionKey) } else { $null }
                $retiredUuids = @(if ($existingBind -and $existingBind.PSObject.Properties['retired_uuids'] -and $existingBind.retired_uuids) { @($existingBind.retired_uuids) })
                if (-not ($existingBind -and $existingBind.PSObject.Properties['conv_uuid'] -and $existingBind.conv_uuid)) {
                    foreach ($tp in $bridgeState.tabs.PSObject.Properties) {
                        $tVal = $tp.Value
                        if (-not $tVal -or -not ($tVal.PSObject.Properties['conv_uuid'] -and $tVal.conv_uuid)) { continue }
                        $candUuid = [string]$tVal.conv_uuid
                        if ($retiredUuids -contains $candUuid) { continue }
                        $hints = @(if ($tVal.PSObject.Properties['page_hints'] -and $tVal.page_hints) { $tVal.page_hints })
                        $tTitle = if ($tVal.PSObject.Properties['title'] -and $tVal.title) { [string]$tVal.title } else { '' }
                        $tProj = if ($tVal.PSObject.Properties['project_prefix'] -and $tVal.project_prefix) { [string]$tVal.project_prefix } else { '' }
                        if (($hints -contains $fsItem.SessionKey) -or ($fsItem.WfrId -and ($hints -contains $fsItem.WfrId)) -or ($fsItem.ShortTitle -and $tTitle -and $tTitle.IndexOf($fsItem.ShortTitle, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                            [void](Set-SessionBridgeBinding -Context $Context -SessionKey $fsItem.SessionKey -ConvUuid $candUuid -ProjectPrefix $tProj -TabId ([string]$tVal.tab_id) -Title $tTitle)
                            break
                        }
                    }
                }
            }

            $pendingMatchedMsgs = @(foreach ($qItem in @($bridgeQueue | Where-Object { $_ -and $_.session_key -eq $fsItem.SessionKey -and $_.status -eq 'pending' })) {
                if (-not $qItem) { continue }
                $dtQ = ConvertTo-LocalDateTimeOffset $qItem.created_at $null
                $tStr = if ($dtQ) { $dtQ.ToString('MM-dd HH:mm:ss') } else { '刚刚' }
                $dTxt = if ($qItem.PSObject.Properties.Name -contains 'display_text' -and $qItem.display_text) { [string]$qItem.display_text } else { [string]$qItem.prompt }
                [pscustomobject]@{
                    Id = $(if ($qItem.PSObject.Properties['id']) { [string]$qItem.id } else { '' })
                    TimeText = $tStr
                    Text = $dTxt
                    Prompt = [string]$qItem.prompt
                    Status = [string]$qItem.status
                    Mode = [string]$qItem.mode
                    DeferUntilStopped = [bool]($qItem.PSObject.Properties['defer_until_stopped'] -and $qItem.defer_until_stopped)
                }
            })
            $rawMatchedMsgs = @(foreach ($qItem in @($bridgeQueue | Where-Object { $_ -and $_.session_key -eq $fsItem.SessionKey -and $_.status -notin @('superseded', 'cancelled') })) {
                if (-not $qItem) { continue }
                $dtQ = ConvertTo-LocalDateTimeOffset $qItem.created_at $null
                $tStr = if ($dtQ) { $dtQ.ToString('MM-dd HH:mm:ss') } else { '刚刚' }
                $dTxt = if ($qItem.PSObject.Properties.Name -contains 'display_text' -and $qItem.display_text) { [string]$qItem.display_text } else { [string]$qItem.prompt }
                [pscustomobject]@{
                    Id = $(if ($qItem.PSObject.Properties['id']) { [string]$qItem.id } else { '' })
                    TimeText = $tStr
                    Text = $dTxt
                    Prompt = [string]$qItem.prompt
                    Status = [string]$qItem.status
                    Mode = [string]$qItem.mode
                    DeferUntilStopped = [bool]($qItem.PSObject.Properties['defer_until_stopped'] -and $qItem.defer_until_stopped)
                }
            })
            if ($rawMatchedMsgs.Count -gt 1) { [Array]::Reverse($rawMatchedMsgs) }
            $matchedMsgs = $rawMatchedMsgs
            $fsItem | Add-Member -NotePropertyName 'PendingQueue' -NotePropertyValue $pendingMatchedMsgs -Force
            $fsItem | Add-Member -NotePropertyName 'PendingQueueCount' -NotePropertyValue $pendingMatchedMsgs.Count -Force
            $fsItem.SentWebMessages = $matchedMsgs
            if ($ov -eq 'archived') {
                $fsItem.IsArchived = $true
                $fsItem.ArchiveReason = '手动归档'
                $archivedList.Add($fsItem)
            } else {
                if (-not $fsItem.RailSubtitle) { $fsItem.RailSubtitle = $fsItem.ActionText }
                $bState = if ($bridgeState -and $bridgeState.PSObject.Properties['breakers'] -and $bridgeState.breakers -and $bridgeState.breakers.PSObject.Properties[$fsItem.SessionKey]) {
                    $bridgeState.breakers.$($fsItem.SessionKey)
                } else { $null }
                if ($bState) {
                    if ($bState.PSObject.Properties['stage'] -and $bState.stage) { $fsItem.BreakerStage = [string]$bState.stage }
                    if ($bState.PSObject.Properties['last_message'] -and $bState.last_message) { $fsItem.BreakerMessage = [string]$bState.last_message }
                    if ($bState.PSObject.Properties['auto_enabled'] -and $null -ne $bState.auto_enabled) { $fsItem.AutoWakeupEnabled = ([bool]$autoCfg.Enabled -and [bool]$bState.auto_enabled) }
                    if ($bState.PSObject.Properties['retry_count']) { $fsItem.RetryCount = [int]$bState.retry_count }
                    if ($bState.PSObject.Properties['max_retries']) { $fsItem.MaxRetries = [int]$bState.max_retries }
                }
                $activeList.Add($fsItem)
            }
        }

        $autoArchMode = '3d'
        try {
            $sCfgLocal = Read-ConnectionSettings $Context
            if ($sCfgLocal -and $sCfgLocal.PSObject.Properties['auto_archive_completed_mode'] -and $sCfgLocal.auto_archive_completed_mode) {
                $autoArchMode = [string]$sCfgLocal.auto_archive_completed_mode
            }
        } catch { }
        foreach ($t in $tasks) {
            if ($seenTaskIds.ContainsKey($t.TaskId)) { continue }
            $ov = if ($archiveOverrides.ContainsKey($t.TaskId)) { $archiveOverrides[$t.TaskId] } else { '' }
            $idleSec = if ($t.UpdatedAt) { [Math]::Max(0, [int]($now - $t.UpdatedAt).TotalSeconds) } else { 999999 }
            $idleHours = $idleSec / 3600.0
            $isCompletedAutoArchived = if ($t.Status -eq 'completed') {
                switch ($autoArchMode) {
                    'off'       { $false }
                    'immediate' { $true }
                    '1d'        { ($idleHours -ge 24.0) }
                    '7d'        { ($idleHours -ge 168.0) }
                    default     { ($idleHours -ge 72.0) }
                }
            } else { $false }
            $isAutoArchived = $isCompletedAutoArchived
            $isActiveTask = ($ov -eq 'active') -or ($ov -ne 'archived' -and -not $isAutoArchived -and $t.Status -in @('active', 'in_progress', 'completed'))
            $isRestoredAncient = ($ov -eq 'active' -and $isAutoArchived)
            $isTaskStalled = ($isActiveTask -and -not $isRestoredAncient -and $idleSec -ge $stallThresholdSec -and $inFlightCount -eq 0)

            $customTitle = if ($aliases.ContainsKey($t.TaskId)) { $aliases[$t.TaskId] } else { '' }
            $tTitle = if ($customTitle) { $customTitle } elseif ($t.Title) { $t.Title } else { "任务 $($t.TaskId)" }
            $tShortTitle = ($tTitle -replace '：工单\s*\d+[–-]\d+$', '')
            $tStepCountText = if ($t.TotalStepCount -gt 0) { "$($t.CompletedStepCount) / $($t.TotalStepCount) 步已完成" } else { '历史会话' }
            $tReadableCkpts = @(foreach ($ck in @($t.Checkpoints)) { ConvertTo-ReadableMilestone $ck.Summary $ck.TimeText $t.Steps })
            $idleMins = [int][Math]::Max(1, [Math]::Floor($idleHours * 60))
            $archReason = if ($ov -eq 'archived') { '手动归档' }
                          elseif ($isRestoredAncient) { '已从归档还原' }
                          elseif ($isTaskStalled) { '已停顿3分钟，请检查网页端' }
                          elseif ($isActiveTask) { '活跃运行中' }
                          elseif ($t.Status -eq 'completed') { '已完工自动归档' }
                          else { '手动归档' }

            # Auto-persist conv_uuid for task if present in tabs (respecting retired_uuids)
            if ($bridgeState -and $bridgeState.tabs) {
                $existingBind = if ($bridgeState.session_bindings -and $bridgeState.session_bindings.PSObject.Properties[$t.TaskId]) { $bridgeState.session_bindings.$($t.TaskId) } else { $null }
                $retiredUuids = @(if ($existingBind -and $existingBind.PSObject.Properties['retired_uuids'] -and $existingBind.retired_uuids) { @($existingBind.retired_uuids) })
                if (-not ($existingBind -and $existingBind.PSObject.Properties['conv_uuid'] -and $existingBind.conv_uuid)) {
                    foreach ($tp in $bridgeState.tabs.PSObject.Properties) {
                        $tVal = $tp.Value
                        if (-not $tVal -or -not ($tVal.PSObject.Properties['conv_uuid'] -and $tVal.conv_uuid)) { continue }
                        $candUuid = [string]$tVal.conv_uuid
                        if ($retiredUuids -contains $candUuid) { continue }
                        $hints = @(if ($tVal.PSObject.Properties['page_hints'] -and $tVal.page_hints) { $tVal.page_hints })
                        $tTitleTab = if ($tVal.PSObject.Properties['title'] -and $tVal.title) { [string]$tVal.title } else { '' }
                        $tProjTab = if ($tVal.PSObject.Properties['project_prefix'] -and $tVal.project_prefix) { [string]$tVal.project_prefix } else { '' }
                        if (($hints -contains $t.TaskId) -or ($tShortTitle -and $tTitleTab -and $tTitleTab.IndexOf($tShortTitle, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                            [void](Set-SessionBridgeBinding -Context $Context -SessionKey $t.TaskId -ConvUuid $candUuid -ProjectPrefix $tProjTab -TabId ([string]$tVal.tab_id) -Title $tTitleTab)
                            break
                        }
                    }
                }
            }

            $taskSessionObj = [pscustomobject]([ordered]@{
                SessionKey = [string]$t.TaskId
                WfrId = $t.TaskId
                ShortId = $t.TaskId
                Title = $tTitle
                ShortTitle = $tShortTitle
                IsCustomTitle = [bool]$customTitle
                StatusBadge = $(if ($isRestoredAncient) { '● 已从归档还原' } elseif ($isTaskStalled) { '● 已停顿3分钟，请检查网页端' } elseif ($isActiveTask) { '● 活跃运行中' } else { '● 已归档' })
                StatusFg = $(if ($isRestoredAncient -or ($isActiveTask -and -not $isTaskStalled)) { '#166534' } elseif ($isTaskStalled) { '#9A3412' } else { '#52525B' })
                StatusBg = $(if ($isRestoredAncient -or ($isActiveTask -and -not $isTaskStalled)) { '#DCFCE7' } elseif ($isTaskStalled) { '#FEF3C7' } else { '#F4F4F5' })
                StatusBorder = $(if ($isRestoredAncient -or ($isActiveTask -and -not $isTaskStalled)) { '#BBF7D0' } elseif ($isTaskStalled) { '#FDE68A' } else { '#E4E4E7' })
                DotColor = $(if ($isRestoredAncient -or ($isActiveTask -and -not $isTaskStalled)) { '#16A34A' } elseif ($isTaskStalled) { '#D97706' } else { '#A1A1AA' })
                ActionText = $(if ($isTaskStalled -and $t.CurrentStep) { "上次调用在 ${idleMins} 分钟前 · $($t.CurrentStep)（请检查网页端是否停下）" } elseif ($isActiveTask -and $t.CurrentStep) { "刚刚更新 · $($t.CurrentStep)" } elseif ($t.CurrentStep) { "$($t.CurrentStep) · $archReason" } else { $archReason })
                RailSubtitle = $(if ($isTaskStalled) { '已停顿3分钟，请检查网页端' } elseif ($t.CurrentStep) { "$($t.CurrentStep) · $archReason" } else { "$archReason · $tStepCountText" })
                StepCountText = $tStepCountText
                IsStalled = [bool]$isTaskStalled
                StallAlertText = $(if ($isTaskStalled) { '已停顿3分钟，请检查网页端' } else { '' })
                MetaText = "任务编号 $($t.TaskId) · $tStepCountText"
                CommandCount = 0
                SubagentCount = 0
                ElapsedSeconds = $idleSec
                Goal = $(if ($t.Goal) { $t.Goal } else { '历史归档任务记录' })
                CleanGoal = (ConvertTo-CleanGoalSubtitle $(if ($t.Goal) { $t.Goal } else { '历史归档任务记录' }))
                HumanDiagnosis = "结论：该任务状态为【$archReason】（$tStepCountText）。可在任意分栏打开查看完整阶段与检查点记录。"
                ProgressText = $tStepCountText
                ProgressPercent = [int]$t.ProgressPercent
                Steps = @($t.Steps)
                LatestSummary = $(if ($t.Summary) { $t.Summary } else { '历史任务记录' })
                Checkpoints = @($t.Checkpoints)
                ReadableCheckpoints = $tReadableCkpts
                RecentCommits = $recentCommits
                Conditions = @($t.Conditions)
                IsArchived = (-not $isActiveTask)
                ArchiveReason = $archReason
                BreakerStage = 'Idle'
                BreakerMessage = $(if ($autoCfg.Enabled) { "自动重发守护已就绪 (>$($autoCfg.StallMinutes)分钟静默触发)" } else { '自动重发已关闭' })
                AutoWakeupEnabled = [bool]$autoCfg.Enabled
                RetryCount = 0
                MaxRetries = [int]$autoCfg.MaxRetries
                StallMinutes = [int]$autoCfg.StallMinutes
                SentWebMessages = @()
            })
            if ($isActiveTask) {
                $bState = if ($bridgeState -and $bridgeState.PSObject.Properties['breakers'] -and $bridgeState.breakers -and $bridgeState.breakers.PSObject.Properties[$t.TaskId]) {
                    $bridgeState.breakers.$($t.TaskId)
                } else { $null }
                if ($bState) {
                    if ($bState.PSObject.Properties['stage'] -and $bState.stage) { $taskSessionObj.BreakerStage = [string]$bState.stage }
                    if ($bState.PSObject.Properties['last_message'] -and $bState.last_message) { $taskSessionObj.BreakerMessage = [string]$bState.last_message }
                    if ($bState.PSObject.Properties['auto_enabled'] -and $null -ne $bState.auto_enabled) { $taskSessionObj.AutoWakeupEnabled = ([bool]$autoCfg.Enabled -and [bool]$bState.auto_enabled) }
                    if ($bState.PSObject.Properties['retry_count']) { $taskSessionObj.RetryCount = [int]$bState.retry_count }
                    if ($bState.PSObject.Properties['max_retries']) { $taskSessionObj.MaxRetries = [int]$bState.max_retries }
                }
                $activeList.Add($taskSessionObj)
            } else {
                $archivedList.Add($taskSessionObj)
            }
        }
        foreach ($sItem in $activeList) {
            Add-TaskComposerMetadataToSession -SessionObj $sItem -BridgeState $bridgeState -AutoCfg $autoCfg
        }
        foreach ($arItem in $archivedList) {
            Add-TaskComposerMetadataToSession -SessionObj $arItem -BridgeState $bridgeState -AutoCfg $autoCfg
        }
        $formattedSessions = $activeList.ToArray()
        $archivedSessions = $archivedList.ToArray()

        $lastLine = $lines[-1]
        if ($lastLine -match '"poll failed; backing off"') {
            if ($lastLine -match '127\.0\.0\.1:(\d+).*actively refused') {
                return (New-PulseResult -Session "● 网络代理中断 · 本机代理端口 $($matches[1]) 拒绝连接，正在重试…" -SessionColor '#B42318' -IsFault $true -RecentMinuteCount $recentMinuteCount -CommandCount $validToolCount -Sessions $formattedSessions -ArchivedSessions $archivedSessions -HiddenIdleCount $hiddenIdleCount -SubagentCallCount $subagentTotal)
            }
            return (New-PulseResult -Session "● 隧道网络波动 · 轮询中断正在自动重连（累计已执行 $validToolCount 次）" -SessionColor '#B42318' -IsFault $true -RecentMinuteCount $recentMinuteCount -CommandCount $validToolCount -Sessions $formattedSessions -ArchivedSessions $archivedSessions -HiddenIdleCount $hiddenIdleCount -SubagentCallCount $subagentTotal)
        }

        if ($dispatchLines.Count -eq 0) {
            return (New-PulseResult -Session '● 待命中 · 隧道畅通，等待网页端会话下发指令' -Sessions $formattedSessions -ArchivedSessions $archivedSessions -SubagentCallCount $subagentTotal)
        }

        if (@($formattedSessions).Count -gt 0) {
            $onlineCount = @($formattedSessions).Count
            $top = $formattedSessions[0]
            $elapsedSec = $top.ElapsedSeconds
            $totalCount = $validToolCount
            if ($elapsedSec -le 90) {
                return (New-PulseResult -Session "● $onlineCount 个对话在线（活跃运行中） ｜ ⚡ 近 1 分钟 $recentMinuteCount 次工具调用" -SessionColor '#166534' -RecentMinuteCount $recentMinuteCount -CommandCount $totalCount -Sessions $formattedSessions -ArchivedSessions $archivedSessions -HiddenIdleCount $hiddenIdleCount -SubagentCallCount $subagentTotal)
            } elseif ($elapsedSec -le 300) {
                return (New-PulseResult -Session "● $onlineCount 个对话在线（思考或本地测试中） ｜ ⚡ 近 1 分钟 $recentMinuteCount 次工具调用" -SessionColor '#9A3412' -RecentMinuteCount $recentMinuteCount -CommandCount $totalCount -Sessions $formattedSessions -ArchivedSessions $archivedSessions -HiddenIdleCount $hiddenIdleCount -SubagentCallCount $subagentTotal)
            } else {
                $mins = [int][Math]::Floor($elapsedSec / 60)
                return (New-PulseResult -Session "● $onlineCount 个对话待命中 ｜ ⚡ 近 1 分钟 0 次工具调用 · 上次在 ${mins} 分钟前" -CommandCount $totalCount -Sessions $formattedSessions -ArchivedSessions $archivedSessions -HiddenIdleCount $hiddenIdleCount -SubagentCallCount $subagentTotal)
            }
        }

        $lastDispatch = $dispatchLines[-1]
        $sessionShort = '握手检测'
        if ($lastDispatch -match '"cmd_request_id":"([^"]+)"') {
            $cid = $matches[1]
            $sessionShort = if ($cid -match '^wfr_') { 'wfr_…' + $cid.Substring([Math]::Max(0, $cid.Length - 6)) } else { $cid.Substring(0, [Math]::Min(10, $cid.Length)) }
        }
        return (New-PulseResult -Session "● 已累计转发 $($dispatchLines.Count) 次工具调用（会话 $sessionShort）" -SessionColor '#166534' -RecentMinuteCount $recentMinuteCount -CommandCount $dispatchLines.Count -Sessions $formattedSessions -ArchivedSessions $archivedSessions -SubagentCallCount $subagentTotal)
    } catch {
        return (New-PulseResult -Session '状态读取中…')
    }
}

function Get-ConnectionDisplayState {
    param($Context, $Settings, [switch]$ForceInfraProbe)
    $endpoint = try { Get-OfficialCoreEndpoint $Settings } catch { '尚未找到本地内核' }
    if ($Context.Isolated) { return [pscustomobject]([ordered]@{Endpoint=$endpoint; Core='等待内核启动'; Tunnel='尚未连接'; Session='等待连接后显示实时脉搏'; SessionColor='#505D70'; IsFault=$false; RecentMinuteCount=0; Sessions=@(); ArchivedSessions=@(); HiddenIdleCount=0; SubagentCallCount=0; Detail='保存配置后点击连接，将自动启动本地内核并建立隧道。'; UiUrl=''; Running=$false}) }
    $shieldPort = if (($Settings.PSObject.Properties.Name -contains 'shield_port') -and [int]$Settings.shield_port -gt 0) { [int]$Settings.shield_port } else { 8766 }
    $allowInfraCache = ([string]$Context.DataRoot -notmatch 'connection-test-')
    $infraKey = "$($Context.DataRoot)|$endpoint|$($Settings.health_port)|$shieldPort|$($Settings.readonly_shield)"
    $infraHit = $null
    if ($allowInfraCache -and (-not $ForceInfraProbe) -and $script:InfraProbeCache.ContainsKey($infraKey)) {
        $candInfra = $script:InfraProbeCache[$infraKey]
        if ($candInfra -and (([DateTime]::UtcNow - $candInfra.CheckedUtc).TotalSeconds -lt 6.0)) {
            $infraHit = $candInfra
        }
    }
    if ($infraHit) {
        $core = $infraHit.Core
        $relatedCount = [int]$infraHit.RelatedCount
        $hasLegacy = [bool]$infraHit.HasLegacy
        $readyStatus = [int]$infraHit.ReadyStatus
        $activeProfileHasShield = [bool]$infraHit.ActiveProfileHasShield
        $shieldStatus = [int]$infraHit.ShieldStatus
    } else {
        $core = '尚未启动（连接时自动拉起）'
        if ($endpoint -match '^http') {
            $health = Invoke-ConnectionProbe ($endpoint -replace '/mcp$', '/healthz')
            if ($health.Status -eq 200 -and $health.Body -match '"ok"\s*:\s*true') { $core = '已准备好' }
        }
        $related = @(Get-RelatedTunnelProcesses $Context $Settings)
        $relatedCount = $related.Count
        $hasLegacy = (@($related | Where-Object Kind -eq 'Legacy').Count -gt 0)
        $readyStatus = 0
        $activeProfileHasShield = $false
        $shieldStatus = 0
        if ((-not $hasLegacy) -and $relatedCount -gt 0) {
            $urlProbe = "http://127.0.0.1:$($Settings.health_port)"
            $ready = Invoke-ConnectionProbe ($urlProbe + '/readyz')
            $readyStatus = [int]$ready.Status
            if ($readyStatus -eq 200) {
                $activeProfileText = if (Test-Path -LiteralPath $Context.ProfilePath) { Read-Utf8File -Path $Context.ProfilePath } else { '' }
                $rtPrivPort = 0; $rtShieldPid = 0; $rtShieldTicks = 0L
                if (Test-Path -LiteralPath $Context.StatePath) {
                    try {
                        $rtObj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $Context.StatePath)
                        if ($rtObj) {
                            if ($rtObj.PSObject.Properties.Name -contains 'private_shield_port') { $rtPrivPort = [int]$rtObj.private_shield_port }
                            if ($rtObj.PSObject.Properties.Name -contains 'shield_pid') { $rtShieldPid = [int]$rtObj.shield_pid }
                            if ($rtObj.PSObject.Properties.Name -contains 'shield_start_ticks') { $rtShieldTicks = [long]$rtObj.shield_start_ticks }
                        }
                    } catch {}
                }
                $usesPrivateShield = ($rtPrivPort -gt 0) -and ($activeProfileText -match (':' + $rtPrivPort + '/mcp'))
                $usesPublicShield = ($activeProfileText -match (':' + $shieldPort + '/mcp'))
                if ($usesPrivateShield -or $usesPublicShield) {
                    $activeProfileHasShield = $true
                    $shieldProbe = Invoke-ConnectionProbe "http://127.0.0.1:$shieldPort/shieldz"
                    $shieldStatus = [int]$shieldProbe.Status
                    if ($usesPrivateShield -and $shieldStatus -eq 200) {
                        $privReady = ($shieldProbe.Body -match '"private_transport"\s*:\s*true') -and (Test-LocalTcpPortOpen -Port $rtPrivPort)
                        if ($privReady -and $rtShieldPid -gt 0 -and $rtShieldTicks -gt 0) {
                            $privReady = ((Get-ProcessStartTicksSafe -ProcessId $rtShieldPid) -eq $rtShieldTicks)
                        }
                        if (-not $privReady) { $shieldStatus = 503 }
                    }
                }
            }
        }
        if ($allowInfraCache) {
            $script:InfraProbeCache[$infraKey] = @{
                CheckedUtc = [DateTime]::UtcNow
                Core = $core
                RelatedCount = $relatedCount
                HasLegacy = $hasLegacy
                ReadyStatus = $readyStatus
                ActiveProfileHasShield = $activeProfileHasShield
                ShieldStatus = $shieldStatus
            }
        }
    }
    $tunnel = '尚未连接'; $detail = '先保存配置，再连接。'; $ui=''
    $session = '尚未连接'; $sessionColor = '#505D70'; $isFault = $false; $recentMinuteCount = 0; $sessions = @(); $archivedSessions = @(); $hiddenIdleCount = 0; $subagentCallCount = 0; $availableModels = @()
    if ($hasLegacy) {
        $tunnel='旧脚本连接仍在运行'; $detail='当前旧连接通向 8787。改用本地内核时，先断开，再连接。'; $ui='http://127.0.0.1:8788/ui'
        $session='● 请先切换到本地内核隧道（当前旧连接通向 8787）'; $sessionColor='#B42318'; $isFault=$true
    } elseif ($relatedCount -gt 0) {
        $url = "http://127.0.0.1:$($Settings.health_port)"
        $ui = $url + '/ui'
        $pulse = Get-TunnelActivityPulse $Context $true $Settings
        $session = $pulse.Session
        $sessionColor = $pulse.SessionColor
        $isFault = [bool]$pulse.IsFault
        $recentMinuteCount = [int]$pulse.RecentMinuteCount
        $sessions = @($pulse.Sessions)
        $archivedSessions = @(if ($pulse.PSObject.Properties.Name -contains 'ArchivedSessions' -and $pulse.ArchivedSessions) { $pulse.ArchivedSessions })
        $hiddenIdleCount = $pulse.HiddenIdleCount
        $subagentCallCount = $pulse.SubagentCallCount
        $availableModels = @(if ($pulse.PSObject.Properties.Name -contains 'AvailableModels' -and $pulse.AvailableModels) { $pulse.AvailableModels })
        if ($readyStatus -eq 200) {
            if ($activeProfileHasShield) {
                if ($shieldStatus -eq 200) {
                    $tunnel = '已就绪'
                    $detail = '隧道与本机桥接核心已就绪，可在 ChatGPT 连续调用本机工具。'
                } else {
                    $tunnel = '已就绪（本地桥接异常）'
                    $detail = '隧道已连接，但本地桥接核心未响应；请点击“断开”后再“重新连接”。'
                    $session = '● 本地桥接核心未响应 · 请点击「断开」后再「重新连接」'
                    $sessionColor = '#B42318'
                    $isFault = $true
                }
            } elseif ($Settings.readonly_shield) {
                $tunnel = '已就绪'
                $detail = '隧道已连接，可在 ChatGPT 调用本机工具。'
            } else {
                $tunnel = '已就绪'
                $detail = '请在 ChatGPT 调用一次工具，确认整条连接可用。'
            }
        }
        else { $tunnel='连接中 / 尚未就绪'; $detail='可打开隧道状态页查看身份验证与连接结果。' }
    } else {
        $offlinePulse = Get-TunnelActivityPulse $Context $true $Settings
        $sessions = @($offlinePulse.Sessions)
        $archivedSessions = @(if ($offlinePulse.PSObject.Properties.Name -contains 'ArchivedSessions' -and $offlinePulse.ArchivedSessions) { $offlinePulse.ArchivedSessions })
        $hiddenIdleCount = $offlinePulse.HiddenIdleCount
        $subagentCallCount = $offlinePulse.SubagentCallCount
        $availableModels = @(if ($offlinePulse.PSObject.Properties.Name -contains 'AvailableModels' -and $offlinePulse.AvailableModels) { $offlinePulse.AvailableModels })
    }
    [pscustomobject]@{Endpoint=$endpoint; Core=$core; Tunnel=$tunnel; Session=$session; SessionColor=$sessionColor; IsFault=$isFault; RecentMinuteCount=$recentMinuteCount; Sessions=$sessions; ArchivedSessions=$archivedSessions; HiddenIdleCount=$hiddenIdleCount; SubagentCallCount=$subagentCallCount; AvailableModels=$availableModels; Detail=$detail; UiUrl=$ui; Running=($relatedCount -gt 0)}
}

function Get-AcpConcurrencyLimit {
    param($Context)
    $settings = Read-ConnectionSettings $Context
    $limit = if (($settings.PSObject.Properties.Name -contains 'acp_max_concurrent_prompts') -and $null -ne $settings.acp_max_concurrent_prompts -and [int]$settings.acp_max_concurrent_prompts -ge 0) {
        [int]$settings.acp_max_concurrent_prompts
    } else {
        4
    }
    if ($limit -lt 0) { $limit = 0 }
    if ($limit -gt 8) { $limit = 8 }
    return $limit
}

function Set-AcpConcurrencyLimit {
    param($Context, [int]$Limit = 4)
    if ($Limit -lt 0 -or $Limit -gt 8) {
        throw 'ACP 子代理并发上限需在 0 到 8 之间。'
    }
    $settings = Read-ConnectionSettings $Context
    $prevLimit = if (($settings.PSObject.Properties.Name -contains 'acp_max_concurrent_prompts') -and $null -ne $settings.acp_max_concurrent_prompts) {
        [int]$settings.acp_max_concurrent_prompts
    } else {
        4
    }
    if ($settings.PSObject.Properties.Name -contains 'acp_max_concurrent_prompts') {
        $settings.acp_max_concurrent_prompts = $Limit
    } else {
        $settings | Add-Member -NotePropertyName 'acp_max_concurrent_prompts' -NotePropertyValue $Limit -Force
    }
    Write-AtomicConnectionText $Context.SettingsPath (ConvertTo-Json -InputObject $settings -Depth 32)

    # Sync to official control-panel-settings.json if present
    $cpPath = if ($settings.runtime_root) { Join-Path $settings.runtime_root 'control-panel-settings.json' } else { '' }
    if ($cpPath -and (Test-Path -LiteralPath $cpPath)) {
        try {
            $cpObj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $cpPath)
            if ($cpObj.PSObject.Properties.Name -contains 'acp_max_concurrent_prompts') {
                $cpObj.acp_max_concurrent_prompts = $Limit
            } else {
                $cpObj | Add-Member -NotePropertyName 'acp_max_concurrent_prompts' -NotePropertyValue $Limit -Force
            }
            Write-AtomicConnectionText $cpPath (ConvertTo-Json -InputObject $cpObj -Depth 32)
        } catch {}
    }

    # If not isolated, apply live to running relaystudio-core
    if (-not $Context.Isolated) {
        if ($Limit -eq 0 -or $prevLimit -eq 0) {
            try { [void](Restart-LocalCoreEngine $Context $settings) } catch {}
        } else {
            try {
                $pyPatch = @"
import ctypes
from ctypes import wintypes
import os
import struct
import subprocess

PROCESS_QUERY_INFORMATION = 0x0400
PROCESS_VM_READ = 0x0010
PROCESS_VM_WRITE = 0x0020
PROCESS_VM_OPERATION = 0x0008
MEM_COMMIT = 0x1000

class MEMORY_BASIC_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("BaseAddress", ctypes.c_void_p),
        ("AllocationBase", ctypes.c_void_p),
        ("AllocationProtect", wintypes.DWORD),
        ("PartitionId", wintypes.WORD),
        ("RegionSize", ctypes.c_size_t),
        ("State", wintypes.DWORD),
        ("Protect", wintypes.DWORD),
        ("Type", wintypes.DWORD),
    ]

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
k32.OpenProcess.restype = wintypes.HANDLE
k32.VirtualQueryEx.argtypes = [wintypes.HANDLE, ctypes.c_void_p, ctypes.POINTER(MEMORY_BASIC_INFORMATION), ctypes.c_size_t]
k32.VirtualQueryEx.restype = ctypes.c_size_t
k32.ReadProcessMemory.argtypes = [wintypes.HANDLE, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)]
k32.ReadProcessMemory.restype = wintypes.BOOL
k32.WriteProcessMemory.argtypes = [wintypes.HANDLE, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)]
k32.WriteProcessMemory.restype = wintypes.BOOL

target_limit = $Limit
out = subprocess.check_output(["powershell", "-NoProfile", "-Command", "(Get-Process relaystudio-core -ErrorAction SilentlyContinue | Select-Object -First 1).Id"], text=True).strip()
if out.isdigit():
    core_pid = int(out)
    h = k32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_VM_OPERATION, False, core_pid)
    if h:
        def read_mem(addr, size):
            buf = ctypes.create_string_buffer(size)
            n = ctypes.c_size_t(0)
            if k32.ReadProcessMemory(h, ctypes.c_void_p(addr), buf, size, ctypes.byref(n)):
                return buf.raw[:n.value]
            return b""
        def write_qword(addr, val):
            raw = struct.pack("<Q", val)
            n = ctypes.c_size_t(0)
            k32.WriteProcessMemory(h, ctypes.c_void_p(addr), raw, 8, ctypes.byref(n))
        to_pat = struct.pack("<Q", 300000000000)
        addr = 0x10000
        mbi = MEMORY_BASIC_INFORMATION()
        while addr < 0x7fffffffffff:
            res = k32.VirtualQueryEx(h, ctypes.c_void_p(addr), ctypes.byref(mbi), ctypes.sizeof(mbi))
            if not res:
                break
            base = mbi.BaseAddress or 0
            size = mbi.RegionSize
            if mbi.State == MEM_COMMIT and (mbi.Protect & 0xFF) == 0x04 and size <= 128 * 1024 * 1024:
                chunk = read_mem(base, size)
                idx = 0
                while True:
                    i = chunk.find(to_pat, idx)
                    if i == -1:
                        break
                    if i >= 104:
                        mgr = base + i - 104
                        mgr_bytes = read_mem(mgr, 272)
                        if len(mgr_bytes) == 272:
                            cur_lim = struct.unpack_from("<Q", mgr_bytes, 96)[0]
                            hchan = struct.unpack_from("<Q", mgr_bytes, 256)[0]
                            if 1 <= cur_lim <= 8 and 0x10000 <= hchan < 0x7fffffffffff:
                                hc = read_mem(hchan, 32)
                                if len(hc) == 32:
                                    qcount, dataqsiz, buf_ptr, elemsize = struct.unpack_from("<QQQH", hc, 0)
                                    if 1 <= dataqsiz <= 8 and elemsize == 0 and buf_ptr == hchan + 16:
                                        write_qword(hchan + 8, target_limit)
                                        write_qword(mgr + 96, target_limit)
                    idx = i + 1
            addr = base + size
"@
                $tmpPy = Join-Path $Context.DataRoot 'set_acp_limit_temp.py'
                Write-Utf8File -Path $tmpPy -Text $pyPatch
                try {
                    $pyCmd = Get-PythonLauncherPath
                    if ($pyCmd) {
                        Start-Process -FilePath $pyCmd -ArgumentList @((ConvertTo-NativeArgument $tmpPy)) -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue | Out-Null
                    }
                } finally {
                    if (Test-Path -LiteralPath $tmpPy) { Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue }
                }
            } catch {}
        }
    }
    return [pscustomobject]@{
        Limit = $Limit
        Applied = $true
    }
}

$script:DetectedCliAgentsCache = $null
$script:DetectedCliAgentsCacheSig = ''

function Get-DetectedCliAgents {
    param(
        [switch]$ForceRescan,
        $Settings = $null,
        $Context = $null
    )
    if ((-not $Settings) -and $Context) {
        try { $Settings = Read-ConnectionSettings $Context } catch {}
    }
    $extraDirs = @()
    if ($Settings -and $Settings.PSObject.Properties['extra_bin_dirs'] -and $Settings.extra_bin_dirs) {
        $extraDirs += @($Settings.extra_bin_dirs | ForEach-Object { [string]$_ } | Where-Object { $_ })
    }
    $customArr = @()
    if ($Settings -and $Settings.PSObject.Properties['custom_cli_agents'] -and $Settings.custom_cli_agents) {
        $customArr = @($Settings.custom_cli_agents)
    }
    $customSig = (@($customArr | ForEach-Object { "$($_.id)|$($_.command)" }) -join ';')
    $sig = (($extraDirs -join ';') + '||' + $customSig)
    if ((-not $ForceRescan) -and $null -ne $script:DetectedCliAgentsCache -and $script:DetectedCliAgentsCacheSig -eq $sig) {
        return $script:DetectedCliAgentsCache
    }

    $searchDirs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ed in $extraDirs) {
        if ($ed -and -not $searchDirs.Contains($ed)) { [void]$searchDirs.Add($ed) }
    }
    foreach ($fixedDir in @(
        'D:\Dev\npm-global',
        $(if ($env:APPDATA) { Join-Path $env:APPDATA 'npm' } else { '' }),
        'D:\Dev\antigravity-cli\bin',
        'D:\workbuddy'
    )) {
        if ($fixedDir -and -not $searchDirs.Contains($fixedDir)) { [void]$searchDirs.Add($fixedDir) }
    }
    if ($env:PATH) {
        foreach ($pd in ($env:PATH -split ';')) {
            $pt = if ($pd) { $pd.Trim() } else { '' }
            if ($pt -and -not $searchDirs.Contains($pt)) { [void]$searchDirs.Add($pt) }
        }
    }

    $findBin = {
        param([string[]]$CandidateNames)
        foreach ($cn in $CandidateNames) {
            foreach ($dir in $searchDirs) {
                try {
                    $full = [IO.Path]::Combine($dir, $cn)
                    if ([IO.File]::Exists($full)) { return $full }
                } catch {}
            }
        }
        return ''
    }

    $results = New-Object 'System.Collections.Generic.List[object]'
    $seenIds = @{}

    $codexPath = & $findBin @('codex-acp.cmd', 'codex.cmd', 'codex.exe')
    if ($codexPath) {
        $seenIds['codex'] = $true
        [void]$results.Add([pscustomobject]@{
            id = 'codex'; display_name = 'Codex'; kind = 'codex'; command = $codexPath; args = @(); is_custom = $false
        })
    }

    $claudePath = & $findBin @('claude-agent-acp.cmd', 'claude.cmd', 'claude.exe')
    if ($claudePath) {
        $seenIds['claude'] = $true
        [void]$results.Add([pscustomobject]@{
            id = 'claude'; display_name = 'Claude'; kind = 'claude'; command = $claudePath; args = @(); is_custom = $false
        })
    }

    $wbCmdPath = & $findBin @('codebuddy.cmd')
    $wbExePath = if (-not $wbCmdPath) { & $findBin @('WorkBuddy.exe') } else { '' }
    if ($wbCmdPath) {
        $seenIds['workbuddy'] = $true
        [void]$results.Add([pscustomobject]@{
            id = 'workbuddy'; display_name = 'WorkBuddy'; kind = 'custom'; command = $wbCmdPath; args = @('--acp'); is_custom = $false
        })
    } elseif ($wbExePath) {
        $seenIds['workbuddy'] = $true
        [void]$results.Add([pscustomobject]@{
            id = 'workbuddy'; display_name = 'WorkBuddy'; kind = 'custom'; command = $wbExePath; args = @(); is_custom = $false
        })
    }

    $agyPath = & $findBin @('agy.exe', 'agy-node.cmd', 'agy.cmd')
    if ($agyPath) {
        $seenIds['agy'] = $true
        [void]$results.Add([pscustomobject]@{
            id = 'agy'; display_name = 'AGY'; kind = 'custom'; command = $agyPath; args = @(); is_custom = $false
        })
    }

    foreach ($c in $customArr) {
        if (-not $c) { continue }
        $rawCId = if ($c.PSObject.Properties['id'] -and $c.id) { ([string]$c.id).Trim() } else { '' }
        $cId = Normalize-SafeCliAgentId -RawId $rawCId
        $cCmd = if ($c.PSObject.Properties['command'] -and $c.command) { ([string]$c.command).Trim() } else { '' }
        if (-not $cId -or -not $cCmd -or $seenIds.ContainsKey($cId)) { continue }
        if (-not [IO.File]::Exists($cCmd)) { continue }
        $cDisp = if ($c.PSObject.Properties['display_name'] -and $c.display_name) { ([string]$c.display_name).Trim() } else { $cId }
        $cKind = 'custom'
        $cArgs = @(if ($c.PSObject.Properties['args'] -and $c.args) { $c.args | ForEach-Object { [string]$_ } })
        $seenIds[$cId] = $true
        [void]$results.Add([pscustomobject]@{
            id = $cId; display_name = $cDisp; kind = $cKind; command = $cCmd; args = $cArgs; is_custom = $true
        })
    }

    $finalArr = @($results.ToArray())
    $script:DetectedCliAgentsCache = $finalArr
    $script:DetectedCliAgentsCacheSig = $sig
    return $finalArr
}
Set-Alias -Name Discover-LocalCliAgents -Value Get-DetectedCliAgents

function Add-CustomCliAgent {
    [CmdletBinding()]
    param(
        $Context,
        [string]$CommandPath,
        [string]$DisplayName = '',
        [Alias('Args')][string[]]$AgentArgs = @()
    )
    $cleanPath = if ($CommandPath) { $CommandPath.Trim() } else { '' }
    if (-not $cleanPath -or -not (Test-Path -LiteralPath $cleanPath)) {
        throw "未找到指定的 CLI 可执行文件：$cleanPath"
    }
    $fullPath = [IO.Path]::GetFullPath($cleanPath)
    $baseName = [IO.Path]::GetFileNameWithoutExtension($fullPath)
    $idSlug = Normalize-SafeCliAgentId -RawId $baseName
    if (-not $idSlug) { $idSlug = 'custom-cli' }
    $disp = if ($DisplayName -and $DisplayName.Trim()) { $DisplayName.Trim() } else { $baseName }
    $settings = Read-ConnectionSettings $Context
    $existing = @(if ($settings.PSObject.Properties['custom_cli_agents'] -and $settings.custom_cli_agents) { $settings.custom_cli_agents })
    $filtered = @($existing | Where-Object { $_ -and [string]$_.id -ne $idSlug })
    $newEntry = [pscustomobject]@{
        id = $idSlug
        display_name = $disp
        kind = 'custom'
        command = $fullPath
        args = @($AgentArgs)
    }
    $updatedList = @($filtered) + @($newEntry)
    $settings | Add-Member -NotePropertyName 'custom_cli_agents' -NotePropertyValue $updatedList -Force
    Write-AtomicConnectionText $Context.SettingsPath (ConvertTo-Json -InputObject $settings -Depth 32)
    $agents = @(Get-DetectedCliAgents -ForceRescan -Settings $settings -Context $Context)
    return [pscustomobject]@{
        AddedAgent = $newEntry
        Agents = $agents
        Settings = $settings
    }
}

function Get-CoreEngineConfig {
    param($Context)
    $settings = Read-ConnectionSettings $Context
    $corePort = if (($settings.PSObject.Properties.Name -contains 'core_port') -and [int]$settings.core_port -gt 0) { [int]$settings.core_port } else { 8765 }
    $acpProf = if (($settings.PSObject.Properties.Name -contains 'acp_default_profile') -and [string]$settings.acp_default_profile) { ([string]$settings.acp_default_profile).Trim() } else { 'codex' }
    $browserEn = if ($settings.PSObject.Properties.Name -contains 'browser_enabled') { [bool]$settings.browser_enabled } else { $true }
    $startupMode = if (($settings.PSObject.Properties.Name -contains 'startup_mode') -and [string]$settings.startup_mode -in @('popup','tray','off')) { [string]$settings.startup_mode } else { 'tray' }
    $autoArchiveMode = if (($settings.PSObject.Properties.Name -contains 'auto_archive_completed_mode') -and [string]$settings.auto_archive_completed_mode -in @('immediate','1d','3d','7d','off')) { [string]$settings.auto_archive_completed_mode } else { '3d' }
    $defCarrier = Resolve-RelayBrowserProfile '' $Context
    return [pscustomobject]@{
        CorePort = $corePort
        AcpDefaultProfile = $acpProf
        AcpMaxConcurrentPrompts = (Get-AcpConcurrencyLimit $Context)
        BrowserEnabled = $browserEn
        StartupMode = $startupMode
        AutoArchiveCompletedMode = $autoArchiveMode
        DefaultBrowserProfile = $defCarrier
        Settings = $settings
    }
}

function Set-CoreEngineConfig {
    param(
        $Context,
        [string]$AcpDefaultProfile = '',
        $BrowserEnabled = $null,
        [string]$StartupMode = '',
        [string]$AutoArchiveCompletedMode = '',
        [string]$DefaultBrowserProfile = '',
        [switch]$ApplyStartup
    )
    $settings = Read-ConnectionSettings $Context
    if ($AcpDefaultProfile -and $AcpDefaultProfile.Trim()) {
        $cleanAcp = $AcpDefaultProfile.Trim()
        if ($settings.PSObject.Properties.Name -contains 'acp_default_profile') {
            $settings.acp_default_profile = $cleanAcp
        } else {
            $settings | Add-Member -NotePropertyName 'acp_default_profile' -NotePropertyValue $cleanAcp -Force
        }
    }
    if ($null -ne $BrowserEnabled) {
        $bVal = [bool]$BrowserEnabled
        if ($settings.PSObject.Properties.Name -contains 'browser_enabled') {
            $settings.browser_enabled = $bVal
        } else {
            $settings | Add-Member -NotePropertyName 'browser_enabled' -NotePropertyValue $bVal -Force
        }
    }
    if ($StartupMode -in @('popup','tray','off')) {
        if ($settings.PSObject.Properties.Name -contains 'startup_mode') {
            $settings.startup_mode = $StartupMode
        } else {
            $settings | Add-Member -NotePropertyName 'startup_mode' -NotePropertyValue $StartupMode -Force
        }
    }
    if ($AutoArchiveCompletedMode -in @('immediate','1d','3d','7d','off')) {
        if ($settings.PSObject.Properties.Name -contains 'auto_archive_completed_mode') {
            $settings.auto_archive_completed_mode = $AutoArchiveCompletedMode
        } else {
            $settings | Add-Member -NotePropertyName 'auto_archive_completed_mode' -NotePropertyValue $AutoArchiveCompletedMode -Force
        }
        [void](Invoke-StudioHubAction -Context $Context -Payload @{ action = 'set_global_settings'; auto_archive_completed_mode = $AutoArchiveCompletedMode })
    }
    if ($DefaultBrowserProfile -and $DefaultBrowserProfile.Trim()) {
        $cleanDefProf = $DefaultBrowserProfile.Trim()
        if ($settings.PSObject.Properties.Name -contains 'default_browser_profile') {
            $settings.default_browser_profile = $cleanDefProf
        } else {
            $settings | Add-Member -NotePropertyName 'default_browser_profile' -NotePropertyValue $cleanDefProf -Force
        }
        $script:BrowserProfilesCache = $null
        [void](Invoke-StudioHubAction -Context $Context -Payload @{ action = 'set_global_settings'; default_browser_profile = $cleanDefProf })
    }
    Write-AtomicConnectionText $Context.SettingsPath (ConvertTo-Json -InputObject $settings -Depth 32)

    # Sync to legacy control-panel-settings.json if present
    $cpPath = if ($settings.runtime_root) { Join-Path $settings.runtime_root 'control-panel-settings.json' } else { '' }
    if ($cpPath -and (Test-Path -LiteralPath $cpPath)) {
        try {
            $cpObj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $cpPath)
            if ($AcpDefaultProfile -and $AcpDefaultProfile.Trim()) {
                if ($cpObj.PSObject.Properties.Name -contains 'acp_default_profile') { $cpObj.acp_default_profile = $AcpDefaultProfile.Trim() }
                else { $cpObj | Add-Member -NotePropertyName 'acp_default_profile' -NotePropertyValue $AcpDefaultProfile.Trim() -Force }
            }
            if ($null -ne $BrowserEnabled) {
                if ($cpObj.PSObject.Properties.Name -contains 'browser_enabled') { $cpObj.browser_enabled = [bool]$BrowserEnabled }
                else { $cpObj | Add-Member -NotePropertyName 'browser_enabled' -NotePropertyValue ([bool]$BrowserEnabled) -Force }
            }
            Write-AtomicConnectionText $cpPath (ConvertTo-Json -InputObject $cpObj -Depth 32)
        } catch {}
    }

    # Sync Windows startup registry if not isolated and StartupMode was specified
    if (-not $Context.Isolated -and $StartupMode -in @('popup','tray','off')) {
        try {
            $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
            $exePath = if ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'RelayStudio.exe'))) {
                Join-Path $PSScriptRoot 'RelayStudio.exe'
            } elseif (Test-Path -LiteralPath (Join-Path $Context.ReleaseRoot 'RelayStudio.exe')) {
                Join-Path $Context.ReleaseRoot 'RelayStudio.exe'
            } else {
                Join-Path $PSScriptRoot 'RelayStudio.exe'
            }
            if ($StartupMode -eq 'off') {
                Remove-ItemProperty -Path $runKey -Name 'RelayStudio' -ErrorAction SilentlyContinue
            } elseif ($StartupMode -eq 'tray') {
                Set-ItemProperty -Path $runKey -Name 'RelayStudio' -Value ('"' + $exePath + '" --minimized') -ErrorAction SilentlyContinue
            } elseif ($StartupMode -eq 'popup') {
                Set-ItemProperty -Path $runKey -Name 'RelayStudio' -Value ('"' + $exePath + '"') -ErrorAction SilentlyContinue
            }
        } catch {}
    }
    return (Get-CoreEngineConfig $Context)
}

function Get-RelayStartupMode {
    param($Context)
    return (Get-CoreEngineConfig $Context).StartupMode
}

function Set-RelayStartupMode {
    param($Context, [string]$Mode = 'tray')
    return (Set-CoreEngineConfig -Context $Context -StartupMode $Mode)
}

function Repair-RelayProcessPriority {
    param($Context, $Settings)
    if ($Context.Isolated) { return $false }
    Get-Process -Name 'relaystudio-core','python','node' -ErrorAction SilentlyContinue | ForEach-Object {
        try { if ($_.BasePriority -lt 8) { $_.PriorityClass = 'Normal' } } catch {}
    }
    return $true
}

function Test-ShouldRunUiRefreshTimer {
    param(
        [bool]$IsVisible = $true,
        $WindowState = 'Normal',
        [bool]$IsActive = $false,
        [bool]$Busy = $false
    )
    if ($Busy) { return $false }
    if (-not $IsVisible) { return $false }
    if ([string]$WindowState -eq 'Minimized') { return $false }
    return $true
}


$script:DarkThemeColorMap = @{
    '#F3F4F6'   = '#111114'
    '#F4F4F6'   = '#111114'
    '#FFFFFF'   = '#18181B'
    'WHITE'     = '#18181B'
    '#FAFAFA'   = '#202025'
    '#F8FAFC'   = '#202025'
    '#FCFCFD'   = '#202025'
    '#F4F4F5'   = '#27272A'
    '#EFEFF1'   = '#27272A'
    '#EEF2F6'   = '#27272A'
    '#E4E4E7'   = '#2E2E34'
    '#E2E8F0'   = '#2E2E34'
    '#F1F1F4'   = '#25252B'
    '#D4D4D8'   = '#3F3F46'
    '#CBD5E1'   = '#3F3F46'
    '#18181B'   = '#F4F4F5'
    '#09090B'   = '#F4F4F5'
    '#3F3F46'   = '#D4D4D8'
    '#475569'   = '#D4D4D8'
    '#505D70'   = '#D4D4D8'
    '#52525B'   = '#A1A1AA'
    '#71717A'   = '#9CA3AF'
    '#A1A1AA'   = '#71717A'
    # Dedicated semantic tokens: #FEFEFF (BadgeForegroundWhite: always-white ink on solid blue/dark badges)
    # and #18181F (BadgeSurfaceDark: dark pill/badge fill that stays dark #27272A in Dark Mode instead of inverting to light text)
    '#FEFEFF'              = '#FFFFFF'
    'BADGEFOREGROUNDWHITE' = '#FFFFFF'
    '#18181F'              = '#27272A'
    'BADGESURFACEDARK'     = '#27272A'
    '#27272A'   = '#3F3F46'
    '#EFF6FF'   = '#172554'
    '#EFF4FC'   = '#172554'
    '#DBEAFE'   = '#1E3A8A'
    '#BFDBFE'   = '#1E3A8A'
    '#93C5FD'   = '#2563EB'
    '#1E3A8A'   = '#93C5FD'
    '#1E40AF'   = '#93C5FD'
    '#1D4ED8'   = '#60A5FA'
    '#234975'   = '#93C5FD'
    '#2563EB'   = '#2563EB'
    '#3B82F6'   = '#3B82F6'
    '#60A5FA'   = '#60A5FA'
    '#DCFCE7'   = '#052E16'
    '#F0FDF4'   = '#052E16'
    '#BBF7D0'   = '#14532D'
    '#86EFAC'   = '#166534'
    '#166534'   = '#4ADE80'
    '#15803D'   = '#4ADE80'
    '#14532D'   = '#86EFAC'
    '#16A34A'   = '#22C55E'
    '#22C55E'   = '#22C55E'
    '#FEF2F2'   = '#3B1219'
    '#FEE2E2'   = '#3B1219'
    '#FDEDE9'   = '#3B1219'
    '#FECACA'   = '#7F1D1D'
    '#991B1B'   = '#FCA5A5'
    '#B91C1C'   = '#FCA5A5'
    '#B42318'   = '#F87171'
    '#8A241C'   = '#FCA5A5'
    '#DC2626'   = '#F87171'
    '#EF4444'   = '#EF4444'
    '#FFFBEB'   = '#3B2106'
    '#FEF3C7'   = '#3B2106'
    '#FDE68A'   = '#78350F'
    '#92400E'   = '#FCD34D'
    '#9A3412'   = '#FCD34D'
    '#B45309'   = '#B45309'
    '#D97706'   = '#D97706'
    '#F59E0B'   = '#F59E0B'
    '#2871717A' = '#44A1A1AA'
    '#6671717A' = '#88A1A1AA'
    '#6618181B' = '#99050507'
    '#9918181B' = '#B8050507'
    '#E618181B' = '#E627272A'
}

$script:LightThemeColorMap = @{
    'WHITE'                = '#FFFFFF'
    '#FEFEFF'              = '#FFFFFF'
    'BADGEFOREGROUNDWHITE' = '#FFFFFF'
    '#18181F'              = '#18181B'
    'BADGESURFACEDARK'     = '#18181B'
}

function Resolve-NormalizedThemeMode {
    param([string]$ThemeMode = 'system')
    $norm = ([string]$ThemeMode).Trim().ToLowerInvariant()
    if ($norm -in @('system', 'light', 'dark')) {
        return $norm
    }
    return 'system'
}

$script:cachedSystemThemeDark = $false
$script:cachedSystemThemePref = ''
$script:cachedSystemThemeAtUtc = $null

function Get-SystemThemePreference {
    param(
        [Nullable[int]]$RegistryValue = $null,
        [scriptblock]$RegistryProbe = $null,
        [switch]$ResetCache
    )
    if ($ResetCache) {
        $script:cachedSystemThemeDark = $false
        $script:cachedSystemThemePref = ''
        $script:cachedSystemThemeAtUtc = $null
    }
    if ($null -ne $RegistryValue) {
        return $(if ([int]$RegistryValue -eq 0) { 'dark' } else { 'light' })
    }
    $nowUtc = [DateTime]::UtcNow
    if ($script:cachedSystemThemePref -and $null -ne $script:cachedSystemThemeAtUtc -and (($nowUtc - $script:cachedSystemThemeAtUtc).TotalSeconds -lt 10.0)) {
        return $script:cachedSystemThemePref
    }
    $resolvedPref = 'light'
    try {
        if ($null -ne $RegistryProbe) {
            $probeVal = & $RegistryProbe
            if ($null -ne $probeVal) {
                $resolvedPref = $(if ([int]$probeVal -eq 0) { 'dark' } else { 'light' })
            }
        } else {
            $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
            if (Test-Path -LiteralPath $regPath) {
                $prop = Get-ItemProperty -LiteralPath $regPath -Name 'AppsUseLightTheme' -ErrorAction SilentlyContinue
                if ($null -ne $prop -and $prop.PSObject.Properties.Name -contains 'AppsUseLightTheme') {
                    $resolvedPref = $(if ([int]$prop.AppsUseLightTheme -eq 0) { 'dark' } else { 'light' })
                }
            }
        }
    } catch {}
    $script:cachedSystemThemePref = $resolvedPref
    $script:cachedSystemThemeDark = ($resolvedPref -eq 'dark')
    $script:cachedSystemThemeAtUtc = $nowUtc
    return $resolvedPref
}

function Resolve-EffectiveTheme {
    param(
        [string]$ThemeMode = 'system',
        [string]$SystemTheme = ''
    )
    $norm = Resolve-NormalizedThemeMode $ThemeMode
    if ($norm -eq 'dark') { return 'dark' }
    if ($norm -eq 'light') { return 'light' }
    $sys = ([string]$SystemTheme).Trim().ToLowerInvariant()
    if ($sys -in @('light', 'dark')) {
        return $sys
    }
    return (Get-SystemThemePreference)
}

function Step-QuickThemeToggle {
    param(
        [string]$CurrentThemeMode = 'system',
        [string]$EffectiveTheme = 'light',
        [string]$Action = 'invert'
    )
    $act = ([string]$Action).Trim().ToLowerInvariant()
    if ($act -in @('system', 'light', 'dark')) {
        return $act
    }
    $eff = ([string]$EffectiveTheme).Trim().ToLowerInvariant()
    if ($eff -notin @('light', 'dark')) {
        $eff = Resolve-EffectiveTheme -ThemeMode $CurrentThemeMode
    }
    return $(if ($eff -eq 'dark') { 'light' } else { 'dark' })
}

function Resolve-ThemeColorHex {
    param(
        [string]$Hex,
        [string]$Theme = 'light'
    )
    if (-not $Hex) { return 'Transparent' }
    $trimmed = $Hex.Trim()
    $upper = $trimmed.ToUpperInvariant()
    if ($upper -eq 'TRANSPARENT') { return 'Transparent' }
    $isDark = (([string]$Theme).Trim().ToLowerInvariant() -eq 'dark')
    if ($isDark) {
        if ($script:DarkThemeColorMap.ContainsKey($upper)) {
            return $script:DarkThemeColorMap[$upper]
        }
        return $trimmed
    } else {
        if ($script:LightThemeColorMap.ContainsKey($upper)) {
            return $script:LightThemeColorMap[$upper]
        }
        return $trimmed
    }
}


function ConvertTo-PublicMcpUrl {
    param([string]$Url)
    $uri = $null
    if (-not [Uri]::TryCreate($Url.Trim(), [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
        throw '固定域名必须是 HTTPS 网址，且不能包含凭证、查询参数或片段。'
    }
    if ($uri.AbsolutePath -notin @('/','/mcp','/mcp/')) { throw '请输入域名或 /mcp 挂载网址。' }
    return $uri.GetLeftPart([UriPartial]::Authority) + '/mcp'
}

$script:PublicMcpTunnelLogCache = @{}
$script:PublicMcpTunnelJsonCache = @{}
$script:PublicMcpEdgeProbeOverride = $null
$script:PublicDohIpCache = @{}
$script:PublicMcpTunnelLogCacheStats = [pscustomobject]@{
    Hits = 0
    Misses = 0
    LastBytesRead = 0
}

function Set-PublicMcpEdgeProbeOverride {
    param([scriptblock]$Probe = $null)
    $script:PublicMcpEdgeProbeOverride = $Probe
}

function Clear-PublicDohIpCache {
    $script:PublicDohIpCache = @{}
}

function Clear-PublicMcpTunnelLogCache {
    $script:PublicMcpTunnelLogCache = @{}
    $script:PublicMcpTunnelJsonCache = @{}
    if ($null -ne $script:PublicTunnelItemRtCache) {
        $script:PublicTunnelItemRtCache = @{}
    }
    $script:PublicMcpTunnelLogCacheStats = [pscustomobject]@{
        Hits = 0
        Misses = 0
        LastBytesRead = 0
    }
}

function Get-PublicMcpTunnelLogCacheStats {
    return [pscustomobject]@{
        Hits = [int]$script:PublicMcpTunnelLogCacheStats.Hits
        Misses = [int]$script:PublicMcpTunnelLogCacheStats.Misses
        LastBytesRead = [int]$script:PublicMcpTunnelLogCacheStats.LastBytesRead
        Entries = $script:PublicMcpTunnelLogCache.Count
    }
}

$script:PublicMcpDohDisableForTest = $false
$script:PublicMcpSystemDnsOverride = $null
$script:TailscaleClientPathOverride = $null
$script:TailscaleControlPlaneIpsOverride = $null

function Set-PublicMcpDnsTestOverrides {
    param(
        [bool]$DisableDoh = $false,
        [scriptblock]$SystemDnsOverride = $null
    )
    $script:PublicMcpDohDisableForTest = $DisableDoh
    $script:PublicMcpSystemDnsOverride = $SystemDnsOverride
    Clear-PublicDohIpCache
}

function Set-TailscaleTestOverrides {
    param(
        $ClientPathOverride = $null,
        $ControlPlaneIpsOverride = $null
    )
    $script:TailscaleClientPathOverride = $ClientPathOverride
    $script:TailscaleControlPlaneIpsOverride = $ControlPlaneIpsOverride
}

function Resolve-CloudflaredClientPath {
    param(
        [string]$ClientPath = '',
        $Context = $null,
        [switch]$SkipScriptRootFallback
    )
    if ($ClientPath -and (Test-Path -LiteralPath $ClientPath)) {
        return $ClientPath
    }
    if ($Context -and $Context.PSObject.Properties['ReleaseRoot'] -and $Context.ReleaseRoot) {
        $relBin = Join-Path ([string]$Context.ReleaseRoot) 'bin\cloudflared.exe'
        if (Test-Path -LiteralPath $relBin) {
            return $relBin
        }
    }
    if ((-not $SkipScriptRootFallback) -and $PSScriptRoot) {
        $localBin = Join-Path $PSScriptRoot 'bin\cloudflared.exe'
        if (Test-Path -LiteralPath $localBin) {
            return $localBin
        }
    }
    $cmd = Get-Command cloudflared.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }
    foreach ($folder in @(${env:ProgramFiles}, ${env:ProgramFiles(x86)})) {
        if ($folder) {
            $cand = Join-Path $folder 'cloudflared\cloudflared.exe'
            if (Test-Path -LiteralPath $cand) {
                return $cand
            }
        }
    }
    if ($env:LOCALAPPDATA) {
        foreach ($wgRel in @(
            'Microsoft\WinGet\Packages\*cloudflared*\cloudflared.exe',
            'Microsoft\WinGet\Packages\*cloudflared*\*\cloudflared.exe'
        )) {
            $wgFullPat = Join-Path $env:LOCALAPPDATA $wgRel
            $wgFound = Get-ChildItem -Path $wgFullPat -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
            if ($wgFound -and (Test-Path -LiteralPath $wgFound.FullName)) {
                return $wgFound.FullName
            }
        }
    }
    return ''
}

function Resolve-TailscaleClientPath {
    param([string]$TailscalePath = '', $Context = $null)
    if ($TailscalePath -and (Test-Path -LiteralPath $TailscalePath)) {
        return $TailscalePath
    }
    if ($null -ne $script:TailscaleClientPathOverride) {
        $ov = ([string]$script:TailscaleClientPathOverride).Trim()
        if ($ov -and (Test-Path -LiteralPath $ov)) { return $ov }
        return ''
    }
    if ($Context -and ($Context.Isolated -or ([string]$Context.DataRoot -match 'connection-test-'))) {
        return ''
    }
    $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }
    foreach ($folder in @(${env:ProgramFiles}, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if ($folder) {
            $candidate = Join-Path $folder 'Tailscale\tailscale.exe'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }
    return ''
}

function Get-TailscaleFunnelSelfUrl {
    param([string]$TailscalePath = '', $Context = $null)
    $tsExe = Resolve-TailscaleClientPath -TailscalePath $TailscalePath -Context $Context
    if (-not $tsExe) { return '' }
    try {
        $stRes = Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('status', '--json') -TimeoutMs 2500
        if (-not $stRes.StdOut -or -not $stRes.StdOut.Trim()) { return '' }
        $statusObj = ConvertFrom-JsonCompat -Json $stRes.StdOut.Trim()
        $backendState = if ($statusObj -and $statusObj.PSObject.Properties['BackendState']) { [string]$statusObj.BackendState } else { '' }
        if ($backendState -eq 'Running' -and $statusObj.PSObject.Properties['Self'] -and $statusObj.Self -and $statusObj.Self.PSObject.Properties['DNSName'] -and $statusObj.Self.DNSName) {
            $dnsName = ([string]$statusObj.Self.DNSName).Trim().TrimEnd('.')
            if ($dnsName) {
                return (ConvertTo-PublicMcpUrl "https://$dnsName/")
            }
        }
    } catch { }
    return ''
}

function Get-PublicMcpTunnelModeLabel {
    param([string]$Mode = '')
    switch ($Mode.Trim().ToLowerInvariant()) {
        'tailscale'         { return 'Tailscale 固定域名' }
        'cloudflared_named' { return 'Cloudflare 固定域名' }
        'cloudflared_quick' { return 'Cloudflare 临时隧道' }
        'cloudflared'       { return 'Cloudflare 隧道' }
        'external_fixed'    { return '固定域名隧道' }
        default             { return '公网隧道' }
    }
}

function Test-IsPublicRoutableIpv4 {
    param([string]$IpString)
    if (-not $IpString) { return $false }
    $addr = $null
    if (-not [Net.IPAddress]::TryParse($IpString.Trim(), [ref]$addr)) { return $false }
    if ($addr.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { return $false }
    $b = $addr.GetAddressBytes()
    if ($b.Length -ne 4) { return $false }
    $b0 = [int]$b[0]
    $b1 = [int]$b[1]
    if ($b0 -eq 0 -or $b0 -eq 127 -or $b0 -eq 10 -or $b0 -ge 224) { return $false }
    if ($b0 -eq 192 -and $b1 -eq 168) { return $false }
    if ($b0 -eq 172 -and $b1 -ge 16 -and $b1 -le 31) { return $false }
    if ($b0 -eq 100 -and $b1 -ge 64 -and $b1 -le 127) { return $false }
    if ($b0 -eq 198 -and ($b1 -eq 18 -or $b1 -eq 19)) { return $false }
    if ($b0 -eq 169 -and $b1 -eq 254) { return $false }
    return $true
}

function Resolve-PublicMcpDohIpv4List {
    param(
        [string]$HostName,
        $Context = $null,
        [int]$TimeoutMs = 1200,
        [DateTime]$DeadlineUtc = [DateTime]::MinValue
    )
    if (-not $HostName) { return @() }
    if ($DeadlineUtc -eq [DateTime]::MinValue) { $DeadlineUtc = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs) }
    $cleanHost = $HostName.Trim().TrimEnd('.').ToLowerInvariant()
    $parsedLiteral = $null
    if ([Net.IPAddress]::TryParse($cleanHost, [ref]$parsedLiteral)) {
        if (Test-IsPublicRoutableIpv4 $cleanHost) { return @($cleanHost) }
        return @()
    }
    if ($script:PublicDohIpCache.ContainsKey($cleanHost)) {
        $cached = $script:PublicDohIpCache[$cleanHost]
        if ($cached -and ([DateTime]::UtcNow - $cached.CachedAtUtc).TotalSeconds -lt 300 -and @($cached.Ips).Count -gt 0) {
            return @($cached.Ips)
        }
    }
    try {
        [void](Enable-Tls12)
    } catch { }
    if (-not $script:PublicMcpDohDisableForTest) {
        $proxyRes = Resolve-EffectiveOutboundProxyEnv -Context $Context
        $proxyCandidates = if ($proxyRes -and $proxyRes.ProxyUrl) { @([string]$proxyRes.ProxyUrl, '') } else { @('') }
        $escapedHost = [Uri]::EscapeDataString($cleanHost)
        $dohEndpoints = @(
            "https://dns.alidns.com/resolve?name=$escapedHost&type=A",
            "https://dns.google/resolve?name=$escapedHost&type=A",
            "https://cloudflare-dns.com/dns-query?name=$escapedHost&type=A"
        )
        foreach ($dohUrl in $dohEndpoints) {
            foreach ($pUrl in $proxyCandidates) {
                $resp = $null
                $req = $null
                $left = [int]($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds
                if ($left -le 0) { return @() }
                try {
                    $req = [Net.HttpWebRequest]::Create($dohUrl)
                    $req.Method = 'GET'
                    $req.Accept = 'application/dns-json'
                    $req.Timeout = [Math]::Min($TimeoutMs,$left)
                    $req.ReadWriteTimeout = [Math]::Min($TimeoutMs,$left)
                    if ($pUrl) {
                        $req.Proxy = New-Object System.Net.WebProxy($pUrl)
                    } else {
                        $req.Proxy = $null
                    }
                    $requestTask = $req.BeginGetResponse($null,$null)
                    try {
                        if (-not $requestTask.AsyncWaitHandle.WaitOne([Math]::Min($TimeoutMs,$left))) { $req.Abort(); continue }
                        $resp = $req.EndGetResponse($requestTask)
                    } finally { $requestTask.AsyncWaitHandle.Close() }
                    $stream = $resp.GetResponseStream()
                    $bodyBuffer = New-Object byte[] 16384
                    $bodyCount = 0
                    try {
                        while ($bodyCount -lt $bodyBuffer.Length) {
                            $left = [int]($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds
                            if ($left -le 0) { throw 'dns_deadline' }
                            $readTask = $stream.ReadAsync($bodyBuffer,$bodyCount,$bodyBuffer.Length-$bodyCount)
                            if (-not $readTask.Wait([Math]::Min($TimeoutMs,$left))) { throw 'dns_deadline' }
                            if ($readTask.Result -le 0) { break }
                            $bodyCount += $readTask.Result
                            if ($resp.ContentLength -ge 0 -and $bodyCount -ge $resp.ContentLength) { break }
                        }
                        $body = [Text.Encoding]::UTF8.GetString($bodyBuffer,0,$bodyCount)
                    } finally { $stream.Dispose() }
                    if ($body) {
                        $json = ConvertFrom-JsonCompat -Json $body
                        if ($json -and $json.PSObject.Properties['Answer'] -and $json.Answer) {
                            $validIps = New-Object 'System.Collections.Generic.List[string]'
                            foreach ($ans in @($json.Answer)) {
                                if ($ans -and $ans.PSObject.Properties['type'] -and [int]$ans.type -eq 1 -and $ans.PSObject.Properties['data'] -and $ans.data) {
                                    $candIp = ([string]$ans.data).Trim()
                                    if ((Test-IsPublicRoutableIpv4 $candIp) -and (-not $validIps.Contains($candIp))) {
                                        [void]$validIps.Add($candIp)
                                    }
                                }
                            }
                            if ($validIps.Count -gt 0) {
                                $resolvedArr = @($validIps.ToArray())
                                $script:PublicDohIpCache[$cleanHost] = @{
                                    CachedAtUtc = [DateTime]::UtcNow
                                    Ips         = $resolvedArr
                                }
                                return $resolvedArr
                            }
                        }
                    }
                } catch {
                } finally {
                    if ($resp) { try { $resp.Dispose() } catch { } }
                    if ($req) { try { $req.Abort() } catch { } }
                }
            }
        }
    }

    # Fall back to OS DNS filtered through Test-IsPublicRoutableIpv4 (rejects 198.18/15 Fake-IP, 100.64/10 CGNAT, loopback, RFC1918)
    try {
        $rawSysIps = @()
        if ($script:PublicMcpSystemDnsOverride -is [scriptblock]) {
            $rawSysIps = @(& $script:PublicMcpSystemDnsOverride $cleanHost | ForEach-Object { [string]$_ })
        } else {
            $dnsTask = [System.Net.Dns]::GetHostAddressesAsync($cleanHost)
            $remainingDns = [int]($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds
            if ($remainingDns -gt 0 -and $dnsTask.Wait([Math]::Min($TimeoutMs,$remainingDns))) {
                foreach ($addr in @($dnsTask.Result)) {
                    if ($null -ne $addr -and $addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                        $rawSysIps += $addr.IPAddressToString
                    }
                }
            }
        }
        $sysValid = New-Object 'System.Collections.Generic.List[string]'
        foreach ($candSysIp in $rawSysIps) {
            $trimmedSysIp = ([string]$candSysIp).Trim()
            if ((Test-IsPublicRoutableIpv4 $trimmedSysIp) -and (-not $sysValid.Contains($trimmedSysIp))) {
                [void]$sysValid.Add($trimmedSysIp)
            }
        }
        if ($sysValid.Count -gt 0) {
            $resolvedSysArr = @($sysValid.ToArray())
            $script:PublicDohIpCache[$cleanHost] = @{
                CachedAtUtc = [DateTime]::UtcNow
                Ips         = $resolvedSysArr
            }
            return $resolvedSysArr
        }
    } catch { }
    return @()
}

function Test-PublicMcpEdgeHealth {
    param([string]$Url, $Context = $null, [int]$TimeoutMs = 11000, [int]$SlowThresholdMs = 5000)
    if ($Context -and $Context.DataRoot -and $Url) {
        return (Invoke-PublicTunnelSharedProbe -Context $Context -Url $Url -TimeoutMs $TimeoutMs -SlowThresholdMs $SlowThresholdMs -Force)
    }
    Invoke-PublicTunnelEdgeProbe -Url $Url -Context $Context -TimeoutMs $TimeoutMs -SlowThresholdMs $SlowThresholdMs
}

function Test-PublicMcpUrlFastReachable {
    param(
        [string]$Url,
        $Context = $null,
        [int]$TimeoutMs = 8000
    )
    if (-not $Url) { return $false }
    return [bool](Test-PublicMcpEdgeHealth -Url $Url -Context $Context -TimeoutMs $TimeoutMs).Reachable
}

function Get-PublicMcpTunnelState {
    param($Context)
    $path = Join-Path $Context.DataRoot 'public-mcp-tunnel.json'
    $result = [pscustomobject]@{
        Running           = $false
        Url               = ''
        ProcessId         = 0
        StartedAt         = ''
        Status            = '未启动'
        Mode              = ''
        ModeLabel         = ''
        ProfileId         = ''
        FallbackFrom      = ''
        HealthPhase       = 'Offline'
        PublicRttMs       = 0
        VerifiedIngressIp = ''
        LastCheckedUtc    = ''
    }
    $stateSig = Get-FileStatToken $path
    if ($stateSig -ne '0:0:0') {
        try {
            $jsonCached = if ($script:PublicMcpTunnelJsonCache.ContainsKey($path)) { $script:PublicMcpTunnelJsonCache[$path] } else { $null }
            $saved = if ($jsonCached -and $jsonCached.Sig -eq $stateSig -and $null -ne $jsonCached.Saved) {
                $jsonCached.Saved
            } else {
                $parsedSaved = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
                $script:PublicMcpTunnelJsonCache[$path] = @{ Sig = $stateSig; Saved = $parsedSaved }
                $parsedSaved
            }
            $rawMode = if ($saved.PSObject.Properties['Mode'] -and $saved.Mode) { [string]$saved.Mode } else { 'cloudflared' }
            $mode = if ($rawMode -eq 'cloudflared') {
                if ($saved.PSObject.Properties['FixedUrl'] -and $saved.FixedUrl) { 'cloudflared_named' } else { 'cloudflared_quick' }
            } else { $rawMode }
            $modeLabel = Get-PublicMcpTunnelModeLabel $mode
            $profId = if ($saved.PSObject.Properties['ProfileId'] -and $saved.ProfileId) { [string]$saved.ProfileId } else { '' }
            $fbFrom = if ($saved.PSObject.Properties['FallbackFrom'] -and $saved.FallbackFrom) { [string]$saved.FallbackFrom } else { '' }
            $savedRttMs = if ($saved.PSObject.Properties['PublicRttMs'] -and $null -ne $saved.PublicRttMs) { [int]$saved.PublicRttMs } else { 0 }
            $savedIngressIp = if ($saved.PSObject.Properties['VerifiedIngressIp'] -and $saved.VerifiedIngressIp) { [string]$saved.VerifiedIngressIp } else { '' }
            $savedLastChecked = if ($saved.PSObject.Properties['LastCheckedUtc'] -and $saved.LastCheckedUtc) { ConvertTo-IsoDateText $saved.LastCheckedUtc } else { '' }
            if ($mode -in @('tailscale', 'external_fixed')) {
                $fixedUrl = if ($saved.PSObject.Properties['FixedUrl'] -and $saved.FixedUrl) {
                    [string]$saved.FixedUrl
                } elseif ($saved.PSObject.Properties['Url'] -and $saved.Url) {
                    [string]$saved.Url
                } else { '' }
                if (-not $fixedUrl) { return $result }
                $cacheKey = "$($Context.DataRoot)|mode=$mode|$fixedUrl|$profId"
                $cachedEntry = if ($script:PublicMcpTunnelLogCache.ContainsKey($cacheKey)) { $script:PublicMcpTunnelLogCache[$cacheKey] } else { $null }
                if ($cachedEntry -and $cachedEntry.LogSignature -eq $stateSig) {
                    $script:PublicMcpTunnelLogCacheStats.Hits++
                    return [pscustomobject]@{
                        Running           = [bool]$cachedEntry.Running
                        Url               = [string]$cachedEntry.Url
                        ProcessId         = [int]$cachedEntry.ProcessId
                        StartedAt         = $saved.StartTicks
                        Status            = [string]$cachedEntry.Status
                        Mode              = $mode
                        ModeLabel         = $modeLabel
                        ProfileId         = $profId
                        FallbackFrom      = $fbFrom
                        HealthPhase       = [string]$cachedEntry.HealthPhase
                        PublicRttMs       = [int]$cachedEntry.PublicRttMs
                        VerifiedIngressIp = [string]$cachedEntry.VerifiedIngressIp
                        LastCheckedUtc    = [string]$cachedEntry.LastCheckedUtc
                    }
                }
                $script:PublicMcpTunnelLogCacheStats.Misses++
                $script:PublicMcpTunnelLogCacheStats.LastBytesRead = 0
                $isSavedRunning = if ($saved.PSObject.Properties['Running'] -and $null -ne $saved.Running) { [bool]$saved.Running } else { $true }
                $savedHealthPhase = if ($saved.PSObject.Properties['HealthPhase'] -and $saved.HealthPhase) {
                    [string]$saved.HealthPhase
                } elseif ($isSavedRunning) {
                    'Online'
                } else {
                    'Offline'
                }
                $savedStatus = if ($saved.PSObject.Properties['Status'] -and $saved.Status) {
                    [string]$saved.Status
                } elseif ($savedHealthPhase -eq 'Degraded') {
                    '偏慢'
                } elseif ($isSavedRunning) {
                    '在线'
                } else {
                    '离线'
                }
                $script:PublicMcpTunnelLogCache[$cacheKey] = @{
                    LogSignature      = $stateSig
                    DiscoveredUrl     = $fixedUrl
                    DiscoveredReady   = $isSavedRunning
                    Running           = $isSavedRunning
                    Url               = $fixedUrl
                    ProcessId         = -1
                    Status            = $savedStatus
                    HealthPhase       = $savedHealthPhase
                    PublicRttMs       = $savedRttMs
                    VerifiedIngressIp = $savedIngressIp
                    LastCheckedUtc    = $savedLastChecked
                }
                return [pscustomobject]@{
                    Running           = $isSavedRunning
                    Url               = $fixedUrl
                    ProcessId         = -1
                    StartedAt         = $saved.StartTicks
                    Status            = $savedStatus
                    Mode              = $mode
                    ModeLabel         = $modeLabel
                    ProfileId         = $profId
                    FallbackFrom      = $fbFrom
                    HealthPhase       = $savedHealthPhase
                    PublicRttMs       = $savedRttMs
                    VerifiedIngressIp = $savedIngressIp
                    LastCheckedUtc    = $savedLastChecked
                }
            }
            $proc = Get-Process -Id $saved.ProcessId -ErrorAction Stop
            if ($saved.PSObject.Properties['StartTicks'] -and [long]$saved.StartTicks -gt 0 -and $proc.StartTime.ToUniversalTime().Ticks -ne [long]$saved.StartTicks) { return $result }
            $result.ProcessId = $proc.Id
            $result.StartedAt = $saved.StartTicks
            $result.Status = '连接中'
            $result.Mode = $mode
            $result.ModeLabel = $modeLabel
            $result.ProfileId = $profId
            $result.FallbackFrom = $fbFrom
            $result.PublicRttMs = $savedRttMs
            $result.VerifiedIngressIp = $savedIngressIp
            $result.LastCheckedUtc = $savedLastChecked
            $logPath = Join-Path $Context.DataRoot 'public-mcp-tunnel.log'
            $logSig = Get-FileStatToken $logPath
            $combinedLogSig = "$logSig|$stateSig"
            $cacheKey = "$($Context.DataRoot)|$($proc.Id)|$($saved.StartTicks)|$([string]$saved.FixedUrl)|$profId"
            $cachedEntry = if ($script:PublicMcpTunnelLogCache.ContainsKey($cacheKey)) { $script:PublicMcpTunnelLogCache[$cacheKey] } else { $null }
            if ($cachedEntry -and $cachedEntry.LogSignature -eq $combinedLogSig) {
                $script:PublicMcpTunnelLogCacheStats.Hits++
                return [pscustomobject]@{
                    Running           = [bool]$cachedEntry.Running
                    Url               = [string]$cachedEntry.Url
                    ProcessId         = [int]$proc.Id
                    StartedAt         = $saved.StartTicks
                    Status            = [string]$cachedEntry.Status
                    Mode              = $mode
                    ModeLabel         = $modeLabel
                    ProfileId         = $profId
                    FallbackFrom      = $fbFrom
                    HealthPhase       = [string]$cachedEntry.HealthPhase
                    PublicRttMs       = [int]$cachedEntry.PublicRttMs
                    VerifiedIngressIp = [string]$cachedEntry.VerifiedIngressIp
                    LastCheckedUtc    = [string]$cachedEntry.LastCheckedUtc
                }
            }
            $script:PublicMcpTunnelLogCacheStats.Misses++
            $url = if ($saved.PSObject.Properties['FixedUrl'] -and $saved.FixedUrl) { [string]$saved.FixedUrl } elseif ($cachedEntry -and $cachedEntry.DiscoveredUrl) { [string]$cachedEntry.DiscoveredUrl } else { '' }
            $hadReadyBefore = [bool]($cachedEntry -and $cachedEntry.DiscoveredReady)
            $log = ''
            $bytesRead = 0
            if ($logSig -ne '0:0:0') {
                # cloudflared holds this file open for writes; allow that writer and log rotation.
                $fullLogPath = Resolve-FullPath $logPath
                $logStream = [IO.File]::Open($fullLogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
                try {
                    $fileLen = $logStream.Length
                    if ($fileLen -gt 8192) {
                        [void]$logStream.Seek(-8192, [IO.SeekOrigin]::End)
                        $buf = New-Object byte[] 8192
                        $bytesRead = $logStream.Read($buf, 0, 8192)
                        $log = [Text.Encoding]::UTF8.GetString($buf, 0, $bytesRead)
                        if (-not $url -and $log -match 'https://[a-zA-Z0-9-]+\.trycloudflare\.com') {
                            $url = ConvertTo-PublicMcpUrl $Matches[0]
                        }
                        if (-not $url) {
                            [void]$logStream.Seek(0, [IO.SeekOrigin]::Begin)
                            $headLen = [Math]::Min(4096, [int]$fileLen)
                            $headBuf = New-Object byte[] $headLen
                            $headRead = $logStream.Read($headBuf, 0, $headLen)
                            $headText = [Text.Encoding]::UTF8.GetString($headBuf, 0, $headRead)
                            if ($headText -match 'https://[a-zA-Z0-9-]+\.trycloudflare\.com') {
                                $url = ConvertTo-PublicMcpUrl $Matches[0]
                            }
                            if ($headText -match 'Registered tunnel connection') {
                                $hadReadyBefore = $true
                            }
                        }
                    } else {
                        $bytesRead = [int]$fileLen
                        $logReader = [IO.StreamReader]::new($logStream, [Text.Encoding]::UTF8, $true)
                        try { $log = $logReader.ReadToEnd() }
                        finally { $logReader.Dispose() }
                    }
                } finally { $logStream.Dispose() }
            }
            $script:PublicMcpTunnelLogCacheStats.LastBytesRead = $bytesRead
            if (-not $url -and $log -match 'https://[a-zA-Z0-9-]+\.trycloudflare\.com') { $url = ConvertTo-PublicMcpUrl $Matches[0] }
            $isReadyNow = ($hadReadyBefore -or ($log -match 'Registered tunnel connection')) -and [bool]$url
            if ($isReadyNow) {
                $cfPhase = if ($saved.PSObject.Properties['HealthPhase'] -and $saved.HealthPhase -eq 'Degraded') { 'Degraded' } else { 'Online' }
                $cfStatus = if ($cfPhase -eq 'Degraded') { '偏慢' } elseif ($saved.PSObject.Properties['Status'] -and $saved.Status -in @('在线', '偏慢')) { [string]$saved.Status } else { '在线' }
                $result.Running = $true
                $result.Url = $url
                $result.HealthPhase = $cfPhase
                $result.Status = $cfStatus
            } else {
                $result.HealthPhase = if ($saved.PSObject.Properties['HealthPhase'] -and $saved.HealthPhase -in @('Connecting', 'Offline')) { [string]$saved.HealthPhase } else { 'Connecting' }
            }
            $script:PublicMcpTunnelLogCache[$cacheKey] = @{
                LogSignature      = $combinedLogSig
                DiscoveredUrl     = $url
                DiscoveredReady   = $isReadyNow
                Running           = [bool]$result.Running
                Url               = [string]$result.Url
                Status            = [string]$result.Status
                HealthPhase       = [string]$result.HealthPhase
                PublicRttMs       = [int]$result.PublicRttMs
                VerifiedIngressIp = [string]$result.VerifiedIngressIp
                LastCheckedUtc    = [string]$result.LastCheckedUtc
            }
        } catch { }
    }
    return $result
}

function Start-PublicMcpTunnel {
    param(
        $Context,
        [string]$FixedDomain = '',
        [string]$Token = '',
        [string]$ClientPath = '',
        [string]$TailscalePath = '',
        [int]$Port = 8766,
        [string]$ProfileId = '',
        [switch]$PreferTailscale,
        [switch]$ForceReconnect
    )
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $lockPath = Join-Path $Context.DataRoot 'public-mcp-tunnel.lock'
    $lock = $null
    $lifecycleLock = $null
    try {
        $lifecycleLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnel-lifecycle.lock')
        Assert-LegacyPublicTunnelOwnership -Context $Context -Stopping
        Assert-LegacyPublicTunnelOwnership -Context $Context -Url $FixedDomain -Token $Token
        $deadline = [DateTime]::UtcNow.AddSeconds(5)
        while (-not $lock) {
            try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
            catch { if ([DateTime]::UtcNow -gt $deadline) { throw '公网隧道正在操作，请稍后重试。' }; Start-Sleep -Milliseconds 50 }
        }
        $isIsolatedCtx = [bool]($Context -and ($Context.Isolated -or ([string]$Context.DataRoot -match 'connection-test-')))
        $hasEdgeOverride = ($script:PublicMcpEdgeProbeOverride -is [scriptblock])
        $fixedUrl = if ($FixedDomain.Trim()) { ConvertTo-PublicMcpUrl $FixedDomain } else { '' }
        $cleanToken = $Token.Trim()
        $state = Get-PublicMcpTunnelState $Context
        if (-not $ForceReconnect -and $state.ProcessId -and $state.Running -and (-not $ProfileId -or $state.ProfileId -eq $ProfileId) -and (-not $fixedUrl -or $state.Url -eq $fixedUrl)) {
            $canShortCircuit = $true
            if ($state.Mode -eq 'tailscale') {
                if ($state.HealthPhase -notin @('Online', 'Degraded')) {
                    $canShortCircuit = $false
                } elseif ((-not $isIsolatedCtx) -or $hasEdgeOverride) {
                    $checkedDto = ConvertTo-InvariantDateTimeOffset $state.LastCheckedUtc
                    if ($null -eq $checkedDto -or ([DateTimeOffset]::UtcNow - $checkedDto).TotalSeconds -gt 120) {
                        $canShortCircuit = $false
                    }
                }
            }
            if ($canShortCircuit) {
                return $state
            }
        }
        if ($state.ProcessId -gt 0) {
            Stop-Process -Id $state.ProcessId -ErrorAction SilentlyContinue
        }
        Clear-PublicMcpTunnelLogCache

        # Ensure local Studio Hub (:8766) is listening during real non-isolated runs (NEVER restart if port is already open)
        if (-not $isIsolatedCtx -and -not $ClientPath -and -not $TailscalePath) {
            try {
                if (-not (Test-LocalUrlPortOpen "http://127.0.0.1:$Port")) {
                    $settingsObj = Read-ConnectionSettings $Context
                    [void](Start-ReadOnlyShield $Context $settingsObj (Get-OfficialCoreEndpoint $settingsObj))
                }
            } catch { }
        }

        if (-not $ClientPath -and -not $isIsolatedCtx) {
            $ClientPath = Resolve-CloudflaredClientPath -Context $Context
        }
        $hasCloudflared = [bool]($ClientPath -and (Test-Path -LiteralPath $ClientPath))

        # Mode 1: Fixed HTTPS domain without Cloudflare Token (Tailscale Funnel *.ts.net or external static HTTPS tunnel)
        # URL Stability Invariant: NEVER clear $fixedUrl or downgrade to cloudflared_quick!
        if ($fixedUrl -and (-not $cleanToken)) {
            $hostName = ([Uri]$fixedUrl).Host.ToLowerInvariant()
            $tsExe = Resolve-TailscaleClientPath -TailscalePath $TailscalePath -Context $Context
            $tunMode = if ($hostName -like '*.ts.net' -or $TailscalePath) { 'tailscale' } else { 'external_fixed' }
            if ($tunMode -eq 'tailscale') {
                $tsFunnelOk = $false
                if ($tsExe) {
                    $tsSelfUrl = Get-TailscaleFunnelSelfUrl -TailscalePath $tsExe -Context $Context
                    try {
                        if (($tsExe -match '\.(cmd|bat)$') -or $tsSelfUrl -or $TailscalePath) {
                            $funRes = Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('funnel', '--bg', "$Port") -TimeoutMs 3500
                            if (-not $funRes.TimedOut -and $funRes.ExitCode -eq 0) { $tsFunnelOk = $true }
                        }
                    } catch { }
                }
                $isRunning = $false
                $healthPhase = 'Offline'
                $statusText = '离线'
                $rttMs = 0
                $ingressIp = ''
                if ($isIsolatedCtx -and (-not $hasEdgeOverride)) {
                    if ($tsFunnelOk -or ((-not $TailscalePath) -and (-not $hasCloudflared))) {
                        $isRunning = $true
                        $healthPhase = 'Online'
                        $statusText = '在线'
                        $rttMs = 15
                        $ingressIp = '203.0.113.10'
                    }
                } else {
                    if ($tsFunnelOk -or ($hasEdgeOverride -and (-not $TailscalePath) -and (-not $tsExe))) {
                        $edgeHealth = Test-PublicMcpEdgeHealth -Url $fixedUrl -Context $Context -TimeoutMs 8000
                        if ($edgeHealth -and $edgeHealth.Reachable) {
                            $isRunning = $true
                            $healthPhase = if ($edgeHealth.Phase -eq 'Degraded') { 'Degraded' } else { 'Online' }
                            $statusText = if ($healthPhase -eq 'Degraded') { '偏慢' } else { '在线' }
                            $rttMs = [int]$edgeHealth.PublicRttMs
                            $ingressIp = [string]$edgeHealth.IngressIp
                        }
                    }
                }
                Write-AtomicConnectionText (Join-Path $Context.DataRoot 'public-mcp-tunnel.json') (@{
                    Mode              = 'tailscale'
                    ProcessId         = -1
                    StartTicks        = [DateTime]::UtcNow.Ticks
                    FixedUrl          = $fixedUrl
                    Url               = $fixedUrl
                    TailscalePath     = $tsExe
                    ClientPath        = ''
                    Port              = $Port
                    ProfileId         = $ProfileId
                    FallbackFrom      = ''
                    Running           = $isRunning
                    Status            = $statusText
                    HealthPhase       = $healthPhase
                    PublicRttMs       = [int]$rttMs
                    VerifiedIngressIp = $ingressIp
                    LastCheckedUtc    = [DateTime]::UtcNow.ToString('o')
                } | ConvertTo-Json -Depth 32)
                return (Get-PublicMcpTunnelState $Context)
            } else {
                $isRunning = $true
                $healthPhase = 'Online'
                $statusText = '在线'
                $rttMs = 15
                $ingressIp = '203.0.113.10'
                if ((-not $isIsolatedCtx) -or $hasEdgeOverride) {
                    $edgeHealth = Test-PublicMcpEdgeHealth -Url $fixedUrl -Context $Context -TimeoutMs 8000
                    if ($edgeHealth -and $edgeHealth.Reachable) {
                        $isRunning = $true
                        $healthPhase = if ($edgeHealth.Phase -eq 'Degraded') { 'Degraded' } else { 'Online' }
                        $statusText = if ($healthPhase -eq 'Degraded') { '偏慢' } else { '在线' }
                        $rttMs = [int]$edgeHealth.PublicRttMs
                        $ingressIp = [string]$edgeHealth.IngressIp
                    } else {
                        $isRunning = $false
                        $healthPhase = 'Offline'
                        $statusText = '离线'
                        $rttMs = 0
                        $ingressIp = ''
                    }
                }
                Write-AtomicConnectionText (Join-Path $Context.DataRoot 'public-mcp-tunnel.json') (@{
                    Mode              = 'external_fixed'
                    ProcessId         = -1
                    StartTicks        = [DateTime]::UtcNow.Ticks
                    FixedUrl          = $fixedUrl
                    Url               = $fixedUrl
                    TailscalePath     = ''
                    ClientPath        = ''
                    Port              = $Port
                    ProfileId         = $ProfileId
                    FallbackFrom      = ''
                    Running           = $isRunning
                    Status            = $statusText
                    HealthPhase       = $healthPhase
                    PublicRttMs       = [int]$rttMs
                    VerifiedIngressIp = $ingressIp
                    LastCheckedUtc    = [DateTime]::UtcNow.ToString('o')
                } | ConvertTo-Json -Depth 32)
                return (Get-PublicMcpTunnelState $Context)
            }
        }

        # Mode 2: Auto-discover Tailscale Funnel permanent URL when FixedDomain/Token are blank and either Tailscale is preferred or cloudflared is absent
        if ((-not $fixedUrl) -and (-not $cleanToken) -and ($TailscalePath -or $PreferTailscale -or (-not $hasCloudflared))) {
            $tsExe = Resolve-TailscaleClientPath -TailscalePath $TailscalePath -Context $Context
            if ($tsExe) {
                $autoTsUrl = Get-TailscaleFunnelSelfUrl -TailscalePath $tsExe -Context $Context
                if ($autoTsUrl) {
                    $tsOk = $false
                    try {
                        $funRes = Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('funnel', '--bg', "$Port") -TimeoutMs 3500
                        if (-not $funRes.TimedOut -and $funRes.ExitCode -eq 0) { $tsOk = $true }
                    } catch { }
                    if ($tsOk) {
                        $edgeOk = $true
                        $healthPhase = 'Online'
                        $statusText = '在线'
                        $rttMs = 15
                        $ingressIp = '203.0.113.10'
                        if ((-not $isIsolatedCtx) -or $hasEdgeOverride) {
                            $edgeRes = Test-PublicMcpEdgeHealth -Url $autoTsUrl -Context $Context -TimeoutMs 8000
                            $edgeOk = [bool]($edgeRes -and $edgeRes.Reachable)
                            if ($edgeOk) {
                                $healthPhase = if ($edgeRes.Phase -eq 'Degraded') { 'Degraded' } else { 'Online' }
                                $statusText = if ($healthPhase -eq 'Degraded') { '偏慢' } else { '在线' }
                                $rttMs = [int]$edgeRes.PublicRttMs
                                $ingressIp = [string]$edgeRes.IngressIp
                            }
                        }
                        if ($edgeOk -or (-not $hasCloudflared)) {
                            Write-AtomicConnectionText (Join-Path $Context.DataRoot 'public-mcp-tunnel.json') (@{
                                Mode              = 'tailscale'
                                ProcessId         = -1
                                StartTicks        = [DateTime]::UtcNow.Ticks
                                FixedUrl          = $autoTsUrl
                                Url               = $autoTsUrl
                                TailscalePath     = $tsExe
                                ClientPath        = ''
                                Port              = $Port
                                ProfileId         = $ProfileId
                                FallbackFrom      = ''
                                Running           = $edgeOk
                                Status            = $(if ($edgeOk) { $statusText } else { '离线' })
                                HealthPhase       = $(if ($edgeOk) { $healthPhase } else { 'Offline' })
                                PublicRttMs       = $(if ($edgeOk) { [int]$rttMs } else { 0 })
                                VerifiedIngressIp = $(if ($edgeOk) { $ingressIp } else { '' })
                                LastCheckedUtc    = [DateTime]::UtcNow.ToString('o')
                            } | ConvertTo-Json -Depth 32)
                            return (Get-PublicMcpTunnelState $Context)
                        }
                    }
                }
            }
        }

        # Mode 3: Cloudflare Tunnel (Named Tunnel with FixedDomain + Token, or Quick Tunnel when blank)
        if (-not $hasCloudflared) { throw '未找到 cloudflared.exe，请先安装 Cloudflare Tunnel 或启用 Tailscale Funnel。' }
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = $ClientPath
        $info.UseShellExecute = $false; $info.CreateNoWindow = $true
        $proxyResolution = Resolve-EffectiveOutboundProxyEnv -Context $Context
        foreach ($envKey in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY', 'no_proxy')) {
            $valStr = if ($proxyResolution.Environment.ContainsKey($envKey)) { [string]$proxyResolution.Environment[$envKey] } else { '' }
            if ($valStr -ne '') {
                $info.EnvironmentVariables[$envKey] = $valStr
            } else {
                [void]$info.EnvironmentVariables.Remove($envKey)
            }
        }
        # cloudflared writes its own logfile, avoiding pipe-buffer deadlocks. Use --protocol http2 for VPN/TUN resilience.
        $logPath = Join-Path $Context.DataRoot 'public-mcp-tunnel.log'
        Write-Utf8File -Path $logPath -Text ''
        $quotedLogPath = ConvertTo-NativeArgument $logPath
        $cfMode = if ($fixedUrl -and $cleanToken) { 'cloudflared_named' } else { 'cloudflared_quick' }
        if ($fixedUrl -and $cleanToken) {
            $info.Arguments = 'tunnel --no-autoupdate --protocol http2 --no-chunked-encoding --logfile ' + $quotedLogPath + ' run'
            $info.EnvironmentVariables['TUNNEL_TOKEN'] = $cleanToken
        } else {
            $info.Arguments = 'tunnel --no-autoupdate --protocol http2 --no-chunked-encoding --logfile ' + $quotedLogPath + ' --url http://127.0.0.1:' + $Port
        }
        $proc = [Diagnostics.Process]::Start($info)
        $procTicks = $proc.StartTime.ToUniversalTime().Ticks
        Write-AtomicConnectionText (Join-Path $Context.DataRoot 'public-mcp-tunnel.json') (@{
            Mode              = $cfMode
            ProcessId         = $proc.Id
            StartTicks        = $procTicks
            FixedUrl          = $fixedUrl
            Url               = $fixedUrl
            TailscalePath     = ''
            ClientPath        = $ClientPath
            Port              = $Port
            ProfileId         = $ProfileId
            FallbackFrom      = ''
            Running           = $false
            Status            = '连接中'
            HealthPhase       = 'Connecting'
            PublicRttMs       = 0
            VerifiedIngressIp = ''
            LastCheckedUtc    = [DateTime]::UtcNow.ToString('o')
        } | ConvertTo-Json -Depth 32)
        $deadline = [DateTime]::UtcNow.AddSeconds(12)
        do {
            Start-Sleep -Milliseconds 150
            $state = Get-PublicMcpTunnelState $Context
        } while ($state.ProcessId -and -not $state.Running -and [DateTime]::UtcNow -lt $deadline)
        if (-not $state.ProcessId) { throw '公网隧道启动失败，请检查 public-mcp-tunnel.log。' }
        if ($state.Running) {
            Write-AtomicConnectionText (Join-Path $Context.DataRoot 'public-mcp-tunnel.json') (@{
                Mode              = $cfMode
                ProcessId         = $proc.Id
                StartTicks        = $procTicks
                FixedUrl          = $fixedUrl
                Url               = $state.Url
                TailscalePath     = ''
                ClientPath        = $ClientPath
                Port              = $Port
                ProfileId         = $ProfileId
                FallbackFrom      = ''
                Running           = $true
                Status            = '在线'
                HealthPhase       = 'Online'
                PublicRttMs       = 0
                VerifiedIngressIp = ''
                LastCheckedUtc    = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json -Depth 32)
            $state = Get-PublicMcpTunnelState $Context
        }
        return $state
    } finally { if ($lock) { $lock.Dispose() }; if ($lifecycleLock) { $lifecycleLock.Dispose() } }
}

function Stop-PublicMcpTunnel {
    param($Context)
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $lifecycleLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnel-lifecycle.lock')
    try {
    Assert-LegacyPublicTunnelOwnership -Context $Context -Stopping
    $lockPath = Join-Path $Context.DataRoot 'public-mcp-tunnel.lock'
    $lock = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $lock) {
        try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { if ([DateTime]::UtcNow -gt $deadline) { throw '公网隧道正在操作，请稍后重试。' }; Start-Sleep -Milliseconds 50 }
    }
    try {
        $path = Join-Path $Context.DataRoot 'public-mcp-tunnel.json'
        if (Test-Path -LiteralPath $path) {
            try {
                $saved = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)
                $mode = if ($saved.PSObject.Properties['Mode'] -and $saved.Mode) { [string]$saved.Mode } else { 'cloudflared' }
                if ($mode -eq 'tailscale') {
                    $tsExe = Resolve-TailscaleClientPath -TailscalePath $(if ($saved.PSObject.Properties['TailscalePath']) { [string]$saved.TailscalePath } else { '' }) -Context $Context
                    if ($tsExe) {
                        [void](Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('funnel', '--https=443', 'off') -TimeoutMs 2500)
                    }
                }
            } catch { }
        }
        $state = Get-PublicMcpTunnelState $Context
        if ($state.ProcessId -gt 0) { Stop-Process -Id $state.ProcessId -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        Clear-PublicMcpTunnelLogCache
    } finally { if ($lock) { $lock.Dispose() } }
    if ($script:ConnectionProfilesCache) { $script:ConnectionProfilesCache.Clear() }
    } finally { $lifecycleLock.Dispose() }
}

# ======================== Unified Public Tunnel Pool ========================

$script:PublicTunnelsPoolCache = @{}
$script:PublicTunnelItemRtCache = @{}

function Clear-PublicTunnelsPoolCache {
    $script:PublicTunnelsPoolCache = @{}
    $script:PublicTunnelItemRtCache = @{}
}

function Resolve-PublicTunnelItemMode {
    param(
        [string]$BaseUrl = '',
        [bool]$HasKey = $false
    )
    $fixedUrl = ''
    if ($BaseUrl -and $BaseUrl.Trim()) {
        try {
            $fixedUrl = ConvertTo-PublicMcpUrl $BaseUrl
        } catch {
            $fixedUrl = $BaseUrl.Trim()
        }
    }
    if ($HasKey) {
        return [pscustomobject]@{
            Mode      = 'cloudflare_key'
            ModeLabel = 'Cloudflare 专线'
            FixedUrl  = $fixedUrl
        }
    }
    if (-not $fixedUrl) {
        return [pscustomobject]@{
            Mode      = 'quick'
            ModeLabel = '免费临时隧道'
            FixedUrl  = ''
        }
    }
    $hostName = ''
    try { $hostName = ([Uri]$fixedUrl).Host.ToLowerInvariant() } catch { $hostName = '' }
    if ($hostName -like '*.ts.net') {
        return [pscustomobject]@{
            Mode      = 'tailscale'
            ModeLabel = 'Tailscale'
            FixedUrl  = $fixedUrl
        }
    }
    return [pscustomobject]@{
        Mode      = 'external_url'
        ModeLabel = '外部公网隧道'
        FixedUrl  = $fixedUrl
    }
}

function Get-PublicTunnelsPoolCacheSignature {
    param($Context, [string]$PoolPath)
    $dataRoot = if ($Context -and $Context.DataRoot) { [string]$Context.DataRoot } else { '' }
    $dpapiSig = ''
    if ($dataRoot) {
        try {
            $di = [IO.DirectoryInfo]::new($dataRoot)
            if ($di.Exists) {
                $keyFiles = @($di.GetFiles('public-tunnel-key-*.dpapi') | Sort-Object Name)
                $dpapiSig = @(foreach ($kf in $keyFiles) { "$($kf.Name):$($kf.Length):$($kf.LastWriteTimeUtc.Ticks)" }) -join ';'
            }
        } catch { }
    }
    return "$dataRoot|$(Get-FileStatToken $PoolPath)|$dpapiSig"
}

function Write-PublicTunnelsPoolPayload {
    param(
        $Context,
        $SelectedByPlatform,
        $SerializedItems
    )
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $poolPath = Join-Path $Context.DataRoot 'public-tunnels.json'
    $selGem = if ($SelectedByPlatform -and $SelectedByPlatform['gemini']) { [string]$SelectedByPlatform['gemini'] } else { 'pub_builtin_quick' }
    $selCla = if ($SelectedByPlatform -and $SelectedByPlatform['claude']) { [string]$SelectedByPlatform['claude'] } else { 'pub_builtin_quick' }
    $payloadObj = [pscustomobject]([ordered]@{
        schema_version       = 1
        selected_by_platform = [pscustomobject]([ordered]@{
            gemini = $selGem
            claude = $selCla
        })
        items                = @($SerializedItems)
    })
    Write-AtomicConnectionText $poolPath (ConvertTo-Json -InputObject $payloadObj -Depth 32)
    $script:PublicTunnelsPoolCache = @{}
}

function Copy-PublicTunnelsPoolState {
    param($State)
    if ($null -eq $State) { return $null }
    $clonedItems = @(foreach ($it in @($State.Items)) {
        [pscustomobject]@{
            Id             = [string]$it.Id
            Name           = [string]$it.Name
            IsBuiltin      = [bool]$it.IsBuiltin
            BaseUrl        = [string]$it.BaseUrl
            KeyFile        = [string]$it.KeyFile
            HasKey         = [bool]$it.HasKey
            PlainKey       = [string]$it.PlainKey
            MaskedKey      = [string]$it.MaskedKey
            DesiredRunning = [bool]$it.DesiredRunning
            IntentKnown = [bool](Get-PublicTunnelField $it 'IntentKnown' $false)
            AutoRecover = [bool](Get-PublicTunnelField $it 'AutoRecover' $true)
            OperationVersion = [long](Get-PublicTunnelField $it 'OperationVersion' 0)
            Mode           = [string]$it.Mode
            ModeLabel      = [string]$it.ModeLabel
        }
    })
    return [pscustomobject]@{
        SelectedByPlatform = [ordered]@{
            gemini = [string]$State.SelectedByPlatform['gemini']
            claude = [string]$State.SelectedByPlatform['claude']
        }
        Items              = $clonedItems
    }
}

function Get-PublicTunnelsPool {
    param(
        $Context,
        $Settings = $null
    )
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $poolPath = Join-Path $Context.DataRoot 'public-tunnels.json'

    if (-not (Test-Path -LiteralPath $poolPath)) {
        # Automatic Non-Destructive Migration from credential-profiles.json
        $profState = Get-ConnectionProfiles $Context $Settings
        $migratedItems = New-Object 'System.Collections.Generic.List[object]'
        [void]$migratedItems.Add([pscustomobject]([ordered]@{
            id              = 'pub_builtin_quick'
            name            = '免费临时隧道'
            is_builtin      = $true
            base_url        = ''
            key_file        = ''
            desired_running = $false
        }))
        $selectedByPlat = [ordered]@{
            gemini = 'pub_builtin_quick'
            claude = 'pub_builtin_quick'
        }
        $pubProfiles = @(
            @($profState.Profiles | Where-Object { $_ -and $_.Platform -in @('gemini', 'claude') -and $_.IsActive }) +
            @($profState.Profiles | Where-Object { $_ -and $_.Platform -in @('gemini', 'claude') -and (-not $_.IsActive) })
        )
        $dedupMap = @{}
        $tsSeq = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        foreach ($p in $pubProfiles) {
            $rawUrl = if ($p.PSObject.Properties['BaseUrl'] -and $p.BaseUrl) { ([string]$p.BaseUrl).Trim() } else { '' }
            $normUrl = ''
            if ($rawUrl) {
                try { $normUrl = ConvertTo-PublicMcpUrl $rawUrl } catch { $normUrl = $rawUrl }
            }
            $plainKey = if ($p.PSObject.Properties['PlainKey'] -and $p.PlainKey) { ([string]$p.PlainKey).Trim() } else { '' }
            if ((-not $normUrl) -and (-not $plainKey)) { continue }

            $dedupSig = "$($normUrl.ToLowerInvariant())|$plainKey"
            $targetId = ''
            if ($dedupMap.ContainsKey($dedupSig)) {
                $targetId = [string]$dedupMap[$dedupSig]
            } else {
                $targetId = "pub_$tsSeq"
                $tsSeq++
                $rawName = if ($p.PSObject.Properties['Name'] -and $p.Name) { ([string]$p.Name).Trim() } else { '' }
                $migratedName = if ($rawName -and $rawName -ne '默认') {
                    $rawName
                } elseif ($normUrl) {
                    $h = try { ([Uri]$normUrl).Host } catch { '' }
                    if ($h -like '*.ts.net') {
                        "Tailscale ($(($h -split '\.')[0]))"
                    } elseif ($h) {
                        $h
                    } else {
                        '自定义公网隧道'
                    }
                } else {
                    'Cloudflare 专线'
                }
                $migratedKeyFile = ''
                if ($plainKey) {
                    $migratedKeyFile = "public-tunnel-key-$targetId.dpapi"
                    Write-AtomicConnectionText (Join-Path $Context.DataRoot $migratedKeyFile) (Protect-ConnectionSecret $plainKey)
                }
                [void]$migratedItems.Add([pscustomobject]([ordered]@{
                    id              = $targetId
                    name            = $migratedName
                    is_builtin      = $false
                    base_url        = $normUrl
                    key_file        = $migratedKeyFile
                    desired_running = $false
                }))
                $dedupMap[$dedupSig] = $targetId
            }

            $platKey = ([string]$p.Platform).Trim().ToLowerInvariant()
            if ($platKey -in @('gemini', 'claude')) {
                if ($p.IsActive -or ($selectedByPlat[$platKey] -eq 'pub_builtin_quick')) {
                    $selectedByPlat[$platKey] = $targetId
                }
            }
        }
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $selectedByPlat -SerializedItems ($migratedItems.ToArray())
    }

    $cacheKey = [IO.Path]::GetFullPath([string]$Context.DataRoot).TrimEnd('\', '/').ToLowerInvariant()
    $sig = Get-PublicTunnelsPoolCacheSignature -Context $Context -PoolPath $poolPath
    if ($script:PublicTunnelsPoolCache.ContainsKey($cacheKey)) {
        $cached = $script:PublicTunnelsPoolCache[$cacheKey]
        if ($cached -and $cached.Signature -eq $sig) {
            return (Copy-PublicTunnelsPoolState $cached.State)
        }
    }

    $diskObj = $null
    try {
        $diskObj = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $poolPath)
    } catch {
        $diskObj = $null
    }

    $builtinDesired = $false
    $builtinIntentKnown = $true
    $builtinAutoRecover = $true
    $builtinOperationVersion = 0L
    $rawCustomItems = New-Object 'System.Collections.Generic.List[object]'
    $seenIds = @{ 'pub_builtin_quick' = $true }
    if ($diskObj -and $diskObj.PSObject.Properties['items'] -and $diskObj.items) {
        foreach ($rawIt in @($diskObj.items)) {
            if ($null -eq $rawIt) { continue }
            $itId = if ($rawIt.PSObject.Properties['id'] -and $rawIt.id) { ([string]$rawIt.id).Trim() } else { '' }
            if (-not $itId) { continue }
            if ($itId -eq 'pub_builtin_quick' -or ($rawIt.PSObject.Properties['is_builtin'] -and [bool]$rawIt.is_builtin)) {
                if ($rawIt.PSObject.Properties['desired_running'] -and $null -ne $rawIt.desired_running) {
                    $builtinDesired = [bool]$rawIt.desired_running
                }
                $builtinIntentKnown = [bool](Get-PublicTunnelField $rawIt 'intent_known' $true)
                $builtinAutoRecover = [bool](Get-PublicTunnelField $rawIt 'auto_recover' $true)
                $builtinOperationVersion = [long](Get-PublicTunnelField $rawIt 'operation_version' 0)
                continue
            }
            if ($seenIds.ContainsKey($itId)) { continue }
            $seenIds[$itId] = $true
            [void]$rawCustomItems.Add($rawIt)
        }
    }

    $hydratedItems = New-Object 'System.Collections.Generic.List[object]'
    [void]$hydratedItems.Add([pscustomobject]@{
        Id             = 'pub_builtin_quick'
        Name           = '免费临时隧道'
        IsBuiltin      = $true
        BaseUrl        = ''
        KeyFile        = ''
        HasKey         = $false
        PlainKey       = ''
        MaskedKey      = ''
        DesiredRunning = $builtinDesired
        IntentKnown = $builtinIntentKnown
        AutoRecover = $builtinAutoRecover
        OperationVersion = $builtinOperationVersion
        Mode           = 'quick'
        ModeLabel      = '免费临时隧道'
    })

    foreach ($cIt in $rawCustomItems) {
        $cId = ([string]$cIt.id).Trim()
        $cName = if ($cIt.PSObject.Properties['name'] -and ([string]$cIt.name).Trim()) { ([string]$cIt.name).Trim() } else { $cId }
        $rawBase = if ($cIt.PSObject.Properties['base_url'] -and $cIt.base_url) { ([string]$cIt.base_url).Trim() } else { '' }
        $normBase = if ($rawBase) {
            try { ConvertTo-PublicMcpUrl $rawBase } catch { $rawBase }
        } else { '' }
        $kFile = if ($cIt.PSObject.Properties['key_file'] -and $cIt.key_file) { ([string]$cIt.key_file).Trim() } else { '' }
        $plain = ''
        if ($kFile) {
            $kFullPath = Join-Path $Context.DataRoot $kFile
            if (Test-Path -LiteralPath $kFullPath) {
                try { $plain = Read-ConnectionSecret $kFullPath } catch { $plain = '' }
            }
        }
        $hasKey = [bool]($plain.Length -gt 0)
        $masked = if ($hasKey) { Format-MaskedApiKey $plain } else { '' }
        $desired = if ($cIt.PSObject.Properties['desired_running'] -and $null -ne $cIt.desired_running) { [bool]$cIt.desired_running } else { $false }
        $mInfo = Resolve-PublicTunnelItemMode -BaseUrl $normBase -HasKey $hasKey
        [void]$hydratedItems.Add([pscustomobject]@{
            Id             = $cId
            Name           = $cName
            IsBuiltin      = $false
            BaseUrl        = $normBase
            KeyFile        = $kFile
            HasKey         = $hasKey
            PlainKey       = $plain
            MaskedKey      = $masked
            DesiredRunning = $desired
            IntentKnown = [bool](Get-PublicTunnelField $cIt 'intent_known' ([bool]$desired))
            AutoRecover = [bool](Get-PublicTunnelField $cIt 'auto_recover' $true)
            OperationVersion = [long](Get-PublicTunnelField $cIt 'operation_version' 0)
            Mode           = $mInfo.Mode
            ModeLabel      = $mInfo.ModeLabel
        })
    }

    $validIdMap = @{}
    foreach ($hi in $hydratedItems) { $validIdMap[$hi.Id] = $true }

    $selGem = 'pub_builtin_quick'
    $selCla = 'pub_builtin_quick'
    if ($diskObj -and $diskObj.PSObject.Properties['selected_by_platform'] -and $diskObj.selected_by_platform) {
        $sbp = $diskObj.selected_by_platform
        if ($sbp.PSObject.Properties['gemini'] -and $sbp.gemini -and $validIdMap.ContainsKey([string]$sbp.gemini)) {
            $selGem = [string]$sbp.gemini
        }
        if ($sbp.PSObject.Properties['claude'] -and $sbp.claude -and $validIdMap.ContainsKey([string]$sbp.claude)) {
            $selCla = [string]$sbp.claude
        }
    }

    $poolState = [pscustomobject]@{
        SelectedByPlatform = [ordered]@{
            gemini = $selGem
            claude = $selCla
        }
        Items              = @($hydratedItems.ToArray())
    }
    $postSig = Get-PublicTunnelsPoolCacheSignature -Context $Context -PoolPath $poolPath
    # A concurrent writer may replace the pool after its bytes were read. Never
    # associate that newer signature with this older snapshot: the next read
    # must reload the durable intent instead of retaining stale state indefinitely.
    if ($postSig -eq $sig) {
        $script:PublicTunnelsPoolCache[$cacheKey] = @{
            Signature = $sig
            State     = (Copy-PublicTunnelsPoolState $poolState)
        }
    } else {
        [void]$script:PublicTunnelsPoolCache.Remove($cacheKey)
    }
    return $poolState
}

function ConvertTo-SerializedPublicTunnelPoolItem {
    param(
        $Item,
        [Nullable[bool]]$DesiredRunningOverride = $null
    )
    $desiredVal = if ($null -ne $DesiredRunningOverride) {
        [bool]$DesiredRunningOverride
    } elseif ($Item.PSObject.Properties['DesiredRunning']) {
        [bool]$Item.DesiredRunning
    } elseif ($Item.PSObject.Properties['desired_running']) {
        [bool]$Item.desired_running
    } else { $false }
    $isBuiltinVal = if ($Item.PSObject.Properties['IsBuiltin']) { [bool]$Item.IsBuiltin } elseif ($Item.PSObject.Properties['is_builtin']) { [bool]$Item.is_builtin } else { $false }
    return [pscustomobject]([ordered]@{
        id              = $(if ($Item.PSObject.Properties['Id']) { [string]$Item.Id } else { [string]$Item.id })
        name            = $(if ($isBuiltinVal) { '免费临时隧道' } elseif ($Item.PSObject.Properties['Name']) { [string]$Item.Name } else { [string]$Item.name })
        is_builtin      = $isBuiltinVal
        base_url        = $(if ($isBuiltinVal) { '' } elseif ($Item.PSObject.Properties['BaseUrl']) { [string]$Item.BaseUrl } else { [string]$Item.base_url })
        key_file        = $(if ($isBuiltinVal) { '' } elseif ($Item.PSObject.Properties['KeyFile']) { [string]$Item.KeyFile } else { [string]$Item.key_file })
        desired_running = $desiredVal
        intent_known = [bool](Get-PublicTunnelField $Item 'IntentKnown' (Get-PublicTunnelField $Item 'intent_known' $false))
        auto_recover = [bool](Get-PublicTunnelField $Item 'AutoRecover' (Get-PublicTunnelField $Item 'auto_recover' $true))
        operation_version = [long](Get-PublicTunnelField $Item 'OperationVersion' (Get-PublicTunnelField $Item 'operation_version' 0))
    })
}

function Set-PublicTunnelItemDesiredRunning {
    param(
        $Context,
        [string]$TunnelId,
        [bool]$DesiredRunning
    )
    $lockPath = Join-Path $Context.DataRoot 'public-tunnels.lock'
    $lock = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $lock) {
        try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { if ([DateTime]::UtcNow -gt $deadline) { throw '公网隧道配置正在写入，请稍后重试。' }; Start-Sleep -Milliseconds 30 }
    }
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        $serialized = @(foreach ($it in $pool.Items) {
            $ov = if ($it.Id -eq $TunnelId) { $DesiredRunning } else { $null }
            $row = ConvertTo-SerializedPublicTunnelPoolItem -Item $it -DesiredRunningOverride $ov
            if ($it.Id -eq $TunnelId) { $row.operation_version = [long]$it.OperationVersion + 1; $row.intent_known = $true }
            $row
        })
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $pool.SelectedByPlatform -SerializedItems $serialized
    } finally {
        if ($lock) { $lock.Dispose() }
    }
}

function Save-PublicTunnelItem {
    param(
        $Context,
        [string]$TunnelId = '',
        [string]$Name = '',
        [string]$BaseUrl = '',
        [string]$StartupKey = '',
        [switch]$ClearKey
    )
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $cleanId = if ($TunnelId) { $TunnelId.Trim() } else { '' }
    if ($cleanId -eq 'new') { $cleanId = '' }
    if ($cleanId -eq 'pub_builtin_quick') {
        throw '内置免费临时隧道无需修改配置；如需使用固定域名或 Cloudflare 专线，请新建公网隧道。'
    }
    $normBaseUrl = if ($BaseUrl -and $BaseUrl.Trim()) {
        ConvertTo-PublicMcpUrl $BaseUrl
    } else { '' }
    $cleanKey = if ($StartupKey) { $StartupKey.Trim() } else { '' }
    if ($cleanKey -and ($cleanKey -match '^[a-z]+://' -or $cleanKey -match '\s')) {
        throw '隧道启动凭证 Key 栏请粘贴凭证本身，不能包含网页链接、空格或换行。'
    }

    $lockPath = Join-Path $Context.DataRoot 'public-tunnels.lock'
    $lock = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $lock) {
        try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { if ([DateTime]::UtcNow -gt $deadline) { throw '公网隧道配置正在写入，请稍后重试。' }; Start-Sleep -Milliseconds 30 }
    }
    $savedId = ''
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        $existing = if ($cleanId) {
            $pool.Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
        } else { $null }

        $serializedList = New-Object 'System.Collections.Generic.List[object]'
        if ($existing) {
            if ($existing.IsBuiltin) {
                throw '内置免费临时隧道无需修改配置；如需使用固定域名或 Cloudflare 专线，请新建公网隧道。'
            }
            $savedId = [string]$existing.Id
            $existingRuntime = Get-PublicTunnelItemRuntimeState -Context $Context -Item $existing
            $resourceChanged = ($normBaseUrl -ne [string]$existing.BaseUrl) -or ($cleanKey -and $cleanKey -cne [string]$existing.PlainKey) -or ($ClearKey -and $existing.HasKey)
            if ($resourceChanged) {
                $editOpLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot "public-tunnel-op-$savedId.lock") -TryOnly
                if (-not $editOpLock) { throw '此入口正在开启、检查或关闭，请操作完成后再修改地址或凭证。' }
                $editOpLock.Dispose()
            }
            if ($resourceChanged -and ($existingRuntime.MappingState -ne 'closed' -or $existingRuntime.ProcessId -gt 0)) { throw '请先关闭此配置，再修改正在使用的公网地址或凭证；共享入口不会被自动改写。' }
            foreach ($it in $pool.Items) {
                if ($it.Id -eq $savedId) {
                    $newName = if ($Name -and $Name.Trim()) { $Name.Trim() } else { [string]$it.Name }
                    $keyFile = [string]$it.KeyFile
                    if ($cleanKey) {
                        $keyFile = "public-tunnel-key-$savedId.dpapi"
                        Write-AtomicConnectionText (Join-Path $Context.DataRoot $keyFile) (Protect-ConnectionSecret $cleanKey)
                    } elseif ($ClearKey) {
                        if ($keyFile) {
                            $kp = Join-Path $Context.DataRoot $keyFile
                            if (Test-Path -LiteralPath $kp) {
                                Remove-Item -LiteralPath $kp -Force -ErrorAction SilentlyContinue
                            }
                        }
                        $keyFile = ''
                    }
                    [void]$serializedList.Add([pscustomobject]([ordered]@{
                        id              = $savedId
                        name            = $newName
                        is_builtin      = $false
                        base_url        = $normBaseUrl
                        key_file        = $keyFile
                        desired_running = [bool]$it.DesiredRunning
                        intent_known = $true
                        auto_recover = [bool]$it.AutoRecover
                        operation_version = [long]$it.OperationVersion + 1
                    }))
                } else {
                    [void]$serializedList.Add((ConvertTo-SerializedPublicTunnelPoolItem -Item $it))
                }
            }
            # Clear stale offline/fault runtime snapshot when editing a non-running tunnel
            $curRt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $existing
            if (-not $curRt.Running) {
                $rtPath = Join-Path $Context.DataRoot "public-tunnel-rt-$savedId.json"
                if (Test-Path -LiteralPath $rtPath) {
                    Remove-Item -LiteralPath $rtPath -Force -ErrorAction SilentlyContinue
                }
                [void]$script:PublicTunnelItemRtCache.Remove("$($Context.DataRoot)|$savedId")
            }
        } else {
            foreach ($it in $pool.Items) {
                [void]$serializedList.Add((ConvertTo-SerializedPublicTunnelPoolItem -Item $it))
            }
            $tsMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            while (@($pool.Items | Where-Object { $_.Id -eq "pub_$tsMs" }).Count -gt 0) {
                $tsMs++
            }
            $savedId = if ($cleanId -and $cleanId -match '^pub_[a-zA-Z0-9_-]+$') { $cleanId } else { "pub_$tsMs" }
            $keyFile = ''
            if ($cleanKey) {
                $keyFile = "public-tunnel-key-$savedId.dpapi"
                Write-AtomicConnectionText (Join-Path $Context.DataRoot $keyFile) (Protect-ConnectionSecret $cleanKey)
            }
            $customIdx = @($pool.Items | Where-Object { -not $_.IsBuiltin }).Count + 1
            $effName = if ($Name -and $Name.Trim()) {
                $Name.Trim()
            } elseif ($cleanKey) {
                "Cloudflare 专线 #$customIdx"
            } elseif ($normBaseUrl) {
                $h = try { ([Uri]$normBaseUrl).Host } catch { '' }
                if ($h -like '*.ts.net') { "Tailscale ($(($h -split '\.')[0]))" } elseif ($h) { $h } else { "公网隧道 #$customIdx" }
            } else {
                "免费临时隧道 #$customIdx"
            }
            [void]$serializedList.Add([pscustomobject]([ordered]@{
                id              = $savedId
                name            = $effName
                is_builtin      = $false
                base_url        = $normBaseUrl
                key_file        = $keyFile
                desired_running = $false
                intent_known = $true
            }))
        }
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $pool.SelectedByPlatform -SerializedItems ($serializedList.ToArray())
    } finally {
        if ($lock) { $lock.Dispose() }
    }
    $updatedPool = Get-PublicTunnelsPool -Context $Context
    $updatedPool | Add-Member -NotePropertyName 'LastSavedTunnelId' -NotePropertyValue $savedId -Force
    return $updatedPool
}

function Remove-PublicTunnelItem {
    param(
        $Context,
        [string]$TunnelId
    )
    $cleanId = if ($TunnelId) { $TunnelId.Trim() } else { '' }
    if (-not $cleanId) { throw '未指定要删除的公网隧道编号。' }
    if ($cleanId -eq 'pub_builtin_quick') { throw '内置免费临时隧道不可删除。' }

    $poolPre = Get-PublicTunnelsPool -Context $Context
    $target = $poolPre.Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
    if (-not $target) { throw "找不到要删除的公网隧道 ($cleanId)。" }
    if ($target.IsBuiltin) { throw '内置免费临时隧道不可删除。' }

    [void](Stop-PublicTunnelItem -Context $Context -TunnelId $cleanId)

    $lockPath = Join-Path $Context.DataRoot 'public-tunnels.lock'
    $lock = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $lock) {
        try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { if ([DateTime]::UtcNow -gt $deadline) { throw '公网隧道配置正在写入，请稍后重试。' }; Start-Sleep -Milliseconds 30 }
    }
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        $remItems = @(foreach ($it in $pool.Items) {
            if ($it.Id -ne $cleanId) {
                ConvertTo-SerializedPublicTunnelPoolItem -Item $it
            }
        })
        $newSel = [ordered]@{
            gemini = $(if ([string]$pool.SelectedByPlatform['gemini'] -eq $cleanId) { 'pub_builtin_quick' } else { [string]$pool.SelectedByPlatform['gemini'] })
            claude = $(if ([string]$pool.SelectedByPlatform['claude'] -eq $cleanId) { 'pub_builtin_quick' } else { [string]$pool.SelectedByPlatform['claude'] })
        }
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $newSel -SerializedItems $remItems

        foreach ($delPath in @(
            $(if ($target.KeyFile) { Join-Path $Context.DataRoot $target.KeyFile } else { '' }),
            (Join-Path $Context.DataRoot "public-tunnel-key-$cleanId.dpapi"),
            (Join-Path $Context.DataRoot "public-tunnel-rt-$cleanId.json"),
            (Join-Path $Context.DataRoot "public-tunnel-$cleanId.log"),
            (Join-Path $Context.DataRoot "public-tunnel-op-$cleanId.lock")
        )) {
            if ($delPath -and (Test-Path -LiteralPath $delPath)) {
                Remove-Item -LiteralPath $delPath -Force -ErrorAction SilentlyContinue
            }
        }
        [void]$script:PublicTunnelItemRtCache.Remove("$($Context.DataRoot)|$cleanId")
    } finally {
        if ($lock) { $lock.Dispose() }
    }
    return (Get-PublicTunnelsPool -Context $Context)
}

function Set-PlatformPublicTunnelBinding {
    param(
        $Context,
        [string]$Platform,
        [string]$TunnelId
    )
    $plat = Resolve-CanonicalPlatform $Platform
    if ($plat -notin @('gemini', 'claude')) {
        throw "仅支持为 Gemini 或 Claude 平台绑定公网隧道（当前: $Platform）。"
    }
    $cleanId = if ($TunnelId) { $TunnelId.Trim() } else { '' }
    if (-not $cleanId) { throw '未指定要绑定的公网隧道编号。' }

    $lockPath = Join-Path $Context.DataRoot 'public-tunnels.lock'
    $lock = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $lock) {
        try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { if ([DateTime]::UtcNow -gt $deadline) { throw '公网隧道配置正在写入，请稍后重试。' }; Start-Sleep -Milliseconds 30 }
    }
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        $exists = $pool.Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
        if (-not $exists) {
            throw "找不到指定的公网隧道 ($cleanId)。"
        }
        $newSel = [ordered]@{
            gemini = [string]$pool.SelectedByPlatform['gemini']
            claude = [string]$pool.SelectedByPlatform['claude']
        }
        $newSel[$plat] = $cleanId
        $serialized = @(foreach ($it in $pool.Items) { ConvertTo-SerializedPublicTunnelPoolItem -Item $it })
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $newSel -SerializedItems $serialized
    } finally {
        if ($lock) { $lock.Dispose() }
    }
    return (Get-PublicTunnelsPool -Context $Context)
}

function Get-PublicTunnelItemSecret {
    param(
        $Context,
        [string]$TunnelId
    )
    $cleanId = if ($TunnelId) { $TunnelId.Trim() } else { '' }
    if (-not $cleanId) { return '' }
    $pool = Get-PublicTunnelsPool -Context $Context
    $target = $pool.Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
    if ($target -and $target.PSObject.Properties['PlainKey'] -and $target.PlainKey) {
        return [string]$target.PlainKey
    }
    return ''
}

function Read-SharedPublicTunnelLogSnippet {
    param([string]$LogPath)
    if (-not $LogPath -or -not (Test-Path -LiteralPath $LogPath)) {
        return [pscustomobject]@{ DiscoveredUrl = ''; Registered = $false }
    }
    $discoveredUrl = ''
    $registered = $false
    $stream = $null
    try {
        $fullLogPath = Resolve-FullPath $LogPath
        $stream = [IO.File]::Open($fullLogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $len = $stream.Length
        if ($len -gt 0) {
            if ($len -gt 8192) {
                $headLen = [Math]::Min(4096, [int]$len)
                $headBuf = New-Object byte[] $headLen
                $headRead = $stream.Read($headBuf, 0, $headLen)
                $headTxt = [Text.Encoding]::UTF8.GetString($headBuf, 0, $headRead)
                if ($headTxt -match 'https://[a-zA-Z0-9-]+\.trycloudflare\.com') {
                    $discoveredUrl = ConvertTo-PublicMcpUrl $Matches[0]
                }
                if ($headTxt -match 'Registered tunnel connection') {
                    $registered = $true
                }
                [void]$stream.Seek(-8192, [IO.SeekOrigin]::End)
                $tailBuf = New-Object byte[] 8192
                $tailRead = $stream.Read($tailBuf, 0, 8192)
                $tailTxt = [Text.Encoding]::UTF8.GetString($tailBuf, 0, $tailRead)
                if (-not $discoveredUrl -and $tailTxt -match 'https://[a-zA-Z0-9-]+\.trycloudflare\.com') {
                    $discoveredUrl = ConvertTo-PublicMcpUrl $Matches[0]
                }
                if ($tailTxt -match 'Registered tunnel connection') {
                    $registered = $true
                }
            } else {
                $buf = New-Object byte[] ([int]$len)
                $readBytes = $stream.Read($buf, 0, [int]$len)
                $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $readBytes)
                if ($txt -match 'https://[a-zA-Z0-9-]+\.trycloudflare\.com') {
                    $discoveredUrl = ConvertTo-PublicMcpUrl $Matches[0]
                }
                if ($txt -match 'Registered tunnel connection') {
                    $registered = $true
                }
            }
        }
    } catch {
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
    return [pscustomobject]@{
        DiscoveredUrl = $discoveredUrl
        Registered    = $registered
    }
}

function Write-PublicTunnelItemRuntimeFile {
    param(
        $Context,
        [string]$TunnelId,
        [hashtable]$StateData,
        [switch]$PhysicalStartResult
    )
    $writeLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnels.lock')
    try {
    $currentItem = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $TunnelId } | Select-Object -First 1
    if ($StateData.ContainsKey('OperationVersion') -and ((-not $currentItem) -or [long]$currentItem.OperationVersion -ne [long]$StateData['OperationVersion'])) {
        # Late checks are discarded completely. A physical start can finish after Close's lock wait expires.
        $lateStart = $currentItem -and $PhysicalStartResult -and $StateData.ContainsKey('ResourceKey') -and ($StateData['Running'] -or [int]$StateData['ProcessId'] -gt 0)
        if (-not $lateStart) { return }
        Save-PublicTunnelPhysicalRecord -Context $Context -Item $currentItem -StateData $StateData
        if ($currentItem.DesiredRunning) { return }
        $StateData.OperationVersion = [long]$currentItem.OperationVersion
        $StateData.PendingClose = ($currentItem.Mode -ne 'external_url')
        $StateData.Operation = if ($StateData.PendingClose) { 'stopping' } else { 'idle' }
        $StateData.OperationKind = 'late-start'
        $StateData.NextCheckUtc = if ($StateData.PendingClose) { (Get-PublicTunnelUtcNow).ToString('o') } else { '' }
        $StateData.ErrorReason = if ($StateData.PendingClose) { '旧启动刚完成，正在按已保存的关闭选择回收入口。' } else { '已停止自动检查；此外部入口需要在对应工具中关闭。' }
    }
    if ($StateData['OperationKind'] -eq 'check') {
        $latestRecord = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $TunnelId
        if ($currentItem -and -not $currentItem.DesiredRunning -and (Get-PublicTunnelField $latestRecord 'PendingClose' $false)) { return }
        $observationStart = ConvertTo-InvariantDateTimeOffset ([string]$StateData['ObservationStartedUtc'])
        $lifecycleUpdated = ConvertTo-InvariantDateTimeOffset ([string](Get-PublicTunnelField $latestRecord 'LifecycleUpdatedUtc' ''))
        if ($observationStart -and $lifecycleUpdated -and $lifecycleUpdated -ge $observationStart) { return }
    }
    if ($PhysicalStartResult -or $StateData['OperationKind'] -eq 'stop') { $StateData.LifecycleUpdatedUtc = (Get-PublicTunnelUtcNow).ToString('o') }
    $StateData.SchemaVersion = 2
    if ($PhysicalStartResult -and -not $StateData.ContainsKey('LocalProbeBlocked')) { $StateData.LocalProbeBlocked = $false }
    if (-not $StateData.ContainsKey('MappingState')) { $StateData.MappingState = if ($StateData.Running) { 'open' } else { 'closed' } }
    if (-not $StateData.ContainsKey('AccessState')) { $StateData.AccessState = if ($StateData.HealthPhase -in @('Online','Degraded')) { 'verified' } elseif ($StateData.ErrorReason) { 'unreachable' } else { 'pending' } }
    if (-not $StateData.ContainsKey('CheckSource')) { $StateData.CheckSource = if ($StateData['Simulated']) { 'simulation' } else { 'local-public-path' } }
    if ($StateData.AccessState -eq 'verified' -and $StateData.LastCheckedUtc) { $StateData.LastSuccessUtc = $StateData.LastCheckedUtc }
    if ($currentItem -and $StateData['OperationKind'] -notin @('stop-intent','check') -and ($StateData['Running'] -or [int]$StateData['ProcessId'] -gt 0 -or $StateData.ContainsKey('ResourceKey'))) { Save-PublicTunnelPhysicalRecord -Context $Context -Item $currentItem -StateData $StateData }
    $rtPath = Join-Path $Context.DataRoot "public-tunnel-rt-$TunnelId.json"
    Write-AtomicConnectionText $rtPath (ConvertTo-Json -InputObject ([pscustomobject]$StateData) -Depth 32)
    $cacheKey = "$($Context.DataRoot)|$TunnelId"
    [void]$script:PublicTunnelItemRtCache.Remove($cacheKey)
    } finally { $writeLock.Dispose() }
}

function Get-PublicTunnelItemRuntimeSnapshot {
    param(
        $Context,
        $Item
    )
    $tunId = [string]$Item.Id
    $mInfo = Resolve-PublicTunnelItemMode -BaseUrl ([string]$Item.BaseUrl) -HasKey ([bool]$Item.HasKey)
    $defaultRes = [pscustomobject]@{
        TunnelId          = $tunId
        Mode              = $mInfo.Mode
        ModeLabel         = $mInfo.ModeLabel
        EffectiveUrl      = $mInfo.FixedUrl
        Running           = $false
        Status            = '未启动'
        HealthPhase       = 'Offline'
        PublicRttMs       = 0
        ErrorReason       = ''
        ProcessId         = 0
        VerifiedIngressIp = ''
        LastCheckedUtc    = ''
        DiedUnexpectedly  = $false
    }

    $rtPath = Join-Path $Context.DataRoot "public-tunnel-rt-$tunId.json"
    $rtSig = Get-FileStatToken $rtPath
    if ($rtSig -eq '0:0:0') {
        return $defaultRes
    }

    $logPath = Join-Path $Context.DataRoot "public-tunnel-$tunId.log"
    $logSig = Get-FileStatToken $logPath
    $cacheKey = "$($Context.DataRoot)|$tunId"
    $combinedSig = "$rtSig|$logSig|$($mInfo.Mode)|$($mInfo.FixedUrl)"

    if ($script:PublicTunnelItemRtCache.ContainsKey($cacheKey)) {
        $cachedEntry = $script:PublicTunnelItemRtCache[$cacheKey]
        if ($cachedEntry -and $cachedEntry.Sig -eq $combinedSig) {
            $cState = $cachedEntry.State
            if ($cState.ProcessId -gt 0) {
                $liveProc = Get-Process -Id $cState.ProcessId -ErrorAction SilentlyContinue
                $ticksOk = ($null -ne $liveProc) -and ($cachedEntry.StartTicks -le 0 -or $liveProc.StartTime.ToUniversalTime().Ticks -eq $cachedEntry.StartTicks)
                if ($ticksOk) {
                    return $cState
                }
                [void]$script:PublicTunnelItemRtCache.Remove($cacheKey)
            } else {
                return $cState
            }
        }
    }

    $saved = $null
    try {
        $saved = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $rtPath)
    } catch {
        return $defaultRes
    }
    if ($null -eq $saved) { return $defaultRes }

    $isSimulated = [bool]($saved.PSObject.Properties['Simulated'] -and $saved.Simulated)
    $savedPid = if ($saved.PSObject.Properties['ProcessId'] -and $null -ne $saved.ProcessId) { [int]$saved.ProcessId } else { 0 }
    $savedTicks = if ($saved.PSObject.Properties['StartTicks'] -and $null -ne $saved.StartTicks) { [long]$saved.StartTicks } else { 0L }
    $savedRunning = if ($saved.PSObject.Properties['Running'] -and $null -ne $saved.Running) { [bool]$saved.Running } else { $false }
    $savedEffUrl = if ($saved.PSObject.Properties['EffectiveUrl'] -and $saved.EffectiveUrl) { [string]$saved.EffectiveUrl } else { $mInfo.FixedUrl }
    $savedStatus = if ($saved.PSObject.Properties['Status'] -and $saved.Status) { [string]$saved.Status } else { '未启动' }
    $savedPhase = if ($saved.PSObject.Properties['HealthPhase'] -and $saved.HealthPhase) { [string]$saved.HealthPhase } else { 'Offline' }
    $savedRtt = if ($saved.PSObject.Properties['PublicRttMs'] -and $null -ne $saved.PublicRttMs) { [int]$saved.PublicRttMs } else { 0 }
    $savedErr = if ($saved.PSObject.Properties['ErrorReason'] -and $saved.ErrorReason) { [string]$saved.ErrorReason } else { '' }
    $savedIp = if ($saved.PSObject.Properties['VerifiedIngressIp'] -and $saved.VerifiedIngressIp) { [string]$saved.VerifiedIngressIp } else { '' }
    $savedChecked = if ($saved.PSObject.Properties['LastCheckedUtc'] -and $saved.LastCheckedUtc) { ConvertTo-IsoDateText $saved.LastCheckedUtc } else { '' }

    if ((-not $isSimulated) -and ($mInfo.Mode -in @('quick', 'cloudflare_key')) -and ($savedPid -gt 0)) {
        $proc = Get-Process -Id $savedPid -ErrorAction SilentlyContinue
        $alive = ($null -ne $proc) -and ($savedTicks -le 0 -or $proc.StartTime.ToUniversalTime().Ticks -eq $savedTicks)
        if (-not $alive) {
            $deadState = [pscustomobject]@{
                TunnelId          = $tunId
                Mode              = $mInfo.Mode
                ModeLabel         = $mInfo.ModeLabel
                EffectiveUrl      = $mInfo.FixedUrl
                Running           = $false
                Status            = '连接失败'
                HealthPhase       = 'Fault'
                PublicRttMs       = 0
                ErrorReason       = $(if ($savedErr) { $savedErr } else { '隧道进程已退出，请重新连接' })
                ProcessId         = 0
                VerifiedIngressIp = ''
                LastCheckedUtc    = $savedChecked
                DiedUnexpectedly  = $true
            }
            return $deadState
        }
        if (-not $savedRunning -or (-not $savedEffUrl)) {
            $logInfo = Read-SharedPublicTunnelLogSnippet -LogPath $logPath
            $effCandidate = if ($mInfo.FixedUrl) { $mInfo.FixedUrl } elseif ($savedEffUrl) { $savedEffUrl } else { $logInfo.DiscoveredUrl }
            if ($logInfo.Registered -and $effCandidate) {
                $savedRunning = $true
                $savedEffUrl = $effCandidate
                $savedStatus = '运行中'
                $savedPhase = 'Online'
                $savedErr = ''
            }
        }
        $liveRes = [pscustomobject]@{
            TunnelId          = $tunId
            Mode              = $mInfo.Mode
            ModeLabel         = $mInfo.ModeLabel
            EffectiveUrl      = $savedEffUrl
            Running           = $savedRunning
            Status            = $savedStatus
            HealthPhase       = $savedPhase
            PublicRttMs       = $savedRtt
            ErrorReason       = $savedErr
            ProcessId         = $proc.Id
            VerifiedIngressIp = $savedIp
            LastCheckedUtc    = $savedChecked
            DiedUnexpectedly  = $false
        }
        $script:PublicTunnelItemRtCache[$cacheKey] = @{
            Sig        = $combinedSig
            StartTicks = $savedTicks
            Record = $saved
            RecordSig = $rtSig
            State      = $liveRes
        }
        return $liveRes
    }

    $staticRes = [pscustomobject]@{
        TunnelId          = $tunId
        Mode              = $mInfo.Mode
        ModeLabel         = $mInfo.ModeLabel
        EffectiveUrl      = $(if ($savedEffUrl) { $savedEffUrl } else { $mInfo.FixedUrl })
        Running           = $savedRunning
        Status            = $savedStatus
        HealthPhase       = $savedPhase
        PublicRttMs       = $savedRtt
        ErrorReason       = $savedErr
        ProcessId         = $(if ($savedPid -gt 0 -and (-not $isSimulated)) { $savedPid } else { 0 })
        VerifiedIngressIp = $savedIp
        LastCheckedUtc    = $savedChecked
        DiedUnexpectedly  = $false
    }
    $script:PublicTunnelItemRtCache[$cacheKey] = @{
        Sig        = $combinedSig
        StartTicks = 0L
        Record = $saved
        RecordSig = $rtSig
        State      = $staticRes
    }
    return $staticRes
}

function Invoke-TailscaleCliFast {
    param(
        [string]$TailscaleExe,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 1500
    )
    if (-not $TailscaleExe -or -not (Test-Path -LiteralPath $TailscaleExe)) {
        return [pscustomobject]@{ TimedOut = $false; ExitCode = 127; StdOut = ''; StdErr = 'not_found' }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $quotedArgs = (@($Arguments | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' ')
    if ($TailscaleExe -match '\.(cmd|bat)$') {
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/d /s /c ""' + $TailscaleExe.Replace('"', '') + '"' + $(if ($quotedArgs) { ' ' + $quotedArgs } else { '' }) + '"'
    } else {
        $psi.FileName = $TailscaleExe
        $psi.Arguments = $quotedArgs
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    $proc = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        if (-not $proc) {
            return [pscustomobject]@{ TimedOut = $false; ExitCode = 1; StdOut = ''; StdErr = '' }
        }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            return [pscustomobject]@{ TimedOut = $true; ExitCode = -1; StdOut = ''; StdErr = 'timeout' }
        }
        [void]$outTask.Wait(300)
        [void]$errTask.Wait(300)
        return [pscustomobject]@{
            TimedOut = $false
            ExitCode = [int]$proc.ExitCode
            StdOut   = $(if ($outTask.IsCompleted) { [string]$outTask.Result } else { '' })
            StdErr   = $(if ($errTask.IsCompleted) { [string]$errTask.Result } else { '' })
        }
    } catch {
        return [pscustomobject]@{ TimedOut = $false; ExitCode = 1; StdOut = ''; StdErr = [string]$_.Exception.Message }
    } finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }
}

function Test-TailscaleControlPlaneFakeIp {
    if ($null -ne $script:TailscaleControlPlaneIpsOverride) {
        foreach ($ipItem in @($script:TailscaleControlPlaneIpsOverride)) {
            $s = ([string]$ipItem).Trim()
            if ($s.StartsWith('198.18.') -or $s.StartsWith('198.19.')) {
                return $true
            }
        }
        return $false
    }
    try {
        $dnsTask = [System.Net.Dns]::GetHostAddressesAsync('controlplane.tailscale.com')
        if ($dnsTask.Wait(600)) {
            foreach ($addr in @($dnsTask.Result)) {
                if ($null -ne $addr -and $addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    $ipStr = $addr.IPAddressToString
                    if ($ipStr.StartsWith('198.18.') -or $ipStr.StartsWith('198.19.')) {
                        return $true
                    }
                }
            }
        }
    } catch { }
    return $false
}

function Get-TailscaleOfflineErrorReason {
    param(
        [string]$TailscaleExe,
        $StatusObj = $null
    )
    if (Test-TailscaleControlPlaneFakeIp) {
        return 'Tailscale 被本机代理虚拟网卡 (Fake-IP) 拦截，请将 +.tailscale.com 与 +.ts.net 加入代理 Fake-IP 绕过列表'
    }
    $backendState = if ($StatusObj -and $StatusObj.PSObject.Properties['BackendState']) { [string]$StatusObj.BackendState } else { '' }
    $isLoggedOut = ($backendState -eq 'NeedsLogin')
    if ((-not $isLoggedOut) -and $StatusObj -and $StatusObj.PSObject.Properties['AuthURL'] -and ([string]$StatusObj.AuthURL).Trim()) {
        $isLoggedOut = $true
    }
    if ((-not $isLoggedOut) -and $TailscaleExe) {
        $prefsRes = Invoke-TailscaleCliFast -TailscaleExe $TailscaleExe -Arguments @('debug', 'prefs') -TimeoutMs 1000
        if ($prefsRes.StdOut -and $prefsRes.StdOut.Trim()) {
            $prefsTxt = $prefsRes.StdOut.Trim()
            try {
                $prefsObj = ConvertFrom-JsonCompat -Json $prefsTxt
                if ($prefsObj -and $prefsObj.PSObject.Properties['LoggedOut'] -and [bool]$prefsObj.LoggedOut) {
                    $isLoggedOut = $true
                }
            } catch {
                if ($prefsTxt -match '"LoggedOut"\s*:\s*true') {
                    $isLoggedOut = $true
                }
            }
        }
    }
    if ($isLoggedOut) {
        return '本机 Tailscale 尚未登录，请在右下角托盘打开 Tailscale 登录'
    }
    return '本机 Tailscale 当前未连接官方服务器，请检查网络后重试'
}

function Find-LocalTailscalePublicUrl {
    param(
        $Context,
        [string]$TailscalePath = ''
    )
    $selfUrl = Get-TailscaleFunnelSelfUrl -TailscalePath $TailscalePath -Context $Context
    if ($selfUrl) {
        return [pscustomobject]([ordered]@{
            ok          = $true
            url         = [string]$selfUrl
            errorReason = ''
        })
    }

    $diagWarning = ''
    $tsExe = Resolve-TailscaleClientPath -TailscalePath $TailscalePath -Context $Context
    if ($tsExe) {
        $stRes = Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('status', '--json') -TimeoutMs 1500
        $stObj = $null
        if ($stRes.StdOut -and $stRes.StdOut.Trim()) {
            try { $stObj = ConvertFrom-JsonCompat -Json $stRes.StdOut.Trim() } catch { $stObj = $null }
        }
        $backendState = if ($stObj -and $stObj.PSObject.Properties['BackendState']) { [string]$stObj.BackendState } else { '' }
        if ($backendState -ne 'Running') {
            $diagWarning = Get-TailscaleOfflineErrorReason -TailscaleExe $tsExe -StatusObj $stObj
        }
        if ($stObj) {
            $candDns = ''
            if ($stObj.PSObject.Properties['Self'] -and $stObj.Self -and $stObj.Self.PSObject.Properties['DNSName'] -and $stObj.Self.DNSName) {
                $candDns = ([string]$stObj.Self.DNSName).Trim().TrimEnd('.')
            }
            if ((-not $candDns) -and $stObj.PSObject.Properties['CertDomains'] -and $stObj.CertDomains -and @($stObj.CertDomains).Count -gt 0) {
                $candDns = ([string]@($stObj.CertDomains)[0]).Trim().TrimEnd('.')
            }
            if ($candDns -and $candDns -like '*.ts.net') {
                try {
                    $normFound = ConvertTo-PublicMcpUrl "https://$candDns/"
                    return [pscustomobject]([ordered]@{
                        ok          = $true
                        url         = $normFound
                        errorReason = $diagWarning
                    })
                } catch { }
            }
        }
    }

    # Fallback: check existing *.ts.net URLs in public-tunnels.json or credential-profiles.json
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        foreach ($it in @($pool.Items)) {
            if ($it.BaseUrl) {
                $h = try { ([Uri]$it.BaseUrl).Host.ToLowerInvariant() } catch { '' }
                if ($h -like '*.ts.net') {
                    return [pscustomobject]([ordered]@{
                        ok          = $true
                        url         = (ConvertTo-PublicMcpUrl $it.BaseUrl)
                        errorReason = $diagWarning
                    })
                }
            }
        }
    } catch { }

    try {
        $profs = Get-ConnectionProfiles $Context
        foreach ($p in @($profs.Profiles)) {
            if ($p.BaseUrl) {
                $h = try { ([Uri]$p.BaseUrl).Host.ToLowerInvariant() } catch { '' }
                if ($h -like '*.ts.net') {
                    return [pscustomobject]([ordered]@{
                        ok          = $true
                        url         = (ConvertTo-PublicMcpUrl $p.BaseUrl)
                        errorReason = $diagWarning
                    })
                }
            }
        }
    } catch { }

    $finalErr = if ($diagWarning) {
        $diagWarning
    } elseif (-not $tsExe) {
        '本机未安装 Tailscale 客户端'
    } else {
        '未能检测到本机 Tailscale 域名，请先登录 Tailscale 并在网页后台开启 HTTPS'
    }
    return [pscustomobject]([ordered]@{
        ok          = $false
        url         = ''
        errorReason = $finalErr
    })
}

function Start-PublicTunnelItem {
    param(
        $Context,
        [string]$TunnelId = 'pub_builtin_quick',
        [int]$Port = 8766,
        [string]$ClientPath = '',
        [string]$TailscalePath = '',
        [switch]$SkipDesiredStateUpdate
    )
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $cleanId = if ($TunnelId -and $TunnelId.Trim()) { $TunnelId.Trim() } else { 'pub_builtin_quick' }
    $pool = Get-PublicTunnelsPool -Context $Context
    $item = $pool.Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
    if (-not $item) {
        throw "找不到指定的公网隧道 ($cleanId)。"
    }

    if (-not $SkipDesiredStateUpdate) {
        Set-PublicTunnelItemDesiredRunning -Context $Context -TunnelId $cleanId -DesiredRunning $true
        $item = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
    }

    $resourceKey = Get-PublicTunnelResourceKey $item
    $resourceLock = $null
    $lifecycleLock = $null
    $operationVersion = [long]$item.OperationVersion
    $opLockPath = Join-Path $Context.DataRoot "public-tunnel-op-$cleanId.lock"
    $opLock = Enter-PublicTunnelFileLock -Path $opLockPath

    try {
        $lifecycleLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnel-lifecycle.lock')
        $resourceLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot "public-tunnel-resource-$resourceKey.lock")
        $latestItem = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $cleanId } | Select-Object -First 1
        if ((-not $latestItem) -or (-not $latestItem.DesiredRunning) -or [long]$latestItem.OperationVersion -ne $operationVersion -or ($SkipDesiredStateUpdate -and (-not $latestItem.AutoRecover))) {
            if ($latestItem) { return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $latestItem) }
            throw '该公网隧道已删除或操作已被新的选择取消。'
        }
        $item = $latestItem
        Assert-PublicTunnelResourceCompatible -Context $Context -Item $item -Port $Port
        $isIsolatedCtx = [bool]($Context -and ($Context.Isolated -or ([string]$Context.DataRoot -match 'connection-test-')))
        $hasEdgeOverride = ($script:PublicMcpEdgeProbeOverride -is [scriptblock])

        $ownState = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
        if ($ownState.PendingClose) {
            $resumed = Copy-PublicTunnelRuntimeData (Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $cleanId)
            $resumed.OperationVersion=$operationVersion; $resumed.PendingClose=$false; $resumed.Operation='idle'; $resumed.OperationKind='start'
            $resumed.ErrorReason=''; $resumed.NextCheckUtc=''
            Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData $resumed
            $ownState = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
        }
        if ($ownState.Running -and $item.Mode -in @('quick','cloudflare_key')) { return $ownState }
        $reusable = Get-PublicTunnelReusableProcess -Context $Context -Item $item -Port $Port
        if ($reusable) {
            $copy = Copy-PublicTunnelRuntimeData $reusable
            $copy.TunnelId = $cleanId
            $copy.ModeLabel = $item.ModeLabel
            $copy.ResourceKey = $resourceKey
            $copy.OperationVersion = $operationVersion
            $copy.OperationKind = 'start'; $copy.PendingClose = $false
            $copy.EffectiveUrl = if ($item.BaseUrl) { $item.BaseUrl } else { [string]$reusable.EffectiveUrl }
            $copy.Running = $true; $copy.MappingState = 'open'; $copy.AccessState = 'pending'; $copy.HealthPhase = 'Connecting'
            $copy.Operation = 'idle'; $copy.ErrorReason = ''; $copy.LastCheckedUtc = ''; $copy.CheckSource = ''
            Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData $copy
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
        }
        # An owned stale process may be replaced only after resource ownership was checked.
        $prevRt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
        if ($prevRt.Running -and $prevRt.Mode -in @('quick','cloudflare_key') -and $prevRt.EffectiveUrl -and ($item.Mode -eq 'quick' -or $prevRt.EffectiveUrl -eq $item.BaseUrl)) { return $prevRt }
        if ($prevRt.ProcessId -gt 0) {
            $previousRecord = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $cleanId
            Stop-PublicTunnelOwnedProcess -ProcessId $prevRt.ProcessId -StartTicks ([long](Get-PublicTunnelField $previousRecord 'StartTicks' 0))
        }

        $fixedUrl = if ($item.BaseUrl -and ([string]$item.BaseUrl).Trim()) { ConvertTo-PublicMcpUrl ([string]$item.BaseUrl) } else { '' }
        $cleanKey = if ($item.PlainKey -and ([string]$item.PlainKey).Trim()) { ([string]$item.PlainKey).Trim() } else { '' }
        $mInfo = Resolve-PublicTunnelItemMode -BaseUrl $fixedUrl -HasKey ([bool]($cleanKey.Length -gt 0))
        $mode = $mInfo.Mode

        # Ensure local Shield (:8766) is open during real non-isolated runs
        if ((-not $isIsolatedCtx) -and (-not $ClientPath) -and (-not $TailscalePath)) {
            try {
                if (-not (Test-LocalUrlPortOpen "http://127.0.0.1:$Port")) {
                    $settingsObj = Read-ConnectionSettings $Context
                    [void](Start-ReadOnlyShield $Context $settingsObj (Get-OfficialCoreEndpoint $settingsObj))
                }
            } catch { }
        }

        $nowIso = [DateTime]::UtcNow.ToString('o')

        # Case 1: (!$fixedUrl && !$cleanKey) -> Mode 'quick' ('免费临时隧道')
        if ($mode -eq 'quick') {
            if ($isIsolatedCtx -and (-not $ClientPath)) {
                $slug = ($cleanId -replace '[^a-zA-Z0-9-]', '-').Trim('-').ToLowerInvariant()
                if (-not $slug) { $slug = 'quick' }
                $simUrl = "https://sim-$slug.trycloudflare.com/mcp"
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId          = $cleanId
                    Mode              = 'quick'
                    ModeLabel         = '免费临时隧道'
                    ProcessId         = 0
                    StartTicks        = 0
                    Simulated         = $true
                    FixedUrl          = ''
                    EffectiveUrl      = $simUrl
                    Port              = $Port
                    Running           = $true
                    Status            = '运行中'
                    HealthPhase       = 'Online'
                    PublicRttMs       = 15
                    ErrorReason       = ''
                    VerifiedIngressIp = '203.0.113.10'
                    LastCheckedUtc    = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $cfExe = Resolve-CloudflaredClientPath -ClientPath $ClientPath -Context $Context
            if (-not $cfExe) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'quick'
                    ModeLabel      = '免费临时隧道'
                    ProcessId      = 0
                    StartTicks     = 0
                    FixedUrl       = ''
                    EffectiveUrl   = ''
                    Port           = $Port
                    Running        = $false
                    Status         = '连接失败'
                    HealthPhase    = 'Fault'
                    PublicRttMs    = 0
                    ErrorReason    = '免费临时隧道连接超时，请检查本机网络或代理设置'
                    LastCheckedUtc = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $logPath = Join-Path $Context.DataRoot "public-tunnel-$cleanId.log"
            Write-Utf8File -Path $logPath -Text ''
            $quotedLogPath = ConvertTo-NativeArgument $logPath
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = $cfExe
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proxyRes = Resolve-EffectiveOutboundProxyEnv -Context $Context
            foreach ($envKey in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY', 'no_proxy')) {
                $valStr = if ($proxyRes.Environment.ContainsKey($envKey)) { [string]$proxyRes.Environment[$envKey] } else { '' }
                if ($valStr -ne '') { $psi.EnvironmentVariables[$envKey] = $valStr }
                else { [void]$psi.EnvironmentVariables.Remove($envKey) }
            }
            $psi.EnvironmentVariables['TUNNEL_LOGFILE'] = $logPath
            $psi.Arguments = 'tunnel --no-autoupdate --protocol http2 --no-chunked-encoding --logfile ' + $quotedLogPath + ' --url http://127.0.0.1:' + $Port

            $proc = [Diagnostics.Process]::Start($psi)
            $procTicks = $proc.StartTime.ToUniversalTime().Ticks
            $pollDeadline = [DateTime]::UtcNow.AddMilliseconds(7500)
            $discoveredUrl = ''
            $registeredOk = $false

            while ([DateTime]::UtcNow -lt $pollDeadline) {
                Start-Sleep -Milliseconds 150
                if ($proc.HasExited) { break }
                $snip = Read-SharedPublicTunnelLogSnippet -LogPath $logPath
                if ($snip.DiscoveredUrl) { $discoveredUrl = $snip.DiscoveredUrl }
                if ($discoveredUrl -and $snip.Registered) {
                    $registeredOk = $true
                    break
                }
            }

            if ($discoveredUrl -and (-not $registeredOk) -and (-not $proc.HasExited)) {
                $probeQuick = Invoke-PublicTunnelSharedProbe -Url $discoveredUrl -Context $Context -TimeoutMs 1500
                if ($probeQuick -and $probeQuick.Reachable) {
                    $registeredOk = $true
                }
            }

            if ($registeredOk -and $discoveredUrl -and (-not $proc.HasExited)) {
                $quickNow = Get-PublicTunnelUtcNow
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'quick'
                    ModeLabel      = '免费临时隧道'
                    ProcessId      = $proc.Id
                    StartTicks     = $procTicks
                    FixedUrl       = ''
                    EffectiveUrl   = $discoveredUrl
                    Port           = $Port
                    Running        = $true
                    Status         = '运行中'
                    HealthPhase    = 'Online'
                    PublicRttMs    = 0
                    ErrorReason    = ''
                    LocalProbeBlocked = $false
                    LastCheckedUtc = $quickNow.ToString('o')
                    NextCheckUtc   = $quickNow.AddSeconds(60).ToString('o')
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            if (-not $proc.HasExited) {
                try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
            Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                TunnelId       = $cleanId
                Mode           = 'quick'
                ModeLabel      = '免费临时隧道'
                ProcessId      = 0
                StartTicks     = 0
                FixedUrl       = ''
                EffectiveUrl   = ''
                Port           = $Port
                Running        = $false
                Status         = '连接失败'
                HealthPhase    = 'Fault'
                PublicRttMs    = 0
                ErrorReason    = '免费临时隧道连接超时，请检查本机网络或代理设置'
                LastCheckedUtc = [DateTime]::UtcNow.ToString('o')
            }
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
        }

        # Case 2: ($cleanKey is non-empty) -> Mode 'cloudflare_key' ('Cloudflare 专线')
        if ($mode -eq 'cloudflare_key') {
            if (-not $fixedUrl) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'cloudflare_key'
                    ModeLabel      = 'Cloudflare 专线'
                    ProcessId      = 0
                    StartTicks     = 0
                    FixedUrl       = ''
                    EffectiveUrl   = ''
                    Port           = $Port
                    Running        = $false
                    Status         = '连接失败'
                    HealthPhase    = 'Fault'
                    PublicRttMs    = 0
                    ErrorReason    = '请先在编辑中填写该隧道对应的公网网址，以便生成连接地址'
                    LastCheckedUtc = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            if ($isIsolatedCtx -and (-not $ClientPath)) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId          = $cleanId
                    Mode              = 'cloudflare_key'
                    ModeLabel         = 'Cloudflare 专线'
                    ProcessId         = 0
                    StartTicks        = 0
                    Simulated         = $true
                    FixedUrl          = $fixedUrl
                    EffectiveUrl      = $fixedUrl
                    Port              = $Port
                    Running           = $true
                    Status            = '运行中'
                    HealthPhase       = 'Online'
                    PublicRttMs       = 15
                    ErrorReason       = ''
                    VerifiedIngressIp = '203.0.113.10'
                    LastCheckedUtc    = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $cfExe = Resolve-CloudflaredClientPath -ClientPath $ClientPath -Context $Context
            if (-not $cfExe) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'cloudflare_key'
                    ModeLabel      = 'Cloudflare 专线'
                    ProcessId      = 0
                    StartTicks     = 0
                    FixedUrl       = $fixedUrl
                    EffectiveUrl   = $fixedUrl
                    Port           = $Port
                    Running        = $false
                    Status         = '连接失败'
                    HealthPhase    = 'Fault'
                    PublicRttMs    = 0
                    ErrorReason    = '隧道启动凭证 Key 无效，或无法连接 Cloudflare 服务器'
                    LastCheckedUtc = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $logPath = Join-Path $Context.DataRoot "public-tunnel-$cleanId.log"
            Write-Utf8File -Path $logPath -Text ''
            $quotedLogPath = ConvertTo-NativeArgument $logPath
            $quotedCleanKey = ConvertTo-NativeArgument $cleanKey
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = $cfExe
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proxyRes = Resolve-EffectiveOutboundProxyEnv -Context $Context
            foreach ($envKey in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY', 'no_proxy')) {
                $valStr = if ($proxyRes.Environment.ContainsKey($envKey)) { [string]$proxyRes.Environment[$envKey] } else { '' }
                if ($valStr -ne '') { $psi.EnvironmentVariables[$envKey] = $valStr }
                else { [void]$psi.EnvironmentVariables.Remove($envKey) }
            }
            $psi.EnvironmentVariables['TUNNEL_LOGFILE'] = $logPath
            $psi.EnvironmentVariables['TUNNEL_TOKEN'] = $cleanKey
            $psi.Arguments = 'tunnel --no-autoupdate --protocol http2 --no-chunked-encoding --logfile ' + $quotedLogPath + ' run --token ' + $quotedCleanKey

            $proc = [Diagnostics.Process]::Start($psi)
            $procTicks = $proc.StartTime.ToUniversalTime().Ticks
            $pollDeadline = [DateTime]::UtcNow.AddMilliseconds(6000)
            $registeredOk = $false

            while ([DateTime]::UtcNow -lt $pollDeadline) {
                Start-Sleep -Milliseconds 150
                if ($proc.HasExited) { break }
                $snip = Read-SharedPublicTunnelLogSnippet -LogPath $logPath
                if ($snip.Registered) {
                    $registeredOk = $true
                    break
                }
            }

            if ($registeredOk -and (-not $proc.HasExited)) {
                $cfNow = Get-PublicTunnelUtcNow
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'cloudflare_key'
                    ModeLabel      = 'Cloudflare 专线'
                    ProcessId      = $proc.Id
                    StartTicks     = $procTicks
                    FixedUrl       = $fixedUrl
                    EffectiveUrl   = $fixedUrl
                    Port           = $Port
                    Running        = $true
                    Status         = '运行中'
                    HealthPhase    = 'Online'
                    PublicRttMs    = 0
                    ErrorReason    = ''
                    LocalProbeBlocked = $false
                    LastCheckedUtc = $cfNow.ToString('o')
                    NextCheckUtc   = $cfNow.AddSeconds(60).ToString('o')
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            if (-not $proc.HasExited) {
                try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
            Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                TunnelId       = $cleanId
                Mode           = 'cloudflare_key'
                ModeLabel      = 'Cloudflare 专线'
                ProcessId      = 0
                StartTicks     = 0
                FixedUrl       = $fixedUrl
                EffectiveUrl   = $fixedUrl
                Port           = $Port
                Running        = $false
                Status         = '连接失败'
                HealthPhase    = 'Fault'
                PublicRttMs    = 0
                ErrorReason    = '隧道启动凭证 Key 无效，或无法连接 Cloudflare 服务器'
                LastCheckedUtc = [DateTime]::UtcNow.ToString('o')
            }
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
        }

        # Case 3: ($fixedUrl host ends with .ts.net && !$cleanKey) -> Mode 'tailscale' ('Tailscale')
        if ($mode -eq 'tailscale') {
            if ($isIsolatedCtx -and (-not $TailscalePath) -and ($null -eq $script:TailscaleClientPathOverride) -and (-not $hasEdgeOverride)) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId          = $cleanId
                    Mode              = 'tailscale'
                    ModeLabel         = 'Tailscale'
                    ProcessId         = 0
                    StartTicks        = 0
                    Simulated         = $true
                    FixedUrl          = $fixedUrl
                    EffectiveUrl      = $fixedUrl
                    Port              = $Port
                    Running           = $true
                    Status            = '运行中'
                    HealthPhase       = 'Online'
                    PublicRttMs       = 15
                    ErrorReason       = ''
                    VerifiedIngressIp = '203.0.113.10'
                    LastCheckedUtc    = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $tsExe = Resolve-TailscaleClientPath -TailscalePath $TailscalePath -Context $Context
            if (-not $tsExe) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'tailscale'
                    ModeLabel      = 'Tailscale'
                    ProcessId      = 0
                    StartTicks     = 0
                    FixedUrl       = $fixedUrl
                    EffectiveUrl   = $fixedUrl
                    Port           = $Port
                    Running        = $false
                    Status         = '连接失败'
                    HealthPhase    = 'Fault'
                    PublicRttMs    = 0
                    ErrorReason    = '本机未安装 Tailscale 客户端'
                    LastCheckedUtc = $nowIso
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $mappingAlready = Get-TailscaleMappingObservation -Context $Context -Url $fixedUrl -Port $Port -TailscalePath $tsExe
            if ($mappingAlready.Conflict) { throw $mappingAlready.ErrorReason }
            if ($mappingAlready.Open -and $mappingAlready.TargetCorrect) {
                $edgeAlready = Invoke-PublicTunnelSharedProbe -Context $Context -Url $fixedUrl -TimeoutMs 11000 -Force:([bool]($prevRt.AccessState -eq 'unreachable' -and -not $SkipDesiredStateUpdate))
                $deferredAlready = [bool](Get-PublicTunnelField $edgeAlready 'Deferred' $false)
                $tsAlreadyNow = Get-PublicTunnelUtcNow
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey=$resourceKey; OperationVersion=$operationVersion; OperationKind='start'; PendingClose=$false
                    TunnelId=$cleanId; Mode='tailscale'; ModeLabel='Tailscale'; ProcessId=0; StartTicks=0
                    TailscalePath=$tsExe; FixedUrl=$fixedUrl; EffectiveUrl=$fixedUrl; Port=$Port
                    Running=$true; MappingState='open'; MappingCheckedUtc=$mappingAlready.CheckedUtc
                    AccessState=$(if($deferredAlready){'pending'}elseif($edgeAlready.Reachable){'verified'}else{'unreachable'})
                    HealthPhase=[string]$edgeAlready.Phase; PublicRttMs=[int]$edgeAlready.PublicRttMs
                    ErrorReason=''
                    LocalProbeBlocked=(-not $deferredAlready -and -not [bool]$edgeAlready.Reachable)
                    VerifiedIngressIp=[string]$edgeAlready.IngressIp
                    LastCheckedUtc=[string](Get-PublicTunnelField $edgeAlready 'LastCheckedUtc' $tsAlreadyNow.ToString('o'))
                    LastSuccessUtc=[string](Get-PublicTunnelField $edgeAlready 'LastSuccessUtc' '')
                    CheckSource=[string](Get-PublicTunnelField $edgeAlready 'CheckSource' '')
                    NextCheckUtc=$tsAlreadyNow.AddSeconds(60).ToString('o')
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $stRes = Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('status', '--json') -TimeoutMs 1500
            $stObj = $null
            if ($stRes.StdOut -and $stRes.StdOut.Trim()) {
                try { $stObj = ConvertFrom-JsonCompat -Json $stRes.StdOut.Trim() } catch { $stObj = $null }
            }
            $backendState = if ($stObj -and $stObj.PSObject.Properties['BackendState']) { [string]$stObj.BackendState } else { '' }
            if ($backendState -ne 'Running') {
                $tsErr = Get-TailscaleOfflineErrorReason -TailscaleExe $tsExe -StatusObj $stObj
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'tailscale'
                    ModeLabel      = 'Tailscale'
                    ProcessId      = 0
                    StartTicks     = 0
                    FixedUrl       = $fixedUrl
                    EffectiveUrl   = $fixedUrl
                    Port           = $Port
                    Running        = $false
                    Status         = '连接失败'
                    HealthPhase    = 'Fault'
                    PublicRttMs    = 0
                    ErrorReason    = $tsErr
                    LastCheckedUtc = [DateTime]::UtcNow.ToString('o')
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $mappingBefore = Get-TailscaleMappingObservation -Context $Context -Url $fixedUrl -Port $Port -TailscalePath $tsExe
            if (-not $mappingBefore.Known) {
                Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $cleanId -StateData @{
                    TunnelId=$cleanId; Mode='tailscale'; ModeLabel='Tailscale'; OperationVersion=$operationVersion
                    OperationKind='check'; ObservationStartedUtc=$nowIso; PendingClose=$false; Operation='idle'
                    TailscalePath=$tsExe; EffectiveUrl=$fixedUrl; Port=$Port; ProcessId=0; StartTicks=0
                    Running=$false; MappingState='unknown'; AccessState='pending'; HealthPhase='Fault'; LastCheckedUtc=''
                    MappingCheckedUtc=$mappingBefore.CheckedUtc; ErrorReason='无法核实当前 Tailscale 映射归属，未执行开启，请重新检查。'
                    NextCheckUtc=(Get-PublicTunnelUtcNow).AddSeconds(300).ToString('o')
                }
                throw '无法核实当前 Tailscale 映射归属，未执行开启，请重新检查。'
            }
            if ($mappingBefore.Conflict -or ($mappingBefore.Open -and (-not $mappingBefore.TargetCorrect))) { throw $mappingBefore.ErrorReason }
            $funRes = if ($mappingBefore.Open -and $mappingBefore.TargetCorrect) {
                [pscustomobject]@{ TimedOut = $false; ExitCode = 0 }
            } else {
                Invoke-TailscaleCliFast -TailscaleExe $tsExe -Arguments @('funnel', '--bg', "$Port") -TimeoutMs 3500
            }
            if ($funRes.TimedOut -or ($funRes.ExitCode -ne 0)) {
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId       = $cleanId
                    Mode           = 'tailscale'
                    ModeLabel      = 'Tailscale'
                    ProcessId      = 0
                    StartTicks     = 0
                    FixedUrl       = $fixedUrl
                    EffectiveUrl   = $fixedUrl
                    Port           = $Port
                    Running        = $false
                    Status         = '连接失败'
                    HealthPhase    = 'Fault'
                    PublicRttMs    = 0
                    ErrorReason    = 'Tailscale 尚未开启公网 Funnel 权限，请在 Tailscale 网页后台 DNS 页面开启 HTTPS 与 Funnel'
                    LastCheckedUtc = [DateTime]::UtcNow.ToString('o')
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            $edge = Invoke-PublicTunnelSharedProbe -Url $fixedUrl -Context $Context -TimeoutMs 11000 -Force:([bool]($prevRt.AccessState -eq 'unreachable' -and -not $SkipDesiredStateUpdate))
            $tsNow = Get-PublicTunnelUtcNow
            if ($edge -and $edge.Reachable) {
                $phase = if ($edge.Phase -eq 'Degraded') { 'Degraded' } else { 'Online' }
                Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                    TunnelId          = $cleanId
                    Mode              = 'tailscale'
                    ModeLabel         = 'Tailscale'
                    ProcessId         = 0
                    StartTicks        = 0
                    TailscalePath     = $tsExe
                    FixedUrl          = $fixedUrl
                    EffectiveUrl      = $fixedUrl
                    Port              = $Port
                    Running           = $true
                    Status            = '运行中'
                    HealthPhase       = $phase
                    PublicRttMs       = [int]$edge.PublicRttMs
                    ErrorReason       = ''
                    LocalProbeBlocked = $false
                    VerifiedIngressIp = [string]$edge.IngressIp
                    LastCheckedUtc    = $tsNow.ToString('o')
                    NextCheckUtc      = $tsNow.AddSeconds(60).ToString('o')
                }
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
            }

            Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                TunnelId       = $cleanId
                Mode           = 'tailscale'
                ModeLabel      = 'Tailscale'
                ProcessId      = 0
                StartTicks     = 0
                TailscalePath  = $tsExe
                FixedUrl       = $fixedUrl
                EffectiveUrl   = $fixedUrl
                Port           = $Port
                Running        = $true
                MappingState   = 'open'
                AccessState    = 'unreachable'
                Status         = '已开启 · 待外部访问验证'
                HealthPhase    = 'Fault'
                PublicRttMs    = 0
                ErrorReason    = ''
                LocalProbeBlocked = $true
                LastCheckedUtc = $tsNow.ToString('o')
                NextCheckUtc   = $tsNow.AddSeconds(60).ToString('o')
            }
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
        }

        # Case 4: ($fixedUrl non-.ts.net && !$cleanKey) -> Mode 'external_url' ('外部公网隧道')
        $edgeExt = Invoke-PublicTunnelSharedProbe -Url $fixedUrl -Context $Context -TimeoutMs 11000 -Force:([bool]($prevRt.AccessState -eq 'unreachable' -and -not $SkipDesiredStateUpdate))
        $extNow = Get-PublicTunnelUtcNow
        if ($edgeExt -and $edgeExt.Reachable) {
            $extPhase = if ($edgeExt.Phase -eq 'Degraded') { 'Degraded' } else { 'Online' }
            Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
                TunnelId          = $cleanId
                Mode              = 'external_url'
                ModeLabel         = '外部公网隧道'
                ProcessId         = 0
                StartTicks        = 0
                FixedUrl          = $fixedUrl
                EffectiveUrl      = $fixedUrl
                Port              = $Port
                Running           = $true
                Status            = '运行中'
                HealthPhase       = $extPhase
                PublicRttMs       = [int]$edgeExt.PublicRttMs
                ErrorReason       = ''
                LocalProbeBlocked = $false
                VerifiedIngressIp = [string]$edgeExt.IngressIp
                LastCheckedUtc    = $extNow.ToString('o')
                NextCheckUtc      = $extNow.AddSeconds(1800).ToString('o')
            }
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
        }

        Write-PublicTunnelItemRuntimeFile -PhysicalStartResult -Context $Context -TunnelId $cleanId -StateData @{
                    ResourceKey = $resourceKey
                    OperationVersion = $operationVersion
                    OperationKind = 'start'; PendingClose = $false
            TunnelId       = $cleanId
            Mode           = 'external_url'
            ModeLabel      = '外部公网隧道'
            ProcessId      = 0
            StartTicks     = 0
            FixedUrl       = $fixedUrl
            EffectiveUrl   = $fixedUrl
            Port           = $Port
            Running        = $false
            Status         = '连接失败'
            HealthPhase    = 'Fault'
            PublicRttMs    = 0
            ErrorReason    = '该公网网址当前无法连通本机工作台，请确认外部隧道工具已开启并指向 127.0.0.1:8766'
            LastCheckedUtc = $extNow.ToString('o')
            NextCheckUtc   = $extNow.AddSeconds(1800).ToString('o')
        }
        return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item -RefreshIntent)
    } finally {
        if ($resourceLock) { $resourceLock.Dispose() }
        if ($lifecycleLock) { $lifecycleLock.Dispose() }
        if ($opLock) { $opLock.Dispose() }
    }
}

function Stop-PublicTunnelItem {
    param($Context, [string]$TunnelId, [string]$TailscalePath = '', [switch]$SkipDesiredStateUpdate)
    [void](Invoke-PublicTunnelStop -Context $Context -TunnelId $TunnelId -TailscalePath $TailscalePath -SkipDesiredStateUpdate:$SkipDesiredStateUpdate)
}

function Stop-AllPublicTunnelItems {
    param(
        $Context,
        [switch]$PreserveDesiredState
    )
    $pool = Get-PublicTunnelsPool -Context $Context
    foreach ($it in @($pool.Items)) {
        $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $it
        if ($rt.Running -or $rt.ProcessId -gt 0 -or ((-not $PreserveDesiredState) -and $it.DesiredRunning)) {
            [void](Invoke-PublicTunnelStop -Context $Context -TunnelId $it.Id -SkipDesiredStateUpdate:$PreserveDesiredState -StopSharedResource:$PreserveDesiredState)
        }
    }
}

function Get-PublicTunnelItemsWithRuntime {
    param(
        $Context,
        $Settings = $null,
        [string[]]$EnabledPlatforms = $null,
        [switch]$DeepPublicProbe
    )
    $pool = Get-PublicTunnelsPool -Context $Context -Settings $Settings
    if ($null -eq $EnabledPlatforms) {
        $profState = Get-ConnectionProfiles $Context $Settings
        $EnabledPlatforms = @($profState.EnabledPlatforms | ForEach-Object { [string]$_ })
    }
    $selGem = [string]$pool.SelectedByPlatform['gemini']
    $selCla = [string]$pool.SelectedByPlatform['claude']

    $resultList = New-Object 'System.Collections.Generic.List[object]'
    foreach ($it in @($pool.Items)) {
        $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $it
        if ($DeepPublicProbe -and $it.DesiredRunning) {
            $rt = Update-PublicTunnelObservation -Context $Context -Item $it -Probe
        }

        $usedPlats = New-Object 'System.Collections.Generic.List[string]'
        if (($EnabledPlatforms -contains 'gemini') -and ($selGem -eq $it.Id)) {
            [void]$usedPlats.Add('gemini')
        }
        if (($EnabledPlatforms -contains 'claude') -and ($selCla -eq $it.Id)) {
            [void]$usedPlats.Add('claude')
        }

        [void]$resultList.Add([pscustomobject]([ordered]@{
            Id              = [string]$it.Id
            Name            = [string]$it.Name
            IsBuiltin       = [bool]$it.IsBuiltin
            BaseUrl         = [string]$it.BaseUrl
            EffectiveUrl    = [string]$rt.EffectiveUrl
            HasKey          = [bool]$it.HasKey
            MaskedKey       = [string]$it.MaskedKey
            Mode            = [string]$rt.Mode
            ModeLabel       = [string]$rt.ModeLabel
            Running         = [bool]$rt.Running
            Status          = [string]$rt.Status
            HealthPhase     = [string]$rt.HealthPhase
            PublicRttMs     = [int]$rt.PublicRttMs
            ErrorReason     = [string]$rt.ErrorReason
            ProcessId       = [int]$rt.ProcessId
            UsedByPlatforms = [string[]]@($usedPlats.ToArray())
            DesiredRunning  = [bool]$rt.DesiredRunning
            AutoRecover     = [bool]$rt.AutoRecover
            MappingState    = [string]$rt.MappingState
            AccessState     = [string]$rt.AccessState
            Operation       = [string]$rt.Operation
            OperationVersion = [long]$rt.OperationVersion
            LastCheckedUtc  = [string]$rt.LastCheckedUtc
            LastSuccessUtc  = [string]$rt.LastSuccessUtc
            CheckSource     = [string]$rt.CheckSource
            MappingCheckedUtc = [string]$rt.MappingCheckedUtc
            NextCheckUtc    = [string]$rt.NextCheckUtc
            CanStop         = [bool]$rt.CanStop
            SharedInUse     = [bool]$rt.SharedInUse
            IsStale         = [bool]$rt.IsStale
            LocalProbeBlocked = [bool]$rt.LocalProbeBlocked
        }))
    }

    return [pscustomobject]@{
        SelectedByPlatform = [pscustomobject]([ordered]@{
            gemini = $selGem
            claude = $selCla
        })
        PublicTunnels      = [object[]]@($resultList.ToArray())
    }
}

. (Join-Path $PSScriptRoot 'PublicTunnelReliability.ps1')

Export-ModuleMember -Function *-* -Alias *
