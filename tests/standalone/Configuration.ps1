param([string]$RepoRoot, [string]$Installer = '')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('relay-configuration-' + [guid]::NewGuid().ToString('N'))
try {
    $data = Join-Path $fixture (([string][char]0x4e2a)+[char]0x4eba+' data')
    $workspace = Join-Path $fixture (([string][char]0x9879)+[char]0x76ee+' workspace')
    [void][IO.Directory]::CreateDirectory($data)
    [void][IO.Directory]::CreateDirectory($workspace)
    . (Join-Path $RepoRoot 'HostBridge.ps1')
    [void](Initialize-RelayHostBridge -BaseDirectory $RepoRoot -DataRoot $data -Isolated -SkipBootServices)
    # Any runtime discovery from a configuration-only RPC is a test failure.
    function Get-RelayHostInfraBundle { throw 'Configuration RPC must not discover runtime services.' }
    $clean = Invoke-RelayHostRpcObject 'get_local_configuration'
    Assert-Standalone ($clean.workspace -eq '') 'A clean install must not infer a project from extra workspace roots.'
    $cancel = Invoke-RelayHostRpcObject 'pick_workspace' @{}
    Assert-Standalone $cancel.cancelled 'Cancelling the folder dialog must not save a workspace.'
    $extension = Invoke-RelayHostRpcObject 'open_browser_bridge_dir'
    Assert-Standalone (-not $extension.opened) 'Isolated extension guidance must never report an actual open.'
    $settingsPath = Join-Path $data 'settings.json'
    [IO.File]::WriteAllText($settingsPath, (ConvertTo-Json @{schema_version=1; workspace_directory='C:\missing-workspace'; workspace_roots=@('C:\preserve-first-root','C:\preserve-other-root'); readonly_shield=$true; arbitrary_option='preserve'}))
    $initial = Invoke-RelayHostRpcObject 'get_local_configuration'
    Assert-Standalone (-not $initial.workspaceExists) 'A missing selected workspace must remain visible and repairable.'
    Assert-Standalone ($initial.extensionDirectory -eq (Join-Path $RepoRoot 'browser-bridge')) 'Extension directory must follow the actual installation root.'
    $saved = Invoke-RelayHostRpcObject 'save_workspace' @{path=$workspace}
    Assert-Standalone ($saved.workspace -eq $workspace -and $saved.workspaceExists) 'Selected workspace must be saved without OpenAI credentials.'
    $onDisk = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Standalone ($onDisk.workspace_roots.Count -eq 2 -and $onDisk.workspace_roots[0] -eq 'C:\preserve-first-root' -and $onDisk.workspace_roots[1] -eq 'C:\preserve-other-root') 'Existing extra workspace roots must remain unchanged.'
    Assert-Standalone (@($onDisk.PSObject.Properties).Count -eq 5) 'Workspace save must not rewrite unrelated settings with defaults.'
    Assert-Standalone ($onDisk.readonly_shield -and $onDisk.arbitrary_option -eq 'preserve') 'Workspace selection must preserve permissions and unrelated settings.'
    foreach ($bad in @('relative', (Join-Path $fixture 'missing'))) {
        $rejected=$false
        try { Invoke-RelayHostRpcObject 'save_workspace' @{path=$bad} | Out-Null } catch { $rejected=$true }
        Assert-Standalone $rejected 'Invalid workspace must not be saved.'
    }
    Assert-Standalone ((Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json).workspace_directory -eq $workspace) 'Rejected saves must leave the selected directory intact.'
    $gem = Invoke-RelayHostRpcObject 'profile_save' @{profileId='fixture_gem';platform='gemini';baseUrl='https://gemini-fixture.invalid';name='Gemini fixture'}
    Assert-Standalone ($gem.configurationSaved -and -not $gem.platformVerified) 'Saving Gemini without ChatGPT credentials must not claim verification.'
    $cla = Invoke-RelayHostRpcObject 'profile_save' @{profileId='fixture_cla';platform='claude';baseUrl='https://claude-fixture.invalid';name='Claude fixture'}
    Assert-Standalone ($cla.configurationSaved -and -not $cla.platformVerified) 'Claude must save independently.'
    $rejected=$false
    try { Invoke-RelayHostRpcObject 'profile_save' @{profileId='bad_chat';platform='chatgpt';kind='public_tunnel';baseUrl='https://fixture.invalid'} | Out-Null } catch { $rejected=$true }
    Assert-Standalone $rejected 'ChatGPT must reject public-tunnel configuration.'
    $chat = Invoke-RelayHostRpcObject 'profile_save' @{profileId='fixture_chat';platform='chatgpt';kind='tunnel';tunnelId='tunnel_0123456789abcdef0123456789abcdef';apiKey='sk-offline-fixture-not-real';name='ChatGPT fixture'}
    Assert-Standalone ($chat.configurationSaved -and -not $chat.platformVerified) 'Fake ChatGPT credentials may be saved but never reported as verified.'
    [void](Initialize-RelayHostBridge -BaseDirectory $RepoRoot -DataRoot $data -Isolated -SkipBootServices)
    $reopened = Invoke-RelayHostRpcObject 'get_local_configuration'
    Assert-Standalone ($reopened.workspace -eq $workspace) 'Workspace must survive host reinitialization.'
    $profiles = $reopened.profiles.Profiles
    Assert-Standalone (@($profiles | Where-Object { $_.Id -in @('fixture_gem','fixture_cla','fixture_chat') }).Count -eq 3) 'All three saved profiles must survive reopening.'
    Assert-Standalone (($profiles | Where-Object Id -eq 'fixture_gem').BaseUrl -eq 'https://gemini-fixture.invalid') 'Other platform saves must not overwrite Gemini.'
    Assert-Standalone (($profiles | Where-Object Id -eq 'fixture_cla').BaseUrl -eq 'https://claude-fixture.invalid') 'Other platform saves must not overwrite Claude.'
    Assert-Standalone (-not (Test-Path -LiteralPath (Join-Path $data 'runtime.json'))) 'Offline configuration must not create runtime service state.'
    & node (Join-Path $RepoRoot 'ui-src/tests/localConfiguration.test.mjs')
    Assert-Standalone ($LASTEXITCODE -eq 0) 'Production UI workspace branches must pass offline assertions.'
} finally {
    if ([IO.Directory]::Exists($fixture)) { [IO.Directory]::Delete($fixture,$true) }
}
