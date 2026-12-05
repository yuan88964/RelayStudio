"""Opt-in real tunnel-client -> private Shield -> disposable MCP integration.

Default discovery skips this Windows-only test. Enable with
RELAYSTUDIO_RUN_NATIVE_PRIVATE_CLIENT_TEST=1. Optionally choose a fresh artifact
directory beneath the checkout's .scratch using RELAYSTUDIO_NATIVE_CLIENT_EVIDENCE.
No production launcher, identity, account, proxy, credential file or core is used.
"""
import ctypes
from ctypes import wintypes
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from urllib.parse import urlsplit
import uuid

ROOT = Path(__file__).resolve().parents[1]
BINARY_SHA256 = "fcc85a69ec0ad82518e4f8964f60c45e31787957782a0fc9c1b0c44e82d61b9b"
HEADER = "X-Relay-Private-Transport"
PRIVATE_ENV = "RELAYSTUDIO_PRIVATE_MCP_TOKEN_NATIVE_TEST"
CORE_ENV = "RELAYSTUDIO_NATIVE_TEST_CORE_AUTH"
CONTROL_ENV = "RELAYSTUDIO_NATIVE_TEST_CONTROL_KEY"


def _hash(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def _loopback_url(value, expected_port=None):
    if not isinstance(value, str):
        raise AssertionError("candidate URL must be a string")
    parsed = urlsplit(value)
    if (parsed.scheme != "http" or parsed.hostname != "127.0.0.1"
            or parsed.username is not None or parsed.password is not None
            or parsed.query or parsed.fragment or parsed.port is None
            or not 0 < parsed.port <= 65535):
        raise AssertionError("candidate URL is not an explicit plain IPv4 loopback URL")
    if expected_port is not None and parsed.port != expected_port:
        raise AssertionError("candidate URL has an unexpected port")
    return parsed


def _request(url, method="GET", payload=None, headers=None):
    parsed = _loopback_url(url)
    outgoing = dict(headers or {})
    body = None
    if payload is not None:
        body = json.dumps(payload).encode("utf-8")
        outgoing["Content-Type"] = "application/json"
    outgoing.setdefault("Accept", "application/json, text/event-stream")
    connection = http.client.HTTPConnection("127.0.0.1", parsed.port, timeout=4)
    try:
        # http.client does not follow redirects or use environment proxy settings.
        connection.request(method, parsed.path or "/", body=body, headers=outgoing)
        response = connection.getresponse()
        if response.getheader("Content-Type", "").lower().startswith("text/event-stream"):
            lines, total = [], 0
            while total <= 1024 * 1024:
                line = response.readline(1024 * 1024 + 1 - total)
                if not line:
                    break
                lines.append(line)
                total += len(line)
                if line.startswith(b"data:"):
                    try:
                        item = json.loads(line[5:].strip())
                    except ValueError:
                        continue
                    if isinstance(item, dict) and ("result" in item or "error" in item):
                        break
            raw = b"".join(lines)
        else:
            raw = response.read(1024 * 1024 + 1)
        if len(raw) > 1024 * 1024:
            raise AssertionError("candidate response exceeds the bounded fixture limit")
        if 300 <= response.status < 400:
            raise AssertionError("candidate returned an unexpected redirect")
        return response.status, dict(response.getheaders()), raw
    finally:
        connection.close()


def _json_rpc_response(raw):
    text = raw.decode("utf-8")
    if text.lstrip().startswith("{"):
        return json.loads(text)
    # The real local ingress may wrap the upstream JSON result as SSE.
    for line in text.splitlines():
        if line.startswith("data:"):
            value = json.loads(line[5:].strip())
            if isinstance(value, dict) and ("result" in value or "error" in value):
                return value
    raise AssertionError("candidate ingress returned neither JSON nor a result SSE event")


def _owned_tcp_rows(pid):
    """Read only this owned candidate PID's IPv4/IPv6 rows; no process-name kill."""
    api = ctypes.WinDLL("iphlpapi", use_last_error=True).GetExtendedTcpTable
    api.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.ULONG),
                    wintypes.BOOL, wintypes.ULONG, ctypes.c_int, wintypes.ULONG]
    api.restype = wintypes.ULONG

    class Row4(ctypes.Structure):
        _fields_ = [(name, wintypes.DWORD) for name in
                    ("state", "local", "local_port", "remote", "remote_port", "pid")]

    class Row6(ctypes.Structure):
        _fields_ = [
            ("local", ctypes.c_ubyte * 16), ("local_scope", wintypes.DWORD),
            ("local_port", wintypes.DWORD), ("remote", ctypes.c_ubyte * 16),
            ("remote_scope", wintypes.DWORD), ("remote_port", wintypes.DWORD),
            ("state", wintypes.DWORD), ("pid", wintypes.DWORD),
        ]

    rows = []
    for family, row_type in ((socket.AF_INET, Row4), (socket.AF_INET6, Row6)):
        size = wintypes.ULONG(0)
        result = api(None, ctypes.byref(size), False, family, 5, 0)
        if result not in (0, 122):  # ERROR_INSUFFICIENT_BUFFER is the size query.
            raise OSError(result, "cannot size candidate TCP ownership table")
        size.value += 4096
        buffer = ctypes.create_string_buffer(size.value)
        result = api(buffer, ctypes.byref(size), False, family, 5, 0)
        if result:
            raise OSError(result, "cannot read candidate TCP ownership table")
        count = struct.unpack_from("<I", buffer.raw)[0]
        step = ctypes.sizeof(row_type)
        for index in range(count):
            row = row_type.from_buffer_copy(buffer.raw, 4 + index * step)
            if row.pid != pid:
                continue
            if family == socket.AF_INET:
                local = socket.inet_ntoa(struct.pack("<I", row.local))
                remote = socket.inet_ntoa(struct.pack("<I", row.remote))
            else:
                local = socket.inet_ntop(socket.AF_INET6, bytes(row.local))
                remote = socket.inet_ntop(socket.AF_INET6, bytes(row.remote))
            rows.append({
                "family": 4 if family == socket.AF_INET else 6,
                "state": int(row.state), "local_address": local,
                "local_port": socket.ntohs(row.local_port & 0xFFFF),
                "remote_address": remote,
                "remote_port": socket.ntohs(row.remote_port & 0xFFFF),
            })
    return rows


class FixtureServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = False


class DisposableCore(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        return

    def reply(self, status, document=None):
        raw = b"" if document is None else json.dumps(document).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def handle_request(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length < 0 or length > 65536 or self.headers.get("Transfer-Encoding"):
            self.close_connection = True
            self.reply(400)
            return
        raw = self.rfile.read(length) if length else b""
        document = json.loads(raw) if raw else {}
        method = document.get("method", "")
        auth_ok = self.headers.get("Authorization") == self.server.expected_authorization
        with self.server.events_lock:
            self.server.events.append({
                "http_method": self.command, "path": self.path, "rpc_method": method,
                "authorization_matches": auth_ok,
                "private_header_present": HEADER in self.headers,
                "phase": self.headers.get("X-Relay-Test-Phase", ""),
            })
        if not auth_ok:
            self.reply(401, {"error": "fixture_authorization_required"})
            return
        if self.path != "/mcp":
            self.reply(404)
            return
        if self.command != "POST":
            self.reply(405)
            return
        if method.startswith("notifications/"):
            self.reply(202)
            return
        if method == "initialize":
            result = {
                "protocolVersion": document.get("params", {}).get("protocolVersion", "2025-03-26"),
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "disposable-private-client-fixture", "version": "1"},
            }
        elif method == "tools/list":
            result = {"tools": [{
                "name": "fixture_echo", "description": "Return a fixed test input without side effects.",
                "inputSchema": {"type": "object", "properties": {"message": {"type": "string"}}},
                "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
            }]}
        elif method == "tools/call" and document.get("params", {}).get("name") == "fixture_echo":
            value = document.get("params", {}).get("arguments", {}).get("message", "")
            result = {"content": [{"type": "text", "text": "fixture:" + str(value)}], "isError": False}
        elif method == "ping":
            result = {}
        else:
            self.reply(200, {"jsonrpc": "2.0", "id": document.get("id"),
                             "error": {"code": -32601, "message": "fixture method not found"}})
            return
        self.reply(200, {"jsonrpc": "2.0", "id": document.get("id"), "result": result})

    do_GET = handle_request
    do_HEAD = handle_request
    do_POST = handle_request
    do_DELETE = handle_request


class UnusedControlPlane(BaseHTTPRequestHandler):
    def log_message(self, *args):
        return

    def reject(self):
        # If dev mode fails to replace the profile's control plane, fail locally.
        self.server.requests += 1
        self.send_response(503)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    do_GET = reject
    do_POST = reject
    do_DELETE = reject
    do_PUT = reject
    do_HEAD = reject


@unittest.skipUnless(
    os.name == "nt" and os.environ.get("RELAYSTUDIO_RUN_NATIVE_PRIVATE_CLIENT_TEST") == "1",
    "explicit Windows native-client opt-in required",
)
class NativePrivateClientTest(unittest.TestCase):
    def test_real_client_discovery_and_runtime_headers_through_private_shield(self):
        artifact_value = os.environ.get("RELAYSTUDIO_NATIVE_CLIENT_EVIDENCE", "")
        evidence = (Path(artifact_value) if artifact_value else
                    ROOT / ".scratch" / "public-mcp-tunnel-auth-unattended" / "evidence" /
                    ("resume-3-native-private-" + uuid.uuid4().hex)).resolve()
        self.assertTrue(evidence.is_relative_to((ROOT / ".scratch").resolve()),
                        "native test evidence must stay under this checkout's .scratch")
        evidence.mkdir(parents=True, exist_ok=False)  # Preserve all earlier attempts.
        report = {
            "test": "real_client_discovery_and_runtime_headers_through_private_shield",
            "assertions": [], "production_launcher_called": False,
            "external_platform_test": False, "production_migration": False,
            "network_observation_limit": "explicit local configuration and sampled owned-PID TCP rows; not a complete egress audit",
        }
        created_servers, private_events, core_events = [], [], []
        event_lock = threading.Lock()
        proc = None
        stdout = stderr = b""
        pipe_threads = []
        pipe_chunks = {"stdout": [], "stderr": []}
        pipe_sizes = {"stdout": 0, "stderr": 0}
        pipe_overflow = {"stdout": False, "stderr": False}
        pipe_errors = []
        incomplete_streams = set()
        profile_text = ""
        temporary = None
        parent_environment = None
        failure = None
        secret_values = []
        cleanup_failures = []
        original_sys_path = list(sys.path)
        original_bytecode_setting = sys.dont_write_bytecode

        def check(condition, label):
            report["assertions"].append({"name": label, "pass": bool(condition)})
            self.assertTrue(condition, label)

        def start_server(server):
            entry = {"server": server, "thread": None}
            created_servers.append(entry)  # Register before Thread.start can fail.
            thread = threading.Thread(target=server.serve_forever,
                                      kwargs={"poll_interval": 0.02}, daemon=True)
            entry["thread"] = thread
            thread.start()
            return server

        def drain_pipe(name, pipe):
            # Go/Fx emits startup diagnostics independently of the log level.
            # Drain immediately: Windows anonymous pipes can otherwise block
            # before readiness when the parent waits to communicate at exit.
            try:
                while True:
                    chunk = os.read(pipe.fileno(), 65536)
                    if not chunk:
                        break
                    remaining = 2 * 1024 * 1024 - pipe_sizes[name]
                    if len(chunk) > remaining:
                        pipe_overflow[name] = True
                    if remaining > 0:
                        kept = chunk[:remaining]
                        pipe_chunks[name].append(kept)
                        pipe_sizes[name] += len(kept)
            except (OSError, ValueError) as exc:
                pipe_errors.append(name + ": " + type(exc).__name__)
                incomplete_streams.add(name)
            finally:
                try:
                    pipe.close()
                except Exception as exc:
                    pipe_errors.append(name + " close: " + type(exc).__name__)
                    incomplete_streams.add(name)

        def redact(value):
            leaked = False
            for secret in secret_values:
                if secret and secret in value:
                    leaked = True
                    value = value.replace(secret, "<redacted-test-secret>")
            return value, leaked

        try:
            original = ROOT / "bin" / "tunnel-client.exe"
            check(original.is_file(), "bundled_binary_exists")
            check(_hash(original) == BINARY_SHA256, "bundled_binary_is_reviewed_build")
            temporary = tempfile.TemporaryDirectory(prefix="relay-private-native-")
            temp = Path(temporary.name)
            dirs = {name: temp / name for name in
                    ("workspace", "data", "tasks", "profiles", "user", "appdata", "localappdata",
                     "config", "relayhome", "logs", "tmp")}
            for path in dirs.values():
                path.mkdir(parents=True)
            candidate = temp / "relay-private-client-candidate.exe"
            shutil.copyfile(original, candidate)
            check(_hash(candidate) == BINARY_SHA256, "candidate_copy_matches_reviewed_binary")
            report["source_sha256"] = _hash(ROOT / "McpReadOnlyShield.py")
            report["test_sha256"] = _hash(Path(__file__))
            report["binary_sha256"] = BINARY_SHA256

            # Build a fresh environment, never clone inherited credentials/proxies.
            system_root = os.environ.get("SystemRoot", r"C:\Windows")
            isolated = {
                "SystemRoot": system_root, "WINDIR": system_root,
                "PATH": str(Path(system_root) / "System32"),
                "COMSPEC": str(Path(system_root) / "System32" / "cmd.exe"),
                "PATHEXT": ".COM;.EXE;.BAT;.CMD", "TEMP": str(dirs["tmp"]), "TMP": str(dirs["tmp"]),
                "USERPROFILE": str(dirs["user"]), "APPDATA": str(dirs["appdata"]),
                "LOCALAPPDATA": str(dirs["localappdata"]), "XDG_CONFIG_HOME": str(dirs["config"]),
                "RELAYCORE_HOME": str(dirs["relayhome"]), "RELAYCORE_DEFAULT_DIR": str(dirs["workspace"]),
                "RELAYSTUDIO_WORKSPACE_ROOTS": str(dirs["workspace"]),
            }
            parent_environment = mock.patch.dict(os.environ, isolated, clear=True)
            parent_environment.start()
            if str(ROOT) not in sys.path:
                sys.path.insert(0, str(ROOT))
            sys.dont_write_bytecode = True
            shield = importlib.import_module("McpReadOnlyShield")
            report["loaded_shield_path"] = str(Path(shield.__file__).resolve())
            check(Path(shield.__file__).resolve() == (ROOT / "McpReadOnlyShield.py").resolve(),
                  "loaded_shield_is_the_reviewed_checkout_source")
            check(not shield._HOST_SIDE_EFFECTS_ENABLED and not shield._ASYNC_COLD_START_ON_ENQUEUE,
                  "shield_host_side_effects_disabled")
            token = shield.create_private_transport_token()
            core_authorization = "Bearer fixture_" + secrets.token_urlsafe(32)
            control_key = "fixture-control-" + secrets.token_urlsafe(32)
            secret_values.extend([token, core_authorization, core_authorization.split(" ", 1)[1], control_key])
            child_environment = dict(isolated)
            child_environment.update({PRIVATE_ENV: token, CORE_ENV: core_authorization, CONTROL_ENV: control_key})
            forbidden = ("OPENAI_API_KEY", "CONTROL_PLANE_API_KEY", "CONTROL_PLANE_TUNNEL_ID",
                         "RELAY_AUTHORIZATION", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                         "CLOUDFLARED_TUNNEL_TOKEN", "CLOUDFLARED_MANAGED", "TUNNEL_CLIENT_CONFIG",
                         "TUNNEL_CLIENT_PROFILE", "TUNNEL_CLIENT_PROFILE_FILE", "TUNNEL_ENGINE_REDIS_URL")
            check(all(name not in child_environment for name in forbidden), "no_inherited_credentials_profiles_or_proxies")
            report["child_environment_names"] = sorted(child_environment)

            upstream = FixtureServer(("127.0.0.1", 0), DisposableCore)
            upstream.events, upstream.events_lock = core_events, event_lock
            upstream.expected_authorization = core_authorization
            start_server(upstream)
            upstream_url = "http://127.0.0.1:" + str(upstream.server_port) + "/mcp"
            public = start_server(shield.ShieldServer(
                ("127.0.0.1", 0), upstream_url,
                activity_path=str(dirs["logs"] / "activity.json"),
                tasks_root=str(dirs["tasks"]), data_root=str(dirs["data"]), start_guardian=False,
            ))
            check(Path(public.authorization_store.workspace_root).resolve() == dirs["workspace"].resolve(),
                  "authorization_workspace_is_temporary")
            check(Path(public.authorization_store.data_root).resolve() == dirs["data"].resolve(),
                  "authorization_data_is_temporary")

            class ObservedPrivateHandler(shield.PrivateShieldHandler):
                def _check_private_transport_request(self):
                    accepted = super()._check_private_transport_request()
                    values = self.headers.get_all(HEADER) or []
                    phase = self.headers.get("X-Relay-Test-Phase", "")
                    with event_lock:
                        private_events.append({
                            "method": self.command, "path": self.path,
                            "phase": phase if phase in ("runtime", "discovery") else "",
                            "credential_matches": len(values) == 1 and values[0] == token,
                            "accepted": bool(accepted),
                        })
                    return accepted

            private = shield.PrivateShieldServer(("127.0.0.1", 0), public, token)
            private.RequestHandlerClass = ObservedPrivateHandler
            start_server(private)
            check(private.authorization_store is public.authorization_store
                  and private._guardian_thread is None and public._guardian_thread is None,
                  "one_authorization_store_and_no_guardian")
            private_url = "http://127.0.0.1:" + str(private.server_port) + "/mcp"
            fallback = FixtureServer(("127.0.0.1", 0), UnusedControlPlane)
            fallback.requests = 0
            start_server(fallback)
            fallback_url = "http://127.0.0.1:" + str(fallback.server_port)
            for url, port in ((upstream_url, upstream.server_port), (private_url, private.server_port),
                              (fallback_url, fallback.server_port)):
                _loopback_url(url, port)

            tunnel_id = "tunnel_" + uuid.uuid4().hex
            # Only references are written; neither credential value appears in YAML/argv.
            profile_text = "\n".join([
                "config_version: 1", "control_plane:",
                "  base_url: " + json.dumps(fallback_url),
                "  tunnel_id: " + json.dumps(tunnel_id),
                "  api_key: " + json.dumps("env:" + CONTROL_ENV),
                "health:", '  listen_addr: "127.0.0.1:0"',
                "admin_ui:", "  open_browser: false",
                "log:", "  level: warn", "  format: json", "  file: stdout",
                "mcp:", "  server_urls:", "    - channel: main",
                "      url: " + json.dumps(private_url),
                "  extra_headers:",
                "    " + HEADER + ": " + json.dumps("env:" + PRIVATE_ENV),
                "    Authorization: " + json.dumps("env:" + CORE_ENV),
                '    X-Relay-Test-Phase: "runtime"',
                "  discovery_extra_headers:",
                "    " + HEADER + ": " + json.dumps("env:" + PRIVATE_ENV),
                "    Authorization: " + json.dumps("env:" + CORE_ENV),
                '    X-Relay-Test-Phase: "discovery"', "",
            ])
            check(not redact(profile_text)[1], "profile_contains_only_secret_references")
            profile = temp / "candidate.yaml"
            profile.write_text(profile_text, encoding="utf-8", newline="\n")
            proxy_file, health_file = temp / "proxy.json", temp / "health.url"
            args = [
                str(candidate), "dev", "proxy", "--backend", "go", "--engine-queue-backend", "inmem",
                "--listen", "127.0.0.1:0", "--tunnel-id", tunnel_id,
                "--profile-file", str(profile), "--profile-dir", str(dirs["profiles"]),
                "--duration", "20s", "--readiness-timeout", "6s", "--response-timeout", "4s",
                "--url-file", str(proxy_file), "--health-listen-addr", "127.0.0.1:0",
                "--health-url-file", str(health_file),
            ]
            check(not redact(json.dumps(args))[1], "argv_contains_no_secret_values")
            report["argv"] = args
            proc = subprocess.Popen(args, cwd=temp, env=child_environment,
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    creationflags=subprocess.CREATE_NO_WINDOW)
            report["candidate_pid"] = proc.pid
            for name, pipe in (("stdout", proc.stdout), ("stderr", proc.stderr)):
                reader = threading.Thread(target=drain_pipe, args=(name, pipe), daemon=True)
                pipe_threads.append(reader)  # Include a failed start in cleanup accounting.
                reader.start()
            deadline = time.monotonic() + 9
            while not proxy_file.exists() and time.monotonic() < deadline and proc.poll() is None:
                time.sleep(0.05)
            check(proxy_file.is_file(), "real_client_reached_local_proxy_readiness")
            proxy = json.loads(proxy_file.read_text(encoding="utf-8-sig"))
            mcp_url = proxy.get("mcp_url")
            parsed_mcp = _loopback_url(mcp_url)
            check(health_file.is_file(), "candidate_health_url_file_created")
            health_url = health_file.read_text(encoding="utf-8-sig").strip()
            parsed_health = _loopback_url(health_url)
            if proxy.get("health_url"):
                _loopback_url(proxy["health_url"], parsed_health.port)
            tcp_before = _owned_tcp_rows(proc.pid)
            listeners = [row for row in tcp_before if row["state"] == 2]
            owned_ports = {row["local_port"] for row in listeners}
            check(parsed_mcp.port in owned_ports and parsed_health.port in owned_ports,
                  "returned_ingress_and_health_ports_owned_by_candidate")
            check(bool(listeners) and all(row["local_address"] == "127.0.0.1" for row in listeners),
                  "observed_candidate_listeners_are_literal_ipv4_loopback")
            report["tcp_before_requests"] = tcp_before
            report["candidate_urls"] = {"mcp_url": mcp_url, "health_url": health_url}
            ready_status, _, _ = _request(health_url.rstrip("/") + "/readyz")
            check(ready_status == 200, "real_client_health_ready")

            rpc_headers = {"MCP-Protocol-Version": "2025-03-26"}
            def rpc(request_id, method, params):
                status, returned_headers, raw = _request(mcp_url, "POST",
                    {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}, rpc_headers)
                for name, value in returned_headers.items():
                    if name.lower() == "mcp-session-id":
                        rpc_headers["Mcp-Session-Id"] = value
                check(status == 200, "ingress_" + method.replace("/", "_") + "_http_200")
                document = _json_rpc_response(raw)
                check(document.get("id") == request_id, "ingress_" + method.replace("/", "_") + "_response_id")
                check("result" in document and "error" not in document, "ingress_" + method.replace("/", "_") + "_result")
                return document["result"]

            initialized = rpc(101, "initialize", {"protocolVersion": "2025-03-26",
                              "capabilities": {}, "clientInfo": {"name": "isolated-native-client-test", "version": "1"}})
            check(initialized.get("serverInfo", {}).get("name") == "disposable-private-client-fixture",
                  "initialize_reached_disposable_core")
            notification_status, _, _ = _request(mcp_url, "POST",
                {"jsonrpc": "2.0", "method": "notifications/initialized"}, rpc_headers)
            check(notification_status in (200, 202, 204), "initialized_notification_accepted")
            listed = rpc(102, "tools/list", {})
            check(any(tool.get("name") == "fixture_echo" for tool in listed.get("tools", [])),
                  "tools_list_contains_disposable_echo")
            echoed = rpc(103, "tools/call", {"name": "fixture_echo", "arguments": {"message": "native-private-proof"}})
            check(any(row.get("text") == "fixture:native-private-proof" for row in echoed.get("content", [])),
                  "tools_call_round_trip_uses_real_binary")
            # Local negative checks are distinct from real-client observations.
            missing_status, _, _ = _request(private_url, "POST",
                {"jsonrpc": "2.0", "id": 104, "method": "tools/list", "params": {}})
            wrong_status, _, _ = _request(private_url, "POST",
                {"jsonrpc": "2.0", "id": 105, "method": "tools/list", "params": {}},
                {HEADER: "rs_pt1_" + "A" * 43})
            check(missing_status == 401 and wrong_status == 401, "direct_private_missing_and_wrong_header_401")
            with event_lock:
                observed_private = list(private_events)
                observed_core = list(core_events)
            check(any(row["phase"] == "discovery" and row["credential_matches"]
                      for row in observed_private), "real_binary_discovery_header_observed")
            check(any(row["phase"] == "runtime" and row["credential_matches"] and row["accepted"]
                      for row in observed_private), "real_binary_runtime_header_observed")
            check(any(row["phase"] == "discovery" and row["path"].startswith("/.well-known/")
                      and row["credential_matches"] and not row["accepted"] for row in observed_private),
                  "authenticated_metadata_discovery_remains_excluded")
            check(bool(observed_core) and all(not row["private_header_present"] for row in observed_core),
                  "private_secret_header_stripped_before_upstream")
            check(all(row["authorization_matches"] for row in observed_core),
                  "independent_upstream_authorization_preserved")
            check(any(row["phase"] == "runtime" and row["rpc_method"] == "tools/call" for row in observed_core),
                  "runtime_call_reached_core_with_runtime_marker")
            check(fallback.requests == 0, "dev_proxy_used_its_own_inmemory_control_plane")
            report["fallback_control_plane_requests"] = fallback.requests
            report["tcp_after_requests"] = _owned_tcp_rows(proc.pid)
            for rows in (report["tcp_before_requests"], report["tcp_after_requests"]):
                check(all(row["remote_address"] in ("0.0.0.0", "::", "127.0.0.1", "::1")
                          for row in rows), "sampled_candidate_tcp_peers_are_loopback_or_unspecified")
        except BaseException as exc:
            failure = exc
            report["failure_type"] = type(exc).__name__
            report["failure"] = redact(str(exc))[0]
        finally:
            if proc is not None:
                try:
                    if proc.poll() is None:
                        proc.terminate()  # Only the Popen handle created by this test.
                    try:
                        proc.wait(timeout=4)
                    except subprocess.TimeoutExpired:
                        proc.kill()  # Same owned handle; never search by name.
                        proc.wait(timeout=4)
                    report["candidate_returncode"] = proc.returncode
                    report["candidate_exited"] = proc.poll() is not None
                except Exception as exc:
                    cleanup_failures.append("owned process cleanup: " + type(exc).__name__)
                for index, reader in enumerate(pipe_threads):
                    if reader.ident is not None:
                        reader.join(timeout=2)
                    if reader.is_alive():
                        cleanup_failures.append("candidate output reader remains")
                        incomplete_streams.add(("stdout", "stderr")[index])
                # A reader that did start owns closing its pipe. Close an
                # unstarted reader's pipe only after the owned process exited.
                if proc.poll() is not None:
                    for index, pipe in enumerate((proc.stdout, proc.stderr)):
                        if index >= len(pipe_threads) or pipe_threads[index].ident is None:
                            incomplete_streams.add(("stdout", "stderr")[index])
                            try:
                                pipe.close()
                            except Exception as exc:
                                cleanup_failures.append("unstarted output pipe cleanup: " + type(exc).__name__)
                else:
                    incomplete_streams.update(("stdout", "stderr"))
                incomplete_streams.update(name for name, overflow in pipe_overflow.items() if overflow)
                stdout = b"".join(pipe_chunks["stdout"])
                stderr = b"".join(pipe_chunks["stderr"])
                report["candidate_output_bytes_captured"] = dict(pipe_sizes)
                report["candidate_output_overflow"] = dict(pipe_overflow)
                if any(pipe_overflow.values()):
                    cleanup_failures.append("candidate output exceeded bounded capture limit")
                cleanup_failures.extend("candidate output reader: " + item for item in pipe_errors)
            for entry in reversed(created_servers):
                server, thread = entry["server"], entry["thread"]
                try:
                    if thread is not None and thread.is_alive():
                        server.shutdown()
                    server.server_close()
                    if thread is not None and thread.ident is not None:
                        thread.join(timeout=2)
                    if server.socket.fileno() != -1 or (thread is not None and thread.is_alive()):
                        cleanup_failures.append("fixture socket or serving thread remains")
                except Exception as exc:
                    cleanup_failures.append("fixture cleanup: " + type(exc).__name__)
            if parent_environment is not None:
                parent_environment.stop()
            sys.path[:] = original_sys_path
            sys.dont_write_bytecode = original_bytecode_setting
            with event_lock:
                report["private_requests"] = list(private_events)
                report["upstream_requests"] = list(core_events)
            safe_stdout, leaked_stdout = redact(stdout.decode("utf-8", errors="replace"))
            safe_stderr, leaked_stderr = redact(stderr.decode("utf-8", errors="replace"))
            # A truncated tail can contain only a prefix of a secret, which
            # whole-value replacement cannot identify. Persist no raw prefix
            # from an incomplete stream, even though this run already fails.
            if "stdout" in incomplete_streams:
                safe_stdout = "[capture incomplete; original stream omitted and redacted]\n"
            if "stderr" in incomplete_streams:
                safe_stderr = "[capture incomplete; original stream omitted and redacted]\n"
            report["candidate_output_incomplete_streams"] = sorted(incomplete_streams)
            report["secret_scan_complete"] = proc is not None and not incomplete_streams
            leaked_files = []
            if temporary is not None:
                for path in Path(temporary.name).rglob("*"):
                    if not path.is_file() or path.suffix.lower() == ".exe":
                        continue
                    try:
                        raw = path.read_bytes()
                        if any(value.encode("utf-8") in raw for value in secret_values):
                            leaked_files.append(str(path.relative_to(temporary.name)))
                    except OSError:
                        cleanup_failures.append("temporary artifact scan failed")
                        report["secret_scan_complete"] = False
                try:
                    temp_path = Path(temporary.name)
                    temporary.cleanup()
                    report["temporary_root_removed"] = not temp_path.exists()
                except Exception as exc:
                    cleanup_failures.append("temporary root cleanup: " + type(exc).__name__)
            report["secret_leak_detected"] = bool(leaked_stdout or leaked_stderr or leaked_files)
            report["temporary_files_with_secret_values"] = leaked_files
            report["cleanup_failures"] = cleanup_failures
            report["pass"] = (failure is None and not cleanup_failures and not report["secret_leak_detected"]
                              and report["secret_scan_complete"] and report.get("candidate_exited", False) and report.get("temporary_root_removed", False))
            raw_report = json.dumps(report, ensure_ascii=False, indent=2)
            safe_report, report_leak = redact(raw_report)
            if report_leak:
                report["secret_leak_detected"] = True
                report["pass"] = False
                safe_report = redact(json.dumps(report, ensure_ascii=False, indent=2))[0]
            (evidence / "result.json").write_text(safe_report + "\n", encoding="utf-8", newline="\n")
            (evidence / "stdout.log").write_text(safe_stdout, encoding="utf-8", newline="\n")
            (evidence / "stderr.log").write_text(safe_stderr, encoding="utf-8", newline="\n")
            (evidence / "candidate-profile.yaml").write_text(redact(profile_text)[0], encoding="utf-8", newline="\n")
        if failure is not None:
            raise AssertionError(redact(type(failure).__name__ + ": " + str(failure))[0]) from None
        self.assertTrue(report["pass"], "native integration cleanup or secret-redaction check failed")


if __name__ == "__main__":
    unittest.main()
