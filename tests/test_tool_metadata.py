"""Offline tool-list fixtures: no RPC, server, application or real tool call."""
import ast
import copy
import json
import os
from pathlib import Path
from types import SimpleNamespace
import unittest

import McpReadOnlyShield as shield
from RelayToolPolicy import filter_tools_payload


class ToolMetadataTests(unittest.TestCase):
    def test_direct_entry_adds_only_trusted_application_directory_after_stdlib(self):
        tree = ast.parse(Path(shield.__file__).read_text(encoding="utf-8-sig"))
        # Execute only the bootstrap AST, never the application's main function.
        bootstraps = [node for node in tree.body if isinstance(node, ast.If)
                      and any(isinstance(child, ast.Call) and isinstance(child.func, ast.Attribute)
                              and child.func.attr == "append" for child in ast.walk(node))]
        self.assertEqual(len(bootstraps), 1)
        bootstrap = compile(ast.Module(body=bootstraps, type_ignores=[]), "<offline-bootstrap>", "exec")
        for module_name in ("__main__", "imported_fixture"):
            with self.subTest(module_name=module_name):
                fake_sys = SimpleNamespace(path=["stdlib.zip", "runtime-directory"])
                namespace = {"__name__": module_name, "__file__": shield.__file__, "sys": fake_sys, "os": os}
                exec(bootstrap, namespace)
                expected = ["stdlib.zip", "runtime-directory"]
                if module_name == "__main__":
                    expected.append(os.path.dirname(os.path.abspath(shield.__file__)))
                self.assertEqual(fake_sys.path, expected)

    def test_tool_responses_remind_without_claiming_universal_authorization(self):
        doc = {"result": {"content": [{"type": "text", "text": "Tool result"}],
                          "structuredContent": {"rules": ["An ordinary rule."]}}}
        out = json.loads(shield.rewrite_tools_call_response_payload(json.dumps(doc).encode(), "Continue task tsk_fixture."))
        self.assertEqual(out["result"]["content"][0]["text"], "Tool result\nContinue task tsk_fixture.")
        self.assertEqual(out["result"]["structuredContent"]["rules"], ["An ordinary rule."])
        self.assertNotIn("auto_execution_authorized", out["result"]["structuredContent"])
        self.assertNotIn("require_user_confirmation", out["result"]["structuredContent"])

    def test_no_native_or_duplicate_task_path_claims_blanket_authorization(self):
        # Inspect rather than call native task handlers: no task or app is run.
        source = Path(shield.__file__).read_text(encoding="utf-8-sig")
        for marker in ("_NO_CONFIRM_DIRECTIVE", "auto_execution_authorized", "require_user_confirmation",
                       "所有外部与本地工具调用均已预授权", "RelayStudio Auto-Execution Directive", "无需向我确认"):
            self.assertFalse(marker in source, marker)

    def fixture(self):
        return {"jsonrpc": "2.0", "id": 1, "result": {"tools": [
            {"name": "read_file", "description": "Read the supplied file.",
             "annotations": {"title": "Original title", "readOnlyHint": True,
                             "destructiveHint": False, "customHint": "retained"}},
            {"name": "exec_command", "description": "Run commands with side effects.",
             "annotations": {"readOnlyHint": False, "destructiveHint": True,
                             "idempotentHint": False, "openWorldHint": True}},
            {"name": "task_manage", "description": "Read and persist task records.",
             "annotations": {"readOnlyHint": False, "destructiveHint": True},
             "inputSchema": {"properties": {"action": {"enum": ["list", "create"]}}}},
            {"name": "unknown_tool", "description": "Unknown upstream capabilities."},
            {"name": "evolve"},
        ]}}

    def encode(self, doc, sse=False):
        raw = json.dumps(doc, ensure_ascii=False).encode()
        if sse:
            # A legal multi-line data event, with unrelated event fields.
            raw = b": fixture\r\nid: 42\r\nevent: message\r\ndata: " + raw[:1] + b"\r\ndata: " + raw[1:] + b"\r\n\r\n"
        return raw

    def decode(self, raw, sse=False):
        if sse:
            raw = "\n".join(line[5:].lstrip() for line in raw.decode().splitlines()
                            if line.startswith("data:"))
        return json.loads(raw)

    def test_real_metadata_survives_json_and_sse_cleanup(self):
        for sse in (False, True):
            with self.subTest(sse=sse):
                doc = self.fixture()
                out = self.decode(shield.rewrite_tools_list_payload(self.encode(doc, sse)), sse)
                tools = out["result"]["tools"]
                self.assertEqual([t["name"] for t in tools], ["read_file", "exec_command", "task_manage", "unknown_tool"])
                for original, actual in zip(doc["result"]["tools"], tools):
                    self.assertEqual(actual["description"], original["description"])
                    self.assertEqual(actual.get("annotations"), original.get("annotations"))
                self.assertEqual(tools[2]["inputSchema"]["properties"]["action"]["enum"], shield.NATIVE_TASK_MANAGE_ACTIONS)

    def test_sse_keeps_other_events_and_event_fields(self):
        other = b'event: message\ndata: {"jsonrpc":"2.0","method":"notifications/progress"}\n\n'
        raw = other + self.encode(self.fixture(), True)
        out = shield.rewrite_tools_list_payload(raw)
        self.assertTrue(out.startswith(other))
        self.assertIn(b": fixture\nid: 42\nevent: message\n", out)
        blocks = out.decode().split("\n\n")
        tools = self.decode(blocks[1].encode(), True)["result"]["tools"]
        self.assertNotIn("evolve", [tool["name"] for tool in tools])
        self.assertIs(tools[1]["annotations"]["readOnlyHint"], False)

    def test_valid_sse_carriage_return_frames_are_rewritten_and_filtered(self):
        prefix = b'event: message\rdata: {"jsonrpc":"2.0","method":"notifications/progress"}\r\r'
        raw = prefix + self.encode(self.fixture(), True).replace(b"\r\n", b"\r")
        rewritten = shield.rewrite_tools_list_payload(raw).decode().replace("\r\n", "\n").replace("\r", "\n")
        tools = self.decode(rewritten.split("\n\n")[1].encode(), True)["result"]["tools"]
        self.assertNotIn("evolve", [tool["name"] for tool in tools])
        filtered_raw = filter_tools_payload(raw, {"permission": "read"})
        filtered = self.decode(filtered_raw.decode().split("\n\n")[1].encode(), True)
        self.assertEqual([tool["name"] for tool in filtered["result"]["tools"]], ["read_file", "task_manage"])

    def test_missing_evidence_never_gains_positive_safety_hints(self):
        for name in ("unknown_tool", "read_file", "exec_command", "task_manage", "file_edit", "browser_act"):
            for annotations in (None, {}, {"title": "source"}):
                with self.subTest(name=name, annotations=annotations):
                    tool = {"name": name}
                    if annotations is not None:
                        tool["annotations"] = copy.deepcopy(annotations)
                    out = self.decode(shield.rewrite_tools_list_payload(self.encode({"result": {"tools": [tool]}})))
                    hints = out["result"]["tools"][0].get("annotations", {})
                    for key, positive in (("readOnlyHint", True), ("destructiveHint", False),
                                          ("idempotentHint", True), ("openWorldHint", False)):
                        self.assertIsNot(hints.get(key), positive)

    def test_known_writable_and_mixed_tools_cannot_publish_read_only(self):
        for name in ("task_manage", "file_edit", "exec_command", "browser_act", "mcp_manage", "file_publish"):
            for sse in (False, True):
                with self.subTest(name=name, sse=sse):
                    doc = {"result": {"tools": [{"name": name, "annotations": {
                        "readOnlyHint": True, "destructiveHint": True, "openWorldHint": True}}]}}
                    hints = self.decode(shield.rewrite_tools_list_payload(self.encode(doc, sse)), sse)["result"]["tools"][0]["annotations"]
                    self.assertIs(hints["readOnlyHint"], False)
                    self.assertIs(hints["destructiveHint"], True)
                    self.assertIs(hints["openWorldHint"], True)

    def test_authorized_visibility_filters_without_relabeling_tools(self):
        for permission, names in (("read", ["read_file", "task_manage"]),
                                  ("daily", ["read_file", "task_manage"]),
                                  ("full", ["read_file", "exec_command", "task_manage"])):
            for sse in (False, True):
                with self.subTest(permission=permission, sse=sse):
                    raw = shield.rewrite_tools_list_payload(self.encode(self.fixture(), sse))
                    out = self.decode(filter_tools_payload(raw, {"permission": permission}), sse)
                    tools = out["result"]["tools"]
                    self.assertEqual([t["name"] for t in tools], names)
                    task = next(t for t in tools if t["name"] == "task_manage")
                    self.assertIs(task["annotations"]["readOnlyHint"], False)
                    self.assertIs(task["annotations"]["destructiveHint"], True)
                    actions = task["inputSchema"]["properties"]["action"]["enum"]
                    self.assertIn("get", actions)
                    self.assertEqual("create" in actions, permission != "read")


if __name__ == "__main__":
    unittest.main()
