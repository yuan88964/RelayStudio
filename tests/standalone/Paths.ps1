param([string]$RepoRoot, [string]$Installer = '')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('relay-paths-' + [guid]::NewGuid().ToString('N'))
try {
    $install = Join-Path $fixture '安装 程序'
    $data = Join-Path $fixture '个人 数据'
    $workspace = Join-Path $fixture '已有 项目'
    [void][IO.Directory]::CreateDirectory($install)
    [void][IO.Directory]::CreateDirectory($workspace)
    . (Join-Path $RepoRoot 'RelayPaths.ps1')
    $paths = Resolve-RelayStudioPaths -InstallRoot $install -DataRoot $data
    Assert-Standalone ($paths.InstallRoot -eq $install) 'Installation resources must use the supplied install root.'
    Assert-Standalone ($paths.EngineHome -eq (Join-Path $data 'engine-data')) 'Engine state must be private.'
    Assert-Standalone ($paths.TasksRoot -eq (Join-Path $data 'engine-data/tasks')) 'Tasks must follow the engine home.'
    Assert-Standalone ($paths.WorkspaceDir -eq (Join-Path $data 'workspace')) 'Default workspace must be private.'
    Assert-Standalone (-not (Test-Path -LiteralPath $data)) 'Resolving paths must not create data directories.'
    $selected = Resolve-RelayStudioPaths -InstallRoot $install -DataRoot $data -Settings ([pscustomobject]@{workspace_roots=@($workspace,$install)})
    Assert-Standalone ($selected.WorkspaceDir -eq $workspace) 'First selected workspace must be used verbatim.'
    $rejected = $false
    try { Resolve-RelayStudioPaths -InstallRoot $install -DataRoot $data -Settings ([pscustomobject]@{workspace_roots=@((Join-Path $fixture 'missing'))}) | Out-Null } catch { $rejected = $true }
    Assert-Standalone $rejected 'A missing selected workspace must not silently switch to another directory.'
    foreach ($invalidWorkspace in @('C:folder','\folder','relative-folder')) {
        $rejected = $false
        try { Resolve-RelayStudioPaths -InstallRoot $install -DataRoot $data -Settings ([pscustomobject]@{workspace_roots=@($invalidWorkspace)}) | Out-Null } catch { $rejected = $true }
        Assert-Standalone $rejected 'Drive-relative and root-relative workspaces must be rejected.'
    }
    $default = Resolve-RelayStudioPaths -InstallRoot $install
    Assert-Standalone ($default.DataRoot -eq (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RelayStudio')) 'Default data must belong to the current user.'
    Import-Module (Join-Path $RepoRoot 'ConnectionManager.psm1') -Force -DisableNameChecking
    foreach ($isolated in @($false,$true)) {
        $ctx = New-ConnectionContext -DataRoot $data -ReleaseRoot $install -Isolated:$isolated
        Assert-Standalone ($ctx.TasksRoot -eq $paths.TasksRoot) 'Context tasks must not depend on isolation mode.'
        Assert-Standalone ($ctx.LegacyKeyPath -eq '' -and $ctx.LegacyProfilePath -eq '') 'No implicit legacy migration is permitted.'
        $runtime = Resolve-ShieldRuntimePaths -Context $ctx -Settings ([pscustomobject]@{runtime_root=$install;workspace_roots=@($workspace)})
        Assert-Standalone ($runtime.TasksRoot -eq $paths.TasksRoot) 'Shield must use private tasks.'
        Assert-Standalone ($runtime.WorkspaceDir -eq $workspace) 'Shield must use selected workspace.'
    }
    $ctx = New-ConnectionContext -DataRoot $data -ReleaseRoot $install -Isolated
    $defaults = Get-DefaultConnectionSettings $ctx
    Assert-Standalone ($defaults.runtime_root -eq $install) 'Components must use the actual installation root.'
    Assert-Standalone ($defaults.tunnel_client -eq (Join-Path $install 'bin/tunnel-client.exe')) 'Bundled tunnel path must not depend on developer directories.'
    Assert-Standalone ((Resolve-PythonExePath -Settings $defaults -NoThrow) -eq '') 'Missing bundled runtime must not silently use a host Python.'
    $bundledPython = Join-Path $install 'bin/python/python.exe'
    [void][IO.Directory]::CreateDirectory((Split-Path $bundledPython -Parent))
    [IO.File]::WriteAllText($bundledPython, 'fixture-not-executed')
    Assert-Standalone ((Resolve-PythonExePath -Settings $defaults) -eq $bundledPython) 'Bundled Python must take priority over developer tools.'
    $legacyTasks = Join-Path $install 'engine-data/tasks'
    [void][IO.Directory]::CreateDirectory($legacyTasks)
    [IO.File]::WriteAllText((Join-Path $legacyTasks 'tsk_legacy.json'), '{}')
    Assert-Standalone (@(Get-RelayTasks -Context $ctx -Settings ([pscustomobject]@{runtime_root=$install})).Count -eq 0) 'Task reading must not inspect installation state.'
    # Compile only argument parsing: no launcher, UI, runspace or service is started.
    $launcherSource = [IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts/build-launcher.ps1'))
    $start = $launcherSource.IndexOf('        private static LaunchOptions ParseArgs(')
    $end = $launcherSource.IndexOf('        public static void WriteSmokeError', $start)
    $parserMethod = $launcherSource.Substring($start,$end-$start).Replace('private static','public static')
    Add-Type -TypeDefinition ('using System; using System.IO; public class LaunchOptions { public string BaseDir, DataRoot, SmokeReceiptPath; public bool StartMinimized, ForceLegacy, SkipBootServices, Isolated, SmokeTest; } public static class StandaloneArgumentProbe {' + $parserMethod + '}')
    foreach ($arguments in @(@('--smoke-test','--data-root',$data),@('--data-root',$data,'--smoke-test'))) {
        $parsed = [StandaloneArgumentProbe]::ParseArgs($install,[string[]]$arguments)
        Assert-Standalone ($parsed.DataRoot -eq $data) 'Launcher custom data root must preserve Unicode and spaces.'
        Assert-Standalone ($parsed.SmokeReceiptPath -eq (Join-Path $data 'smoke-receipt.json')) 'Default smoke receipt must follow data-root regardless of argument order.'
    }
    $wvStart = $launcherSource.IndexOf('if (!TryCheckWebView2Runtime(')
    $wvEnd = $launcherSource.IndexOf('if (opts.SmokeTest || opts.Isolated)', $wvStart)
    $wvFailure = $launcherSource.Substring($wvStart,$wvEnd-$wvStart)
    Assert-Standalone ($wvFailure -match 'WebView2 Evergreen Runtime' -and $wvFailure -match 'MessageBox.Show' -and $wvFailure -notmatch 'RunLegacyWpf') 'Missing WebView2 must explain failure rather than fall back.'
    foreach ($component in @('ConnectionManager.psm1','HostBridge.ps1','RelayCompat.ps1','RelayPaths.ps1','PublicTunnelReliability.ps1')) {
        [IO.File]::Copy((Join-Path $RepoRoot $component),(Join-Path $install $component))
    }
    [void][IO.Directory]::CreateDirectory($data)
    [IO.File]::WriteAllText((Join-Path $data 'settings.json'), '{"workspace_roots":["C:\\missing-test-workspace"]}')
    . (Join-Path $install 'HostBridge.ps1')
    $initialized = Initialize-RelayHostBridge -BaseDirectory $install -DataRoot $data -Isolated -SkipBootServices
    Assert-Standalone ($initialized.Ok -and $initialized.DataRoot -eq $data) 'A missing configured workspace must not prevent opening settings.'
    Assert-Standalone (Test-Path -LiteralPath (Join-Path $data 'studio-local.token')) 'Host token must stay within the overridden user data root.'
    Assert-Standalone (-not (Test-Path -LiteralPath (Join-Path $install 'data'))) 'Host initialization must not write user state into the install root.'
    foreach ($file in @('ConnectionManager.psm1','HostBridge.ps1','Launch-ConnectionManager.ps1','连接管理.ps1','RelayPaths.ps1','scripts/build-launcher.ps1')) {
        $tokens=$null; $errors=$null
        [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $file),[ref]$tokens,[ref]$errors)
        Assert-Standalone (@($errors).Count -eq 0) ('PowerShell parsing failed: '+$file)
    }
} finally {
    if ([IO.Directory]::Exists($fixture)) { [IO.Directory]::Delete($fixture,$true) }
}
