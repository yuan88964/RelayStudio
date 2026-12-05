"""Inspect inert ZIP payloads and their adjacent offline build receipts.

Receipt contract and limits are documented in package-receipt.md. Nothing is
extracted, imported, built or launched, and no source URL is fetched.
"""
from __future__ import annotations

import hashlib
import fnmatch
from html.parser import HTMLParser
import io
import json
from pathlib import Path, PurePosixPath
import re
import struct
import urllib.parse
import zipfile


REQUIRED_INPUTS = (
    'RelayStudio.exe', 'RelayStudio.ico', 'HostBridge.ps1', 'RelayPaths.ps1',
    'Launch-ConnectionManager.ps1', '连接管理.ps1', 'ConnectionManager.psm1',
    'PublicTunnelReliability.ps1', 'RelayCompat.ps1', 'McpReadOnlyShield.py',
    'RelayAuthorization.py', 'RelayAuthorizationHTTP.py', 'RelayToolPolicy.py',
    'RelayCdp.py', 'LICENSE', 'ui/index.html', 'bin/python/python.exe',
    'bin/relaystudio-core.exe', 'bin/tunnel-client.exe', 'bin/cloudflared.exe',
    'bin/webview2/Microsoft.Web.WebView2.Core.dll',
    'bin/webview2/Microsoft.Web.WebView2.WinForms.dll',
    'bin/webview2/WebView2Loader.dll',
    'browser-bridge/manifest.json', 'browser-bridge/background.js',
    'browser-bridge/bridge-page-hook.js', 'browser-bridge/bridge-content.js',
    'browser-bridge/icon-32.png', 'browser-bridge/icon-48.png', 'browser-bridge/icon-128.png',
)
COMPONENT_FILES = {
    'application': ('RelayStudio.exe', 'McpReadOnlyShield.py', 'RelayPaths.ps1', 'ui/index.html'),
    'python': ('bin/python/python.exe',),
    'native-core': ('bin/relaystudio-core.exe',),
    'tunnel-client': ('bin/tunnel-client.exe',),
    'cloudflared': ('bin/cloudflared.exe',),
    'webview2': ('bin/webview2/Microsoft.Web.WebView2.Core.dll',
                 'bin/webview2/Microsoft.Web.WebView2.WinForms.dll', 'bin/webview2/WebView2Loader.dll'),
}
MAX_ARCHIVE_BYTES = 256 * 1024 * 1024
MAX_FILE_BYTES = 64 * 1024 * 1024
MAX_FILES = 20000


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def issue(code, detail):
    return {'code': code, 'detail': detail}


def safe_relative(value):
    return (isinstance(value, str) and value != '' and '\\' not in value and ':' not in value
            and not any(char in value for char in '*?"<>|\x00')
            and not value.startswith('/') and all(part not in ('', '.', '..') for part in value.split('/'))
            and not any(part.endswith((' ', '.')) or re.match(r'(?i)^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)', part)
                        for part in value.split('/')))


def pinned_version(value):
    return isinstance(value, str) and re.fullmatch(r'\d+(?:\.\d+){1,3}(?:[-+][A-Za-z0-9][A-Za-z0-9.-]*)?', value) is not None


def pe_file(data):
    if len(data) < 88 or data[:2] != b'MZ':
        return False
    offset = struct.unpack_from('<I', data, 60)[0]
    return 64 <= offset <= len(data) - 24 and data[offset:offset + 4] == b'PE\0\0'


def pe_container(path):
    with path.open('rb') as stream:
        header = stream.read(64)
        if len(header) != 64 or header[:2] != b'MZ':
            return False
        offset = struct.unpack_from('<I', header, 60)[0]
        if not 64 <= offset <= path.stat().st_size - 24:
            return False
        stream.seek(offset)
        return stream.read(4) == b'PE\0\0'


def layer(issues, checks, status=None):
    return {'status': status or ('blocked' if issues else 'passed'), 'checks_run': checks, 'blockers': issues}


def read_archive(path):
    files = {}
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        if len(entries) > MAX_FILES or sum(item.file_size for item in entries) > MAX_ARCHIVE_BYTES:
            raise ValueError('ZIP exceeds offline inspection limits')
        seen = set()
        for item in entries:
            name = item.filename.rstrip('/') if item.is_dir() else item.filename
            if not safe_relative(name) or name.casefold() in seen:
                raise ValueError(f'unsafe or duplicate Windows path: {item.filename}')
            seen.add(name.casefold())
            if (item.external_attr >> 16) & 0o170000 == 0o120000:
                raise ValueError(f'symbolic link is not a static file: {name}')
            if item.flag_bits & 1 or item.file_size > MAX_FILE_BYTES:
                raise ValueError(f'encrypted or oversized member: {name}')
            if not item.is_dir():
                files[name] = archive.read(item)
    return files


def check_file_table(files, receipt):
    issues = []
    records = receipt.get('files')
    if not isinstance(records, list) or not records:
        return [issue('FILE_TABLE_INVALID', 'Receipt requires a nonempty files array.')]
    declared = {}
    for record in records:
        if not isinstance(record, dict) or not safe_relative(record.get('path')):
            issues.append(issue('FILE_RECORD_INVALID', 'Each file needs a safe relative path.'))
            continue
        name = record['path']
        if name in declared:
            issues.append(issue('FILE_RECORD_DUPLICATE', name))
        declared[name] = record
        data = files.get(name)
        if data is None:
            issues.append(issue('DECLARED_FILE_MISSING', name))
        elif not data:
            issues.append(issue('FILE_EMPTY', name))
        elif (type(record.get('size')) is not int or record['size'] != len(data)
              or record.get('sha256') != sha256(data)):
            issues.append(issue('FILE_FINGERPRINT_MISMATCH', name))
    for name in sorted(files.keys() - declared.keys()):
        issues.append(issue('UNDECLARED_FILE', name))
    for name in REQUIRED_INPUTS:
        if name not in files:
            issues.append(issue('PAYLOAD_REQUIRED_FILE_MISSING', name))
    for name, data in files.items():
        if name.lower().endswith(('.exe', '.dll', '.pyd')) and not pe_file(data):
            issues.append(issue('PAYLOAD_PE_HEADER_INVALID', name))
    return issues


def check_provenance(files, receipt, receipt_dir):
    issues = []
    records = receipt.get('components')
    if not isinstance(records, list) or not records:
        return [issue('COMPONENTS_MISSING', 'Receipt requires component provenance records.')]
    components = {}
    ownership = {}
    for record in records:
        if not isinstance(record, dict) or not isinstance(record.get('id'), str):
            issues.append(issue('COMPONENT_INVALID', 'Component id is required.'))
            continue
        name = record['id']
        if name in components:
            issues.append(issue('COMPONENT_DUPLICATE', name))
        components[name] = record
        if not pinned_version(record.get('version')):
            issues.append(issue('COMPONENT_VERSION_NOT_PINNED', name))
        source = record.get('source', {})
        if not isinstance(source, dict):
            source = {}
        url = source.get('url', '')
        parsed = urllib.parse.urlsplit(url) if isinstance(url, str) else urllib.parse.urlsplit('')
        revision = source.get('revision', '')
        revision_ok = (isinstance(revision, str) and
                       (re.fullmatch('[a-f0-9]{40}', revision) is not None or
                        (pinned_version(record.get('version')) and revision == record['version'])))
        if (parsed.scheme != 'https' or not parsed.netloc or parsed.username or parsed.password
                or parsed.query or parsed.fragment or not revision_ok
                or urllib.parse.quote(str(revision), safe='') not in parsed.path):
            issues.append(issue('SOURCE_NOT_PINNED', name + ': HTTPS source URL must contain the exact version or commit.'))
        archive = source.get('archive')
        if not safe_relative(archive):
            issues.append(issue('SOURCE_ARCHIVE_PATH_INVALID', name))
        else:
            original = receipt_dir / archive
            if not original.resolve().is_relative_to(receipt_dir.resolve()):
                issues.append(issue('SOURCE_ARCHIVE_OUTSIDE_RECEIPT', name))
            elif not original.is_file() or original.stat().st_size == 0:
                issues.append(issue('SOURCE_ARCHIVE_MISSING', name + ': ' + archive))
            elif original.stat().st_size > MAX_ARCHIVE_BYTES:
                issues.append(issue('SOURCE_ARCHIVE_TOO_LARGE', name))
            elif sha256(original.read_bytes()) != source.get('sha256'):
                issues.append(issue('SOURCE_ARCHIVE_HASH_MISMATCH', name))
        license_info = record.get('license', {})
        if not isinstance(license_info, dict):
            license_info = {}
        license_path = license_info.get('path')
        if (not isinstance(license_info.get('spdx'), str) or
                re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.+-]*', license_info['spdx']) is None
                or not safe_relative(license_path) or not files.get(license_path)):
            issues.append(issue('COMPONENT_LICENSE_MISSING', name))
        component_paths = record.get('files')
        if not isinstance(component_paths, list) or not component_paths:
            issues.append(issue('COMPONENT_FILE_LIST_MISSING', name))
            continue
        for path in component_paths:
            if not safe_relative(path) or path not in files:
                issues.append(issue('COMPONENT_FILE_MISSING', name + ': ' + str(path)))
                continue
            if path in ownership:
                issues.append(issue('COMPONENT_OWNERSHIP_DUPLICATE', path))
            ownership[path] = name
    for name, paths in COMPONENT_FILES.items():
        if name not in components:
            issues.append(issue('REQUIRED_COMPONENT_MISSING', name))
        for path in paths:
            if ownership.get(path) != name:
                issues.append(issue('COMPONENT_OWNERSHIP_MISSING', name + ': ' + path))
    for path in files.keys() - ownership.keys():
        issues.append(issue('FILE_PROVENANCE_MISSING', path))
    return issues


class ResourceReferences(HTMLParser):
    def __init__(self):
        super().__init__()
        self.references = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag in ('script', 'img', 'source', 'video', 'audio', 'iframe', 'embed') and attrs.get('src'):
            self.references.append(attrs['src'])
        if tag == 'link' and attrs.get('href'):
            self.references.append(attrs['href'])
        if tag == 'object' and attrs.get('data'):
            self.references.append(attrs['data'])
        if attrs.get('srcset'):
            self.references.extend(item.strip().split()[0] for item in attrs['srcset'].split(',') if item.strip())


def check_static_references(files, receipt):
    issues = []

    def require(base, reference, allow_directory=False):
        if not isinstance(reference, str):
            issues.append(issue('STATIC_REFERENCE_INVALID', base))
            return
        if reference.startswith(('data:', '#')):
            return
        parsed = urllib.parse.urlsplit(reference)
        if parsed.scheme or parsed.netloc or '\\' in reference:
            issues.append(issue('NONLOCAL_STATIC_REFERENCE', base + ': ' + reference))
            return
        raw_path = urllib.parse.unquote(parsed.path)
        if raw_path.startswith('/'):
            issues.append(issue('ABSOLUTE_STATIC_REFERENCE', base + ': ' + reference))
            return
        parts = list(PurePosixPath(base).parent.parts)
        for part in raw_path.split('/'):
            if part == '..':
                if not parts:
                    issues.append(issue('STATIC_REFERENCE_OUTSIDE_PAYLOAD', base + ': ' + reference))
                    return
                parts.pop()
            elif part not in ('', '.'):
                parts.append(part)
        target = '/'.join(parts)
        directory_exists = allow_directory and (target == '' or any(path.startswith(target + '/') for path in files))
        if not files.get(target) and not directory_exists:
            issues.append(issue('STATIC_REFERENCE_MISSING', base + ': ' + reference))

    for path, data in files.items():
        if not path.startswith('ui/'):
            continue
        if path.endswith('.html'):
            parser = ResourceReferences()
            parser.feed(data.decode('utf-8-sig'))
            for reference in parser.references:
                require(path, reference)
        elif path.endswith(('.js', '.css')):
            text = data.decode('utf-8-sig')
            patterns = (r'''(?:\bfrom\s*|\bimport\s*\(?\s*)["']([^"']+)["']''',
                        r'''@import\s+["']([^"']+)["']''',
                        r'''\burl\(\s*["']?([^\s"')]+)''',
                        r'''new\s+URL\(\s*["']([^"']+)["']\s*,\s*import\.meta\.url''')
            for pattern in patterns:
                for reference in re.findall(pattern, text):
                    require(path, reference)
    manifest_data = files.get('browser-bridge/manifest.json')
    if manifest_data:
        try:
            manifest = json.loads(manifest_data)
            refs = list(manifest.get('icons', {}).values())
            refs += [manifest['background']['service_worker']]
            for content in manifest.get('content_scripts', []):
                refs += content.get('js', []) + content.get('css', [])
            for key in ('options_page', 'devtools_page'):
                if key in manifest:
                    refs.append(manifest[key])
            for key in ('action', 'browser_action', 'options_ui'):
                entry = manifest.get(key, {})
                for child in ('default_popup', 'page'):
                    if child in entry:
                        refs.append(entry[child])
            for reference in refs:
                require('browser-bridge/manifest.json', reference)
            for entry in manifest.get('web_accessible_resources', []):
                for resource in entry.get('resources', []):
                    if '*' in resource:
                        if not safe_relative(resource.replace('*', 'wildcard')) or not any(
                                fnmatch.fnmatchcase(path, 'browser-bridge/' + resource) for path in files):
                            issues.append(issue('STATIC_REFERENCE_MISSING', 'browser-bridge/manifest.json: ' + resource))
                    else:
                        require('browser-bridge/manifest.json', resource)
        except (KeyError, TypeError, ValueError) as error:
            issues.append(issue('EXTENSION_MANIFEST_INVALID', str(error)))
    python = next((row for row in receipt.get('components', [])
                   if isinstance(row, dict) and row.get('id') == 'python'), {})
    version = python.get('version', '')
    if pinned_version(version):
        major, minor = version.split('.')[:2]
        prefix = 'bin/python/python' + major + minor
        for suffix in ('.dll', '.zip', '._pth'):
            if not files.get(prefix + suffix):
                issues.append(issue('PYTHON_RUNTIME_INCOMPLETE', prefix + suffix))
        pth = files.get(prefix + '._pth', b'').decode('utf-8-sig')
        for line in pth.splitlines():
            line = line.strip()
            if not line or line.startswith('#') or line in ('.', 'import site'):
                continue
            require(prefix + '._pth', line, allow_directory=True)
        library = files.get(prefix + '.zip')
        if library:
            try:
                with zipfile.ZipFile(io.BytesIO(library)) as archive:
                    names = set(archive.namelist())
                    if not ({'encodings/__init__.py', 'encodings/__init__.pyc'} & names):
                        raise ValueError('encodings package missing')
            except (ValueError, zipfile.BadZipFile) as error:
                issues.append(issue('PYTHON_STDLIB_INVALID', str(error)))
    return issues


def inspect_candidate(installer):
    layers = {}
    if not installer or not Path(installer).is_absolute() or not Path(installer).is_file():
        code = 'CANDIDATE_NOT_SUPPLIED' if not installer else 'CANDIDATE_PATH_INVALID'
        layers['artifact_integrity'] = layer([issue(code, 'An existing absolute candidate path is required.')], 1)
        return 'not-supplied' if not installer else 'unknown', layers
    path = Path(installer)
    if path.stat().st_size == 0:
        layers['artifact_integrity'] = layer([issue('CANDIDATE_EMPTY', str(path))], 1)
        return 'unknown', layers
    if path.stat().st_size > MAX_ARCHIVE_BYTES:
        layers['artifact_integrity'] = layer([issue('CANDIDATE_TOO_LARGE', 'Candidate exceeds offline inspection byte limit.')], 1)
        return 'unknown', layers
    if not zipfile.is_zipfile(path):
        if pe_container(path):
            layers['artifact_integrity'] = layer([issue('INSPECTION_NOT_SUPPORTED',
                'PE container detected, but its installer payload cannot be reliably inspected by this offline checker.')], 1,
                'inspection-not-supported')
            return 'pe-installer-unclassified', layers
        layers['artifact_integrity'] = layer([issue('CANDIDATE_TYPE_UNKNOWN',
            'Neither a readable ZIP payload nor a recognizable PE container; file extension is not evidence.')], 1)
        return 'unknown', layers
    receipt_path = Path(str(path) + '.receipt.json')
    try:
        if receipt_path.stat().st_size > 8 * 1024 * 1024:
            raise ValueError('receipt exceeds 8 MiB')
        receipt = json.loads(receipt_path.read_text(encoding='utf-8-sig'))
        if not isinstance(receipt, dict) or receipt.get('schema') != 1 or receipt.get('type') != 'zip-payload':
            raise ValueError('expected schema=1, type=zip-payload')
        artifact = receipt.get('artifact', {})
        if not isinstance(artifact, dict) or artifact.get('sha256') != sha256(path.read_bytes()):
            raise ValueError('candidate SHA-256 does not match receipt')
        files = read_archive(path)
        integrity = check_file_table(files, receipt)
        layers['artifact_integrity'] = layer(integrity, len(files) + len(REQUIRED_INPUTS) + 2)
        layers['dependency_provenance'] = layer(check_provenance(files, receipt, receipt_path.parent),
                                                 len(receipt.get('components', [])) + 1)
        layers['static_inventory'] = layer(check_static_references(files, receipt), len(files) + 1)
    except (OSError, ValueError, TypeError, AttributeError, KeyError, zipfile.BadZipFile, RuntimeError) as error:
        layers['artifact_integrity'] = layer([issue('CANDIDATE_RECEIPT_OR_CONTENT_INVALID', str(error))], 1)
    return 'zip-payload', layers
