"""HTTP adapter for Relay Studio public OAuth and local consent.

Only the local consent page and token-authenticated Studio control routes may
record decisions. Public status polling holds an unguessable request capability
and never grants access by itself.
"""
from __future__ import annotations

import base64
import html
from http.cookies import SimpleCookie
import json
import os
import secrets
import threading
import time
import urllib.parse

from RelayAuthorization import AuthorizationError, AuthorizationStore, SCOPES

CONSENT_PATH = "/studio/oauth/consent"
MANAGEMENT_PATHS = frozenset(("/studio/oauth/pending", "/studio/oauth/grants", "/studio/oauth/decision", "/studio/oauth/revoke"))
LOG_LOCK = threading.Lock()


class AuthorizationHTTPMixin:
    def _authorization_store(self):
        return self.server.authorization_store

    def _auth_error(self, exc):
        self._log_oauth_event("authorization_rejected", {"error": exc.code})
        self._send_json(exc.status, exc.payload(), extra_headers={"Cache-Control": "no-store", "Pragma": "no-cache"},
                        head_only=getattr(self, "command", "") == "HEAD")

    def _auth_params(self, body=False):
        parsed = urllib.parse.urlsplit(self.path)
        pairs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        if body:
            raw = self._read_request_body(default=b"", max_bytes=65536, raise_on_error=True)
            ctype = str(self.headers.get("Content-Type", "")).split(";", 1)[0].lower()
            try:
                if ctype == "application/json":
                    doc = json.loads(raw)
                    if not isinstance(doc, dict) or any(not isinstance(v, (str, int, bool, list)) for v in doc.values()):
                        raise ValueError()
                    return doc
                if ctype != "application/x-www-form-urlencoded":
                    raise ValueError()
                posted = urllib.parse.parse_qs(raw.decode("utf-8"), keep_blank_values=True)
                if any(k in pairs for k in posted):
                    raise ValueError()
                pairs.update(posted)
            except (ValueError, UnicodeError):
                raise AuthorizationError("invalid_request", "Malformed authorization parameters.")
        if any(len(v) != 1 for v in pairs.values()):
            raise AuthorizationError("invalid_request", "Duplicate authorization parameters are not allowed.")
        return {k: v[0] for k, v in pairs.items()}

    def _auth_send_html(self, body, nonce=""):
        style = (
            ":root{color-scheme:dark}"
            "*{box-sizing:border-box}"
            "body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;"
            "font:15px/1.65 -apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC','Microsoft YaHei',sans-serif;"
            "color:#e6edf6;background:radial-gradient(900px 520px at 50% -10%,rgba(59,130,246,.16),transparent 62%),#0b0f17}"
            "main{width:min(540px,100%);background:rgba(19,26,38,.94);border:1px solid #243248;border-radius:16px;"
            "padding:28px 30px;box-shadow:0 24px 64px rgba(0,0,0,.52)}"
            ".brand{display:inline-flex;align-items:center;gap:8px;padding:4px 10px;border-radius:999px;"
            "background:rgba(59,130,246,.12);border:1px solid rgba(59,130,246,.32);color:#93c5fd;font-size:12px;font-weight:600;margin-bottom:14px}"
            ".brand-dot{width:7px;height:7px;border-radius:50%;background:#3b82f6;box-shadow:0 0 8px #3b82f6}"
            "h1{margin:0 0 12px;font-size:21px;line-height:1.35;font-weight:650;color:#f3f7fc}"
            "p{margin:10px 0;color:#b8c4d6}"
            ".meta-card{margin:14px 0 16px;padding:12px 14px;border-radius:12px;background:#0e1420;border:1px solid #202c40}"
            ".meta-row{display:flex;justify-content:space-between;gap:12px;font-size:13.5px}"
            ".meta-label{color:#8192ab}.meta-val{color:#eef3fa;font-weight:600;overflow-wrap:anywhere}"
            ".status-box{margin-top:18px;padding:12px 14px;border-radius:12px;background:rgba(59,130,246,.08);"
            "border:1px solid rgba(59,130,246,.24);color:#cfe2ff;font-size:14px;font-weight:500}"
            ".status-box.ok{background:rgba(16,185,129,.12);border-color:rgba(16,185,129,.35);color:#a7f3d0}"
            ".status-box.warn{background:rgba(245,158,11,.12);border-color:rgba(245,158,11,.35);color:#fde68a}"
            ".status-box.err{background:rgba(239,68,68,.12);border-color:rgba(239,68,68,.35);color:#fecaca}"
            ".hint{font-size:13px;color:#8192ab;margin-top:12px}"
            ".actions{margin-top:16px;display:flex;gap:10px;align-items:center;flex-wrap:wrap}"
            ".hidden{display:none}"
            "label{display:block;margin:16px 0;color:#d6e0ee}"
            "select,button{font:inherit;padding:9px 14px;border-radius:10px;border:1px solid #2a3a54;background:#101827;color:#eef3fa;cursor:pointer}"
            "button{background:#2563eb;border-color:#3b82f6;font-weight:600;margin-right:10px}"
            "button.secondary{background:#162032;border-color:#2c3d59;color:#cbd5e1}"
            "small{overflow-wrap:anywhere;color:#8192ab}code{overflow-wrap:anywhere;color:#93c5fd}"
        )
        page = ("<!doctype html><html lang='zh-CN'><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
                "<link rel='icon' type='image/png' sizes='256x256' href='/icon-256.png'>"
                "<link rel='icon' type='image/png' sizes='32x32' href='/icon-32.png'>"
                "<link rel='shortcut icon' href='/favicon.ico'>"
                "<title>Relay Studio 授权</title><style>" + style + "</style><main>" + body + "</main></html>")
        payload = page.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'; script-src 'nonce-" + nonce +
                         "'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        cookie = getattr(self, "_consent_set_cookie", "")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self._apply_connection_header()
        self.end_headers()
        self.wfile.write(payload)

    def _auth_redirect(self, location):
        self.send_response(303)
        self.send_header("Location", location)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Pragma", "no-cache")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Length", "0")
        self._apply_connection_header()
        self.end_headers()

    def _owner_token_available(self):
        if str(getattr(self.server, "studio_local_token", "") or "").strip() or str(os.environ.get("RELAYSTUDIO_LOCAL_TOKEN", "")).strip():
            return True
        try:
            with open(os.path.join(self.server.data_root, "studio-local.token"), encoding="utf-8-sig") as fh:
                return bool(fh.read(8192).strip())
        except OSError:
            return False

    def _auth_control_guard(self, browser=False):
        parsed = urllib.parse.urlsplit(self.path)
        if not self.headers.get("Host"):
            self._send_json(403, {"ok": False, "error": "forbidden_host"})
            return False
        if not browser and not self._owner_token_available():
            self._send_json(503, {"ok": False, "error": "local_authorization_unavailable"})
            return False
        return self._check_local_control_plane_guard(parsed, require_studio_token=not browser)

    def _dispatch_authorization(self):
        path = urllib.parse.urlsplit(self.path).path.rstrip("/") or "/"
        if path not in MANAGEMENT_PATHS and path not in (CONSENT_PATH, "/studio/oauth/complete", "/oauth/result", "/oauth/revoke", "/revoke"):
            return False
        try:
            if path == CONSENT_PATH:
                if not self._auth_control_guard(browser=True):
                    return True
                self._handle_local_consent()
            elif path == "/studio/oauth/complete":
                if not self._auth_control_guard(browser=True):
                    return True
                if self.command != "GET":
                    self._send_json(405, {"error": "method_not_allowed"})
                    return True
                params = self._auth_params()
                result = self._authorization_store().complete(str(params.get("request_id", "")), str(params.get("completion_token", "")))
                self._auth_redirect(result["redirect_uri"])
            elif path in MANAGEMENT_PATHS:
                if not self._auth_control_guard():
                    return True
                store = self._authorization_store()
                if self.command == "GET" and path == "/studio/oauth/pending":
                    self._send_json(200, {"ok": True, "requests": store.pending()}, {"Cache-Control": "no-store"})
                elif self.command == "GET" and path == "/studio/oauth/grants":
                    self._send_json(200, {"ok": True, "grants": store.grants()}, {"Cache-Control": "no-store"})
                elif self.command == "POST" and path == "/studio/oauth/decision":
                    form = self._auth_params(body=True)
                    result = store.decide(str(form.get("request_id", "")), str(form.get("decision", "")),
                                          str(form.get("permission", "read")), str(form.get("lifetime", "7d")))
                    self._log_oauth_event("consent_decided", {"request_id": result["request_id"], "status": result["status"]})
                    completion = result.pop("completion_token")
                    result["continue_url"] = "http://127.0.0.1:" + str(self.server.server_address[1]) + "/studio/oauth/complete?" + urllib.parse.urlencode(
                        {"request_id": result["request_id"], "completion_token": completion})
                    self._send_json(200, result, {"Cache-Control": "no-store"})
                elif self.command == "POST" and path == "/studio/oauth/revoke":
                    form = self._auth_params(body=True)
                    result = store.revoke(str(form.get("grant_id", "")))
                    self._log_oauth_event("grant_revoked", {"grant_id": result["grant_id"]})
                    self._send_json(200, result, {"Cache-Control": "no-store"})
                else:
                    self._send_json(405, {"error": "method_not_allowed"})
            elif path == "/oauth/result" and self.command == "GET":
                params = self._auth_params()
                result = self._authorization_store().result(str(params.get("request_id", "")), str(params.get("poll_token", "")))
                self._send_json(200, result, {"Cache-Control": "no-store", "Referrer-Policy": "no-referrer"})
            elif path in ("/oauth/revoke", "/revoke") and self.command == "POST":
                self._emit_public_ingress("/oauth/revoke")
                form = self._auth_params(body=True)
                method, secret = self._auth_client_credentials(form)
                self._authorization_store().revoke_token(form, method, secret)
                self._send_json(200, {}, {"Cache-Control": "no-store"})
            else:
                self._send_json(405, {"error": "method_not_allowed"})
        except AuthorizationError as exc:
            self._auth_error(exc)
        except (ValueError, UnicodeError):
            self._auth_error(AuthorizationError("invalid_request", "Malformed authorization request."))
        return True

    def _handle_local_consent(self):
        store = self._authorization_store()
        params = self._auth_params(body=self.command == "POST")
        rid, poll = str(params.get("request_id", "")), str(params.get("poll_token", ""))
        if self.command == "GET":
            request, browser, csrf = store.bind_browser(rid, poll)
            self._consent_set_cookie = "RSOAuthConsent=" + browser + "; HttpOnly; SameSite=Strict; Path=" + CONSENT_PATH + "; Max-Age=300"
            esc = html.escape
            hidden = "".join("<input type='hidden' name='" + name + "' value='" + esc(value, quote=True) + "'>"
                             for name, value in (("request_id", rid), ("poll_token", poll), ("csrf", csrf)))
            body = ("<h1>允许此应用访问 Relay Studio？</h1><p>应用名称：" + esc(request["client_name"]) +
                    "</p><small>应用名称由客户端提供，请核对客户端身份：<br>" + esc(request["client_id"]) +
                    "<br>目标服务：" + esc(request["resource"]) + "</small><form method='post' action='" + CONSENT_PATH + "'>" + hidden +
                    "<label>权限范围 <select name='permission'><option value='read'>只读</option><option value='daily'>日常操作</option>"
                    "<option value='full'>完整管理</option></select></label>"
                    "<p>只读与日常操作限定本机默认工作区，不能读取授权密钥或宿主管理配置。日常操作可编辑普通工作文件。完整管理允许在本机执行命令、修改文件及管理服务，请仅授予信任的应用。</p>"
                    "<p>日常浏览器操作限本授权新建的浏览器，支持导航和查看。通用点击、填写和键盘操作需完整管理。</p><label>有效期限 <select name='lifetime'><option value='connection'>本次连接</option><option value='1h'>1 小时</option>"
                    "<option value='24h'>24 小时</option><option value='7d' selected>7 天</option><option value='long_term'>长期有效</option></select></label>"
                    "<p>平台断开连接不一定通知 Relay Studio；可随时在“已授权应用”撤销。本次连接与长期授权在明确撤销前有效。</p>"
                    "<button name='decision' value='deny'>拒绝</button><button name='decision' value='allow'>允许</button></form>")
            self._auth_send_html(body)
        elif self.command == "POST":
            expected_origin = "http://" + str(self.headers.get("Host") or "")
            if self.headers.get("Origin") != expected_origin:
                raise AuthorizationError("access_denied", "Consent must be submitted from its local page.", 403)
            cookie = SimpleCookie()
            cookie.load(self.headers.get("Cookie", ""))
            browser = cookie.get("RSOAuthConsent")
            if browser is None:
                raise AuthorizationError("access_denied", "Local consent session is missing.", 403)
            store.request_for_browser(rid, poll)
            result = store.decide(rid, str(params.get("decision", "")), str(params.get("permission", "read")),
                                  str(params.get("lifetime", "7d")), browser.value, str(params.get("csrf", "")))
            self._log_oauth_event("browser_consent_decided", {"request_id": rid, "status": result["status"]})
            self._auth_redirect(store.complete(rid, result["completion_token"])["redirect_uri"])
        else:
            self._send_json(405, {"error": "method_not_allowed"})

    def _log_oauth_event(self, event, detail=None):
        try:
            data_root = getattr(self.server, "data_root", "")
            if not data_root:
                return
            path = os.path.join(data_root, "logs", "oauth-shim.log")
            os.makedirs(os.path.dirname(path), exist_ok=True)
            entry = {"time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "event": str(event)[:80],
                     "method": getattr(self, "command", ""), "path": urllib.parse.urlsplit(getattr(self, "path", "")).path}
            for key in ("client_id", "request_id", "grant_id", "status", "error", "grant_type", "stage"):
                if detail and key in detail:
                    entry[key] = str(detail[key])[:180]
            with LOG_LOCK:
                if os.path.exists(path) and os.path.getsize(path) >= 1024 * 1024:
                    os.replace(path, path + ".1")
                with open(path, "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except OSError:
            pass

    def _emit_public_ingress(self, endpoint: str):
        hook = getattr(self, "_note_public_ingress", None)
        if callable(hook):
            try:
                hook(endpoint)
            except Exception:
                pass

    def _emit_oauth_pending_wake(self, request_row):
        hook = getattr(self, "_on_oauth_authorize_pending", None)
        if callable(hook):
            try:
                hook(request_row)
            except Exception:
                pass

    def _handle_oauth_protected_resource(self, head_only=False):
        self._emit_public_ingress("/.well-known/oauth-protected-resource")
        base = self._resolve_public_base_url()
        self._log_oauth_event("protected_resource_metadata")
        self._send_json(200, {"resource": base + "/mcp", "authorization_servers": [base],
                             "bearer_methods_supported": ["header"], "scopes_supported": sorted(SCOPES)}, head_only=head_only)

    def _handle_oauth_authorization_server(self, head_only=False):
        self._emit_public_ingress("/.well-known/oauth-authorization-server")
        base = self._resolve_public_base_url()
        self._log_oauth_event("authorization_server_metadata")
        self._send_json(200, {"issuer": base, "authorization_endpoint": base + "/oauth/authorize",
                             "token_endpoint": base + "/oauth/token", "registration_endpoint": base + "/oauth/register",
                             "revocation_endpoint": base + "/oauth/revoke", "response_types_supported": ["code"],
                             "logo_uri": base + "/icon-256.png",
                             "grant_types_supported": ["authorization_code", "refresh_token"],
                             "token_endpoint_auth_methods_supported": ["client_secret_post", "client_secret_basic", "none"],
                             "code_challenge_methods_supported": ["S256"], "scopes_supported": sorted(SCOPES)}, head_only=head_only)

    def _handle_oauth_register(self):
        self._emit_public_ingress("/oauth/register")
        try:
            if str(self.headers.get("Content-Type", "")).split(";", 1)[0] != "application/json":
                raise AuthorizationError("invalid_request", "Client registration requires JSON.")
            result = self._authorization_store().register(self._auth_params(body=True))
            self._log_oauth_event("client_registered", {"client_id": result["client_id"]})
            self._send_json(201, result, {"Cache-Control": "no-store", "Pragma": "no-cache"})
        except AuthorizationError as exc:
            self._auth_error(exc)
        except (ValueError, UnicodeError):
            self._auth_error(AuthorizationError("invalid_request", "Malformed client registration."))

    def _handle_oauth_authorize(self, method="GET"):
        self._emit_public_ingress("/oauth/authorize")
        try:
            params = self._auth_params(body=method == "POST")
            request = self._authorization_store().begin(params, self._resolve_public_base_url() + "/mcp")
            self._log_oauth_event("authorization_pending", {"request_id": request["request_id"], "client_id": request["client_id"]})
            query = urllib.parse.urlencode({"request_id": request["request_id"], "poll_token": request["poll_token"]})
            local_url = "http://127.0.0.1:" + str(self.server.server_address[1]) + CONSENT_PATH + "?" + query
            if request["platform"] == "chatgpt":
                self._auth_redirect(local_url)
                return
            self._emit_oauth_pending_wake(request)
            nonce = secrets.token_urlsafe(24)
            result_url = "/oauth/result?" + query
            encoded_url = json.dumps(result_url).replace("<", "\\u003c")
            body = (
                "<div class='brand'><span class='brand-dot'></span>Relay Studio 桌面授权</div>"
                "<h1>请在 Relay Studio 中确认授权</h1>"
                "<div class='meta-card'><div class='meta-row'><span class='meta-label'>请求连接的应用</span>"
                "<span class='meta-val'>" + html.escape(request["client_name"]) + "</span></div></div>"
                "<p>本机 Relay Studio 桌面窗口已自动唤起。确认允许后，本页面将自动完成并返回原平台。</p>"
                "<div id='status' class='status-box'>等待在 Relay Studio 桌面端确认授权…</div>"
                "<p class='hint'>如未自动弹出窗口，可点击任务栏或系统托盘中的 Relay Studio 图标。请求 5 分钟内有效。</p>"
                "<div class='actions'><button type='button' id='closeBtn' class='secondary hidden'>关闭此标签页</button></div>"
                "<script nonce='" + nonce + "'>"
                "const resultUrl=" + encoded_url + ";const stop=Date.now()+300000;"
                "const stEl=document.getElementById('status');const closeBtn=document.getElementById('closeBtn');"
                "let approvedAt=0;let closing=false;"
                "if(closeBtn){closeBtn.addEventListener('click',function(){window.close();});}"
                "function finishCard(text,cls){stEl.textContent=text;stEl.className='status-box '+(cls||'ok');"
                "if(closing){return;}closing=true;setTimeout(function(){try{window.close();}catch(e){}"
                "setTimeout(function(){if(closeBtn){closeBtn.classList.remove('hidden');}},350);},220);}"
                "async function poll(){if(Date.now()>stop){finishCard('授权请求已过期，请返回原平台重新发起','warn');return;}"
                "try{let r=await fetch(resultUrl,{cache:'no-store',credentials:'omit'});"
                "if(!r.ok){finishCard('授权请求已失效或已被更新请求替代，可关闭此标签页','warn');return;}"
                "let j=await r.json();"
                "if(j.status==='delivered'){finishCard('授权已完成，正在自动关闭此页…','ok');return;}"
                "if(j.status==='approved'){if(!approvedAt){approvedAt=Date.now();}"
                "stEl.textContent='已批准授权，正在完成返回原平台…';stEl.className='status-box ok';"
                "if(Date.now()-approvedAt>1800){finishCard('授权已完成，正在自动关闭此页…','ok');return;}"
                "setTimeout(poll,450);return;}"
                "if(j.status==='denied'){finishCard('已拒绝此次授权请求，正在关闭此页…','err');return;}"
                "if(j.status==='superseded'){finishCard('已有更新的授权请求，此旧页面即将关闭…','warn');return;}}"
                "catch(e){}setTimeout(poll,900);}poll();</script>"
            )
            self._auth_send_html(body, nonce)
        except AuthorizationError as exc:
            self._auth_error(exc)
        except (ValueError, UnicodeError):
            self._auth_error(AuthorizationError("invalid_request", "Malformed authorization request."))

    def _auth_client_credentials(self, form):
        authorization = str(self.headers.get("Authorization", ""))
        if authorization:
            if not authorization.startswith("Basic ") or form.get("client_secret"):
                raise AuthorizationError("invalid_client", "Use one supported client authentication method.", 401)
            try:
                raw = base64.b64decode(authorization[6:], validate=True).decode("utf-8")
                cid, secret = raw.split(":", 1)
                cid, secret = urllib.parse.unquote(cid), urllib.parse.unquote(secret)
            except (ValueError, UnicodeError):
                raise AuthorizationError("invalid_client", "Invalid client authentication.", 401)
            if form.get("client_id") and form["client_id"] != cid:
                raise AuthorizationError("invalid_client", "Client identity mismatch.", 401)
            form["client_id"] = cid
            return "client_secret_basic", secret
        if form.get("client_secret"):
            return "client_secret_post", str(form["client_secret"])
        return "none", ""

    def _handle_oauth_token(self):
        self._emit_public_ingress("/oauth/token")
        try:
            form = self._auth_params(body=True)
            method, secret = self._auth_client_credentials(form)
            result = self._authorization_store().token(form, method, secret)
            self._log_oauth_event("token_issued", {"client_id": form.get("client_id"), "grant_type": form.get("grant_type")})
            self._send_json(200, result, {"Cache-Control": "no-store", "Pragma": "no-cache"})
        except AuthorizationError as exc:
            self._auth_error(exc)
        except (ValueError, UnicodeError):
            self._auth_error(AuthorizationError("invalid_request", "Malformed token request."))
