"""Network fixtures for the independent acceptance client, with no live settings."""
import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("public_mcp_acceptance", ROOT / "scripts" / "test_public_mcp.py")
client = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = client
spec.loader.exec_module(client)


class FixtureHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=None, **headers):
        raw = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def do_HEAD(self):
        self.reply(401)

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path.startswith("/.well-known/oauth-protected-resource"):
            self.reply(200, {"resource": self.server.base + "/mcp",
                "authorization_servers": [self.server.base]})
        elif path == "/.well-known/oauth-authorization-server":
            self.reply(200, {"issuer": self.server.base,
                "authorization_endpoint": self.server.base + "/oauth/authorize",
                "registration_endpoint": self.server.base + "/oauth/register",
                "token_endpoint": self.server.base + "/oauth/token",
                "response_types_supported": ["code"],
                "code_challenge_methods_supported": ["S256"] if self.server.pkce else []})
        elif path == "/oauth/authorize":
            self.server.authorization = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            self.reply(200, {"status": "pending"})
        else:
            self.reply(404)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        path = urllib.parse.urlsplit(self.path).path
        if path == "/oauth/register":
            self.server.registration = json.loads(raw)
            self.reply(201, {"client_id": "fixture-client", "token_endpoint_auth_method": "none"})
            return
        if path == "/oauth/token":
            form = urllib.parse.parse_qs(raw.decode())
            self.server.token_form = form
            auth = self.server.authorization
            challenge = client.base64.urlsafe_b64encode(hashlib.sha256(form["code_verifier"][0].encode()).digest()).rstrip(b"=").decode()
            if not self.server.owner_approved or challenge != auth["code_challenge"][0] or form["resource"][0] != self.server.base + "/mcp":
                self.reply(400, {"error": "invalid_grant"})
                return
            self.reply(200, {"access_token": "fixture-secret-access",
                            "token_type": "Bearer", "expires_in": 300})
            return
        if path != "/mcp":
            self.reply(404)
            return
        if self.headers.get("Authorization") != "Bearer fixture-secret-access":
            self.reply(401)
            return
        message = json.loads(raw)
        method = message.get("method")
        self.server.methods.append(method)
        if method == "notifications/initialized":
            self.reply(202)
            return
        if method != "initialize" and (
                self.headers.get("Mcp-Session-Id") != "fixture-session"
                or self.headers.get("MCP-Protocol-Version") != self.server.version):
            self.reply(400, {"error": "bad_session_or_version"})
            return
        if method == "initialize":
            result = {"protocolVersion": self.server.version, "serverInfo": {"name": "fixture", "version": "1"},
                      "capabilities": {"tools": {}}}
        elif method == "tools/list":
            if self.server.paginated and not message.get("params", {}).get("cursor"):
                result = {"tools": [], "nextCursor": "next"}
            else:
                result = {"tools": [{"name": "relaycore_context",
                    "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": True}}]}
        elif method == "tools/call":
            self.server.actual_read_count += 1
            result = {"content": [{"type": "text", "text": self.server.fixture_file.read_text()}],
                      "isError": self.server.tool_error}
        else:
            self.reply(400)
            return
        envelope = {"jsonrpc": "2.0", "id": message["id"] + (1 if self.server.wrong_id else 0), "result": result}
        if self.server.slow_sse:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            for _ in range(30):
                try:
                    self.wfile.write(b": heartbeat\n\n")
                    self.wfile.flush()
                except OSError:
                    break
                time.sleep(0.02)
            return
        if self.server.sse:
            notification = {"jsonrpc": "2.0", "method": "notifications/message", "params": {"data": "ignored"}}
            body = b": ping\n\n" + b"data: " + json.dumps(notification).encode() + b"\n\n"
            body += b"event: message\ndata: " + json.dumps(envelope).encode() + b"\n\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Mcp-Session-Id", "fixture-session")
            self.end_headers()
            self.wfile.write(body)
        else:
            self.reply(200, envelope, Mcp_Session_Id="fixture-session")


class PublicMCPAcceptanceTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="rs_acceptance_")
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
        self.server.base = "http://127.0.0.1:" + str(self.server.server_address[1])
        self.server.version = "2025-06-18"
        self.server.pkce = True
        self.server.owner_approved = False
        self.server.methods = []
        self.server.actual_read_count = 0
        self.server.sse = self.server.paginated = self.server.tool_error = self.server.wrong_id = False
        self.server.slow_sse = False
        self.server.fixture_file = Path(self.temp.name) / "read-only-marker.txt"
        self.server.fixture_file.write_text("fixture-read-result", encoding="utf-8")
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        self.temp.cleanup()

    def make_probe(self, **kwargs):
        return client.MCPAcceptance(self.server.base + "/mcp", timeout=8,
                                    evidence_kind="controlled_local_fixture", **kwargs)

    def consent(self, url, remaining):
        transport = client.Transport(time.monotonic() + remaining)
        pending = transport.request("GET", url)
        self.assertEqual(pending.value["status"], "pending")
        self.assertEqual(self.server.actual_read_count, 0)
        self.server.owner_approved = True  # simulated human, confined to this disposable server
        q = self.server.authorization
        self.assertEqual(q["code_challenge_method"], ["S256"])
        return q["redirect_uri"][0] + "?" + urllib.parse.urlencode({
            "code": "fixture-one-time-code", "state": q["state"][0]})

    def test_full_oauth_negotiation_and_real_read_with_redacted_report(self):
        before = self.server.fixture_file.read_bytes()
        report = self.make_probe().run(redirect_uri="http://127.0.0.1:9911/callback", consent=self.consent)
        self.assertEqual(report["status"], "pass", report)
        self.assertTrue(all(x["status"] == "pass" for x in report["stages"].values()))
        self.assertFalse(report["external_platform_verified"])
        self.assertEqual(self.server.actual_read_count, 1)
        self.assertEqual(self.server.fixture_file.read_bytes(), before)
        self.assertEqual(report["stages"]["initialize"]["protocol_version"], "2025-06-18")
        self.assertEqual(self.server.methods, ["initialize", "notifications/initialized", "tools/list", "tools/call"])
        serialized = json.dumps(report)
        for secret in ("fixture-secret-access", "fixture-one-time-code", "fixture-read-result",
                       self.server.authorization["state"][0], self.server.token_form["code_verifier"][0]):
            self.assertNotIn(secret, serialized)

    def test_discovery_only_never_creates_or_approves_a_grant(self):
        report = self.make_probe().run()
        self.assertEqual(report["status"], "not_run")
        self.assertEqual(report["stages"]["identity_discovery"]["status"], "pass")
        self.assertFalse(hasattr(self.server, "registration"))
        self.assertFalse(self.server.owner_approved)
        self.assertEqual(self.server.methods, [])

    def test_json_and_sse_with_pagination(self):
        self.server.sse = self.server.paginated = True
        report = self.make_probe().run(bearer="fixture-secret-access")
        self.assertEqual(report["status"], "pass", report)
        self.assertEqual(self.server.methods.count("tools/list"), 2)
        self.assertEqual(report["stages"]["owner_consent"]["status"], "not_run")

    def test_bad_state_does_not_exchange_or_call_tools(self):
        def tamper(url, remaining):
            return self.consent(url, remaining).replace("state=", "wrong_state=")
        report = self.make_probe().run(redirect_uri="http://127.0.0.1:9911/callback", consent=tamper)
        self.assertEqual(report["stages"]["callback"]["error"], "callback_state_mismatch")
        self.assertFalse(hasattr(self.server, "token_form"))
        self.assertEqual(self.server.actual_read_count, 0)

    def test_server_can_negotiate_only_supported_protocol(self):
        self.server.version = "2099-01-01"
        report = self.make_probe().run(bearer="fixture-secret-access")
        self.assertEqual(report["stages"]["initialize"]["error"], "no_supported_protocol_version")
        self.assertEqual(self.server.actual_read_count, 0)

    def test_missing_pkce_and_tool_error_are_distinct_stages(self):
        self.server.pkce = False
        report = self.make_probe().run(bearer="fixture-secret-access")
        self.assertEqual(report["stages"]["identity_discovery"]["error"], "pkce_s256_not_advertised")
        self.server.pkce = True
        self.server.tool_error = True
        report = self.make_probe().run(bearer="fixture-secret-access")
        self.assertEqual(report["stages"]["read_only_call"]["error"], "read_only_tool_failed")

    def test_wrong_rpc_id_is_not_accepted(self):
        self.server.wrong_id = True
        report = self.make_probe().run(bearer="fixture-secret-access")
        self.assertEqual(report["stages"]["initialize"]["error"], "mcp_invalid_envelope")
        self.assertEqual(self.server.actual_read_count, 0)

    def test_refuses_write_tool_even_if_server_claims_read_only(self):
        with self.assertRaises(client.ProbeError):
            self.make_probe(read_tool="exec_command")
        with self.assertRaises(client.ProbeError):
            client.MCPAcceptance("http://public.example/mcp")

    def test_sse_heartbeats_and_connection_close_cannot_extend_total_deadline(self):
        self.server.slow_sse = True
        probe = client.MCPAcceptance(self.server.base + "/mcp", timeout=0.18)
        started = time.monotonic()
        report = probe.run(bearer="fixture-secret-access")
        self.assertEqual(report["status"], "fail")
        self.assertIn(report["stages"]["initialize"]["error"], ("deadline_exceeded", "request_timeout"))
        self.assertLess(time.monotonic() - started, 0.7)

    def test_deadline_and_error_report_do_not_leak_details(self):
        transport = client.Transport(time.monotonic() - 1)
        report = self.make_probe(transport=transport).run()
        self.assertEqual(report["stages"]["endpoint"]["error"], "deadline_exceeded")


if __name__ == "__main__":
    unittest.main()
