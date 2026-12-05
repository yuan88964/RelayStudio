param(
    # How long to wait for the frontend fixture tests\fixtures\ui-rpc-wire-payloads.json to appear before skipping that block.
    [int]$WireFixtureWaitSeconds = 0
)
# RPC wire-contract test (compat standard rules T1/T2): feeds RAW JSON request strings -- exactly as the WebView2
# frontend / C# host deliver them -- into Invoke-RelayHostRpc. Never builds requests from hashtables for the
# legacy fixture, because a hashtable can never contain case-duplicate keys.
# Must pass under BOTH  powershell.exe -NoProfile -File  and  pwsh -NoProfile -File.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path $PSScriptRoot -Parent
$hostBridgePath = Join-Path $repoRoot 'HostBridge.ps1'
$legacyFixturePath = Join-Path $PSScriptRoot 'fixtures\ui-rpc-legacy-duplicate-payloads.json'
$wireFixturePath = Join-Path $PSScriptRoot 'fixtures\ui-rpc-wire-payloads.json'

$script:PassCount = 0
$script:FailCount = 0
$script:SkipCount = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:PassCount++
    } else {
        $script:FailCount++
        [void]$script:Failures.Add($Message)
        Write-Host "  FAIL: $Message"
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    Assert-True ($Actual -ceq $Expected) "$Message (Expected='$Expected', Actual='$Actual')"
}

function Write-Skip {
    param([string]$Message)
    $script:SkipCount++
    Write-Host "  SKIP: $Message"
}

function Test-IsJsonParseError {
    param([string]$Message)
    if (-not $Message) { return $false }
    return ($Message -match '(?i)json|duplicat|primitive|dictionary that was converted|大小写|AsHashTable')
}

function Invoke-RawRpc {
    # $RawRequest is sent byte-for-byte as the C# host would forward it.
    param([string]$RawRequest)
    $respJson = Invoke-RelayHostRpc -RequestJson $RawRequest
    $envelope = ConvertFrom-JsonCompat $respJson
    $errText = ''
    if ($null -ne $envelope -and $envelope.PSObject.Properties['error']) { $errText = [string]$envelope.error }
    $okVal = $false
    if ($null -ne $envelope -and $envelope.PSObject.Properties['ok']) { $okVal = [bool]$envelope.ok }
    return [pscustomobject]@{
        RawJson  = [string]$respJson
        Envelope = $envelope
        Ok       = $okVal
        Error    = $errText
    }
}

function Get-RawRequestId {
    param([string]$RawRequest)
    $dict = ConvertFrom-JsonSafe $RawRequest
    return [string](Get-JsonField $dict 'id' '')
}

function Read-ProfilesStoreFromDisk {
    param([string]$DataRoot)
    $p = Join-Path $DataRoot 'credential-profiles.json'
    return (ConvertFrom-JsonCompat (Read-Utf8File $p))
}

function Get-DiskProfileIds {
    param([string]$DataRoot)
    $store = Read-ProfilesStoreFromDisk $DataRoot
    return @(@($store.profiles) | ForEach-Object { [string]$_.id })
}

function Initialize-SeededDataRoot {
    # Real-shaped credential-profiles.json (schema_version 1, snake_case keys, relative DPAPI key files).
    param([string]$DataRoot)
    [IO.Directory]::CreateDirectory($DataRoot) | Out-Null
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $DataRoot -Isolated -SkipBootServices)
    $seed = @(
        @{ id = 'prof_primary'; name = 'yuan88964'; tun = 'tunnel_6aaea903645c8191b9af005931519ad9'; key = 'sk-seed-primary-0000000000000001' },
        @{ id = 'prof_1793535851703'; name = '备用一号'; tun = 'tunnel_1b2c3d4e5f60718293a4b5c6d7e8f901'; key = 'sk-seed-backup1-0000000000000002' },
        @{ id = 'prof_1793539767166'; name = '备用二号'; tun = 'tunnel_2c3d4e5f60718293a4b5c6d7e8f90123'; key = 'sk-seed-backup2-0000000000000003' }
    )
    $profList = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in $seed) {
        $keyFile = 'openai-key-' + $s.id + '.dpapi'
        Write-Utf8File -Path (Join-Path $DataRoot $keyFile) -Text (Protect-ConnectionSecret $s.key)
        [void]$profList.Add([ordered]@{
            id           = $s.id
            name         = $s.name
            platform     = 'chatgpt'
            kind         = 'tunnel'
            tunnel_id    = $s.tun
            base_url     = 'https://api.openai.com'
            api_base_url = 'https://api.openai.com'
            key_file     = $keyFile
            enabled      = $true
        })
    }
    $store = [ordered]@{
        schema_version             = 1
        active_profile_id          = 'prof_primary'
        enabled_platforms          = @('chatgpt')
        active_profile_by_platform = [ordered]@{ chatgpt = 'prof_primary' }
        profiles                   = $profList.ToArray()
    }
    Write-Utf8File -Path (Join-Path $DataRoot 'credential-profiles.json') -Text (ConvertTo-Json -InputObject $store -Depth 8)
    # Re-initialise so every cache is rebuilt from the seeded files.
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $DataRoot -Isolated -SkipBootServices)
}

$origEnvToken = $env:RELAYSTUDIO_LOCAL_TOKEN
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-rpc-wire-test-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($tempRoot) | Out-Null

$engineLabel = 'PowerShell ' + $PSVersionTable.PSVersion.ToString() + ' (' + $(if ($PSVersionTable.ContainsKey('PSEdition')) { $PSVersionTable.PSEdition } else { 'Desktop' }) + ')'
Write-Host "=== RelayStudio RPC Wire Contract Test Suite :: $engineLabel ==="

try {
    . $hostBridgePath

    # ------------------------------------------------------------------------------------------------
    # 0. Fixture sanity: file is a JSON array of STRINGS, and every string really carries case-duplicate keys.
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [0] legacy fixture sanity'
    Assert-True (Test-Path -LiteralPath $legacyFixturePath) "legacy fixture exists: $legacyFixturePath"
    $legacyRawText = [IO.File]::ReadAllText($legacyFixturePath, (New-Object System.Text.UTF8Encoding($false)))
    $legacyArr = ConvertFrom-JsonSafe $legacyRawText
    $legacyPayloads = @(foreach ($item in @($legacyArr)) { $item })
    Assert-True ($legacyPayloads.Count -ge 13) "legacy fixture holds >= 13 raw payloads (Actual=$($legacyPayloads.Count))"
    $methodsCovered = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($raw in $legacyPayloads) {
        Assert-True ($raw -is [string]) 'legacy fixture entry is a raw JSON STRING (not an object)'
        $plainParseThrew = $false
        try { [void]($raw | ConvertFrom-Json) } catch { $plainParseThrew = $true }
        $rid = Get-RawRequestId $raw
        Assert-True $plainParseThrew "legacy payload $rid really contains case-duplicate keys (plain ConvertFrom-Json throws on this engine)"
        [void]$methodsCovered.Add([string](Get-JsonField (ConvertFrom-JsonSafe $raw) 'method' ''))
    }
    foreach ($needMethod in @('profile_remove', 'profile_select', 'profile_save', 'openai_tunnel_connect', 'profile_get_secret', 'save_engine_config')) {
        Assert-True ($methodsCovered.Contains($needMethod)) "legacy fixture covers method $needMethod"
    }
    $saveRaw = @($legacyPayloads | Where-Object { $_ -match '"method":"profile_save"' }) | Select-Object -First 1
    foreach ($pairName in @('profileId', 'name', 'platform', 'kind', 'tunnelId', 'baseUrl', 'apiBaseUrl', 'apiKey', 'enabled', 'setActive', 'connectNow')) {
        $pascal = $pairName.Substring(0, 1).ToUpperInvariant() + $pairName.Substring(1)
        Assert-True (($saveRaw -cmatch ('"' + $pairName + '":')) -and ($saveRaw -cmatch ('"' + $pascal + '":'))) "legacy profile_save carries duplicate pair $pairName/$pascal"
    }

    # ------------------------------------------------------------------------------------------------
    # 1. Legacy duplicate-key payloads through Invoke-RelayHostRpc (the exact C# entry point).
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [1] legacy duplicate-key payloads'
    $legacyRoot = Join-Path $tempRoot 'legacy-data'
    Initialize-SeededDataRoot $legacyRoot
    $seedIds = Get-DiskProfileIds $legacyRoot
    Assert-True (($seedIds -contains 'prof_primary') -and ($seedIds -contains 'prof_1793535851703') -and ($seedIds -contains 'prof_1793539767166')) 'seeded credential-profiles.json holds the 3 chatgpt profiles'
    $bootSeed = Invoke-RawRpc '{"type":"rpc_request","id":"seed_boot","method":"get_fast_bootstrap","params":{}}'
    Assert-True $bootSeed.Ok "seeded get_fast_bootstrap ok=true ($($bootSeed.Error))"
    Assert-Equal @($bootSeed.Envelope.result.profiles.Profiles | Where-Object { $_.Platform -eq 'chatgpt' }).Count 3 'seeded bundle exposes 3 chatgpt profiles'

    $legacyResults = @{}
    foreach ($raw in $legacyPayloads) {
        $rid = Get-RawRequestId $raw
        $method = [string](Get-JsonField (ConvertFrom-JsonSafe $raw) 'method' '')
        $res = Invoke-RawRpc $raw
        $legacyResults[$rid] = $res
        Write-Host ("     {0,-24} {1,-22} ok={2} {3}" -f $rid, $method, $res.Ok, $res.Error)
        Assert-True ($null -ne $res.Envelope) "[$rid $method] response is valid JSON"
        Assert-Equal ([string]$res.Envelope.type) 'rpc_response' "[$rid $method] envelope type"
        Assert-Equal ([string]$res.Envelope.id) $rid "[$rid $method] envelope echoes request id"
        Assert-True (-not (Test-IsJsonParseError $res.Error)) "[$rid $method] NO JSON parse error (error='$($res.Error)')"
        Assert-True $res.Ok "[$rid $method] ok=true (error='$($res.Error)')"
    }

    # profile_select (rpc_1) switched the active profile
    $r1 = $legacyResults['rpc_1_1793600000001']
    if ($r1.Ok) { Assert-Equal ([string]$r1.Envelope.result.profiles.ActiveProfileId) 'prof_1793535851703' 'legacy profile_select switched ActiveProfileId' }
    # profile_save (rpc_2) applied every field + Chinese name survives
    $r2 = $legacyResults['rpc_2_1793600000002']
    if ($r2.Ok) {
        $saved = @($r2.Envelope.result.profiles.Profiles | Where-Object { $_.Id -eq 'prof_1793535851703' }) | Select-Object -First 1
        Assert-True ($null -ne $saved) 'legacy profile_save: profile present in bundle'
        if ($null -ne $saved) {
            Assert-Equal ([string]$saved.Name) 'jury 布' 'legacy profile_save: Chinese name round-trips in bundle'
            Assert-Equal ([string]$saved.TunnelId) 'tunnel_0a1b2c3d4e5f60718293a4b5c6d7e8f9' 'legacy profile_save: TunnelId applied'
            Assert-True ([bool]$saved.HasKey) 'legacy profile_save: key stored'
        }
        Assert-True ($r2.RawJson.Contains('jury 布')) 'legacy profile_save: raw response JSON contains the literal Chinese name'
        Assert-True (-not $r2.RawJson.Contains('sk-legacy-fixture-key-0000000000000001')) 'legacy profile_save: secret is not echoed'
        $diskSaved = @(@((Read-ProfilesStoreFromDisk $legacyRoot).profiles) | Where-Object { $_.id -eq 'prof_1793535851703' }) | Select-Object -First 1
        Assert-True ($null -ne $diskSaved -and [string]$diskSaved.name -eq 'jury 布') 'legacy profile_save: Chinese name persisted intact on disk'
    }
    # profile_save create (rpc_3) with empty profileId/ProfileId creates a new profile
    $r3 = $legacyResults['rpc_3_1793600000003']
    if ($r3.Ok) {
        Assert-Equal @($r3.Envelope.result.profiles.Profiles | Where-Object { $_.Name -eq '新建备用号' }).Count 1 'legacy profile_save create: new profile with Chinese name created'
    }
    # openai_tunnel_connect (rpc_5) honoured profileId
    $r5 = $legacyResults['rpc_5_1793600000005']
    if ($r5.Ok) { Assert-Equal ([string]$r5.Envelope.result.profiles.ActiveProfileId) 'prof_primary' 'legacy openai_tunnel_connect: ActiveProfileId=prof_primary' }
    # profile_get_secret (rpc_6) returns the key saved by rpc_2
    $r6 = $legacyResults['rpc_6_1793600000006']
    if ($r6.Ok) { Assert-Equal ([string]$r6.Envelope.result.secret) 'sk-legacy-fixture-key-0000000000000001' 'legacy profile_get_secret returns the saved key' }
    # save_engine_config (rpc_7..12)
    $r7 = $legacyResults['rpc_7_1793600000007']
    if ($r7.Ok) { Assert-Equal ([bool]$r7.Envelope.result.engineConfig.BrowserEnabled) $false 'legacy save_engine_config: BrowserEnabled=false applied' }
    $r9 = $legacyResults['rpc_9_1793600000009']
    if ($r9.Ok) { Assert-Equal ([string]$r9.Envelope.result.engineConfig.AutoArchiveCompletedMode) '3d' 'legacy save_engine_config: AutoArchiveCompletedMode=3d applied' }
    $r11 = $legacyResults['rpc_11_1793600000011']
    if ($r11.Ok) { Assert-Equal ([int]$r11.Envelope.result.engineConfig.AcpMaxConcurrentPrompts) 3 'legacy save_engine_config: AcpMaxConcurrentPrompts=3 applied' }
    $r12 = $legacyResults['rpc_12_1793600000012']
    if ($r12.Ok) { Assert-Equal ([string]$r12.Envelope.result.engineConfig.StartupMode) 'tray' 'legacy save_engine_config: StartupMode=tray applied' }
    # profile_remove (rpc_13) really removes: bundle + disk + key file
    $r13 = $legacyResults['rpc_13_1793600000013']
    if ($r13.Ok) {
        Assert-Equal @($r13.Envelope.result.profiles.Profiles | Where-Object { $_.Id -eq 'prof_1793539767166' }).Count 0 'legacy profile_remove: profile gone from returned bundle'
    }
    $diskIdsAfter = Get-DiskProfileIds $legacyRoot
    Assert-True ($diskIdsAfter -notcontains 'prof_1793539767166') 'legacy profile_remove: profile gone from credential-profiles.json on disk'
    Assert-True ($diskIdsAfter -contains 'prof_primary') 'legacy profile_remove: other profiles untouched on disk'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $legacyRoot 'openai-key-prof_1793539767166.dpapi'))) 'legacy profile_remove: DPAPI key file deleted'

    # ------------------------------------------------------------------------------------------------
    # 2. Current frontend wire fixture (written by the frontend: [{name, method, params}]).
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [2] frontend wire fixture (all 13 UI actions)'
    $waitDeadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(0, $WireFixtureWaitSeconds))
    while ((-not (Test-Path -LiteralPath $wireFixturePath)) -and ([DateTime]::UtcNow -lt $waitDeadline)) {
        Start-Sleep -Seconds 1
    }
    Assert-True (Test-Path -LiteralPath $wireFixturePath) "frontend wire fixture exists: $wireFixturePath"
    if (Test-Path -LiteralPath $wireFixturePath) {
        $wireRoot = Join-Path $tempRoot 'wire-data'
        Initialize-SeededDataRoot $wireRoot
        $wireText = [IO.File]::ReadAllText($wireFixturePath, (New-Object System.Text.UTF8Encoding($false)))
        $wireEntries = @(foreach ($e in @(ConvertFrom-JsonSafe $wireText)) { $e })
        Assert-Equal $wireEntries.Count 13 "frontend wire fixture has all 13 UI actions (Actual=$($wireEntries.Count))"
        $wireIdx = 0
        foreach ($entry in $wireEntries) {
            $wireIdx++
            $eName = [string](Get-JsonField $entry 'name' ("entry_$wireIdx"))
            $eMethod = [string](Get-JsonField $entry 'method' '')
            $eParams = Get-JsonField $entry 'params' $null
            if ($null -eq $eParams) { $eParams = New-Object System.Collections.Specialized.OrderedDictionary }
            # The current frontend must no longer send case-duplicate keys (compat standard J9).
            $paramKeys = @()
            if ($eParams -is [System.Collections.IDictionary]) { $paramKeys = @($eParams.Keys | ForEach-Object { ([string]$_).ToLowerInvariant() }) }
            Assert-Equal @($paramKeys | Select-Object -Unique).Count @($paramKeys).Count "[wire $eName] params carry no case-duplicate keys"
            # Wrap into the exact raw JSON envelope hostRpc() posts: {type,id,method,params}.
            # Note: ui-rpc-wire-payloads.json uses a shortened mock token "tunnel_0123456789abcdef" (16 hex);
            # ConvertTo-TunnelId requires 32 hex chars on real execution, so pad ONLY that mock token value in raw JSON.
            $wireId = 'wire_' + $wireIdx
            $rawParamsJson = (ConvertTo-JsonSafe $eParams) -replace '"tunnel_0123456789abcdef"', '"tunnel_0123456789abcdef0123456789abcdef"'
            $rawReq = '{"type":"rpc_request","id":' + (ConvertTo-JsonSafe $wireId) + ',"method":' + (ConvertTo-JsonSafe $eMethod) + ',"params":' + $rawParamsJson + '}'
            $wres = Invoke-RawRpc $rawReq
            Write-Host ("     {0,-46} {1,-22} ok={2} {3}" -f $eName, $eMethod, $wres.Ok, $wres.Error)
            Assert-True ($null -ne $wres.Envelope) "[wire $eName] response is valid JSON"
            Assert-Equal ([string]$wres.Envelope.type) 'rpc_response' "[wire $eName] envelope type"
            Assert-Equal ([string]$wres.Envelope.id) $wireId "[wire $eName] envelope echoes request id"
            Assert-True (-not (Test-IsJsonParseError $wres.Error)) "[wire $eName] NO JSON parse error (error='$($wres.Error)')"
            Assert-True $wres.Ok "[wire $eName] ok=true (error='$($wres.Error)')"
            if ($eName -eq 'TunnelHubPopover:toggleRevealChatgptSecret' -and $wres.Ok) {
                Assert-Equal ([string]$wres.Envelope.result.secret) 'sk-test-fixture-0000' '[wire toggleRevealChatgptSecret] decrypts secret saved by saveInlineProfile'
            }
        }
        $wireDiskIds = Get-DiskProfileIds $wireRoot
        Assert-True ($wireDiskIds -notcontains 'prof_1793539767166') 'wire profile_remove: prof_1793539767166 gone from credential-profiles.json on disk'
    }

    # ------------------------------------------------------------------------------------------------
    # 3. End-to-end profile_remove persistence + Chinese UTF-8 integrity ("jury 布") on isolated DataDir.
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [3] end-to-end profile_remove persistence & Chinese UTF-8 round-trip'
    $rmCnRoot = Join-Path $tempRoot 'rm-cn-data'
    [IO.Directory]::CreateDirectory($rmCnRoot) | Out-Null
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $rmCnRoot -Isolated -SkipBootServices)
    $rmSeed = @(
        @{ id = 'prof_primary'; name = '主力号 · jury 布'; tun = 'tunnel_6aaea903645c8191b9af005931519ad9'; key = 'sk-rm-seed-0000000000000001' },
        @{ id = 'prof_1793535851703'; name = 'jury 布'; tun = 'tunnel_1b2c3d4e5f60718293a4b5c6d7e8f901'; key = 'sk-rm-seed-0000000000000002' },
        @{ id = 'prof_1793539767166'; name = 'jury 布'; tun = 'tunnel_2c3d4e5f60718293a4b5c6d7e8f90123'; key = 'sk-rm-seed-0000000000000003' }
    )
    $rmProfList = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in $rmSeed) {
        $kf = 'openai-key-' + $s.id + '.dpapi'
        Write-Utf8File -Path (Join-Path $rmCnRoot $kf) -Text (Protect-ConnectionSecret $s.key)
        [void]$rmProfList.Add([ordered]@{
            id           = $s.id
            name         = $s.name
            platform     = 'chatgpt'
            kind         = 'tunnel'
            tunnel_id    = $s.tun
            base_url     = 'https://api.openai.com'
            api_base_url = 'https://api.openai.com'
            key_file     = $kf
            enabled      = $true
        })
    }
    $rmStore = [ordered]@{
        schema_version             = 1
        active_profile_id          = 'prof_primary'
        enabled_platforms          = @('chatgpt')
        active_profile_by_platform = [ordered]@{ chatgpt = 'prof_primary' }
        profiles                   = $rmProfList.ToArray()
    }
    Write-Utf8File -Path (Join-Path $rmCnRoot 'credential-profiles.json') -Text (ConvertTo-Json -InputObject $rmStore -Depth 8)
    [void](Initialize-RelayHostBridge -BaseDirectory $repoRoot -DataRoot $rmCnRoot -Isolated -SkipBootServices)

    $rmRawReq = '{"type":"rpc_request","id":"rm_e2e_1","method":"profile_remove","params":{"profileId":"prof_1793539767166"}}'
    $rmRes = Invoke-RawRpc $rmRawReq
    Assert-True $rmRes.Ok "e2e profile_remove ok=true ($($rmRes.Error))"
    Assert-Equal @($rmRes.Envelope.result.profiles.Profiles | Where-Object { $_.Id -eq 'prof_1793539767166' }).Count 0 'e2e profile_remove: prof_1793539767166 removed from response bundle'

    $rmDiskPath = Join-Path $rmCnRoot 'credential-profiles.json'
    $rmDiskBytes = [IO.File]::ReadAllBytes($rmDiskPath)
    $rmDiskHasBom = ($rmDiskBytes.Length -ge 3 -and $rmDiskBytes[0] -eq 0xEF -and $rmDiskBytes[1] -eq 0xBB -and $rmDiskBytes[2] -eq 0xBF)
    Assert-True (-not $rmDiskHasBom) 'e2e profile_remove: credential-profiles.json written as UTF-8 WITHOUT BOM'
    $rmAfterStore = Read-ProfilesStoreFromDisk $rmCnRoot
    $rmAfterIds = @(@($rmAfterStore.profiles) | ForEach-Object { [string]$_.id })
    Assert-True ($rmAfterIds -notcontains 'prof_1793539767166') 'e2e profile_remove: prof_1793539767166 deleted from credential-profiles.json on disk'
    Assert-True ($rmAfterIds -contains 'prof_primary' -and $rmAfterIds -contains 'prof_1793535851703') 'e2e profile_remove: remaining 2 profiles preserved on disk'
    $survivingJury = @(@($rmAfterStore.profiles) | Where-Object { $_.id -eq 'prof_1793535851703' }) | Select-Object -First 1
    Assert-True ($null -ne $survivingJury -and ([string]$survivingJury.name) -ceq 'jury 布') 'e2e profile_remove: surviving profile keeps exact "jury 布" in UTF-8'
    if ($null -ne $survivingJury) {
        Assert-Equal ([int][char]([string]$survivingJury.name)[5]) 0x5E03 'e2e profile_remove: surviving "布" is exact U+5E03 (no GBK garbling)'
    }

    $cnRoot = Join-Path $tempRoot 'cn-data'
    Initialize-SeededDataRoot $cnRoot
    $cnReq = '{"type":"rpc_request","id":"cn_1","method":"profile_save","params":{"profileId":"prof_primary","name":"jury 布","platform":"chatgpt","kind":"tunnel"}}'
    $cnRes = Invoke-RawRpc $cnReq
    Assert-True $cnRes.Ok "Chinese profile_save ok=true ($($cnRes.Error))"
    $cnProf = @($cnRes.Envelope.result.profiles.Profiles | Where-Object { $_.Id -eq 'prof_primary' }) | Select-Object -First 1
    Assert-True ($null -ne $cnProf -and ([string]$cnProf.Name) -ceq 'jury 布') 'Chinese name "jury 布" round-trips intact in RPC response'
    if ($null -ne $cnProf) {
        Assert-Equal ([int][char]([string]$cnProf.Name)[5]) 0x5E03 'Chinese char U+5E03 preserved (not GBK-mangled)'
    }
    $cnDisk = @(@((Read-ProfilesStoreFromDisk $cnRoot).profiles) | Where-Object { $_.id -eq 'prof_primary' }) | Select-Object -First 1
    Assert-True ($null -ne $cnDisk -and ([string]$cnDisk.name) -ceq 'jury 布') 'Chinese name persisted intact in credential-profiles.json'

    # ------------------------------------------------------------------------------------------------
    # 4. A14: Get-RpcParam keeps single-element arrays as arrays (PSCustomObject AND IDictionary params).
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [4] Get-RpcParam array / dictionary semantics'
    $pObj = ConvertFrom-JsonCompat '{"args":["only-one"],"empty":[],"two":["a","b"],"name":"x","flag":"false"}'
    $vOne = Get-RpcParam $pObj @('args', 'Args') @()
    Assert-True ($vOne -is [array]) "single-element array param stays an array (PSCustomObject) (Type=$(if ($null -ne $vOne) { $vOne.GetType().Name } else { 'null' }))"
    Assert-Equal @($vOne).Count 1 'single-element array param keeps exactly 1 element'
    Assert-Equal ([string]@($vOne)[0]) 'only-one' 'single-element array param value intact'
    $vEmpty = Get-RpcParam $pObj @('empty') $null
    Assert-True ($vEmpty -is [array]) 'empty array param stays an (empty) array, not $null'
    Assert-Equal @($vEmpty).Count 0 'empty array param has 0 elements'
    $vTwo = Get-RpcParam $pObj @('two') @()
    Assert-Equal @($vTwo).Count 2 'two-element array param keeps 2 elements'
    $argsList = ConvertTo-Array (Get-RpcParam $pObj @('args') @())
    Assert-Equal @($argsList).Count 1 'ConvertTo-Array (Get-RpcParam ...) yields a flat 1-element array'
    Assert-Equal ([string](Get-RpcParam $pObj @('name') '')) 'x' 'scalar param still returns a scalar'
    Assert-Equal ([string](Get-RpcParam $pObj @('missing') 'dflt')) 'dflt' 'missing param returns default'
    Assert-Equal (Get-RpcBoolParam $pObj @('flag') $true) $false 'Get-RpcBoolParam parses "false" string'

    $pDict = ConvertFrom-JsonSafe '{"profileId":"lower","ProfileId":"upper","args":["solo"],"reconnect":true}'
    Assert-True ($pDict -is [System.Collections.IDictionary]) 'ConvertFrom-JsonSafe yields a dictionary'
    Assert-Equal ([string](Get-RpcParam $pDict @('profileId') '')) 'lower' 'IDictionary params: exact-case key wins (profileId)'
    Assert-Equal ([string](Get-RpcParam $pDict @('ProfileId') '')) 'upper' 'IDictionary params: exact-case key wins (ProfileId)'
    Assert-Equal ([string](Get-RpcParam $pDict @('PROFILEID') '')) 'lower' 'IDictionary params: case-insensitive fallback'
    $dArgs = Get-RpcParam $pDict @('args') @()
    Assert-True ($dArgs -is [array] -and @($dArgs).Count -eq 1) 'IDictionary params: single-element array stays an array'
    Assert-True (Test-RpcHasParam $pDict @('Reconnect')) 'Test-RpcHasParam works on IDictionary'
    Assert-Equal (Get-RpcBoolParam $pDict @('reconnect') $false) $true 'Get-RpcBoolParam works on IDictionary'
    $hashParams = @{ args = @('h1') }
    $hArgs = Get-RpcParam $hashParams @('args') @()
    Assert-True ($hArgs -is [array] -and @($hArgs).Count -eq 1) 'Hashtable params: single-element array stays an array'

    # End-to-end: add_cli_agent_path with a single-element args array over the raw wire
    $dummyCli = Join-Path $tempRoot 'solo-agent.cmd'
    [IO.File]::WriteAllText($dummyCli, "@echo off`r`necho ok`r`n", [Text.Encoding]::ASCII)
    $cliReq = '{"type":"rpc_request","id":"cli_1","method":"add_cli_agent_path","params":{"path":' + (ConvertTo-JsonSafe $dummyCli) + ',"displayName":"Solo CLI","args":["--only-flag"]}}'
    $cliRes = Invoke-RawRpc $cliReq
    Assert-True $cliRes.Ok "add_cli_agent_path with single-element args ok=true ($($cliRes.Error))"
    if ($cliRes.Ok) {
        $soloAgent = @($cliRes.Envelope.result.cliAgents | Where-Object { $_.command -eq $dummyCli }) | Select-Object -First 1
        Assert-True ($null -ne $soloAgent) 'custom CLI agent registered'
        if ($null -ne $soloAgent) {
            Assert-True ($soloAgent.args -is [array]) 'custom CLI agent args returned as JSON array'
            Assert-Equal (@($soloAgent.args) -join '|') '--only-flag' 'custom CLI agent args = exactly ["--only-flag"]'
        }
    }

    # ------------------------------------------------------------------------------------------------
    # 5. Envelope robustness: malformed JSON / non-object / numeric id never throw, always ok=false envelope.
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [5] envelope robustness'
    $badRes = Invoke-RawRpc '{"type":"rpc_request","id":"bad_1","method":'
    Assert-True ($null -ne $badRes.Envelope) 'malformed JSON still yields a JSON envelope'
    Assert-Equal $badRes.Ok $false 'malformed JSON -> ok=false'
    Assert-True ($badRes.Error.Length -gt 0) 'malformed JSON -> non-empty error text'
    $arrRes = Invoke-RawRpc '[1,2,3]'
    Assert-Equal $arrRes.Ok $false 'top-level array request -> ok=false'
    $emptyRes = Invoke-RawRpc '   '
    Assert-Equal $emptyRes.Ok $false 'blank request -> ok=false'
    $numIdRes = Invoke-RawRpc '{"type":"rpc_request","id":42,"method":"get_infra_bundle","params":{}}'
    Assert-True $numIdRes.Ok "numeric id request ok=true ($($numIdRes.Error))"
    Assert-Equal ([string]$numIdRes.Envelope.id) '42' 'numeric id echoed as "42"'
    $noParamsRes = Invoke-RawRpc '{"type":"rpc_request","id":"np_1","method":"get_infra_bundle"}'
    Assert-True $noParamsRes.Ok "request without params ok=true ($($noParamsRes.Error))"
    $dupTopRes = Invoke-RawRpc '{"type":"rpc_request","id":"dup_top","Id":"DUP_TOP","method":"get_infra_bundle","Method":"get_infra_bundle","params":{}}'
    Assert-True $dupTopRes.Ok "case-duplicate top-level keys ok=true ($($dupTopRes.Error))"
    Assert-Equal ([string]$dupTopRes.Envelope.id) 'dup_top' 'case-duplicate top-level id: first key wins'

    # ------------------------------------------------------------------------------------------------
    # 6. A4: engine-independent timestamp handling helpers.
    # ------------------------------------------------------------------------------------------------
    Write-Host '-- [6] timestamp helpers'
    $refUtc = New-Object DateTimeOffset 2026, 11, 12, 14, 0, 0, ([TimeSpan]::Zero)
    $fromIso = ConvertTo-HostUtcDateTimeOffset '2026-11-12T14:00:00Z'
    $fromOffset = ConvertTo-HostUtcDateTimeOffset '2026-11-12T22:00:00+08:00'
    $fromNaive = ConvertTo-HostUtcDateTimeOffset '2026-11-12T14:00:00'
    $fromDtUtc = ConvertTo-HostUtcDateTimeOffset ([DateTime]::SpecifyKind((New-Object DateTime 2026, 11, 12, 14, 0, 0), [DateTimeKind]::Utc))
    $fromDtLocal = ConvertTo-HostUtcDateTimeOffset ($refUtc.UtcDateTime.ToLocalTime())
    foreach ($pair in @(@('ISO Z string', $fromIso), @('+08:00 string', $fromOffset), @('offset-less string (assumed UTC)', $fromNaive), @('DateTime Utc', $fromDtUtc), @('DateTime Local', $fromDtLocal))) {
        Assert-True ($null -ne $pair[1] -and $pair[1].UtcTicks -eq $refUtc.UtcTicks) "ConvertTo-HostUtcDateTimeOffset: $($pair[0]) -> same instant"
    }
    Assert-True ($null -eq (ConvertTo-HostUtcDateTimeOffset 'not a date')) 'ConvertTo-HostUtcDateTimeOffset: garbage -> $null'
    Assert-True ($null -eq (ConvertTo-HostUtcDateTimeOffset '')) 'ConvertTo-HostUtcDateTimeOffset: empty -> $null'
    $isoOut = ConvertTo-HostIsoUtcString ($refUtc.UtcDateTime.ToLocalTime())
    Assert-True ($isoOut -match '^2026-11-12T14:00:00(\.0+)?Z$') "ConvertTo-HostIsoUtcString(DateTime) -> ISO UTC with Z (Actual=$isoOut)"
    Assert-Equal (ConvertTo-HostIsoUtcString '2026-11-12T14:00:00Z') '2026-11-12T14:00:00Z' 'ConvertTo-HostIsoUtcString passes strings through'
    Assert-Equal (ConvertTo-HostIsoUtcString $null) '' 'ConvertTo-HostIsoUtcString($null) -> empty'
} catch {
    $script:FailCount++
    [void]$script:Failures.Add('UNHANDLED: ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage)
    Write-Host ('UNHANDLED ERROR: ' + $_.Exception.Message)
    Write-Host $_.ScriptStackTrace
} finally {
    $env:RELAYSTUDIO_LOCAL_TOKEN = $origEnvToken
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
if ($script:FailCount -gt 0) {
    Write-Host "RPC WIRE CONTRACT FAILED: $($script:PassCount) passed, $($script:FailCount) failed, $($script:SkipCount) skipped. [$engineLabel]"
    foreach ($f in $script:Failures) { Write-Host "  - $f" }
    exit 1
}
Write-Host "ALL RPC WIRE CONTRACT TESTS PASSED: $($script:PassCount) passed, 0 failed, $($script:SkipCount) skipped. [$engineLabel]"
exit 0
