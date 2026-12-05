#!/usr/bin/env python3
"""Bounded, redacted public MCP acceptance client (Python standard library only).

Manual maintenance command, never imported by periodic tunnel health checks.
The default run performs discovery only; --bearer-env or --authorize is required
to make an authenticated, explicitly read-only call. --authorize uses a browser
and the actual owner's approval, never a headless approval shortcut.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import json
import os
import secrets
import socket
import sys
import threading
import time
import urllib.parse
import webbrowser
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

LEGACY_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
READ_ONLY_TOOLS = ("relaycore_context", "workspace_context", "read_file", "list_dir", "search_text")
STAGES = ("endpoint", "resource_discovery", "identity_discovery", "registration",
          "owner_consent", "callback", "token_exchange", "initialize",
          "tools_list", "read_only_call")
MAX_RESPONSE = 2 * 1024 * 1024


class ProbeError(Exception):
    """Only controlled error codes are included in reports."""
    def __init__(self, code: str):
        self.code = code
        super().__init__(code)


@dataclass
class Reply:
    status: int
    headers: dict
    value: object


def _origin(url: str) -> str:
    p = urllib.parse.urlsplit(url)
    return urllib.parse.urlunsplit((p.scheme, p.netloc, "", "", ""))


def _validate_url(url: str) -> None:
    try:
        p = urllib.parse.urlsplit(url)
        port = p.port
    except ValueError:
        raise ProbeError("invalid_endpoint") from None
    if not p.hostname or p.username or p.password or p.fragment:
        raise ProbeError("invalid_endpoint")
    loopback = p.hostname in ("127.0.0.1", "::1", "localhost")
    if p.scheme != "https" and not (p.scheme == "http" and loopback):
        raise ProbeError("https_required_except_loopback")
    if port is not None and not 0 < port < 65536:
        raise ProbeError("invalid_endpoint")


class Transport:
    def __init__(self, deadline: float):
        self.deadline = deadline

    def remaining(self) -> float:
        remain = self.deadline - time.monotonic()
        if remain <= 0:
            raise ProbeError("deadline_exceeded")
        return remain

    def _set_remaining_timeout(self, conn, response):
        remaining = min(20, self.remaining())
        # HTTPConnection detaches a Connection: close response from conn.sock.
        raw = getattr(getattr(response, "fp", None), "raw", None)
        sock = conn.sock or getattr(raw, "_sock", None)
        if sock:
            sock.settimeout(remaining)

    def request(self, method: str, url: str, *, headers=None, document=None,
                form=None, rpc_id=None) -> Reply:
        _validate_url(url)
        p = urllib.parse.urlsplit(url)
        body = None
        hs = {"Accept": "application/json, text/event-stream", **(headers or {})}
        if document is not None:
            body = json.dumps(document).encode("utf-8")
            hs["Content-Type"] = "application/json"
        elif form is not None:
            body = urllib.parse.urlencode(form).encode("ascii")
            hs["Content-Type"] = "application/x-www-form-urlencoded"
        cls = http.client.HTTPSConnection if p.scheme == "https" else http.client.HTTPConnection
        conn = cls(p.hostname, p.port, timeout=min(20, self.remaining()))
        try:
            path = urllib.parse.urlunsplit(("", "", p.path or "/", p.query, ""))
            conn.request(method, path, body=body, headers=hs)
            response = conn.getresponse()
            rh = {k.lower(): v for k, v in response.getheaders()}
            ctype = rh.get("content-type", "").split(";")[0].strip().lower()
            if method == "HEAD":
                return Reply(response.status, rh, None)
            if rpc_id is not None and ctype == "text/event-stream":
                value = self._read_sse(response, conn, rpc_id)
                return Reply(response.status, rh, value)
            data = bytearray()
            while len(data) <= MAX_RESPONSE:
                self._set_remaining_timeout(conn, response)
                chunk = response.read1(min(65536, MAX_RESPONSE + 1 - len(data)))
                if not chunk:
                    break
                data.extend(chunk)
            if len(data) > MAX_RESPONSE:
                raise ProbeError("response_too_large")
            if not data:
                value = None
            else:
                try:
                    value = json.loads(data)
                except (ValueError, UnicodeDecodeError):
                    value = None  # never return or log arbitrary HTML/error bodies
            return Reply(response.status, rh, value)
        except (socket.timeout, TimeoutError):
            raise ProbeError("request_timeout") from None
        except (OSError, http.client.HTTPException):
            raise ProbeError("transport_failed") from None
        finally:
            conn.close()

    def _read_sse(self, response, conn, rpc_id):
        data, size = [], 0
        while size <= MAX_RESPONSE:
            self._set_remaining_timeout(conn, response)
            line = response.readline(MAX_RESPONSE - size + 1)
            if not line:
                raise ProbeError("sse_response_missing")
            size += len(line)
            if size > MAX_RESPONSE:
                break
            line = line.rstrip(b"\r\n")
            if not line:
                if data:
                    try:
                        obj = json.loads(b"\n".join(data))
                    except (ValueError, UnicodeDecodeError):
                        raise ProbeError("invalid_sse_json") from None
                    if isinstance(obj, dict) and obj.get("id") == rpc_id:
                        return obj
                data = []
            elif line.startswith(b"data:"):
                data.append(line[5:].lstrip(b" "))
        raise ProbeError("response_too_large")


class MCPAcceptance:
    def __init__(self, url: str, *, timeout=30.0, versions=LEGACY_VERSIONS,
                 read_tool="relaycore_context", arguments=None, trusted_auth_origins=(),
                 evidence_kind="manual_standard_client", transport=None):
        _validate_url(url)
        if urllib.parse.urlsplit(url).query:
            raise ProbeError("mcp_url_must_not_include_query")
        if read_tool not in READ_ONLY_TOOLS:
            raise ProbeError("tool_not_in_read_only_allowlist")
        if not versions or any(v not in LEGACY_VERSIONS for v in versions):
            raise ProbeError("unsupported_protocol_family")
        if not isinstance(arguments or {}, dict):
            raise ProbeError("arguments_must_be_object")
        self.url = url
        self.versions = tuple(versions)
        self.read_tool = read_tool
        self.arguments = arguments or {}
        self.allowed_origins = {_origin(url), *trusted_auth_origins}
        self.transport = transport or Transport(time.monotonic() + timeout)
        self.session = ""
        self.version = ""
        self._id = 0
        self.report = {"schema_version": 1, "evidence_kind": evidence_kind,
                       "external_platform_verified": False,
                       "protocol_family": "initialization_based",
                       "stages": {s: {"status": "not_run"} for s in STAGES}}

    def mark(self, stage, status, **details):
        self.report["stages"][stage] = {"status": status, **details}

    def _metadata_url(self, url):
        _validate_url(url)
        if _origin(url) not in self.allowed_origins:
            raise ProbeError("authorization_origin_not_explicitly_trusted")
        return url

    def discover(self):
        self._stage = "endpoint"
        head = self.transport.request("HEAD", self.url)
        if head.status not in (200, 204, 401, 405):
            raise ProbeError("unexpected_endpoint_status")
        self.mark("endpoint", "pass", http_status=head.status, path="local_client_path")
        self._stage = "resource_discovery"
        # RFC9728 endpoint path first, root fallback only for a missing document.
        path = urllib.parse.urlsplit(self.url).path.rstrip("/")
        root = _origin(self.url)
        candidates = [root + "/.well-known/oauth-protected-resource" + path,
                      root + "/.well-known/oauth-protected-resource"]
        reply = self.transport.request("GET", candidates[0])
        if reply.status == 404 and candidates[1] != candidates[0]:
            reply = self.transport.request("GET", candidates[1])
        resource = reply.value
        if reply.status != 200 or not isinstance(resource, dict):
            raise ProbeError("resource_metadata_unavailable")
        if resource.get("resource") != self.url:
            raise ProbeError("resource_identifier_mismatch")
        issuers = resource.get("authorization_servers") or []
        if not isinstance(issuers, list) or not issuers or not isinstance(issuers[0], str):
            raise ProbeError("authorization_server_missing")
        issuer = self._metadata_url(issuers[0])
        self.mark("resource_discovery", "pass", resource_matches=True)
        self._stage = "identity_discovery"
        ip = urllib.parse.urlsplit(issuer)
        discovery = _origin(issuer) + "/.well-known/oauth-authorization-server" + ip.path.rstrip("/")
        meta_reply = self.transport.request("GET", discovery)
        meta = meta_reply.value
        if meta_reply.status != 200 or not isinstance(meta, dict):
            raise ProbeError("authorization_metadata_unavailable")
        if meta.get("issuer") != issuer:
            raise ProbeError("issuer_mismatch")
        for key in ("authorization_endpoint", "token_endpoint"):
            if not isinstance(meta.get(key), str):
                raise ProbeError("authorization_endpoint_missing")
            self._metadata_url(meta[key])
        if "S256" not in (meta.get("code_challenge_methods_supported") or []):
            raise ProbeError("pkce_s256_not_advertised")
        if "code" not in (meta.get("response_types_supported") or []):
            raise ProbeError("authorization_code_not_advertised")
        self.mark("identity_discovery", "pass", pkce="S256")
        return meta

    def authorize(self, meta, redirect_uri, consent: Callable[[str, float], str]):
        self._stage = "registration"
        endpoint = meta.get("registration_endpoint")
        if not isinstance(endpoint, str):
            raise ProbeError("dynamic_registration_unavailable")
        reg = self.transport.request("POST", self._metadata_url(endpoint), document={
            "client_name": "Relay Studio acceptance client",
            "redirect_uris": [redirect_uri], "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"], "scope": "mcp offline_access"})
        if reg.status != 201 or not isinstance(reg.value, dict) or not reg.value.get("client_id"):
            raise ProbeError("registration_failed")
        cid = reg.value["client_id"]
        if reg.value.get("token_endpoint_auth_method", "none") != "none":
            raise ProbeError("public_client_auth_not_supported")
        self.mark("registration", "pass")
        verifier = secrets.token_urlsafe(48)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode("ascii")).digest()).rstrip(b"=").decode("ascii")
        state = secrets.token_urlsafe(24)
        query = urllib.parse.urlencode({"client_id": cid, "redirect_uri": redirect_uri,
            "response_type": "code", "code_challenge_method": "S256",
            "code_challenge": challenge, "state": state, "resource": self.url,
            "scope": "mcp offline_access"})
        sep = "&" if urllib.parse.urlsplit(meta["authorization_endpoint"]).query else "?"
        self._stage = "owner_consent"
        callback_url = consent(meta["authorization_endpoint"] + sep + query, self.transport.remaining())
        self.mark("owner_consent", "pass", evidence="authorization_server_callback")
        self._stage = "callback"
        callback, expected = urllib.parse.urlsplit(callback_url), urllib.parse.urlsplit(redirect_uri)
        if (callback.scheme, callback.netloc, callback.path) != (expected.scheme, expected.netloc, expected.path) or callback.fragment:
            raise ProbeError("callback_target_mismatch")
        q = urllib.parse.parse_qs(callback.query)
        if len(q.get("state", [])) != 1 or not secrets.compare_digest(q["state"][0], state):
            raise ProbeError("callback_state_mismatch")
        if q.get("error"):
            raise ProbeError("owner_denied_or_request_expired")
        if len(q.get("code", [])) != 1:
            raise ProbeError("authorization_code_missing")
        self.mark("callback", "pass", state_verified=True)
        self._stage = "token_exchange"
        token = self.transport.request("POST", meta["token_endpoint"], form={
            "grant_type": "authorization_code", "client_id": cid,
            "redirect_uri": redirect_uri, "code": q["code"][0], "code_verifier": verifier,
            "resource": self.url})
        if token.status != 200 or not isinstance(token.value, dict):
            raise ProbeError("token_exchange_failed")
        if str(token.value.get("token_type", "")).lower() != "bearer" or not token.value.get("access_token"):
            raise ProbeError("invalid_access_token_response")
        self.mark("token_exchange", "pass")
        return token.value["access_token"]

    def rpc(self, method, token, params=None, notify=False):
        self._id += 1
        doc = {"jsonrpc": "2.0", "method": method, "params": params or {}}
        if not notify:
            doc["id"] = self._id
        headers = {"Authorization": "Bearer " + token}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        if self.version:
            headers["MCP-Protocol-Version"] = self.version
        reply = self.transport.request("POST", self.url, headers=headers, document=doc,
                                       rpc_id=None if notify else self._id)
        if reply.status not in ((200, 202, 204) if notify else (200,)):
            raise ProbeError("mcp_http_" + str(reply.status))
        if notify:
            return None
        if not isinstance(reply.value, dict) or reply.value.get("jsonrpc") != "2.0" or reply.value.get("id") != self._id:
            raise ProbeError("mcp_invalid_envelope")
        if "error" in reply.value:
            raise ProbeError("mcp_protocol_error")
        if "result" not in reply.value:
            raise ProbeError("mcp_result_missing")
        self.session = reply.headers.get("mcp-session-id", self.session)
        return reply.value["result"]

    def verify_mcp(self, token):
        self._stage = "initialize"
        result = self.rpc("initialize", token, {"protocolVersion": self.versions[0],
            "capabilities": {}, "clientInfo": {"name": "RelayStudioAcceptance", "version": "1.0"}})
        if not isinstance(result, dict) or result.get("protocolVersion") not in self.versions:
            raise ProbeError("no_supported_protocol_version")
        self.version = result["protocolVersion"]
        self.rpc("notifications/initialized", token, notify=True)
        self.mark("initialize", "pass", protocol_version=self.version)
        self._stage = "tools_list"
        tools, seen = [], set()
        cursor = None
        for _ in range(20):
            result = self.rpc("tools/list", token, {"cursor": cursor} if cursor else {})
            if not isinstance(result, dict) or not isinstance(result.get("tools"), list):
                raise ProbeError("invalid_tools_list")
            tools.extend(result["tools"])
            cursor = result.get("nextCursor")
            if not cursor:
                break
            if not isinstance(cursor, str) or cursor in seen:
                raise ProbeError("invalid_tools_cursor")
            seen.add(cursor)
        else:
            raise ProbeError("tool_pagination_limit")
        chosen = [t for t in tools if isinstance(t, dict) and t.get("name") == self.read_tool]
        if len(chosen) != 1 or not isinstance(chosen[0].get("inputSchema"), dict):
            raise ProbeError("read_only_tool_missing_or_invalid")
        self.mark("tools_list", "pass", tool_count=len(tools))
        self._stage = "read_only_call"
        result = self.rpc("tools/call", token, {"name": self.read_tool, "arguments": self.arguments})
        if not isinstance(result, dict) or result.get("isError") is True:
            raise ProbeError("read_only_tool_failed")
        if not isinstance(result.get("content"), list) and not isinstance(result.get("structuredContent"), dict):
            raise ProbeError("invalid_tool_result")
        self.mark("read_only_call", "pass", tool=self.read_tool,
                  evidence="response_from_selected_read_only_tool")

    def run(self, *, bearer=None, redirect_uri=None, consent=None):
        try:
            meta = self.discover()
            if consent is not None:
                bearer = self.authorize(meta, redirect_uri, consent)
            if bearer:
                self.verify_mcp(bearer)
            else:
                self.report["reason"] = "authorization_not_requested"
        except ProbeError as exc:
            self.mark(getattr(self, "_stage", "endpoint"), "fail", error=exc.code)
        except Exception:
            # URLs, tokens, callback parameters and tool payloads must not escape.
            self.mark(getattr(self, "_stage", "endpoint"), "fail", error="unexpected_client_error")
        statuses = [v["status"] for v in self.report["stages"].values()]
        self.report["status"] = "fail" if "fail" in statuses else (
            "pass" if self.report["stages"]["read_only_call"]["status"] == "pass" else "not_run")
        return self.report


class InteractiveCallback:
    """Explicit manual CLI flow; no local control-plane or automatic approval."""
    def __enter__(self):
        self.event, self.callback = threading.Event(), ""
        owner = self
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_GET(self):
                if urllib.parse.urlsplit(self.path).path != "/callback":
                    self.send_error(404)
                    return
                owner.callback = owner.redirect_uri + "?" + urllib.parse.urlsplit(self.path).query
                payload = b"Authorization callback received. Return to the terminal."
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                owner.event.set()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.redirect_uri = f"http://127.0.0.1:{self.server.server_address[1]}/callback"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self
    def __call__(self, authorization_url, remaining):
        if not webbrowser.open(authorization_url, new=1):
            raise ProbeError("browser_launch_failed")
        if not self.event.wait(min(remaining, 180)):
            raise ProbeError("owner_consent_timeout")
        return self.callback
    def __exit__(self, *args):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--read-tool", choices=READ_ONLY_TOOLS, default="relaycore_context")
    parser.add_argument("--arguments-json", default="{}")
    parser.add_argument("--protocol-versions", default=",".join(LEGACY_VERSIONS))
    parser.add_argument("--trust-authorization-origin", action="append", default=[])
    parser.add_argument("--report")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--bearer-env", help="Read an existing token from this environment variable; never logs it")
    group.add_argument("--authorize", action="store_true", help="Open the real owner's consent page once")
    args = parser.parse_args()
    try:
        probe = MCPAcceptance(args.url, timeout=max(1, min(600, args.timeout)),
            versions=tuple(args.protocol_versions.split(",")), read_tool=args.read_tool,
            arguments=json.loads(args.arguments_json),
            trusted_auth_origins=args.trust_authorization_origin)
        if args.authorize:
            with InteractiveCallback() as callback:
                result = probe.run(redirect_uri=callback.redirect_uri, consent=callback)
        else:
            token = os.environ.get(args.bearer_env) if args.bearer_env else None
            if args.bearer_env and not token:
                raise ProbeError("bearer_environment_variable_empty")
            result = probe.run(bearer=token)
    except (ProbeError, ValueError) as exc:
        result = {"status": "fail", "error": exc.code if isinstance(exc, ProbeError) else "invalid_arguments",
                  "external_platform_verified": False}
    rendered = json.dumps(result, ensure_ascii=False, indent=2)
    if args.report:
        Path(args.report).write_text(rendered + "\n", encoding="utf-8")
    print(rendered)
    return 1 if result["status"] == "fail" else (0 if result["status"] == "pass" else 2)


if __name__ == "__main__":
    sys.exit(main())
