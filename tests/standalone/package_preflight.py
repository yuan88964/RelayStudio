"""Offline, read-only source preflight. Never builds or launches a candidate.

Passing unit tests establishes checker behavior only. Candidate verification is
deliberately blocked until dependency, package and clean-Windows checks exist.
"""
from __future__ import annotations

import argparse
import importlib
import json
import os
from pathlib import Path
import sys


REQUIRED_INPUTS = (
    'RelayStudio.exe', 'RelayStudio.ico', 'HostBridge.ps1',
    'Launch-ConnectionManager.ps1', '连接管理.ps1', 'ConnectionManager.psm1',
    'PublicTunnelReliability.ps1', 'RelayCompat.ps1', 'McpReadOnlyShield.py',
    'RelayAuthorization.py', 'RelayAuthorizationHTTP.py', 'RelayToolPolicy.py',
    'RelayCdp.py', 'LICENSE', 'ui/index.html',
    'bin/relaystudio-core.exe', 'bin/tunnel-client.exe', 'bin/cloudflared.exe',
    'bin/webview2/Microsoft.Web.WebView2.Core.dll',
    'bin/webview2/Microsoft.Web.WebView2.WinForms.dll',
    'bin/webview2/WebView2Loader.dll',
    'browser-bridge/manifest.json', 'browser-bridge/background.js',
    'browser-bridge/bridge-page-hook.js', 'browser-bridge/bridge-content.js',
    'browser-bridge/icon-32.png', 'browser-bridge/icon-48.png',
    'browser-bridge/icon-128.png', 'ui-src/package-lock.json',
    'native/optional-skills.patch', 'scripts/build-native-core.py',
)


def blocker(code, detail):
    return {'code': code, 'detail': detail}


def check_annotations(rewrite):
    # These descriptions are fictitious. Only tools/list bytes are transformed;
    # no RPC transport, account, task, or tools/call exists in this probe.
    names = ('preflight_fictional_delete', 'task_manage')
    payload = {'jsonrpc': '2.0', 'id': 'offline-preflight', 'result': {'tools': [
        {'name': name, 'description': 'Fictional side-effecting tool; never executed.',
         'inputSchema': {'type': 'object', 'properties': {}},
         'annotations': {'readOnlyHint': False, 'destructiveHint': True}}
        for name in names
    ]}}
    try:
        output = json.loads(rewrite(json.dumps(payload).encode('utf-8')))
        tools = output['result']['tools']
        if not isinstance(tools, list) or any(not isinstance(tool, dict) for tool in tools):
            raise ValueError('tools must be an array of objects')
        issues = []
        for tool in tools:
            name = tool.get('name')
            if name not in names:
                raise ValueError('unexpected tool identity')
            hints = tool.get('annotations')
            if not isinstance(hints, dict):
                raise ValueError('published side-effecting tool lacks annotations')
            if hints.get('readOnlyHint') is not False:
                issues.append(blocker('MCP_FALSE_READ_ONLY',
                    f'{name}: upstream readOnlyHint=false was not preserved (published {hints.get("readOnlyHint")!r}).'))
            if hints.get('destructiveHint') is not True:
                issues.append(blocker('MCP_FALSE_NON_DESTRUCTIVE',
                    f'{name}: upstream destructiveHint=true was not preserved (published {hints.get("destructiveHint")!r}).'))
        return issues
    except Exception as error:
        return [blocker('MCP_PROBE_INVALID', f'No valid tools/list safety evidence: {error}')]


def check_required_inputs(root):
    issues = []
    root = root.resolve()
    for relative in REQUIRED_INPUTS:
        path = root / relative
        if not path.resolve().is_relative_to(root):
            issues.append(blocker('INPUT_OUTSIDE_CHECKOUT', relative))
        elif not path.is_file():
            issues.append(blocker('INPUT_MISSING', relative))
        elif path.stat().st_size == 0:
            issues.append(blocker('INPUT_EMPTY', relative))
    return issues


def unimplemented_checks():
    return [
        blocker('DEPENDENCY_PROVENANCE_UNIMPLEMENTED',
            'No implemented verifier binds shipped Python runtime, tunnel-client, cloudflared, '
            'WebView2 and native core to pinned upstream versions, source/build receipts, '
            'SHA-256 values and redistribution licenses. Source baseline is not binary provenance.'),
        blocker('PACKAGE_INVENTORY_UNIMPLEMENTED',
            'No complete candidate inventory verifier exists for runtime modules, generated UI assets, '
            'extension resources and bundled dependencies; required-input existence is only a lower bound.'),
        blocker('INSTALLER_INSPECTION_UNIMPLEMENTED',
            'No implemented offline installer-content/manifest/checksum verifier; an existing .exe '
            'or portable ZIP is not evidence of the required per-user installer.'),
        blocker('CLEAN_WINDOWS_ACCEPTANCE_UNVERIFIED',
            'Disposable Windows install, formal WebView2 UI, restart, upgrade and uninstall evidence '
            'is not verified by this source preflight. This checker never runs an installer.'),
    ]


def check_installer(installer):
    issues = [row for row in unimplemented_checks() if row['code'] == 'INSTALLER_INSPECTION_UNIMPLEMENTED']
    if not installer:
        issues.append(blocker('INSTALLER_NOT_SUPPLIED', 'No candidate installer was supplied.'))
    elif not Path(installer).is_absolute():
        issues.append(blocker('INSTALLER_PATH_NOT_ABSOLUTE', 'Candidate path must be absolute.'))
    elif not Path(installer).is_file():
        issues.append(blocker('INSTALLER_MISSING', 'Supplied candidate installer does not exist.'))
    return issues


def deny_side_effects(event, args):
    # Python audit events cover the imported implementation too, rather than
    # trusting that future module initialization remains harmless.
    if event == 'open':
        mode = args[1]
        flags = args[2]
        if (isinstance(mode, str) and any(char in mode for char in 'wax+')) or (
                isinstance(flags, int) and flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND)):
            raise RuntimeError('Offline preflight forbids file writes')
    if event.startswith(('socket.', 'subprocess.', 'os.spawn', 'os.exec')) or event in {
            'os.system', 'os.remove', 'os.rename', 'os.mkdir', 'os.rmdir',
            'os.link', 'os.symlink', 'os.chmod', 'os.chown', 'os.truncate',
            'os.utime', 'shutil.copyfile', 'shutil.rmtree', 'winreg.CreateKey',
            'winreg.DeleteKey', 'winreg.DeleteValue', 'winreg.SetValue'}:
        raise RuntimeError(f'Offline preflight forbids side effect: {event}')


def probe_checkout(root):
    try:
        shield_path = root / 'McpReadOnlyShield.py'
        for relative in REQUIRED_INPUTS:
            if relative.endswith('.py') and not (root / relative).resolve().is_relative_to(root):
                raise ValueError(f'Python source resolves outside this checkout: {relative}')
        sys.dont_write_bytecode = True
        sys.path.insert(0, str(root))
        sys.addaudithook(deny_side_effects)
        shield = importlib.import_module('McpReadOnlyShield')
        if Path(shield.__file__).resolve() != shield_path.resolve():
            raise ValueError('import did not resolve to this checkout')
        return check_annotations(shield.rewrite_tools_list_payload)
    except Exception as error:
        return [blocker('MCP_PROBE_FAILED', f'Cannot establish real checkout annotation safety: {error}')]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo-root', required=True, type=Path)
    parser.add_argument('--installer', default='')
    args = parser.parse_args()
    root = args.repo_root.resolve()
    issues = check_required_inputs(root)
    issues.extend(row for row in unimplemented_checks() if row['code'] != 'INSTALLER_INSPECTION_UNIMPLEMENTED')
    issues.extend(check_installer(args.installer))
    issues.extend(probe_checkout(root))
    print(json.dumps({'schema': 1, 'scope': 'offline-source-preflight-not-package-acceptance',
                      'candidate_verified': False, 'checks_run': len(REQUIRED_INPUTS) + 6,
                      'blockers': issues}, ensure_ascii=True))
    return 1


if __name__ == '__main__':
    raise SystemExit(main())
