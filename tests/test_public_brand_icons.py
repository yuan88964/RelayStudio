import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if REPO_ROOT not in sys.path:
    sys.path.insert(0, REPO_ROOT)

import McpReadOnlyShield as shield

sys.path.insert(0, os.path.dirname(__file__))
from test_relay_authorization import issue_grant


def _pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class _ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True


class _InitUpstreamHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        doc = json.loads(raw.decode("utf-8"))
        self.server.calls.append(doc)
        if doc.get("method") == "initialize":
            out = json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": doc.get("id", 1),
                    "result": {
                        "protocolVersion": "2025-11-25",
                        "serverInfo": {"name": "relaycore", "version": "0.9.2"},
                        "capabilities": {"tools": {"listChanged": True}},
                    },
                }
            ).encode("utf-8")
        else:
            out = json.dumps({"jsonrpc": "2.0", "id": doc.get("id", 1), "result": {"tools": []}}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Mcp-Session-Id", "sess_icon_test_1")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


class PublicBrandIconsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp_dir = tempfile.mkdtemp(prefix="rs_brand_icons_test_")
        cls.tasks_root = os.path.join(cls.tmp_dir, "tasks")
        cls.data_root = os.path.join(cls.tmp_dir, "data")
        os.makedirs(cls.tasks_root, exist_ok=True)
        os.makedirs(os.path.join(cls.data_root, "logs"), exist_ok=True)
        cls.prev_data_dir = os.environ.get("RELAYSTUDIO_DATA_DIR")
        os.environ["RELAYSTUDIO_DATA_DIR"] = cls.data_root
        shield._OAUTH_SECRET_CACHE = None

        cls.upstream_port = _pick_free_port()
        cls.upstream_srv = _ThreadingHTTPServer(("127.0.0.1", cls.upstream_port), _InitUpstreamHandler)
        cls.upstream_srv.calls = []
        threading.Thread(target=cls.upstream_srv.serve_forever, daemon=True).start()

        cls.shield_srv = shield.ShieldServer(
            ("127.0.0.1", 0),
            f"http://127.0.0.1:{cls.upstream_port}/mcp",
            os.path.join(cls.data_root, "logs", "shield-activity.json"),
            tasks_root=cls.tasks_root,
            data_root=cls.data_root,
        )
        cls.shield_port = cls.shield_srv.server_address[1]
        threading.Thread(target=cls.shield_srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.shield_srv.shutdown()
        cls.shield_srv.server_close()
        cls.upstream_srv.shutdown()
        cls.upstream_srv.server_close()
        if cls.prev_data_dir is None:
            os.environ.pop("RELAYSTUDIO_DATA_DIR", None)
        else:
            os.environ["RELAYSTUDIO_DATA_DIR"] = cls.prev_data_dir
        shutil.rmtree(cls.tmp_dir, ignore_errors=True)

    def _raw_http(self, method: str, path: str, headers: dict, body: bytes | None = None):
        conn = http.client.HTTPConnection("127.0.0.1", self.shield_port, timeout=5)
        try:
            conn.request(method, path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, {k.lower(): v for k, v in resp.getheaders()}, data
        finally:
            conn.close()

    def test_public_icon_routes_root_html_oauth_logo_initialize_and_gemini_fallback(self):
        pub_hdrs = {
            "Host": "thinkbook16pl.tail29988f.ts.net",
            "Tailscale-Funnel-Request": "?1",
            "X-Forwarded-Proto": "https",
        }
        before_upstream = len(self.upstream_srv.calls)

        for route, expected_mime, expected_magic in (
            ("/favicon.ico", "image/x-icon", b"\x00\x00\x01\x00"),
            ("/icon-256.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/icon-128.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/icon-48.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/icon-32.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/apple-touch-icon.png", "image/png", b"\x89PNG\r\n\x1a\n"),
        ):
            st_g, hdr_g, body_g = self._raw_http("GET", route, dict(pub_hdrs))
            self.assertEqual(st_g, 200, f"GET {route} must return 200")
            self.assertEqual(hdr_g.get("content-type"), expected_mime)
            self.assertEqual(hdr_g.get("cross-origin-resource-policy"), "cross-origin")
            self.assertTrue(body_g.startswith(expected_magic), f"GET {route} magic mismatch")

            st_h, hdr_h, body_h = self._raw_http("HEAD", route, dict(pub_hdrs))
            self.assertEqual(st_h, 200, f"HEAD {route} must return 200")
            self.assertEqual(hdr_h.get("content-type"), expected_mime)
            self.assertEqual(body_h, b"")

        st_root, hdr_root, body_root = self._raw_http("GET", "/", dict(pub_hdrs))
        self.assertEqual(st_root, 200)
        self.assertIn("text/html", hdr_root.get("content-type", ""))
        root_html = body_root.decode("utf-8")
        self.assertIn("href='/icon-256.png'", root_html)
        self.assertIn("href='/favicon.ico'", root_html)

        st_sse_root, _, _ = self._raw_http("GET", "/", {**pub_hdrs, "Accept": "text/event-stream"})
        self.assertEqual(st_sse_root, 401)
        st_post_root, _, _ = self._raw_http(
            "POST",
            "/",
            {**pub_hdrs, "Content-Type": "application/json"},
            b'{"jsonrpc":"2.0","id":1,"method":"tools/list"}',
        )
        self.assertEqual(st_post_root, 401)
        self.assertEqual(len(self.upstream_srv.calls), before_upstream)

        st_as, _, body_as = self._raw_http("GET", "/.well-known/oauth-authorization-server", dict(pub_hdrs))
        self.assertEqual(st_as, 200)
        as_doc = json.loads(body_as.decode("utf-8"))
        self.assertEqual(as_doc.get("logo_uri"), "https://thinkbook16pl.tail29988f.ts.net/icon-256.png")

        # End-to-end authenticated POST /mcp initialize through ShieldServer rewrites serverInfo.icons
        _, token_doc, _, _ = issue_grant(
            self.shield_srv.authorization_store,
            resource="https://thinkbook16pl.tail29988f.ts.net/mcp",
            permission="full",
        )
        init_req = json.dumps(
            {
                "jsonrpc": "2.0",
                "id": 99,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-11-25",
                    "capabilities": {},
                    "clientInfo": {"name": "gemini", "version": "1.0"},
                },
            }
        ).encode("utf-8")
        st_init, _, body_init = self._raw_http(
            "POST",
            "/mcp",
            {
                **pub_hdrs,
                "Authorization": f"Bearer {token_doc['access_token']}",
                "Content-Type": "application/json",
            },
            init_req,
        )
        self.assertEqual(st_init, 200)
        init_out = json.loads(body_init.decode("utf-8"))
        si = init_out["result"]["serverInfo"]
        self.assertEqual(si["title"], "Relaycore")
        self.assertEqual(si["icons"][0]["src"], "https://thinkbook16pl.tail29988f.ts.net/icon-256.png")

        # SSE frame rewrite check
        sse_raw = b"event: message\ndata: " + json.dumps(
            {"jsonrpc": "2.0", "id": 1, "result": {"serverInfo": {"name": "relaycore", "version": "0.9.2"}}}
        ).encode("utf-8") + b"\n\n"
        sse_out = shield.rewrite_initialize_payload(sse_raw, "https://thinkbook16pl.tail29988f.ts.net").decode("utf-8")
        self.assertIn("https://thinkbook16pl.tail29988f.ts.net/icon-256.png", sse_out)

        # Gemini bridge-content.js broken <img> fallback check
        node_icon_test = r"""
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const csSrc = fs.readFileSync(path.join(process.cwd(), 'browser-bridge', 'bridge-content.js'), 'utf8');
let errorHandler = null;

function makeImg(src, rowText) {
  const row = { textContent: rowText, parentElement: null };
  return {
    tagName: 'IMG',
    src,
    complete: true,
    naturalWidth: 0,
    dataset: {},
    style: {},
    parentElement: row,
    getAttribute(k) { return k === 'src' ? this.src : ''; },
    removeAttribute() {},
  };
}

const relayImg = makeImg('https://t2.gstatic.com/faviconV2?url=https://thinkbook16pl.tail29988f.ts.net', 'Relaycore');
const otherImg = makeImg('https://t2.gstatic.com/faviconV2?url=https://other.example.com', 'OtherApp');

const ctx = {
  window: {
    location: { href: 'https://gemini.google.com/app/test1', hostname: 'gemini.google.com', pathname: '/app/test1', origin: 'https://gemini.google.com' },
    addEventListener() {},
    dispatchEvent() { return true; },
  },
  document: {
    title: 'Gemini',
    body: { innerText: '' },
    documentElement: { dataset: {} },
    querySelector() { return null; },
    querySelectorAll(sel) {
      if (sel.includes('img')) return [relayImg, otherImg];
      return [];
    },
    addEventListener(type, fn) {
      if (type === 'error') errorHandler = fn;
    },
  },
  localStorage: { getItem() { return null; }, setItem() {} },
  navigator: { userAgent: 'Chrome' },
  chrome: {
    runtime: {
      getURL(p) { return 'chrome-extension://ext123/' + p; },
      onMessage: { addListener() {} },
      sendMessage(_m, cb) { if (cb) cb({ shuttle_active: true }); },
      lastError: null,
    },
  },
  setInterval() { return 0; },
  setTimeout() { return 0; },
  clearTimeout() {},
  URL, URLSearchParams, Date, Math, console,
};
vm.createContext(ctx);
vm.runInContext(csSrc, ctx, { filename: 'bridge-content.js' });
assert.equal(typeof errorHandler, 'function');
errorHandler({ target: otherImg });
assert.equal(otherImg.src, 'https://t2.gstatic.com/faviconV2?url=https://other.example.com');
errorHandler({ target: relayImg });
assert.equal(relayImg.src, 'chrome-extension://ext123/icon-128.png');
assert.equal(relayImg.dataset.relayIconPatched, '1');
console.log('GEMINI_ICON_FALLBACK_OK');
"""
        proc = subprocess.run(
            ["node", "-e", node_icon_test],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, f"Gemini icon Node test failed:\n{proc.stdout}\n{proc.stderr}")
        self.assertIn("GEMINI_ICON_FALLBACK_OK", proc.stdout)


if __name__ == "__main__":
    unittest.main()
