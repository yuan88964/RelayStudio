"""Tests of the checker, not evidence that a release candidate passed."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import package_preflight as gate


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

    def test_candidate_is_never_verified_by_source_checks(self):
        problems = gate.unimplemented_checks()
        self.assertEqual({row['code'] for row in problems}, {
            'DEPENDENCY_PROVENANCE_UNIMPLEMENTED', 'PACKAGE_INVENTORY_UNIMPLEMENTED',
            'INSTALLER_INSPECTION_UNIMPLEMENTED', 'CLEAN_WINDOWS_ACCEPTANCE_UNVERIFIED',
        })

    def test_existing_file_is_not_treated_as_verified_installer(self):
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / 'setup.exe'
            fake.write_bytes(b'not an installer')
            codes = [row['code'] for row in gate.check_installer(str(fake))]
        self.assertIn('INSTALLER_INSPECTION_UNIMPLEMENTED', codes)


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
    def test_current_shield_is_actually_probed_and_blocks_candidate(self):
        root = Path(__file__).resolve().parents[2]
        process = subprocess.run(
            [sys.executable, '-I', '-X', 'utf8', '-B', str(root / 'tests/standalone/package_preflight.py'),
             '--repo-root', str(root)], capture_output=True, text=True, encoding='utf-8', timeout=30)
        self.assertEqual(process.returncode, 1, process.stderr)
        report = json.loads(process.stdout)
        self.assertFalse(report['candidate_verified'])
        codes = [row['code'] for row in report['blockers']]
        self.assertIn('MCP_FALSE_READ_ONLY', codes)
        self.assertIn('MCP_FALSE_NON_DESTRUCTIVE', codes)
        self.assertIn('DEPENDENCY_PROVENANCE_UNIMPLEMENTED', codes)
        self.assertIn('INSTALLER_NOT_SUPPLIED', codes)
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
        self.assertIn('BLOCKED [INSTALLER_INSPECTION_UNIMPLEMENTED]', process.stdout)
        self.assertIn('BLOCKED [MCP_FALSE_READ_ONLY]', process.stdout)
        self.assertIn('FAIL Package: 5 assertions', process.stdout)
        self.assertNotIn('PASS Package', process.stdout)


if __name__ == '__main__':
    unittest.main()
