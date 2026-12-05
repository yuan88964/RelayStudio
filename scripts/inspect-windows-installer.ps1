param([Parameter(Mandatory=$true)][string]$Installer)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
# OpenDatabase mode 0 is read-only. Never call InstallProduct or msiexec.
$resolved = (Resolve-Path -LiteralPath $Installer).Path
$engine = New-Object -ComObject WindowsInstaller.Installer
$database = $engine.OpenDatabase($resolved, 0)
$report = [ordered]@{ stage = 'offline-msi-tables'; installed = $false; tables = [ordered]@{} }
$summary = $database.SummaryInformation(0)
$report['summary_wordcount'] = [int]$summary.Property(15)
foreach ($table in @('Property','Directory','Component','File','Feature','FeatureComponents','Shortcut','Registry','Upgrade','InstallExecuteSequence','LaunchCondition','AppSearch','RegLocator','CustomAction')) {
    $rows = New-Object 'System.Collections.Generic.List[object]'
    try {
        $view = $database.OpenView(('SELECT * FROM `{0}`' -f $table))
        $view.Execute()
        $columns = $view.ColumnInfo(0)
        while ($null -ne ($record = $view.Fetch())) {
            $row = [ordered]@{}
            $count = $record.GetType().InvokeMember('FieldCount', [Reflection.BindingFlags]::GetProperty, $null, $record, $null)
            for ($i=1; $i -le $count; $i++) { $row[$columns.StringData($i)] = $record.StringData($i) }
            $rows.Add($row)
        }
        $view.Close()
        $report.tables[$table] = @($rows.ToArray())
    } catch {
        if ($table -ne 'CustomAction') { throw }
        $report.tables[$table] = @()
    }
}
$report | ConvertTo-Json -Depth 12
