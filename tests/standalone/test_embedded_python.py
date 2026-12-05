"""Only generic runtime checks: no application imports, credentials, or sockets."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / 'scripts' / 'prepare-embedded-python.ps1'


def prepare(destination, archive):
    return subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass',
                           '-File', str(SCRIPT), '-Destination', str(destination),
                           '-ArchiveFile', str(archive)], capture_output=True, text=True)


class EmbeddedPythonTests(unittest.TestCase):
    def test_missing_archive_does_not_create_runtime(self):
        with tempfile.TemporaryDirectory(prefix='embedded-python-') as temporary:
            root = Path(temporary)
            result = prepare(root / 'runtime', root / 'missing.zip')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Archive file not found', result.stderr)
            self.assertFalse((root / 'runtime').exists())

    def test_wrong_hash_preserves_existing_directory(self):
        with tempfile.TemporaryDirectory(prefix='embedded-python-') as temporary:
            root = Path(temporary)
            archive = root / 'bad.zip'
            archive.write_bytes(b'not an official Python archive')
            destination = root / 'runtime'
            destination.mkdir()
            marker = destination / 'do-not-touch.txt'
            marker.write_text('unchanged', encoding='utf-8')
            result = prepare(destination, archive)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('SHA-256 mismatch', result.stderr)
            self.assertEqual(marker.read_text(encoding='utf-8'), 'unchanged')
            self.assertEqual(sorted(p.name for p in destination.iterdir()), ['do-not-touch.txt'])

    @unittest.skipUnless(os.environ.get('EMBEDDED_PYTHON_ARCHIVE'), 'set EMBEDDED_PYTHON_ARCHIVE for official archive integration')
    def test_official_runtime_in_empty_unicode_directory(self):
        with tempfile.TemporaryDirectory(prefix='embedded-python-') as temporary:
            root = Path(temporary)
            destination = root / '中文 空格' / 'runtime'
            destination.mkdir(parents=True)
            before_path = os.environ.get('PATH')
            result = prepare(destination, Path(os.environ['EMBEDDED_PYTHON_ARCHIVE']))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(os.environ.get('PATH'), before_path)
            self.assertTrue((destination / 'LICENSE.txt').is_file())
            with zipfile.ZipFile(os.environ['EMBEDDED_PYTHON_ARCHIVE']) as official:
                self.assertEqual(sorted(p.name for p in destination.iterdir()), sorted(official.namelist()))
                for name in official.namelist():
                    self.assertEqual((destination / name).read_bytes(), official.read(name), name)
            self.assertNotIn('import site', '\n'.join(
                line for line in (destination / 'python313._pth').read_text().splitlines()
                if not line.lstrip().startswith('#')))
            (destination / 'fictional_fixture.py').write_text('VALUE = 42\n', encoding='utf-8')
            sample = '''import json, ssl, sqlite3, sys, fictional_fixture
assert fictional_fixture.VALUE == 42
assert ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
with sqlite3.connect(':memory:') as db:
    assert db.execute('select 6 * 7').fetchone()[0] == 42
assert sys.flags.isolated == 1
print(json.dumps({'version': list(sys.version_info[:3]), 'value': 42}))
'''
            empty_cwd = root / 'empty cwd'
            empty_cwd.mkdir()
            (empty_cwd / 'json.py').write_text('raise RuntimeError("cwd imported")\n', encoding='utf-8')
            isolated_env = dict(os.environ, PYTHONHOME=str(empty_cwd), PYTHONPATH=str(empty_cwd))
            run = subprocess.run([str(destination / 'python.exe'), '-X', 'utf8', '-B', '-c', sample],
                                 cwd=empty_cwd, env=isolated_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertEqual(json.loads(run.stdout), {'version': [3, 13, 17], 'value': 42})
            rejected = prepare(destination, Path(os.environ['EMBEDDED_PYTHON_ARCHIVE']))
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn('Destination must be empty', rejected.stderr)


if __name__ == '__main__':
    unittest.main()
