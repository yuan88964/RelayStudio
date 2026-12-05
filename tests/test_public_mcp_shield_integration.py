"""Real Relay Studio HTTP authorization in disposable storage, no live accounts."""
import html
import http.client
import json
import os
import re
import secrets
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from test_public_mcp_harness import FixtureHandler, client
import McpReadOnlyShield as shield


class CoreReadFixture(FixtureHandler):
    """Only the internal fixture bypasses its synthetic token check.

    The actual ShieldHandler in front of it still enforces all public requests.
    """
    def do_POST(self):
        if "Authorization" in self.headers:
            del self.headers["Authorization"]
        self.headers["Authorization"] = "Bearer fixture-secret-access"
        super().do_POST()


class LocalRoute(client.Transport):
    def __init__(self, local, public):
        super().__init__(time.monotonic() + 20)
        self.local, self.public = local, public
        self.access_token = ""

    def request(self, method, url, **kwargs):
        if client._origin(url) != self.public:
            raise client.ProbeError("fixture_refuses_external_network")
        kwargs["headers"] = {"Host": urllib.parse.urlsplit(self.public).netloc,
                             "X-Forwarded-Proto": "https", **kwargs.get("headers", {})}
        reply = super().request(method, self.local + url[len(self.public):], **kwargs)
        if urllib.parse.urlsplit(url).path == "/oauth/token" and isinstance(reply.value, dict):
            self.access_token = reply.value.get("access_token", "")
        return reply


class ShieldAcceptanceIntegrationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="rs_real_auth_acceptance_")
        self.root = Path(self.tmp.name)
        self.data_root, self.tasks_root = self.root / "data", self.root / "tasks"
        self.data_root.mkdir()
        self.tasks_root.mkdir()
        (self.data_root / "logs").mkdir()
        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), CoreReadFixture)
        self.upstream.base = "http://127.0.0.1:" + str(self.upstream.server_address[1])
        self.upstream.version = "2025-06-18"
        self.upstream.methods = []
        self.upstream.actual_read_count = 0
        self.upstream.sse = self.upstream.paginated = self.upstream.tool_error = self.upstream.wrong_id = self.upstream.slow_sse = False
        self.upstream.fixture_file = self.root / "read-only-evidence.txt"
        self.upstream.fixture_file.write_text("real-local-read-through-guard", encoding="utf-8")
        self.owner_token = secrets.token_urlsafe(32)
        self.server = shield.ShieldServer(("127.0.0.1", 0), self.upstream.base + "/mcp",
            str(self.data_root / "logs" / "shield-activity.json"),
            tasks_root=str(self.tasks_root), data_root=str(self.data_root),
            start_guardian=False, studio_local_token=self.owner_token)
        self.base = "http://127.0.0.1:" + str(self.server.server_address[1])
        self.public = "https://acceptance.invalid"
        self.route = LocalRoute(self.base, self.public)
        self.threads = []
        for server in (self.upstream, self.server):
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            self.threads.append(thread)

    def tearDown(self):
        for server in (self.server, self.upstream):
            server.shutdown()
            server.server_close()
        for thread in self.threads:
            thread.join(timeout=2)
        self.tmp.cleanup()

    def local(self, method, path, document=None, token=True):
        transport = client.Transport(time.monotonic() + 5)
        return transport.request(method, self.base + path,
            headers={"X-Studio-Token": self.owner_token} if token else {},
            document=document)

    def consent(self, authorization_url, remaining):
        # Read the actual public waiting page. Never invoke private token helpers.
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=5)
        parsed = urllib.parse.urlsplit(authorization_url)
        try:
            conn.request("GET", parsed.path + "?" + parsed.query,
                         headers={"Host": "acceptance.invalid", "X-Forwarded-Proto": "https"})
            response = conn.getresponse()
            page = html.unescape(response.read(1024 * 1024).decode("utf-8"))
            self.assertEqual(response.status, 200, "authorization must wait for owner approval")
        finally:
            conn.close()
        match = re.search(r"/oauth/result\?[^\"'<>\s\\]+", page)
        self.assertIsNotNone(match, "waiting page must expose its one-time polling capability")
        poll_url = self.public + match.group(0)
        result = self.route.request("GET", poll_url)
        self.assertEqual(result.value.get("status"), "pending")
        pending = self.local("GET", "/studio/oauth/pending")
        self.assertEqual(pending.status, 200)
        rows = pending.value.get("requests", pending.value.get("pending", []))
        self.assertEqual(len(rows), 1)
        self.request_id = rows[0]["request_id"]
        # Simulation of a local owner's explicit decision, only for this temp server.
        denied_owner = self.local("POST", "/studio/oauth/decision", {
            "request_id": self.request_id, "decision": "allow",
            "permission": "read", "lifetime": "7d"}, token=False)
        self.assertIn(denied_owner.status, (401, 403))
        self.assertEqual(self.upstream.actual_read_count, 0)
        approved = self.local("POST", "/studio/oauth/decision", {
            "request_id": self.request_id, "decision": "allow",
            "permission": "read", "lifetime": "7d"})
        self.assertEqual(approved.status, 200)
        ready = self.route.request("GET", poll_url)
        self.assertEqual(ready.value.get("status"), "approved")
        # A public-client initiator knows client_id, PKCE and this poll capability.
        # It must never get the code without receiving the registered callback.
        for secret_field in ("redirect_uri", "code", "continue_url", "completion_token"):
            self.assertNotIn(secret_field, ready.value)
        continue_url = approved.value.get("continue_url")
        self.assertIsInstance(continue_url, str)
        self.assertEqual(client._origin(continue_url), self.base)
        public_completion = self.route.request("GET", self.public + urllib.parse.urlsplit(continue_url).path + "?" + urllib.parse.urlsplit(continue_url).query)
        self.assertIn(public_completion.status, (401, 403))
        owner_response = client.Transport(time.monotonic() + 5).request("GET", continue_url)
        self.assertEqual(owner_response.status, 303)
        callback = owner_response.headers.get("location", "")
        self.assertTrue(callback.startswith("http://127.0.0.1:9911/callback?"))
        replay = client.Transport(time.monotonic() + 5).request("GET", continue_url)
        self.assertIn(replay.status, (400, 403, 410))
        self.assertNotIn("location", replay.headers)
        # Polling after delivery remains secret-free and cannot mint a second code.
        after = self.route.request("GET", poll_url)
        if isinstance(after.value, dict):
            for secret_field in ("redirect_uri", "code", "continue_url", "completion_token"):
                self.assertNotIn(secret_field, after.value)
        return callback

    def test_real_oauth_public_guard_and_mcp_round_trip(self):
        before = self.upstream.fixture_file.read_bytes()
        probe = client.MCPAcceptance(self.public + "/mcp", transport=self.route,
                                     evidence_kind="real_shield_controlled_local_client")
        report = probe.run(redirect_uri="http://127.0.0.1:9911/callback", consent=self.consent)
        self.assertEqual(report["status"], "pass", report)
        self.assertEqual(self.upstream.actual_read_count, 1)
        self.assertEqual(self.upstream.fixture_file.read_bytes(), before)
        self.assertFalse(report["external_platform_verified"])
        # Read permission must not authorize a write just because old annotations say read-only.
        call = {"jsonrpc": "2.0", "id": 90, "method": "tools/call",
                "params": {"name": "file_edit", "arguments": {
                    "action": "add", "path": str(self.root / "must-not-exist.txt"), "content": "blocked"}}}
        denied = self.route.request("POST", self.public + "/mcp",
            document=call, headers={"Authorization": "Bearer " + self.route.access_token,
                                    "Mcp-Session-Id": probe.session,
                                    "MCP-Protocol-Version": probe.version})
        self.assertIn(denied.status, (401, 403))
        self.assertFalse((self.root / "must-not-exist.txt").exists())
        self.assertEqual(self.upstream.actual_read_count, 1)
        # The report is deliberately smaller than the returned tool data.
        rendered = json.dumps(report)
        for sensitive in (self.owner_token, self.route.access_token, self.request_id,
                          "real-local-read-through-guard"):
            self.assertNotIn(sensitive, rendered)
        evidence_path = os.environ.get("RELAY_ACCEPTANCE_EVIDENCE_PATH")
        if evidence_path:
            Path(evidence_path).write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    def test_anonymous_public_calls_and_control_plane_never_reach_core(self):
        body = {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}
        public = self.route.request("POST", self.public + "/mcp", document=body)
        self.assertEqual(public.status, 401)
        control = self.route.request("GET", self.public + "/studio/oauth/pending",
            headers={"X-Studio-Token": self.owner_token})
        self.assertIn(control.status, (401, 403))
        self.assertEqual(self.upstream.methods, [])
        # A forged private-tunnel User-Agent and unknown route do not bypass auth.
        disguised = self.route.request("POST", self.public + "/unexpected-route", document=body,
            headers={"User-Agent": "oai-tunnel-client/fixture"})
        self.assertIn(disguised.status, (401, 403, 404))
        self.assertEqual(self.upstream.methods, [])


if __name__ == "__main__":
    unittest.main()
