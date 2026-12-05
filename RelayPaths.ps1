# Pure path resolution: no directories, processes, credentials or settings are changed.
function Resolve-RelayStudioPaths {
    param([Parameter(Mandatory=$true)][string]$InstallRoot, [string]$DataRoot = '', $Settings = $null)
    $install = [IO.Path]::GetFullPath($InstallRoot)
    if ([string]::IsNullOrWhiteSpace($DataRoot)) {
        $DataRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RelayStudio'
    }
    $data = [IO.Path]::GetFullPath($DataRoot)
    $engine = Join-Path $data 'engine-data'
    $workspace = Join-Path $data 'workspace'
    if ($Settings -and $Settings.PSObject.Properties['workspace_roots'] -and @($Settings.workspace_roots).Count -gt 0) {
        $selected = [string]@($Settings.workspace_roots)[0]
        if ([string]::IsNullOrWhiteSpace($selected) -or $selected -notmatch '^(?:[A-Za-z]:[\\/]|[\\/]{2}[^\\/]+[\\/][^\\/]+(?:[\\/]|$))' -or -not [IO.Directory]::Exists($selected)) {
            throw '所选工作区必须是已存在的完整绝对目录。请在设置中重新选择工作区。'
        }
        $workspace = [IO.Path]::GetFullPath($selected)
    }
    [pscustomobject]@{InstallRoot=$install;DataRoot=$data;EngineHome=$engine;TasksRoot=(Join-Path $engine 'tasks');WorkspaceDir=$workspace;ActivityFile=(Join-Path $data 'logs/shield-activity.json')}
}
