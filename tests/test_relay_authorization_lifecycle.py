import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import urllib.parse
from unittest.mock import patch

from RelayAuthorization import AuthorizationError, AuthorizationStore
from test_relay_authorization import CALLBACK, CHALLENGE, RESOURCE, VERIFIER, issue_grant, register_request


class AuthorizationLifetimeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="rs-auth-lifetime-")
        self.now = [2000000]
        self.data = os.path.join(self.temp.name, "data")
        self.workspace = os.path.join(self.temp.name, "workspace")
        os.makedirs(self.workspace)
        self.store = AuthorizationStore(self.data, self.workspace, clock=lambda: self.now[0])

    def tearDown(self):
        self.temp.cleanup()

    def refresh(self, client, token, **extra):
        return self.store.token({"grant_type": "refresh_token", "client_id": client["client_id"],
                                 "refresh_token": token["refresh_token"], "resource": RESOURCE, **extra})

    def test_all_five_lifetimes_and_default_seven_days(self):
        for lifetime, seconds in (("1h", 3600), ("24h", 86400), ("7d", 604800), ("connection", None), ("long_term", None)):
            with self.subTest(lifetime=lifetime):
                client, token, grant, _ = issue_grant(self.store, lifetime=lifetime)
                self.assertEqual(grant["expires_at"], self.now[0] + seconds if seconds else None)
                self.assertEqual(grant["lifetime"], lifetime)
        _, _, default, _ = issue_grant(self.store)
        self.assertEqual(default["lifetime"], "7d")

    def test_refresh_preserves_token_and_never_exceeds_original_expiry(self):
        client, token, grant, _ = issue_grant(self.store, permission="daily", lifetime="1h")
        self.now[0] += 3599
        refreshed = self.refresh(client, token)
        self.assertEqual(refreshed["expires_in"], 1)
        self.assertEqual(refreshed["refresh_token"], token["refresh_token"])
        self.assertEqual(self.store.validate(refreshed["access_token"], RESOURCE)["permission"], "daily")
        self.now[0] += 1
        with self.assertRaises(AuthorizationError):
            self.store.validate(refreshed["access_token"], RESOURCE)
        with self.assertRaises(AuthorizationError):
            self.refresh(client, token)

    def test_connection_and_long_term_survive_silence_and_restart(self):
        for lifetime in ("connection", "long_term"):
            client, token, grant, _ = issue_grant(self.store, lifetime=lifetime)
            self.now[0] += 365 * 86400
            self.store = AuthorizationStore(self.data, self.workspace, clock=lambda: self.now[0])
            refreshed = self.refresh(client, token)
            self.assertEqual(self.store.validate(refreshed["access_token"], RESOURCE)["grant_id"], grant["grant_id"])

    def test_revocation_is_immediate_persistent_idempotent_and_client_specific(self):
        issued = [issue_grant(self.store, callback=callback) for callback in
                  ("https://gemini.google.com/oauth/callback", "https://claude.ai/oauth/callback", "https://chatgpt.com/oauth/callback")]
        first = issued[0]
        result = self.store.revoke(first[2]["grant_id"])
        self.assertEqual(result["status"], "revoked")
        version = next(g for g in self.store.grants() if g["grant_id"] == first[2]["grant_id"])
        self.store.revoke(first[2]["grant_id"])
        again = next(g for g in self.store.grants() if g["grant_id"] == first[2]["grant_id"])
        self.assertEqual(again["revocation_version"], version["revocation_version"])
        self.store = AuthorizationStore(self.data, self.workspace, clock=lambda: self.now[0])
        with self.assertRaises(AuthorizationError):
            self.store.validate(first[1]["access_token"], RESOURCE)
        with self.assertRaises(AuthorizationError):
            self.refresh(first[0], first[1])
        for client, token, grant, _ in issued[1:]:
            self.assertEqual(self.store.validate(token["access_token"], RESOURCE)["grant_id"], grant["grant_id"])
            self.assertEqual(self.refresh(client, token)["refresh_token"], token["refresh_token"])

    def test_failed_revocation_storage_is_reported_and_not_falsely_committed(self):
        _, token, grant, _ = issue_grant(self.store)
        with patch("RelayAuthorization.os.replace", side_effect=OSError("disk failure")):
            with self.assertRaises(AuthorizationError) as raised:
                self.store.revoke(grant["grant_id"])
        self.assertEqual(raised.exception.status, 503)
        self.assertEqual(self.store.validate(token["access_token"], RESOURCE)["status"], "active")
        self.assertFalse(list(Path(self.data).glob("*.tmp.*")))
        self.store.revoke(grant["grant_id"])
        with self.assertRaises(AuthorizationError):
            self.store.validate(token["access_token"], RESOURCE)

    def test_refresh_cannot_change_client_resource_or_raise_scope(self):
        client, token, _, _ = issue_grant(self.store, permission="full")
        other, _, _ = register_request(self.store)
        for changes in ({"client_id": other["client_id"]}, {"resource": "https://wrong.example/mcp"}, {"scope": "mcp:full extra-admin"}):
            with self.subTest(changes=changes), self.assertRaises(AuthorizationError):
                self.refresh(client, token, **changes)
        narrowed = self.refresh(client, token, scope="mcp")
        self.assertEqual(self.store.validate(narrowed["access_token"], RESOURCE)["permission"], "read")
        self.assertEqual(self.store.validate(token["access_token"], RESOURCE)["permission"], "full")

    def test_standard_token_revocation_is_bound_to_client(self):
        client, token, grant, _ = issue_grant(self.store)
        other, _, _ = register_request(self.store)
        self.store.revoke_token({"client_id": other["client_id"], "token": token["refresh_token"]})
        self.assertEqual(self.store.validate(token["access_token"], RESOURCE)["status"], "active")
        self.store.revoke_token({"client_id": client["client_id"], "token": token["refresh_token"]})
        with self.assertRaises(AuthorizationError):
            self.store.validate(token["access_token"], RESOURCE)
        with self.assertRaises(AuthorizationError):
            self.refresh(client, token)

    def test_mcp_and_browser_session_ownership_is_persistent_bounded_and_reclaimable(self):
        _, first_token, first, _ = issue_grant(self.store, permission="daily")
        _, _, second, _ = issue_grant(self.store, permission="daily")
        self.store.bind_transport_session(first["grant_id"], "transport-one")
        self.store.require_transport_session(first["grant_id"], "transport-one")
        with self.assertRaises(AuthorizationError):
            self.store.require_transport_session(second["grant_id"], "transport-one")
        with self.assertRaises(AuthorizationError):
            self.store.bind_transport_session(second["grant_id"], "transport-one")
        for i in range(32):
            self.store.bind_browser_session(first["grant_id"], "browser-" + str(i))
        with self.assertRaises(AuthorizationError):
            self.store.bind_browser_session(first["grant_id"], "browser-over-limit")
        self.store.bind_browser_session(first["grant_id"], "browser-0", closed=True)
        self.store.bind_browser_session(first["grant_id"], "browser-after-close")
        reopened = AuthorizationStore(self.data, self.workspace, clock=lambda: self.now[0])
        self.assertEqual(len(reopened.validate(first_token["access_token"], RESOURCE)["browser_session_hashes"]), 32)
        for row in reopened.grants():
            self.assertNotIn("browser_session_hashes", row)
            self.assertNotIn("protected_roots", row)
        reopened.revoke(first["grant_id"])
        with self.assertRaises(AuthorizationError):
            reopened.require_transport_session(first["grant_id"], "transport-one")

    def test_unapproved_client_capacity_recovers_without_deleting_approved_identity(self):
        self.store.MAX_CLIENTS = 3
        client, _, _, _ = issue_grant(self.store)
        self.store.register({"redirect_uris": [CALLBACK]})
        self.store.register({"redirect_uris": [CALLBACK]})
        with self.assertRaises(AuthorizationError):
            self.store.register({"redirect_uris": [CALLBACK]})
        self.now[0] += 3601
        self.store.register({"redirect_uris": [CALLBACK]})
        doc = json.loads(Path(self.store.path).read_text())
        self.assertIn(client["client_id"], doc["clients"])
        self.assertEqual(len(doc["clients"]), 2)
        self.now[0] += 40 * 86400
        self.store.register({"redirect_uris": [CALLBACK]})
        doc = json.loads(Path(self.store.path).read_text())
        self.assertIn(client["client_id"], doc["clients"], "Previously approved client identities must survive expired-grant cleanup.")

    def test_code_redemption_is_atomic_across_processes(self):
        client, _, request = register_request(self.store)
        decision = self.store.decide(request["request_id"], "allow")
        completed = self.store.complete(request["request_id"], decision["completion_token"])
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(completed["redirect_uri"]).query)["code"][0]
        form = {"grant_type": "authorization_code", "client_id": client["client_id"], "redirect_uri": CALLBACK,
                "resource": RESOURCE, "code_verifier": VERIFIER, "code": code}
        script = """import json,sys
from RelayAuthorization import AuthorizationStore,AuthorizationError
payload=json.load(sys.stdin)
store=AuthorizationStore(payload['root'],clock=lambda:payload['now'])
try:
 store.token(payload['form']);print('accepted')
except AuthorizationError:
 print('rejected')
"""
        payload = json.dumps({"root": self.data, "now": self.now[0], "form": form})
        processes = [subprocess.Popen([sys.executable, "-c", script], cwd=str(Path(__file__).resolve().parents[1]),
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                     for _ in range(3)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            results = list(pool.map(lambda proc: proc.communicate(payload, timeout=20), processes))
        self.assertEqual(sum(out.strip() == "accepted" for out, err in results), 1, results)
        self.assertTrue(all(proc.returncode == 0 for proc in processes), results)


if __name__ == "__main__":
    unittest.main()
