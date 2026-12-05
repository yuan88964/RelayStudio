"""ChatGPT-shaped single-browser OAuth flow, using disposable local servers only.

This is protocol/UI-form evidence, never evidence of a real ChatGPT account link.
"""
import http.client
import json
import unittest
import urllib.parse
from html.parser import HTMLParser
import test_relay_authorization as fixture

CALLBACK = "https://chatgpt.com/connector/oauth/callback"


class ConsentForm(HTMLParser):
    def __init__(self):
        super().__init__()
        self.hidden, self.options, self.defaults = {}, {}, {}
        self.current = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "input" and attrs.get("type") == "hidden":
            self.hidden[attrs["name"]] = attrs.get("value", "")
        elif tag == "select":
            self.current = attrs.get("name")
            self.options[self.current] = []
        elif tag == "option" and self.current:
            value = attrs.get("value")
            self.options[self.current].append(value)
            if "selected" in attrs or self.current not in self.defaults:
                self.defaults[self.current] = value

    def handle_endtag(self, tag):
        if tag == "select":
            self.current = None


class ChatGPTWebFlowTests(unittest.TestCase):
    setUp = fixture.ConsentHTTPTests.setUp
    tearDown = fixture.ConsentHTTPTests.tearDown
    http = fixture.ConsentHTTPTests.http
    request = fixture.ConsentHTTPTests.request

    def begin(self):
        client, status, headers, _ = self.request(CALLBACK)
        self.assertEqual(status, 303)
        target = urllib.parse.urlsplit(headers["Location"])
        self.assertEqual(target.hostname, "127.0.0.1")
        self.assertEqual(target.port, self.server.server_port)
        self.assertEqual(target.path, "/studio/oauth/consent")
        status, headers, page = self.http("GET", target.path + "?" + target.query,
                                          headers={"Host": self.local["Host"]})
        self.assertEqual(status, 200)
        form = ConsentForm()
        form.feed(page.decode())
        self.assertEqual(form.options["permission"], ["read", "daily", "full"])
        self.assertEqual(form.options["lifetime"], ["connection", "1h", "24h", "7d", "long_term"])
        self.assertEqual(form.defaults, {"permission": "read", "lifetime": "7d"})
        self.assertEqual(headers.get("Referrer-Policy"), "no-referrer")
        self.assertEqual(headers.get("Cache-Control"), "no-store")
        self.assertIn("HttpOnly", headers["Set-Cookie"])
        return client, form, headers["Set-Cookie"].split(";", 1)[0]

    def submit(self, form, cookie, decision="allow", permission="read", lifetime="7d"):
        data = urllib.parse.urlencode({**form.hidden, "decision": decision,
                                       "permission": permission, "lifetime": lifetime}).encode()
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        try:
            conn.request("POST", "/studio/oauth/consent", body=data, headers={
                "Host": self.local["Host"], "Origin": "http://" + self.local["Host"],
                "Content-Type": "application/x-www-form-urlencoded", "Cookie": cookie})
            response = conn.getresponse()
            return response.status, dict(response.getheaders()), response.read()
        finally:
            conn.close()

    def exchange(self, client, code):
        return self.http("POST", "/oauth/token", {
            "grant_type": "authorization_code", "client_id": client["client_id"],
            "redirect_uri": CALLBACK, "resource": fixture.RESOURCE,
            "code_verifier": fixture.VERIFIER, "code": code})

    def test_one_web_form_covers_three_permissions_and_five_lifetimes(self):
        count = 0
        for permission in ("read", "daily", "full"):
            for lifetime in ("connection", "1h", "24h", "7d", "long_term"):
                with self.subTest(permission=permission, lifetime=lifetime):
                    client, form, cookie = self.begin()
                    self.assertEqual(len(self.server.authorization_store.grants()), count)
                    status, headers, body = self.submit(form, cookie, permission=permission, lifetime=lifetime)
                    self.assertEqual(status, 303, body)
                    target = urllib.parse.urlsplit(headers["Location"])
                    self.assertEqual(target.scheme + "://" + target.netloc + target.path, CALLBACK)
                    values = urllib.parse.parse_qs(target.query)
                    self.assertEqual(values["state"], ["private-state-value"])
                    self.assertIn("code", values)
                    self.assertNotIn("error", values)
                    self.assertEqual(headers.get("Referrer-Policy"), "no-referrer")
                    status, _, body = self.exchange(client, values["code"][0])
                    self.assertEqual(status, 200, body)
                    token = json.loads(body)
                    grant = self.server.authorization_store.validate(token["access_token"], fixture.RESOURCE)
                    self.assertEqual(grant["permission"], permission)
                    self.assertEqual(grant["lifetime"], lifetime)
                    status, _, body = self.http("POST", "/mcp", {
                        "jsonrpc": "2.0", "id": count + 1, "method": "tools/list"}, {
                            **self.public, "Authorization": "Bearer " + token["access_token"]})
                    self.assertEqual(status, 200, body)
                    tools = {row["name"] for row in json.loads(body)["result"]["tools"]}
                    self.assertIn("read_file", tools)
                    self.assertEqual("exec_command" in tools, permission == "full")
                    count += 1
        # No X-Studio-Token or second /studio/oauth/decision was used in these flows.
        self.assertEqual(count, 15)
        self.assertEqual(len(self.server.authorization_store.grants()), 15)

    def test_web_denial_returns_same_callback_and_never_grants(self):
        _, form, cookie = self.begin()
        status, headers, body = self.submit(form, cookie, decision="deny")
        self.assertEqual(status, 303, body)
        target = urllib.parse.urlsplit(headers["Location"])
        self.assertEqual(target.scheme + "://" + target.netloc + target.path, CALLBACK)
        query = urllib.parse.parse_qs(target.query)
        self.assertEqual(query["state"], ["private-state-value"])
        self.assertEqual(query["error"], ["access_denied"])
        self.assertNotIn("code", query)
        self.assertEqual(self.server.authorization_store.grants(), [])
        self.assertEqual(self.upstream.calls, [])

    def test_web_submission_is_single_use_and_revocation_blocks_next_call(self):
        client, form, cookie = self.begin()
        status, headers, _ = self.submit(form, cookie)
        self.assertEqual(status, 303)
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(headers["Location"]).query)["code"][0]
        status, _, body = self.exchange(client, code)
        self.assertEqual(status, 200)
        token = json.loads(body)
        replay, headers, _ = self.submit(form, cookie)
        self.assertIn(replay, (400, 403, 410))
        self.assertNotIn("Location", headers)
        grants = self.server.authorization_store.grants()
        self.assertEqual(len(grants), 1)
        status, _, _ = self.http("POST", "/studio/oauth/revoke", {"grant_id": grants[0]["grant_id"]}, self.local)
        self.assertEqual(status, 200)
        status, _, _ = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                                 {**self.public, "Authorization": "Bearer " + token["access_token"]})
        self.assertEqual(status, 401)
        self.assertEqual(self.upstream.calls, [])


if __name__ == "__main__":
    unittest.main()
