"""Action-aware authorization for the known RelayCore tool surface.

External annotations are deliberately not consulted. Unknown tools/actions fail
closed. Full management is an explicit grant over this device; daily file writes
are bounded to the server-configured default workspace.
"""
from __future__ import annotations

import copy
import json
import os
from pathlib import Path
import re
import stat
import urllib.parse

from RelayAuthorization import AuthorizationError, digest

RANK = {"read": 0, "daily": 1, "full": 2}
READ_TOOLS = frozenset(("relaycore_context", "relay_context", "agentdock_context", "workspace_context", "read_file",
                       "list_dir", "search_text", "view_image", "browser_snapshot", "session_observe",
                       "mcp_tool_search", "mcp_tool_inspect"))
FULL_TOOLS = frozenset(("exec_command", "session_act", "mcp_tool_call", "acp_prompt", "task_create"))
ACTION_LEVELS = {
    "task_manage": {"list": "read", "get": "read", "create": "daily", "update": "daily", "checkpoint": "daily",
                    "step": "daily", "complete": "daily", "delete": "full", "remove": "full"},
    "mcp_manage": {"list": "read", "inspect": "read", "env_list": "read", "add": "full", "remove": "full",
                   "enable": "full", "disable": "full", "env_set": "full", "env_unset": "full",
                   "refresh": "full", "authorize": "full", "auth_clear": "full"},
    "plugin_manage": {"inspect": "read", "validate": "full", "install": "full", "update": "full",
                      "enable": "full", "disable": "full", "remove": "full"},
    "skill_manage": {"env_list": "read", "install": "full", "remove": "full", "env_set": "full", "env_unset": "full"},
    "acp_session": {"list": "read", "inspect": "read", "info": "full", "new": "full", "open": "full",
                    "update": "full", "close": "full", "delete": "full"},
    "acp_interaction": {"list": "read", "respond": "full"},
    "browser_session": {"start": "daily", "close": "daily", "cleanup_stale": "full"},
    "file_edit": {"replace": "daily", "add": "daily", "patch": "daily", "delete": "full", "move": "full"},
}
BROWSER_DAILY = frozenset(("goto", "back", "forward", "reload", "scroll", "wait", "wait_for_selector",
                          "wait_for_url", "wait_for_text", "wait_for_response"))
BROWSER_ALL = BROWSER_DAILY | frozenset(("click", "fill", "press", "select"))
PROTOCOL_READ = frozenset(("initialize", "ping", "tools/list", "notifications/initialized"))
BLOCKED_COMPONENTS = frozenset((".git", ".relaycore", "engine-data", ".ssh", ".aws", ".azure", ".config"))
BLOCKED_FILES = frozenset(("studio-local.token", "oauth-clients.json", "oauth-authorization-v2.json", "settings.json",
                           "credentials", "credentials.json", "token.json", "tokens.json", ".env", ".netrc", ".npmrc", ".pypirc"))
SECRET_GLOBS = ["**/" + name for name in sorted(BLOCKED_FILES)] + ["**/" + name + "/**" for name in sorted(BLOCKED_COMPONENTS)] + [
    "**/.env.*", "**/*.pem", "**/*.key", "**/oauth-authorization-v2.json*", "**/oauth-clients.json*"
]


def _deny(message: str, code="insufficient_scope", status=403):
    raise AuthorizationError(code, message, status)


def _action(args):
    action = args.get("action")
    if not isinstance(action, str) or not action or action.strip() != action:
        _deny("A known, explicit action is required.", "invalid_request", 400)
    return action


def _scoped_path(path, root, protected_roots=(), allow_root=False):
    if not isinstance(path, str) or not path or any(ord(c) < 32 for c in path) or path.startswith(("~", "skill://", "http://", "https://")):
        _deny("An ordinary approved workspace path is required.")
    # Reject network/device syntax before any filesystem resolution can initiate
    # SMB authentication. Drive-relative paths and NTFS alternate streams are
    # also excluded; they do not share the upstream ordinary-file semantics.
    portable = path.replace("\\", "/")
    if portable.startswith("//"):
        _deny("UNC and device namespace paths require full management.")
    if os.name == "nt":
        drive, tail = os.path.splitdrive(path)
        if (drive and (not re.fullmatch(r"[A-Za-z]:", drive) or not tail.startswith(("/", "\\")))) or ":" in tail:
            _deny("Drive-relative paths and alternate data streams are not allowed.")
    root = os.path.abspath(root)
    if root.replace("\\", "/").startswith("//"):
        _deny("The approved workspace must be local.")
    candidate = os.path.abspath(path if os.path.isabs(path) else os.path.join(root, path))

    def within(child, parent):
        try:
            return os.path.commonpath((os.path.normcase(parent), os.path.normcase(child))) == os.path.normcase(parent)
        except ValueError:
            return False

    if not within(candidate, root):
        _deny("File operation is outside the approved default workspace.")
    parts = Path(os.path.relpath(candidate, root)).parts
    if (candidate == root and not allow_root) or any(p.rstrip(" .").lower() in BLOCKED_COMPONENTS for p in parts):
        _deny("System, credential and repository-control files require full management.")
    name = os.path.basename(candidate).rstrip(" .").lower()
    if name in BLOCKED_FILES or name.startswith((".env.", "oauth-authorization-v2.json", "oauth-clients.json")) or name.endswith((".pem", ".key")):
        _deny("Credential and control files require full management.")
    protected = [os.path.abspath(p) for p in protected_roots if p]
    if any(within(candidate, p) for p in protected):
        _deny("Authorization and host-control directories require full management.")
    # Inspect parents before the complete path is resolved. lstat does not follow
    # the leaf link, and Windows reparse points include directory junctions.
    cursor = root
    for part in (None, *parts):
        if part not in (None, "."):
            cursor = os.path.join(cursor, part)
        try:
            info = os.lstat(cursor)
        except FileNotFoundError:
            break
        except OSError:
            _deny("The workspace path cannot be safely inspected.")
        if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
            _deny("Workspace paths cannot follow links, junctions or reparse points.")
    real = os.path.realpath(candidate)
    if not within(real, root) or any(within(real, p) for p in protected):
        _deny("File operation is outside the approved default workspace.")
    return real


def _tree_exclusions(base, protected_roots=(), max_depth=None):
    """List reparse entries without following them before delegating a scan."""
    excluded, pending, inspected = [], [(base, 0)], 0
    protected = [os.path.normcase(os.path.abspath(p)) for p in protected_roots if p]
    while pending:
        directory, depth = pending.pop()
        try:
            entries = os.scandir(directory)
        except OSError:
            if directory == base:
                _deny("The workspace directory cannot be safely inspected.")
            excluded.append(os.path.relpath(directory, base).replace("\\", "/") + "/**")
            continue
        with entries:
            for entry in entries:
                inspected += 1
                if inspected > 50000:
                    _deny("Choose a smaller workspace directory for this bounded search.", "temporarily_unavailable", 429)
                rel = os.path.relpath(entry.path, base).replace("\\", "/")
                absolute = os.path.normcase(os.path.abspath(entry.path))
                if entry.name.rstrip(" .").lower() in BLOCKED_COMPONENTS or any(absolute == p or absolute.startswith(p + os.sep) for p in protected):
                    excluded.extend((rel, rel + "/**"))
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    excluded.extend((rel, rel + "/**"))
                    continue
                if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
                    excluded.extend((rel, rel + "/**"))
                elif stat.S_ISDIR(info.st_mode) and (max_depth is None or depth + 1 < max_depth):
                    pending.append((entry.path, depth + 1))
    return excluded


def _owned_browser(args, grant):
    sid = args.get("session_id")
    if not isinstance(sid, str) or digest(sid) not in grant.get("browser_session_hashes", []):
        _deny("This browser session was not created by this authorization; full management is required.")


def _daily_file_arguments(args, root, protected_roots=()):
    if args.get("runtime", "windows") != "windows" or args.get("recursive"):
        _deny("Cross-runtime or recursive file operations require full management.")
    action = args["action"]
    if action in ("replace", "add"):
        args["path"] = _scoped_path(args.get("path"), root, protected_roots)
        if args.get("new_path") or args.get("patch"):
            _deny("Unexpected file-operation parameters.", "invalid_request", 400)
        return
    if action != "patch":
        _deny("Delete and move require full management.")
    patch = args.get("patch")
    if not isinstance(patch, str) or not patch.startswith("*** Begin Patch\n") or not patch.rstrip().endswith("*** End Patch"):
        _deny("Daily patches must use the structured patch format.")
    lines, found = [], 0
    for line in patch.splitlines():
        if line.startswith(("*** Update File: ", "*** Add File: ")):
            header, path = line.split(": ", 1)
            line = header + ": " + _scoped_path(path, root, protected_roots)
            found += 1
        elif line.startswith("*** ") and line not in ("*** Begin Patch", "*** End Patch", "*** End of File"):
            _deny("Delete, move and unknown patch operations require full management.")
        lines.append(line)
    if not found:
        _deny("The patch has no allowed file operations.", "invalid_request", 400)
    args["patch"] = "\n".join(lines)
    args["workdir"] = os.path.realpath(root)


def tool_requirement(name: str, args: dict) -> str:
    if name in ("session_observe", "acp_session", "acp_interaction"):
        return "full"
    if name == "browser_snapshot" and args.get("close_after"):
        return "daily"
    if name == "acp_session" and args.get("auth_method_id"):
        return "full"
    if name in READ_TOOLS:
        if name == "session_observe" and args.get("action", "list") not in ("list", "status"):
            _deny("Unknown observation action.", "invalid_request", 400)
        return "read"
    if name in FULL_TOOLS:
        return "full"
    if name == "file_publish":
        return "daily"
    if name == "browser_act":
        actions = args.get("actions")
        if not isinstance(actions, list) or not actions or any(not isinstance(a, dict) or a.get("action") not in BROWSER_ALL for a in actions):
            _deny("Known browser actions are required.", "invalid_request", 400)
        return "daily" if all(a["action"] in BROWSER_DAILY for a in actions) else "full"
    if name in ACTION_LEVELS:
        action = _action(args)
        level = ACTION_LEVELS[name].get(action)
        if level is None:
            _deny("Unknown tool action.", "invalid_request", 400)
        return level
    _deny("This tool has no approved public authorization policy.")


def authorize_tool(name: str, args: dict, grant: dict) -> dict:
    if not isinstance(name, str) or not isinstance(args, dict):
        _deny("Invalid tool name or arguments.", "invalid_request", 400)
    permission = grant.get("permission")
    if permission not in RANK:
        _deny("Unknown authorization permission.")
    needed = tool_requirement(name, args)
    if RANK[permission] < RANK[needed]:
        _deny("This operation requires " + needed + " permission.")
    checked = copy.deepcopy(args)
    if permission in ("read", "daily") and name in ("read_file", "list_dir", "search_text", "view_image", "workspace_context"):
        root = grant.get("workspace_root")
        if not root or not os.path.isabs(root) or checked.get("runtime", "windows") != "windows":
            _deny("The approved default workspace is unavailable for this runtime.")
        key = "workdir" if name == "workspace_context" else "path"
        path = checked.get(key)
        if name == "read_file" and isinstance(path, str) and path.startswith("skill://"):
            # Only the documented, host-resolved Skill entrypoint is readable.
            if not re.fullmatch(r"skill://[A-Za-z0-9_./-]+/SKILL\.md", path) or ".." in path.split("/"):
                _deny("Only a host-resolved Skill instruction file is allowed.")
        elif name == "view_image" and (checked.get("url") or checked.get("artifact_id")):
            _deny("Non-file image access requires full management.")
        else:
            if path is None:
                if name in ("list_dir", "search_text", "workspace_context"):
                    path = root
                else:
                    _deny("An approved workspace file is required.", "invalid_request", 400)
            checked[key] = _scoped_path(path, root, grant.get("protected_roots", ()), allow_root=name in ("list_dir", "search_text", "workspace_context"))
        if name in ("search_text", "list_dir"):
            exclusion_key = "exclude_globs" if name == "search_text" else "exclude_patterns"
            extra = checked.get(exclusion_key, [])
            if not isinstance(extra, list) or any(not isinstance(v, str) for v in extra):
                _deny("Invalid search exclusions.", "invalid_request", 400)
            # Exclusions are server-owned additions; client filters cannot remove them.
            protected_patterns = []
            for protected in grant.get("protected_roots", ()):
                try:
                    rel = os.path.relpath(os.path.realpath(protected), checked[key]).replace("\\", "/")
                    if not rel.startswith("../") and rel != ".." and not os.path.isabs(rel):
                        protected_patterns.extend((rel, rel + "/**"))
                except ValueError:
                    continue
            depth = checked.get("max_depth", 1) if name == "list_dir" else None
            if depth is not None and (not isinstance(depth, int) or not 1 <= depth <= 20):
                _deny("Invalid directory depth.", "invalid_request", 400)
            links = _tree_exclusions(checked[key], grant.get("protected_roots", ()), depth)
            checked[exclusion_key] = list(dict.fromkeys(extra + SECRET_GLOBS + [g[3:] for g in SECRET_GLOBS if g.startswith("**/")] + protected_patterns + links))
    if permission in ("read", "daily") and name in ("browser_snapshot", "browser_act"):
        _owned_browser(checked, grant)
    if permission == "daily" and name == "browser_session":
        if checked["action"] == "close":
            _owned_browser(checked, grant)
        elif checked["action"] == "start" and len(grant.get("browser_session_hashes", [])) >= 32:
            _deny("Close an owned browser before opening another.", "temporarily_unavailable", 429)
    if permission == "daily":
        root = grant.get("workspace_root")
        if not root or not os.path.isabs(root):
            _deny("The default workspace is unavailable.")
        if name == "file_edit":
            _daily_file_arguments(checked, root, grant.get("protected_roots", ()))
        elif name == "file_publish":
            key = "path" if checked.get("path") else "file"
            checked[key] = _scoped_path(checked.get(key), root, grant.get("protected_roots", ()))
            if not os.path.isfile(checked[key]):
                _deny("Daily publication accepts only a single approved regular file.")
        elif name in ("browser_act", "browser_session"):
            # Arbitrary JS/file targets and attaching to an unrelated browser
            # endpoint are administrative capabilities.
            if checked.get("cdp_url") or checked.get("profile_id") or checked.get("cookies") or checked.get("local_storage"):
                _deny("Browser profiles, credentials and attachments require full management.")
            urls = [checked["url"]] if checked.get("url") else []
            urls.extend(a.get("url", "") for a in checked.get("actions", []) if a.get("action") == "goto")
            for url in urls:
                parsed = urllib.parse.urlsplit(str(url))
                if parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username or parsed.password:
                    _deny("Daily browsing requires ordinary HTTP(S) URLs.")
            for action in checked.get("actions", []):
                if action.get("action") == "goto":
                    parsed = urllib.parse.urlsplit(str(action.get("url") or ""))
                    if parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username or parsed.password:
                        _deny("Daily browsing requires ordinary HTTP(S) URLs.")
    # A future workspace-bound full grant must not silently acquire device escape
    # capabilities. Current consent explicitly grants full management of device.
    if permission == "full" and grant.get("boundary", "device") != "device":
        _deny("Workspace-bound administrator execution requires an enforced sandbox.")
    return checked


def authorize_rpc(doc, grant: dict):
    if not isinstance(doc, dict) or doc.get("jsonrpc") != "2.0" or not isinstance(doc.get("method"), str):
        _deny("A single valid JSON-RPC request is required.", "invalid_request", 400)
    method = doc["method"]
    if method == "tools/call":
        params = doc.get("params")
        if not isinstance(params, dict):
            _deny("Tool parameters are required.", "invalid_request", 400)
        params["arguments"] = authorize_tool(params.get("name"), params.get("arguments", {}), grant)
    elif method not in PROTOCOL_READ:
        _deny("This protocol operation is not approved.")
    return doc


def visible_tool(name, permission):
    if name in ("session_observe", "acp_session", "acp_interaction"):
        return permission == "full"
    if name in READ_TOOLS:
        return True
    if name in FULL_TOOLS:
        return permission == "full"
    if name in ("file_publish", "browser_act"):
        return permission in ("daily", "full")
    return name in ACTION_LEVELS and any(RANK[v] <= RANK[permission] for v in ACTION_LEVELS[name].values())



def tool_result_record(raw):
    try:
        docs = [json.loads(raw)]
    except (ValueError, UnicodeError):
        try:
            docs = [json.loads(line[5:].strip()) for line in raw.decode().splitlines() if line.startswith("data:")]
        except (ValueError, UnicodeError):
            return None
    for doc in docs:
        if not isinstance(doc, dict):
            continue
        result = doc.get("result")
        if not isinstance(result, dict) or result.get("isError"):
            continue
        structured = result.get("structuredContent")
        if isinstance(structured, dict):
            return structured
        for content in result.get("content", []):
            if not isinstance(content, dict) or content.get("type") != "text":
                continue
            try:
                payload = json.loads(content.get("text", ""))
            except (ValueError, TypeError):
                continue
            if isinstance(payload, dict):
                return payload
    return None


def filter_tools_payload(raw: bytes, grant: dict) -> bytes:
    permission = grant["permission"]

    def transform(doc):
        if not isinstance(doc, dict) or not isinstance(doc.get("result"), dict) or "tools" not in doc["result"]:
            return doc
        tools = doc["result"]["tools"]
        if not isinstance(tools, list):
            _deny("Invalid upstream tool list.", "server_error", 502)
        visible = []
        for tool in tools:
            if not isinstance(tool, dict) or not visible_tool(tool.get("name"), permission):
                continue
            actions = ACTION_LEVELS.get(tool["name"])
            if actions:
                schema = tool.get("inputSchema")
                if isinstance(schema, dict) and isinstance(schema.get("properties"), dict):
                    action_schema = schema["properties"].get("action")
                    if isinstance(action_schema, dict):
                        action_schema["enum"] = [a for a, level in actions.items() if RANK[level] <= RANK[permission]]
            visible.append(tool)
        doc["result"]["tools"] = visible
        return doc

    try:
        return json.dumps(transform(json.loads(raw)), ensure_ascii=False).encode()
    except (json.JSONDecodeError, UnicodeError):
        # Streamable HTTP permits SSE; filter each JSON data event, including
        # multi-line data frames, rather than leaking the unfiltered list.
        try:
            blocks = raw.decode().replace("\r\n", "\n").replace("\r", "\n").split("\n\n")
            output = []
            for block in blocks:
                lines = block.splitlines()
                data = [line[5:].lstrip() for line in lines if line.startswith("data:")]
                if data:
                    doc = transform(json.loads("\n".join(data)))
                    lines = [line for line in lines if not line.startswith("data:")]
                    lines.append("data: " + json.dumps(doc, ensure_ascii=False))
                output.append("\n".join(lines))
            return "\n\n".join(output).encode()
        except (ValueError, UnicodeError):
            _deny("Invalid upstream tool-list response.", "server_error", 502)
