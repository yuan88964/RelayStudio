"""Black-box acceptance for an optional Skill library (real, isolated core).

Run ``python tests/test_optional_skill_mcp.py --exe <candidate.exe>``.
No live Relay Studio process, user credentials, tunnel or browser is touched.
"""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from test_public_mcp_native_core import NativeRPC, raw_http, tool_object

ROOT = Path(__file__).resolve().parents[1]
CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


class AcceptanceRPC(NativeRPC):
    def rpc(self, method, params=None, notify=False):
        result = super().rpc(method, params, notify)
        if method == "initialize":
            self.initialization = result
        return result


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def isolated_environment(root, port):
    allowed = {"SYSTEMROOT", "WINDIR", "SYSTEMDRIVE", "COMSPEC", "PATH", "PATHEXT",
               "PROGRAMFILES", "PROGRAMFILES(X86)", "PROGRAMW6432", "OS",
               "PROCESSOR_ARCHITECTURE", "NUMBER_OF_PROCESSORS"}
    env = {k: v for k, v in os.environ.items() if k.upper() in allowed}
    profile, workspace, engine, scratch = (root / n for n in ("profile", "workspace", "engine", "tmp"))
    for folder in (profile / "AppData/Roaming", profile / "AppData/Local", workspace, engine, scratch):
        folder.mkdir(parents=True, exist_ok=True)
    env.update({
        "USERPROFILE": str(profile), "HOME": str(profile),
        "APPDATA": str(profile / "AppData/Roaming"), "LOCALAPPDATA": str(profile / "AppData/Local"),
        "TEMP": str(scratch), "TMP": str(scratch), "NO_PROXY": "127.0.0.1,localhost",
        "RELAYCORE_HOME": str(engine), "RELAYCORE_DEFAULT_DIR": str(workspace),
        "RELAYCORE_HOST": "127.0.0.1", "RELAYCORE_PORT": str(port),
        "RELAYCORE_MCP_APPS_MODE": "off", "RELAYCORE_BROWSER_ENABLED": "false",
        "RELAYCORE_BROWSER_REUSE_EXISTING_CDP": "false", "RELAYCORE_ACP_ENABLED": "false",
        "RELAYCORE_ACP_PROFILES_JSON": "[]", "RELAYCORE_ACP_DEFAULT_PROFILE": "",
        "RELAYCORE_ACP_MAX_CONCURRENT_PROMPTS": "1", "GODEBUG": "winsymlink=0",
    })
    return env


def tool_contract(rpc):
    """Canonical stable tool contract, suitable for before/after comparison."""
    tools, seen, cursor = {}, set(), None
    for _ in range(20):
        page = rpc.rpc("tools/list", {"cursor": cursor} if cursor else {})
        for row in page["tools"]:
            require(row["name"] not in tools, "duplicate tool name")
            tools[row["name"]] = {k: v for k, v in row.items() if k not in ("description", "title")}
        cursor = page.get("nextCursor")
        if not cursor:
            rendered = json.dumps(tools, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
            return tools, hashlib.sha256(rendered.encode()).hexdigest()
        require(cursor not in seen, "tools/list cursor loop")
        seen.add(cursor)
    raise AssertionError("tools/list page limit")


def read_marker(rpc, marker):
    obj = tool_object(rpc.rpc("tools/call", {"name": "read_file", "arguments": {"path": marker.name}}))
    require(obj.get("content") == marker.read_text(encoding="utf-8"), "ordinary read_file failed")


def run_case(executable, case, work_parent=None):
    root = Path(tempfile.mkdtemp(prefix="optional-skill-", dir=work_parent)).resolve()
    port, process, junction = free_port(), None, None
    result = {"scenario": case, "status": "fail", "production_changed": False}
    try:
        env = isolated_environment(root, port)
        engine, workspace = root / "engine", root / "workspace"
        external = root / "external-skills"
        marker = workspace / "acceptance-marker.txt"
        marker.write_text("optional-skill-acceptance-" + os.urandom(16).hex(), encoding="utf-8")
        if case in ("missing-with-dangling-junction", "default-dangling-junction"):
            junction = engine / "skills"
            old_target = root / "old-missing-skills"
            old_target.mkdir()
            ps = "$ErrorActionPreference='Stop'; New-Item -ItemType Junction -Path $env:OPTIONAL_LINK -Target $env:OPTIONAL_MISSING | Out-Null"
            create_env = dict(env, OPTIONAL_LINK=str(junction), OPTIONAL_MISSING=str(root / "old-missing-skills"))
            made = subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps],
                                  env=create_env, capture_output=True, timeout=15, creationflags=CREATE_NO_WINDOW)
            require(made.returncode == 0 and os.path.lexists(junction), "could not create isolated dangling junction")
            old_target.rmdir()
        elif case == "invalid-external-file":
            external.write_text("not a directory", encoding="utf-8")
        elif case == "healthy-external":
            (external / "demo").mkdir(parents=True)
            (external / "demo/SKILL.md").write_text("---\nname: demo\ndescription: isolated acceptance skill\n---\nOptional Skill fixture.\n", encoding="utf-8")
        elif case != "empty-default":
            raise ValueError("unknown scenario")
        if case not in ("empty-default", "default-dangling-junction"):
            env["RELAYCORE_EXTERNAL_SKILLS_DIR"] = str(external)
        args = [str(executable), "-host", "127.0.0.1", "-port", str(port), "-mcp-apps-mode", "off",
                "-browser-enabled=false", "-browser-reuse-existing-cdp=false"]
        error_log = root / "stderr.log"
        with error_log.open("wb") as error_output:
            process = subprocess.Popen(args, cwd=root, env=env, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.DEVNULL, stderr=error_output, creationflags=CREATE_NO_WINDOW)
            deadline, ready = time.monotonic() + 15, False
            base = "http://127.0.0.1:" + str(port)
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise AssertionError("core exited before MCP was ready (exit " + str(process.returncode) + ")")
                with contextlib.suppress(OSError, ValueError):
                    status, _, body = raw_http(base, "GET", "/healthz")
                    ready = status == 200 and json.loads(body).get("ok") is True
                if ready:
                    break
                time.sleep(.1)
            require(ready, "core health timeout")
            rpc = AcceptanceRPC(base)
            rpc.initialize()
            contract, contract_hash = tool_contract(rpc)
            require("read_file" in contract, "read_file missing")
            read_marker(rpc, marker)
            result.update(protocol=rpc.version, tool_count=len(contract), tool_contract_sha256=contract_hash,
                          initialize=True, tools_list=True, ordinary_read=True,
                          server_info=rpc.initialization.get("serverInfo"),
                          capabilities=rpc.initialization.get("capabilities"))
            if case in ("missing-with-dangling-junction", "default-dangling-junction"):
                require(not external.exists(), "MCP initialization created missing external source")
                denied = rpc.rpc("tools/call", {"name": "read_file", "arguments": {"path": "skill://managed/demo/SKILL.md"}})
                require(denied.get("isError") is True, "unavailable skill did not return a tool error")
                require("SKILL_SOURCE_UNAVAILABLE" in json.dumps(denied), "skill error did not identify the unavailable source")
                require(not external.exists(), "skill access created missing external source")
                require(os.path.lexists(junction), "core silently replaced existing junction")
                read_marker(rpc, marker)
                result.update(skill_error_isolated=True, missing_source_not_created=True, dangling_junction_preserved=True)
                recovery_root = external if case == "missing-with-dangling-junction" else old_target
                (recovery_root / "demo").mkdir(parents=True)
                (recovery_root / "demo/SKILL.md").write_text("---\nname: demo\ndescription: recovery fixture\n---\nRecovered Skill.\n", encoding="utf-8")
                recovered = tool_object(rpc.rpc("tools/call", {"name": "read_file", "arguments": {"path": "skill://managed/demo/SKILL.md"}}))
                require("Recovered Skill." in recovered.get("content", ""), "skill did not recover without MCP restart")
                read_marker(rpc, marker)
                result["skill_recovered_without_restart"] = True
            elif case == "invalid-external-file":
                denied = rpc.rpc("tools/call", {"name": "read_file", "arguments": {"path": "skill://managed/demo/SKILL.md"}})
                require(denied.get("isError") is True, "invalid skill source did not return a tool error")
                require("SKILL_SOURCE_UNAVAILABLE" in json.dumps(denied), "invalid source did not identify the unavailable source")
                require(external.read_text(encoding="utf-8") == "not a directory", "invalid external source overwritten")
                read_marker(rpc, marker)
                result["skill_error_isolated"] = True
            elif case == "healthy-external":
                skill = tool_object(rpc.rpc("tools/call", {"name": "read_file", "arguments": {"path": "skill://managed/demo/SKILL.md"}}))
                require("Optional Skill fixture." in skill.get("content", ""), "healthy external Skill unreadable")
                require(sorted(p.relative_to(external).as_posix() for p in external.rglob("*")) == ["demo", "demo/SKILL.md"],
                        "reading an external Skill wrote runtime bookkeeping into its source")
                result["healthy_external_read"] = True
            result["status"] = "pass"
    except Exception as exc:
        result["failure"] = str(exc)
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        if junction is not None and os.path.lexists(junction):
            os.rmdir(junction)  # Remove the link itself; never recurse into its target.
        require(root.parent == Path(work_parent).resolve() if work_parent else root.name.startswith("optional-skill-"), "unsafe cleanup root")
        shutil.rmtree(root)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=ROOT / "bin/relaystudio-core.exe")
    parser.add_argument("--work-dir", type=Path)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--scenario", choices=("missing-with-dangling-junction", "default-dangling-junction", "invalid-external-file", "healthy-external", "empty-default"), action="append")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("Windows is required for Junction acceptance")
    executable = args.exe.resolve(strict=True)
    if args.work_dir:
        args.work_dir.mkdir(parents=True, exist_ok=True)
    scenarios = args.scenario or ["empty-default", "missing-with-dangling-junction", "default-dangling-junction", "invalid-external-file", "healthy-external"]
    results = [run_case(executable, name, args.work_dir) for name in scenarios]
    report = {"executable_sha256": hashlib.sha256(executable.read_bytes()).hexdigest(),
              "real_gemini_verified": False, "results": results,
              "status": "pass" if all(r["status"] == "pass" for r in results) else "fail"}
    rendered = json.dumps(report, ensure_ascii=False, indent=2) + "\n"
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(rendered, encoding="utf-8")
    print(rendered)
    return 0 if report["status"] == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
