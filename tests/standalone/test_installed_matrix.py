"""Exercise only the guest readback function against inert temporary JSON, never an app."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

class InstalledMatrix(unittest.TestCase):
    def test_each_platform_readback_and_rejects_changed_or_wrong_selection(self):
        for platform in ('chatgpt', 'gemini', 'claude'):
            with self.subTest(platform=platform), tempfile.TemporaryDirectory(prefix='guest-readback-') as tmp:
                folder = Path(tmp)
                name = 'guest-' + platform + '-fixture'
                if platform == 'chatgpt':
                    (folder/'dummy.dpapi').write_bytes(b'inert-encrypted-key-fixture')
                    doc = dict(active_profile_by_platform=dict(chatgpt='p'), profiles=[dict(id='p', name=name,
                        platform='chatgpt', kind='tunnel', tunnel_id='tunnel_0123456789abcdef0123456789abcdef',
                        base_url='https://api.openai.com/v1', key_file='dummy.dpapi')])
                    file = 'credential-profiles.json'
                else:
                    doc = dict(selected_by_platform={platform:'p'}, items=[dict(id='p', name=name,
                        is_builtin=False, desired_running=False, base_url='https://'+platform+'-fixture.invalid')])
                    file = 'public-tunnels.json'
                (folder/file).write_text(json.dumps(doc), encoding='utf8')
                script = r'''
param($Suite,$Data,$Platform)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$e=$null;$t=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($Suite,[ref]$t,[ref]$e)
if($e){throw $e[0]}
$hashFn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-GuestHash'},$true)
. ([scriptblock]::Create($hashFn.Extent.Text))
$fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Read-CaseState'},$true)
. ([scriptblock]::Create($fn.Extent.Text))
function Assert-Standalone([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message}}
$data=$Data;$platformCase=$Platform;$testedPlatforms=@($Platform);$run='fixture'
$before=Read-CaseState
if((Read-CaseState) -cne $before){throw 'Unchanged state mismatch'}
if($Platform -ceq 'chatgpt'){
    [IO.File]::WriteAllText((Join-Path $data 'dummy.dpapi'),'different inert fixture')
    if((Read-CaseState) -ceq $before){throw 'Did not detect credential bytes changed'}
    $file=Join-Path $data 'credential-profiles.json'
    $obj=Get-Content -Raw -LiteralPath $file|ConvertFrom-Json
    $obj.active_profile_by_platform.chatgpt='wrong'
} else {
    $file=Join-Path $data 'public-tunnels.json'
    $obj=Get-Content -Raw -LiteralPath $file|ConvertFrom-Json
    $obj.selected_by_platform.$Platform='wrong'
}
$obj|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $file -Encoding UTF8
$rejected=$false
try{Read-CaseState|Out-Null}catch{$rejected=$true}
if(-not $rejected){throw 'Wrong selected profile accepted'}
'fixture-readback-passed'
'''
                path = folder/'probe.ps1'
                path.write_text(script, encoding='utf8')
                result = subprocess.run(['powershell.exe','-NoProfile','-File',str(path),'-Suite',
                    str(ROOT/'tests/standalone/Installed.ps1'),'-Data',str(folder),'-Platform',platform],
                    capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode,0,result.stdout+result.stderr)
                self.assertIn('fixture-readback-passed',result.stdout)

if __name__ == '__main__':
    unittest.main()
