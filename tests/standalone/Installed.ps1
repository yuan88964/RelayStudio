# Copy this suite with Test-StandaloneInstall.ps1 to a disposable interactive Windows guest.
param([string]$RepoRoot, [string]$Installer)
$ErrorActionPreference = 'Stop'
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$principal=New-Object Security.Principal.WindowsPrincipal($identity)
$os=Get-CimInstance Win32_OperatingSystem
$machine=Get-CimInstance Win32_ComputerSystem
Assert-Standalone ($os.ProductType -eq 1 -and $os.Caption -match 'Windows (10|11)' -and [Environment]::Is64BitOperatingSystem) 'A Windows 10/11 x64 client guest is required.'
Assert-Standalone (($machine.Model + ' ' + $machine.Manufacturer) -match 'Virtual Machine|VMware|VirtualBox|QEMU|KVM|Parallels|Sandbox') 'Refusing physical or unrecognized host.'
Assert-Standalone (-not [IO.Directory]::Exists('D:\')) 'A fresh guest with no D drive is required.'
Assert-Standalone (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) 'Use a non-elevated ordinary test account.'
Assert-Standalone ([Environment]::UserInteractive) 'A visible guest desktop is required.'
foreach($command in @('python.exe','node.exe','go.exe','git.exe')){
    $installed=@(Get-Command $command -CommandType Application -All -ErrorAction SilentlyContinue | Where-Object {$_.Path -notlike '*\Microsoft\WindowsApps\*'})
    Assert-Standalone ($installed.Count -eq 0) "Test image includes development software: $command"
}
$inputMsi=Get-Item -LiteralPath $Installer
$folder=$inputMsi.DirectoryName
$machinePlan=Get-Content -Raw -LiteralPath (Join-Path $folder 'guest-plan.json') | ConvertFrom-Json
function Get-GuestHash($Path) {
    $sha=[Security.Cryptography.SHA256]::Create()
    $stream=[IO.File]::OpenRead($Path)
    try {return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','').ToLowerInvariant()}
    finally {$stream.Dispose();$sha.Dispose()}
}
function CheckedMsi($file,$pin) {
    Assert-Standalone ($file.Extension -ieq '.msi' -and $pin -match '^[0-9a-f]{64}$' -and (Get-GuestHash $file.FullName) -eq $pin) 'MSI differs from the build being assessed.'
}
CheckedMsi $inputMsi $machinePlan.candidate_sha256
$phase=Read-Host 'On a new guest snapshot enter Fresh or Upgrade'
Assert-Standalone ($phase -cin @('Fresh','Upgrade')) 'Choose a valid test phase.'
$platformCase=if($phase -ceq 'Fresh') { Read-Host 'On this clean snapshot test only chatgpt, gemini or claude' } else {'all'}
Assert-Standalone (($phase -ceq 'Upgrade' -and $platformCase -ceq 'all') -or ($phase -ceq 'Fresh' -and $platformCase -cin @('chatgpt','gemini','claude'))) 'Fresh requires exactly one platform; Upgrade verifies all three.'
$testedPlatforms=if($platformCase -ceq 'all') {@('chatgpt','gemini','claude')} else {@($platformCase)}
$root=Join-Path $env:LOCALAPPDATA 'Programs\RelayStudio'
Assert-Standalone ($root -match '[\u3400-\u9fff]' -and $root.Contains(' ')) 'Prepare a clean guest standard account with a CJK character and space in its actual profile directory.'
$data=Join-Path $env:LOCALAPPDATA 'RelayStudio'
Assert-Standalone (-not (Test-Path -LiteralPath $root) -and -not (Test-Path -LiteralPath $data)) 'The install directory or user profile already exists; revert snapshot.'
$run=[Guid]::NewGuid().ToString('N')
$evidence=Join-Path $env:USERPROFILE ("RelayStudio-test-"+$run)
$project=Join-Path $evidence (([char]0x9879).ToString()+[char]0x76ee+' sample')
[void][IO.Directory]::CreateDirectory($project)
Write-Host "Save the two redacted PNGs in this directory during the indicated steps: $evidence"
$sentinel=Join-Path $project 'keep.txt'
[IO.File]::WriteAllText($sentinel,$run)
function Confirm-Gui($message) {
    Write-Host $message
    Assert-Standalone ((Read-Host 'Type PASS only if you actually observed this in the guest') -ceq 'PASS') $message
}
function Install-GuestMsi($file,$label) {
    $params='/i "'+$file.FullName+'" /l*v "'+(Join-Path $evidence ($label+'.log'))+'"'
    $result=Start-Process msiexec.exe -ArgumentList $params -Wait -PassThru
    Assert-Standalone ($result.ExitCode -eq 0) "MSI did not complete ($label): $($result.ExitCode)"
    Assert-Standalone (Test-Path -LiteralPath (Join-Path $root 'RelayStudio.exe') -PathType Leaf) 'Installed launcher not found.'
}
function Open-GuestApp {
    $shortcuts=@(Get-ChildItem -LiteralPath ([Environment]::GetFolderPath('Programs')) -Filter 'RelayStudio*.lnk' -Recurse)
    $ws=New-Object -ComObject WScript.Shell
    $expected=Join-Path $root 'RelayStudio.exe'
    $entry=@($shortcuts|Where-Object {$ws.CreateShortcut($_.FullName).TargetPath -ieq $expected})
    Assert-Standalone ($entry.Count -gt 0) 'Start menu shortcut does not target this install.'
    Invoke-Item -LiteralPath $entry[0].FullName
    Confirm-Gui 'Verify the modern workbench actually opens, not an error or legacy window; check local components are ready. Do not start a public tunnel.'
    foreach($name in @('bin\relaystudio-core.exe','bin\python\python.exe')){
        $expectedExe=Join-Path $root $name
        $owned=@(Get-CimInstance Win32_Process | Where-Object {$_.ExecutablePath -ieq $expectedExe})
        Assert-Standalone ($owned.Count -gt 0) "Required packaged local process is not running: $name"
    }
}
function Close-GuestApp {
    Confirm-Gui 'Use Exit in the guest (including tray). Wait for the workbench to exit.'
    Assert-Standalone (@(Get-Process -Name RelayStudio -ErrorAction SilentlyContinue|Where-Object {$_.Path -ieq (Join-Path $root 'RelayStudio.exe')}).Count -eq 0) 'Workbench has not exited.'
}
function Verify-Workspace {
    $cfg=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $data 'settings.json') | ConvertFrom-Json
    Assert-Standalone ($cfg.workspace_directory -ieq $project) 'Saved workspace did not survive.'
}
# This reader observes only guest state written by the real UI; it never imports
# the application or calls its configuration APIs, and never decrypts secrets.
function Read-CaseState {
    $state=[ordered]@{}
    foreach($platform in $testedPlatforms){
        $name="guest-$platform-$run"
        if($platform -ceq 'chatgpt'){
            $store=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $data 'credential-profiles.json') | ConvertFrom-Json
            $items=@($store.profiles | Where-Object {$_.platform -ceq 'chatgpt' -and $_.name -ceq $name})
            Assert-Standalone ($items.Count -eq 1) 'The UI did not persist the named ChatGPT test profile.'
            $item=$items[0]
            Assert-Standalone ($item.tunnel_id -ceq 'tunnel_0123456789abcdef0123456789abcdef') 'Saved ChatGPT tunnel differs from the dummy value.'
            Assert-Standalone ($store.active_profile_by_platform.chatgpt -ceq $item.id) 'ChatGPT active profile was not saved.'
            Assert-Standalone ($item.key_file -cmatch '^[a-zA-Z0-9_.-]+[.]dpapi$') 'Unexpected guest credential file path.'
            $keyPath=Join-Path $data $item.key_file
            Assert-Standalone ((Get-Item -LiteralPath $keyPath).Length -gt 0) 'Encrypted dummy key is missing.'
            $state[$platform]=@($item.id,$item.name,$item.kind,$item.tunnel_id,$item.base_url,(Get-GuestHash $keyPath))
        } else {
            $store=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $data 'public-tunnels.json') | ConvertFrom-Json
            $items=@($store.items | Where-Object {$_.name -ceq $name -and -not $_.is_builtin})
            Assert-Standalone ($items.Count -eq 1) 'The UI did not persist the named public-tunnel test configuration.'
            $item=$items[0]
            Assert-Standalone ($item.base_url -ceq "https://$platform-fixture.invalid") 'Saved public URL differs from the dummy value.'
            Assert-Standalone ($store.selected_by_platform.$platform -ceq $item.id) 'Selected public-tunnel configuration was not saved.'
            Assert-Standalone (-not $item.desired_running) 'A dummy public tunnel must remain stopped.'
            $state[$platform]=@($item.id,$item.name,$item.base_url,$store.selected_by_platform.$platform)
        }
    }
    if($platformCase -cin @('gemini','claude')){
        Assert-Standalone (@(Get-ChildItem -LiteralPath $data -Filter 'openai-key*.dpapi').Count -eq 0) 'This isolated platform case must not require ChatGPT credentials.'
    }
    return (ConvertTo-Json -InputObject $state -Depth 6 -Compress)
}
if($phase -ceq 'Upgrade'){
    $old=Get-Item -LiteralPath (Join-Path $folder 'previous-test.msi')
    CheckedMsi $old $machinePlan.previous_sha256
    Assert-Standalone ($machinePlan.previous_sha256 -ne $machinePlan.candidate_sha256) 'Upgrade needs two distinct MSI builds.'
    Install-GuestMsi $old 'previous'
} else {Install-GuestMsi $inputMsi 'fresh'}
Open-GuestApp
Write-Host "Select this project: $project"
Write-Host "Capture the first-start screenshot: $(Join-Path $evidence 'first-start.png')"
foreach($platform in $testedPlatforms){
    Write-Host "Create and select only the following named configuration in the actual UI: guest-$platform-$run"
    if($platform -ceq 'chatgpt'){
        Write-Host 'Use tunnel_0123456789abcdef0123456789abcdef and dummy key sk-offline-fixture-not-real. Save only; do not connect.'
    } else {
        Write-Host "Create a custom public-tunnel configuration with URL https://$platform-fixture.invalid and select it for $platform. Do not connect, detect or test. Only configure the platforms named by this test case."
    }
    Confirm-Gui 'Observe the named configuration saved, not platform verified. Do not expose a key in the screenshot.'
}
Verify-Workspace
$savedCaseState=Read-CaseState
$extensionPath=Join-Path $root 'browser-bridge'
Assert-Standalone (Test-Path -LiteralPath (Join-Path $extensionPath 'manifest.json')) 'Extension payload is missing.'
Confirm-Gui 'Load the extension from the displayed folder in a new browser profile using developer mode. Do not sign into a real platform.'
Close-GuestApp
Open-GuestApp
Verify-Workspace
Assert-Standalone ((Read-CaseState) -ceq $savedCaseState) 'Saved configuration changed after fully closing and reopening.'
Confirm-Gui 'In the reopened UI, observe the same selected configuration, workspace and unverified state; no platform is falsely marked verified. For a Fresh case, the other platforms remain unconfigured. Capture restored-settings.png.'
Close-GuestApp
if($phase -ceq 'Upgrade'){
    Install-GuestMsi $inputMsi 'upgrade'
    Open-GuestApp
    Verify-Workspace
    Assert-Standalone ((Read-CaseState) -ceq $savedCaseState) 'Saved configurations changed during upgrade.'
    Confirm-Gui 'Observe all saved selections and the same extension directory after upgrade. Update restored-settings.png to show the upgraded application.'
    Close-GuestApp
}
foreach($shot in @('first-start.png','restored-settings.png')){
    $path=Join-Path $evidence $shot
    Write-Host "Save your redacted screenshot as: $path"
    Confirm-Gui 'Confirm you saved the requested screenshot.'
    Assert-Standalone ((Get-Item -LiteralPath $path).Length -gt 24) 'Required screenshot missing.'
    $bytes=[IO.File]::ReadAllBytes($path)
    Assert-Standalone ([BitConverter]::ToString($bytes,0,8) -eq '89-50-4E-47-0D-0A-1A-0A') 'Screenshot is not a PNG file.'
}
$result=Start-Process msiexec.exe -ArgumentList ('/x "'+$inputMsi.FullName+'" /l*v "'+(Join-Path $evidence 'uninstall.log')+'"') -Wait -PassThru
Assert-Standalone ($result.ExitCode -eq 0 -and -not (Test-Path (Join-Path $root 'RelayStudio.exe'))) 'Uninstall did not remove application.'
Assert-Standalone ([IO.File]::ReadAllText($sentinel) -ceq $run) 'Uninstall removed or modified the project.'
[ordered]@{stage='interactive-clean-windows';phase=$phase;platform_case=$platformCase;configuration_readback='guest-files-and-observed-ui';restart_observed=$true;windows=$os.Caption;build=$os.BuildNumber;candidate_sha256=$machinePlan.candidate_sha256;candidate_file=$inputMsi.Name;platform_e2e='not-run';screenshots=@('first-start.png','restored-settings.png');observed_utc=[DateTime]::UtcNow.ToString('o')} | ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $evidence 'receipt.json')
Write-Host "Guest evidence: $evidence"
