"""Tests of the checker, not evidence that a release candidate passed."""
import json
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import package_preflight as gate
import package_inventory as inventory


def inert_pe():
    data = bytearray(128)
    data[:2] = b'MZ'
    data[60:64] = (64).to_bytes(4, 'little')
    data[64:68] = b'PE\0\0'
    return bytes(data)


class OfflineFixture:
    """Temporary, inert data only; never packages the existing gateway."""
    def __init__(self, directory):
        self.root = Path(directory)
        self.candidate = self.root / 'inert payload.zip'
        self.files = {path: b'inert fixture' for path in gate.REQUIRED_INPUTS}
        for path in self.files:
            if path.endswith(('.exe', '.dll')):
                self.files[path] = inert_pe()
        self.files['McpReadOnlyShield.py'] = b'def rewrite_tools_list_payload(raw_bytes):\n    return raw_bytes\n'
        self.files['ui/index.html'] = b'<script type="module" src="./assets/app.js"></script><link href="./assets/app.css" rel="stylesheet">'
        self.files['ui/assets/app.js'] = b'import "./chunk.js";'
        self.files['ui/assets/chunk.js'] = b'export const fixture = true;'
        self.files['ui/assets/app.css'] = b'body{background:url(./pixel.png)}'
        self.files['ui/assets/pixel.png'] = b'inert-image'
        self.files['browser-bridge/manifest.json'] = json.dumps({
            'manifest_version': 3, 'background': {'service_worker': 'background.js'},
            'icons': {'32': 'icon-32.png'}, 'content_scripts': [{'js': ['bridge-content.js']}],
        }).encode()
        self.files['bin/python/python313.dll'] = inert_pe()
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, 'w') as archive:
            archive.writestr('encodings/__init__.py', '# inert fixture')
        self.files['bin/python/python313.zip'] = stream.getvalue()
        self.files['bin/python/python313._pth'] = b'python313.zip\n.\n'
        self.components = []
        for name, paths in inventory.COMPONENT_FILES.items():
            license_path = 'licenses/' + name + '.txt'
            self.files[license_path] = b'Fixture license text, not a redistribution grant.'
            original = self.root / 'originals' / (name + '.source')
            original.parent.mkdir(exist_ok=True)
            original.write_bytes(('inert original ' + name).encode())
            self.components.append({'id': name, 'version': '3.13.5' if name == 'python' else '1.2.3',
                'source': {'url': 'https://example.invalid/' + name + '/' + ('3.13.5' if name == 'python' else '1.2.3') + '/source.zip',
                           'revision': '3.13.5' if name == 'python' else '1.2.3',
                           'archive': 'originals/' + name + '.source', 'sha256': inventory.sha256(original.read_bytes())},
                'license': {'spdx': 'MIT', 'path': license_path}, 'files': list(paths) + [license_path]})
        owned = {path for component in self.components for path in component['files']}
        python = next(component for component in self.components if component['id'] == 'python')
        python['files'].extend(path for path in self.files if path.startswith('bin/python/') and path not in owned)
        owned = {path for component in self.components for path in component['files']}
        self.components[0]['files'].extend(sorted(self.files.keys() - owned))

    def write(self, change_receipt=None):
        with zipfile.ZipFile(self.candidate, 'w') as archive:
            for path, data in self.files.items():
                archive.writestr(path, data)
        receipt = {'schema': 1, 'type': 'zip-payload',
                   'artifact': {'sha256': inventory.sha256(self.candidate.read_bytes())},
                   'components': self.components,
                   'files': [{'path': path, 'size': len(data), 'sha256': inventory.sha256(data)}
                             for path, data in self.files.items()]}
        if change_receipt:
            change_receipt(receipt)
        Path(str(self.candidate) + '.receipt.json').write_text(json.dumps(receipt), encoding='utf-8')
        return inventory.inspect_candidate(str(self.candidate))

    def checkout(self):
        root = self.root / 'checkout'
        for path, data in self.files.items():
            target = root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
        return root


def codes(layers):
    return [item['code'] for result in layers.values() for item in result['blockers']]


class AnnotationChecks(unittest.TestCase):
    def test_preserved_upstream_risk_is_accepted(self):
        self.assertEqual(gate.check_annotations(lambda raw: raw), [])

    def test_filtered_side_effect_tool_is_accepted(self):
        def rewrite(raw):
            doc = json.loads(raw)
            doc['result']['tools'] = []
            return json.dumps(doc).encode()
        self.assertEqual(gate.check_annotations(rewrite), [])

    def test_false_read_only_and_non_destructive_are_both_rejected(self):
        def rewrite(raw):
            doc = json.loads(raw)
            for tool in doc['result']['tools']:
                tool['annotations'] = {'readOnlyHint': True, 'destructiveHint': False}
            return json.dumps(doc).encode()
        codes = [row['code'] for row in gate.check_annotations(rewrite)]
        self.assertIn('MCP_FALSE_READ_ONLY', codes)
        self.assertIn('MCP_FALSE_NON_DESTRUCTIVE', codes)

    def test_silent_invalid_response_is_rejected(self):
        for value in (b'broken', b'{}', b'{"result":{"tools":null}}'):
            with self.subTest(value=value):
                codes = [row['code'] for row in gate.check_annotations(lambda raw: value)]
                self.assertIn('MCP_PROBE_INVALID', codes)


class FileChecks(unittest.TestCase):
    def test_missing_inputs_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            problems = gate.check_required_inputs(Path(directory))
        self.assertIn('INPUT_MISSING', [row['code'] for row in problems])
        self.assertTrue(any('McpReadOnlyShield.py' in row['detail'] for row in problems))

    def test_same_named_empty_file_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative in gate.REQUIRED_INPUTS:
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'fixture')
            self.assertEqual(gate.check_required_inputs(root), [])
            (root / 'McpReadOnlyShield.py').write_bytes(b'')
            self.assertIn('INPUT_EMPTY', [row['code'] for row in gate.check_required_inputs(root)])

    def test_existing_file_is_not_treated_as_verified_installer(self):
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / 'setup.exe'
            fake.write_bytes(b'not an installer')
            artifact_type, layers = inventory.inspect_candidate(str(fake))
        self.assertEqual(artifact_type, 'unknown')
        self.assertIn('CANDIDATE_TYPE_UNKNOWN', codes(layers))

    def test_recognizable_pe_requires_supported_inspection(self):
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / 'setup.exe'
            fake.write_bytes(inert_pe())
            artifact_type, layers = inventory.inspect_candidate(str(fake))
        self.assertEqual(artifact_type, 'pe-installer-unclassified')
        self.assertEqual(layers['artifact_integrity']['status'], 'inspection-not-supported')
        self.assertIn('INSPECTION_NOT_SUPPORTED', codes(layers))

    def test_pe_header_beyond_initial_page_is_recognized_without_launch(self):
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / 'setup.exe'
            data = bytearray(5024)
            data[:2] = b'MZ'
            data[60:64] = (5000).to_bytes(4, 'little')
            data[5000:5004] = b'PE\0\0'
            fake.write_bytes(data)
            artifact_type, layers = inventory.inspect_candidate(str(fake))
        self.assertEqual(artifact_type, 'pe-installer-unclassified')
        self.assertIn('INSPECTION_NOT_SUPPORTED', codes(layers))


class ReceiptChecks(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix='offline-fixture-')
        self.addCleanup(self.directory.cleanup)
        self.fixture = OfflineFixture(self.directory.name)

    def test_complete_inert_zip_receipt_passes_material_preflight(self):
        artifact_type, layers = self.fixture.write()
        self.assertEqual(artifact_type, 'zip-payload')
        self.assertEqual(codes(layers), [])
        self.assertEqual({result['status'] for result in layers.values()}, {'passed'})

    def test_candidate_hash_mismatch_blocks(self):
        _, layers = self.fixture.write(lambda receipt: receipt['artifact'].update(sha256='0' * 64))
        self.assertIn('CANDIDATE_RECEIPT_OR_CONTENT_INVALID', codes(layers))

    def test_file_hash_mismatch_blocks(self):
        _, layers = self.fixture.write(lambda receipt: receipt['files'][0].update(sha256='0' * 64))
        self.assertIn('FILE_FINGERPRINT_MISMATCH', codes(layers))

    def test_undeclared_file_blocks(self):
        _, layers = self.fixture.write(lambda receipt: receipt['files'].pop())
        self.assertIn('UNDECLARED_FILE', codes(layers))

    def test_missing_runtime_is_reported(self):
        del self.fixture.files['bin/python/python.exe']
        _, layers = self.fixture.write()
        self.assertIn('PAYLOAD_REQUIRED_FILE_MISSING', codes(layers))

    def test_missing_relay_paths_is_reported(self):
        del self.fixture.files['RelayPaths.ps1']
        _, layers = self.fixture.write()
        self.assertIn('PAYLOAD_REQUIRED_FILE_MISSING', codes(layers))

    def test_non_pe_nonempty_executable_blocks(self):
        self.fixture.files['bin/python/python.exe'] = b'not PE'
        _, layers = self.fixture.write()
        self.assertIn('PAYLOAD_PE_HEADER_INVALID', codes(layers))

    def test_missing_css_asset_blocks_even_with_complete_receipt(self):
        del self.fixture.files['ui/assets/pixel.png']
        _, layers = self.fixture.write()
        self.assertIn('STATIC_REFERENCE_MISSING', codes(layers))

    def test_missing_javascript_import_blocks(self):
        del self.fixture.files['ui/assets/chunk.js']
        _, layers = self.fixture.write()
        self.assertIn('STATIC_REFERENCE_MISSING', codes(layers))

    def test_missing_css_import_blocks(self):
        self.fixture.files['ui/assets/app.css'] = b'@import "./missing-theme.css";'
        _, layers = self.fixture.write()
        self.assertIn('STATIC_REFERENCE_MISSING', codes(layers))

    def test_extension_resource_reference_is_checked(self):
        manifest = json.loads(self.fixture.files['browser-bridge/manifest.json'])
        manifest['web_accessible_resources'] = [{'resources': ['missing/*.js'], 'matches': ['<all_urls>']}]
        self.fixture.files['browser-bridge/manifest.json'] = json.dumps(manifest).encode()
        _, layers = self.fixture.write()
        self.assertIn('STATIC_REFERENCE_MISSING', codes(layers))

    def test_remote_ui_resource_blocks(self):
        self.fixture.files['ui/assets/app.js'] = b'import "https://example.invalid/app.js";'
        _, layers = self.fixture.write()
        self.assertIn('NONLOCAL_STATIC_REFERENCE', codes(layers))

    def test_missing_python_dll_blocks(self):
        del self.fixture.files['bin/python/python313.dll']
        _, layers = self.fixture.write()
        self.assertIn('PYTHON_RUNTIME_INCOMPLETE', codes(layers))

    def test_official_embedded_bytecode_only_stdlib(self):
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, 'w') as archive:
            archive.writestr('encodings/__init__.pyc', b'\xf3\r\r\n' + bytes(16))
        self.fixture.files['bin/python/python313.zip'] = stream.getvalue()
        _, layers = self.fixture.write()
        self.assertNotIn('PYTHON_STDLIB_INVALID', codes(layers))

    def test_invalid_python_stdlib_blocks(self):
        self.fixture.files['bin/python/python313.zip'] = b'not ZIP'
        _, layers = self.fixture.write()
        self.assertIn('PYTHON_STDLIB_INVALID', codes(layers))

    def test_python_path_can_reference_existing_payload_root(self):
        self.fixture.files['bin/python/python313._pth'] = b'python313.zip\n.\n../..\n'
        _, layers = self.fixture.write()
        self.assertEqual(codes(layers), [])

    def test_python_path_cannot_escape_payload(self):
        self.fixture.files['bin/python/python313._pth'] = b'../../../outside\n'
        _, layers = self.fixture.write()
        self.assertIn('STATIC_REFERENCE_OUTSIDE_PAYLOAD', codes(layers))

    def test_unpinned_component_blocks(self):
        self.fixture.components[0]['version'] = 'latest'
        _, layers = self.fixture.write()
        self.assertIn('COMPONENT_VERSION_NOT_PINNED', codes(layers))

    def test_unpinned_original_source_url_blocks(self):
        self.fixture.components[0]['source']['url'] = 'https://example.invalid/latest.zip'
        _, layers = self.fixture.write()
        self.assertIn('SOURCE_NOT_PINNED', codes(layers))

    def test_changed_original_archive_blocks(self):
        (self.fixture.root / 'originals/application.source').write_bytes(b'changed original')
        _, layers = self.fixture.write()
        self.assertIn('SOURCE_ARCHIVE_HASH_MISMATCH', codes(layers))

    def test_missing_original_archive_blocks(self):
        (self.fixture.root / 'originals/application.source').unlink()
        _, layers = self.fixture.write()
        self.assertIn('SOURCE_ARCHIVE_MISSING', codes(layers))

    def test_license_text_is_required(self):
        self.fixture.files['licenses/python.txt'] = b''
        _, layers = self.fixture.write()
        self.assertIn('COMPONENT_LICENSE_MISSING', codes(layers))
        self.assertIn('FILE_EMPTY', codes(layers))

    def test_unowned_file_blocks(self):
        self.fixture.components[0]['files'].remove('RelayPaths.ps1')
        _, layers = self.fixture.write()
        self.assertIn('FILE_PROVENANCE_MISSING', codes(layers))

    def test_missing_required_component_blocks(self):
        self.fixture.components = [row for row in self.fixture.components if row['id'] != 'python']
        _, layers = self.fixture.write()
        self.assertIn('REQUIRED_COMPONENT_MISSING', codes(layers))

    def test_case_colliding_archive_paths_block(self):
        self.fixture.files['UI/index.html'] = b'case collision'
        _, layers = self.fixture.write()
        self.assertIn('CANDIDATE_RECEIPT_OR_CONTENT_INVALID', codes(layers))

    def test_archive_path_traversal_blocks_without_extraction(self):
        self.fixture.files['../escape.txt'] = b'never extracted'
        _, layers = self.fixture.write()
        self.assertIn('CANDIDATE_RECEIPT_OR_CONTENT_INVALID', codes(layers))
        self.assertFalse((self.fixture.root.parent / 'escape.txt').exists())

    def test_cli_can_succeed_for_complete_inert_temporary_fixture(self):
        self.fixture.write()
        root = self.fixture.checkout()
        script = Path(gate.__file__)
        process = subprocess.run([sys.executable, '-I', '-X', 'utf8', '-B', str(script),
            '--repo-root', str(root), '--installer', str(self.fixture.candidate)],
            capture_output=True, text=True, encoding='utf-8', timeout=30)
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        report = json.loads(process.stdout)
        self.assertEqual(report['status'], 'passed')
        self.assertEqual(report['stage'], 'offline-preflight')
        self.assertEqual(report['artifact_type'], 'zip-payload')
        self.assertEqual(report['blockers'], [])
        self.assertNotIn('candidate_verified', report)

    def test_powershell_adapter_can_pass_only_as_offline_zip_preflight(self):
        self.fixture.write()
        root = self.fixture.checkout()
        harness = self.fixture.root / 'check.ps1'
        harness.write_text('''param([string]$SuitePath,[string]$Root,[string]$Candidate)
$ErrorActionPreference = 'Stop'
$script:Count = 0
function Assert-Standalone([bool]$Condition,[string]$Message) {
    $script:Count++
    if (-not $Condition) { throw $Message }
}
. $SuitePath -RepoRoot $Root -Installer $Candidate
if ($script:Count -ne 5) { throw 'Unexpected assertion count' }
''', encoding='utf-8')
        process = subprocess.run(['powershell', '-NoProfile', '-File', str(harness),
            '-SuitePath', str(Path(gate.__file__).with_name('Package.ps1')),
            '-Root', str(root), '-Candidate', str(self.fixture.candidate)],
            capture_output=True, text=True, timeout=30)
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        self.assertIn('STAGE offline-preflight; type=zip-payload; status=passed;', process.stdout)
        self.assertIn('NOT Windows installer acceptance', process.stdout)


class SideEffectGuards(unittest.TestCase):
    def test_network_process_and_mutation_events_are_denied(self):
        for event in ('socket.connect', 'socket.bind', 'subprocess.Popen', 'os.system',
                      'os.remove', 'os.rename', 'os.mkdir', 'winreg.SetValue'):
            with self.subTest(event=event), self.assertRaises(RuntimeError):
                gate.deny_side_effects(event, ())

    def test_text_and_low_level_file_writes_are_denied(self):
        for mode, flags in [('w', 0), ('r+', 0), (None, os.O_WRONLY),
                            (None, os.O_CREAT), (None, os.O_TRUNC)]:
            with self.subTest(mode=mode, flags=flags), self.assertRaises(RuntimeError):
                gate.deny_side_effects('open', ('never-created', mode, flags))
        gate.deny_side_effects('open', ('read-only', 'r', 0))


class RealCheckoutChecks(unittest.TestCase):
    def test_current_shield_passes_but_absent_candidate_is_blocked(self):
        root = Path(__file__).resolve().parents[2]
        process = subprocess.run(
            [sys.executable, '-I', '-X', 'utf8', '-B', str(root / 'tests/standalone/package_preflight.py'),
             '--repo-root', str(root)], capture_output=True, text=True, encoding='utf-8', timeout=30)
        self.assertEqual(process.returncode, 1, process.stderr)
        report = json.loads(process.stdout)
        self.assertEqual(report['status'], 'blocked')
        codes = [row['code'] for row in report['blockers']]
        self.assertNotIn('MCP_FALSE_READ_ONLY', codes)
        self.assertNotIn('MCP_FALSE_NON_DESTRUCTIVE', codes)
        self.assertIn('CANDIDATE_NOT_SUPPLIED', codes)
        self.assertNotIn('MCP_PROBE_FAILED', codes)
        self.assertGreater(report['checks_run'], 0)

    def test_package_entry_rejects_fake_candidate_without_executing_it(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory(prefix='package-preflight-') as directory:
            fake = Path(directory) / 'fake setup.exe'
            fake.write_bytes(b'This is deliberately not executable.')
            process = subprocess.run(
                ['powershell', '-NoProfile', '-File', str(root / 'tests/Test-StandaloneInstall.ps1'),
                 '-Suite', 'Package', '-Installer', str(fake)],
                capture_output=True, text=True, timeout=30)
        self.assertEqual(process.returncode, 1, process.stderr)
        self.assertIn('BLOCKED [CANDIDATE_TYPE_UNKNOWN]', process.stdout)
        self.assertIn('STAGE offline-preflight; type=unknown;', process.stdout)
        self.assertNotIn('BLOCKED [MCP_FALSE_READ_ONLY]', process.stdout)
        self.assertIn('FAIL Package: 5 assertions', process.stdout)
        self.assertNotIn('PASS Package', process.stdout)


if __name__ == '__main__':
    unittest.main()
