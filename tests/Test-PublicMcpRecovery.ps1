param([string]$EvidencePath = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Bind built-in commands to this engine, even when the inherited PSModulePath lists another edition.
Import-Module ([IO.Path]::Combine($PSHOME, 'Modules', 'Microsoft.PowerShell.Utility', 'Microsoft.PowerShell.Utility.psd1')) -Force

$repoRoot = Split-Path $PSScriptRoot -Parent
$preparer = Join-Path $repoRoot 'scripts\Prepare-PublicMcpRecovery.ps1'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-recovery-test-' + [Guid]::NewGuid().ToString('N'))
$script:Passed = 0
$script:Cases = [Collections.ArrayList]::new()
$failure = $null
$cleanupError = ''
$utf8 = [Text.UTF8Encoding]::new($false)
$initialBackupRoot = '.scratch/public-mcp-tunnel-auth-unattended/implementation-backup'

function Assert-RecoveryTest {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw ('ASSERTION FAILED: ' + $Message) }
    $script:Passed++
}
function Write-FixtureManifest {
    param($Fixture)
    [IO.File]::WriteAllText($Fixture.Manifest, ($Fixture.Document | ConvertTo-Json -Depth 12), $utf8)
}
function New-RecoveryFixture {
    param([string]$Name)
    $directory = Join-Path $tempRoot $Name
    foreach ($child in @('src', 'tests', $initialBackupRoot)) { [void][IO.Directory]::CreateDirectory((Join-Path $directory $child)) }
    $main = Join-Path $directory 'src\Main.ps1'
    $added = Join-Path $directory 'tests\Added.py'
    $backup = Join-Path $directory ($initialBackupRoot + '/Main.ps1')
    [byte[]]$currentBytes = @([byte]0xEF, [byte]0xBB, [byte]0xBF) + [Text.Encoding]::UTF8.GetBytes("# current 中文 fixture`r`nWrite-Output 'new'")
    [IO.File]::WriteAllBytes($main, $currentBytes)
    [IO.File]::WriteAllText($backup, "Write-Output 'original'", $utf8)
    [IO.File]::WriteAllText($added, "print('task-only fixture')", $utf8)
    $document = [pscustomobject]@{
        task_id = 'tsk_0123456789abcdef'
        repository = $directory
        files = @(
            [pscustomobject]@{path='src/Main.ps1';kind='modified';backup=($initialBackupRoot + '/Main.ps1');before_sha256=(Get-FileHash $backup -Algorithm SHA256).Hash.ToLowerInvariant();after_sha256=(Get-FileHash $main -Algorithm SHA256).Hash.ToLowerInvariant()},
            [pscustomobject]@{path='tests/Added.py';kind='added_in_this_task';after_sha256=(Get-FileHash $added -Algorithm SHA256).Hash.ToLowerInvariant()}
        )
    }
    $fixture = [pscustomobject]@{Root=$directory;Manifest=(Join-Path $directory 'manifest.json');Document=$document;Main=$main;Added=$added;Backup=$backup}
    Write-FixtureManifest $fixture
    return $fixture
}
function Get-RecoveryTreeSnapshot {
    param([string]$Root)
    $rows = [Collections.ArrayList]::new()
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            $relative = $path.Substring($Root.Length).TrimStart([char[]]@('\', '/')).Replace('\', '/')
            $attrs = [IO.File]::GetAttributes($path)
            if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                [void]$rows.Add([pscustomobject]@{path=$relative;kind='reparse';hash=''})
            } elseif (($attrs -band [IO.FileAttributes]::Directory) -ne 0) {
                [void]$rows.Add([pscustomobject]@{path=$relative;kind='directory';hash=''})
                $pending.Push($path)
            } else {
                [void]$rows.Add([pscustomobject]@{path=$relative;kind='file';hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash})
            }
        }
    }
    return (@($rows | Sort-Object path) | ConvertTo-Json -Depth 5 -Compress)
}
function Assert-RecoveryRefused {
    param($Fixture, [string]$Code, [string]$CaseName, [string]$Output = '')
    if (-not $Output) { $Output = Join-Path $tempRoot ($CaseName + '-output') }
    $before = Get-RecoveryTreeSnapshot $Fixture.Root
    $caught = ''
    try { $null = & $preparer -Mode Stage -RepositoryRoot $Fixture.Root -ManifestPath $Fixture.Manifest -OutputDirectory $Output }
    catch { $caught = $_.Exception.Message }
    Assert-RecoveryTest ($caught.Contains('RecoveryPreparation[' + $Code + ']')) ($CaseName + ' rejects with ' + $Code + '; observed=' + $caught)
    Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $Fixture.Root) -eq $before) ($CaseName + ' leaves original tree unchanged')
    Assert-RecoveryTest (-not [IO.Directory]::Exists($Output) -and -not [IO.File]::Exists($Output)) ($CaseName + ' does not publish an output')
    [void]$script:Cases.Add($CaseName)
}

try {
    [void][IO.Directory]::CreateDirectory($tempRoot)
    foreach ($file in @($preparer, $PSCommandPath)) {
        $tokens = $null; $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors)
        Assert-RecoveryTest (@($parseErrors).Count -eq 0) 'PowerShell AST has no errors'
        $bytes = [IO.File]::ReadAllBytes($file)
        Assert-RecoveryTest ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) 'PowerShell source preserves UTF-8 BOM'
    }

    $f = New-RecoveryFixture 'default-check'
    $before = Get-RecoveryTreeSnapshot $f.Root
    $check = & $preparer -RepositoryRoot $f.Root -ManifestPath $f.Manifest
    Assert-RecoveryTest ($check.Ok -and $check.Mode -eq 'Check') 'omitting Mode performs read-only Check'
    Assert-RecoveryTest ($check.FileCount -eq 2 -and $check.ModifiedCount -eq 1 -and $check.AddedCount -eq 1) 'Check accounts for modified and added entries'
    Assert-RecoveryTest ($check.OutputDirectory -eq '' -and $check.SourceWriteOperations -eq 0) 'Check creates no package and writes no source'
    Assert-RecoveryTest (-not $check.ProductionActionsPerformed -and -not $check.IndependentManagementEntryEstablished) 'Check does not claim service actions or an independent connection'
    Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $f.Root) -eq $before) 'Check leaves every source, backup and manifest byte unchanged'
    [void]$script:Cases.Add('default-check')

    $f = New-RecoveryFixture 'stage-success'
    $output = Join-Path $tempRoot 'stage-success-output'
    $before = Get-RecoveryTreeSnapshot $f.Root
    $stage = & $preparer -Mode Stage -RepositoryRoot $f.Root -ManifestPath $f.Manifest -OutputDirectory $output
    Assert-RecoveryTest ($stage.Ok -and $stage.Mode -eq 'Stage' -and $stage.OutputDirectory -eq $output) 'Stage publishes the selected new package'
    Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $f.Root) -eq $before) 'Stage leaves original tree unchanged'
    Assert-RecoveryTest ((Get-FileHash (Join-Path $output 'current\src\Main.ps1')).Hash -eq (Get-FileHash $f.Main).Hash) 'current source bytes are exact'
    Assert-RecoveryTest ((Get-FileHash (Join-Path $output 'before\src\Main.ps1')).Hash -eq (Get-FileHash $f.Backup).Hash) 'initial backup bytes are exact'
    Assert-RecoveryTest ((Get-FileHash (Join-Path $output 'current\tests\Added.py')).Hash -eq (Get-FileHash $f.Added).Hash) 'task-added source bytes are preserved'
    Assert-RecoveryTest (-not (Test-Path -LiteralPath (Join-Path $output 'before\tests\Added.py'))) 'an added source has no invented prior file'
    Assert-RecoveryTest ((Get-FileHash (Join-Path $output 'input-manifest.json')).Hash -eq (Get-FileHash $f.Manifest).Hash) 'the input manifest is copied byte-for-byte'
    $plan = [IO.File]::ReadAllText((Join-Path $output 'recovery-plan.json')) | ConvertFrom-Json
    Assert-RecoveryTest (@($plan.files).Count -eq 2 -and -not $plan.apply_supported) 'package has a two-file manual plan and no Apply capability'
    Assert-RecoveryTest (-not $plan.production_actions_performed -and -not $plan.independent_management_entry_established) 'package does not claim production recovery'
    Assert-RecoveryTest (([IO.File]::ReadAllText((Join-Path $output 'RECOVERY-PLAN.md'))).Contains('independent')) 'manual instructions require an independent management route'
    Assert-RecoveryTest (@(Get-ChildItem -LiteralPath $tempRoot -Directory -Force | Where-Object Name -like '.recovery-stage-*').Count -eq 0) 'successful Stage leaves no temporary staging directory'
    [void]$script:Cases.Add('stage-success')

    $f = New-RecoveryFixture 'single-file'
    $f.Document.files = @($f.Document.files[1])
    Write-FixtureManifest $f
    $one = & $preparer -RepositoryRoot $f.Root -ManifestPath $f.Manifest
    Assert-RecoveryTest ($one.FileCount -eq 1 -and $one.AddedCount -eq 1) 'a one-element manifest array remains supported'
    [void]$script:Cases.Add('single-file')

    $f = New-RecoveryFixture 'changed-source'
    [IO.File]::AppendAllText($f.Main, '# later edit', $utf8)
    Assert-RecoveryRefused $f 'current_hash_mismatch' 'changed-source'

    $f = New-RecoveryFixture 'bad-backup'
    [IO.File]::AppendAllText($f.Backup, '# damaged backup', $utf8)
    Assert-RecoveryRefused $f 'backup_hash_mismatch' 'bad-backup'

    foreach ($case in @(
        @{Name='source-traversal';Value='../outside.ps1'},
        @{Name='source-absolute';Value='C:\outside.ps1'},
        @{Name='source-ads';Value='src/Main.ps1:payload'},
        @{Name='source-dot-alias';Value='src/Main.ps1.'},
        @{Name='source-parent-component';Value='src/../Main.ps1'}
    )) {
        $f = New-RecoveryFixture $case.Name
        $f.Document.files[0].path = $case.Value
        Write-FixtureManifest $f
        Assert-RecoveryRefused $f 'unsafe_relative_path' $case.Name
    }

    $f = New-RecoveryFixture 'duplicate-source'
    $f.Document.files += [pscustomobject]@{path='SRC/main.PS1';kind='added_in_this_task';after_sha256=$f.Document.files[0].after_sha256}
    Write-FixtureManifest $f
    Assert-RecoveryRefused $f 'duplicate_source_path' 'duplicate-source'

    $f = New-RecoveryFixture 'backup-traversal'
    $f.Document.files[0].backup = '../outside.ps1'
    Write-FixtureManifest $f
    Assert-RecoveryRefused $f 'unsafe_relative_path' 'backup-traversal'

    $f = New-RecoveryFixture 'duplicate-backup'
    Copy-Item -LiteralPath $f.Main -Destination (Join-Path $f.Root 'src\Other.ps1')
    $f.Document.files += [pscustomobject]@{path='src/Other.ps1';kind='modified';backup=($initialBackupRoot.ToUpperInvariant() + '/main.PS1');before_sha256=$f.Document.files[0].before_sha256;after_sha256=$f.Document.files[0].after_sha256}
    Write-FixtureManifest $f
    Assert-RecoveryRefused $f 'duplicate_backup_path' 'duplicate-backup'

    $f = New-RecoveryFixture 'backup-source-overlap'
    $f.Document.files[0].backup = 'tests/Added.py'
    $f.Document.files[0].before_sha256 = $f.Document.files[1].after_sha256
    Write-FixtureManifest $f
    Assert-RecoveryRefused $f 'backup_outside_initial_root' 'backup-source-overlap'

    foreach ($case in @(
        @{Name='backup-runtime-data';Value='engine-data/Runtime.ps1';Code='backup_outside_initial_root'},
        @{Name='backup-wrong-root';Value='.scratch/public-mcp-tunnel-auth-unattended/resume-2-backup/Main.ps1';Code='backup_outside_initial_root'},
        @{Name='backup-root-prefix-alias';Value=($initialBackupRoot + '-extra/Main.ps1');Code='backup_outside_initial_root'},
        @{Name='backup-unsupported-extension';Value=($initialBackupRoot + '/Runtime.json');Code='backup_not_source_material'},
        @{Name='backup-mismatched-extension';Value=($initialBackupRoot + '/Main.py');Code='backup_not_source_material'}
    )) {
        $f = New-RecoveryFixture $case.Name
        $candidate = Join-Path $f.Root $case.Value
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($candidate))
        [IO.File]::WriteAllText($candidate, 'innocuous fixture bytes with a correct manifest hash', $utf8)
        $f.Document.files[0].backup = $case.Value
        $f.Document.files[0].before_sha256 = (Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-FixtureManifest $f
        Assert-RecoveryRefused $f $case.Code $case.Name
    }

    $f = New-RecoveryFixture 'runtime-data'
    $f.Document.files[0].path = 'data/settings.json'
    Write-FixtureManifest $f
    Assert-RecoveryRefused $f 'not_source_material' 'runtime-data'

    $f = New-RecoveryFixture 'wrong-repository'
    $f.Document.repository = Join-Path $tempRoot 'another-repository'
    Write-FixtureManifest $f
    Assert-RecoveryRefused $f 'repository_mismatch' 'wrong-repository'

    $f = New-RecoveryFixture 'existing-output'
    $output = Join-Path $tempRoot 'existing-output-package'
    [void][IO.Directory]::CreateDirectory($output)
    $sentinel = Join-Path $output 'preserve.txt'
    [IO.File]::WriteAllText($sentinel, 'existing output must survive', $utf8)
    $before = Get-RecoveryTreeSnapshot $f.Root
    $outputBefore = Get-RecoveryTreeSnapshot $output
    $caught = ''
    try { $null = & $preparer -Mode Stage -RepositoryRoot $f.Root -ManifestPath $f.Manifest -OutputDirectory $output }
    catch { $caught = $_.Exception.Message }
    Assert-RecoveryTest ($caught.Contains('RecoveryPreparation[output_exists]')) 'existing output is rejected'
    Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $output) -eq $outputBefore) 'existing output bytes survive rejection'
    Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $f.Root) -eq $before) 'existing-output rejection leaves sources unchanged'
    [void]$script:Cases.Add('existing-output')

    $linkTarget = Join-Path $tempRoot 'junction-target'
    [void][IO.Directory]::CreateDirectory($linkTarget)
    [IO.File]::WriteAllText((Join-Path $linkTarget 'Main.ps1'), 'outside fixture source tree', $utf8)
    $linkTargetBefore = Get-RecoveryTreeSnapshot $linkTarget
    foreach ($kind in @('source', 'backup')) {
        $f = New-RecoveryFixture ('reparse-' + $kind)
        $linkRelative = $(if ($kind -eq 'backup') { $initialBackupRoot + '/linked' } else { 'linked' })
        $link = Join-Path $f.Root $linkRelative
        [void](New-Item -ItemType Junction -Path $link -Target $linkTarget)
        try {
            if ($kind -eq 'source') { $f.Document.files[0].path = 'linked/Main.ps1' }
            else { $f.Document.files[0].backup = $linkRelative + '/Main.ps1' }
            Write-FixtureManifest $f
            Assert-RecoveryRefused $f 'reparse_point' ('reparse-' + $kind)
            Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $linkTarget) -eq $linkTargetBefore) 'reparse target bytes remain unchanged'
        } finally { [IO.Directory]::Delete($link) }
    }

    $f = New-RecoveryFixture 'reparse-output-parent'
    $link = Join-Path $tempRoot 'output-parent-link'
    [void](New-Item -ItemType Junction -Path $link -Target $linkTarget)
    try {
        Assert-RecoveryRefused $f 'reparse_point' 'reparse-output-parent' (Join-Path $link 'package')
        Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $linkTarget) -eq $linkTargetBefore) 'output reparse target remains unchanged'
    } finally { [IO.Directory]::Delete($link) }

    $f = New-RecoveryFixture 'reparse-repository'
    $link = Join-Path $tempRoot 'repository-link'
    [void](New-Item -ItemType Junction -Path $link -Target $f.Root)
    try {
        $before = Get-RecoveryTreeSnapshot $f.Root
        $caught = ''
        try { $null = & $preparer -RepositoryRoot $link -ManifestPath 'manifest.json' }
        catch { $caught = $_.Exception.Message }
        Assert-RecoveryTest ($caught.Contains('RecoveryPreparation[reparse_point]')) 'repository reparse point is rejected'
        Assert-RecoveryTest ((Get-RecoveryTreeSnapshot $f.Root) -eq $before) 'repository reparse target remains unchanged'
        [void]$script:Cases.Add('reparse-repository')
    } finally { [IO.Directory]::Delete($link) }

    Assert-RecoveryTest (@(Get-ChildItem -LiteralPath $tempRoot -Directory -Force | Where-Object Name -like '.recovery-stage-*').Count -eq 0) 'all rejected cases leave no staging directory'
} catch {
    $failure = $_
} finally {
    try {
        if ([IO.Directory]::Exists($tempRoot)) { [IO.Directory]::Delete($tempRoot, $true) }
    } catch { $cleanupError = $_.Exception.Message }
}

$report = [pscustomobject]@{
    Engine = [string]$PSVersionTable.PSVersion
    Passed = $script:Passed
    CaseCount = $script:Cases.Count
    Cases = @($script:Cases)
    Result = $(if ($null -eq $failure -and -not $cleanupError) { 'PASS' } else { 'FAIL' })
    Failure = $(if ($failure) { $failure.Exception.Message } else { '' })
    CleanupError = $cleanupError
    TemporaryTreeRemoved = (-not [IO.Directory]::Exists($tempRoot))
    RealRepositoryStaged = $false
    ProductionActionsPerformed = $false
    SourceSha256 = (Get-FileHash -LiteralPath $preparer -Algorithm SHA256).Hash.ToLowerInvariant()
    TestSha256 = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
    CheckedUtc = [DateTime]::UtcNow.ToString('o')
}
if ($EvidencePath) {
    [void][IO.Directory]::CreateDirectory((Split-Path $EvidencePath -Parent))
    [IO.File]::WriteAllText($EvidencePath, ($report | ConvertTo-Json -Depth 6), $utf8)
}
if ($failure) { throw $failure }
if ($cleanupError) { throw ('Test cleanup failed: ' + $cleanupError) }
Write-Host ("PASS recovery material preparation: " + $script:Passed + " assertions, " + $script:Cases.Count + " cases.")
