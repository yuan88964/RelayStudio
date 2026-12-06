import copy
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import ThreadingMixIn
from unittest.mock import patch

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if REPO_ROOT not in sys.path:
    sys.path.insert(0, REPO_ROOT)

import McpReadOnlyShield as shield

# These fixtures authorize only the disposable test store, never the active host.
sys.path.insert(0, os.path.dirname(__file__))
from test_relay_authorization import AuthorizationStore, issue_grant


def _pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class _ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True


class _MiniUpstreamHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _reply(self):
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            doc = json.loads(raw.decode("utf-8"))
        except Exception:
            doc = {}
        self.server.calls.append({"method": self.command, "path": self.path, "id": doc.get("id")})
        out = json.dumps(
            {
                "jsonrpc": "2.0",
                "id": doc.get("id", 1),
                "result": {"tools": [{"name": "ping_tool"}]},
            }
        ).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(out)

    def do_POST(self):
        self._reply()

    def do_GET(self):
        out = b": sse-ok\n\n"
        self.server.calls.append({"method": "GET", "path": self.path, "id": None})
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_DELETE(self):
        self.server.calls.append({"method": "DELETE", "path": self.path, "id": None})
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")


class GeminiAndOAuthGuardTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp_dir = tempfile.mkdtemp(prefix="rs_gemini_oauth_test_")
        cls.tasks_root = os.path.join(cls.tmp_dir, "tasks")
        cls.data_root = os.path.join(cls.tmp_dir, "data")
        os.makedirs(cls.tasks_root, exist_ok=True)
        os.makedirs(os.path.join(cls.data_root, "logs"), exist_ok=True)
        cls.prev_data_dir = os.environ.get("RELAYSTUDIO_DATA_DIR")
        os.environ["RELAYSTUDIO_DATA_DIR"] = cls.data_root
        shield._OAUTH_SECRET_CACHE = None

        cls.upstream_port = _pick_free_port()
        cls.upstream_srv = _ThreadingHTTPServer(("127.0.0.1", cls.upstream_port), _MiniUpstreamHandler)
        cls.upstream_srv.calls = []
        cls.upstream_thread = threading.Thread(target=cls.upstream_srv.serve_forever, daemon=True)
        cls.upstream_thread.start()

        cls.shield_srv = shield.ShieldServer(
            ("127.0.0.1", 0),
            f"http://127.0.0.1:{cls.upstream_port}/mcp",
            os.path.join(cls.data_root, "logs", "shield-activity.json"),
            tasks_root=cls.tasks_root,
            data_root=cls.data_root,
        )
        cls.shield_port = cls.shield_srv.server_address[1]
        cls.wb_path = cls.shield_srv.web_bridge_path
        cls.shield_thread = threading.Thread(target=cls.shield_srv.serve_forever, daemon=True)
        cls.shield_thread.start()

    @classmethod
    def tearDownClass(cls):
        try:
            cls.shield_srv.shutdown()
            cls.shield_srv.server_close()
        except Exception:
            pass
        try:
            cls.upstream_srv.shutdown()
            cls.upstream_srv.server_close()
        except Exception:
            pass
        if cls.prev_data_dir is None:
            os.environ.pop("RELAYSTUDIO_DATA_DIR", None)
        else:
            os.environ["RELAYSTUDIO_DATA_DIR"] = cls.prev_data_dir
        shield._OAUTH_SECRET_CACHE = None
        shutil.rmtree(cls.tmp_dir, ignore_errors=True)

    def _raw_http(self, method: str, path: str, headers: dict, body: bytes = b"") -> tuple[int, dict, bytes]:
        conn = http.client.HTTPConnection("127.0.0.1", self.shield_port, timeout=5)
        try:
            conn.request(method, path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            hdrs = {k.lower(): v for k, v in resp.getheaders()}
            return resp.status, hdrs, data
        finally:
            conn.close()

    def test_01_public_tunnel_mcp_oauth_guard_matrix_and_keepalive_safety(self):
        mcp_payload = json.dumps({"jsonrpc": "2.0", "id": "t1", "method": "tools/list", "params": {}}).encode("utf-8")
        resource = "https://studio.tail9988.ts.net/mcp"
        store = self.shield_srv.authorization_store
        historical_store = AuthorizationStore(self.data_root, store.workspace_root, clock=lambda: time.time() - 3600)
        _, expired, _, _ = issue_grant(historical_store, permission="full", resource=resource)
        _, approved, _, _ = issue_grant(store, permission="full", resource=resource)
        valid_tok = approved["access_token"]
        expired_tok = expired["access_token"]
        refresh_tok = approved["refresh_token"]
        legacy_tok = shield._sign_oauth_envelope(
            "rs_at",
            {"client_id": "rs_client_old", "scope": "mcp", "expires_at": int(time.time()) + 3600, "nonce": "legacy"},
        )
        tampered_tok = valid_tok[:-4] + ("AAAA" if valid_tok[-4:] != "AAAA" else "BBBB")

        # 1. Genuine loopback requests pass; the User-Agent is not an authentication credential.
        for local_hdrs in (
            {"Host": f"127.0.0.1:{self.shield_port}", "Content-Type": "application/json"},
            {"Host": f"localhost:{self.shield_port}", "Content-Type": "application/json"},
            {"Host": f"[::1]:{self.shield_port}", "Content-Type": "application/json"},
            {
                "Host": f"127.0.0.1:{self.shield_port}",
                "User-Agent": "oai-tunnel-client/0.0.14+db2a944eb17464ef923dfee2be695ef8dbba76cf",
                "Content-Type": "application/json",
            },
        ):
            st, _, raw = self._raw_http("POST", "/mcp", local_hdrs, mcp_payload)
            self.assertEqual(st, 200, f"Loopback/OpenAI tunnel failed for {local_hdrs}")
            self.assertIn("tools", json.loads(raw.decode("utf-8")).get("result") or {})

        st_get_local, _, _ = self._raw_http("GET", "/mcp", {"Host": f"127.0.0.1:{self.shield_port}"})
        self.assertEqual(st_get_local, 200)

        # 2. Public tunnel scenarios MUST require valid rs_at Bearer on POST /mcp, GET /mcp, and DELETE /mcp
        public_vectors = [
            (
                "tailscale_funnel",
                {
                    "Host": "studio.tail9988.ts.net",
                    "Tailscale-Funnel-Request": "?1",
                },
                "https://studio.tail9988.ts.net/.well-known/oauth-protected-resource",
            ),
            (
                "cloudflare_quick_tunnel",
                {
                    "Host": "random-words.trycloudflare.com",
                    "Cf-Connecting-Ip": "203.0.113.42",
                    "Cf-Ray": "89abcdef01234567-LAX",
                    "X-Forwarded-Proto": "https",
                },
                "https://random-words.trycloudflare.com/.well-known/oauth-protected-resource",
            ),
            (
                "custom_public_domain_host_only",
                {
                    "Host": "mcp.example.com:8443",
                    "X-Forwarded-Proto": "https",
                },
                "https://mcp.example.com:8443/.well-known/oauth-protected-resource",
            ),
            (
                "x_forwarded_for_reverse_proxy",
                {
                    "Host": f"127.0.0.1:{self.shield_port}",
                    "X-Forwarded-Host": "relay.example.org",
                    "X-Forwarded-Proto": "https",
                    "X-Forwarded-For": "198.51.100.7",
                },
                "https://relay.example.org/.well-known/oauth-protected-resource",
            ),
        ]

        before_upstream = len(self.upstream_srv.calls)
        for label, pub_hdrs, expected_meta in public_vectors:
            # Missing Authorization on POST /mcp -> 401
            st_post, hdrs_post, _ = self._raw_http(
                "POST",
                "/mcp",
                {**pub_hdrs, "Content-Type": "application/json"},
                mcp_payload,
            )
            self.assertEqual(st_post, 401, f"{label}: unauthenticated POST /mcp must return 401")
            self.assertIn(f'resource_metadata="{expected_meta}"', hdrs_post.get("www-authenticate", ""))

            # Missing Authorization on GET /mcp -> 401
            st_get, hdrs_get, _ = self._raw_http("GET", "/mcp", dict(pub_hdrs))
            self.assertEqual(st_get, 401, f"{label}: unauthenticated GET /mcp must return 401")
            self.assertIn(f'resource_metadata="{expected_meta}"', hdrs_get.get("www-authenticate", ""))

            # Missing Authorization on DELETE /mcp -> 401
            st_del, _, _ = self._raw_http("DELETE", "/mcp", dict(pub_hdrs))
            self.assertEqual(st_del, 401, f"{label}: unauthenticated DELETE /mcp must return 401")

            # Non-rs_at Bearer, refresh token, expired rs_at, tampered rs_at -> 401
            for bad_auth in (
                "Bearer opaque_non_rs_at_token",
                f"Bearer {refresh_tok}",
                f"Bearer {expired_tok}",
                f"Bearer {tampered_tok}",
                f"Bearer {legacy_tok}",
                "Basic dXNlcjpwYXNz",
            ):
                st_bad, hdrs_bad, _ = self._raw_http(
                    "POST",
                    "/mcp",
                    {**pub_hdrs, "Content-Type": "application/json", "Authorization": bad_auth},
                    mcp_payload,
                )
                self.assertEqual(st_bad, 401, f"{label} with {bad_auth[:18]} must return 401")
                self.assertIn("Bearer realm=", hdrs_bad.get("www-authenticate", ""))

        # None of those rejected requests may reach upstream
        self.assertEqual(len(self.upstream_srv.calls), before_upstream)

        # 3. Valid rs_at token + HTTP/1.1 keep-alive body drain verification
        conn = http.client.HTTPConnection("127.0.0.1", self.shield_port, timeout=5)
        try:
            large_body = json.dumps(
                {"jsonrpc": "2.0", "id": "unauth-big", "method": "tools/list", "params": {"pad": "X" * 8192}}
            ).encode("utf-8")
            conn.request(
                "POST",
                "/mcp",
                body=large_body,
                headers={
                    "Host": "studio.tail9988.ts.net",
                    "Tailscale-Funnel-Request": "?1",
                    "Content-Type": "application/json",
                    "Connection": "keep-alive",
                },
            )
            r1 = conn.getresponse()
            r1.read()
            self.assertEqual(r1.status, 401)

            # Reuse exact same TCP socket with valid Bearer token
            conn.request(
                "POST",
                "/mcp",
                body=mcp_payload,
                headers={
                    "Host": "studio.tail9988.ts.net",
                    "Tailscale-Funnel-Request": "?1",
                    "Content-Type": "application/json",
                    "Authorization": f"Bearer {valid_tok}",
                    "Connection": "keep-alive",
                },
            )
            r2 = conn.getresponse()
            doc2 = json.loads(r2.read().decode("utf-8"))
            self.assertEqual(r2.status, 200)
            self.assertIn("tools", doc2.get("result") or {})

            # Valid Bearer on GET /mcp over public tunnel -> 200 OK
            conn.request(
                "GET",
                "/mcp",
                headers={
                    "Host": "studio.tail9988.ts.net",
                    "Tailscale-Funnel-Request": "?1",
                    "Authorization": f"Bearer {valid_tok}",
                },
            )
            r3 = conn.getresponse()
            r3.read()
            self.assertEqual(r3.status, 200)
        finally:
            conn.close()

    def test_02_gemini_multi_account_and_gem_url_routing_and_ack_persistence(self):
        # Unit-level URL extraction and reconstruction
        self.assertEqual(
            shield._extract_conv_uuid_from_url("https://gemini.google.com/u/1/app/room_abc_123", "gemini"),
            "room_abc_123",
        )
        self.assertEqual(
            shield._extract_conv_uuid_from_url("https://gemini.google.com/gem/coding-partner/gem_conv_99", "gemini"),
            "gem_conv_99",
        )
        self.assertEqual(
            shield._extract_conv_uuid_from_url("https://gemini.google.com/u/2/gem/math-tutor/gem_conv_42?hl=zh", "gemini"),
            "gem_conv_42",
        )
        self.assertEqual(shield._extract_conv_uuid_from_url("https://gemini.google.com/u/1/app", "gemini"), "")
        self.assertEqual(shield._extract_conv_uuid_from_url("https://gemini.google.com/gem/coding-partner", "gemini"), "")

        self.assertEqual(
            shield._extract_project_prefix("https://gemini.google.com/u/1/app/room_abc_123", provider_hint="gemini"),
            "https://gemini.google.com/u/1/app",
        )
        self.assertEqual(
            shield._extract_project_prefix("https://gemini.google.com/u/1/gem/coding-partner/gem_conv_99", provider_hint="gemini"),
            "https://gemini.google.com/u/1/gem/coding-partner",
        )
        self.assertEqual(
            shield._extract_project_prefix("https://gemini.google.com/gem/coding-partner", provider_hint="gemini"),
            "https://gemini.google.com/gem/coding-partner",
        )
        self.assertEqual(
            shield._extract_project_prefix("", explicit_prefix="/u/3/gem/writer-pro", provider_hint="gemini"),
            "https://gemini.google.com/u/3/gem/writer-pro",
        )
        # Cross-provider isolation: ChatGPT project prefix must not leak onto Gemini
        self.assertEqual(
            shield._extract_project_prefix("", explicit_prefix="https://chatgpt.com/g/g-p-123456", provider_hint="gemini"),
            "",
        )

        # Room URL & handover URL construction preserves /u/<n> and /gem/<slug>
        rec_u1 = {"provider": "gemini", "project_prefix": "https://gemini.google.com/u/1/app"}
        self.assertEqual(
            shield._platform_room_url(rec_u1, "conv_u1_77"),
            "https://gemini.google.com/u/1/app/conv_u1_77",
        )
        self.assertEqual(
            shield._build_handover_url(
                shield._platform_base(rec_u1),
                msg_id="msg_h1",
                browser_profile="Chrome:Profile 1",
                provider="gemini",
            ),
            "https://gemini.google.com/u/1/app?relay_handover=1&msg_id=msg_h1&provider=gemini&relay_profile=Chrome%3AProfile%201",
        )

        rec_gem = {"provider": "gemini", "project_prefix": "https://gemini.google.com/u/2/gem/coding-partner"}
        self.assertEqual(
            shield._platform_room_url(rec_gem, "conv_gem_88"),
            "https://gemini.google.com/u/2/gem/coding-partner/conv_gem_88",
        )
        self.assertEqual(
            shield._build_handover_url(
                shield._platform_base(rec_gem),
                msg_id="msg_h2",
                browser_profile="Chrome:Profile 2",
                provider="gemini",
            ),
            "https://gemini.google.com/u/2/gem/coding-partner?relay_handover=1&msg_id=msg_h2&provider=gemini&relay_profile=Chrome%3AProfile%202",
        )

        # End-to-end web-bridge poll + handover + ack-deliver persistence for /u/1/gem/coding-partner
        task_id = "tsk_gemu1_aabbcc"
        wb_state = shield._load_web_bridge_state(self.wb_path)
        wb_state["session_bindings"][task_id] = shield._ensure_binding_entry(
            {
                "conv_uuid": "old_gem_conv",
                "provider": "gemini",
                "project_prefix": "https://gemini.google.com/u/1/gem/coding-partner",
                "browser": "Chrome",
                "browser_profile": "Chrome:Default",
            }
        )
        msg_id = "msg_gem_handover_01"
        wb_state["queue"].append(
            {
                "id": msg_id,
                "session_key": task_id,
                "task_id": task_id,
                "provider": "gemini",
                "mode": "new_window_handover",
                "open_new_tab": True,
                "project_prefix": "https://gemini.google.com/u/1/gem/coding-partner",
                "target_profile": "Chrome:Default",
                "text": f"Continue task {task_id}",
                "status": "pending",
                "created_at": shield._utc_now_iso(),
            }
        )
        shield._save_web_bridge_state(self.wb_path, wb_state)

        poll_res = shield.handle_web_bridge_poll(
            self.wb_path,
            self.tasks_root,
            {
                "browser": "Chrome",
                "browser_profile": "Chrome:Default",
                "browser_instance_id": "inst_chrome_gemtest",
                "tabs": [
                    {
                        "tab_id": "901",
                        "provider": "gemini",
                        "conv_uuid": "old_gem_conv",
                        "project_prefix": "https://gemini.google.com/u/1/gem/coding-partner",
                        "url": "https://gemini.google.com/u/1/gem/coding-partner/old_gem_conv",
                        "title": "Gemini U1 Gem",
                        "state_known": True,
                    }
                ],
            },
        )
        dispatches = poll_res.get("dispatches") or []
        self.assertEqual(len(dispatches), 1)
        self.assertTrue(dispatches[0].get("open_new_tab"))
        self.assertTrue(
            dispatches[0]["handover_url"].startswith("https://gemini.google.com/u/1/gem/coding-partner?"),
            dispatches[0]["handover_url"],
        )

        # Simulate background tab 902 opening at handover_url and claiming the handover message via poll
        poll_res_2 = shield.handle_web_bridge_poll(
            self.wb_path,
            self.tasks_root,
            {
                "browser": "Chrome",
                "browser_profile": "Chrome:Default",
                "browser_instance_id": "inst_chrome_gemtest",
                "tabs": [
                    {
                        "tab_id": "902",
                        "provider": "gemini",
                        "conv_uuid": "",
                        "project_prefix": "https://gemini.google.com/u/1/gem/coding-partner",
                        "url": dispatches[0]["handover_url"],
                        "handover_msg_id": msg_id,
                        "title": "Gemini U1 Gem Handover",
                        "state_known": True,
                    }
                ],
            },
        )
        dispatches_2 = poll_res_2.get("dispatches") or []
        self.assertEqual(len(dispatches_2), 1)
        self.assertEqual(dispatches_2[0].get("tab_id"), "902")

        # Simulate handover tab 902 ACKing delivery after Gemini pushed /u/1/gem/coding-partner/new_gem_conv_555
        ack_st, _, ack_raw = self._raw_http(
            "POST",
            "/web-bridge/ack-deliver",
            {"Host": f"127.0.0.1:{self.shield_port}", "Content-Type": "application/json"},
            json.dumps(
                {
                    "msg_id": msg_id,
                    "tab_id": "902",
                    "provider": "gemini",
                    "conv_uuid": "new_gem_conv_555",
                    "project_prefix": "https://gemini.google.com/u/1/gem/coding-partner",
                }
            ).encode("utf-8"),
        )
        self.assertEqual(ack_st, 200)
        self.assertTrue(json.loads(ack_raw.decode("utf-8")).get("ok"))

        updated_wb = shield._load_web_bridge_state(self.wb_path)
        bound = updated_wb["session_bindings"][task_id]
        self.assertEqual(bound["conv_uuid"], "new_gem_conv_555")
        self.assertEqual(bound["project_prefix"], "https://gemini.google.com/u/1/gem/coding-partner")
        self.assertEqual(
            shield._platform_room_url(bound, bound["conv_uuid"]),
            "https://gemini.google.com/u/1/gem/coding-partner/new_gem_conv_555",
        )

    def test_03_browser_extension_gemini_and_claude_dom_and_retire_suite(self):
        node_script = r"""
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const repo = process.cwd();
const contentSrc = fs.readFileSync(path.join(repo, 'browser-bridge', 'bridge-content.js'), 'utf8');
const bgSrc = fs.readFileSync(path.join(repo, 'browser-bridge', 'background.js'), 'utf8');

function mountContent({
  href = 'https://gemini.google.com/u/1/app/conv_init_1',
  userNodes = [],
  turnNodes = [],
  errorNodes = [],
  stopNodes = [],
  composerStopNodes = [],
  badgeNodes = [],
  onSendClick = null,
  autoAdvanceMsPerSleep = 0,
} = {}) {
  let u = new URL(href);
  let listener = null;
  const loc = {
    get href() { return u.toString(); },
    set href(v) { u = new URL(v); },
    get pathname() { return u.pathname; },
    get search() { return u.search; },
  };
  let nowMs = 1700000000000;
  const dataset = {};
  const composerScope = {
    querySelectorAll(sel) {
      if (sel.includes('Stop') || sel.includes('stop-button')) return composerStopNodes;
      return [];
    },
  };
  const composer = {
    tagName: 'DIV',
    value: '',
    innerText: '',
    textContent: '',
    isContentEditable: true,
    offsetParent: {},
    parentElement: composerScope,
    focus() {},
    getAttribute(k) { return k === 'contenteditable' ? 'true' : null; },
    hasAttribute() { return false; },
    closest(sel) {
      if (sel.includes('input-area-v2')) return composerScope;
      return null;
    },
    getBoundingClientRect() { return { width: 400, height: 48 }; },
    dispatchEvent() { return true; },
    appendChild() {},
  };
  const sendBtn = {
    disabled: false,
    className: 'send-button',
    getAttribute() { return 'Send message'; },
    hasAttribute() { return false; },
    closest() { return null; },
    getBoundingClientRect() { return { width: 32, height: 32 }; },
    click() {
      if (onSendClick) onSendClick({ composer, userNodes, setUrl: (nextUrl) => { u = new URL(nextUrl); }, sendBtn });
    },
  };
  const doc = {
    readyState: 'complete',
    title: 'Gemini Test',
    documentElement: { dataset },
    body: { appendChild() {} },
    getElementById() { return { style: {}, textContent: '' }; },
    execCommand(op, _ui, txt) {
      if (op === 'insertText') { composer.innerText = txt; composer.textContent = txt; }
      if (op === 'delete') { composer.innerText = ''; composer.textContent = ''; }
      return true;
    },
    querySelector(sel) {
      if (sel === 'rich-textarea [contenteditable="true"]' || sel === 'div.ProseMirror[contenteditable="true"]') return composer;
      return null;
    },
    querySelectorAll(sel) {
      if (sel === 'rich-textarea [contenteditable="true"]' || sel === 'div.ProseMirror[contenteditable="true"]') return [composer];
      if (sel === 'user-query, [data-testid="user-query"]' || sel === '[data-testid="user-message"]') return userNodes;
      if (sel === 'user-query, model-response' || sel === '[data-testid="user-message"], .font-claude-message, [data-is-streaming]') return turnNodes;
      if (sel.includes('conversation-error')) return errorNodes;
      if (sel.includes('Stop response') || sel.includes('停止响应')) return stopNodes;
      if (sel.includes('bard-mode')) return badgeNodes;
      if (sel === 'button.send-button' || sel === 'button[aria-label="Send message"]') return [sendBtn];
      return [];
    },
    addEventListener() {},
  };
  class FakeEvent { constructor(type, init) { this.type = type; this.detail = init && init.detail; } }
  const win = {
    location: loc,
    history: { replaceState(_s, _t, urlStr) { if (urlStr) u = new URL(urlStr, u.toString()); } },
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent() { return true; },
    getSelection() { return { removeAllRanges() {}, addRange() {} }; },
    CustomEvent: FakeEvent,
  };
  doc.createRange = () => ({ selectNodeContents() {} });
  doc.createElement = () => ({ style: {}, textContent: '' });

  const DateFake = Object.assign(function (...a) { return a.length ? new Date(...a) : new Date(nowMs); }, { now: () => nowMs });
  const ctx = {
    window: win,
    document: doc,
    URL,
    URLSearchParams,
    navigator: { userAgent: 'Mozilla/5.0 Chrome/131.0' },
    localStorage: { getItem() { return null; }, setItem() {} },
    chrome: {
      runtime: {
        onMessage: { addListener(fn) { listener = fn; } },
        sendMessage(_m, cb) { if (cb) cb({ shuttle_active: true }); },
        lastError: null,
      },
    },
    InputEvent: FakeEvent,
    Event: FakeEvent,
    KeyboardEvent: FakeEvent,
    CustomEvent: FakeEvent,
    setTimeout(cb, ms) {
      if ([700, 3200, 35000].includes(ms)) return 0;
      if (autoAdvanceMsPerSleep > 0) nowMs += autoAdvanceMsPerSleep;
      queueMicrotask(cb);
      return 0;
    },
    clearTimeout() {},
    setInterval() { return 0; },
    Date: DateFake,
    Math,
    console,
  };
  vm.createContext(ctx);
  vm.runInContext(contentSrc, ctx, { filename: 'bridge-content.js' });
  return {
    composer,
    sendBtn,
    setUrl(v) { u = new URL(v); },
    advanceTime(ms) { nowMs += ms; },
    collect() { return new Promise((res) => listener({ type: 'RELAY_COLLECT_TAB_STATE' }, {}, (r) => res(r.state))); },
    dispatch(message) { return new Promise((res) => listener({ type: 'RELAY_EXECUTE_DISPATCH', message }, {}, res)); },
  };
}

function visibleEl(props = {}) {
  return {
    hidden: false,
    disabled: false,
    className: '',
    tagName: 'DIV',
    innerText: '',
    textContent: '',
    hasAttribute() { return false; },
    getAttribute(k) { return props.attrs && k in props.attrs ? props.attrs[k] : null; },
    closest(sel) { return props.closestMatch && props.closestMatch(sel) ? {} : null; },
    getBoundingClientRect() { return { width: 100, height: 24 }; },
    contains(other) { return Array.isArray(props.children) && props.children.includes(other); },
    ...props,
  };
}

(async () => {
  // 1. Multi-account (/u/<n>) & Gem (/gem/<slug>/<id>) URL parsing + model badge + hints + turn_seq + checkTurnIncomplete + UI_ERROR_EXCLUDE
  const uTurn1 = visibleEl({ tagName: 'USER-QUERY', textContent: 'You said\nHello tsk_112233aabbcc\nedit' });
  const mTurn1 = visibleEl({ tagName: 'MODEL-RESPONSE', textContent: 'Working on wfr_99887766aabbccdd' });
  const politeStatus = visibleEl({
    tagName: 'DIV',
    className: 'cdk-live-announcer-element',
    innerText: 'Message sent',
    textContent: 'Message sent',
    attrs: { 'aria-live': 'polite', role: 'status' },
  });
  const modelReplyErrQuote = visibleEl({
    tagName: 'DIV',
    innerText: 'Error: example inside model-response',
    textContent: 'Error: example inside model-response',
    closestMatch: (sel) => sel.includes('model-response'),
  });
  const badgeBtn = visibleEl({
    tagName: 'BUTTON',
    innerText: '2.5 Pro\nkeyboard_arrow_down',
    textContent: '2.5 Prokeyboard_arrow_down',
  });

  const gemEnv = mountContent({
    href: 'https://gemini.google.com/u/2/gem/coding-partner/gem_room_42',
    turnNodes: [uTurn1, mTurn1],
    errorNodes: [politeStatus, modelReplyErrQuote],
    badgeNodes: [badgeBtn],
  });
  const st1 = await gemEnv.collect();
  assert.equal(st1.provider, 'gemini');
  assert.equal(st1.conv_uuid, 'gem_room_42');
  assert.equal(st1.project_prefix, 'https://gemini.google.com/u/2/gem/coding-partner');
  assert.equal(st1.current_model, '2.5 Pro');
  assert.equal(st1.turn_seq, 2);
  assert.equal(st1.turn_incomplete, false);
  assert.equal(st1.has_error, false, 'Polite status announcer and model-response quote must NOT trigger has_error');
  assert.ok(st1.page_hints.includes('tsk_112233aabbcc'));
  assert.ok(st1.page_hints.includes('wfr_99887766aabbccdd'));

  // Lone user-query on Gemini -> turn_incomplete = true
  const loneEnv = mountContent({
    href: 'https://gemini.google.com/u/1/app/room_lone',
    turnNodes: [uTurn1],
  });
  const stLone = await loneEnv.collect();
  assert.equal(stLone.conv_uuid, 'room_lone');
  assert.equal(stLone.project_prefix, 'https://gemini.google.com/u/1/app');
  assert.equal(stLone.turn_incomplete, true);
  assert.equal(stLone.has_error, true);

  // Broadened Gemini Stop button inside composer area ('Stop' / 'Stop generating')
  const compStop = visibleEl({ tagName: 'BUTTON', className: 'stop-button', attrs: { 'aria-label': 'Stop' } });
  const stopEnv = mountContent({
    href: 'https://gemini.google.com/app/room_gen',
    composerStopNodes: [compStop],
  });
  const stStop = await stopEnv.collect();
  assert.equal(stStop.is_generating, true);
  assert.equal(stStop.project_prefix, '');

  // Claude turn_seq, hints, and nested streaming deduplication
  const claudeUser = visibleEl({ tagName: 'DIV', textContent: 'User prompt tsk_abcdef123456', attrs: { 'data-testid': 'user-message' } });
  const claudeInner = visibleEl({ tagName: 'DIV', className: 'font-claude-message', textContent: 'Claude reply' });
  const claudeOuter = visibleEl({ tagName: 'DIV', textContent: 'Claude reply', attrs: { 'data-is-streaming': 'false' }, children: [claudeInner] });
  const claudeEnv = mountContent({
    href: 'https://claude.ai/chat/claude_room_9',
    turnNodes: [claudeUser, claudeOuter, claudeInner],
  });
  const stClaude = await claudeEnv.collect();
  assert.equal(stClaude.provider, 'claude');
  assert.equal(stClaude.conv_uuid, 'claude_room_9');
  assert.equal(stClaude.turn_seq, 2, 'Nested .font-claude-message inside [data-is-streaming] must be deduplicated');
  assert.equal(stClaude.turn_incomplete, false);
  assert.ok(stClaude.page_hints.includes('tsk_abcdef123456'));

  // 2. Gemini fillAndSendMessage receipt normalization ("You said" + collapsed \n\n + "edit\nexpand_more") + delayed pushState conv_uuid
  let pollCounter = 0;
  const handoverEnv = mountContent({
    href: 'https://gemini.google.com/u/1/app?relay_handover=1&msg_id=m_delay_1',
    onSendClick({ composer, userNodes, setUrl }) {
      composer.innerText = '';
      composer.textContent = '';
      const rendered = visibleEl({
        tagName: 'USER-QUERY',
        innerText: 'You said\nLine one of handover instruction\nLine two with details for task tsk_998877\nedit\nexpand_more\ncontent_copy',
        textContent: 'You said Line one of handover instruction Line two with details for task tsk_998877 edit expand_more content_copy',
      });
      userNodes.push(rendered);
      // Simulate Gemini pushing /u/1/app/<id> after 5 polls
      const origQuery = userNodes.slice;
      setTimeout(() => {}, 0);
      handoverEnv._pushed = false;
      Object.defineProperty(rendered, 'innerText', {
        get() {
          pollCounter += 1;
          if (pollCounter >= 6 && !handoverEnv._pushed) {
            handoverEnv._pushed = true;
            setUrl('https://gemini.google.com/u/1/app/delayed_room_888');
          }
          return 'You said\nLine one of handover instruction\nLine two with details for task tsk_998877\nedit\nexpand_more\ncontent_copy';
        },
      });
    },
  });
  const multiLinePrompt = 'Line one of handover instruction\n\nLine two with details for task tsk_998877';
  const disp1 = await handoverEnv.dispatch({ id: 'm_delay_1', provider: 'gemini', text: multiLinePrompt });
  assert.equal(disp1.ok, true);
  assert.equal(disp1.conv_uuid, 'delayed_room_888');
  assert.equal(disp1.project_prefix, 'https://gemini.google.com/u/1/app');

  // 3. Gem handover where URL stays /u/1/gem/coding-partner without room ID: still accepts after grace wait once bubble + cleared composer confirmed
  const gemNoIdEnv = mountContent({
    href: 'https://gemini.google.com/u/1/gem/coding-partner',
    autoAdvanceMsPerSleep: 250,
    onSendClick({ composer, userNodes }) {
      composer.innerText = '';
      composer.textContent = '';
      userNodes.push(
        visibleEl({
          tagName: 'USER-QUERY',
          innerText: '你说过：\n短指令测试\n编辑\n展开',
          textContent: '你说过： 短指令测试 编辑 展开',
        })
      );
    },
  });
  const disp2 = await gemNoIdEnv.dispatch({ id: 'm_gem_noid', provider: 'gemini', text: '短指令测试' });
  assert.equal(disp2.ok, true);
  assert.equal(disp2.conv_uuid, '');
  assert.equal(disp2.project_prefix, 'https://gemini.google.com/u/1/gem/coding-partner');

  // 4. background.js URL helpers & handleShuttleRetireActions on Gemini/Claude (open tab AND 0 open tabs)
  const ackRetires = [];
  const removedTabs = [];
  const updatedTabs = [];
  let openTabs = [
    { id: 41, windowId: 1, url: 'https://gemini.google.com/u/1/app/gem_retire_1', title: 'G1' },
    { id: 42, windowId: 1, url: 'https://gemini.google.com/u/1/app/gem_keep_2', title: 'G2' },
    { id: 51, windowId: 2, url: 'https://claude.ai/chat/claude_retire_solo', title: 'C1' },
  ];
  const bgCtx = {
    URL,
    URLSearchParams,
    navigator: { userAgent: 'Mozilla/5.0 Chrome/131.0' },
    fetch: async (url, init) => {
      if (String(url).endsWith('/web-bridge/ack-retire')) {
        ackRetires.push(JSON.parse(init.body));
      }
      return { ok: true, async json() { return {}; } };
    },
    chrome: {
      storage: { local: { get(_k, cb) { if (cb) cb({}); }, set() {} } },
      runtime: { onMessage: { addListener() {} }, lastError: null },
      scripting: { async executeScript() {} },
      alarms: { create() {}, onAlarm: { addListener() {} } },
      tabs: {
        onRemoved: { addListener() {} },
        async query(q) {
          if (q && typeof q.windowId === 'number') return openTabs.filter((t) => t.windowId === q.windowId);
          return openTabs.slice();
        },
        async remove(tabId) {
          removedTabs.push(tabId);
          openTabs = openTabs.filter((t) => t.id !== tabId);
        },
        async update(tabId, props) {
          updatedTabs.push({ tabId, props });
        },
        sendMessage(_tabId, _msg, cb) { if (cb) cb({ ok: true }); },
      },
    },
    setInterval() { return 0; },
    setTimeout() { return 0; },
    clearTimeout() {},
    Date,
    Math,
    console,
  };
  vm.createContext(bgCtx);
  vm.runInContext(
    bgSrc + '\n;globalThis.__bgExports = { extractConvUuidFromUrl, extractConvIdFromUrl, extractProjectPrefixFromUrl, handleShuttleRetireActions };',
    bgCtx,
    { filename: 'background.js' }
  );
  const bg = bgCtx.__bgExports;
  assert.equal(bg.extractConvIdFromUrl('https://gemini.google.com/u/1/app/abc_99'), 'abc_99');
  assert.equal(bg.extractConvUuidFromUrl('https://gemini.google.com/u/2/gem/my-gem/xyz_11'), 'xyz_11');
  assert.equal(bg.extractProjectPrefixFromUrl('https://gemini.google.com/u/1/app/abc_99'), 'https://gemini.google.com/u/1/app');
  assert.equal(bg.extractProjectPrefixFromUrl('https://gemini.google.com/u/2/gem/my-gem/xyz_11'), 'https://gemini.google.com/u/2/gem/my-gem');
  assert.equal(bg.extractProjectPrefixFromUrl('https://gemini.google.com/app/abc_99'), '');

  await bg.handleShuttleRetireActions([
    { id: 'ret_g_arch', provider: 'gemini', conv_uuid: 'gem_retire_1', operation: 'archive', close_tab: true },
    { id: 'ret_g_zero_tabs', provider: 'gemini', conv_uuid: 'already_closed_conv', operation: 'delete', close_tab: true },
    { id: 'ret_g_unarch', provider: 'gemini', conv_uuid: 'gem_keep_2', operation: 'unarchive' },
    { id: 'ret_c_solo', provider: 'claude', conv_uuid: 'claude_retire_solo', operation: 'delete', close_tab: true },
  ]);

  assert.deepEqual(removedTabs, [41], 'Multi-tab window removes retired Gemini tab');
  assert.equal(updatedTabs.length, 1, 'Single-tab Claude window navigates to /new instead of closing window');
  assert.equal(updatedTabs[0].tabId, 51);
  assert.equal(updatedTabs[0].props.url, 'https://claude.ai/new');
  assert.deepEqual(
    ackRetires.map((a) => [a.retire_id, a.ok]),
    [
      ['ret_g_arch', true],
      ['ret_g_zero_tabs', true],
      ['ret_g_unarch', true],
      ['ret_c_solo', true],
    ]
  );

  console.log('ALL_GEMINI_EXTENSION_ASSERTIONS_PASSED');
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
"""
        proc = subprocess.run(
            ["node", "-e", node_script],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertEqual(proc.returncode, 0, f"Node VM suite failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
        self.assertIn("ALL_GEMINI_EXTENSION_ASSERTIONS_PASSED", proc.stdout)


class GeminiDirectChatTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="relay-gemini-direct-")
        self.addCleanup(tmp.cleanup)
        self.data = Path(tmp.name) / "data"
        self.tasks = Path(tmp.name) / "tasks"
        self.wb = self.data / "logs" / "web-bridge-state.json"
        self.wb.parent.mkdir(parents=True)
        self.tasks.mkdir()
        self.enterContext(patch.dict(os.environ, {"RELAYSTUDIO_DATA_DIR": str(self.data)}))

    def action(self, action, **kwargs):
        res = shield.handle_studio_action(
            str(self.data), str(self.tasks), str(self.wb), {"action": action, "no_launch": True, **kwargs}
        )
        self.assertTrue(res["ok"], res)
        return res

    def state(self):
        # Read disk, not the in-memory polling cache: substantive changes must survive restart.
        return json.loads(self.wb.read_text(encoding="utf-8-sig"))

    def config(self, session_key, **kwargs):
        return self.action("set_task_composer_config", session_key=session_key, **kwargs)

    def test_provider_scoped_edits_arrive_before_launchpad_switch(self):
        key = "__new_task__"
        prefix = "https://gemini.google.com/u/1/app"
        for field, value, expected_prefix, expected_mode in (
            ("project_prefix", "/u/1/app", prefix, "direct"),
            ("project_prefix", "", "", "direct"),
            ("prompt_mode", "mcp_task", prefix, "mcp_task"),
        ):
            with self.subTest(field=field, value=value):
                self.config(key, provider="gemini", project_prefix=prefix if value != "/u/1/app" else "",
                            prompt_mode="direct")
                self.config(key, provider="chatgpt")
                self.config(key, provider="gemini", changed_fields=[field, "provider"], **{field: value})
                for late_switch in (False, True):
                    if late_switch:
                        self.config(key, provider="gemini", changed_fields=["provider"])
                    binding = self.state()["session_bindings"][key]
                    self.assertEqual((binding["provider"], binding["project_prefix"], binding["prompt_mode"]),
                                     ("gemini", expected_prefix, expected_mode))
                    self.assertEqual(binding["project_prefix_by_provider"]["gemini"], expected_prefix)
                    self.assertEqual(binding["prompt_mode_by_provider"]["gemini"], expected_mode)

    def test_targeted_gemini_edit_never_switches_chatgpt_back(self):
        key = "__new_task__"
        chat_prefix = "https://chatgpt.com/g/g-p-kept"
        for switch_first in (False, True):
            with self.subTest(switch_first=switch_first):
                self.config(key, provider="chatgpt", project_prefix=chat_prefix, prompt_mode="mcp_task")
                self.config(key, provider="gemini", project_prefix="/u/1/app", prompt_mode="mcp_task")

                def switch():
                    self.config(key, provider="chatgpt", conv_uuid="chat_room", changed_fields=["provider"])

                if switch_first:
                    switch()
                self.config(key, target_provider="gemini", project_prefix="/u/2/app", prompt_mode="direct",
                            auto_resend_enabled=False, changed_fields=["project_prefix", "prompt_mode", "auto_resend_enabled"])
                if not switch_first:
                    switch()
                b = self.state()["session_bindings"][key]
                self.assertEqual((b["provider"], b["conv_uuid"], b["project_prefix"], b["prompt_mode"],
                                  b["auto_resend_enabled"]), ("chatgpt", "chat_room", chat_prefix, "mcp_task", True))
                self.assertEqual(b["project_prefix_by_provider"]["gemini"], "https://gemini.google.com/u/2/app")
                self.assertEqual(b["prompt_mode_by_provider"]["gemini"], "direct")

    def test_legacy_create_ignores_direct_preset_unless_explicit(self):
        for provider in ("chatgpt", "claude"):
            with self.subTest(provider=provider):
                self.config("__new_task__", provider=provider, prompt_mode="direct")
                legacy = self.action("create_task", provider=provider, user_text="检查进度")
                explicit = self.action("create_task", provider=provider, user_text="检查进度", prompt_mode="direct")
                bindings = self.state()["session_bindings"]
                self.assertEqual(bindings[legacy["task_id"]]["prompt_mode"], "mcp_task")
                self.assertIn("【本机已立项任务契约", legacy["message"]["text"])
                self.assertEqual(bindings[explicit["task_id"]]["prompt_mode"], "direct")
                self.assertEqual(explicit["message"]["text"], "检查进度")

    def test_reply_owner_rejects_stale_sibling_but_accepts_reload(self):
        wb = shield._default_web_bridge_state()
        key = "tsk_room"
        wb["session_bindings"][key] = shield._ensure_binding_entry({"provider": "gemini", "conv_uuid": "room"})

        def poll(tab, seq, preview, stamp, room="room", generating=False):
            now = f"2026-12-01T00:{stamp}Z"
            shield._update_tab_and_bindings(wb, {
                "provider": "gemini", "conv_uuid": room, "tab_id": tab, "page_hints": [key] if room == "room" else [],
                "last_reply_preview": preview, "last_reply_turn_seq": seq, "is_generating": generating,
            }, "Chrome", "Chrome:Default", {}, now)
            b = wb["session_bindings"][key]
            return (b["last_reply_preview"], b["last_reply_turn_seq"], b["last_reply_at"],
                    b["last_reply_tab_id"], b["tab_id"])

        original = poll("B", 5, "最新回复", "00:01")
        self.assertEqual(original, ("最新回复", 5, "2026-12-01T00:00:01Z", "chrome:default#B", "B"))
        self.assertEqual(poll("A", 3, "旧回复", "00:02"), original)
        self.assertEqual(poll("A", 5, "同序号旧回复", "00:03"), original)
        reloaded = poll("B", 1, "重新加载后的回复", "00:04")
        self.assertEqual(reloaded, ("重新加载后的回复", 1, "2026-12-01T00:00:04Z", "chrome:default#B", "B"))
        self.assertEqual(poll("A", 5, "旧的第五轮", "00:05"), reloaded)
        generating = poll("A", 0, "", "00:06", generating=True)
        self.assertEqual(generating, (*reloaded[:3], "chrome:default#A", "A"))
        self.assertEqual(poll("A", 1, "A新回复", "00:07")[0], "A新回复")
        settled = poll("B", 1, "接手生成", "00:08", generating=True)
        self.assertEqual(settled, ("接手生成", 1, "2026-12-01T00:00:08Z", "chrome:default#B", "B"))
        poll("B", 0, "", "00:09", room="")
        self.assertEqual(poll("A", 8, "重载期间的旧回复", "00:10"), settled)
        self.assertEqual(poll("A", 1, "原标签已过期", "01:10")[3:], ("chrome:default#A", "A"))
        poll("A", 3, "其他房间", "01:11", room="other")
        self.assertEqual(poll("B", 1, "原标签仍在线", "01:12")[3:], ("chrome:default#A", "A"))
        self.assertEqual(poll("B", 1, "原标签已离线", "02:12")[3:], ("chrome:default#B", "B"))

    def test_batch_named_profile_survives_generic_tab_and_ack(self):
        profile = "Chrome:Profile 1"
        created = self.action("create_task", provider="gemini", browser_profile=profile, user_text="你好")
        key = created["task_id"]
        tab = {"provider": "gemini", "tab_id": "42", "conv_uuid": "", "browser_profile": "Chrome:Default",
               "url": created["handover_url"]}

        def poll(host):
            return shield.handle_web_bridge_poll(str(self.wb), str(self.tasks), {
                "browser": "Chrome", "browser_profile": host, "browser_instance_id": "inst_named", "tabs": [tab],
            })["dispatches"]

        self.assertEqual([d["msg_id"] for d in poll("Chrome:Default")], [created["message_id"]])
        state = self.state()
        self.assertEqual(state["tabs"]["42"]["browser_profile"], profile)
        self.assertEqual(state["queue"][0]["claimed_tab_profile"], profile)
        self.assertTrue(shield.handle_web_bridge_ack_deliver(str(self.wb), dict(tab, msg_id=created["message_id"]))["ok"])
        self.assertEqual(self.state()["session_bindings"][key]["tab_host_profile"], profile)
        followup = self.action("enqueue_message", session_key=key, user_text="继续")
        tab.update(url="https://gemini.google.com/app/named_room", conv_uuid="named_room", browser_profile=profile)
        self.assertEqual([(d["msg_id"], d["conv_uuid"]) for d in poll(profile)],
                         [(followup["message_id"], "named_room")])
        self.assertEqual(self.state()["session_bindings"][key]["conv_uuid"], "named_room")
        self.assertEqual(poll(profile), [])

    def test_same_room_claim_and_vital_probes_are_host_isolated(self):
        key = "tsk_host_isolation"
        self.config(key, provider="gemini", conv_uuid="shared", tab_id="42", browser_profile="Chrome:Default",
                    target_mode="follow_window")
        message = self.action("enqueue_message", session_key=key, mode="custom_message", user_text="仅发送给 Chrome")
        tab = {"provider": "gemini", "tab_id": "42", "conv_uuid": "shared", "page_hints": [key]}

        def poll(browser):
            return shield.handle_web_bridge_poll(str(self.wb), str(self.tasks), {
                "browser": browser, "browser_profile": f"{browser}:Default", "tabs": [tab],
            })["dispatches"]

        self.assertEqual(poll("Edge"), [])
        self.assertEqual([d["msg_id"] for d in poll("Chrome")], [message["message_id"]])
        for room in ("", "shared"):
            with self.subTest(room=room):
                b = dict(self.state()["session_bindings"][key], conv_uuid=room)
                record = dict(tab, conv_uuid=room, last_seen_at=shield._utc_now_iso(), sse_active=True,
                              has_user_draft=True, ui_error_text="其他宿主异常")
                for host, provider in (("Edge:Default", "gemini"), ("Chrome:Default", "claude"),
                                       ("Chrome:Default", "gemini")):
                    v = shield.evaluate_session_vital_state(key, time.time(), False, b, {},
                        {"42": dict(record, browser_profile=host, provider=provider)}, [])
                    matches = host == "Chrome:Default" and provider == "gemini"
                    self.assertEqual((v["vital_state"] == "LIVE", v["has_user_draft"], bool(v["detected_ui_error"])),
                                     (matches, matches, matches))

    def test_owner_retention_does_not_extend_live_state(self):
        seen = "2026-12-01T00:00:00Z"
        epoch = shield._parse_iso_epoch(seen)
        b = shield._ensure_binding_entry({"tab_id": "B", "last_reply_tab_id": "A", "conv_uuid": "room"})
        tabs = {key: {"tab_id": key, "conv_uuid": "room", "browser_profile": b["browser_profile"],
                      "last_seen_at": seen, "sse_active": True} for key in ("A", "B", "C")}
        shield._prune_expired_tabs(tabs, {"task": b}, epoch + 60)
        self.assertEqual(set(tabs), {"A", "B"})
        v = shield.evaluate_session_vital_state("task", epoch, False, b, {}, tabs, [], now_epoch=epoch + 60)
        self.assertEqual(v["vital_state"], "UNKNOWN")
        shield._prune_expired_tabs(tabs, {"task": b}, epoch + 61)
        self.assertEqual(tabs, {})

    def test_delayed_direct_room_after_ack_routes_followup_once(self):
        created = self.action("create_task", provider="gemini", user_text="你好")
        key, msg_id = created["task_id"], created["message_id"]
        room = "gem_delayed_1"
        tab = {"provider": "gemini", "tab_id": "42", "conv_uuid": "", "page_hints": [],
               "url": created["handover_url"]}

        def poll(*tabs, host="Chrome:Default"):
            return shield.handle_web_bridge_poll(str(self.wb), str(self.tasks), {
                "browser": host.split(":")[0], "browser_profile": host, "tabs": list(tabs),
            })["dispatches"]

        self.assertEqual([d["msg_id"] for d in poll(tab)], [msg_id])
        wrong_host = shield.handle_web_bridge_ack_deliver(str(self.wb), {
            "provider": "gemini", "msg_id": msg_id, "tab_id": "42", "browser_profile": "Edge:Default",
        })
        self.assertFalse(wrong_host["ok"])
        ack = shield.handle_web_bridge_ack_deliver(str(self.wb), {
            "provider": "gemini", "msg_id": msg_id, "conv_uuid": "", "tab_id": "42",
        })
        self.assertTrue(ack["ok"])
        self.config("__new_task__", provider="gemini", conv_uuid="unrelated")
        followup = self.action("enqueue_message", session_key=key, user_text="继续")
        self.assertFalse(followup["message"]["conv_uuid"])
        state = self.state()
        queued = next(m for m in state["queue"] if m["id"] == followup["message_id"])
        queued["created_at"] = "2020-01-01T00:00:00Z"
        state["queue"].append({"id": "other_claim", "session_key": "other", "provider": "gemini", "status": "claimed",
                               "claimed_at": shield._utc_now_iso(), "claimed_tab_id": "42", "claimed_tab_profile": "Edge:Default"})
        shield._save_web_bridge_state(str(self.wb), state)
        self.assertEqual(poll(), [])  # The 20s fallback must not convert a follow-up on a confirmed tab.
        self.assertEqual(next(m["mode"] for m in self.state()["queue"] if m["id"] == followup["message_id"]),
                         "custom_message")
        tab.update(url="https://gemini.google.com/u/1/app", last_reply_preview="正在回复", last_reply_turn_seq=1)
        self.assertEqual(poll(tab), [])
        unrelated = dict(tab, tab_id="43", conv_uuid="unrelated", title=created["message"]["title"])
        self.assertEqual(poll(unrelated), [])
        for host in ("Edge:Default", "Chrome:Profile 1"):
            with self.subTest(host=host):
                foreign = dict(tab, page_hints=[key], last_reply_preview="其他窗口", last_reply_turn_seq=5)
                self.assertEqual(poll(foreign, host=host), [])
                self.assertEqual(poll(dict(foreign, conv_uuid="foreign_room"), host=host), [])
                b = self.state()["session_bindings"][key]
                self.assertEqual((b["conv_uuid"], b["last_reply_preview"], b["tab_host_profile"], b["last_reply_tab_id"]),
                                 ("", "正在回复", "Chrome:Default", "chrome:default#42"))
        tab.update(url=f"https://gemini.google.com/u/1/app/{room}", conv_uuid=room, title="延迟导航",
                   last_reply_preview="已收到")
        self.assertEqual([(d["msg_id"], d["tab_id"], d["conv_uuid"]) for d in poll(unrelated, tab)],
                         [(followup["message_id"], "42", room)])
        self.assertEqual(poll(tab), [])
        # A same-room poll from a different host with the same local ID is still a sibling, not the owner.
        self.assertEqual(poll(dict(tab, last_reply_preview="旧回复", last_reply_turn_seq=6), host="Edge:Default"), [])
        b = self.state()["session_bindings"][key]
        self.assertEqual((b["conv_uuid"], b["last_reply_preview"], b["project_prefix"], b["title"]),
                         (room, "已收到", "https://gemini.google.com/u/1/app", "延迟导航"))

    def test_ack_on_new_tab_allows_its_first_lower_sequence_reply(self):
        wb = shield._default_web_bridge_state()
        key, now = "tsk_ack", shield._utc_now_iso()
        wb["session_bindings"][key] = shield._ensure_binding_entry({
            "provider": "gemini", "conv_uuid": "room", "tab_id": "A",
            "last_reply_preview": "第五轮", "last_reply_turn_seq": 5, "last_reply_tab_id": "A",
        })
        tab = {"provider": "gemini", "conv_uuid": "room"}
        # B has not polled its room yet; its receipt outranks A's page hints.
        shield._update_tab_and_bindings(wb, dict(tab, tab_id="A"), "Chrome", "Chrome:Default", {}, now)
        wb["queue"].append({"id": "msg_new", "provider": "gemini", "session_key": key, "status": "claimed",
                            "claimed_tab_id": "B", "browser_profile": "Chrome:Default"})
        shield._save_web_bridge_state(str(self.wb), wb)
        self.assertTrue(shield.handle_web_bridge_ack_deliver(str(self.wb), dict(tab, msg_id="msg_new", tab_id="B"))["ok"])
        wb = self.state()
        self.assertEqual(wb["session_bindings"][key]["last_reply_tab_id"], "")
        for tid, text, seq in (("A", "滞后回复", 6), ("B", "本页首条", 1)):
            shield._update_tab_and_bindings(wb, dict(tab, tab_id=tid, page_hints=[key], last_reply_preview=text, last_reply_turn_seq=seq),
                                            "Chrome", "Chrome:Default", {}, now)
            self.assertEqual(wb["session_bindings"][key]["last_reply_preview"], "第五轮" if tid == "A" else text)
        self.assertEqual(wb["session_bindings"][key]["last_reply_tab_id"], "chrome:default#B")
        # C starts generating and disappears; B's recent ACK still rules out an idle takeover by A.
        shield._update_tab_and_bindings(wb, dict(tab, tab_id="C", is_generating=True),
                                        "Chrome", "Chrome:Default", {}, now)
        del wb["tabs"]["C"]
        shield._update_tab_and_bindings(wb, dict(tab, tab_id="A", last_reply_preview="另一个标签的旧回复"),
                                        "Chrome", "Chrome:Default", {}, now)
        b = wb["session_bindings"][key]
        self.assertEqual((b["last_reply_tab_id"], b["last_reply_preview"]), ("chrome:default#C", "本页首条"))

    def test_direct_fallback_handovers_preserve_raw_prompt(self):
        key = "tsk_direct_fallback"
        for path in ("steer_unavailable", "conv_archived", "missing_room", "cold_start"):
            for user_text in ("第一行\n第二行", ""):
                with self.subTest(path=path, user_text=user_text):
                    state = shield._default_web_bridge_state()
                    release = path in ("steer_unavailable", "conv_archived")
                    state["session_bindings"][key] = shield._ensure_binding_entry({
                        "provider": "gemini", "prompt_mode": "direct", "conv_uuid": "old" if release else "",
                        "tab_id": "42" if release else "",
                    })
                    state["queue"].append({
                        "id": "msg_fallback", "session_key": key, "mode": "custom_message", "manual_send": True,
                        "status": "claimed" if release else "pending", "claimed_tab_id": "42" if release else "",
                        "created_at": "2020-01-01T00:00:00Z" if path == "missing_room" else shield._utc_now_iso(),
                        "provider": "gemini", "browser": "Chrome", "browser_profile": "Chrome:Default",
                        "text": user_text, "prompt": user_text, "display_text": "短标题" if user_text else "",
                    })
                    shield._save_web_bridge_state(str(self.wb), state)
                    if release:
                        ack = shield.handle_web_bridge_release_claim(str(self.wb), {
                            "msg_id": "msg_fallback", "tab_id": "42", "reason": path,
                        }, tasks_root=str(self.tasks))
                        self.assertTrue(ack["ok"])
                        self.assertFalse(self.state()["session_bindings"][key]["tab_host_profile"])
                    elif path == "missing_room":
                        shield.handle_web_bridge_poll(str(self.wb), str(self.tasks), {"browser": "Chrome", "tabs": []})
                    else:
                        jobs = shield.cold_start_pending_hosts(str(self.wb), tasks_root=str(self.tasks),
                                                              launch_fn=lambda *args, **kwargs: True)
                        self.assertEqual(len(jobs), 1)
                    msg = self.state()["queue"][0]
                    raw = user_text or "请继续"
                    self.assertEqual((msg["mode"], msg["prompt"], msg["text"]), ("new_window_handover", raw, raw))

    def test_guardian_direct_handovers_never_inject_task_contract(self):
        key = "tsk_direct_guardian"
        snap = {"sessions": [{"SessionKey": key, "CommandCount": 0, "VitalState": "STOPPED",
                              "IsStalled": True, "HasLoadError": True}]}
        for pending in (False, True):
            with self.subTest(pending=pending):
                state = shield._default_web_bridge_state()
                state["session_bindings"][key] = shield._ensure_binding_entry({
                    "provider": "gemini", "prompt_mode": "direct", "auto_resend_enabled": True, "conv_uuid": "room",
                })
                if pending:
                    state["queue"].append({"id": "wake", "session_key": key, "status": "pending",
                                           "mode": "in_place_wakeup", "is_auto_wakeup": True})
                shield._save_web_bridge_state(str(self.wb), state)
                with patch.object(shield, "build_studio_snapshot", return_value=snap), patch.object(shield, "_run_host_maintenance"):
                    result = shield.run_guardian_tick(str(self.data), str(self.tasks), str(self.wb))
                self.assertEqual([a["action"] for a in result["actions"]],
                                 ["upgraded_to_handover" if pending else "new_window_handover"])
                msg = self.state()["queue"][0]
                self.assertEqual((msg["mode"], msg["prompt"], msg["text"]), ("new_window_handover", "请继续", "请继续"))

    def test_direct_idle_before_and_after_reply_does_not_mask_new_error(self):
        key = shield.mint_app_task(str(self.tasks), "简短回复", prompt_mode="direct")["id"]
        self.config(key, provider="gemini", prompt_mode="direct", auto_resend_enabled=False, conv_uuid="room")
        tab = {"provider": "gemini", "tab_id": "B", "conv_uuid": "room"}

        def card():
            shield.handle_web_bridge_poll(str(self.wb), str(self.tasks), {"tabs": [tab]})
            snap = shield.build_studio_snapshot(str(self.data), str(self.tasks), str(self.wb))
            return next(c for c in snap["sessions"] if c["SessionKey"] == key)

        for preview in ("", "上一轮回复"):
            tab.update(last_reply_preview=preview, last_reply_turn_seq=1)
            c = card()
            self.assertEqual((c["VitalState"], c["VitalSubstate"], c["SilenceCountdownSec"], c["IsStalled"]),
                             ("STOPPED", "CONFIRMED_STOPPED", 0, False))
        for error in ({"ui_error_text": "页面出错"}, {"has_load_error": True}, {"stream_incomplete": True}):
            with self.subTest(error=error):
                tab.update(error)
                c = card()
                self.assertEqual(c["WebLastReplyPreview"], "上一轮回复")
                for field in ("StatusBadge", "HumanDiagnosis", "VitalHintText"):
                    self.assertNotIn("网页已回复，等待下一条指令。", c[field])
                self.assertTrue(c["DetectedUiError"] or c["HasLoadError"])
                if "ui_error_text" in error:
                    self.assertEqual(c["DetectedUiError"], error["ui_error_text"])
                tab.pop(next(iter(error)))

    def test_cross_provider_routing_respects_explicit_target_mode(self):
        for action in ("set_task_composer_config", "bind_session", "bind_browser"):
            for explicit in (False, True):
                with self.subTest(action=action, explicit=explicit):
                    key = f"tsk_{action}_{explicit}"
                    self.config(key, provider="chatgpt", conv_uuid="previous_room", target_mode="follow_window")
                    fields = {"target_mode": "follow_window"} if explicit else {}
                    self.action(action, session_key=key, provider="gemini", **fields)
                    b = self.state()["session_bindings"][key]
                    self.assertEqual(b["conv_uuid"], "")
                    self.assertEqual(b["target_mode"], "follow_window" if explicit else "new_window")

    def test_dispatch_default_modes_and_explicit_overrides(self):
        msg = "第一段\n\n第二段"
        for provider, fields, direct in (
            ("chatgpt", {}, False),
            ("claude", {}, False),
            ("gemini", {}, True),
            ("gemini", {"prompt_mode": "direct"}, True),
            ("gemini", {"prompt_mode": "direct", "auto_resend_enabled": True}, True),
            ("gemini", {"prompt_mode": "mcp_task"}, False),
        ):
            with self.subTest(provider=provider, fields=fields):
                res = self.action("create_task", provider=provider, user_text=msg, **fields)
                key = res["task_id"]
                doc = json.loads((self.tasks / f"{key}.json").read_text(encoding="utf-8"))
                state = self.state()
                b = state["session_bindings"][key]
                self.assertEqual(b["prompt_mode"], "direct" if direct else "mcp_task")
                if direct:
                    self.assertEqual(res["message"]["text"], msg)
                    self.assertEqual(doc["prompt_mode"], "direct")
                    self.assertIs(doc["waiting_cloud_steps"], False)
                    self.assertEqual(doc["steps"], [])
                    self.assertEqual(doc["summary"], "已直发指令至网页端，等待网页回复。")
                    self.assertEqual([event["type"] for event in doc["events"]], ["created"])
                    auto = fields.get("auto_resend_enabled", False)
                    self.assertIs(b["auto_resend_enabled"], auto)
                    self.assertIs(state["breakers"][key]["auto_enabled"], auto)
                else:
                    self.assertIn("【本机已立项任务契约", res["message"]["text"])
                    self.assertTrue(doc["waiting_cloud_steps"])
                    self.assertTrue(doc["steps"])

    def test_launchpad_memory_prefix_clear_and_handover(self):
        launch = "__new_task__"
        gem = "https://gemini.google.com/gem/my-gem"
        self.config(launch, provider="gemini", project_prefix="/u/1/app", prompt_mode="mcp_task")
        first = self.action("create_task", provider="gemini", user_text="按账号发送")
        self.assertEqual(first["handover_url"].split("?")[0], "https://gemini.google.com/u/1/app")
        self.config(launch, project_prefix=gem + "/old_room?hl=es")
        self.config(launch, provider="chatgpt")
        self.assertNotEqual(self.state()["session_bindings"][launch]["project_prefix"], gem)
        self.config(launch, provider="gemini")
        preset = self.state()["session_bindings"][launch]
        self.assertEqual((preset["project_prefix"], preset["prompt_mode"]), (gem, "mcp_task"))
        inherited = self.action("create_task", provider="gemini", user_text="按预设发送")
        self.assertEqual(inherited["handover_url"].split("?")[0], gem)
        self.assertIn("【本机已立项任务契约", inherited["message"]["text"])
        self.config(launch, project_prefix="", changed_fields=["project_prefix"])
        cleared = self.state()["session_bindings"][launch]
        self.assertFalse(cleared["project_prefix"])
        self.assertFalse(cleared["project_prefix_by_provider"].get("gemini"))
        fresh = self.action("create_task", provider="gemini", user_text="使用默认入口", prompt_mode="direct")
        self.assertEqual(fresh["handover_url"].split("?")[0], "https://gemini.google.com/app")
        key = fresh["task_id"]
        self.action("bind_session", session_key=key, conv_uuid="new_room")
        state = self.state()
        next(m for m in state["queue"] if m["id"] == fresh["message_id"])["status"] = "delivered"
        shield._save_web_bridge_state(str(self.wb), state)
        self.config(key, project_prefix="/u/1/gem/my-gem")
        handover = self.action("enqueue_message", session_key=key, mode="new_window_handover", user_text="继续上一条")
        self.assertEqual(handover["handover_url"].split("?")[0], "https://gemini.google.com/u/1/gem/my-gem")
        self.assertEqual(handover["message"]["text"], "继续上一条")

    def test_poll_summary_persists_updates_snapshot_and_avoids_stall(self):
        doc = shield.mint_app_task(str(self.tasks), "简短回复", now_iso="2020-01-01T00:00:00Z", prompt_mode="direct")
        key = doc["id"]
        self.config(key, provider="gemini", prompt_mode="direct", auto_resend_enabled=False,
                    project_prefix="/u/1/app", conv_uuid="room_701")
        self.action("set_auto_wakeup", session_key=key, enabled=False)
        tab = {"provider": "gemini", "tab_id": "701", "url": "https://gemini.google.com/u/1/app/room_701",
               "conv_uuid": "room_701", "state_known": True, "turn_seq": 3}

        def poll():
            shield.handle_web_bridge_poll(str(self.wb), str(self.tasks), {
                "browser": "Chrome", "browser_profile": "Chrome:Default", "tabs": [tab]
            })

        poll()
        before = self.state()
        paths = (str(self.data), str(self.tasks), str(self.wb))
        before_rev = shield.build_studio_snapshot(*paths)["rev"]
        reply = "第一段\n第二段"
        tab.update(last_reply_preview=reply, last_reply_turn_seq=3)
        poll()
        after = self.state()
        rec = after["tabs"]["701"]
        binding = after["session_bindings"][key]
        for record in (rec, binding):
            self.assertEqual((record["last_reply_preview"], record["last_reply_turn_seq"]), (reply, 3))
        self.assertTrue(binding["last_reply_at"])
        now = time.time()
        for fn in (shield._compute_wb_substantive_sig, lambda s: shield._compute_wb_logical_sig(s, now)):
            self.assertNotEqual(fn(before), fn(after))
            for collection, idx in (("tabs", "701"), ("session_bindings", key)):
                for field, value in (("last_reply_preview", "仅修正文字"), ("last_reply_turn_seq", 4)):
                    altered = copy.deepcopy(after)
                    altered[collection][idx][field] = value
                    self.assertNotEqual(fn(after), fn(altered), (collection, field))
        snap = shield.build_studio_snapshot(*paths, since_sig=before_rev)
        self.assertNotEqual(snap["rev"], before_rev)
        card = next(c for c in snap["sessions"] if c["SessionKey"] == key)
        self.assertEqual((card["PromptMode"], card["ProjectPrefix"]), ("direct", "https://gemini.google.com/u/1/app"))
        self.assertEqual((card["WebLastReplyPreview"], card["WebLastReplyTurnSeq"], card["WebLastReplyAt"]),
                         (reply, 3, binding["last_reply_at"]))
        self.assertEqual(card["Milestones"], [])
        self.assertEqual(card["VitalState"], "STOPPED")
        self.assertFalse(card["IsStalled"])
        self.assertFalse(card["StallAlertText"])
        self.assertIn("回复", card["HumanDiagnosis"])
        self.action("set_auto_wakeup", session_key=key, enabled=True)
        guarded = next(c for c in shield.build_studio_snapshot(*paths)["sessions"] if c["SessionKey"] == key)
        self.assertTrue(guarded["IsStalled"], "重新开启自动重发后，超过阈值的直发任务仍应受停顿守护")
        tab.update(last_reply_preview="", last_reply_turn_seq=0, is_generating=True)
        poll()
        self.assertEqual(self.state()["session_bindings"][key]["last_reply_at"], binding["last_reply_at"])

    def test_historical_gemini_binding_keeps_mcp_mode(self):
        b = shield._ensure_binding_entry({"provider": "gemini", "conv_uuid": "existing_room"})
        self.assertEqual(b["prompt_mode"], "mcp_task")

    def test_page_hint_summary_is_bounded_and_stays_with_its_provider(self):
        wb = shield._default_web_bridge_state()
        key = "tsk_123456789abcdef0"
        wb["session_bindings"][key] = shield._ensure_binding_entry({"provider": "gemini"})
        wb["session_bindings"]["other"] = shield._ensure_binding_entry({"provider": "claude", "conv_uuid": "shared"})
        tab = {"tab_id": "73", "url": "https://gemini.google.com/app/shared", "page_hints": [key],
               "last_reply_preview": "字" * 648, "last_reply_turn_seq": 4, "turn_seq": 4}
        shield._update_tab_and_bindings(wb, tab, "Chrome", "Chrome:Default", {}, shield._utc_now_iso())
        b = wb["session_bindings"][key]
        self.assertEqual(len(b["last_reply_preview"]), 600)
        self.assertEqual(b["last_reply_turn_seq"], 4)
        self.assertEqual(wb["session_bindings"]["other"]["last_reply_preview"], "")

    def test_offline_bridge_suite(self):
        proc = subprocess.run(["node", "tests/test_gemini_bridge_hardening.cjs"], cwd=REPO_ROOT,
                              capture_output=True, text=True, encoding="utf-8", timeout=25)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main()
