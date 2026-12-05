import json
import os
from pathlib import Path
import tempfile
import unittest
import stat
from types import SimpleNamespace
from unittest.mock import patch

from RelayAuthorization import AuthorizationError
from RelayToolPolicy import authorize_rpc, authorize_tool, filter_tools_payload
import test_relay_authorization as auth_fixtures
from test_relay_authorization import issue_grant, RESOURCE


class ToolPolicyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="rs-policy-")
        self.root = os.path.join(self.temp.name, "workspace")
        os.makedirs(self.root)

    def tearDown(self):
        self.temp.cleanup()

    def grant(self, permission):
        return {"permission": permission, "workspace_root": self.root, "boundary": "device"}

    def test_unc_device_ads_and_reparse_paths_are_rejected_before_resolution(self):
        read = self.grant("read")
        bad = ["//review.invalid/share/file.txt", "\\\\\\\\review.invalid\\\\share\\\\file.txt", "\\\\\\\\?\\\\C:\\\\secret.txt"]
        if os.name == "nt":
            bad += ["notes.txt:stream", "C:drive-relative.txt"]
        for path in bad:
            with self.subTest(path=path), patch("RelayToolPolicy.os.path.realpath", side_effect=AssertionError("must not resolve")), self.assertRaises(AuthorizationError):
                authorize_tool("read_file", {"path": path}, read)
        real_lstat = os.lstat
        evil = os.path.join(self.root, "junction")
        def fake_lstat(path):
            if os.path.normcase(path) == os.path.normcase(evil):
                return SimpleNamespace(st_mode=stat.S_IFDIR, st_file_attributes=0x400)
            return real_lstat(path)
        with patch("RelayToolPolicy.os.lstat", side_effect=fake_lstat), patch("RelayToolPolicy.os.path.realpath", side_effect=AssertionError("must not follow")), self.assertRaises(AuthorizationError):
            authorize_tool("read_file", {"path": "junction/private.txt"}, read)

    def test_known_skill_uri_and_daily_browser_session_ownership(self):
        read, daily = self.grant("read"), self.grant("daily")
        uri = "skill://managed/domain-modeling/SKILL.md"
        self.assertEqual(authorize_tool("read_file", {"path": uri}, read)["path"], uri)
        for url in ("file:///C:/private.txt", "javascript:alert(1)", "data:text/html,secret"):
            with self.subTest(url=url), self.assertRaises(AuthorizationError):
                authorize_tool("browser_session", {"action": "start", "url": url}, daily)
        self.assertEqual(authorize_tool("browser_session", {"action": "start", "url": "https://example.com"}, daily)["action"], "start")
        for name, args in (("browser_snapshot", {"session_id": "other-client"}),
                           ("browser_act", {"session_id": "other-client", "actions": [{"action": "scroll", "delta_y": 10}]}),
                           ("browser_session", {"action": "close", "session_id": "other-client"}),
                           ("session_observe", {"action": "status", "session_id": "privileged-command"}),
                           ("acp_session", {"action": "inspect", "session_id": "privileged-history"})):
            with self.subTest(name=name), self.assertRaises(AuthorizationError):
                authorize_tool(name, args, daily)

    def test_read_cannot_read_owner_credentials_or_escape_workspace(self):
        read = {**self.grant("read"), "protected_roots": [os.path.join(self.root, "private-state")]}
        for path in ("../data/studio-local.token", "studio-local.token", "oauth-authorization-v2.json",
                     "private-state/anything.txt", ".env", ".git/config"):
            with self.subTest(path=path), self.assertRaises(AuthorizationError):
                authorize_tool("read_file", {"path": path}, read)
        result = authorize_tool("search_text", {"query": "token"}, read)
        self.assertEqual(result["path"], self.root)
        self.assertIn("**/studio-local.token", result["exclude_globs"])
        self.assertIn("private-state/**", result["exclude_globs"])
        self.assertEqual(authorize_tool("workspace_context", {}, read)["workdir"], self.root)
        with self.assertRaises(AuthorizationError):
            authorize_tool("browser_snapshot", {"session_id": "fixture", "close_after": True}, read)
        with self.assertRaises(AuthorizationError):
            authorize_tool("acp_session", {"action": "list", "auth_method_id": "fixture"}, read)
        for method in ("resources/read", "prompts/get", "logging/setLevel", "notifications/cancelled"):
            with self.subTest(method=method), self.assertRaises(AuthorizationError):
                authorize_rpc({"jsonrpc": "2.0", "id": 1, "method": method, "params": {"uri": "file:///private"}}, read)

    def test_read_permission_separates_mixed_actions_from_mutations(self):
        read = self.grant("read")
        for name, args in (("read_file", {"path": "notes.txt"}), ("task_manage", {"action": "get"}),
                           ("mcp_manage", {"action": "inspect"}), ("plugin_manage", {"action": "inspect"}),
                           ("skill_manage", {"action": "env_list"})):
            checked = authorize_tool(name, args, read)
            self.assertEqual(checked.get("action"), args.get("action"))
        for name, args in (("task_manage", {"action": "create"}), ("file_edit", {"action": "replace", "path": "notes.txt"}),
                           ("plugin_manage", {"action": "install"}), ("exec_command", {"cmd": "echo hello"}),
                           ("mcp_tool_call", {"tool": "unsafe"}), ("acp_prompt", {"action": "start"})):
            with self.subTest(name=name), self.assertRaises(AuthorizationError):
                authorize_tool(name, args, read)

    def test_daily_workspace_edits_and_normal_tasks_are_allowed(self):
        daily = self.grant("daily")
        result = authorize_tool("file_edit", {"action": "replace", "path": "notes.txt", "old": "before", "new": "after"}, daily)
        self.assertEqual(result["path"], os.path.join(self.root, "notes.txt"))
        for action in ("create", "update", "checkpoint", "complete"):
            self.assertEqual(authorize_tool("task_manage", {"action": action}, daily), {"action": action})
        for name, args in (("file_edit", {"action": "delete", "path": "notes.txt"}),
                           ("exec_command", {"cmd": "dir"}), ("plugin_manage", {"action": "remove"}),
                           ("browser_act", {"actions": [{"action": "click", "selector": "#delete"}]})):
            with self.subTest(name=name), self.assertRaises(AuthorizationError):
                authorize_tool(name, args, daily)

    def test_daily_paths_cannot_escape_or_modify_control_files(self):
        daily = self.grant("daily")
        for path in ("../outside.txt", os.path.join(self.temp.name, "outside.txt"), ".git/config", ".ssh/id_ed25519", "~/.ssh/id"):
            with self.subTest(path=path), self.assertRaises(AuthorizationError):
                authorize_tool("file_edit", {"action": "add", "path": path, "content": "bad"}, daily)
        with self.assertRaises(AuthorizationError):
            authorize_tool("file_edit", {"action": "replace", "runtime": "wsl", "path": "notes.txt"}, daily)
        try:
            os.symlink(self.temp.name, os.path.join(self.root, "link"), target_is_directory=True)
        except OSError:
            return
        with self.assertRaises(AuthorizationError):
            authorize_tool("file_edit", {"action": "add", "path": "link/outside.txt", "content": "bad"}, daily)

    def test_daily_structured_patch_rejects_hidden_deletion_and_cross_root(self):
        daily = self.grant("daily")
        valid = "*** Begin Patch\n*** Add File: note.txt\n+allowed\n*** End Patch"
        result = authorize_tool("file_edit", {"action": "patch", "patch": valid}, daily)
        self.assertIn(os.path.join(self.root, "note.txt"), result["patch"])
        for patch in ("*** Begin Patch\n*** Delete File: note.txt\n*** End Patch",
                      "*** Begin Patch\n*** Add File: ../outside.txt\n+bad\n*** End Patch",
                      "*** Begin Patch\n*** Update File: note.txt\n*** Move to: ../outside.txt\n*** End Patch",
                      "--- a/note.txt\n+++ /etc/profile\n"):
            with self.subTest(patch=patch), self.assertRaises(AuthorizationError):
                authorize_tool("file_edit", {"action": "patch", "patch": patch}, daily)

    def test_full_device_management_is_explicit_and_unknown_capabilities_fail_closed(self):
        full = self.grant("full")
        self.assertEqual(authorize_tool("exec_command", {"cmd": "echo tested"}, full), {"cmd": "echo tested"})
        self.assertEqual(authorize_tool("file_edit", {"action": "delete", "path": "file.txt"}, full)["action"], "delete")
        for name, args in (("new_unreviewed_tool", {}), ("file_edit", {"action": "mystery"}), ("task_manage", {"action": []})):
            with self.subTest(name=name), self.assertRaises(AuthorizationError):
                authorize_tool(name, args, full)
        with self.assertRaises(AuthorizationError):
            authorize_tool("exec_command", {"cmd": "echo rejected"}, {**full, "boundary": "workspace"})

    def test_batched_and_unreviewed_protocol_operations_are_rejected(self):
        read = self.grant("read")
        for doc in ([{"jsonrpc": "2.0", "method": "tools/call"}], {"jsonrpc": "2.0", "method": "experimental/admin"},
                    {"method": "tools/list"}):
            with self.assertRaises(AuthorizationError):
                authorize_rpc(doc, read)

    def test_visible_tools_and_mixed_action_enums_follow_grant_for_json_and_sse(self):
        doc = {"jsonrpc": "2.0", "id": 1, "result": {"tools": [
            {"name": "read_file"}, {"name": "exec_command"}, {"name": "file_edit"},
            {"name": "task_manage", "inputSchema": {"properties": {"action": {"enum": ["get", "create"]}}}},
            {"name": "unknown_tool", "annotations": {"readOnlyHint": True}},
        ]}}
        out = json.loads(filter_tools_payload(json.dumps(doc).encode(), self.grant("read")))
        self.assertEqual([t["name"] for t in out["result"]["tools"]], ["read_file", "task_manage"])
        self.assertEqual(out["result"]["tools"][1]["inputSchema"]["properties"]["action"]["enum"], ["list", "get"])
        sse = b"event: message\ndata: " + json.dumps(doc).encode() + b"\n\n"
        out_sse = filter_tools_payload(sse, self.grant("read"))
        self.assertNotIn(b"exec_command", out_sse)
        self.assertIn(b"read_file", out_sse)


class ToolPolicyHTTPTests(unittest.TestCase):
    setUp = auth_fixtures.ConsentHTTPTests.setUp
    tearDown = auth_fixtures.ConsentHTTPTests.tearDown
    http = auth_fixtures.ConsentHTTPTests.http

    def test_daily_browser_owner_is_bound_and_close_reclaims_it(self):
        _, token, grant, _ = issue_grant(self.server.authorization_store, permission="daily")
        headers = {**self.public, "Authorization": "Bearer " + token["access_token"]}
        def call(name, arguments):
            return self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}, headers)
        st, _, body = call("browser_session", {"action": "start"})
        self.assertEqual(st, 200, body)
        owned = self.server.authorization_store.validate(token["access_token"], RESOURCE)
        self.assertEqual(len(owned["browser_session_hashes"]), 1)
        st, _, body = call("browser_act", {"session_id": "new-isolated-browser", "actions": [{"action": "goto", "url": "https://example.com"}]})
        self.assertEqual(st, 200, body)
        st, _, body = call("browser_snapshot", {"session_id": "someone-else"})
        self.assertEqual(st, 403, body)
        st, _, body = call("browser_session", {"action": "close", "session_id": "new-isolated-browser"})
        self.assertEqual(st, 200, body)
        self.assertEqual(self.server.authorization_store.validate(token["access_token"], RESOURCE)["browser_session_hashes"], [])

    def test_daily_external_browser_reuse_is_cleaned_without_leaking_details(self):
        self.upstream.browser_mode = "external_discovered"
        _, token, grant, _ = issue_grant(self.server.authorization_store, permission="daily")
        st, _, body = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                "params": {"name": "browser_session", "arguments": {"action": "start"}}},
                                {**self.public, "Authorization": "Bearer " + token["access_token"]})
        self.assertEqual(st, 403, body)
        self.assertNotIn(b"must not leak external title", body)
        self.assertEqual(len(self.upstream.calls), 2)
        cleanup = self.upstream.calls[1]["params"]
        self.assertEqual(cleanup["name"], "browser_session")
        self.assertEqual(cleanup["arguments"], {"action": "close", "session_id": "new-isolated-browser"})
        self.assertFalse(self.server.authorization_store.validate(token["access_token"], RESOURCE).get("browser_session_hashes"))

    def test_forbidden_tools_never_reach_executor_or_native_task_engine(self):
        _, token, _, _ = issue_grant(self.server.authorization_store, permission="read")
        headers = {**self.public, "Authorization": "Bearer " + token["access_token"]}
        for name, args in (("file_edit", {"action": "delete", "path": "notes.txt"}),
                           ("task_manage", {"action": "create", "title": "must not exist"}),
                           ("exec_command", {"cmd": "side effect"})):
            st, _, body = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                    "params": {"name": name, "arguments": args}}, headers)
            self.assertEqual(st, 403, body)
        self.assertEqual(self.upstream.calls, [])
        self.assertFalse(Path(self.temp.name, "tasks").exists())

    def test_daily_file_paths_are_normalized_before_dispatch_and_full_can_admin(self):
        self.server.authorization_store.workspace_root = os.path.join(self.temp.name, "workspace")
        os.makedirs(self.server.authorization_store.workspace_root)
        _, daily, _, _ = issue_grant(self.server.authorization_store, permission="daily")
        _, full, _, _ = issue_grant(self.server.authorization_store, permission="full")
        for token, name, args in ((daily, "file_edit", {"action": "add", "path": "notes.txt", "content": "hello"}),
                                  (full, "exec_command", {"cmd": "fake executor only"})):
            st, _, body = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                    "params": {"name": name, "arguments": args}},
                                    {**self.public, "Authorization": "Bearer " + token["access_token"]})
            self.assertEqual(st, 200, body)
        self.assertEqual(self.upstream.calls[0]["params"]["arguments"]["path"], os.path.join(self.temp.name, "workspace", "notes.txt"))
        self.assertEqual(len(self.upstream.calls), 2)

    def test_list_filters_permission_and_direct_hidden_call_is_denied(self):
        _, token, _, _ = issue_grant(self.server.authorization_store, permission="read")
        headers = {**self.public, "Authorization": "Bearer " + token["access_token"]}
        st, _, body = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}, headers)
        self.assertEqual(st, 200, body)
        names = [tool["name"] for tool in json.loads(body)["result"]["tools"]]
        self.assertIn("read_file", names)
        self.assertNotIn("file_edit", names)
        self.assertNotIn("exec_command", names)
        self.assertEqual(len(self.upstream.calls), 1)
        st, _, body = self.http("POST", "/mcp", {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                                "params": {"name": "exec_command", "arguments": {"cmd": "denied"}}}, headers)
        self.assertEqual(st, 403, body)
        self.assertEqual(len(self.upstream.calls), 1)


if __name__ == "__main__":
    unittest.main()
