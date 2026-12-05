"""Opt-in real-core acceptance, confined to a disposable candidate release.

Run only in a coordinated quiet window:
  set RELAY_RUN_NATIVE_CORE_TEST=1
  python -m unittest discover -s tests -p test_public_mcp_native_core.py -v

The production service, profiles, credentials and tunnels are never changed.
Owner approval is simulated through a form on this disposable local server.
No browser, local coding agent, external account or public tunnel is started.
"""
from __future__ import annotations

import contextlib
import hashlib
import http.client
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from html.parser import HTMLParser

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / ".scratch" / "public-mcp-tunnel-auth-unattended"
EVIDENCE = WORK / "evidence" / "resume-1-native-core.json"
SOURCES = ("McpReadOnlyShield.py", "RelayCdp.py", "RelayAuthorization.py",
           "RelayAuthorizationHTTP.py", "RelayToolPolicy.py")
PUBLIC_ORIGIN = "https://native-core-acceptance.invalid"
CALLBACK = "https://chatgpt.com/connector/oauth/callback"

spec = importlib.util.spec_from_file_location(
    "native_core_acceptance_client", ROOT / "scripts" / "test_public_mcp.py")
client = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = client
spec.loader.exec_module(client)


class NativeFailure(client.ProbeError):
    """Only a controlled code, never request bodies or credentials."""
    pass


def require(condition, code):
    if not condition:
        raise NativeFailure(code)


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def same_path(left, right):
    return os.path.normcase(os.path.realpath(str(left))) == os.path.normcase(os.path.realpath(str(right)))


def tool_object(result):
    require(isinstance(result, dict) and result.get("isError") is not True, "native_tool_error")
    value = result.get("structuredContent")
    if isinstance(value, dict):
        return value
    for part in result.get("content", []):
        if isinstance(part, dict) and part.get("type") == "text":
            with contextlib.suppress(ValueError, TypeError):
                value = json.loads(part.get("text", ""))
                if isinstance(value, dict):
                    return value
    raise NativeFailure("native_structured_result_missing")


SNAPSHOT_PS = r"""
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath($env:RELAY_NATIVE_SOURCE_ROOT)
$wanted = @()
if ($env:RELAY_NATIVE_CHILD_PIDS) {
    $wanted = @($env:RELAY_NATIVE_CHILD_PIDS.Split(',') | Where-Object { $_ } | ForEach-Object { [int]$_ })
}
$rows = @()
$all = @(Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe' OR Name='relaystudio-core.exe' OR Name='tunnel-client.exe' OR Name='RelayStudio.exe'")
foreach ($p in $all) {
    $role = ''
    if ($p.ExecutablePath -eq (Join-Path $root 'RelayStudio.exe')) { $role = 'studio' }
    elseif ($p.ExecutablePath -eq (Join-Path $root 'bin\relaystudio-core.exe')) { $role = 'core' }
    elseif ($p.ExecutablePath -eq (Join-Path $root 'bin\tunnel-client.exe')) { $role = 'private_tunnel' }
    elseif ($p.Name -match '^python' -and $p.CommandLine -match [regex]::Escape((Join-Path $root 'McpReadOnlyShield.py'))) { $role = 'shield' }
    if ($role) {
        $rows += [pscustomobject]@{role=$role;pid=[int]$p.ProcessId;created=$p.CreationDate.ToUniversalTime().ToString('o');executable=[string]$p.ExecutablePath}
    }
}
$tcp = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)
$productionPids = @($rows | ForEach-Object pid)
$productionListeners = @($tcp | Where-Object { $_.OwningProcess -in $productionPids } |
    Sort-Object OwningProcess,LocalAddress,LocalPort |
    ForEach-Object { [pscustomobject]@{pid=[int]$_.OwningProcess;address=[string]$_.LocalAddress;port=[int]$_.LocalPort} })
$childListeners = @($tcp | Where-Object { $_.OwningProcess -in $wanted } |
    Sort-Object OwningProcess,LocalAddress,LocalPort |
    ForEach-Object { [pscustomobject]@{pid=[int]$_.OwningProcess;address=[string]$_.LocalAddress;port=[int]$_.LocalPort} })
$childAlive = @()
foreach ($candidatePid in $wanted) {
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$candidatePid" -ErrorAction SilentlyContinue
    if ($p) { $childAlive += [pscustomobject]@{pid=[int]$p.ProcessId;name=[string]$p.Name;executable=[string]$p.ExecutablePath} }
}
[pscustomobject]@{
    processes=@($rows | Sort-Object role,pid)
    listeners=$productionListeners
    child_listeners=$childListeners
    child_alive=$childAlive
} | ConvertTo-Json -Depth 6 -Compress
"""


def process_snapshot(children=()):
    env = dict(os.environ)
    env["RELAY_NATIVE_SOURCE_ROOT"] = str(ROOT)
    env["RELAY_NATIVE_CHILD_PIDS"] = ",".join(str(int(pid)) for pid in children)
    result = subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", SNAPSHOT_PS],
        env=env, capture_output=True, timeout=25, creationflags=subprocess.CREATE_NO_WINDOW)
    require(result.returncode == 0, "process_snapshot_failed")
    try:
        return json.loads(result.stdout.decode("utf-8-sig"))
    except (UnicodeError, ValueError):
        raise NativeFailure("process_snapshot_invalid") from None


def production_view(snapshot):
    return {"processes": snapshot["processes"], "listeners": snapshot["listeners"]}


def raw_http(base, method, path, *, body=None, headers=None):
    parsed = urllib.parse.urlsplit(base)
    require(parsed.scheme == "http" and parsed.hostname == "127.0.0.1", "local_http_only")
    connection = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=8)
    try:
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        data = response.read(2 * 1024 * 1024 + 1)
        require(len(data) <= 2 * 1024 * 1024, "response_limit_exceeded")
        return response.status, {k.lower(): v for k, v in response.getheaders()}, data
    finally:
        connection.close()


class NativeRPC:
    def __init__(self, base):
        self.base, self.session, self.version, self.sequence = base, "", "", 0
        self.transport = client.Transport(time.monotonic() + 50)

    def rpc(self, method, params=None, notify=False):
        self.sequence += 1
        document = {"jsonrpc": "2.0", "method": method, "params": params or {}}
        if not notify:
            document["id"] = self.sequence
        headers = {}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        if self.version:
            headers["MCP-Protocol-Version"] = self.version
        reply = self.transport.request(
            "POST", self.base + "/mcp", headers=headers, document=document,
            rpc_id=None if notify else self.sequence)
        require(reply.status in ((200, 202, 204) if notify else (200,)),
                "native_mcp_http_" + str(reply.status))
        if notify:
            return None
        require(isinstance(reply.value, dict) and reply.value.get("id") == self.sequence
                and "result" in reply.value and "error" not in reply.value, "native_mcp_envelope")
        self.session = reply.headers.get("mcp-session-id", self.session)
        return reply.value["result"]

    def initialize(self):
        result = self.rpc("initialize", {"protocolVersion": client.LEGACY_VERSIONS[0],
            "capabilities": {}, "clientInfo": {"name": "IsolatedNativeAcceptance", "version": "1.0"}})
        require(result.get("protocolVersion") in client.LEGACY_VERSIONS, "native_protocol_not_supported")
        self.version = result["protocolVersion"]
        self.rpc("notifications/initialized", notify=True)

    def tool_names(self):
        names, cursor, seen = set(), None, set()
        for _ in range(20):
            result = self.rpc("tools/list", {"cursor": cursor} if cursor else {})
            require(isinstance(result, dict) and isinstance(result.get("tools"), list), "native_tools_list")
            names.update(row["name"] for row in result["tools"] if isinstance(row, dict) and isinstance(row.get("name"), str))
            cursor = result.get("nextCursor")
            if not cursor:
                return names
            require(isinstance(cursor, str) and cursor not in seen, "native_tools_cursor")
            seen.add(cursor)
        raise NativeFailure("native_tools_limit")


class ConsentForm(HTMLParser):
    def __init__(self):
        super().__init__()
        self.hidden, self.options, self.defaults, self.current = {}, {}, {}, None

    def handle_starttag(self, tag, attributes):
        attributes = dict(attributes)
        if tag == "input" and attributes.get("type") == "hidden":
            self.hidden[attributes["name"]] = attributes.get("value", "")
        elif tag == "select":
            self.current = attributes.get("name")
            self.options[self.current] = []
        elif tag == "option" and self.current:
            value = attributes.get("value")
            self.options[self.current].append(value)
            if "selected" in attributes or self.current not in self.defaults:
                self.defaults[self.current] = value

    def handle_endtag(self, tag):
        if tag == "select":
            self.current = None


class Candidate:
    def __init__(self, report):
        self.report = report
        self.root = None
        self.core = self.shield = None
        self.secrets = []
        self.owner = secrets.token_urlsafe(32)
        self.secrets.append(self.owner)
        self.marker = "isolated-native-core:" + secrets.token_hex(20) + "\n"
        self.secrets.append(self.marker)

    def prepare(self):
        parent = WORK / "candidate-09"
        parent.mkdir(parents=True, exist_ok=True)
        self.run_root = Path(tempfile.mkdtemp(prefix="native-", dir=parent))
        self.root = self.run_root / "release"
        self.data, self.engine, self.workspace = self.root / "data", self.root / "engine-data", self.root / "workspace"
        self.tasks = self.engine / "tasks"
        self.profile, self.temp_dir = self.root / "isolated-profile", self.root / "temp"
        for directory in (self.root / "bin", self.data / "logs", self.tasks, self.workspace,
                          self.profile / "AppData" / "Roaming", self.profile / "AppData" / "Local", self.temp_dir):
            directory.mkdir(parents=True, exist_ok=True)
        hashes = {}
        for name in SOURCES:
            shutil.copy2(ROOT / name, self.root / name)
            hashes[name] = sha256(ROOT / name)
            require(hashes[name] == sha256(self.root / name), "candidate_source_copy_mismatch")
        self.executable = self.root / "bin" / "relaystudio-core-candidate.exe"
        shutil.copy2(ROOT / "bin" / "relaystudio-core.exe", self.executable)
        hashes["bin/relaystudio-core.exe"] = sha256(self.executable)
        self.marker_path = self.workspace / "native-read-marker.txt"
        self.marker_path.write_text(self.marker, encoding="utf-8", newline="")
        self.blocked_path = self.workspace / "must-not-be-created.txt"
        self.report["candidate_root"] = str(self.root)
        self.report["source_sha256"] = hashes
        self.report["marker_sha256"] = hashlib.sha256(self.marker.encode()).hexdigest()
        with socket.socket() as reservation:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                reservation.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            reservation.bind(("127.0.0.1", 0))
            self.core_port = reservation.getsockname()[1]
        self.core_base = "http://127.0.0.1:" + str(self.core_port)
        # Copy only OS plumbing; no inherited service credentials or agent configuration.
        allowed_environment = {"SYSTEMROOT", "WINDIR", "SYSTEMDRIVE", "COMSPEC", "PATH", "PATHEXT",
                               "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA", "APPDATA", "PROGRAMFILES",
                               "PROGRAMFILES(X86)", "PROGRAMW6432", "OS", "PROCESSOR_ARCHITECTURE",
                               "NUMBER_OF_PROCESSORS"}
        env = {key: os.environ[key] for key in os.environ if key.upper() in allowed_environment}
        env.update({
            "USERPROFILE": str(self.profile), "APPDATA": str(self.profile / "AppData" / "Roaming"),
            "LOCALAPPDATA": str(self.profile / "AppData" / "Local"),
            "TEMP": str(self.temp_dir), "TMP": str(self.temp_dir),
            "RELAYCORE_HOME": str(self.engine), "RELAYCORE_DEFAULT_DIR": str(self.workspace),
            "RELAYCORE_HOST": "127.0.0.1", "RELAYCORE_PORT": str(self.core_port),
            "RELAYCORE_MCP_APPS_MODE": "off", "RELAYCORE_BROWSER_ENABLED": "false",
            "RELAYCORE_BROWSER_REUSE_EXISTING_CDP": "false", "RELAYCORE_ACP_ENABLED": "false",
            "RELAYCORE_ACP_PROFILES_JSON": "[]", "RELAYCORE_ACP_DEFAULT_PROFILE": "",
            "RELAYCORE_ACP_MAX_CONCURRENT_PROMPTS": "1",
            "RELAYSTUDIO_WORKSPACE_ROOTS": str(self.workspace),
            "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1", "NO_PROXY": "127.0.0.1,localhost",
        })
        self.env = env
        self.report["candidate_environment"] = {k: v for k, v in env.items() if k.startswith("RELAYCORE_")}
        self.report["candidate_profile_environment"] = {k: env[k] for k in ("USERPROFILE", "APPDATA", "LOCALAPPDATA", "TEMP", "TMP")}
        self.report["stages"]["prepare"] = "pass"

    def start_core_and_verify(self):
        args = [str(self.executable), "-host", "127.0.0.1", "-port", str(self.core_port),
                "-mcp-apps-mode", "off", "-browser-enabled=false", "-browser-reuse-existing-cdp=false"]
        self.core = subprocess.Popen(args, cwd=self.root, env=self.env, stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
        deadline = time.monotonic() + 12
        healthy = False
        while time.monotonic() < deadline:
            require(self.core.poll() is None, "candidate_core_exited_before_ready")
            try:
                status, _, body = raw_http(self.core_base, "GET", "/healthz")
                healthy = status == 200 and json.loads(body).get("ok") is True
                if healthy:
                    break
            except (OSError, http.client.HTTPException, ValueError):
                pass
            time.sleep(0.1)
        require(healthy, "candidate_core_start_timeout")
        rpc = NativeRPC(self.core_base)
        rpc.initialize()
        context = tool_object(rpc.rpc("tools/call", {"name": "relaycore_context", "arguments": {}}))
        runtime = context.get("runtime") or {}
        self.report["observed_native_roots"] = {
            "relaycore_home": str(runtime.get("relaycore_home", "")),
            "relaycore_default_dir": str(runtime.get("relaycore_default_dir", ""))}
        require(same_path(runtime.get("relaycore_home", ""), self.engine), "native_home_not_isolated")
        require(same_path(runtime.get("relaycore_default_dir", ""), self.workspace), "native_workspace_not_isolated")
        names = rpc.tool_names()
        acp = context.get("acp")
        acp_tools = sorted(name for name in names if name.startswith("acp_"))
        if acp is not None:
            require(isinstance(acp, dict) and acp.get("enabled") is False and not acp.get("profiles"), "native_acp_not_disabled")
        else:
            require(not acp_tools, "native_acp_state_unproven")
        require(not any(name.startswith("browser_") for name in names), "native_browser_not_disabled")
        require(not context.get("dynamic_mcp") and not context.get("plugins"), "native_inherited_integrations")
        require({"read_file", "file_edit"}.issubset(names), "native_required_tools_missing")
        # Exercise the default directory before the Shield normalizes paths.
        direct = tool_object(rpc.rpc("tools/call", {"name": "read_file", "arguments": {"path": self.marker_path.name}}))
        require(direct.get("content") == self.marker, "native_default_directory_not_isolated")
        self.report["native_context"] = {
            "relaycore_home": runtime["relaycore_home"], "relaycore_default_dir": runtime["relaycore_default_dir"],
            "default_relative_read_passed": True, "acp_context_present": acp is not None,
            "acp_enabled": False, "acp_tool_count": len(acp_tools), "browser_tool_count": 0,
            "dynamic_mcp_count": 0, "plugin_count": 0, "native_tool_count": len(names),
            "protocol_version": rpc.version,
        }
        self.report["stages"]["native_isolation"] = "pass"

    def start_shield(self):
        env = dict(self.env)
        env.update({"RELAY_NATIVE_RELEASE_ROOT": str(self.root),
                    "RELAY_NATIVE_CORE_BASE": self.core_base,
                    "RELAY_NATIVE_OWNER_TOKEN": self.owner})
        self.shield = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "--shield-child"],
            cwd=self.root, env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
        ready_path = self.data / "shield-ready.json"
        deadline, ready = time.monotonic() + 10, None
        while time.monotonic() < deadline:
            require(self.shield.poll() is None, "candidate_shield_exited_before_ready")
            if ready_path.exists():
                with contextlib.suppress(ValueError, OSError):
                    ready = json.loads(ready_path.read_text(encoding="utf-8"))
                    break
            time.sleep(0.05)
        require(isinstance(ready, dict) and "error" not in ready, "candidate_shield_start_failed")
        require(ready.get("pid") == self.shield.pid and ready.get("guardian") is False
                and ready.get("host_side_effects") is False and ready.get("async_cold_start") is False,
                "candidate_shield_background_not_disabled")
        for key, expected in (("data_root", self.data), ("tasks_root", self.tasks), ("workspace_root", self.workspace)):
            require(same_path(ready.get(key, ""), expected), "candidate_shield_" + key + "_mismatch")
        self.base = "http://127.0.0.1:" + str(ready["port"])
        self.shield_port = ready["port"]
        snapshot = process_snapshot((self.core.pid, self.shield.pid))
        expected = {(self.core.pid, self.core_port), (self.shield.pid, self.shield_port)}
        actual = {(row["pid"], row["port"]) for row in snapshot["child_listeners"]}
        require(actual == expected and all(row["address"] == "127.0.0.1" for row in snapshot["child_listeners"]),
                "candidate_binding_not_isolated")
        self.report["candidate_bindings"] = snapshot["child_listeners"]
        self.report["background_disabled"] = {"guardian": True, "host_side_effects": True, "async_cold_start": True}
        self.report["stages"]["candidate_shield"] = "pass"

    def local(self, method, path, document=None):
        return client.Transport(time.monotonic() + 8).request(
            method, self.base + path, headers={"X-Studio-Token": self.owner}, document=document)

    def consent(self, authorization_url, remaining):
        # This is a test-only simulation on a new local candidate, never a production owner decision.
        parsed = urllib.parse.urlsplit(authorization_url)
        require(client._origin(authorization_url) == PUBLIC_ORIGIN, "consent_origin_mismatch")
        self.secrets.extend(value for values in urllib.parse.parse_qs(parsed.query).values() for value in values if len(value) >= 16)
        status, headers, _ = raw_http(self.base, "GET", parsed.path + "?" + parsed.query,
            headers={"Host": urllib.parse.urlsplit(PUBLIC_ORIGIN).netloc, "X-Forwarded-Proto": "https"})
        require(status == 303, "chatgpt_form_redirect_missing")
        target = urllib.parse.urlsplit(headers.get("location", ""))
        require(client._origin(headers.get("location", "")) == self.base
                and target.path == "/studio/oauth/consent", "consent_redirect_not_candidate")
        status, headers, page = raw_http(self.base, "GET", target.path + "?" + target.query)
        require(status == 200 and headers.get("referrer-policy") == "no-referrer"
                and headers.get("cache-control") == "no-store", "consent_page_invalid")
        form = ConsentForm()
        form.feed(page.decode("utf-8"))
        require(form.options.get("permission") == ["read", "daily", "full"]
                and form.options.get("lifetime") == ["connection", "1h", "24h", "7d", "long_term"]
                and form.defaults == {"permission": "read", "lifetime": "7d"}, "consent_choices_invalid")
        cookie = headers.get("set-cookie", "").split(";", 1)[0]
        require(cookie.startswith("RSOAuthConsent=") and {"request_id", "poll_token", "csrf"}.issubset(form.hidden),
                "consent_binding_missing")
        self.secrets.extend(form.hidden.values())
        self.secrets.append(cookie)
        status, headers, _ = raw_http(self.base, "POST", target.path,
            body=urllib.parse.urlencode({**form.hidden, "decision": "allow", "permission": "read", "lifetime": "7d"}).encode(),
            headers={"Content-Type": "application/x-www-form-urlencoded", "Cookie": cookie, "Origin": self.base})
        require(status == 303, "consent_submission_failed")
        callback = headers.get("location", "")
        returned = urllib.parse.urlsplit(callback)
        require(urllib.parse.urlunsplit((returned.scheme, returned.netloc, returned.path, "", "")) == CALLBACK,
                "registered_callback_mismatch")
        self.secrets.extend(value for values in urllib.parse.parse_qs(returned.query).values() for value in values)
        self.report["consent"] = {"kind": "simulated_owner_on_disposable_local_form", "second_desktop_approval": False,
                                  "callback_contacted": False, "production_application_approved": False}
        return callback

    def exercise(self):
        route = LocalPublicRoute(self)
        probe = client.MCPAcceptance(PUBLIC_ORIGIN + "/mcp", transport=route,
            read_tool="read_file", arguments={"path": str(self.marker_path)},
            evidence_kind="real_native_core_disposable_local_client")
        result = probe.run(redirect_uri=CALLBACK, consent=self.consent)
        self.report["mcp_acceptance"] = result
        require(result["status"] == "pass", "native_oauth_mcp_acceptance_failed")
        require(tool_object(route.read_result).get("content") == self.marker, "native_guarded_read_mismatch")
        self.report["stages"]["oauth_and_native_read"] = "pass"
        headers = {"Authorization": "Bearer " + route.access, "MCP-Protocol-Version": probe.version}
        if probe.session:
            headers["Mcp-Session-Id"] = probe.session
        denied = route.request("POST", PUBLIC_ORIGIN + "/mcp", headers=headers, document={
            "jsonrpc": "2.0", "id": 9001, "method": "tools/call",
            "params": {"name": "file_edit", "arguments": {
                "action": "add", "path": str(self.blocked_path), "content": "must never execute"}}}, rpc_id=9001)
        require(denied.status == 403 and isinstance(denied.value, dict)
                and denied.value.get("error") == "insufficient_scope", "read_grant_write_not_rejected_by_guard")
        require(not self.blocked_path.exists() and self.marker_path.read_text(encoding="utf-8") == self.marker,
                "read_grant_mutated_workspace")
        self.report["stages"]["write_denied"] = "pass"
        grants = self.local("GET", "/studio/oauth/grants")
        require(grants.status == 200 and isinstance(grants.value, dict), "local_grants_unavailable")
        rows = grants.value.get("grants", [])
        require(len(rows) == 1 and rows[0].get("permission") == "read", "unexpected_candidate_grants")
        revoked = self.local("POST", "/studio/oauth/revoke", {"grant_id": rows[0]["grant_id"]})
        require(revoked.status == 200, "candidate_revoke_failed")
        after = route.request("POST", PUBLIC_ORIGIN + "/mcp", headers=headers,
            document={"jsonrpc": "2.0", "id": 9002, "method": "tools/list"}, rpc_id=9002)
        refreshed = route.request("POST", PUBLIC_ORIGIN + "/oauth/token", form={
            "grant_type": "refresh_token", "client_id": route.client_id,
            "refresh_token": route.refresh, "resource": PUBLIC_ORIGIN + "/mcp"})
        require(after.status == 401, "revoked_access_not_rejected")
        require(refreshed.status == 400 and isinstance(refreshed.value, dict)
                and refreshed.value.get("error") == "invalid_grant", "revoked_refresh_not_rejected")
        self.report["revocation"] = {"access_http_status": after.status, "refresh_http_status": refreshed.status,
                                     "refresh_error": "invalid_grant"}
        self.report["stages"]["revocation"] = "pass"
        self.report["marker_unchanged"] = self.marker_path.read_text(encoding="utf-8") == self.marker

    def close(self):
        rows = []
        for role, process in (("shield", self.shield), ("core", self.core)):
            if process is None:
                continue
            graceful, error = False, ""
            try:
                if role == "shield" and process.poll() is None and process.stdin:
                    with contextlib.suppress(OSError):
                        process.stdin.write(b"\n")
                        process.stdin.flush()
                        process.stdin.close()
                    try:
                        process.wait(timeout=6)
                        graceful = process.returncode == 0
                    except subprocess.TimeoutExpired:
                        pass
                if process.poll() is None:
                    process.terminate()  # Only this Popen handle, never process-name or port matching.
                    try:
                        process.wait(timeout=6)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired) as exc:
                # A cleanup failure for one owned child must not skip the other.
                error = type(exc).__name__
            rows.append({"role": role, "pid": process.pid, "returncode": process.returncode,
                         "closed": process.poll() is not None, "graceful": graceful, "error": error})
        self.report["child_cleanup"] = rows
        return [row["pid"] for row in rows]

    def remove_files(self):
        if self.root is None:
            self.report["candidate_files_cleanup"] = {"status": "not_created"}
            return
        require(all(process is None or process.poll() is not None for process in (self.core, self.shield)),
                "candidate_files_still_in_use")
        require(same_path(self.run_root.parent, WORK / "candidate-09") and self.run_root.name.startswith("native-")
                and not self.run_root.is_symlink(), "candidate_cleanup_path_not_owned")
        for attempt in range(2):
            try:
                shutil.rmtree(self.run_root)
                break
            except PermissionError:
                if attempt:
                    raise NativeFailure("candidate_files_locked") from None
                time.sleep(0.1)
        require(not self.run_root.exists(), "candidate_files_not_removed")
        self.report["candidate_files_cleanup"] = {
            "status": "removed", "authorization_state_removed": True,
            "copied_binary_removed": True, "candidate_configuration_removed": True}


class LocalPublicRoute(client.Transport):
    def __init__(self, candidate):
        super().__init__(time.monotonic() + 50)
        self.candidate = candidate
        self.access = self.refresh = self.client_id = ""
        self.read_result = None

    def request(self, method, url, **kwargs):
        require(client._origin(url) == PUBLIC_ORIGIN, "external_network_forbidden")
        kwargs["headers"] = {"Host": urllib.parse.urlsplit(PUBLIC_ORIGIN).netloc,
                             "X-Forwarded-Proto": "https", **kwargs.get("headers", {})}
        reply = super().request(method, self.candidate.base + url[len(PUBLIC_ORIGIN):], **kwargs)
        path = urllib.parse.urlsplit(url).path
        if path == "/oauth/register" and reply.status == 201:
            self.client_id = reply.value["client_id"]
            self.candidate.secrets.append(self.client_id)
        if path == "/oauth/token" and reply.status == 200:
            self.access, self.refresh = reply.value["access_token"], reply.value["refresh_token"]
            self.candidate.secrets.extend((self.access, self.refresh))
        document = kwargs.get("document") or {}
        if document.get("method") == "tools/call" and (document.get("params") or {}).get("name") == "read_file":
            self.read_result = (reply.value or {}).get("result")
        return reply


def shield_child():
    release = Path(os.environ["RELAY_NATIVE_RELEASE_ROOT"]).resolve()
    sys.path.insert(0, str(release))
    import McpReadOnlyShield as shield
    require(same_path(shield.__file__, release / "McpReadOnlyShield.py"), "wrong_shield_import")
    shield._HOST_SIDE_EFFECTS_ENABLED = False
    shield._ASYNC_COLD_START_ON_ENQUEUE = False
    data, tasks = release / "data", release / "engine-data" / "tasks"
    server = shield.ShieldServer(
        ("127.0.0.1", 0), os.environ["RELAY_NATIVE_CORE_BASE"] + "/mcp",
        activity_path=str(data / "logs" / "shield-activity.json"), tasks_root=str(tasks),
        data_root=str(data), start_guardian=False, studio_local_token=os.environ["RELAY_NATIVE_OWNER_TOKEN"])
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    ready = {"pid": os.getpid(), "port": server.server_port, "guardian": server._guardian_thread is not None,
             "host_side_effects": shield._HOST_SIDE_EFFECTS_ENABLED,
             "async_cold_start": shield._ASYNC_COLD_START_ON_ENQUEUE,
             "data_root": server.data_root, "tasks_root": server.tasks_root,
             "workspace_root": server.authorization_store.workspace_root}
    (data / "shield-ready.json").write_text(json.dumps(ready), encoding="utf-8")
    try:
        sys.stdin.buffer.read(1)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)


@unittest.skipUnless(os.name == "nt" and os.environ.get("RELAY_RUN_NATIVE_CORE_TEST") == "1",
                     "opt-in Windows native-core acceptance; coordinate a quiet window first")
class NativeCoreAcceptanceTest(unittest.TestCase):
    def test_real_core_oauth_read_permission_and_revocation(self):
        started = time.monotonic()
        report = {"schema_version": 1, "status": "running", "external_platform_verified": False,
                  "production_oauth_approved": False, "new_public_tunnel_started": False,
                  "test_sha256": sha256(Path(__file__)),
                  "stages": {}, "started_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        candidate = Candidate(report)
        failure = None
        before = None
        try:
            before = process_snapshot()
            report["production_before"] = production_view(before)
            candidate.prepare()
            candidate.start_core_and_verify()
            candidate.start_shield()
            candidate.exercise()
        except Exception as exc:
            failure = exc.code if isinstance(exc, client.ProbeError) else (
                str(exc) if isinstance(exc, NativeFailure) else type(exc).__name__)
            report["failure"] = {"code": failure}
        finally:
            try:
                child_pids = candidate.close()
                after = process_snapshot(child_pids)
                report["production_after"] = production_view(after)
                report["production_unchanged"] = before is not None and production_view(before) == production_view(after)
                report["children_alive_after"] = after["child_alive"]
                report["children_listening_after"] = after["child_listeners"]
                require(report["production_unchanged"], "production_process_or_listener_changed")
                require(not after["child_alive"] and not after["child_listeners"], "candidate_cleanup_incomplete")
                report["stages"]["cleanup_and_production_unchanged"] = "pass"
            except Exception as exc:
                cleanup_code = str(exc) if isinstance(exc, NativeFailure) else type(exc).__name__
                report["cleanup_failure"] = cleanup_code
                failure = failure or cleanup_code
            try:
                candidate.remove_files()
            except Exception as exc:
                file_cleanup_code = str(exc) if isinstance(exc, NativeFailure) else type(exc).__name__
                report["candidate_files_cleanup"] = {"status": "failed", "error": file_cleanup_code}
                failure = failure or file_cleanup_code
            report["status"] = "fail" if failure else "pass"
            report["elapsed_seconds"] = round(time.monotonic() - started, 3)
            rendered = json.dumps(report, ensure_ascii=False, indent=2) + "\n"
            for secret in candidate.secrets:
                if len(secret) >= 12:
                    require(secret not in rendered, "evidence_contains_sensitive_value")
            EVIDENCE.parent.mkdir(parents=True, exist_ok=True)
            run_suffix = candidate.run_root.name if candidate.root else str(time.time_ns())
            archive = EVIDENCE.with_name("resume-1-native-core-" + run_suffix + ".json")
            archive.write_text(rendered, encoding="utf-8")
            temp = EVIDENCE.with_suffix(".tmp")
            temp.write_text(rendered, encoding="utf-8")
            os.replace(temp, EVIDENCE)
        if failure:
            self.fail("Native acceptance failed: " + failure + "; see the redacted evidence file")


if __name__ == "__main__":
    if sys.argv[1:] == ["--shield-child"]:
        shield_child()
    else:
        unittest.main()
