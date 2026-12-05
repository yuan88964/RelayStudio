"""Separate, default-off private MCP transport: disposable HTTP fixtures only.

No real accounts, tunnel client, browser, local coding agent or production service
are started. Public OAuth behavior is checked separately from loopback convenience.
"""
import contextlib
import http.client
import io
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import McpReadOnlyShield as shield
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HEADER = "X-Relay-Private-Transport"


class MiniCore(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        return

    def respond(self):
        size = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(size) if size else b""
        self.server.requests.append({
            "method": self.command, "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body,
        })
        document = json.loads(body) if body else {}
        if document.get("method") == "tools/list":
            result = {"tools": [
                {"name": "read_file", "description": "fixture", "inputSchema": {"type": "object"}},
                {"name": "file_edit", "description": "fixture", "inputSchema": {"type": "object"}},
            ]}
        else:
            result = {"content": [{"type": "text", "text": "disposable core response"}]}
        payload = json.dumps({"jsonrpc": "2.0", "id": document.get("id", 1), "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    do_GET = respond
    do_POST = respond
    do_DELETE = respond


class PrivateTransportTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="relay-private-transport-")
        self.root = Path(self.tmp.name)
        self.data = self.root / "data"
        self.tasks = self.root / "tasks"
        self.workspace = self.root / "workspace"
        for path in (self.data / "logs", self.tasks, self.workspace):
            path.mkdir(parents=True, exist_ok=True)
        self.environment = mock.patch.dict(os.environ, {
            "RELAYCORE_DEFAULT_DIR": str(self.workspace),
            "RELAYSTUDIO_WORKSPACE_ROOTS": str(self.workspace),
        })
        self.environment.start()
        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), MiniCore)
        self.upstream.requests = []
        self.public = shield.ShieldServer(
            ("127.0.0.1", 0),
            "http://127.0.0.1:" + str(self.upstream.server_port) + "/mcp",
            activity_path=str(self.data / "logs" / "activity.json"),
            data_root=str(self.data), tasks_root=str(self.tasks), start_guardian=False,
            studio_local_token="test-owner-token",
        )
        self.token = shield.create_private_transport_token()
        self.private = shield.PrivateShieldServer(("127.0.0.1", 0), self.public, self.token)
        self.threads = []
        for server in (self.upstream, self.public, self.private):
            thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
            thread.start()
            self.threads.append(thread)

    def tearDown(self):
        for server in (self.private, self.public, self.upstream):
            with contextlib.suppress(Exception):
                server.shutdown()
            with contextlib.suppress(Exception):
                server.server_close()
        for thread in self.threads:
            thread.join(timeout=2)
        self.environment.stop()
        self.tmp.cleanup()

    def request(self, method="POST", target="/mcp", *, credential=True, public=False,
                headers=None, document=None):
        port = self.public.server_port if public else self.private.server_port
        outgoing = dict(headers or {})
        if credential is True:
            outgoing[HEADER] = self.token
        elif isinstance(credential, str):
            outgoing[HEADER] = credential
        body = None
        if method == "POST":
            body = json.dumps(document or {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}).encode()
            outgoing["Content-Type"] = "application/json"
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            connection.request(method, target, body=body, headers=outgoing)
            response = connection.getresponse()
            result = (response.status, dict(response.getheaders()), response.read())
            self.assertFalse(self.token.encode() in result[2], "transport token appeared in response")
            return result
        finally:
            connection.close()

    def raw(self, method="POST", target="/mcp", *, extra=(), body=b""):
        lines = [f"{method} {target} HTTP/1.1", f"Host: 127.0.0.1:{self.private.server_port}", "Connection: close"]
        lines.extend(extra)
        if body and not any(line.lower().startswith(("content-length:", "transfer-encoding:")) for line in extra):
            lines.append("Content-Length: " + str(len(body)))
        packet = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii") + body
        with socket.create_connection(("127.0.0.1", self.private.server_port), timeout=3) as connection:
            connection.sendall(packet)
            response = http.client.HTTPResponse(connection)
            response.begin()
            result = response.status, dict(response.getheaders()), response.read()
            self.assertFalse(self.token.encode() in result[2], "transport token appeared in raw response")
            return result

    def startup_args(self, private_port=0):
        base = self.root / "startup"
        return [
            "--listen-port", "0", "--upstream", self.public.upstream_url,
            "--data-root", str(base / "data"), "--tasks-root", str(base / "tasks"),
            "--activity-file", str(base / "data" / "logs" / "activity.json"),
            "--private-listen-port", str(private_port),
            "--private-token-env", "RELAYSTUDIO_PRIVATE_MCP_TOKEN_TEST",
        ]

    def test_default_disabled_and_explicit_environment_loading(self):
        args = shield._parse_shield_arguments([])
        self.assertEqual(args.private_listen_port, 0)
        self.assertEqual(args.listen_port, 8766)
        self.assertEqual(args.private_token_env, "RELAYSTUDIO_PRIVATE_MCP_TOKEN")
        environment = {args.private_token_env: self.token}
        self.assertEqual(shield._load_private_transport_token(args, environment), "")
        self.assertTrue(args.private_token_env not in environment, "private token was retained in environment")
        args = shield._parse_shield_arguments(self.startup_args(19001))
        environment = {args.private_token_env: self.token}
        loaded = shield._load_private_transport_token(args, environment)
        self.assertTrue(loaded == self.token, "environment credential did not load")
        self.assertTrue(args.private_token_env not in environment, "private token was retained in environment")
        self.assertFalse(self.token in " ".join(self.startup_args(19001)), "secret was placed in argv")
        for value in ("", "password", "rs_at_example", self.token + " "):
            with self.subTest(case="invalid_token_shape"), self.assertRaises(ValueError) as caught:
                shield._private_transport_digest(value)
            self.assertFalse(self.token in str(caught.exception), "validation error leaked token")
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            shield._parse_shield_arguments(["--private-listen-port", "-1"])

    def test_loopback_binding_and_single_shared_context(self):
        self.assertIs(self.private.authorization_store, self.public.authorization_store)
        self.assertIsNone(self.private._guardian_thread)
        self.assertIsNone(self.public._guardian_thread)
        for name in ("data_root", "tasks_root", "activity_path", "web_bridge_path"):
            self.assertEqual(getattr(self.private, name), getattr(self.public, name))
        for address in (("0.0.0.0", 0), ("localhost", 0), ("::1", 0), ("127.0.0.1", -1), ("127.0.0.1", "0")):
            with self.subTest(address=address), self.assertRaises(ValueError):
                shield.PrivateShieldServer(address, self.public, self.token)
        with mock.patch.object(shield, "AuthorizationStore", side_effect=AssertionError("second authorization store")):
            sibling = shield.PrivateShieldServer(("127.0.0.1", 0), self.public, shield.create_private_transport_token())
            try:
                self.assertIs(sibling.authorization_store, self.public.authorization_store)
            finally:
                sibling.server_close()

    def test_missing_wrong_duplicate_and_folded_credentials_fail_closed(self):
        for value in (False, "invalid", shield.create_private_transport_token()):
            with self.subTest(kind="absent_or_wrong"):
                status, headers, _ = self.request(credential=value)
                self.assertEqual(status, 401)
                self.assertEqual(headers.get("Connection"), "close")
        for extra in (
            [f"{HEADER}: {self.token}", f"{HEADER.lower()}: {self.token}"],
            [f"{HEADER}: {self.token}, {self.token}"],
            [f"{HEADER}: {self.token}\r\n continued"],
        ):
            with self.subTest(kind="ambiguous_header"):
                status, headers, _ = self.raw(extra=extra)
                self.assertEqual(status, 401)
                self.assertEqual(headers.get("Connection"), "close")
        self.assertEqual(len(self.upstream.requests), 0)

    def test_valid_proxy_metadata_and_supported_methods(self):
        metadata = {"Host": "private-fixture.invalid", "X-Forwarded-For": "198.51.100.10",
                    "X-Forwarded-Proto": "https", "CF-Connecting-IP": "198.51.100.10",
                    "Origin": "https://chatgpt.com", "User-Agent": "arbitrary-fixture-client"}
        for target in ("/mcp", "/"):
            for method in ("POST", "GET", "HEAD", "DELETE", "OPTIONS"):
                with self.subTest(method=method, target=target):
                    status, headers, _ = self.request(method, target, headers=metadata)
                    self.assertEqual(status, 204 if method == "OPTIONS" else 200)
                    self.assertNotIn("Access-Control-Allow-Origin", headers)
        self.assertEqual(len(self.upstream.requests), 6)
        self.assertTrue(all(row["path"] == "/mcp" for row in self.upstream.requests))

    def test_exact_targets_block_management_oauth_and_aliases(self):
        paths = ("/studio/action", "/studio/oauth/decision", "/oauth/authorize", "/oauth/register",
                 "/oauth/token", "/.well-known/oauth-authorization-server", "/shieldz", "/mcp/",
                 "//mcp", "///mcp", "/%6dcp", "/mcp?x=1", "/mcp#fragment", "/mcp/../studio/action",
                 "http://127.0.0.1/mcp")
        with mock.patch.object(shield, "handle_studio_action", side_effect=AssertionError("control plane called")):
            for path in paths:
                with self.subTest(path=path):
                    status, headers, _ = self.raw(target=path, extra=[f"{HEADER}: {self.token}"])
                    self.assertEqual(status, 404)
                    self.assertEqual(headers.get("Connection"), "close")
        for method in ("PUT", "PATCH", "TRACE"):
            with self.subTest(method=method):
                self.assertEqual(self.raw(method, extra=[f"{HEADER}: {self.token}"])[0], 405)
                self.assertEqual(self.raw(method)[0], 401)
        self.assertEqual(len(self.upstream.requests), 0)

    def test_duplicate_host_and_ambiguous_framing_are_rejected(self):
        cases = (
            ("POST", ["Host: extra.invalid"]),
            ("POST", ["Content-Length: 0", "Content-Length: 0"]),
            ("POST", ["Content-Length: 0", "Transfer-Encoding: chunked"]),
            ("POST", ["Transfer-Encoding: gzip"]),
            ("POST", ["Content-Length: 0,0"]),
            ("HEAD", ["Content-Length: 1"]),
            ("OPTIONS", ["Transfer-Encoding: chunked"]),
        )
        for method, headers in cases:
            with self.subTest(method=method, headers=headers):
                status, response_headers, _ = self.raw(method, extra=[f"{HEADER}: {self.token}", *headers])
                self.assertEqual(status, 400)
                self.assertEqual(response_headers.get("Connection"), "close")
        self.assertEqual(len(self.upstream.requests), 0)

    def test_keepalive_authentication_is_rechecked(self):
        for second in (None, shield.create_private_transport_token()):
            with self.subTest(second="absent" if second is None else "wrong"):
                connection = http.client.HTTPConnection("127.0.0.1", self.private.server_port, timeout=3)
                try:
                    connection.request("GET", "/mcp", headers={HEADER: self.token})
                    first = connection.getresponse()
                    self.assertEqual(first.status, 200)
                    first.read()
                    sock = connection.sock
                    self.assertIsNotNone(sock)
                    connection.request("GET", "/mcp", headers={HEADER: second} if second else {})
                    self.assertIs(connection.sock, sock)
                    response = connection.getresponse()
                    self.assertEqual(response.status, 401)
                    self.assertEqual(response.getheader("Connection"), "close")
                    response.read()
                finally:
                    connection.close()
        self.assertEqual(len(self.upstream.requests), 2)

    def test_expect_continue_is_authenticated_before_interim_response(self):
        for target, credential, expected in (("/mcp", None, b"401"), ("/studio/action", self.token, b"404")):
            with self.subTest(target=target):
                with socket.create_connection(("127.0.0.1", self.private.server_port), timeout=3) as connection:
                    headers = [f"POST {target} HTTP/1.1", f"Host: 127.0.0.1:{self.private.server_port}",
                               "Expect: 100-continue", "Content-Length: 2"]
                    if credential:
                        headers.append(f"{HEADER}: {credential}")
                    connection.sendall(("\r\n".join(headers) + "\r\n\r\n").encode())
                    first = connection.recv(4096)
                    self.assertTrue(first.startswith(b"HTTP/1.1 " + expected), "authorization did not precede 100 Continue")
                    self.assertFalse(b"100 Continue" in first)
        body = b'{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
        with socket.create_connection(("127.0.0.1", self.private.server_port), timeout=3) as connection:
            head = (f"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{self.private.server_port}\r\n"
                    f"{HEADER}: {self.token}\r\nExpect: 100-continue\r\nContent-Length: {len(body)}\r\n\r\n")
            connection.sendall(head.encode())
            interim = b""
            while b"\r\n\r\n" not in interim:
                interim += connection.recv(4096)
            self.assertTrue(interim.startswith(b"HTTP/1.1 100 Continue"))
            connection.sendall(body)
            response = http.client.HTTPResponse(connection)
            response.begin()
            self.assertEqual(response.status, 200)
            response.read()
        self.assertEqual(len(self.upstream.requests), 1)

    def test_secret_never_reaches_upstream_response_or_activity(self):
        status, _, _ = self.request(headers={"Authorization": "Bearer fixture-upstream-auth"},
            document={"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                      "params": {"name": "read_file", "arguments": {"path": "fixture.txt"}}})
        self.assertEqual(status, 200)
        received = self.upstream.requests[-1]["headers"]
        self.assertNotIn(HEADER.lower(), received)
        self.assertEqual(received.get("authorization"), "Bearer fixture-upstream-auth")
        # Existing plain loopback convenience remains the same, with or without this reserved header.
        self.assertEqual(self.request(public=True, credential=False)[0], 200)
        self.assertEqual(self.request(public=True)[0], 200)
        self.assertNotIn(HEADER.lower(), self.upstream.requests[-1]["headers"])
        for path in self.root.rglob("*"):
            if path.is_file():
                self.assertFalse(self.token.encode() in path.read_bytes(), "transport secret was persisted")

    def test_private_credential_and_spoofed_ua_never_replace_public_oauth(self):
        public_metadata = {"Host": "public-fixture.invalid", "X-Forwarded-Proto": "https",
                           "X-Forwarded-For": "198.51.100.10", "User-Agent": "oai-tunnel-client/fixture"}
        for path in ("/mcp", "/"):
            for authorization in (None, "Bearer " + self.token, "Bearer rs_at_invalid_legacy"):
                headers = dict(public_metadata)
                if authorization:
                    headers["Authorization"] = authorization
                with self.subTest(path=path, authorization="present" if authorization else "absent"):
                    self.assertEqual(self.request(target=path, public=True, headers=headers)[0], 401)
        self.assertEqual(len(self.upstream.requests), 0)

    def test_private_shutdown_revokes_existing_connection_without_stopping_public(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.private.server_port, timeout=3)
        try:
            connection.request("GET", "/mcp", headers={HEADER: self.token})
            response = connection.getresponse()
            self.assertEqual(response.status, 200)
            response.read()
            sock = connection.sock
            self.private.shutdown()
            self.private.server_close()
            connection.request("GET", "/mcp", headers={HEADER: self.token})
            self.assertIs(connection.sock, sock)
            response = connection.getresponse()
            self.assertEqual(response.status, 401)
            response.read()
            self.assertEqual(self.request(public=True, credential=False)[0], 200)
        finally:
            connection.close()

    def test_owner_shutdown_invalidates_private_credential(self):
        self.public.shutdown()
        self.assertEqual(self.request()[0], 401)
        self.assertEqual(len(self.upstream.requests), 0)

    def test_private_bind_failure_closes_new_public_socket_before_guardian(self):
        created = []
        original_init = shield.ShieldServer.__init__

        def capture(instance, *args, **kwargs):
            original_init(instance, *args, **kwargs)
            created.append(instance)

        with socket.socket() as occupied:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                occupied.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            occupied.bind(("127.0.0.1", 0))
            occupied.listen(1)
            with mock.patch.dict(os.environ, {"RELAYSTUDIO_PRIVATE_MCP_TOKEN_TEST": self.token}), \
                    mock.patch.object(shield.ShieldServer, "__init__", new=capture), \
                    mock.patch.object(shield.ShieldServer, "start_guardian") as guardian:
                with self.assertRaises(OSError):
                    shield.main(self.startup_args(occupied.getsockname()[1]))
                guardian.assert_not_called()
            self.assertEqual(len(created), 1)
            self.assertEqual(created[0].socket.fileno(), -1)
            self.assertTrue(occupied.fileno() >= 0)
            self.assertFalse(shield._HOST_SIDE_EFFECTS_ENABLED)
            self.assertFalse(shield._ASYNC_COLD_START_ON_ENQUEUE)

    def test_default_main_creates_no_private_listener(self):
        with mock.patch.object(shield, "PrivateShieldServer", side_effect=AssertionError("private listener activated")), \
                mock.patch.object(shield.ShieldServer, "start_guardian") as guardian, \
                mock.patch.object(shield.ShieldServer, "serve_forever"):
            shield.main(self.startup_args())
            guardian.assert_called_once()
        self.assertFalse(shield._HOST_SIDE_EFFECTS_ENABLED)
        self.assertFalse(shield._ASYNC_COLD_START_ON_ENQUEUE)

    def test_private_thread_start_failure_still_closes_both_new_sockets(self):
        created_public, created_private = [], []
        original_init, original_private = shield.ShieldServer.__init__, shield.PrivateShieldServer

        def capture_public(instance, *args, **kwargs):
            original_init(instance, *args, **kwargs)
            created_public.append(instance)

        def capture_private(address, public, token):
            instance = original_private(("127.0.0.1", 0), public, token)
            created_private.append(instance)
            return instance

        with mock.patch.dict(os.environ, {"RELAYSTUDIO_PRIVATE_MCP_TOKEN_TEST": self.token}), \
                mock.patch.object(shield.ShieldServer, "__init__", new=capture_public), \
                mock.patch.object(shield.ShieldServer, "start_guardian"), \
                mock.patch.object(shield, "PrivateShieldServer", side_effect=capture_private), \
                mock.patch.object(shield.threading, "Thread") as thread:
            thread.return_value.start.side_effect = RuntimeError("fixture_thread_start_failure")
            with self.assertRaisesRegex(RuntimeError, "fixture_thread_start_failure"):
                shield.main(self.startup_args(19001))
            thread.return_value.join.assert_not_called()
        self.assertEqual(len(created_public), 1)
        self.assertEqual(len(created_private), 1)
        self.assertEqual(created_public[0].socket.fileno(), -1)
        self.assertEqual(created_private[0].socket.fileno(), -1)
        self.assertFalse(created_private[0].accepts_transport_token(self.token))
        self.assertFalse(shield._HOST_SIDE_EFFECTS_ENABLED)

    def test_public_bind_failure_preserves_oserror_and_closes_its_socket(self):
        created = []
        original_bind = shield.ShieldServer.server_bind

        def capture(instance):
            created.append(instance)
            return original_bind(instance)

        with socket.socket() as occupied:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                occupied.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            occupied.bind(("127.0.0.1", 0))
            occupied.listen(1)
            args = self.startup_args() + ["--listen-port", str(occupied.getsockname()[1])]
            try:
                with mock.patch.object(shield.ShieldServer, "server_bind", new=capture), \
                        mock.patch.object(shield.ShieldServer, "start_guardian") as guardian:
                    with self.assertRaises(OSError):
                        shield.main(args)
                    guardian.assert_not_called()
                self.assertEqual(len(created), 1)
                self.assertEqual(created[0].socket.fileno(), -1)
                self.assertTrue(occupied.fileno() >= 0)
            finally:
                for server in created:
                    server.socket.close()  # Only this failed constructor's own socket.
        self.assertEqual(self.request(public=True, credential=False)[0], 200)

    def test_authorization_store_failure_closes_new_public_socket(self):
        created = []
        original_bind = shield.ShieldServer.server_bind

        def capture(instance):
            result = original_bind(instance)
            created.append(instance)
            return result

        try:
            with mock.patch.object(shield.ShieldServer, "server_bind", new=capture), \
                    mock.patch.object(shield, "AuthorizationStore", side_effect=RuntimeError("fixture_store_failure")), \
                    mock.patch.object(shield.ShieldServer, "start_guardian") as guardian:
                with self.assertRaisesRegex(RuntimeError, "fixture_store_failure"):
                    shield.main(self.startup_args())
                guardian.assert_not_called()
            self.assertEqual(len(created), 1)
            self.assertEqual(created[0].socket.fileno(), -1)
        finally:
            for server in created:
                server.socket.close()  # Keep the deliberate pre-fix failure isolated too.
        self.assertEqual(self.request(public=True, credential=False)[0], 200)

    def test_disabled_secret_is_removed_without_touching_system_environment(self):
        args = shield._parse_shield_arguments([])
        environment = {args.private_token_env: "invalid-shape-is-not-used-while-disabled",
                       "PATH": "fixture-path", "HOME": "fixture-home", "CODEX_HOME": "fixture-codex"}
        self.assertEqual(shield._load_private_transport_token(args, environment), "")
        self.assertEqual(environment, {"PATH": "fixture-path", "HOME": "fixture-home", "CODEX_HOME": "fixture-codex"})
        for name in ("PATH", "HOME", "CODEX_HOME", "SYSTEMROOT", "CONTROL_PLANE_API_KEY", "RELAY_AUTHORIZATION",
                     "RELAYSTUDIO_PRIVATE_MCP_TOKEN_OTHER", "RELAYSTUDIO_PRIVATE_MCP_TOKENX"):
            if name == "RELAYSTUDIO_PRIVATE_MCP_TOKEN_OTHER":
                # A distinct name within the reserved namespace is allowed.
                accepted = shield._parse_shield_arguments(["--private-token-env", name])
                state = {name: self.token, "PATH": "fixture-path"}
                self.assertEqual(shield._load_private_transport_token(accepted, state), "")
                self.assertEqual(state, {"PATH": "fixture-path"})
                continue
            with self.subTest(name=name):
                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                    shield._parse_shield_arguments(["--private-token-env", name])
                args.private_token_env = name
                state = {name: self.token, "PATH": "fixture-path", "HOME": "fixture-home"}
                before = dict(state)
                with self.assertRaises(ValueError):
                    shield._load_private_transport_token(args, state)
                self.assertTrue(state == before, "an unrelated environment variable was modified")


if __name__ == "__main__":
    unittest.main()
