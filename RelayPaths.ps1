# Pure path resolution: no directories, processes, credentials or settings are changed.
# RequireWorkspace is used only by callers that will enter the project directory.
# State-only callers may inspect settings even when the selected directory is offline.
function Resolve-RelayStudioPaths {
    param([Parameter(Mandatory=$true)][string]$InstallRoot, [string]$DataRoot = '', $Settings = $null, [switch]$RequireWorkspace)
    $install = [IO.Path]::GetFullPath($InstallRoot)
    if ([string]::IsNullOrWhiteSpace($DataRoot)) {
        $DataRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RelayStudio'
    }
    $data = [IO.Path]::GetFullPath($DataRoot)
    $engine = Join-Path $data 'engine-data'
    $workspace = Join-Path $data 'workspace'
    if ($Settings -and $Settings.PSObject.Properties['workspace_directory'] -and -not [string]::IsNullOrWhiteSpace([string]$Settings.workspace_directory)) {
        $workspace = [string]$Settings.workspace_directory
        if ($RequireWorkspace) {
            if ($workspace -notmatch '^(?:[A-Za-z]:[\\/]|[\\/]{2}[^\\/]+[\\/][^\\/]+(?:[\\/]|$))' -or -not [IO.Directory]::Exists($workspace)) {
                throw '所选工作区必须是已存在的完整绝对目录。请在设置中重新选择工作区。'
            }
            $workspace = [IO.Path]::GetFullPath($workspace)
        }
    }
    [pscustomobject]@{InstallRoot=$install;DataRoot=$data;EngineHome=$engine;TasksRoot=(Join-Path $engine 'tasks');WorkspaceDir=$workspace;ActivityFile=(Join-Path $data 'logs/shield-activity.json')}
}

# Pure Windows Run command generation; the caller alone owns registry changes.
function Get-RelayStudioStartupCommand {
    param([Parameter(Mandatory=$true)][string]$InstallRoot,
          [Parameter(Mandatory=$true)][string]$DataRoot,
          [ValidateSet('popup','tray','off')][string]$Mode)
    if ($Mode -eq 'off') { return '' }
    $paths = Resolve-RelayStudioPaths -InstallRoot $InstallRoot -DataRoot $DataRoot
    $command = '"' + (Join-Path $paths.InstallRoot 'RelayStudio.exe') + '" --data-root "' + ($paths.DataRoot -replace '(\\+)$', '$1$1') + '"'
    if ($Mode -eq 'tray') { $command += ' --minimized' }
    return $command
}
