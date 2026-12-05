"""Build inert temporary MSIs and read their tables. Never install or launch them."""
import argparse
import importlib.util
import json
import hashlib
import io
from pathlib import Path
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('msi_builder', ROOT / 'scripts/build-windows-installer.py')
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


def prove(wix_archive):
    reports = []
    assertions = 0
    with tempfile.TemporaryDirectory(prefix='relaystudio-inert-msi-') as directory:
        root = Path(directory)
        tool_bytes = Path(wix_archive).read_bytes()
        assert hashlib.sha256(tool_bytes).hexdigest() == builder.WIX_SHA256, 'Unpinned WiX archive'
        wix_bin = root / 'wix'
        with zipfile.ZipFile(io.BytesIO(tool_bytes)) as archive:
            archive.extractall(wix_bin)
        for version in ['1.2.3', '1.2.4']:
            scratch = root / version
            scratch.mkdir()
            files = {'RelayStudio.exe': b'INERT FIXTURE - NOT AN EXECUTABLE',
                     'LICENSE': b'Inert fixture, not a product license.',
                     'browser-bridge/manifest.json': b'{"manifest_version":3}',
                     'ui/index.html': b'<title>Inert fixture</title>',
                     '\u8fde\u63a5\u7ba1\u7406.ps1': b'# inert fixture'}
            for name, data in files.items():
                path = scratch / 'payload' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            output = scratch / 'inert.msi'
            builder.compile_msi(files, version, wix_bin, output, scratch)
            result = subprocess.run(['powershell.exe', '-NoProfile', '-File',
                str(ROOT / 'scripts/inspect-windows-installer.ps1'), '-Installer', str(output)],
                capture_output=True, check=True, encoding='utf-8')
            report = json.loads(result.stdout)
            assert report['summary_wordcount'] & 8, 'MSI must not require elevation'
            tables = report['tables']
            properties = {row['Property']: row['Value'] for row in tables['Property']}
            assert properties['ProductVersion'] == version
            assert properties['UpgradeCode'].strip('{}') == builder.UPGRADE_CODE
            assert properties.get('ALLUSERS', '') == ''
            assert properties['INSTALLLEVEL'] == '1'
            features = {row['Feature']: row for row in tables['Feature']}
            assert features['DesktopShortcut']['Level'] == '2'
            assert features['Application']['Level'] == '1'
            assert {row['Directory_'] for row in tables['Shortcut']} == {'ProgramMenuFolder', 'DesktopFolder'}
            assert all(row['Target'] == '[INSTALLFOLDER]RelayStudio.exe' for row in tables['Shortcut'])
            dirs = {row['Directory']: row for row in tables['Directory']}
            assert dirs['INSTALLFOLDER']['Directory_Parent'] == 'UserPrograms'
            assert dirs['UserPrograms']['Directory_Parent'] == 'LocalAppDataFolder'
            assert 'data' not in {row['DefaultDir'] for row in tables['Directory']}
            assert 'workspace' not in {row['DefaultDir'] for row in tables['Directory']}
            assert len(tables['File']) == 5
            assert any(row['FileName'].split('|')[-1] == '\u8fde\u63a5\u7ba1\u7406.ps1' for row in tables['File'])
            assert all(row['Root'] == '1' for row in tables['Registry'])
            assert all(row['Key'] == r'Software\RelayStudio\Installer' for row in tables['Registry'])
            assert any(row['Action'] == 'RemoveExistingProducts' for row in tables['InstallExecuteSequence'])
            assert len(tables['Upgrade']) == 2
            assert any('WEBVIEW2_USER' in row['Condition'] for row in tables['LaunchCondition'])
            assert all(row['Action'] not in {'LaunchApplication', 'StartServices', 'StopServices'}
                       for row in tables['CustomAction'])
            assertions += 21
            reports.append(report)
        props = [{row['Property']: row['Value'] for row in report['tables']['Property']} for report in reports]
        assert props[0]['ProductCode'] != props[1]['ProductCode']
        assert reports[0]['tables']['Directory'] == reports[1]['tables']['Directory']
        assert reports[0]['tables']['Component'] == reports[1]['tables']['Component']
        assertions += 3
    return {'checks_run': assertions, 'versions': ['1.2.3', '1.2.4'], 'installed': False,
            'payload': 'inert temporary fixture; not actual product',
            'acceptance': 'MSI tables only; real installation/startup/upgrade/uninstall NOT tested'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--wix-archive', required=True, type=Path)
    print(json.dumps(prove(parser.parse_args().wix_archive), indent=2))
