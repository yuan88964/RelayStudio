# Public tunnel state/observation contract. Loaded in the ConnectionManager module scope.
# No network I/O is performed by Get-PublicTunnelItemRuntimeState.

$script:PublicIngressReceiptCache = @{}

function Normalize-PublicIngressOriginKey {
    param([string]$Url)
    $text = ([string]$Url).Trim()
    if (-not $text) { return '' }
    try {
        $uri = [Uri]$text
        if ($uri.IsAbsoluteUri -and $uri.Scheme -and $uri.Authority) {
            return ($uri.Scheme.ToLowerInvariant() + '://' + $uri.Authority.ToLowerInvariant())
        }
    } catch { }
    return $text.TrimEnd('/').ToLowerInvariant()
}

function Test-PublicIngressReceiptRowFresh {
    param(
        $Row,
        [string]$SinceUtc = '',
        [int]$MaxAgeSec = 0
    )
    if (-not $Row) { return $false }
    $seenStr = ConvertTo-IsoDateText (Get-PublicTunnelField $Row 'last_seen_utc' '')
    $seenDate = ConvertTo-InvariantDateTimeOffset $seenStr
    if ($null -eq $seenDate) { return $false }
    $now = ConvertTo-InvariantDateTimeOffset (Get-PublicTunnelUtcNow)
    if ($null -eq $now) { $now = [DateTimeOffset]::UtcNow }
    $ageSec = ($now - $seenDate).TotalSeconds
    if ($ageSec -lt -300) { return $false }
    if ($MaxAgeSec -gt 0 -and $ageSec -gt $MaxAgeSec) { return $false }
    if ($SinceUtc) {
        $sinceDate = ConvertTo-InvariantDateTimeOffset $SinceUtc
        if ($null -ne $sinceDate -and $seenDate -lt $sinceDate) { return $false }
    }
    return $true
}

function Get-PublicTunnelExternalIngressReceipt {
    param(
        $Context,
        [string]$Url,
        [int]$MaxAgeSec = 0,
        [string]$SinceUtc = ''
    )
    if (-not $Context -or -not $Context.DataRoot -or -not $Url) { return $null }
    $normUrl = Normalize-PublicIngressOriginKey -Url $Url
    if (-not $normUrl) { return $null }

    $candidates = New-Object 'System.Collections.Generic.List[object]'

    $endpointKey = ''
    try { $endpointKey = Get-PublicTunnelEndpointKey -Url $Url } catch { $endpointKey = '' }
    if ($endpointKey) {
        $passivePath = Join-Path $Context.DataRoot "public-tunnel-passive-$endpointKey.json"
        $passiveSig = Get-FileStatToken $passivePath
        $passiveRow = $null
        $hasPassiveCache = $false
        if ($script:PublicIngressReceiptCache.ContainsKey($passivePath)) {
            $pEntry = $script:PublicIngressReceiptCache[$passivePath]
            if ($pEntry -and $pEntry.Token -eq $passiveSig) {
                $passiveRow = $pEntry.Row
                $hasPassiveCache = $true
            }
        }
        if (-not $hasPassiveCache) {
            if ($passiveSig -and (Test-Path -LiteralPath $passivePath)) {
                try {
                    $rawPassive = [IO.File]::ReadAllText($passivePath, [Text.Encoding]::UTF8)
                    $passiveRow = $rawPassive | ConvertFrom-Json -ErrorAction Stop
                } catch {
                    $passiveRow = $null
                }
            }
            $script:PublicIngressReceiptCache[$passivePath] = @{ Token = $passiveSig; Row = $passiveRow }
        }
        if ($passiveRow -and (Test-PublicIngressReceiptRowFresh -Row $passiveRow -SinceUtc $SinceUtc -MaxAgeSec $MaxAgeSec)) {
            $recOrigin = Normalize-PublicIngressOriginKey -Url ([string](Get-PublicTunnelField $passiveRow 'public_origin' ''))
            if (-not $recOrigin -or $recOrigin -eq $normUrl) {
                [void]$candidates.Add($passiveRow)
            }
        }
    }

    $path = Join-Path $Context.DataRoot 'public-ingress-receipts.json'
    $sig = Get-FileStatToken $path
    $cached = $null
    if ($script:PublicIngressReceiptCache.ContainsKey($path)) {
        $entry = $script:PublicIngressReceiptCache[$path]
        if ($entry -and $entry.Token -eq $sig) { $cached = $entry.Receipts }
    }
    if ($null -eq $cached) {
        $map = @{}
        if ($sig -and (Test-Path -LiteralPath $path)) {
            try {
                $raw = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
                $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
                $receiptsObj = if ($parsed -and $parsed.PSObject.Properties['receipts']) { $parsed.receipts } else { $null }
                if ($receiptsObj) {
                    foreach ($prop in $receiptsObj.PSObject.Properties) {
                        $k = Normalize-PublicIngressOriginKey -Url ([string]$prop.Name)
                        if ($k) { $map[$k] = $prop.Value }
                    }
                }
            } catch {
                $map = @{}
            }
        }
        $script:PublicIngressReceiptCache[$path] = @{ Token = $sig; Receipts = $map }
        $cached = $map
    }
    if ($cached -and $cached.ContainsKey($normUrl)) {
        $legacyRow = $cached[$normUrl]
        if ($legacyRow -and (Test-PublicIngressReceiptRowFresh -Row $legacyRow -SinceUtc $SinceUtc -MaxAgeSec $MaxAgeSec)) {
            [void]$candidates.Add($legacyRow)
        }
    }

    if ($candidates.Count -eq 0) { return $null }
    $best = $candidates[0]
    if ($candidates.Count -gt 1) {
        $bestDate = ConvertTo-InvariantDateTimeOffset (ConvertTo-IsoDateText (Get-PublicTunnelField $best 'last_seen_utc' ''))
        for ($i = 1; $i -lt $candidates.Count; $i++) {
            $cand = $candidates[$i]
            $candDate = ConvertTo-InvariantDateTimeOffset (ConvertTo-IsoDateText (Get-PublicTunnelField $cand 'last_seen_utc' ''))
            if ($null -ne $candDate -and ($null -eq $bestDate -or $candDate -gt $bestDate)) {
                $best = $cand
                $bestDate = $candDate
            }
        }
    }
    return $best
}

function Sync-PublicTunnelClosedResourceRecords {
    param($Context, [string]$ResourceKey, [switch]$IncludeDesired)
    foreach ($peer in @((Get-PublicTunnelsPool -Context $Context).Items)) {
        if ((-not $IncludeDesired -and $peer.DesiredRunning) -or (Get-PublicTunnelResourceKey $peer) -ne $ResourceKey) { continue }
        $saved = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $peer.Id
        if (-not $saved) { continue }
        $data = Copy-PublicTunnelRuntimeData $saved
        $data.ResourceKey=$ResourceKey; $data.OperationVersion=[long]$peer.OperationVersion
        $data.Running=$false; $data.MappingState='closed'; $data.AccessState='pending'; $data.HealthPhase='Offline'
        $data.ProcessId=0; $data.StartTicks=0; $data.SharedInUse=$false; $data.Operation='idle'; $data.ErrorReason=''; $data.LocalProbeBlocked=$false; $data.NextCheckUtc=''
        $data.OperationKind='stop'; $data.PendingClose=$false
        Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $peer.Id -StateData $data
    }
}

function Invoke-PublicTunnelResourceCleanup {
    param($Context, [int]$MaxFiles = 64)
    $pool = Get-PublicTunnelsPool -Context $Context
    $ids=@{}; $resourceKeys=@{}; $endpointKeys=@{}
    foreach ($item in @($pool.Items)) {
        $ids[[string]$item.Id]=$true
        $resourceKeys[(Get-PublicTunnelResourceKey $item)]=$true
        $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
        foreach ($url in @([string]$item.BaseUrl,[string]$rt.EffectiveUrl)) {
            if ($url) { try { $endpointKeys[(Get-PublicTunnelEndpointKey $url)]=$true } catch { } }
        }
    }
    $removed = 0; $visited = 0
    foreach ($file in @(Get-ChildItem -LiteralPath $Context.DataRoot -File -Filter 'public-tunnel-*' | Sort-Object LastWriteTimeUtc)) {
        if ($visited -ge $MaxFiles) { break }
        $delete = $false; $lockName = ''; $record=$null
        if ($file.Name -match '^public-tunnel-health-([a-f0-9]{32})\.json$') {
            $key=$Matches[1]; $delete=-not $endpointKeys.ContainsKey($key); $lockName="public-tunnel-health-$key.lock"
        } elseif ($file.Name -match '^public-tunnel-passive-([a-f0-9]{32})\.json$') {
            $key=$Matches[1]; $delete=-not $endpointKeys.ContainsKey($key); $lockName="public-tunnel-passive-$key.lock"
        } elseif ($file.Name -match '^public-tunnel-resource-([a-f0-9]{32})\.json$') {
            $key=$Matches[1]; $delete=-not $resourceKeys.ContainsKey($key); $lockName="public-tunnel-resource-$key.lock"
            if ($delete) {
                try { $record=ConvertFrom-JsonCompat -Json (Read-Utf8File $file.FullName) } catch { $delete=$false }
            }
        } elseif ($file.Name -match '^public-tunnel-rt-(.+)\.json$') {
            $id=$Matches[1]; $delete=-not $ids.ContainsKey($id); $lockName="public-tunnel-op-$id.lock"
            if ($delete) {
                try { $record=ConvertFrom-JsonCompat -Json (Read-Utf8File $file.FullName) } catch { $delete=$false }
            }
        } elseif ($file.Name -match '^public-tunnel-(.+)\.log$') {
            $id=$Matches[1]
            if ($ids.ContainsKey($id)) {
                if ($file.Length -gt 2MB) { [void](Limit-Utf8LogFile -Path $file.FullName -MaxBytes 2MB -TailCount 2000); $visited++ }
                continue
            }
            $delete = $file.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-7)
            $lockName="public-tunnel-op-$id.lock"
        }
        if (-not $delete) { continue }
        $visited++
        if ($record) {
            $pidValue=[int](Get-PublicTunnelField $record 'ProcessId' 0)
            if ($pidValue -gt 0) {
                $process=Get-Process -Id $pidValue -ErrorAction SilentlyContinue
                $ticks=[long](Get-PublicTunnelField $record 'StartTicks' 0)
                if ($process -and ($ticks -le 0 -or $process.StartTime.ToUniversalTime().Ticks -eq $ticks)) { continue }
            } elseif ((Get-PublicTunnelField $record 'Mode' '') -eq 'tailscale' -and (Get-PublicTunnelField $record 'Running' $false)) { continue }
        }
        $lock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot $lockName) -TryOnly
        if (-not $lock) { continue }
        try {
            $exclusive = $null
            try { $exclusive=[IO.File]::Open($file.FullName,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None) } catch { continue }
            finally { if($exclusive){$exclusive.Dispose()} }
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
            $removed++
        } catch { } finally { $lock.Dispose() }
        try { Remove-Item -LiteralPath (Join-Path $Context.DataRoot $lockName) -Force -ErrorAction Stop } catch { }
    }
    foreach ($key in @($script:PublicTunnelItemRtCache.Keys)) {
        if ($key.StartsWith("$($Context.DataRoot)|")) {
            $id=$key.Substring(([string]$Context.DataRoot).Length+1)
            if (-not $ids.ContainsKey($id)) { [void]$script:PublicTunnelItemRtCache.Remove($key) }
        }
    }
    if ($script:PublicDohIpCache.Count -gt 64) {
        foreach ($key in @($script:PublicDohIpCache.Keys | Sort-Object { $script:PublicDohIpCache[$_].CachedAtUtc } | Select-Object -First ($script:PublicDohIpCache.Count-64))) { [void]$script:PublicDohIpCache.Remove($key) }
    }
    return [pscustomobject]@{ RemovedCount=$removed; VisitedCount=$visited }
}

function Get-PublicTunnelResourceKey {
    param($Item)
    $identity = switch ([string]$Item.Mode) {
        'tailscale' { 'tailscale:https:443'; break }
        'cloudflare_key' { 'cloudflare:' + [string]$Item.PlainKey; break }
        'external_url' { 'external:' + ([string]$Item.BaseUrl).ToLowerInvariant(); break }
        default { 'process:' + [string]$Item.Id }
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity)))).Replace('-','').ToLowerInvariant().Substring(0,32) }
    finally { $sha.Dispose() }
}

function Read-PublicTunnelPhysicalRecord {
    param($Context, [string]$ResourceKey)
    $path = Join-Path $Context.DataRoot "public-tunnel-resource-$ResourceKey.json"
    if (Test-Path -LiteralPath $path) {
        try { return (ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)) } catch { }
    }
    return $null
}

function Save-PublicTunnelPhysicalRecord {
    param($Context, $Item, [hashtable]$StateData)
    if (-not $Item -or $Item.Mode -eq 'external_url') { return }
    $key = [string](Get-PublicTunnelField $StateData 'ResourceKey' '')
    if (-not $key) { $key = Get-PublicTunnelResourceKey $Item }
    $data = @{ ResourceKey=$key; Mode=[string]$Item.Mode }
    foreach ($name in @('ProcessId','StartTicks','Port','TailscalePath','EffectiveUrl','MappingState','Running','Simulated')) {
        if ($StateData.ContainsKey($name)) { $data[$name]=$StateData[$name] }
    }
    $previous = Read-PublicTunnelPhysicalRecord -Context $Context -ResourceKey $key
    foreach ($name in @('ProcessId','StartTicks','Port','TailscalePath','EffectiveUrl','Simulated')) {
        if (-not $data.ContainsKey($name) -and $previous -and $previous.PSObject.Properties[$name]) { $data[$name]=$previous.$name }
    }
    Write-AtomicConnectionText (Join-Path $Context.DataRoot "public-tunnel-resource-$key.json") (ConvertTo-Json -InputObject ([pscustomobject]$data) -Depth 5)
}

function Assert-PublicTunnelResourceCompatible {
    param($Context, $Item, [int]$Port)
    $key = Get-PublicTunnelResourceKey $Item
    $physical = Read-PublicTunnelPhysicalRecord -Context $Context -ResourceKey $key
    $savedPort = [int](Get-PublicTunnelField $physical 'Port' $Port)
    if ($physical -and (Get-PublicTunnelField $physical 'Running' $false) -and $savedPort -ne $Port) { throw '共享公网入口已指向其他本机端口，未修改原映射。' }
    if ($Item.Mode -eq 'tailscale' -and ([Uri]$Item.BaseUrl).Port -ne 443) { throw '此 Tailscale 连接方式当前只管理 HTTPS 443 映射，请使用对应入口。' }
    foreach ($peer in @((Get-PublicTunnelsPool -Context $Context).Items)) {
        if ($peer.Id -eq $Item.Id -or (Get-PublicTunnelResourceKey $peer) -ne $key) { continue }
        $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $peer
        if (-not $peer.DesiredRunning -and -not $rt.Running) { continue }
        if ($Item.Mode -eq 'tailscale' -and ([string]$Item.BaseUrl).ToLowerInvariant() -ne ([string]$peer.BaseUrl).ToLowerInvariant()) {
            throw '本机 Tailscale 443 映射正由另一配置使用，域名冲突；未关闭或修改另一条配置。'
        }
    }
}

function Get-PublicTunnelReusableProcess {
    param($Context, $Item, [int]$Port)
    if ($Item.Mode -notin @('quick','cloudflare_key')) { return $null }
    $record = Read-PublicTunnelPhysicalRecord -Context $Context -ResourceKey (Get-PublicTunnelResourceKey $Item)
    if (-not $record -or [int](Get-PublicTunnelField $record 'Port' $Port) -ne $Port) { return $null }
    $processId = [int](Get-PublicTunnelField $record 'ProcessId' 0)
    $ticks = [long](Get-PublicTunnelField $record 'StartTicks' 0)
    if ($processId -gt 0 -and $ticks -gt 0) {
        $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
        if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $ticks) { return $record }
    } elseif ($Context.Isolated -and (Get-PublicTunnelField $record 'Simulated' $false) -and (Get-PublicTunnelField $record 'Running' $false)) { return $record }
    return $null
}

function Assert-LegacyPublicTunnelOwnership {
    param($Context, [string]$Url = '', [string]$Token = '', [switch]$Stopping)
    if (-not (Test-Path -LiteralPath (Join-Path $Context.DataRoot 'public-tunnels.json'))) { return }
    $legacy = Get-PublicMcpTunnelState $Context
    $rawLegacy = $null
    $legacyPath = Join-Path $Context.DataRoot 'public-mcp-tunnel.json'
    if (Test-Path -LiteralPath $legacyPath) { try { $rawLegacy = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $legacyPath) } catch { } }
    $legacyMode = [string](Get-PublicTunnelField $rawLegacy 'Mode' ([string]$legacy.Mode))
    if (-not $Url) { $Url = [string](Get-PublicTunnelField $rawLegacy 'FixedUrl' (Get-PublicTunnelField $rawLegacy 'Url' ([string]$legacy.Url))) }
    $mode = if ($Token) { 'cloudflare_key' } elseif ($Url) { (Resolve-PublicTunnelItemMode -BaseUrl $Url).Mode } else { $legacyMode }
    foreach ($item in @((Get-PublicTunnelsPool -Context $Context).Items)) {
        $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
        if (-not $item.DesiredRunning -and (-not $rt.Running)) { continue }
        $same = ($mode -eq 'tailscale' -and $item.Mode -eq 'tailscale') -or ($Url -and ([string]$item.BaseUrl).ToLowerInvariant() -eq $Url.ToLowerInvariant()) -or ($Token -and $Token -ceq [string]$item.PlainKey)
        if ($Stopping -and $legacy.ProcessId -gt 0 -and $legacy.ProcessId -eq $rt.ProcessId) { $same = $true }
        if ($Stopping -and $legacyMode -eq 'cloudflared_named' -and $item.Mode -eq 'cloudflare_key') { $same = $true }
        if ($same) { throw '此公网入口由公网隧道列表中的配置保持开启；请在该列表中操作，旧连接入口不会关闭共享映射。' }
    }
}

function Get-PublicTunnelRemainingMs {
    param([Diagnostics.Stopwatch]$Watch, [int]$BudgetMs)
    return [Math]::Max(0, $BudgetMs - [int]$Watch.ElapsedMilliseconds)
}

$script:PublicTunnelAddressResolverOverride = $null
$script:PublicTunnelAddressProbeOverride = $null
$script:PublicTunnelClockOverride = $null
$script:PublicTunnelProxyProbeOverride = $null

function Set-PublicTunnelProbeTestOverrides {
    param([scriptblock]$Resolve = $null, [scriptblock]$ProbeAddress = $null, [scriptblock]$Clock = $null, [scriptblock]$ProxyProbe = $null)
    $script:PublicTunnelAddressResolverOverride = $Resolve
    $script:PublicTunnelAddressProbeOverride = $ProbeAddress
    $script:PublicTunnelClockOverride = $Clock
    $script:PublicTunnelProxyProbeOverride = $ProxyProbe
}

function Get-PublicTunnelUtcNow {
    if ($script:PublicTunnelClockOverride -is [scriptblock]) { return [DateTime](& $script:PublicTunnelClockOverride) }
    return [DateTime]::UtcNow
}

function Read-PublicTunnelHttpBody {
    param([byte[]]$Bytes, [int]$Length)
    $wire = [Text.Encoding]::GetEncoding(28591).GetString($Bytes,0,$Length)
    $separator = $wire.IndexOf("`r`n`r`n")
    if ($separator -lt 0) { throw 'incomplete_headers' }
    $headers = $wire.Substring(0,$separator)
    if ($headers -notmatch '^HTTP/1\.[01]\s+200\b') { throw 'unexpected_http_status' }
    $body = $wire.Substring($separator+4)
    if ($headers -match '(?im)^Transfer-Encoding:\s*chunked\s*$') {
        $decoded = New-Object IO.MemoryStream
        try {
            $pos = 0
            while ($pos -lt $body.Length) {
                $lineEnd = $body.IndexOf("`r`n",$pos)
                if ($lineEnd -lt 0) { throw 'incomplete_chunk' }
                $count = [Convert]::ToInt32(($body.Substring($pos,$lineEnd-$pos).Split(';')[0]),16)
                if ($count -eq 0) { break }
                if ($count -lt 0 -or $count -gt 16384 -or $lineEnd+2+$count -gt $body.Length) { throw 'invalid_chunk' }
                $part = [Text.Encoding]::GetEncoding(28591).GetBytes($body.Substring($lineEnd+2,$count))
                $decoded.Write($part,0,$part.Length)
                $pos = $lineEnd+2+$count+2
            }
            return [Text.Encoding]::UTF8.GetString($decoded.ToArray())
        } finally { $decoded.Dispose() }
    }
    return [Text.Encoding]::UTF8.GetString([Text.Encoding]::GetEncoding(28591).GetBytes($body))
}

function Invoke-PublicTunnelAddressProbe {
    param([Uri]$Uri, [string]$Address, [Diagnostics.Stopwatch]$Watch, [int]$BudgetMs)
    if ($script:PublicTunnelAddressProbeOverride -is [scriptblock]) {
        return (& $script:PublicTunnelAddressProbeOverride $Uri $Address (Get-PublicTunnelRemainingMs $Watch $BudgetMs))
    }
    $stage = 'connect'
    $tcp = New-Object Net.Sockets.TcpClient([Net.Sockets.AddressFamily]::InterNetwork)
    $ssl = $null
    $response = New-Object IO.MemoryStream
    try {
        $remaining = Get-PublicTunnelRemainingMs $Watch $BudgetMs
        if ($remaining -le 0) { throw 'deadline' }
        $connect = $tcp.ConnectAsync($Address,$Uri.Port)
        if (-not $connect.Wait([Math]::Min(5000,$remaining))) { throw 'connect_timeout' }
        $stage = 'tls'
        $remaining = Get-PublicTunnelRemainingMs $Watch $BudgetMs
        if ($remaining -le 0) { throw 'deadline' }
        $ssl = New-Object Net.Security.SslStream($tcp.GetStream(),$false)
        $handshake = $ssl.AuthenticateAsClientAsync($Uri.Host)
        if (-not $handshake.Wait([Math]::Min(5000,$remaining))) { throw 'tls_timeout' }
        $stage = 'response'
        $hostHeader = $Uri.Authority
        $request = "GET /.well-known/oauth-protected-resource HTTP/1.1`r`nHost: $hostHeader`r`nUser-Agent: RelayStudio-EdgeProbe/2.0`r`nAccept: application/json`r`nAccept-Encoding: identity`r`nConnection: close`r`n`r`n"
        $requestBytes = [Text.Encoding]::ASCII.GetBytes($request)
        $remaining = Get-PublicTunnelRemainingMs $Watch $BudgetMs
        if ($remaining -le 0 -or (-not $ssl.WriteAsync($requestBytes,0,$requestBytes.Length).Wait($remaining))) { throw 'response_timeout' }
        $buffer = New-Object byte[] 2048
        while ($response.Length -lt 16384) {
            $remaining = Get-PublicTunnelRemainingMs $Watch $BudgetMs
            if ($remaining -le 0) { throw 'deadline' }
            $read = $ssl.ReadAsync($buffer,0,[Math]::Min($buffer.Length,16384-[int]$response.Length))
            if (-not $read.Wait($remaining)) { throw 'response_timeout' }
            if ($read.Result -le 0) { break }
            $response.Write($buffer,0,$read.Result)
            $wire = [Text.Encoding]::GetEncoding(28591).GetString($response.ToArray())
            $separator = $wire.IndexOf("`r`n`r`n")
            if ($separator -ge 0) {
                $headers = $wire.Substring(0,$separator)
                if ($headers -match '(?im)^Content-Length:\s*(\d+)\s*$' -and $response.Length -ge ($separator+4+[int]$Matches[1])) { break }
                if ($headers -match '(?im)^Transfer-Encoding:\s*chunked\s*$' -and $wire.EndsWith("`r`n0`r`n`r`n")) { break }
            }
        }
        $stage = 'validation'
        $body = Read-PublicTunnelHttpBody -Bytes $response.ToArray() -Length ([int]$response.Length)
        $metadata = ConvertFrom-JsonCompat -Json $body
        $resource = [string](Get-PublicTunnelField $metadata 'resource' '')
        $expected = $Uri.GetLeftPart([UriPartial]::Authority) + '/mcp'
        if (-not $resource -or $resource.TrimEnd('/') -cne $expected) { throw 'unexpected_resource' }
        return [pscustomobject]@{ Reachable=$true; FailureStage=''; IngressIp=$Address; ErrorReason='' }
    } catch {
        return [pscustomobject]@{ Reachable=$false; FailureStage=$stage; IngressIp=$Address; ErrorReason=[string]$_.Exception.Message }
    } finally {
        if ($ssl) { $ssl.Dispose() }
        $tcp.Close()
        $response.Dispose()
    }
}

function Invoke-PublicTunnelProxyProbe {
    param([Uri]$Uri, [string]$ProxyUrl, [Diagnostics.Stopwatch]$Watch, [int]$StepTimeoutMs = 6500, [int]$BudgetMs = 11000)
    $remaining = Get-PublicTunnelRemainingMs $Watch $BudgetMs
    $effectiveTimeoutMs = [Math]::Min($StepTimeoutMs, $remaining)
    if ($effectiveTimeoutMs -le 0) {
        return [pscustomobject]@{ Reachable=$false; FailureStage='deadline'; IngressIp="proxy:$ProxyUrl"; ErrorReason='deadline' }
    }
    if ($script:PublicTunnelProxyProbeOverride -is [scriptblock]) {
        return (& $script:PublicTunnelProxyProbeOverride $Uri $ProxyUrl $effectiveTimeoutMs)
    }
    if (-not ('System.Net.Http.HttpClient' -as [type])) {
        Add-Type -AssemblyName System.Net.Http
    }
    try { [void](Enable-Tls12) } catch { }
    $handler = $null
    $client = $null
    $request = $null
    $response = $null
    $cts = $null
    try {
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.UseProxy = $true
        $handler.Proxy = New-Object System.Net.WebProxy($ProxyUrl, $false)
        $handler.AllowAutoRedirect = $false
        if ($handler.PSObject.Properties['AutomaticDecompression']) {
            $handler.AutomaticDecompression = ([System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate)
        }
        $client = New-Object System.Net.Http.HttpClient($handler)
        $client.Timeout = [TimeSpan]::FromMilliseconds([Math]::Max(500, $effectiveTimeoutMs))
        $probeUrl = $Uri.GetLeftPart([UriPartial]::Authority).TrimEnd('/') + '/.well-known/oauth-protected-resource'
        $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $probeUrl)
        [void]$request.Headers.TryAddWithoutValidation('User-Agent', 'RelayStudio-EdgeProbe/2.0')
        [void]$request.Headers.TryAddWithoutValidation('Accept', 'application/json')
        [void]$request.Headers.TryAddWithoutValidation('Accept-Encoding', 'identity')
        $cts = New-Object System.Threading.CancellationTokenSource ([Math]::Max(500, $effectiveTimeoutMs))
        $sendTask = $client.SendAsync($request, $cts.Token)
        if (-not $sendTask.Wait($effectiveTimeoutMs + 250)) {
            try { $cts.Cancel() } catch { }
            throw 'proxy_timeout'
        }
        $response = $sendTask.Result
        if ([int]$response.StatusCode -ne 200) { throw "unexpected_http_status_$([int]$response.StatusCode)" }
        $readTask = $response.Content.ReadAsStringAsync()
        $readBudget = [Math]::Max(250, (Get-PublicTunnelRemainingMs $Watch $BudgetMs))
        if (-not $readTask.Wait($readBudget)) { throw 'proxy_response_timeout' }
        $metadata = ConvertFrom-JsonCompat -Json $readTask.Result
        $resource = [string](Get-PublicTunnelField $metadata 'resource' '')
        $expected = $Uri.GetLeftPart([UriPartial]::Authority) + '/mcp'
        if (-not $resource -or $resource.TrimEnd('/') -cne $expected) { throw 'unexpected_resource' }
        return [pscustomobject]@{ Reachable=$true; FailureStage=''; IngressIp="proxy:$ProxyUrl"; ErrorReason='' }
    } catch {
        $msg = [string]$_.Exception.Message
        if ($_.Exception.InnerException -and $_.Exception.InnerException.Message) {
            $msg = [string]$_.Exception.InnerException.Message
        }
        return [pscustomobject]@{ Reachable=$false; FailureStage='proxy'; IngressIp="proxy:$ProxyUrl"; ErrorReason=$msg }
    } finally {
        if ($cts) { $cts.Dispose() }
        if ($response) { $response.Dispose() }
        if ($request) { $request.Dispose() }
        if ($client) { $client.Dispose() }
        if ($handler) { $handler.Dispose() }
    }
}

function Invoke-PublicTunnelEdgeProbe {
    param([string]$Url, $Context = $null, [int]$TimeoutMs = 11000, [int]$SlowThresholdMs = 5000)
    if ($script:PublicMcpEdgeProbeOverride -is [scriptblock]) { return (& $script:PublicMcpEdgeProbeOverride $Url $Context $TimeoutMs $SlowThresholdMs) }
    if ($Context -and ($Context.Isolated -or ([string]$Context.DataRoot -match 'connection-test-'))) {
        return [pscustomobject]@{ Reachable=$true; Phase='Online'; PublicRttMs=15; IngressIp='203.0.113.10'; FailureStage=''; Attempts=@() }
    }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $attempts = New-Object 'System.Collections.Generic.List[object]'
    $phase = 'target'
    try {
        $uri = [Uri](ConvertTo-PublicMcpUrl $Url)
        $isLoopback = ($uri.IsLoopback -or $uri.Host -in @('localhost', '127.0.0.1', '::1', '[::1]'))
        $skipProxyForDirectOverride = ($null -ne $script:PublicTunnelAddressResolverOverride -or $null -ne $script:PublicTunnelAddressProbeOverride) -and ($null -eq $script:PublicTunnelProxyProbeOverride)
        if (-not $isLoopback -and -not $skipProxyForDirectOverride) {
            $settingsObj = $null
            if ($Context) {
                try { $settingsObj = Read-ConnectionSettings -Context $Context } catch { $settingsObj = $null }
            }
            $proxyEnv = Resolve-EffectiveOutboundProxyEnv -Context $Context -Settings $settingsObj
            $proxyUrl = [string](Get-PublicTunnelField $proxyEnv 'ProxyUrl' '')
            if ($proxyUrl) {
                $phase = 'proxy'
                $proxyResult = Invoke-PublicTunnelProxyProbe -Uri $uri -ProxyUrl $proxyUrl -Watch $watch -StepTimeoutMs ([Math]::Min(6500, $TimeoutMs)) -BudgetMs $TimeoutMs
                [void]$attempts.Add([pscustomobject]@{ Address=[string]$proxyResult.IngressIp; Reachable=[bool]$proxyResult.Reachable; FailureStage=[string]$proxyResult.FailureStage })
                if ($proxyResult.Reachable) {
                    $elapsed = [Math]::Max(1, [int]$watch.ElapsedMilliseconds)
                    return [pscustomobject]@{ Reachable=$true; Phase=$(if($elapsed -gt $SlowThresholdMs){'Degraded'}else{'Online'}); PublicRttMs=$elapsed; IngressIp=[string]$proxyResult.IngressIp; FailureStage=''; Attempts=@($attempts.ToArray()) }
                }
                $phase = [string]$proxyResult.FailureStage
            }
        }
        $phase = 'dns'
        $remaining = Get-PublicTunnelRemainingMs $watch $TimeoutMs
        if ($remaining -le 0) { throw 'deadline' }
        $ips = if ($script:PublicTunnelAddressResolverOverride -is [scriptblock]) {
            @(& $script:PublicTunnelAddressResolverOverride $uri.Host $remaining)
        } else {
            @(Resolve-PublicMcpDohIpv4List -HostName $uri.Host -Context $Context -TimeoutMs ([Math]::Min(1200,$remaining)) -DeadlineUtc ([DateTime]::UtcNow.AddMilliseconds([Math]::Min(3000,$remaining))))
        }
        foreach ($ip in @($ips | Select-Object -First 4)) {
            if ((Get-PublicTunnelRemainingMs $watch $TimeoutMs) -le 0) { $phase='deadline'; break }
            $result = Invoke-PublicTunnelAddressProbe -Uri $uri -Address $ip -Watch $watch -BudgetMs $TimeoutMs
            [void]$attempts.Add([pscustomobject]@{ Address=[string]$ip; Reachable=[bool]$result.Reachable; FailureStage=[string]$result.FailureStage })
            if ($result.Reachable) {
                $elapsed = [Math]::Max(1,[int]$watch.ElapsedMilliseconds)
                return [pscustomobject]@{ Reachable=$true; Phase=$(if($elapsed -gt $SlowThresholdMs){'Degraded'}else{'Online'}); PublicRttMs=$elapsed; IngressIp=[string]$ip; FailureStage=''; Attempts=@($attempts.ToArray()) }
            }
            $phase = [string]$result.FailureStage
        }
    } catch { }
    return [pscustomobject]@{ Reachable=$false; Phase='Offline'; PublicRttMs=0; IngressIp=''; FailureStage=$phase; Attempts=@($attempts.ToArray()); ElapsedMs=[int]$watch.ElapsedMilliseconds }
}

function Get-PublicTunnelEndpointKey {
    param([string]$Url)
    $canonical = (ConvertTo-PublicMcpUrl $Url).ToLowerInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($canonical)))).Replace('-','').ToLowerInvariant().Substring(0,32) }
    finally { $sha.Dispose() }
}

function Get-PublicTunnelProbeDelaySeconds {
    param([bool]$Success, [int]$Failures, [bool]$ConfigurationError = $false)
    if ($Success) { return 180 }
    if ($ConfigurationError) { return 300 }
    if ($Failures -le 1) { return 30 }
    if ($Failures -eq 2) { return 60 }
    if ($Failures -eq 3) { return 120 }
    return 300
}

function Invoke-PublicTunnelSharedProbe {
    param($Context, [string]$Url, [int]$TimeoutMs = 11000, [int]$SlowThresholdMs = 5000, [switch]$Force)
    $key = Get-PublicTunnelEndpointKey $Url
    $cachePath = Join-Path $Context.DataRoot "public-tunnel-health-$key.json"
    $lockPath = Join-Path $Context.DataRoot "public-tunnel-health-$key.lock"
    $cached = $null
    if (Test-Path -LiteralPath $cachePath) {
        try { $cached = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $cachePath) } catch { }
    }
    $now = Get-PublicTunnelUtcNow
    $due = ConvertTo-InvariantDateTimeOffset (Get-PublicTunnelField $cached 'NextCheckUtc' '')
    if (-not $Force -and $cached -and $null -ne $due -and $due -gt $now) { return $cached }
    $lock = Enter-PublicTunnelFileLock -Path $lockPath -TryOnly
    if (-not $lock) { return [pscustomobject]@{ Deferred=$true; FailureStage='in_progress'; Reachable=$false; Phase='Pending'; PublicRttMs=0; IngressIp='' } }
    $slot = $null
    try {
        if (-not $Force -and (Test-Path -LiteralPath $cachePath)) {
            try { $newCached = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $cachePath) } catch { $newCached = $null }
            $newDue = ConvertTo-InvariantDateTimeOffset (Get-PublicTunnelField $newCached 'NextCheckUtc' '')
            if ($newCached -and $null -ne $newDue -and $newDue -gt (Get-PublicTunnelUtcNow)) { return $newCached }
        }
        for ($n=0;$n -lt 2;$n++) {
            $slot = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot "public-tunnel-probe-slot-$n.lock") -TryOnly
            if ($slot) { break }
        }
        if (-not $slot) { return [pscustomobject]@{ Deferred=$true; FailureStage='capacity'; Reachable=$false; Phase='Pending'; PublicRttMs=0; IngressIp='' } }
        $edge = Invoke-PublicTunnelEdgeProbe -Url $Url -Context $Context -TimeoutMs $TimeoutMs -SlowThresholdMs $SlowThresholdMs
        $failures = if ($edge.Reachable) { 0 } else { 1+[int](Get-PublicTunnelField $cached 'ConsecutiveFailures' 0) }
        $now = Get-PublicTunnelUtcNow
        $result = [pscustomobject]@{
            Deferred=$false; Reachable=[bool]$edge.Reachable; Phase=[string]$edge.Phase; PublicRttMs=[int]$edge.PublicRttMs; IngressIp=[string]$edge.IngressIp
            FailureStage=[string](Get-PublicTunnelField $edge 'FailureStage' '')
            Attempts=@(Get-PublicTunnelField $edge 'Attempts' @())
            LastCheckedUtc=$now.ToString('o'); CheckSource=$(if($Context.Isolated){'simulation'}else{'local-public-path'})
            LastSuccessUtc=$(if($edge.Reachable){$now.ToString('o')}else{[string](Get-PublicTunnelField $cached 'LastSuccessUtc' '')})
            ConsecutiveFailures=$failures; NextCheckUtc=$now.AddSeconds((Get-PublicTunnelProbeDelaySeconds -Success ([bool]$edge.Reachable) -Failures $failures)).ToString('o')
        }
        Write-AtomicConnectionText $cachePath (ConvertTo-Json -InputObject $result -Depth 8)
        return $result
    } finally { if ($slot) { $slot.Dispose() }; $lock.Dispose() }
}

function Enter-PublicTunnelFileLock {
    param([string]$Path, [int]$TimeoutMs = 5000, [switch]$TryOnly)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { return [IO.File]::Open($Path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
        catch {
            if ($TryOnly) { return $null }
            if ($watch.ElapsedMilliseconds -ge $TimeoutMs) { throw '公网隧道正在操作中，请稍后重试。' }
            Start-Sleep -Milliseconds 20
        }
    } while ($true)
}

function Stop-PublicTunnelOwnedProcess {
    param([int]$ProcessId, [long]$StartTicks)
    if ($ProcessId -le 0) { return }
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $process) { return }
    if ($StartTicks -le 0 -or $process.StartTime.ToUniversalTime().Ticks -ne $StartTicks) { throw '隧道进程身份已变化，未关闭无法核实的进程。' }
    Stop-Process -Id $ProcessId -Force -ErrorAction Stop
}

function Set-PublicTunnelItemAutoRecover {
    param($Context, [string]$TunnelId, [bool]$AutoRecover)
    $lock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnels.lock')
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        if (-not ($pool.Items | Where-Object { $_.Id -eq $TunnelId })) { throw "找不到指定的公网隧道 ($TunnelId)。" }
        $rows = @(foreach ($it in $pool.Items) {
            $row = ConvertTo-SerializedPublicTunnelPoolItem -Item $it
            if ($it.Id -eq $TunnelId) { $row.auto_recover = $AutoRecover; $row.operation_version = [long]$it.OperationVersion + 1 }
            $row
        })
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $pool.SelectedByPlatform -SerializedItems $rows
    } finally { $lock.Dispose() }
    $item = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $TunnelId } | Select-Object -First 1
    return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item)
}

function Invoke-PublicTunnelStop {
    param($Context, [string]$TunnelId, [string]$TailscalePath = '', [switch]$SkipDesiredStateUpdate, [switch]$StopSharedResource, [switch]$RequireClosedIntent)
    if (-not $TunnelId) { return }
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    if (-not $SkipDesiredStateUpdate) {
        Set-PublicTunnelItemDesiredRunning -Context $Context -TunnelId $TunnelId -DesiredRunning $false
        $pendingItem = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $TunnelId } | Select-Object -First 1
        if ($pendingItem -and -not $pendingItem.DesiredRunning) {
            $pendingData = Copy-PublicTunnelRuntimeData (Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $TunnelId)
            $pendingData.TunnelId=$TunnelId; $pendingData.Mode=[string]$pendingItem.Mode; $pendingData.ModeLabel=[string]$pendingItem.ModeLabel
            if (-not $pendingData.ContainsKey('Running')) { $pendingData.Running=$false }
            if (-not $pendingData.ContainsKey('HealthPhase')) { $pendingData.HealthPhase='Offline' }
            if (-not $pendingData.ContainsKey('ErrorReason')) { $pendingData.ErrorReason='' }
            if (-not $pendingData.ContainsKey('LastCheckedUtc')) { $pendingData.LastCheckedUtc='' }
            if (-not $pendingData.ContainsKey('MappingState')) { $pendingData.MappingState=if($pendingItem.Mode -eq 'tailscale'){'unknown'}else{'closed'} }
            $pendingData.OperationVersion=[long]$pendingItem.OperationVersion
            $pendingData.PendingClose=($pendingItem.Mode -ne 'external_url')
            $pendingData.Operation=if($pendingData.PendingClose){'stopping'}else{'idle'}
            $pendingData.OperationKind='stop-intent'
            $pendingData.NextCheckUtc=if($pendingData.PendingClose){(Get-PublicTunnelUtcNow).ToString('o')}else{''}
            Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $pendingData
        }
    }
    $opLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot "public-tunnel-op-$TunnelId.lock")
    $resourceLock = $null
    $lifecycleLock = $null
    try {
        $lifecycleLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnel-lifecycle.lock')
        $item = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $TunnelId } | Select-Object -First 1
        if (-not $item) { return }
        $resourceKey = Get-PublicTunnelResourceKey $item
        $resourceLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot "public-tunnel-resource-$resourceKey.lock")
        $physical = Read-PublicTunnelPhysicalRecord -Context $Context -ResourceKey $resourceKey
        $saved = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $TunnelId
        $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
        if (((-not $SkipDesiredStateUpdate) -or $RequireClosedIntent) -and $item.DesiredRunning) { return $rt }
        if ($rt.MappingState -eq 'closed' -and $rt.ProcessId -le 0 -and -not (Get-PublicTunnelField $physical 'Running' $false) -and [int](Get-PublicTunnelField $physical 'ProcessId' 0) -le 0) {
            if (Get-PublicTunnelField $saved 'PendingClose' $false) {
                $closedData=Copy-PublicTunnelRuntimeData $saved
                $closedData.PendingClose=$false; $closedData.Operation='idle'; $closedData.OperationKind='stop'
                $closedData.OperationVersion=[long]$item.OperationVersion; $closedData.NextCheckUtc=''; $closedData.ErrorReason=''
                Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $closedData
            }
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item)
        }
        $data = Copy-PublicTunnelRuntimeData $saved
        $data.ResourceKey = $resourceKey
        $data.OperationVersion = [long]$item.OperationVersion
        $data.Operation = 'stopping'
        $data.OperationKind = 'stop'; $data.PendingClose = ($item.Mode -ne 'external_url')
        $data.NextCheckUtc = (Get-PublicTunnelUtcNow).AddSeconds(30).ToString('o')
        $data.Running = [bool]$rt.Running
        $data.MappingState = [string]$rt.MappingState
        $data.AccessState = [string]$rt.AccessState
        $data.ErrorReason = ''
        $otherUsers = @((Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -ne $TunnelId -and ($_.DesiredRunning -or (-not $_.IntentKnown)) -and (Get-PublicTunnelResourceKey $_) -eq $resourceKey })
        if ($otherUsers.Count -gt 0 -and -not $StopSharedResource) {
            $data.SharedInUse = $true
            $data.PendingClose = $false
            $data.Operation = 'idle'
            $data.NextCheckUtc = ''
            $data.ErrorReason = '此配置已停止保持开启；共享公网入口仍由其他配置使用。'
            Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $data
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item)
        }
        $data.SharedInUse = $false
        Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $data
        try {
            $ownedPid = if ($rt.ProcessId -gt 0) { $rt.ProcessId } else { [int](Get-PublicTunnelField $physical 'ProcessId' 0) }
            $ownedTicks = if ($rt.ProcessId -gt 0) { [long](Get-PublicTunnelField $saved 'StartTicks' 0) } else { [long](Get-PublicTunnelField $physical 'StartTicks' 0) }
            if ($ownedPid -gt 0) { Stop-PublicTunnelOwnedProcess -ProcessId $ownedPid -StartTicks $ownedTicks }
            if ($item.Mode -eq 'tailscale' -and (-not (Get-PublicTunnelField $saved 'Simulated' $false))) {
                $path = if ($TailscalePath) { $TailscalePath } else { [string](Get-PublicTunnelField $saved 'TailscalePath' '') }
                $exe = Resolve-TailscaleClientPath -TailscalePath $path -Context $Context
                if ($exe) {
                    $beforeStop = Get-TailscaleMappingObservation -Context $Context -Url $item.BaseUrl -Port ([int](Get-PublicTunnelField $saved 'Port' 8766)) -TailscalePath $exe
                    if ($beforeStop.Conflict) { throw $beforeStop.ErrorReason }
                    if (-not $beforeStop.Known) { $data.MappingState='unknown'; throw '无法核实当前 Tailscale 映射归属，未执行关闭，请重新检查。' }
                    $off = if ($beforeStop.Open) { Invoke-TailscaleCliFast -TailscaleExe $exe -Arguments @('funnel','--https=443','off') -TimeoutMs 2500 } else { [pscustomobject]@{ TimedOut=$false; ExitCode=0 } }
                    if ($off.TimedOut -or $off.ExitCode -ne 0) { throw 'Tailscale 未能关闭，公网入口可能仍然开放。' }
                    $check = Get-TailscaleMappingObservation -Context $Context -Url $item.BaseUrl -Port ([int](Get-PublicTunnelField $saved 'Port' 8766)) -TailscalePath $exe
                    if (-not $check.Known) { $data.MappingState='unknown'; throw '已请求关闭，但当前无法核实 Tailscale 映射实况，请重新检查。' }
                    if ($check.Open) { throw 'Tailscale 关闭后仍检测到公网映射。' }
                } elseif ($rt.MappingState -ne 'closed' -and (-not $Context.Isolated)) { throw '无法找到 Tailscale 客户端，不能确认公网入口已关闭。' }
            }
            if ($item.Mode -eq 'external_url' -and $rt.Running) {
                $data.ErrorReason = '已停止自动检查；此入口由外部工具管理，请在该工具中关闭映射。'
                $data.PendingClose = $false; $data.NextCheckUtc = ''
                $data.Operation = 'idle'
                Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $data
                return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item)
            }
            $data.Running = $false
            $data.PendingClose = $false
            $data.ProcessId = 0
            $data.StartTicks = 0
            $data.MappingState = 'closed'
            $data.AccessState = 'pending'
            $data.HealthPhase = 'Offline'
            $data.Operation = 'idle'
            $data.NextCheckUtc = ''
            $data.ErrorReason = ''
            $data.LocalProbeBlocked = $false
            Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $data
            Sync-PublicTunnelClosedResourceRecords -Context $Context -ResourceKey $resourceKey -IncludeDesired:$StopSharedResource
        } catch {
            $data.Operation = if ($data.PendingClose) { 'stopping' } else { 'idle' }
            $data.ErrorReason = [string]$_.Exception.Message
            Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $TunnelId -StateData $data
            throw
        }
        return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $item)
    } finally { if ($resourceLock) { $resourceLock.Dispose() }; if ($lifecycleLock) { $lifecycleLock.Dispose() }; $opLock.Dispose() }
}

function Set-PublicTunnelReconciledIntent {
    param($Context, [string]$TunnelId, [long]$ExpectedVersion, [bool]$DesiredRunning)
    $lock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnels.lock')
    try {
        $pool = Get-PublicTunnelsPool -Context $Context
        $rows = @(foreach ($it in $pool.Items) {
            $row = ConvertTo-SerializedPublicTunnelPoolItem -Item $it
            if ($it.Id -eq $TunnelId -and -not $it.IntentKnown -and [long]$it.OperationVersion -eq $ExpectedVersion) {
                $row.intent_known=$true; $row.desired_running=$DesiredRunning; $row.operation_version=[long]$it.OperationVersion+1
            }
            $row
        })
        Write-PublicTunnelsPoolPayload -Context $Context -SelectedByPlatform $pool.SelectedByPlatform -SerializedItems $rows
    } finally { $lock.Dispose() }
}

function Invoke-PublicTunnelMaintenance {
    param($Context, [int]$Port = 8766, [bool]$AllowRecovery = $true)
    [IO.Directory]::CreateDirectory($Context.DataRoot) | Out-Null
    $changed = $false; $checked = 0; $recovered = 0
    $errors = New-Object 'System.Collections.Generic.List[string]'
    $maintenanceLock = Enter-PublicTunnelFileLock -Path (Join-Path $Context.DataRoot 'public-tunnel-maintenance.lock') -TryOnly
    if (-not $maintenanceLock) { return [pscustomobject]@{ Changed=$false; CheckedCount=0; RecoveredCount=0; Errors=@() } }
    try {
        $cleanupPath = Join-Path $Context.DataRoot 'public-tunnel-maintenance.json'
        $cleanupDue = $true
        if (Test-Path -LiteralPath $cleanupPath) {
            try {
                $cleanupRecord = ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $cleanupPath)
                $cleanupTime = ConvertTo-InvariantDateTimeOffset $cleanupRecord.LastCleanupUtc
                $cleanupDue = ($null -eq $cleanupTime -or ((Get-PublicTunnelUtcNow)-$cleanupTime.UtcDateTime).TotalHours -ge 1)
            } catch { }
        }
        if ($cleanupDue) {
            [void](Invoke-PublicTunnelResourceCleanup -Context $Context -MaxFiles 64)
            Write-AtomicConnectionText $cleanupPath (ConvertTo-Json -InputObject @{ LastCleanupUtc=(Get-PublicTunnelUtcNow).ToString('o') })
        }
        $pool = Get-PublicTunnelsPool -Context $Context
        $candidates = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in @($pool.Items)) {
            $before = Get-PublicTunnelItemRuntimeState -Context $Context -Item $item
            $record = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $item.Id
            $legacy = [bool](-not $item.IntentKnown)
            $pendingClose = [bool](Get-PublicTunnelField $record 'PendingClose' $false) -and -not $item.DesiredRunning
            if (-not $item.DesiredRunning -and -not $legacy -and -not $pendingClose) { continue }
            $next = ConvertTo-InvariantDateTimeOffset $before.NextCheckUtc
            if ($null -ne $next -and $next -gt (Get-PublicTunnelUtcNow)) { continue }
            [void]$candidates.Add([pscustomobject]@{ Item=$item; Before=$before; PendingClose=$pendingClose; Legacy=$legacy; HadRecord=[bool](Get-PublicTunnelField $record 'LegacyHadRuntime' ([bool]$record)); Due=$(if($next){$next.UtcTicks}else{0L}) })
        }
        # One bounded observation per guardian tick. Oldest due wins, so a bad endpoint cannot starve the rest.
        foreach ($candidate in @($candidates | Sort-Object Due | Select-Object -First 1)) {
            $item = $candidate.Item; $before = $candidate.Before
            try {
                if ($candidate.PendingClose) {
                    $after = Invoke-PublicTunnelStop -Context $Context -TunnelId $item.Id -SkipDesiredStateUpdate -RequireClosedIntent
                    $changed = $true
                    $checked++
                    continue
                }
                $probeInBg = ([string]$item.Mode -eq 'external_url')
                $after = Update-PublicTunnelObservation -Context $Context -Item $item -Port $Port -Probe:$probeInBg -ForceProbe:$false
                $checked++
                if ($candidate.Legacy -and $after.MappingState -in @('open','closed') -and [bool](Get-PublicTunnelField (Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $item.Id) 'MappingObservedKnown' $false)) {
                    $reconciledDesired = [bool]($item.DesiredRunning -or ($candidate.HadRecord -and $after.MappingState -eq 'open'))
                    Set-PublicTunnelReconciledIntent -Context $Context -TunnelId $item.Id -ExpectedVersion ([long]$item.OperationVersion) -DesiredRunning $reconciledDesired
                    $item = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $item.Id } | Select-Object -First 1
                }
                if ($AllowRecovery -and $item.DesiredRunning -and $item.AutoRecover -and $after.MappingState -eq 'closed' -and $item.Mode -in @('tailscale','quick','cloudflare_key')) {
                    $after = Start-PublicTunnelItem -Context $Context -TunnelId $item.Id -Port $Port -SkipDesiredStateUpdate
                    if ($after.Running) { $recovered++ }
                }
                $changed = $changed -or $before.Running -ne $after.Running -or $before.AccessState -ne $after.AccessState -or $before.Status -ne $after.Status -or $before.LastCheckedUtc -ne $after.LastCheckedUtc
            } catch {
                [void]$errors.Add("$($item.Id): $($_.Exception.Message)")
                $data = Copy-PublicTunnelRuntimeData (Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $item.Id)
                $data.OperationVersion = [long]$item.OperationVersion
                $data.OperationKind = 'maintenance'
                $data.ErrorReason = [string]$_.Exception.Message
                $data.NextCheckUtc = (Get-PublicTunnelUtcNow).AddSeconds(300).ToString('o')
                if (-not $data.ContainsKey('Running')) { $data.Running = $false }
                if (-not $data.ContainsKey('HealthPhase')) { $data.HealthPhase = 'Fault' }
                try { Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $item.Id -StateData $data } catch { }
            }
        }
    } finally { $maintenanceLock.Dispose() }
    return [pscustomobject]@{ Changed=$changed; CheckedCount=$checked; RecoveredCount=$recovered; Errors=@($errors.ToArray()) }
}

function Read-PublicTunnelRuntimeRecord {
    param($Context, [string]$TunnelId)
    $path = Join-Path $Context.DataRoot "public-tunnel-rt-$TunnelId.json"
    $cacheKey = "$($Context.DataRoot)|$TunnelId"
    if ($script:PublicTunnelItemRtCache.ContainsKey($cacheKey)) {
        $entry = $script:PublicTunnelItemRtCache[$cacheKey]
        if ($entry.ContainsKey('RecordSig') -and $entry.RecordSig -eq (Get-FileStatToken $path)) { return $entry.Record }
    }
    if (Test-Path -LiteralPath $path) {
        try { return (ConvertFrom-JsonCompat -Json (Read-Utf8File -Path $path)) } catch { }
    }
    return $null
}

function Get-PublicTunnelField {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
    } elseif ($Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $Default
}

function Test-PublicTunnelLocalProbeOnlyError {
    param([string]$ErrorReason = '')
    if (-not $ErrorReason) { return $false }
    return ($ErrorReason -in @(
        '公网入口暂无法从本机检查路径访问',
        '无法访问公网入口',
        'Tailscale 公网映射已开启，但外部网络暂无法连通该域名'
    ) -or $ErrorReason -match '^公网入口暂无法从本机|^本机自测路径|^Tailscale 公网映射已开启，但外部网络暂无法连通')
}

function Get-PublicTunnelItemRuntimeState {
    param($Context, $Item, [switch]$RefreshIntent)
    if ($RefreshIntent) {
        $latest = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $Item.Id } | Select-Object -First 1
        if ($latest) { $Item = $latest }
    }
    $state = Get-PublicTunnelItemRuntimeSnapshot -Context $Context -Item $Item
    $saved = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId ([string]$Item.Id)
    $mapping = [string](Get-PublicTunnelField $saved 'MappingState' '')
    if (-not $mapping) {
        $mapping = if ($state.Running) { 'open' } elseif ($saved -and $state.Mode -eq 'tailscale') { 'unknown' } else { 'closed' }
    }
    if (-not $saved -and $Item.Mode -eq 'tailscale' -and -not [bool](Get-PublicTunnelField $Item 'IntentKnown' $false)) { $mapping='unknown' }
    if ($state.DiedUnexpectedly) { $mapping = 'closed' }
    $access = [string](Get-PublicTunnelField $saved 'AccessState' '')
    if (-not $access) { $access = if ($state.HealthPhase -in @('Online','Degraded')) { 'verified' } elseif ($saved -and $state.ErrorReason) { 'unreachable' } else { 'pending' } }
    $operation = [string](Get-PublicTunnelField $saved 'Operation' 'idle')
    $checked = [string]$state.LastCheckedUtc
    $lastSuccess = [string](Get-PublicTunnelField $saved 'LastSuccessUtc' '')
    if (-not $lastSuccess -and $access -eq 'verified') { $lastSuccess = $checked }
    $isManaged = ([string]$Item.Mode -in @('tailscale', 'quick', 'cloudflare_key'))
    $isSimulated = [bool](Get-PublicTunnelField $saved 'Simulated' $false)
    $localProbeBlocked = [bool](Get-PublicTunnelField $saved 'LocalProbeBlocked' $false)
    if ($isManaged -and $mapping -eq 'open' -and (Test-PublicTunnelLocalProbeOnlyError ([string]$state.ErrorReason))) {
        $localProbeBlocked = $true
        $state.ErrorReason = ''
    }
    if ($isManaged -and $mapping -eq 'open' -and $access -eq 'unreachable') {
        $localProbeBlocked = $true
    }
    $source = [string](Get-PublicTunnelField $saved 'CheckSource' '')
    if (-not $source -and $checked) { $source = if ($isSimulated) { 'simulation' } else { 'local-public-path' } }
    $checkedDate = ConvertTo-InvariantDateTimeOffset $checked
    $nowUtc = ConvertTo-InvariantDateTimeOffset (Get-PublicTunnelUtcNow)
    if ($null -eq $nowUtc) { $nowUtc = [DateTimeOffset]::UtcNow }
    $isStale = (-not $isManaged -and $null -ne $checkedDate -and ($nowUtc - $checkedDate).TotalSeconds -gt 2700)
    if ($isStale -and $access -eq 'verified') { $access = 'pending' }
    if ($mapping -eq 'open' -and -not $isSimulated) {
        $lifecycleUtc = ConvertTo-IsoDateText (Get-PublicTunnelField $saved 'LifecycleUpdatedUtc' '')
        $targetUrl = if ($state.EffectiveUrl) { [string]$state.EffectiveUrl } else { [string](Get-PublicTunnelField $Item 'BaseUrl' '') }
        $extReceipt = Get-PublicTunnelExternalIngressReceipt -Context $Context -Url $targetUrl -SinceUtc $lifecycleUtc -MaxAgeSec 0
        if ($null -ne $extReceipt -and $access -in @('unreachable', 'pending', '')) {
            if ($access -eq 'unreachable') { $localProbeBlocked = $true }
            $access = 'verified'
            $source = 'external_client'
            $seenUtc = ConvertTo-IsoDateText (Get-PublicTunnelField $extReceipt 'last_seen_utc' '')
            if ($seenUtc) { $lastSuccess = $seenUtc }
            $isStale = $false
            $state.HealthPhase = 'Online'
            if ($state.ErrorReason) { $state.ErrorReason = '' }
        }
    }
    $desired = [bool](Get-PublicTunnelField $Item 'DesiredRunning' $false)
    $autoRecover = [bool](Get-PublicTunnelField $Item 'AutoRecover' $true)
    $version = [long](Get-PublicTunnelField $Item 'OperationVersion' 0)
    $state.Running = ($mapping -eq 'open')
    $state.Status = if ($operation -eq 'starting') { '开启中' } elseif ($operation -eq 'stopping') { '关闭中' } elseif ($mapping -eq 'open') {
        if ($access -eq 'verified') {
            if ($source -eq 'external_client') { '已开启 · 外部已验证' } else { '已开启 · 正常' }
        } elseif ($access -eq 'unreachable') {
            if ($isManaged) { '已开启 · 待外部访问验证' } else { '已开启 · 暂无法访问' }
        } else { '已开启 · 待验证' }
    } elseif ($mapping -eq 'unknown') { '待核对' } elseif ($state.ErrorReason -and $desired) { '启动失败' } else { '未开启' }
    $fields = @{
        SchemaVersion = 2; DesiredRunning = $desired; AutoRecover = $autoRecover
        MappingState = $mapping; AccessState = $access; Operation = $operation; OperationVersion = $version
        LastSuccessUtc = $lastSuccess; CheckSource = $source
        MappingCheckedUtc = [string](Get-PublicTunnelField $saved 'MappingCheckedUtc' '')
        NextCheckUtc = [string](Get-PublicTunnelField $saved 'NextCheckUtc' '')
        ConsecutiveFailures = [int](Get-PublicTunnelField $saved 'ConsecutiveFailures' 0)
        CanStop = [bool](($mapping -ne 'closed' -or $desired -or $state.ProcessId -gt 0) -and -not ((Get-PublicTunnelField $saved 'SharedInUse' $false) -and -not $desired))
        SharedInUse = [bool](Get-PublicTunnelField $saved 'SharedInUse' $false)
        PendingClose = [bool](Get-PublicTunnelField $saved 'PendingClose' $false)
        IsStale = $isStale
        LocalProbeBlocked = [bool]$localProbeBlocked
    }
    foreach ($key in $fields.Keys) { $state | Add-Member -NotePropertyName $key -NotePropertyValue $fields[$key] -Force }
    return $state
}

function Get-TailscaleMappingObservation {
    param($Context, [string]$Url, [int]$Port = 8766, [string]$TailscalePath = '')
    $exe = Resolve-TailscaleClientPath -TailscalePath $TailscalePath -Context $Context
    $result = [ordered]@{ Known = $false; Open = $false; TargetCorrect = $false; Conflict = $false; ErrorReason = ''; TailscalePath = $exe; Source = 'tailscale-config'; CheckedUtc = (Get-PublicTunnelUtcNow).ToString('o') }
    if (-not $exe) { $result.ErrorReason = '本机未安装 Tailscale 客户端'; return [pscustomobject]$result }
    $res = Invoke-TailscaleCliFast -TailscaleExe $exe -Arguments @('funnel','status','--json') -TimeoutMs 2000
    if ($res.TimedOut -or $res.ExitCode -ne 0) { $result.ErrorReason = '暂时无法读取 Tailscale 映射实况'; return [pscustomobject]$result }
    $rawConfig = ([string]$res.StdOut).Trim()
    # GetServeConfig may return nil when no configuration exists; JSON null is an explicit empty configuration.
    if ($rawConfig -ceq 'null') { $result.Known=$true; return [pscustomobject]$result }
    if (-not $rawConfig.StartsWith('{') -or -not $rawConfig.EndsWith('}')) { $result.ErrorReason='Tailscale 映射状态无法解析'; return [pscustomobject]$result }
    try { $cfg = ConvertFrom-JsonCompat -Json $rawConfig } catch { $result.ErrorReason = 'Tailscale 映射状态无法解析'; return [pscustomobject]$result }
    if ($null -eq $cfg) { $result.ErrorReason = 'Tailscale 未返回有效映射状态'; return [pscustomobject]$result }
    $result.Known = $true
    $uri = [Uri]$Url
    $authority = "$($uri.Host):$($uri.Port)"
    $allow = Get-PublicTunnelField (Get-PublicTunnelField $cfg 'AllowFunnel') $authority $false
    $web = Get-PublicTunnelField (Get-PublicTunnelField $cfg 'Web') $authority
    $handlers = Get-PublicTunnelField $web 'Handlers'
    $proxy = [string](Get-PublicTunnelField (Get-PublicTunnelField $handlers '/') 'Proxy' '')
    $tcp = Get-PublicTunnelField (Get-PublicTunnelField $cfg 'TCP') ([string]$uri.Port)
    $https = [bool](Get-PublicTunnelField $tcp 'HTTPS' $false)
    $result.Open = [bool]($allow -and $https -and $proxy)
    $target = $null
    if ([Uri]::TryCreate($proxy,[UriKind]::Absolute,[ref]$target)) {
        $result.TargetCorrect = [bool]($target.Scheme -eq 'http' -and $target.Host -in @('127.0.0.1','localhost','[::1]','::1') -and $target.Port -eq $Port -and $target.AbsolutePath -eq '/')
    }
    $configs = New-Object 'System.Collections.Generic.List[object]'
    [void]$configs.Add($cfg)
    $foreground = Get-PublicTunnelField $cfg 'Foreground'
    if ($foreground) { foreach ($entry in @($foreground.PSObject.Properties | Select-Object -First 16)) { [void]$configs.Add($entry.Value) } }
    foreach ($entryCfg in $configs) {
        $entryTcp = Get-PublicTunnelField (Get-PublicTunnelField $entryCfg 'TCP') ([string]$uri.Port)
        $webEntries = Get-PublicTunnelField $entryCfg 'Web'
        if ($entryTcp -and -not [bool](Get-PublicTunnelField $entryTcp 'HTTPS' $false)) { $result.Conflict=$true }
        if (-not $webEntries) { continue }
        foreach ($entry in @($webEntries.PSObject.Properties)) {
            if (-not $entry.Name.EndsWith(":$($uri.Port)",[StringComparison]::OrdinalIgnoreCase)) { continue }
            $entryHandlers = Get-PublicTunnelField $entry.Value 'Handlers'
            $entryProxy = [string](Get-PublicTunnelField (Get-PublicTunnelField $entryHandlers '/') 'Proxy' '')
            $entryTarget = $null
            $sameTarget = [Uri]::TryCreate($entryProxy,[UriKind]::Absolute,[ref]$entryTarget) -and $entryTarget.Scheme -eq 'http' -and $entryTarget.Host -in @('127.0.0.1','localhost','[::1]','::1') -and $entryTarget.Port -eq $Port -and $entryTarget.AbsolutePath -eq '/'
            $handlerCount = if ($entryHandlers) { @($entryHandlers.PSObject.Properties).Count } else { 0 }
            if ($entry.Name -ine $authority -or -not $sameTarget -or $handlerCount -ne 1 -or $entryCfg -ne $cfg) { $result.Conflict=$true }
        }
    }
    if ($result.Conflict) { $result.ErrorReason = 'Tailscale 此端口已被其他域名、目标或挂载占用；未修改共享映射。' }
    elseif ($result.Open -and (-not $result.TargetCorrect)) { $result.ErrorReason = '该 Tailscale 映射指向其他本机服务，未修改现有映射' }
    return [pscustomobject]$result
}

function Copy-PublicTunnelRuntimeData {
    param($Record)
    $data = @{}
    if ($Record) { foreach ($p in $Record.PSObject.Properties) { $data[$p.Name] = $p.Value } }
    return $data
}

function Invoke-PublicTunnelItemCheck {
    param($Context, [string]$TunnelId, [int]$Port = 8766)
    $item = (Get-PublicTunnelsPool -Context $Context).Items | Where-Object { $_.Id -eq $TunnelId } | Select-Object -First 1
    if (-not $item) { throw "找不到指定的公网隧道 ($TunnelId)。" }
    return (Update-PublicTunnelObservation -Context $Context -Item $item -Port $Port -Probe)
}

function Update-PublicTunnelObservation {
    param($Context, $Item, [int]$Port = 8766, [string]$TailscalePath = '', [switch]$Probe, [bool]$ForceProbe = $true)
    $observationStartedUtc = (Get-PublicTunnelUtcNow).ToString('o')
    $rt = Get-PublicTunnelItemRuntimeState -Context $Context -Item $Item
    $saved = Read-PublicTunnelRuntimeRecord -Context $Context -TunnelId $Item.Id
    $data = Copy-PublicTunnelRuntimeData $saved
    # Missing or unreadable runtime state is a supported observation input.
    $data.ErrorReason = [string](Get-PublicTunnelField $saved 'ErrorReason' '')
    $data.LocalProbeBlocked = [bool](Get-PublicTunnelField $saved 'LocalProbeBlocked' $false)
    $data.TunnelId = [string]$Item.Id
    $data.Mode = [string]$Item.Mode
    $data.ModeLabel = [string]$Item.ModeLabel
    $data.EffectiveUrl = [string]$rt.EffectiveUrl
    $data.Port = [int](Get-PublicTunnelField $saved 'Port' $Port)
    $data.MappingState = [string]$rt.MappingState
    $rawSavedAccess = [string](Get-PublicTunnelField $saved 'AccessState' '')
    if (-not $rawSavedAccess) {
        $rawSavedHealth = [string](Get-PublicTunnelField $saved 'HealthPhase' '')
        $rawSavedAccess = if ($rawSavedHealth -in @('Online','Degraded')) { 'verified' } elseif ($saved -and $data.ErrorReason) { 'unreachable' } else { 'pending' }
    }
    $data.AccessState = $rawSavedAccess
    $data.Operation = if ((Get-PublicTunnelField $saved 'PendingClose' $false) -and -not $Item.DesiredRunning) { 'stopping' } else { 'idle' }
    $data.OperationKind = 'check'
    $data.ObservationStartedUtc = $observationStartedUtc
    $data.OperationVersion = [long]$Item.OperationVersion
    if (-not $Item.IntentKnown) { $data.LegacyHadRuntime = [bool](Get-PublicTunnelField $saved 'LegacyHadRuntime' ([bool]$saved)) }
    if ($Item.Mode -eq 'tailscale') {
        $tsPath = if ($TailscalePath) { $TailscalePath } else { [string](Get-PublicTunnelField $saved 'TailscalePath' '') }
        if (-not (Get-PublicTunnelField $saved 'Simulated' $false)) {
            $mapping = Get-TailscaleMappingObservation -Context $Context -Url $Item.BaseUrl -Port $data.Port -TailscalePath $tsPath
            $data.MappingCheckedUtc = $mapping.CheckedUtc
            $data.MappingObservedKnown = [bool]$mapping.Known
            if ($mapping.Known) {
                $data.MappingState = if ($mapping.Open -and $mapping.TargetCorrect) { 'open' } elseif ($mapping.Open) { 'unknown' } else { 'closed' }
                $data.Running = ($data.MappingState -eq 'open')
                $data.ErrorReason = $mapping.ErrorReason
            } elseif ($mapping.ErrorReason) { $data.ErrorReason = $mapping.ErrorReason }
            $data.TailscalePath = $mapping.TailscalePath
        }
    } elseif ($Item.Mode -in @('quick','cloudflare_key')) {
        $data.MappingState = if ($rt.Running) { 'open' } else { 'closed' }
        $data.MappingCheckedUtc = (Get-PublicTunnelUtcNow).ToString('o')
        if ($data.MappingState -eq 'open' -and (Test-PublicTunnelLocalProbeOnlyError ([string]$data.ErrorReason))) {
            $data.LocalProbeBlocked = $true
            $data.ErrorReason = ''
        }
    }
    $isManagedItem = ([string]$Item.Mode -in @('tailscale', 'quick', 'cloudflare_key'))
    if ($Probe -and $rt.EffectiveUrl -and ($data.MappingState -ne 'closed' -or $Item.Mode -eq 'external_url')) {
        $edge = Invoke-PublicTunnelSharedProbe -Url $rt.EffectiveUrl -Context $Context -TimeoutMs 11000 -Force:$ForceProbe
        if ([bool](Get-PublicTunnelField $edge 'Deferred' $false)) {
            $data.NextCheckUtc = (Get-PublicTunnelUtcNow).AddSeconds(5).ToString('o')
            Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $Item.Id -StateData $data
            return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $Item)
        }
        $data.LastCheckedUtc = [string]$edge.LastCheckedUtc
        $data.CheckSource = [string]$edge.CheckSource
        $data.ConsecutiveFailures = [int]$edge.ConsecutiveFailures
        $data.FailureStage = [string]$edge.FailureStage
        $data.LastSuccessUtc = [string]$edge.LastSuccessUtc
        if ($Item.Mode -eq 'external_url' -and $edge.Reachable) { $data.MappingState = 'open' }
        $data.AccessState = if ($edge.Reachable) { 'verified' } else { 'unreachable' }
        $data.HealthPhase = if ($edge.Reachable) { [string]$edge.Phase } else { 'Fault' }
        $data.PublicRttMs = [int]$edge.PublicRttMs
        $data.VerifiedIngressIp = [string]$edge.IngressIp
        if ($edge.Reachable) {
            $data.LocalProbeBlocked = $false
            $data.LastSuccessUtc = $data.LastCheckedUtc
            $data.ErrorReason = ''
        } else {
            $lifecycleUtc = ConvertTo-IsoDateText (Get-PublicTunnelField $saved 'LifecycleUpdatedUtc' '')
            $extReceipt = if ($data.MappingState -eq 'open') { Get-PublicTunnelExternalIngressReceipt -Context $Context -Url $rt.EffectiveUrl -SinceUtc $lifecycleUtc -MaxAgeSec 0 } else { $null }
            if ($null -ne $extReceipt) {
                $data.AccessState = 'verified'
                $data.HealthPhase = 'Online'
                $data.CheckSource = 'external_client'
                $data.ConsecutiveFailures = 0
                $data.FailureStage = ''
                $data.LocalProbeBlocked = $true
                $seenUtc = ConvertTo-IsoDateText (Get-PublicTunnelField $extReceipt 'last_seen_utc' '')
                $data.LastSuccessUtc = if ($seenUtc) { $seenUtc } else { $data.LastCheckedUtc }
                $data.ErrorReason = ''
            } elseif ($isManagedItem -and $data.MappingState -eq 'open') {
                $data.LocalProbeBlocked = $true
                if (Test-PublicTunnelLocalProbeOnlyError ([string]$data.ErrorReason)) {
                    $data.ErrorReason = ''
                }
            } elseif (-not $data.ErrorReason) {
                $data.ErrorReason = '公网入口暂无法从本机检查路径访问'
            }
        }
    }
    $data.Running = ($data.MappingState -eq 'open')
    if ($data.MappingState -eq 'closed') {
        $data.AccessState = 'pending'
        $data.HealthPhase = 'Offline'
        $data.LocalProbeBlocked = $false
    }
    $data.NextCheckUtc = if ($Item.DesiredRunning -or (-not $Item.IntentKnown)) {
        if ($Item.Mode -eq 'external_url') {
            (Get-PublicTunnelUtcNow).AddSeconds(1800).ToString('o')
        } else {
            (Get-PublicTunnelUtcNow).AddSeconds($(if ($data.ErrorReason -match '权限|登录|安装|解析|其他本机服务') { 300 } else { 60 })).ToString('o')
        }
    } else { '' }
    Write-PublicTunnelItemRuntimeFile -Context $Context -TunnelId $Item.Id -StateData $data
    return (Get-PublicTunnelItemRuntimeState -Context $Context -Item $Item)
}
