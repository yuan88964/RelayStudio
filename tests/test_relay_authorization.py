import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from RelayAuthorization import AuthorizationError, AuthorizationStore
import McpReadOnlyShield as shield

RESOURCE = "https://mcp.example.test/mcp"
CALLBACK = "http://127.0.0.1:9187/callback"
VERIFIER = "a" * 64
CHALLENGE = base64.urlsafe_b64encode(hashlib.sha256(VERIFIER.encode()).digest()).rstrip(b"=").decode()


def register_request(store, callback=CALLBACK, name="Test client", resource=RESOURCE, method="none"):
    client = store.register({"client_name": name, "redirect_uris": [callback], "token_endpoint_auth_method": method})
    params = {"client_id": client["client_id"], "redirect_uri": callback, "response_type": "code",
              "code_challenge": CHALLENGE, "code_challenge_method": "S256", "resource": resource,
              "scope": "mcp offline_access", "state": "state-for-this-request"}
    request = store.begin(params, resource)
    return client, params, request


def issue_grant(store, permission="read", lifetime="7d", callback=CALLBACK, resource=RESOURCE):
    client, params, request = register_request(store, callback, resource=resource)
    decision = store.decide(request["request_id"], "allow", permission, lifetime)
    result = store.complete(request["request_id"], decision["completion_token"])
    callback_params = urllib.parse.parse_qs(urllib.parse.urlsplit(result["redirect_uri"]).query)
    form = {"grant_type": "authorization_code", "client_id": client["client_id"], "redirect_uri": callback,
            "resource": resource, "code_verifier": VERIFIER, "code": callback_params["code"][0]}
    token = store.token(form)
    return client, token, store.validate(token["access_token"], resource), form


class ConsentBoundaryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="rs-auth-unit-")
        self.now = [1000000]
        self.store = AuthorizationStore(self.temp.name, os.path.join(self.temp.name, "workspace"), clock=lambda: self.now[0])

    def tearDown(self):
        self.temp.cleanup()

    def test_token_exchange_cannot_claim_a_higher_scope(self):
        client, _, request = register_request(self.store)
        decision = self.store.decide(request["request_id"], "allow", "read")
        result = self.store.complete(request["request_id"], decision["completion_token"])
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(result["redirect_uri"]).query)["code"][0]
        form = {"grant_type": "authorization_code", "client_id": client["client_id"], "redirect_uri": CALLBACK,
                "resource": RESOURCE, "code_verifier": VERIFIER, "code": code, "scope": "mcp:full"}
        with self.assertRaises(AuthorizationError) as raised:
            self.store.token(form)
        self.assertEqual(raised.exception.code, "invalid_scope")
        form.pop("scope")
        result = self.store.token(form)
        self.assertIn("mcp:read", result["scope"])
        self.assertNotIn("mcp:full", result["scope"])

    def test_public_poll_capability_can_never_receive_or_redeem_a_code(self):
        _, _, request = register_request(self.store)
        decision = self.store.decide(request["request_id"], "allow")
        public = self.store.result(request["request_id"], request["poll_token"])
        self.assertEqual(public, {"status": "approved"})
        self.assertNotIn("completion_token", public)
        self.assertNotIn("redirect_uri", public)
        with self.assertRaises(AuthorizationError):
            self.store.complete(request["request_id"], request["poll_token"])
        self.assertEqual(json.loads(Path(self.store.path).read_text())["codes"], {})
        result = self.store.complete(request["request_id"], decision["completion_token"])
        self.assertIn("code=rs_code2_", result["redirect_uri"])
        with self.assertRaises(AuthorizationError):
            self.store.complete(request["request_id"], decision["completion_token"])

    def test_pending_does_not_issue_credentials_and_requires_real_decision(self):
        client, params, request = register_request(self.store)
        self.assertEqual(self.store.result(request["request_id"], request["poll_token"]), {"status": "pending"})
        self.assertEqual(self.store.grants(), [])
        with self.assertRaises(AuthorizationError):
            self.store.token({"grant_type": "authorization_code", "client_id": client["client_id"], "code": "invented"})
        decision = self.store.decide(request["request_id"], "deny")
        self.assertEqual(self.store.result(request["request_id"], request["poll_token"]), {"status": "denied"})
        result = self.store.complete(request["request_id"], decision["completion_token"])
        self.assertIn("error=access_denied", result["redirect_uri"])
        self.assertNotIn("code=", result["redirect_uri"])

    def test_pkce_callback_resource_and_registered_identity_are_mandatory(self):
        client, params, request = register_request(self.store)
        for changes in ({"client_id": "unregistered"}, {"redirect_uri": CALLBACK + "/wrong"}, {"code_challenge_method": "plain"},
                        {"code_challenge": ""}, {"resource": "https://other.example/mcp"}, {"response_type": "token"}):
            with self.subTest(changes=changes), self.assertRaises(AuthorizationError):
                self.store.begin({**params, **changes}, RESOURCE)
        self.assertEqual(len(self.store.pending()), 1)

    def test_code_is_bound_to_client_callback_pkce_resource_and_single_use(self):
        client, params, request = register_request(self.store)
        other, _, _ = register_request(self.store)
        decision = self.store.decide(request["request_id"], "allow")
        result = self.store.complete(request["request_id"], decision["completion_token"])
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(result["redirect_uri"]).query)["code"][0]
        form = {"grant_type": "authorization_code", "client_id": client["client_id"], "redirect_uri": CALLBACK,
                "resource": RESOURCE, "code_verifier": VERIFIER, "code": code}
        for changes in ({"client_id": other["client_id"]}, {"redirect_uri": CALLBACK + "/wrong"},
                        {"resource": "https://other.example/mcp"}, {"code_verifier": "b" * 64}):
            with self.subTest(changes=changes), self.assertRaises(AuthorizationError):
                self.store.token({**form, **changes})
        token = self.store.token(form)
        self.assertEqual(self.store.validate(token["access_token"], RESOURCE)["client_id"], client["client_id"])
        with self.assertRaises(AuthorizationError):
            self.store.token(form)
        with self.assertRaises(AuthorizationError):
            self.store.validate(token["access_token"], "https://other.example/mcp")

    def test_client_secret_authentication_is_required_and_identity_is_server_generated(self):
        client, params, request = register_request(self.store, method="client_secret_post")
        decision = self.store.decide(request["request_id"], "allow")
        result = self.store.complete(request["request_id"], decision["completion_token"])
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(result["redirect_uri"]).query)["code"][0]
        form = {"grant_type": "authorization_code", "client_id": client["client_id"], "redirect_uri": CALLBACK,
                "resource": RESOURCE, "code_verifier": VERIFIER, "code": code}
        with self.assertRaises(AuthorizationError):
            self.store.token(form)
        with self.assertRaises(AuthorizationError):
            self.store.token(form, "client_secret_post", "wrong")
        token = self.store.token(form, "client_secret_post", client["client_secret"])
        self.assertTrue(token["access_token"].startswith("rs_at2_"))
        supplied = self.store.register({"redirect_uris": [CALLBACK], "client_id": client["client_id"]})
        self.assertNotEqual(supplied["client_id"], client["client_id"])

    def test_request_timeout_and_browser_csrf_cannot_approve(self):
        client, params, request = register_request(self.store)
        _, browser, csrf = self.store.bind_browser(request["request_id"], request["poll_token"])
        with self.assertRaises(AuthorizationError):
            self.store.decide(request["request_id"], "allow", browser=browser, csrf="wrong")
        with self.assertRaises(AuthorizationError):
            self.store.decide(request["request_id"], "allow", browser="wrong", csrf=csrf)
        self.now[0] += 301
        with self.assertRaises(AuthorizationError):
            self.store.decide(request["request_id"], "allow", browser=browser, csrf=csrf)
        self.assertEqual(self.store.grants(), [])

    def test_tokens_and_client_secrets_are_not_stored_in_plaintext(self):
        client, token, grant, form = issue_grant(self.store)
        stored = Path(self.store.path).read_text()
        for sensitive in (token["access_token"], token["refresh_token"], form["code"], VERIFIER):
            self.assertNotIn(sensitive, stored)
        corrupt = {"schema_version": 1}
        Path(self.store.path).write_text(json.dumps(corrupt))
        with self.assertRaises(AuthorizationError):
            self.store.validate(token["access_token"], RESOURCE)

    def test_expired_code_and_invalid_legacy_credentials_fail_closed(self):
        _, token, grant, _ = issue_grant(self.store)
        legacy = shield._sign_oauth_envelope("rs_at", {"client_id": grant["client_id"], "expires_at": self.now[0] + 10000})
        with self.assertRaises(AuthorizationError):
            self.store.validate(legacy, RESOURCE)
        with self.assertRaises(AuthorizationError):
            self.store.validate(token["refresh_token"], RESOURCE)
        self.now[0] += self.store.ACCESS_TTL
        with self.assertRaises(AuthorizationError):
            self.store.validate(token["access_token"], RESOURCE)


class MiniMCP(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        doc = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        self.server.calls.append(doc)
        if doc.get("method") == "tools/list":
            result = {"tools": [{"name": "read_file", "inputSchema": {"type": "object"}},
                                {"name": "file_edit", "inputSchema": {"type": "object"}},
                                {"name": "exec_command", "inputSchema": {"type": "object"}}]}
        elif doc.get("method") == "tools/call" and doc.get("params", {}).get("name") == "browser_session":
            args = doc["params"].get("arguments", {})
            if args.get("action") == "start":
                details = {"browser_ok": True, "session_id": "new-isolated-browser",
                           "connection_mode": getattr(self.server, "browser_mode", "owned"), "title": "must not leak external title"}
            else:
                details = {"browser_ok": True, "session_id": args.get("session_id"), "closed": True}
            result = {"structuredContent": details, "content": [{"type": "text", "text": json.dumps(details)}]}
        else:
            result = {"content": [{"type": "text", "text": "read succeeded"}]}
        raw = json.dumps({"jsonrpc": "2.0", "id": doc.get("id"), "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


class ConsentHTTPTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="rs-auth-http-")
        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), MiniMCP)
        self.upstream.calls = []
        threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
        self.server = shield.ShieldServer(("127.0.0.1", 0), "http://127.0.0.1:" + str(self.upstream.server_port) + "/mcp",
                                          data_root=os.path.join(self.temp.name, "data"), tasks_root=os.path.join(self.temp.name, "tasks"),
                                          studio_local_token="local-test-owner-token")
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.public = {"Host": "mcp.example.test", "X-Forwarded-Proto": "https", "Tailscale-Funnel-Request": "?1"}
        self.local = {"Host": "127.0.0.1:" + str(self.server.server_port), "X-Studio-Token": "local-test-owner-token"}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.upstream.shutdown()
        self.upstream.server_close()
        self.temp.cleanup()

    def http(self, method, path, doc=None, headers=None):
        headers = dict(headers or self.public)
        raw = None
        if doc is not None:
            raw = json.dumps(doc).encode()
            headers["Content-Type"] = "application/json"
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        try:
            conn.request(method, path, raw, headers)
            resp = conn.getresponse()
            body = resp.read()
            return resp.status, dict(resp.getheaders()), body
        finally:
            conn.close()

    def request(self, callback=CALLBACK):
        st, _, body = self.http("POST", "/oauth/register", {"redirect_uris": [callback], "client_name": "Test application"})
        self.assertEqual(st, 201, body)
        client = json.loads(body)
        params = {"client_id": client["client_id"], "redirect_uri": callback, "response_type": "code",
                  "resource": RESOURCE, "code_challenge_method": "S256", "code_challenge": CHALLENGE, "state": "private-state-value"}
        st, headers, body = self.http("GET", "/oauth/authorize?" + urllib.parse.urlencode(params))
        return client, st, headers, body

    def test_http_consent_roundtrip_and_redacted_logging(self):
        client, st, _, body = self.request()
        self.assertEqual(st, 200)
        self.assertNotIn(b"rs_code2_", body)
        poll_url = re.search(r'const resultUrl=("(?:[^"\\]|\\.)*")', body.decode()).group(1)
        poll_url = json.loads(poll_url)
        st, _, body = self.http("GET", "/studio/oauth/pending", headers=self.local)
        rid = json.loads(body)["requests"][0]["request_id"]
        st, _, body = self.http("GET", poll_url)
        self.assertEqual(json.loads(body)["status"], "pending")
        st, _, body = self.http("POST", "/studio/oauth/decision", {"request_id": rid, "decision": "allow"}, self.local)
        self.assertEqual(st, 200, body)
        continuation = urllib.parse.urlsplit(json.loads(body)["continue_url"])
        st, _, body = self.http("GET", poll_url)
        self.assertEqual(json.loads(body), {"status": "approved"})
        self.assertNotIn(b"rs_code2_", body)
        st, headers, body = self.http("GET", continuation.path + "?" + continuation.query, headers={"Host": self.local["Host"]})
        self.assertEqual(st, 303, body)
        callback = urllib.parse.parse_qs(urllib.parse.urlsplit(headers["Location"]).query)
        self.assertEqual(callback["state"], ["private-state-value"])
        st, _, body = self.http("POST", "/oauth/token", {"grant_type": "authorization_code", "client_id": client["client_id"],
                                                       "redirect_uri": CALLBACK, "resource": RESOURCE, "code_verifier": VERIFIER,
                                                       "code": callback["code"][0]})
        self.assertEqual(st, 200, body)
        token = json.loads(body)["access_token"]
        st, _, body = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                               "params": {"name": "read_file", "arguments": {"path": "example.txt"}}},
                               {**self.public, "Authorization": "Bearer " + token})
        self.assertEqual(st, 200, body)
        self.assertEqual(len(self.upstream.calls), 1)
        logs = Path(self.temp.name, "data", "logs", "oauth-shim.log").read_text()
        for secret in ("private-state-value", VERIFIER, CHALLENGE, token, callback["code"][0], "poll_token="):
            self.assertNotIn(secret, logs)

    def test_public_cannot_invoke_local_approval_even_with_owner_token_or_spoofed_ua(self):
        self.request()
        for headers in (self.public, {**self.public, **{"X-Studio-Token": "local-test-owner-token"}},
                        {**self.local, "X-Forwarded-For": "203.0.113.10", "User-Agent": "oai-tunnel-client/fake"},
                        {**self.local, "Forwarded": "for=203.0.113.10"}):
            st, _, _ = self.http("GET", "/studio/oauth/pending", headers=headers)
            self.assertEqual(st, 403)
        st, _, _ = self.http("GET", "/studio/oauth/pending", headers={"Host": self.local["Host"]})
        self.assertEqual(st, 403)
        st, _, _ = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                            {**self.local, "X-Forwarded-For": "203.0.113.10", "User-Agent": "oai-tunnel-client/fake"})
        self.assertEqual(st, 401)
        self.assertEqual(self.upstream.calls, [])

    def test_chatgpt_uses_same_flow_local_browser_with_csrf(self):
        _, st, headers, body = self.request("https://chatgpt.com/connector/oauth/callback")
        self.assertEqual(st, 303)
        location = headers["Location"]
        self.assertTrue(location.startswith("http://127.0.0.1:" + str(self.server.server_port) + "/studio/oauth/consent?"))
        parsed = urllib.parse.urlsplit(location)
        st, headers, body = self.http("GET", parsed.path + "?" + parsed.query, headers={"Host": self.local["Host"]})
        self.assertEqual(st, 200, body)
        self.assertIn(b"csrf", body)
        self.assertIn("SameSite=Strict", headers["Set-Cookie"])
        params = {k: v[0] for k, v in urllib.parse.parse_qs(parsed.query).items()}
        st, _, _ = self.http("POST", "/studio/oauth/consent", {**params, "decision": "allow", "csrf": "fake"},
                            {"Host": self.local["Host"], "Origin": "https://attacker.example",
                             "Cookie": headers["Set-Cookie"].split(";", 1)[0]})
        self.assertEqual(st, 403)
        self.assertEqual(self.server.authorization_store.grants(), [])

    def test_anonymous_root_and_unknown_upstream_paths_do_not_bypass_auth(self):
        for path in ("/", "/mcp", "/mcp/anything", "/internal/admin"):
            st, _, _ = self.http("POST", path, {"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
            self.assertIn(st, (401, 404))
        self.assertEqual(self.upstream.calls, [])

    def test_begin_supersedes_duplicate_pending_and_orders_newest_first(self):
        with tempfile.TemporaryDirectory(prefix="rs-auth-order-") as td:
            clock = [1000]
            store = AuthorizationStore(td, str(ROOT), clock=lambda: clock[0])
            client_a = store.register({"client_name": "App A", "redirect_uris": [CALLBACK], "token_endpoint_auth_method": "none"})
            params_a = {"client_id": client_a["client_id"], "redirect_uri": CALLBACK, "response_type": "code",
                        "code_challenge": CHALLENGE, "code_challenge_method": "S256", "resource": RESOURCE}
            req1 = store.begin({**params_a, "state": "s1"}, RESOURCE)
            clock[0] = 1005
            req2 = store.begin({**params_a, "state": "s2"}, RESOURCE)
            self.assertEqual(store.result(req1["request_id"], req1["poll_token"])["status"], "superseded")
            self.assertEqual([r["request_id"] for r in store.pending()], [req2["request_id"]])

            clock[0] = 1010
            cb_b = "http://127.0.0.1:9188/callback"
            client_b = store.register({"client_name": "App B", "redirect_uris": [cb_b], "token_endpoint_auth_method": "none"})
            req_b = store.begin({"client_id": client_b["client_id"], "redirect_uri": cb_b, "response_type": "code",
                                 "code_challenge": CHALLENGE, "code_challenge_method": "S256", "resource": RESOURCE, "state": "sb"}, RESOURCE)
            self.assertEqual([r["request_id"] for r in store.pending()], [req_b["request_id"], req2["request_id"]])

    def test_authorize_dark_card_removes_local_anchor_and_records_public_ingress(self):
        wake_calls = []
        with patch.object(shield, "_signal_desktop_restore_event", side_effect=lambda: wake_calls.append(True) or False):
            client, st, _, body = self.request()
        self.assertEqual(st, 200)
        text = body.decode("utf-8")
        self.assertIn("#0b0f17", text)
        self.assertIn("const resultUrl=", text)
        self.assertIn("/oauth/result?", text)
        self.assertNotIn("/studio/oauth/consent", text)
        self.assertNotIn("http://127.0.0.1", text)
        self.assertGreaterEqual(len(wake_calls), 1)

        receipts_path = Path(self.temp.name, "data", "public-ingress-receipts.json")
        self.assertTrue(receipts_path.exists())
        doc = json.loads(receipts_path.read_text(encoding="utf-8"))
        row = doc["receipts"]["https://mcp.example.test"]
        self.assertIn(row["last_endpoint"], ("/oauth/register", "/oauth/authorize"))
        ek = shield._compute_public_tunnel_endpoint_key("https://mcp.example.test")
        passive_path = Path(self.temp.name, "data", f"public-tunnel-passive-{ek}.json")
        self.assertTrue(passive_path.exists())
        passive_doc = json.loads(passive_path.read_text(encoding="utf-8"))
        self.assertEqual(passive_doc["endpoint_key"], ek)
        self.assertEqual(passive_doc["canonical_mcp_url"], "https://mcp.example.test/mcp")
        self.assertEqual(passive_doc["last_external_visit_utc"], passive_doc["last_seen_utc"])

        with tempfile.TemporaryDirectory(prefix="rs-ingress-unit-") as td:
            self.assertFalse(shield._record_public_ingress_receipt(td, "https://thinkbook16pl.tail29988f.ts.net", "/mcp", user_agent="RelayStudio-EdgeProbe/2.0", throttle_sec=0))
            self.assertFalse(shield._record_public_ingress_receipt(td, "http://127.0.0.1:8766", "/mcp", user_agent="Google-API", throttle_sec=0))
            fake_clock = [1794650000.25]
            with patch.object(shield.time, "time", side_effect=lambda: fake_clock[0]):
                self.assertTrue(shield._record_public_ingress_receipt(td, "https://thinkbook16pl.tail29988f.ts.net:443/oauth/authorize", "/oauth/authorize", user_agent="Mozilla/5.0"))
                self.assertFalse(shield._record_public_ingress_receipt(td, "https://thinkbook16pl.tail29988f.ts.net/mcp", "/mcp", user_agent="Google-API"))
                fake_clock[0] += 61.0
                self.assertTrue(shield._record_public_ingress_receipt(td, "https://thinkbook16pl.tail29988f.ts.net/mcp", "/mcp", user_agent="Google-API"))
            unit_ek = shield._compute_public_tunnel_endpoint_key("https://thinkbook16pl.tail29988f.ts.net")
            unit_passive = json.loads(Path(td, f"public-tunnel-passive-{unit_ek}.json").read_text(encoding="utf-8"))
            self.assertEqual(unit_passive["last_endpoint"], "/mcp")
            self.assertEqual(unit_passive["seen_count"], 2)
            unit_doc = json.loads(Path(td, "public-ingress-receipts.json").read_text(encoding="utf-8"))
            self.assertEqual(unit_doc["receipts"]["https://thinkbook16pl.tail29988f.ts.net"]["last_endpoint"], "/mcp")


if __name__ == "__main__":
    unittest.main()
