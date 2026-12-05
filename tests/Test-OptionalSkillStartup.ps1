#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$mod = Import-Module (Join-Path $repo 'ConnectionManager.psm1') -Force -PassThru -DisableNameChecking
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$fixture = Join-Path $base ('relay-skill-launch-' + [Guid]::NewGuid().ToString('N'))
try {
    [IO.Directory]::CreateDirectory((Join-Path $fixture 'bin')) | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture 'bin\relaystudio-core.exe'), 'not executed')
    & $mod {
        param($root)
        # Exercise the real host launch path without a listener, credentials, or a child process.
        function Get-DetectedCliAgents {}
        function Resolve-SafeAcpCoreConfig { @{AcpEnabled='false'; AcpDefaultProfile=''; AcpMaxConcurrentPrompts=1; AcpProfilesJson='[]'} }
        function Repair-RelayProcessPriority {}
        function Start-InteractiveHiddenCmd { param($CommandLine,$WorkingDirectory,$EnvironmentOverrides)
            $script:ObservedLaunch = $EnvironmentOverrides
        }
        function Invoke-ConnectionProbe {
            if ($null -eq $script:ObservedLaunch) { return @{Status=503;Body=''} }
            return @{Status=200;Body='{"ok":true}'}
        }
        $context = [pscustomobject]@{Isolated=$false; ReleaseRoot=$root; DataRoot=(Join-Path $root 'data')}
        $oldEnv = [Environment]::GetEnvironmentVariable('RELAYCORE_EXTERNAL_SKILLS_DIR')
        try {
            [Environment]::SetEnvironmentVariable('RELAYCORE_EXTERNAL_SKILLS_DIR',(Join-Path $root 'inherited'))
            foreach ($case in @('missing','valid','default')) {
                $script:ObservedLaunch = $null
                $settings = [pscustomobject]@{runtime_root=$root; core_port=19999}
                $expected = ''
                if ($case -ne 'default') {
                    $expected = Join-Path $root "$case source"
                    if ($case -eq 'valid') { [IO.Directory]::CreateDirectory($expected) | Out-Null }
                    $settings | Add-Member -NotePropertyName skills_junction_target -NotePropertyValue $expected
                }
                if (!(Start-OfficialCoreIfNeeded $context $settings)) { throw "core launch rejected: $case" }
                if ([string]$script:ObservedLaunch['RELAYCORE_EXTERNAL_SKILLS_DIR'] -cne $expected) {
                    throw "host did not pass the configured optional source: $case"
                }
                if ([IO.Directory]::Exists((Join-Path $root 'engine-data\skills'))) { throw "host touched the core skill store: $case" }
                if (Test-Path -LiteralPath (Join-Path $root 'missing source')) { throw 'host created a missing external source' }
            }
        } finally { [Environment]::SetEnvironmentVariable('RELAYCORE_EXTERNAL_SKILLS_DIR',$oldEnv) }
    } $fixture
    Write-Output 'PASS: missing, valid and unconfigured skill sources are isolated from host startup.'
} finally {
    # Only delete the fresh, uniquely named test tree. Never traverse a reparse point.
    if ((Split-Path $fixture -Parent).TrimEnd('\') -ne $base.TrimEnd('\')) { throw 'unexpected test root' }
    $link = Join-Path $fixture 'engine-data\skills'
    $item = Get-Item -LiteralPath $link -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { [IO.Directory]::Delete($link) }
    if ([IO.Directory]::Exists($fixture)) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
