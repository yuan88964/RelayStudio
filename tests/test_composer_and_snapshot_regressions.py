import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

import McpReadOnlyShield as shield


class ComposerAndSnapshotRegressionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="relay-composer-reg-")
        self.root = Path(self.tmp.name)
        self.data_root = self.root / "data"
        self.tasks_root = self.root / "tasks"
        self.logs_dir = self.data_root / "logs"
        self.wb_path = self.logs_dir / "web-bridge-state.json"
        self.logs_dir.mkdir(parents=True, exist_ok=True)
        self.tasks_root.mkdir(parents=True, exist_ok=True)

    def tearDown(self):
        self.tmp.cleanup()

    def test_probe_pipeline_state_mtime_is_bounded_with_many_dirs(self):
        ws = self.root / "ws-many"
        eng_tmp = ws / "engine-data" / "tmp"
        eng_tmp.mkdir(parents=True, exist_ok=True)
        for idx in range(120):
            (eng_tmp / f"run-{idx:03d}").mkdir()
        (ws / ".scratch").mkdir(parents=True, exist_ok=True)
        state_file = ws / ".scratch" / "pipeline.state.json"
        state_file.write_text('{"ok": true}', encoding="utf-8")
        expected_mtime = os.path.getmtime(state_file)

        t0 = time.monotonic()
        probed = shield._probe_pipeline_state_mtime(str(ws))
        elapsed_ms = (time.monotonic() - t0) * 1000.0

        self.assertGreaterEqual(probed, expected_mtime - 0.001)
        self.assertLess(elapsed_ms, 150.0, f"bounded probe took {elapsed_ms:.1f}ms")

    def test_snapshot_preserves_cached_models_by_provider_when_tab_is_offline(self):
        stale_iso = "2020-01-01T00:00:00Z"
        cached_catalog = [
            {"id": "gpt-6", "slug": "gpt-6", "title": "GPT-6", "efforts": ["low", "medium", "high"]},
            {"id": "gpt-6-thinking", "slug": "gpt-6-thinking", "title": "GPT-6", "efforts": ["medium", "high"]},
        ]
        wb = shield._default_web_bridge_state()
        wb["tabs"] = {
            "tab_stale": {
                "tab_id": "tab_stale",
                "provider": "chatgpt",
                "conv_uuid": "conv-stale-1",
                "browser": "Chrome",
                "browser_profile": "Chrome:Default",
                "last_seen_at": stale_iso,
            }
        }
        wb["available_models"] = cached_catalog
        wb["available_models_by_provider"] = {"chatgpt": cached_catalog}
        wb["models_cache"] = {
            "by_provider": {"chatgpt": cached_catalog},
            "by_carrier": {"chatgpt|Chrome:Default": cached_catalog},
        }
        self.wb_path.write_text(json.dumps(wb, ensure_ascii=False), encoding="utf-8")

        snap = shield.build_studio_snapshot(str(self.data_root), str(self.tasks_root), str(self.wb_path))
        self.assertTrue(snap.get("ok"))
        wb_out = snap["web_bridge"]
        self.assertEqual(wb_out["connected_providers"], [])
        self.assertEqual(wb_out["available_models_by_provider"].get("chatgpt"), [])
        cached_out = wb_out.get("cached_models_by_provider") or {}
        self.assertEqual([m["id"] for m in cached_out.get("chatgpt", [])], ["gpt-6", "gpt-6-thinking"])

    def test_update_tab_and_bindings_respects_user_locked_carrier(self):
        state = shield._default_web_bridge_state()
        state["session_bindings"]["tsk_locked"] = {
            "session_key": "tsk_locked",
            "provider": "chatgpt",
            "browser": "Chrome",
            "browser_profile": "Chrome:jury81222",
            "carrier": "Chrome:jury81222",
            "user_locked_carrier": True,
            "user_locked_browser": True,
            "conv_uuid": "",
        }
        tasks_by_id = {"tsk_locked": {"SessionKey": "tsk_locked", "_updated_epoch": time.time()}}
        tab_payload = {
            "tab_id": "tab_desktop",
            "provider": "chatgpt",
            "conv_uuid": "conv-adopted-1",
            "browser": "Desktop",
            "browser_profile": "Desktop:ChatGPT",
            "page_hints": ["tsk_locked"],
            "is_generating": False,
        }
        shield._update_tab_and_bindings(
            state,
            tab_payload,
            default_browser="Chrome",
            default_profile="Chrome:Default",
            tasks_by_id=tasks_by_id,
            now_iso="2026-11-14T12:00:00Z",
        )
        binding = state["session_bindings"]["tsk_locked"]
        self.assertEqual(binding["browser_profile"], "Chrome:jury81222")
        self.assertEqual(binding["carrier"], "Chrome:jury81222")

    def test_set_task_composer_config_changed_fields_prevents_clobber(self):
        wb = shield._default_web_bridge_state()
        wb["session_bindings"]["__new_task__"] = {
            "session_key": "__new_task__",
            "provider": "chatgpt",
            "browser": "Desktop",
            "browser_profile": "Desktop:ChatGPT",
            "carrier": "Desktop:ChatGPT",
            "carrier_by_provider": {"chatgpt": "Desktop:ChatGPT", "gemini": "Chrome:jury81222"},
            "target_model": "gpt-6-instant",
            "reasoning_effort": "none",
        }
        self.wb_path.write_text(json.dumps(wb, ensure_ascii=False), encoding="utf-8")

        # 1) Updating only target_model='gpt-6' even while stale reasoning_effort='none' is in payload
        res1 = shield.handle_studio_action(
            str(self.data_root),
            str(self.tasks_root),
            str(self.wb_path),
            {
                "action": "set_task_composer_config",
                "session_key": "__new_task__",
                "target_model": "gpt-6",
                "reasoning_effort": "none",
                "changed_fields": ["target_model"],
            },
        )
        self.assertTrue(res1.get("ok"))
        state1 = json.loads(self.wb_path.read_text(encoding="utf-8"))
        b1 = state1["session_bindings"]["__new_task__"]
        self.assertEqual(b1["target_model"], "gpt-6")
        self.assertEqual(b1["reasoning_effort"], "inherit")

        # 2) Switching provider to gemini resolves Chrome carrier while keeping chatgpt carrier intact
        res2 = shield.handle_studio_action(
            str(self.data_root),
            str(self.tasks_root),
            str(self.wb_path),
            {
                "action": "set_task_composer_config",
                "session_key": "__new_task__",
                "provider": "gemini",
                "changed_fields": ["provider"],
            },
        )
        self.assertTrue(res2.get("ok"))
        state2 = json.loads(self.wb_path.read_text(encoding="utf-8"))
        b2 = state2["session_bindings"]["__new_task__"]
        self.assertEqual(b2["provider"], "gemini")
        self.assertEqual(b2["browser_profile"], "Chrome:jury81222")
        self.assertEqual(b2["carrier_by_provider"]["chatgpt"], "Desktop:ChatGPT")
        self.assertEqual(b2["carrier_by_provider"]["gemini"], "Chrome:jury81222")

    def test_shieldz_exposes_private_transport_boolean(self):
        server = shield.ShieldServer(
            ("127.0.0.1", 0),
            "http://127.0.0.1:19999/mcp",
            activity_path=str(self.logs_dir / "activity.json"),
            data_root=str(self.data_root),
            tasks_root=str(self.tasks_root),
            start_guardian=False,
            studio_local_token="tok-local",
        )
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_port}/shieldz"
            with urllib.request.urlopen(url, timeout=3) as resp:
                data_false = json.loads(resp.read().decode("utf-8"))
            self.assertTrue(data_false.get("ok"))
            self.assertIs(data_false.get("private_transport"), False)

            server.private_listen_port = 18766
            with urllib.request.urlopen(url, timeout=3) as resp:
                data_true = json.loads(resp.read().decode("utf-8"))
            self.assertIs(data_true.get("private_transport"), True)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
