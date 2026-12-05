"""Layered offline preflight, not Windows installation acceptance.

ZIP payload inventory checks may pass independently of checkout inputs and the
real tools/list probe. No candidate code or original source archive is executed.
"""
from __future__ import annotations

import argparse
import importlib
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from package_inventory import REQUIRED_INPUTS, inspect_candidate, layer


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
    artifact_type, layers = inspect_candidate(args.installer)
    layers['checkout_inputs'] = layer(check_required_inputs(root), len(REQUIRED_INPUTS))
    layers['annotation_safety'] = layer(probe_checkout(root), 1)
    issues = [item for result in layers.values() for item in result['blockers']]
    status = ('passed' if not issues else 'inspection-not-supported'
              if any(result['status'] == 'inspection-not-supported' for result in layers.values()) else 'blocked')
    print(json.dumps({'schema': 2, 'stage': 'offline-preflight', 'status': status,
                      'artifact_type': artifact_type, 'layers': layers,
                      'checks_run': sum(result['checks_run'] for result in layers.values()),
                      'blockers': issues,
                      'limits': ['ZIP payload success is not Windows installer acceptance.',
                                 'Source URLs are recorded and locally hashed originals are checked; origin authenticity is not verified online.',
                                 'Install, startup, upgrade and uninstall belong to Installed, not this stage.']}, ensure_ascii=True))
    return 0 if status == 'passed' else 1


if __name__ == '__main__':
    raise SystemExit(main())
