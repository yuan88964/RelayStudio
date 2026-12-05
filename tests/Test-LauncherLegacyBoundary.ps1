param(
    [string]$SourcePath = '',
    [string]$ExpectedSourceSha256 = '',
    [string]$EvidenceDirectory = ''
)

# Compile the checked-in C# literal without executing the build script or Program.Main.
# Run only private ParseArgs/RunLegacyWpf against a new, fixed, harmless legacy stub.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path $PSScriptRoot -Parent
if (-not $SourcePath) { $SourcePath = Join-Path $repoRoot 'scripts\build-launcher.ps1' }
$SourcePath = [IO.Path]::GetFullPath($SourcePath)
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5) {
    throw 'This .NET Framework boundary test requires Windows PowerShell 5.1 -STA.'
}
if ([Threading.Thread]::CurrentThread.ApartmentState -ne [Threading.ApartmentState]::STA) {
    throw 'Run this test in a fresh Windows PowerShell 5.1 process with -STA.'
}

function Get-FileSha256 {
    param([string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '').ToLowerInvariant())
    } finally { $sha.Dispose() }
}

$script:Checks = New-Object 'Collections.Generic.List[object]'
function Test-BoundaryCondition {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    $script:Checks.Add([pscustomobject]@{ name = $Name; passed = $Condition; detail = $Detail })
}

$sourceBytes = [IO.File]::ReadAllBytes($SourcePath)
$sourceHash = Get-FileSha256 $SourcePath
if ($ExpectedSourceSha256 -and $sourceHash -ne $ExpectedSourceSha256.ToLowerInvariant()) {
    throw 'Source hash does not match the reviewed version.'
}
$evidencePath = $null
if ($EvidenceDirectory) {
    $evidencePath = [IO.Path]::GetFullPath($EvidenceDirectory)
    if (Test-Path -LiteralPath $evidencePath) { throw 'EvidenceDirectory must be a new directory.' }
    [void][IO.Directory]::CreateDirectory($evidencePath)
    [IO.File]::WriteAllBytes((Join-Path $evidencePath 'source.ps1'), $sourceBytes)
}
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('relay-legacy-boundary-' + [Guid]::NewGuid().ToString('N'))
if (Test-Path -LiteralPath $tempRoot) { throw 'The unique temporary directory already exists.' }
[void][IO.Directory]::CreateDirectory($tempRoot)

$caseResults = New-Object 'Collections.Generic.List[object]'
$compilerOutput = ''
$infrastructureError = $null
$cleanupError = $null
$currentStage = 'setup'
$currentCase = $null
$report = [ordered]@{
    task_id = 'tsk_7797d28379e94656'
    suite = 'Launcher legacy fallback isolation boundary'
    recorded_utc = [DateTime]::UtcNow.ToString('o')
    source_path = $SourcePath
    source_sha256 = $sourceHash
    source_unchanged = $false
    powershell_version = $PSVersionTable.PSVersion.ToString()
    apartment_state = [string][Threading.Thread]::CurrentThread.ApartmentState
    temporary_root = $tempRoot
    temporary_root_absent = $false
    build_script_executed = $false
    program_main_invoked = $false
    production_legacy_script_executed = $false
    production_modules_imported = $false
    fallback_calls = @()
    legacy_signature = ''
    compiler_exit_code = $null
    compiled_assembly_sha256 = $null
    cases = @()
    checks = @()
    infrastructure_error = $null
    failure_stage = $null
    failure_case = $null
    script_stack_trace = $null
    position_message = $null
    cleanup_error = $null
    passed = $false
}

try {
    $currentStage = 'extract_source'
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($SourcePath, [ref]$tokens, [ref]$parseErrors)
    if (@($parseErrors).Count -ne 0) { throw 'Build source has PowerShell parse errors.' }
    $assignments = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -eq 'csSource'
    }, $true))
    if ($assignments.Count -ne 1 -or
        $assignments[0].Right -isnot [Management.Automation.Language.CommandExpressionAst] -or
        $assignments[0].Right.Expression -isnot [Management.Automation.Language.StringConstantExpressionAst] -or
        $assignments[0].Right.Expression.StringConstantType -ne 'SingleQuotedHereString') {
        throw 'Expected exactly one literal, single-quoted csSource assignment.'
    }
    $csSource = [string]$assignments[0].Right.Expression.Value
    $calls = @([regex]::Matches($csSource, '\breturn\s+RunLegacyWpf\s*\((?<args>[^()\r\n]*)\)\s*;'))
    $report.fallback_calls = @($calls | ForEach-Object { $_.Groups['args'].Value.Trim() })
    Test-BoundaryCondition 'four_legacy_fallback_call_sites_present' ($calls.Count -eq 4)
    Test-BoundaryCondition 'every_fallback_passes_complete_launch_options' (
        $calls.Count -eq 4 -and @($calls | Where-Object { $_.Groups['args'].Value.Trim() -ne 'opts' }).Count -eq 0
    )

    $cscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $wvCore = Join-Path $repoRoot 'bin\webview2\Microsoft.Web.WebView2.Core.dll'
    $wvForms = Join-Path $repoRoot 'bin\webview2\Microsoft.Web.WebView2.WinForms.dll'
    $sma = [Management.Automation.PowerShell].Assembly.Location
    foreach ($dependency in @($cscPath, $wvCore, $wvForms, $sma)) {
        if (-not (Test-Path -LiteralPath $dependency -PathType Leaf)) {
            throw ('Missing local compilation dependency: ' + $dependency)
        }
    }
    $csPath = Join-Path $tempRoot 'LauncherBoundaryCandidate.cs'
    $assemblyPath = Join-Path $tempRoot 'LauncherBoundaryCandidate.exe'
    [IO.File]::WriteAllText($csPath, $csSource, (New-Object Text.UTF8Encoding($true)))
    $cscArgs = @(
        '/nologo', '/target:winexe', '/platform:x64', '/optimize+',
        ('/out:' + $assemblyPath),
        ('/reference:' + $sma), ('/reference:' + $wvCore), ('/reference:' + $wvForms),
        '/reference:System.Windows.Forms.dll', '/reference:System.Drawing.dll',
        '/reference:System.Web.Extensions.dll', $csPath
    )
    $currentStage = 'compile_source'
    $compilerLines = @(& $cscPath @cscArgs 2>&1)
    $report.compiler_exit_code = $LASTEXITCODE
    $compilerOutput = ($compilerLines | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $assemblyPath -PathType Leaf)) {
        throw 'Compilation failed; see compiler.log.'
    }
    $report.compiled_assembly_sha256 = Get-FileSha256 $assemblyPath

    # Load bytes so the test can remove only its own compiled artifact before exiting.
    # Loading this assembly does not invoke its entry point.
    $currentStage = 'reflect_entry_points'
    $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($assemblyPath))
    $programType = $assembly.GetType('RelayStudioLauncher.Program', $true)
    $optionsType = $assembly.GetType('RelayStudioLauncher.LaunchOptions', $true)
    $binding = [Reflection.BindingFlags]'NonPublic, Static'
    $parseMethod = $programType.GetMethod('ParseArgs', $binding)
    $legacyMethod = $programType.GetMethod('RunLegacyWpf', $binding)
    if ($null -eq $parseMethod -or $null -eq $legacyMethod) { throw 'Expected private entry methods were not found.' }
    $parameters = @($legacyMethod.GetParameters())
    $usesOptions = $parameters.Count -eq 1 -and $parameters[0].ParameterType -eq $optionsType
    $usesOldSignature = $parameters.Count -eq 2 -and
        $parameters[0].ParameterType -eq [string] -and $parameters[1].ParameterType -eq [bool]
    if (-not $usesOptions -and -not $usesOldSignature) { throw 'Unexpected RunLegacyWpf signature.' }
    $report.legacy_signature = if ($usesOptions) { 'LaunchOptions' } else { 'string,bool (before-fix adapter)' }
    Test-BoundaryCondition 'legacy_entry_receives_complete_launch_options' $usesOptions

    $stub = @'
param([switch]$StartMinimized)
$record = [ordered]@{ start_minimized = [bool]$StartMinimized; script_path = $PSCommandPath }
[IO.File]::WriteAllText(
    (Join-Path $PSScriptRoot 'legacy-marker.json'),
    ($record | ConvertTo-Json -Compress),
    (New-Object Text.UTF8Encoding($false))
)
'@
    $cases = @(
        @{ name = 'ordinary_default'; args = @(); allowed = $true; minimized = $false },
        @{ name = 'explicit_legacy_default'; args = @('--legacy'); allowed = $true; minimized = $false },
        @{ name = 'legacy_minimized'; args = @('--legacy', '--minimized'); allowed = $true; minimized = $true },
        @{ name = 'legacy_equivalent_default_root'; args = @('--legacy', '--data-root', '@default@'); allowed = $true; minimized = $false },
        @{ name = 'equivalent_default_root'; args = @('--data-root', '@default@'); allowed = $true; minimized = $false },
        @{ name = 'isolated'; args = @('--isolated'); allowed = $false; minimized = $false },
        @{ name = 'skip_boot'; args = @('--skip-boot-services'); allowed = $false; minimized = $false },
        @{ name = 'custom_root'; args = @('--data-root', '@custom@'); allowed = $false; minimized = $false },
        @{ name = 'smoke'; args = @('--smoke-test', '@receipt@'); allowed = $false; minimized = $false },
        @{ name = 'legacy_isolated'; args = @('--legacy', '--isolated'); allowed = $false; minimized = $false },
        @{ name = 'legacy_skip_boot'; args = @('--legacy', '--skip-boot-services'); allowed = $false; minimized = $false },
        @{ name = 'legacy_custom_root'; args = @('--legacy', '--data-root', '@custom@'); allowed = $false; minimized = $false },
        @{ name = 'legacy_smoke'; args = @('--legacy', '--smoke-test', '@receipt@'); allowed = $false; minimized = $false },
        @{ name = 'combined_restrictions'; args = @('--isolated', '--skip-boot-services', '--data-root', '@custom@', '--smoke-test', '@receipt@'); allowed = $false; minimized = $false },
        @{ name = 'legacy_combined_restrictions'; args = @('--legacy', '--isolated', '--skip-boot-services', '--data-root', '@custom@', '--smoke-test', '@receipt@'); allowed = $false; minimized = $false }
    )
    foreach ($case in $cases) {
        $currentStage = 'prepare_fixture'
        $currentCase = [string]$case.name
        $caseDir = Join-Path $tempRoot $case.name
        [void][IO.Directory]::CreateDirectory($caseDir)
        $stubPath = Join-Path $caseDir '连接管理.ps1'
        $markerPath = Join-Path $caseDir 'legacy-marker.json'
        $receiptPath = Join-Path $caseDir 'smoke-error.json'
        [IO.File]::WriteAllText($stubPath, $stub, (New-Object Text.UTF8Encoding($true)))
        $arguments = @($case.args | ForEach-Object {
            switch -Exact ($_) {
                '@default@' { (Join-Path $caseDir 'data\..\data\').ToUpperInvariant(); break }
                '@custom@' { Join-Path $caseDir 'separate-data'; break }
                '@receipt@' { $receiptPath; break }
                default { [string]$_; break }
            }
        })
        $currentStage = 'parse_args'
        $parseArguments = New-Object 'object[]' 2
        $parseArguments[0] = $caseDir.PSObject.BaseObject
        $parseArguments[1] = ([string[]]$arguments).PSObject.BaseObject
        $opts = ($parseMethod.Invoke($null, $parseArguments)).PSObject.BaseObject
        if ($usesOptions) {
            $invokeArguments = New-Object 'object[]' 1
            $invokeArguments[0] = $opts.PSObject.BaseObject
        } else {
            $invokeArguments = New-Object 'object[]' 2
            # This reproduces exactly the old call sites while keeping BaseDir at the fixture.
            $invokeArguments[0] = ($optionsType.GetField('BaseDir').GetValue($opts.PSObject.BaseObject)).PSObject.BaseObject
            $invokeArguments[1] = ($optionsType.GetField('StartMinimized').GetValue($opts.PSObject.BaseObject)).PSObject.BaseObject
        }
        $currentStage = 'invoke_legacy'
        $returnCode = [int]$legacyMethod.Invoke($null, $invokeArguments)
        $currentStage = 'check_case_result'
        $markerExists = Test-Path -LiteralPath $markerPath -PathType Leaf
        $receiptExists = Test-Path -LiteralPath $receiptPath -PathType Leaf
        $hasSmoke = $arguments -contains '--smoke-test'
        $marker = if ($markerExists) { [IO.File]::ReadAllText($markerPath) | ConvertFrom-Json } else { $null }
        $receipt = if ($receiptExists) { [IO.File]::ReadAllText($receiptPath) | ConvertFrom-Json } else { $null }
        $casePassed = if ($case.allowed) { $returnCode -eq 0 -and $markerExists } else { $returnCode -ne 0 -and -not $markerExists }
        Test-BoundaryCondition ($case.name + '_entry_result_and_marker') $casePassed (
            'return_code=' + $returnCode + '; marker=' + $markerExists
        )
        if ($case.allowed) {
            $markerMatches = $null -ne $marker -and
                [bool]$marker.start_minimized -eq [bool]$case.minimized -and
                [string]::Equals([string]$marker.script_path, $stubPath, [StringComparison]::OrdinalIgnoreCase)
            Test-BoundaryCondition ($case.name + '_ordinary_parameters_preserved') $markerMatches
            $casePassed = $casePassed -and $markerMatches
        }
        if ($hasSmoke) {
            $receiptRejected = $null -ne $receipt -and $receipt.ok -eq $false -and -not [string]::IsNullOrWhiteSpace([string]$receipt.error)
            Test-BoundaryCondition ($case.name + '_smoke_error_receipt') $receiptRejected
            $casePassed = $casePassed -and $receiptRejected
        } else {
            Test-BoundaryCondition ($case.name + '_no_unrequested_receipt') (-not $receiptExists)
            $casePassed = $casePassed -and -not $receiptExists
        }
        $caseResults.Add([pscustomobject]@{
            name = $case.name; expected_allowed = $case.allowed; arguments = $arguments
            return_code = $returnCode; marker_exists = $markerExists; marker = $marker
            smoke_receipt_exists = $receiptExists; smoke_receipt = $receipt; passed = [bool]$casePassed
        })
    }
} catch {
    $infrastructureError = $_.Exception.GetBaseException().Message
    $report.failure_stage = $currentStage
    $report.failure_case = $currentCase
    $report.script_stack_trace = $_.ScriptStackTrace
    $report.position_message = $_.InvocationInfo.PositionMessage
} finally {
    try {
        $report.source_unchanged = (Get-FileSha256 $SourcePath) -eq $sourceHash
        Test-BoundaryCondition 'reviewed_source_unchanged_during_run' $report.source_unchanged
    } catch {
        Test-BoundaryCondition 'reviewed_source_unchanged_during_run' $false
    }
    try {
        if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction Stop }
    } catch { $cleanupError = $_.Exception.GetBaseException().Message }
    $report.temporary_root_absent = -not (Test-Path -LiteralPath $tempRoot)
    Test-BoundaryCondition 'owned_temporary_directory_removed' $report.temporary_root_absent
}

$report.cases = @($caseResults.ToArray())
$report.checks = @($script:Checks.ToArray())
$report.infrastructure_error = $infrastructureError
$report.cleanup_error = $cleanupError
$passedChecks = @($script:Checks | Where-Object { $_.passed }).Count
$failedChecks = @($script:Checks | Where-Object { -not $_.passed }).Count
$report.passed = $failedChecks -eq 0 -and $null -eq $infrastructureError -and $null -eq $cleanupError -and $caseResults.Count -eq 15
if ($evidencePath) {
    [IO.File]::WriteAllText((Join-Path $evidencePath 'compiler.log'), $compilerOutput, (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $evidencePath 'result.json'), ($report | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding($false)))
}
[pscustomobject]@{
    passed = $report.passed; cases = $caseResults.Count; passed_checks = $passedChecks; failed_checks = $failedChecks
    source_sha256 = $sourceHash; evidence_directory = $evidencePath
    infrastructure_error = $infrastructureError; cleanup_error = $cleanupError
    temporary_root_absent = $report.temporary_root_absent
} | ConvertTo-Json -Depth 4
if (-not $report.passed) { exit 1 }
