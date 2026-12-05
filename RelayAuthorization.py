"""Public MCP authorization owned by Relay Studio.

Opaque credentials are stored only as SHA-256 digests. An authorization request
cannot issue a code until a trusted local consent surface records a decision.
The transaction lock spans processes; failed persistence never reports success.
This module has no production side effects until an AuthorizationStore is used.
"""
from __future__ import annotations

import base64
import contextlib
import copy
import hashlib
import hmac
import json
import os
import re
import secrets
import threading
import time
import urllib.parse

PERMISSIONS = ("read", "daily", "full")
LIFETIMES = {"connection": None, "1h": 3600, "24h": 86400, "7d": 604800, "long_term": None}
SCOPES = frozenset(("mcp", "openid", "offline_access", "mcp:read", "mcp:daily", "mcp:full"))
LOCKS: dict[str, threading.RLock] = {}
LOCKS_GUARD = threading.Lock()
LOOPBACK = frozenset(("127.0.0.1", "localhost", "::1"))
CALLBACK_DOMAINS = ("googleusercontent.com", "google.com", "chatgpt.com", "openai.com", "claude.ai", "anthropic.com")
PKCE_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
VERIFIER_RE = re.compile(r"^[A-Za-z0-9._~-]{43,128}$")


class AuthorizationError(Exception):
    def __init__(self, code: str, description: str, status: int = 400):
        super().__init__(description)
        self.code, self.description, self.status = code, description, status

    def payload(self) -> dict:
        return {"error": self.code, "error_description": self.description}


def digest(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def random_secret(prefix: str) -> str:
    return prefix + secrets.token_urlsafe(32)


def safe_redirect(uri: str) -> bool:
    if not isinstance(uri, str) or not uri or len(uri) > 4096 or any(ord(c) < 33 for c in uri):
        return False
    try:
        url = urllib.parse.urlsplit(uri)
        host = (url.hostname or "").lower()
        if url.username or url.password or url.fragment:
            return False
        _ = url.port
        if url.scheme == "http":
            return host in LOOPBACK
        return url.scheme == "https" and any(host == d or host.endswith("." + d) for d in CALLBACK_DOMAINS)
    except ValueError:
        return False


def platform_for_callback(uri: str) -> str:
    host = (urllib.parse.urlsplit(uri).hostname or "").lower()
    if any(host == d or host.endswith("." + d) for d in ("chatgpt.com", "openai.com")):
        return "chatgpt"
    if any(host == d or host.endswith("." + d) for d in ("google.com", "googleusercontent.com")):
        return "gemini"
    if any(host == d or host.endswith("." + d) for d in ("claude.ai", "anthropic.com")):
        return "claude"
    return "other"


def append_callback(uri: str, values: dict) -> str:
    parts = urllib.parse.urlsplit(uri)
    query = urllib.parse.parse_qsl(parts.query, keep_blank_values=True)
    query.extend((k, v) for k, v in values.items() if v is not None)
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, urllib.parse.urlencode(query), ""))


def canonical_resource(value: str) -> str:
    try:
        u = urllib.parse.urlsplit(value)
        if u.username or u.password or u.query or u.fragment or not u.hostname:
            raise ValueError()
        if u.scheme != "https" and not (u.scheme == "http" and u.hostname in LOOPBACK):
            raise ValueError()
        if u.path != "/mcp":
            raise ValueError()
        _ = u.port
        return value
    except (ValueError, TypeError):
        raise AuthorizationError("invalid_target", "A valid, exact MCP resource URL is required.")


class AuthorizationStore:
    REQUEST_TTL = 300
    CODE_TTL = 120
    ACCESS_TTL = 600
    MAX_CLIENTS = 256
    MAX_REQUESTS = 128
    MAX_GRANTS = 512
    MAX_TOKENS = 4096

    def __init__(self, data_root: str, workspace_root: str = "", clock=None):
        if not data_root:
            raise AuthorizationError("temporarily_unavailable", "Authorization storage is unavailable.", 503)
        self.data_root = os.path.abspath(data_root)
        self.path = os.path.join(self.data_root, "oauth-authorization-v2.json")
        self.lock_path = self.path + ".lock"
        self.workspace_root = os.path.realpath(workspace_root or os.path.join(os.path.dirname(self.data_root), "workspace"))
        self.clock = clock or time.time
        with LOCKS_GUARD:
            self.lock = LOCKS.setdefault(self.path, threading.RLock())

    def now(self) -> int:
        return int(self.clock())

    def _empty(self) -> dict:
        data = {"schema_version": 2, "clients": {}, "requests": {}, "codes": {}, "grants": {}, "access": {}, "refresh": {}, "mcp_sessions": {}}
        # Preserve already registered client identities, never migrate old auto-approved grants.
        legacy = os.path.join(self.data_root, "oauth-clients.json")
        if os.path.isfile(legacy):
            try:
                with open(legacy, encoding="utf-8-sig") as fh:
                    rows = json.load(fh)
                if not isinstance(rows, dict):
                    raise ValueError()
                for cid, row in list(rows.items())[:self.MAX_CLIENTS]:
                    if not isinstance(row, dict):
                        continue
                    uris = row.get("redirect_uris")
                    method = row.get("token_endpoint_auth_method", "client_secret_post")
                    if not isinstance(uris, list) or not uris or not all(safe_redirect(u) for u in uris):
                        continue
                    if method not in ("none", "client_secret_post", "client_secret_basic"):
                        continue
                    secret = str(row.get("client_secret") or "")
                    if method != "none" and not secret:
                        continue
                    data["clients"][str(cid)] = {
                        "client_id": str(cid), "client_name": str(row.get("client_name") or "Registered application")[:160],
                        "redirect_uris": uris, "token_endpoint_auth_method": method,
                        "secret_hash": digest(secret) if secret else "", "created_at": self.now(), "retained": True,
                    }
            except (OSError, ValueError, TypeError):
                raise AuthorizationError("temporarily_unavailable", "Legacy client registration storage is invalid.", 503)
        return data

    def _read(self) -> dict:
        if not os.path.exists(self.path):
            return self._empty()
        try:
            with open(self.path, encoding="utf-8") as fh:
                doc = json.load(fh)
            if doc.get("schema_version") != 2 or any(not isinstance(doc.get(k), dict) for k in ("clients", "requests", "codes", "grants", "access", "refresh")):
                raise ValueError()
            doc.setdefault("mcp_sessions", {})
            if not isinstance(doc["mcp_sessions"], dict):
                raise ValueError()
            return doc
        except (OSError, ValueError, TypeError, AttributeError):
            raise AuthorizationError("temporarily_unavailable", "Authorization storage is invalid; access is denied.", 503)

    def _write(self, data: dict) -> None:
        temp = self.path + ".tmp." + secrets.token_hex(8)
        try:
            fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
                json.dump(data, fh, ensure_ascii=False, separators=(",", ":"))
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(temp, self.path)
        except OSError:
            raise AuthorizationError("temporarily_unavailable", "Authorization state could not be saved.", 503)
        finally:
            with contextlib.suppress(OSError):
                os.unlink(temp)

    @contextlib.contextmanager
    def _transaction(self, write=False):
        # An OS lock protects atomic read-modify-replace across simultaneous shield processes.
        with self.lock:
            try:
                os.makedirs(self.data_root, exist_ok=True)
                fh = open(self.lock_path, "a+b")
                if os.path.getsize(self.lock_path) == 0:
                    fh.write(b"0")
                    fh.flush()
                fh.seek(0)
                if os.name == "nt":
                    import msvcrt
                    msvcrt.locking(fh.fileno(), msvcrt.LK_LOCK, 1)
                else:
                    import fcntl
                    fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
            except OSError:
                with contextlib.suppress(Exception):
                    fh.close()
                raise AuthorizationError("temporarily_unavailable", "Authorization storage is locked or unavailable.", 503)
            try:
                data = self._read()
                if write:
                    self._prune(data)
                yield data
                if write:
                    self._write(data)
            finally:
                try:
                    fh.seek(0)
                    if os.name == "nt":
                        import msvcrt
                        msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
                    else:
                        import fcntl
                        fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
                finally:
                    fh.close()

    def _prune(self, data: dict) -> None:
        now = self.now()
        for kind in ("requests", "codes", "access"):
            for key, row in list(data[kind].items()):
                if int(row.get("expires_at") or 0) <= now:
                    del data[kind][key]
        for key, row in list(data["refresh"].items()):
            grant = data["grants"].get(row.get("grant_id"))
            if not self._active(grant, now) or row.get("version") != grant.get("revocation_version"):
                del data["refresh"][key]
        for key, row in list(data["mcp_sessions"].items()):
            if not self._active(data["grants"].get(row.get("grant_id")), now):
                del data["mcp_sessions"][key]
        # Keep revoked/expired grant receipts for 30 days, bounded by MAX_GRANTS.
        for key, row in list(data["grants"].items()):
            ended = row.get("revoked_at") or row.get("expires_at")
            if ended and int(ended) + 30 * 86400 <= now:
                del data["grants"][key]

        referenced = {r["client_id"] for r in data["requests"].values()} | {g["client_id"] for g in data["grants"].values()}
        for cid, client in list(data["clients"].items()):
            if not client.get("retained") and cid not in referenced and int(client.get("created_at") or 0) + 3600 <= now:
                del data["clients"][cid]

    @staticmethod
    def _active(grant, now: int) -> bool:
        return bool(grant and grant.get("status") == "active" and (grant.get("expires_at") is None or int(grant["expires_at"]) > now))

    def register(self, payload: dict) -> dict:
        uris = payload.get("redirect_uris")
        method = payload.get("token_endpoint_auth_method", "none")
        if not isinstance(uris, list) or not 1 <= len(uris) <= 8 or not all(safe_redirect(u) for u in uris):
            raise AuthorizationError("invalid_redirect_uri", "Register exact HTTPS platform or loopback callback URLs.")
        if method not in ("none", "client_secret_post", "client_secret_basic"):
            raise AuthorizationError("invalid_client_metadata", "Unsupported client authentication method.")
        if payload.get("response_types", ["code"]) != ["code"]:
            raise AuthorizationError("invalid_client_metadata", "Only the code response type is supported.")
        grants = payload.get("grant_types", ["authorization_code", "refresh_token"])
        if not isinstance(grants, list) or "authorization_code" not in grants or any(g not in ("authorization_code", "refresh_token") for g in grants):
            raise AuthorizationError("invalid_client_metadata", "Unsupported grant type.")
        name = str(payload.get("client_name") or "MCP application").strip()[:160]
        secret = random_secret("rs_secret_") if method != "none" else ""
        cid = random_secret("rs_client_")
        row = {"client_id": cid, "client_name": name, "redirect_uris": list(dict.fromkeys(uris)),
               "token_endpoint_auth_method": method, "secret_hash": digest(secret) if secret else "",
               "created_at": self.now()}
        with self._transaction(write=True) as data:
            if len(data["clients"]) >= self.MAX_CLIENTS:
                raise AuthorizationError("temporarily_unavailable", "Client registration limit reached.", 429)
            data["clients"][cid] = row
        result = {k: v for k, v in row.items() if k not in ("secret_hash", "created_at")}
        result.update(client_id_issued_at=self.now(), grant_types=grants, response_types=["code"])
        if secret:
            result.update(client_secret=secret, client_secret_expires_at=0)
        return result

    def _client(self, data: dict, cid: str, secret="", method="none") -> dict:
        row = data["clients"].get(cid)
        if not row:
            raise AuthorizationError("invalid_client", "Unknown or unauthenticated client.", 401)
        required = row.get("token_endpoint_auth_method", "none")
        if required != method or (required != "none" and not hmac.compare_digest(digest(secret), row.get("secret_hash", ""))):
            raise AuthorizationError("invalid_client", "Client authentication failed.", 401)
        return row

    def begin(self, params: dict, expected_resource: str) -> dict:
        resource = canonical_resource(params.get("resource", ""))
        if resource != canonical_resource(expected_resource):
            raise AuthorizationError("invalid_target", "The resource does not match this service.")
        if params.get("response_type") != "code":
            raise AuthorizationError("unsupported_response_type", "The code response type is required.")
        challenge = params.get("code_challenge", "")
        if params.get("code_challenge_method") != "S256" or not PKCE_RE.fullmatch(challenge):
            raise AuthorizationError("invalid_request", "PKCE S256 with a valid challenge is required.")
        scope = str(params.get("scope") or "mcp offline_access")
        if not set(scope.split()).issubset(SCOPES):
            raise AuthorizationError("invalid_scope", "Unsupported authorization scope.")
        if len(str(params.get("state", ""))) > 4096:
            raise AuthorizationError("invalid_request", "State is too long.")
        cid, redirect = str(params.get("client_id", "")), str(params.get("redirect_uri", ""))
        rid, poll = random_secret("rs_req_"), random_secret("rs_wait_")
        now_ts = self.now()
        with self._transaction(write=True) as data:
            client = data["clients"].get(cid)
            if not client or redirect not in client.get("redirect_uris", []) or not safe_redirect(redirect):
                raise AuthorizationError("invalid_request", "Client and exact registered redirect URI must match.")
            for existing in data["requests"].values():
                if (existing.get("status") == "pending"
                        and existing.get("client_id") == cid
                        and existing.get("redirect_uri") == redirect):
                    existing["status"] = "superseded"
                    existing["superseded_at"] = now_ts
                    existing["superseded_by"] = rid
            if len(data["requests"]) >= self.MAX_REQUESTS:
                superseded_ids = sorted(
                    (k for k, v in data["requests"].items() if v.get("status") == "superseded"),
                    key=lambda k: (data["requests"][k].get("created_at", 0), k),
                )
                for old_id in superseded_ids:
                    if len(data["requests"]) < self.MAX_REQUESTS:
                        break
                    data["requests"].pop(old_id, None)
            if len(data["requests"]) >= self.MAX_REQUESTS:
                raise AuthorizationError("temporarily_unavailable", "Too many pending authorizations.", 429)
            row = {"request_id": rid, "client_id": cid, "client_name": client["client_name"],
                   "platform": platform_for_callback(redirect), "redirect_uri": redirect,
                   "state": params.get("state"), "challenge": challenge, "resource": resource,
                   "requested_scope": scope, "created_at": now_ts, "expires_at": now_ts + self.REQUEST_TTL,
                   "status": "pending", "poll_hash": digest(poll)}
            data["requests"][rid] = row
        return {**self._request_view(row), "poll_token": poll}

    @staticmethod
    def _request_view(row: dict) -> dict:
        keys = ("request_id", "client_id", "client_name", "platform", "resource", "requested_scope", "created_at", "expires_at", "status")
        return {k: row.get(k) for k in keys}

    def pending(self) -> list:
        with self._transaction() as data:
            rows = [r for r in data["requests"].values()
                    if r["status"] == "pending" and r["expires_at"] > self.now()]
            rows.sort(key=lambda r: (r.get("created_at", 0), r.get("request_id", "")), reverse=True)
            return [self._request_view(r) for r in rows]

    def request_for_browser(self, rid: str, poll: str) -> dict:
        with self._transaction() as data:
            row = self._request(data, rid, poll)
            return self._request_view(row)

    def _request(self, data: dict, rid: str, poll=None) -> dict:
        row = data["requests"].get(rid)
        if not row or row["expires_at"] <= self.now():
            raise AuthorizationError("expired_request", "The authorization request expired or no longer exists.", 410)
        if poll is not None and not hmac.compare_digest(digest(poll), row["poll_hash"]):
            raise AuthorizationError("access_denied", "Invalid authorization request capability.", 403)
        return row

    def bind_browser(self, rid: str, poll: str) -> tuple[dict, str, str]:
        browser, csrf = random_secret("rs_browser_"), random_secret("rs_csrf_")
        with self._transaction(write=True) as data:
            row = self._request(data, rid, poll)
            if row["status"] != "pending":
                raise AuthorizationError("invalid_request", "The authorization request was already decided.")
            row["browser_hash"], row["csrf_hash"] = digest(browser), digest(csrf)
        return self._request_view(row), browser, csrf

    def decide(self, rid: str, decision: str, permission="read", lifetime="7d", browser=None, csrf=None) -> dict:
        if decision not in ("allow", "deny") or permission not in PERMISSIONS or lifetime not in LIFETIMES:
            raise AuthorizationError("invalid_request", "Invalid consent decision, permission or lifetime.")
        with self._transaction(write=True) as data:
            row = self._request(data, rid)
            if browser is not None and (not hmac.compare_digest(digest(browser), row.get("browser_hash", "")) or
                                        not hmac.compare_digest(digest(csrf or ""), row.get("csrf_hash", ""))):
                raise AuthorizationError("access_denied", "Consent session or CSRF proof is invalid.", 403)
            if row["status"] != "pending":
                raise AuthorizationError("invalid_request", "The authorization request was already decided.")
            if decision == "deny":
                row["status"] = "denied"
            else:
                if len(data["grants"]) >= self.MAX_GRANTS:
                    raise AuthorizationError("temporarily_unavailable", "Authorization grant limit reached.", 429)
                gid, now = random_secret("rs_grant_"), self.now()
                seconds = LIFETIMES[lifetime]
                grant = {"grant_id": gid, "client_id": row["client_id"], "client_name": row["client_name"],
                         "platform": row["platform"], "subject": "local-user", "resource": row["resource"],
                         "workspace_root": self.workspace_root, "boundary": "device", "permission": permission, "lifetime": lifetime,
                         "protected_roots": [self.data_root, os.path.join(os.path.dirname(self.data_root), "engine-data")],
                         "scope": " ".join(s for s in row["requested_scope"].split() if not s.startswith("mcp:")) + " mcp:" + permission, "approved_at": now,
                         "expires_at": now + seconds if seconds is not None else None,
                         "status": "active", "revocation_version": 1}
                data["grants"][gid] = grant
                data["clients"][row["client_id"]]["retained"] = True
                row["grant_id"], row["status"] = gid, "approved"
            row.pop("browser_hash", None)
            row.pop("csrf_hash", None)
            completion = random_secret("rs_complete_")
            row["completion_hash"] = digest(completion)
            result = {"ok": True, "request_id": rid, "status": row["status"], "completion_token": completion}
        return result

    def result(self, rid: str, poll: str) -> dict:
        # This capability is known to the untrusted authorization initiator.
        # It can observe status, never obtain a code or a callback carrying one.
        with self._transaction() as data:
            row = self._request(data, rid, poll)
            return {"status": row["status"]}

    def complete(self, rid: str, completion: str) -> dict:
        # The independent completion capability is returned only to the trusted
        # local owner surface at decision time. A public poll capability cannot
        # be promoted into completion, even after the owner approves.
        with self._transaction(write=True) as data:
            row = self._request(data, rid)
            if not completion or not hmac.compare_digest(digest(completion), row.get("completion_hash", "")):
                raise AuthorizationError("access_denied", "Local completion proof is required.", 403)
            status = row["status"]
            if status == "pending":
                raise AuthorizationError("access_denied", "Local approval is required.", 403)
            if status == "delivered":
                raise AuthorizationError("invalid_request", "Authorization result has already been delivered.", 410)
            fields = {"state": row.get("state")}
            if status == "denied":
                fields["error"] = "access_denied"
            elif status == "approved":
                code = random_secret("rs_code2_")
                data["codes"][digest(code)] = {
                    "grant_id": row["grant_id"], "client_id": row["client_id"], "resource": row["resource"],
                    "redirect_uri": row["redirect_uri"], "challenge": row["challenge"], "expires_at": self.now() + self.CODE_TTL,
                }
                fields["code"] = code
            row["status"] = "delivered"
            row.pop("completion_hash", None)
            result = {"status": status, "redirect_uri": append_callback(row["redirect_uri"], fields)}
        return result

    def token(self, form: dict, auth_method="none", client_secret="") -> dict:
        cid = str(form.get("client_id", ""))
        with self._transaction(write=True) as data:
            self._client(data, cid, client_secret, auth_method)
            kind = form.get("grant_type")
            if kind == "authorization_code":
                key = digest(str(form.get("code", "")))
                code = data["codes"].get(key)
                verifier = str(form.get("code_verifier", ""))
                if not code or code["expires_at"] <= self.now() or code["client_id"] != cid:
                    raise AuthorizationError("invalid_grant", "The authorization code is invalid, used or expired.")
                if form.get("redirect_uri") != code["redirect_uri"] or form.get("resource") != code["resource"]:
                    raise AuthorizationError("invalid_grant", "Redirect URI or resource binding mismatch.")
                if not VERIFIER_RE.fullmatch(verifier):
                    raise AuthorizationError("invalid_grant", "A valid PKCE verifier is required.")
                actual = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode("ascii")).digest()).rstrip(b"=").decode("ascii")
                if not hmac.compare_digest(actual, code["challenge"]):
                    raise AuthorizationError("invalid_grant", "PKCE verification failed.")
                grant = data["grants"].get(code["grant_id"])
                if not self._active(grant, self.now()):
                    raise AuthorizationError("invalid_grant", "The underlying grant is expired or revoked.")
                if form.get("scope") and form["scope"] != grant["scope"]:
                    raise AuthorizationError("invalid_scope", "Code exchange cannot change the approved scope.")
                del data["codes"][key]
                refresh = random_secret("rs_rt2_")
                data["refresh"][digest(refresh)] = {"grant_id": grant["grant_id"], "version": grant["revocation_version"]}
            elif kind == "refresh_token":
                refresh = str(form.get("refresh_token", ""))
                record = data["refresh"].get(digest(refresh))
                grant = data["grants"].get((record or {}).get("grant_id"))
                if not record or not self._active(grant, self.now()) or grant["client_id"] != cid or record["version"] != grant["revocation_version"]:
                    raise AuthorizationError("invalid_grant", "The refresh token or underlying grant is invalid.")
                if form.get("resource") != grant["resource"]:
                    raise AuthorizationError("invalid_target", "The resource does not match the grant.")
                requested_scope = str(form.get("scope") or grant["scope"])
                if not set(requested_scope.split()).issubset(set(grant["scope"].split())):
                    raise AuthorizationError("invalid_scope", "Refresh cannot expand the approved scope.")
            else:
                raise AuthorizationError("unsupported_grant_type", "Unsupported grant type.")
            if len(data["access"]) >= self.MAX_TOKENS:
                raise AuthorizationError("temporarily_unavailable", "Too many active access tokens.", 429)
            token = random_secret("rs_at2_")
            expiry = min(self.now() + self.ACCESS_TTL, grant["expires_at"] or self.now() + self.ACCESS_TTL)
            data["access"][digest(token)] = {"grant_id": grant["grant_id"], "expires_at": expiry,
                                           "version": grant["revocation_version"], "scope": str(form.get("scope") or grant["scope"])}
            result = {"access_token": token, "token_type": "Bearer", "expires_in": expiry - self.now(),
                      "refresh_token": refresh, "scope": str(form.get("scope") or grant["scope"])}
        return result

    def validate(self, token: str, resource: str) -> dict:
        with self._transaction() as data:
            entry = data["access"].get(digest(token))
            grant = data["grants"].get((entry or {}).get("grant_id"))
            if not token.startswith("rs_at2_") or not entry or entry["expires_at"] <= self.now() or not self._active(grant, self.now()):
                raise AuthorizationError("invalid_token", "Access token expired, revoked or invalid.", 401)
            if entry["version"] != grant["revocation_version"] or grant["resource"] != resource:
                raise AuthorizationError("invalid_token", "Token resource or revocation version mismatch.", 401)
            effective = copy.deepcopy(grant)
            token_scopes = set(str(entry.get("scope", "")).split())
            approved_rank = {"read": 0, "daily": 1, "full": 2}[grant["permission"]]
            scope_rank = max(({"mcp:read": 0, "mcp:daily": 1, "mcp:full": 2}[s] for s in token_scopes if s in ("mcp:read", "mcp:daily", "mcp:full")), default=0)
            effective["permission"] = ("read", "daily", "full")[min(approved_rank, scope_rank)]
            return effective

    def require_transport_session(self, gid: str, session_id: str) -> None:
        with self._transaction() as data:
            record = data["mcp_sessions"].get(digest(session_id))
            if not record or record.get("grant_id") != gid:
                raise AuthorizationError("insufficient_scope", "MCP session belongs to a different authorization or is unknown.", 403)

    def bind_transport_session(self, gid: str, session_id: str, closed=False) -> None:
        if not isinstance(session_id, str) or not session_id or len(session_id) > 1024:
            raise AuthorizationError("server_error", "Invalid MCP session result.", 502)
        with self._transaction(write=True) as data:
            grant = data["grants"].get(gid)
            if not self._active(grant, self.now()):
                raise AuthorizationError("invalid_token", "The authorization is no longer active.", 401)
            key = digest(session_id)
            record = data["mcp_sessions"].get(key)
            if record and record["grant_id"] != gid:
                raise AuthorizationError("insufficient_scope", "MCP session collision across authorizations.", 403)
            if closed:
                data["mcp_sessions"].pop(key, None)
            elif record is None:
                if len(data["mcp_sessions"]) >= 2048 or sum(r["grant_id"] == gid for r in data["mcp_sessions"].values()) >= 8:
                    raise AuthorizationError("temporarily_unavailable", "Too many active MCP sessions.", 429)
                data["mcp_sessions"][key] = {"grant_id": gid}

    def bind_browser_session(self, gid: str, session_id: str, closed=False) -> None:
        if not isinstance(session_id, str) or not session_id or len(session_id) > 1024:
            raise AuthorizationError("server_error", "Invalid browser session result.", 502)
        with self._transaction(write=True) as data:
            grant = data["grants"].get(gid)
            if not self._active(grant, self.now()):
                raise AuthorizationError("invalid_token", "The grant is no longer active.", 401)
            owned = grant.setdefault("browser_session_hashes", [])
            key = digest(session_id)
            if closed:
                if key in owned:
                    owned.remove(key)
            elif key not in owned:
                if len(owned) >= 32:
                    raise AuthorizationError("temporarily_unavailable", "Too many owned browser sessions.", 429)
                owned.append(key)

    def grants(self) -> list:
        with self._transaction() as data:
            result = []
            for grant in data["grants"].values():
                keys = ("grant_id", "client_id", "client_name", "platform", "permission", "lifetime", "approved_at",
                        "expires_at", "status", "resource", "revocation_version", "boundary", "workspace_root")
                row = {k: grant.get(k) for k in keys}
                if row["status"] == "active" and not self._active(grant, self.now()):
                    row["status"] = "expired"
                result.append(row)
            return sorted(result, key=lambda r: r["approved_at"], reverse=True)

    def _revoke(self, data: dict, gid: str) -> dict:
        grant = data["grants"].get(gid)
        if not grant:
            raise AuthorizationError("invalid_request", "Unknown grant.", 404)
        if grant["status"] != "revoked":
            grant["status"], grant["revoked_at"] = "revoked", self.now()
            grant["revocation_version"] += 1
        for kind in ("access", "refresh", "codes", "mcp_sessions"):
            for key, row in list(data[kind].items()):
                if row.get("grant_id") == gid:
                    del data[kind][key]
        return {"ok": True, "grant_id": gid, "status": "revoked"}

    def revoke(self, gid: str) -> dict:
        with self._transaction(write=True) as data:
            result = self._revoke(data, gid)
        return result

    def revoke_token(self, form: dict, auth_method="none", client_secret="") -> dict:
        with self._transaction(write=True) as data:
            cid = str(form.get("client_id", ""))
            self._client(data, cid, client_secret, auth_method)
            key = digest(str(form.get("token", "")))
            record = data["access"].get(key) or data["refresh"].get(key)
            if record:
                grant = data["grants"].get(record.get("grant_id"))
                if grant and grant["client_id"] == cid:
                    self._revoke(data, grant["grant_id"])
        return {}
