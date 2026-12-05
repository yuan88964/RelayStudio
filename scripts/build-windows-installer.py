#!/usr/bin/env python3
"""Build a per-user MSI from an offline-validated ZIP and adjacent receipt.

Build-time Python and WiX 3.14 are required, never required on the target PC.
This command does not download dependencies, install MSI, or run payload code.
"""
from __future__ import annotations
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid
import xml.etree.ElementTree as ET
import zipfile

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / 'tests/standalone'))
from package_inventory import MAX_ARCHIVE_BYTES, inspect_candidate, read_archive, safe_relative

NAMESPACE = 'http://schemas.microsoft.com/wix/2006/wi'
UPGRADE_CODE = '4A0EBB41-3177-49FD-884F-7A883D34D131'
WIX_URL = 'https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314-binaries.zip'
WIX_SHA256 = '6ac824e1642d6f7277d0ed7ea09411a508f6116ba6fae0aa5f2c7daa2ff43d31'
ET.register_namespace('', NAMESPACE)


def identity(prefix, value):
    return prefix + hashlib.sha256(value.encode('utf-8')).hexdigest()[:24]


def authoring(paths, version):
    """Return deterministic WiX XML; personal state is never installer-owned."""
    if not re.fullmatch(r'\d+\.\d+\.\d+', version) or any(
            int(v) > maximum for v, maximum in zip(version.split('.'), (255, 255, 65535))):
        raise ValueError('Version must be an MSI major.minor.build (255.255.65535 maximum).')
    paths = sorted(paths)
    seen = set()
    for path in paths:
        parts = path.split('/')
        if (not safe_relative(path) or path.casefold() in seen or
                parts[0].casefold() in {'data', 'engine-data', 'workspace', 'workspaces', 'logs', 'dist', '.scratch', '.git', '.env'} or
                any(part.casefold().endswith(('.key', '.pem', '.pfx', '.p12', '.dpapi')) or
                    'api-key' in part.casefold() or part.casefold() in {
                        '.env', 'tunnel-profile.yaml', 'settings.json', 'control-panel-settings.json',
                        'session-aliases.json', 'window-layout.json', 'web-bridge.json', 'shield-activity.json'
                    } for part in parts)):
            raise ValueError('Unsafe or personal-state payload path: ' + path)
        seen.add(path.casefold())
    if 'RelayStudio.exe' not in paths:
        raise ValueError('Missing launcher.')
    def node(parent, name, **attrs):
        return ET.SubElement(parent, '{' + NAMESPACE + '}' + name, {k: str(v) for k, v in attrs.items()})
    root = ET.Element('{' + NAMESPACE + '}Wix')
    product = node(root, 'Product', Id='*', Name='RelayStudio', Language='2052', Codepage='936', Version=version,
                   Manufacturer='RelayStudio', UpgradeCode=UPGRADE_CODE)
    node(product, 'Package', InstallerVersion='500', Compressed='yes', InstallScope='perUser',
         InstallPrivileges='limited', Platform='x64', Description='RelayStudio current-user installation')
    node(product, 'MajorUpgrade', DowngradeErrorMessage='A newer RelayStudio version is already installed.',
         Schedule='afterInstallInitialize')
    node(product, 'MediaTemplate', EmbedCab='yes')
    node(product, 'Property', Id='ARPNOMODIFY', Value='1')
    node(product, 'Property', Id='INSTALLLEVEL', Value='1')
    node(product, 'Property', Id='ARPHELPLINK', Value='https://github.com/yuan88964/RelayStudio')
    for hive, prop in [('HKCU', 'WEBVIEW2_USER'), ('HKLM', 'WEBVIEW2_MACHINE')]:
        p = node(product, 'Property', Id=prop)
        node(p, 'RegistrySearch', Id=prop + '_SEARCH', Root=hive,
             Key=r'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
             Name='pv', Type='raw', Win64='no')
    condition = node(product, 'Condition', Message='Microsoft Edge WebView2 Runtime is required. Install it from https://developer.microsoft.com/microsoft-edge/webview2/ and run this installer again.')
    condition.text = 'Installed OR (WEBVIEW2_USER AND WEBVIEW2_USER <> "0.0.0.0") OR (WEBVIEW2_MACHINE AND WEBVIEW2_MACHINE <> "0.0.0.0")'
    node(product, 'WixVariable', Id='WixUILicenseRtf', Value='license.rtf')
    target = node(product, 'Directory', Id='TARGETDIR', Name='SourceDir')
    local = node(target, 'Directory', Id='LocalAppDataFolder')
    programs = node(local, 'Directory', Id='UserPrograms', Name='Programs')
    install = node(programs, 'Directory', Id='INSTALLFOLDER', Name='RelayStudio')
    node(target, 'Directory', Id='ProgramMenuFolder')
    node(target, 'Directory', Id='DesktopFolder')
    directories = {'': install}
    component_ids = []
    for path in paths:
        segments = path.split('/')
        for depth in range(1, len(segments)):
            relative = '/'.join(segments[:depth])
            if relative not in directories:
                directories[relative] = node(directories['/'.join(segments[:depth - 1])], 'Directory',
                                             Id=identity('D', relative), Name=segments[depth - 1])
        cid = identity('C', path)
        component_ids.append(cid)
        component = node(directories['/'.join(segments[:-1])], 'Component', Id=cid,
                         Guid=str(uuid.uuid5(uuid.UUID(UPGRADE_CODE), path)).upper(), Win64='yes')
        node(component, 'File', Id=identity('F', path), Source=str(Path('payload') / Path(path)),
             Name=segments[-1], KeyPath='yes')
    main = node(product, 'Feature', Id='Application', Title='RelayStudio', Level='1', Absent='disallow',
                Description='Desktop application and browser extension; personal settings and projects are not removed.')
    for cid in component_ids:
        node(main, 'ComponentRef', Id=cid)
    for directory, cid in [('ProgramMenuFolder', 'StartMenuShortcut'), ('DesktopFolder', 'DesktopLink')]:
        component = node(install, 'Component', Id=cid,
                         Guid=str(uuid.uuid5(uuid.UUID(UPGRADE_CODE), cid)).upper(), Win64='yes')
        node(component, 'Shortcut', Id=cid + 'Link', Directory=directory, Name='RelayStudio',
             Target='[INSTALLFOLDER]RelayStudio.exe', WorkingDirectory='INSTALLFOLDER', Advertise='no')
        node(component, 'RegistryValue', Root='HKCU', Key=r'Software\RelayStudio\Installer', Name=cid,
             Type='integer', Value='1', KeyPath='yes')
        if directory == 'ProgramMenuFolder':
            node(main, 'ComponentRef', Id=cid)
        else:
            desktop = node(product, 'Feature', Id='DesktopShortcut', Title='Desktop shortcut', Level='2',
                           Description='Optional desktop shortcut (select this feature to enable it).')
            node(desktop, 'ComponentRef', Id=cid)
    node(product, 'UIRef', Id='WixUI_FeatureTree')
    node(product, 'UIRef', Id='WixUI_ErrorProgressText')
    return ET.tostring(root, encoding='unicode', xml_declaration=True)


def compile_msi(paths, version, wix_bin, output, scratch):
    """Compile staged inert or approved files; never invoke msiexec."""
    scratch = Path(scratch)
    source = scratch / 'installer.wxs'
    source.write_text(authoring(paths, version), encoding='utf-8')
    license_text = (scratch / 'payload/LICENSE').read_text(encoding='utf-8-sig')
    units = license_text.encode('utf-16-le')
    rtf_parts = []
    for offset in range(0, len(units), 2):
        code = int.from_bytes(units[offset:offset + 2], 'little')
        char = chr(code)
        rtf_parts.append('\\' + char if char in '\\{}' else '\\par\n' if char == '\n' else
                         char if code < 128 else '\\u' + str(code if code < 32768 else code-65536) + '?')
    rtf = ''.join(rtf_parts)
    (scratch / 'license.rtf').write_text('{\\rtf1\\ansi\\uc1 ' + rtf + '}', encoding='ascii')
    wix_bin = Path(wix_bin).resolve()
    for name in ('candle.exe', 'light.exe', 'WixUIExtension.dll'):
        if not (wix_bin / name).is_file():
            raise ValueError('Missing WiX 3.14 build input: ' + name)
    subprocess.run([str(wix_bin / 'candle.exe'), '-nologo', '-arch', 'x64', str(source),
                    '-out', str(scratch / 'installer.wixobj')], cwd=scratch, check=True)
    # ICE runs MSI validation custom actions. This build is strictly offline:
    # link only, then inspect tables; full ICE/installation belongs on a test VM.
    subprocess.run([str(wix_bin / 'light.exe'), '-nologo', '-ext', str(wix_bin / 'WixUIExtension.dll'),
                    '-cultures:zh-cn', '-sval', str(scratch / 'installer.wixobj'),
                    '-out', str(output)], cwd=scratch, check=True)


def build_installer(payload, version, wix_archive, output):
    """No bypass: validate actual checkout first, then bind packaged Python to it."""
    checked_names = ('McpReadOnlyShield.py', 'RelayAuthorization.py', 'RelayAuthorizationHTTP.py', 'RelayToolPolicy.py')
    checked_sources = {name: (REPO / name).read_bytes() for name in checked_names}
    subprocess.run([sys.executable, '-I', '-X', 'utf8', '-B',
                    str(REPO / 'tests/standalone/check_release_annotations.py')], cwd=REPO, check=True)
    if any((REPO / name).read_bytes() != data for name, data in checked_sources.items()):
        raise ValueError('Checkout safety sources changed during the annotation gate.')
    payload, output = Path(payload).resolve(), Path(output).resolve()
    if output.exists() or output.with_suffix('.msi.build.json').exists() or output.suffix.lower() != '.msi':
        raise ValueError('Output must be a new .msi path; existing artifacts are never overwritten.')
    # Hold the exact candidate bytes before validation; never extract by reopening
    # an externally mutable ZIP after the gate has checked its digest.
    if payload.stat().st_size > MAX_ARCHIVE_BYTES:
        raise ValueError('Payload exceeds offline inspection limit.')
    snapshot = payload.read_bytes()
    receipt_path = Path(str(payload) + '.receipt.json')
    if receipt_path.stat().st_size > 8 * 1024 * 1024:
        raise ValueError('Receipt exceeds offline inspection limit.')
    receipt_snapshot = receipt_path.read_bytes()
    kind, layers = inspect_candidate(str(payload))
    issues = [item for result in layers.values() for item in result['blockers']]
    if kind != 'zip-payload' or issues:
        raise ValueError('Payload rejected: ' + json.dumps(issues, ensure_ascii=True))
    receipt = json.loads(receipt_snapshot.decode('utf-8-sig'))
    if (receipt_snapshot != receipt_path.read_bytes() or
            receipt['artifact']['sha256'] != hashlib.sha256(snapshot).hexdigest()):
        raise ValueError('Payload or receipt changed during validation.')
    files = read_archive(io.BytesIO(snapshot))
    # The annotation probe reads current sources, not arbitrary receipt claims.
    for name, data in checked_sources.items():
        if files.get(name) != data:
            raise ValueError('Payload safety source differs from checked checkout: ' + name)
    authoring(files, version)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='relaystudio-msi-') as temporary:
        scratch = Path(temporary)
        tool_bytes = Path(wix_archive).read_bytes()
        if hashlib.sha256(tool_bytes).hexdigest() != WIX_SHA256:
            raise ValueError('WiX archive does not match the pinned official WiX 3.14.1 artifact.')
        wix_bin = scratch / 'wix'
        with zipfile.ZipFile(io.BytesIO(tool_bytes)) as tools:
            tools.extractall(wix_bin)
        for name, data in files.items():
            path = scratch / 'payload' / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        candidate = scratch / 'RelayStudio.msi'
        compile_msi(files, version, wix_bin, candidate, scratch)
        # Exclusive creation prevents concurrent builders from replacing an artifact.
        with output.open('xb') as stream:
            stream.write(candidate.read_bytes())
    result = {'schema': 1, 'type': 'windows-msi', 'version': version,
              'sha256': hashlib.sha256(output.read_bytes()).hexdigest(),
              'payload_sha256': hashlib.sha256(snapshot).hexdigest(),
              'payload_receipt_sha256': hashlib.sha256(receipt_snapshot).hexdigest(),
              'builder': {'name': 'WiX', 'version': '3.14.1', 'url': WIX_URL, 'sha256': WIX_SHA256},
              'upgrade_code': UPGRADE_CODE, 'scope': 'perUser',
              'acceptance': 'offline-build-only; installation/startup/upgrade/uninstall not run'}
    with output.with_suffix('.msi.build.json').open('x', encoding='utf-8') as receipt_stream:
        receipt_stream.write(json.dumps(result, indent=2))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--payload', required=True, type=Path, help='ZIP with adjacent .receipt.json; see package-receipt.md')
    parser.add_argument('--version', required=True)
    parser.add_argument('--wix-archive', required=True, type=Path, help='Pinned official WiX 3.14.1 wix314-binaries.zip; never downloaded automatically')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(build_installer(args.payload, args.version, args.wix_archive, args.output), indent=2))
        return 0
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print('Installer build refused: ' + str(error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
