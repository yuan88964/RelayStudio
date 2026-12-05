"""MSI authoring tests use inert fixtures only; never install or launch products."""
import importlib.util
import os
import json
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest.mock import patch

MODULE = Path(__file__).resolve().parents[2] / 'scripts/build-windows-installer.py'
spec = importlib.util.spec_from_file_location('installer_builder', MODULE)
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


class InstallerTests(unittest.TestCase):
    def test_public_command_checks_real_annotations_before_missing_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([sys.executable, '-X', 'utf8', '-B', str(MODULE),
                '--payload', str(Path(directory) / 'missing.zip'), '--version', '1.2.3',
                '--wix-archive', directory, '--output', str(Path(directory) / 'forbidden.msi')],
                capture_output=True, text=True, encoding='utf-8')
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((Path(directory) / 'forbidden.msi').exists())
            # A gate failure or a subsequent missing input are both safe failures.
            self.assertIn('Installer build refused:', result.stderr)

    def test_receipt_rejects_missing_runtime_and_unknown_provenance(self):
        from test_package_preflight import OfflineFixture
        with tempfile.TemporaryDirectory() as directory:
            fixture = OfflineFixture(directory)
            fixture.files.pop('bin/python/python313.dll')
            fixture.write()
            # Only substitute process status for the checkout gate; the existing
            # receipt implementation and candidate bytes remain real. No MSI runs.
            with patch.object(builder.subprocess, 'run'):
                with self.assertRaisesRegex(ValueError, 'Payload rejected'):
                    builder.build_installer(fixture.candidate, '1.2.3', directory, Path(directory) / 'no.msi')
        with tempfile.TemporaryDirectory() as directory:
            fixture = OfflineFixture(directory)
            fixture.components[0]['source']['url'] = 'https://example.invalid/latest'
            fixture.write()
            with patch.object(builder.subprocess, 'run'):
                with self.assertRaisesRegex(ValueError, 'Payload rejected'):
                    builder.build_installer(fixture.candidate, '1.2.3', directory, Path(directory) / 'no.msi')

    def test_authoring_preserves_installation_boundaries(self):
        tree = ET.fromstring(builder.authoring(['RelayStudio.exe', 'browser-bridge/manifest.json'], '1.2.3'))
        ns = {'w': 'http://schemas.microsoft.com/wix/2006/wi'}
        package = tree.find('.//w:Package', ns)
        self.assertEqual(package.attrib['InstallScope'], 'perUser')
        self.assertEqual(package.attrib['InstallPrivileges'], 'limited')
        dirs = {x.attrib['Id']: x.attrib.get('Name') for x in tree.findall('.//w:Directory', ns)}
        self.assertEqual(dirs['INSTALLFOLDER'], 'RelayStudio')
        self.assertIn('LocalAppDataFolder', dirs)
        self.assertNotIn('data', dirs.values())
        features = {x.attrib['Id']: x for x in tree.findall('.//w:Feature', ns)}
        self.assertEqual(features['DesktopShortcut'].attrib['Level'], '2')
        self.assertIsNotNone(tree.find('.//w:MajorUpgrade', ns))
        self.assertIsNone(tree.find('.//w:CustomAction', ns))
        shortcuts = tree.findall('.//w:Shortcut', ns)
        self.assertEqual({x.attrib['Directory'] for x in shortcuts}, {'ProgramMenuFolder', 'DesktopFolder'})
        self.assertTrue(all(x.attrib['Target'] == '[INSTALLFOLDER]RelayStudio.exe' for x in shortcuts))

    def test_refuse_personal_state_and_reserved_paths(self):
        for name in ['data/config.json', 'engine-data/task.json', 'workspace/project.txt', '.env', 'ui/../x',
                     'settings.json', 'web-bridge.json', 'secret.dpapi', 'x/tunnel-profile.yaml']:
            with self.subTest(name=name), self.assertRaises(ValueError):
                builder.authoring(['RelayStudio.exe', name], '1.2.3')

    def test_only_three_part_msi_versions(self):
        for version in ['1.2.3.4', 'latest', '256.0.0', '1.2.-1']:
            with self.subTest(version=version), self.assertRaises(ValueError):
                builder.authoring(['RelayStudio.exe'], version)

    def test_stable_component_and_upgrade_identity(self):
        a = ET.fromstring(builder.authoring(['RelayStudio.exe', 'browser-bridge/manifest.json'], '1.2.3'))
        b = ET.fromstring(builder.authoring(['browser-bridge/manifest.json', 'RelayStudio.exe'], '1.2.4'))
        ns = {'w': 'http://schemas.microsoft.com/wix/2006/wi'}
        self.assertEqual(a.find('w:Product', ns).attrib['UpgradeCode'], b.find('w:Product', ns).attrib['UpgradeCode'])
        self.assertEqual([c.attrib for c in a.findall('.//w:Component', ns)], [c.attrib for c in b.findall('.//w:Component', ns)])


if __name__ == '__main__':
    unittest.main()
