"""Isolated blocked-task dispatch regressions (no live queues, servers or browsers).

Run with a parent process deadline of 60 seconds; this module never sleeps.
RELAYSTUDIO_TEST_SHIELD_PATH selects the source file read by this test process.
All mutable task/data/bridge files belong to a TemporaryDirectory.  The actual
snapshot, guardian, poll, cold-start and Desktop selection code is exercised.
Only external maintenance, local settings discovery and dispatch carriers are
replaced.  Already-issued browser claims are outside this suite's contract.
"""
from __future__ import annotations

import copy
import importlib.util
import inspect
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from unittest import mock

sys.dont_write_bytecode = True
REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))
SOURCE_PATH = Path(os.environ.get("RELAYSTUDIO_TEST_SHIELD_PATH") or REPO_ROOT / "McpReadOnlyShield.py").resolve()
_MODULE_NAME = "relay_blocked_task_test_shield"
_SPEC = importlib.util.spec_from_file_location(_MODULE_NAME, SOURCE_PATH)
if _SPEC is None or _SPEC.loader is None:
    raise RuntimeError("Cannot load selected Shield source")
shield = importlib.util.module_from_spec(_SPEC)
sys.modules[_MODULE_NAME] = shield
_SPEC.loader.exec_module(shield)

SUITE_DEADLINE_SECONDS = 60.0
_SUITE_STARTED = time.monotonic()


class BlockedTaskAutoDispatchTests(unittest.TestCase):
    TASK_ID = "tsk_000000000000b108"
    OTHER_TASK_ID = "tsk_000000000000b109"
    CONV = "a0000000-0000-4000-8000-000000000108"
    TAB_ID = "tab_blocked_fixture"
    PROFILE = "Chrome:Profile 1"

    def setUp(self):
        self.assertLess(time.monotonic() - _SUITE_STARTED, SUITE_DEADLINE_SECONDS)
        self.tmp = tempfile.TemporaryDirectory(prefix="relay-blocked-dispatch-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.data_root = str(self.root / "data")
        self.tasks_root = str(self.root / "engine-data" / "tasks")
        self.wb_path = str(self.root / "data" / "logs" / "web-bridge-state.json")
        Path(self.data_root, "logs").mkdir(parents=True)
        Path(self.tasks_root).mkdir(parents=True)
        self.now = 1800000000.0
        self._patch(shield.time, "time", side_effect=lambda: self.now)
        self._patch(shield, "_utc_now_iso", side_effect=lambda: self.iso(self.now))
        self._patch(shield, "_HOST_SIDE_EFFECTS_ENABLED", new=False)
        self._patch(shield, "_ASYNC_COLD_START_ON_ENQUEUE", new=False)
        self._patch(shield, "_get_local_settings", return_value={"auto_archive_completed_mode": "off"})
        self._patch(shield, "_get_default_browser_profile", return_value=self.PROFILE)
        self.maintenance = self._patch(shield, "_run_host_maintenance", return_value=None)
        self.forbidden_calls = {
            "launch_browser_url": self._patch(shield, "launch_browser_url", side_effect=self._unexpected_side_effect),
            "find_cdp_endpoint": self._patch(shield.RelayCdp, "find_cdp_endpoint", side_effect=self._unexpected_side_effect),
            "upstream_open": self._patch(shield._UPSTREAM_OPENER, "open", side_effect=self._unexpected_side_effect),
            "socket_connect": self._patch(socket, "create_connection", side_effect=self._unexpected_side_effect),
            "subprocess_popen": self._patch(subprocess, "Popen", side_effect=self._unexpected_side_effect),
            "subprocess_run": self._patch(subprocess, "run", side_effect=self._unexpected_side_effect),
        }
        self._write_task("active")

    def tearDown(self):
        # Production error handlers may catch the sentinel AssertionError.
        # The retained mocks still prove that no forbidden call was attempted.
        for label, forbidden_call in self.forbidden_calls.items():
            with self.subTest(forbidden_external_call=label):
                forbidden_call.assert_not_called()

    def _patch(self, target, name, **kwargs):
        patcher = mock.patch.object(target, name, **kwargs)
        result = patcher.start()
        self.addCleanup(patcher.stop)
        return result

    @staticmethod
    def iso(epoch):
        return datetime.fromtimestamp(epoch, timezone.utc).isoformat().replace("+00:00", "Z")

    @staticmethod
    def _unexpected_side_effect(*args, **kwargs):
        raise AssertionError("Unexpected external process, browser or network operation")

    def _write_task(self, status, task_id=None, complete=False):
        task_id = task_id or self.TASK_ID
        old = self.iso(self.now - 600)
        doc = {
            "schema_version": 1,
            "id": task_id,
            "title": "Isolated blocked dispatch fixture",
            "goal": "Continue only the isolated fixture",
            "status": status,
            "created_at": old,
            "updated_at": old,
            "summary": "Fixture waiting for the second step",
            "steps": [
                {"id": "1", "title": "First fixture step", "status": "completed", "updated_at": old},
                {"id": "2", "title": "Second fixture step",
                 "status": "completed" if complete else "in_progress", "updated_at": old},
            ],
        }
        shield._write_task_doc(self.tasks_root, doc)
        return doc

    def _tab(self, unusable=False, desktop=False):
        profile = "Desktop:ChatGPT" if desktop else self.PROFILE
        return {
            "tab_id": shield.DesktopAppBridge.TAB_ID if desktop else self.TAB_ID,
            "provider": "chatgpt",
            "browser": "Desktop" if desktop else "Chrome",
            "browser_profile": profile,
            "conv_uuid": self.CONV,
            "url": "https://chatgpt.com/c/" + self.CONV,
            "native_url": "app://-/index.html" if desktop else "",
            "page_hints": [self.TASK_ID],
            "last_seen_at": self.iso(self.now),
            "state_known": True,
            "sse_active": False,
            "is_generating": False,
            "is_dispatching": False,
            "has_user_draft": False,
            "has_composer": not unusable,
            "has_error": unusable,
            "has_load_error": unusable,
            "turn_seq": 0,
            "composer_text": "",
        }

    def _state(self, *, unusable=False, desktop=False, online=True):
        state = shield._default_web_bridge_state()
        profile = "Desktop:ChatGPT" if desktop else self.PROFILE
        state["auto_resend_config"].update({
            "enabled": True,
            "stall_seconds": 180,
            "stall_minutes": 3,
            "max_retries": 1,
            "auto_archive_completed_mode": "off",
        })
        state["session_bindings"][self.TASK_ID] = {
            "provider": "chatgpt",
            "browser": "Desktop" if desktop else "Chrome",
            "browser_profile": profile,
            "carrier": profile,
            "conv_uuid": self.CONV,
            "tab_id": shield.DesktopAppBridge.TAB_ID if desktop else self.TAB_ID,
            "auto_resend_enabled": True,
            "target_mode": "follow_window",
            "target_model": "inherit",
            "reasoning_effort": "inherit",
            "max_retries": 1,
            "retired_uuids": [],
            "retired_sessions": [],
        }
        if online:
            tab = self._tab(unusable=unusable, desktop=desktop)
            state["tabs"][tab["tab_id"]] = tab
        return state

    def _save(self, state):
        shield._save_web_bridge_state(self.wb_path, state)

    def _load(self):
        return shield._load_web_bridge_state(self.wb_path)

    def _snapshot_card(self):
        snap = shield.build_studio_snapshot(self.data_root, self.tasks_root, self.wb_path)
        cards = snap.get("sessions", []) + snap.get("archived_sessions", [])
        return next(card for card in cards if card["SessionKey"] == self.TASK_ID)

    def _guardian(self):
        return shield.run_guardian_tick(self.data_root, self.tasks_root, self.wb_path)

    def _message(self, *, mode="in_place_wakeup", manual=False, desktop=False, msg_id="msg_fixture"):
        return {
            "id": msg_id,
            "session_key": self.TASK_ID,
            "provider": "chatgpt",
            "conv_uuid": self.CONV,
            "mode": mode,
            "is_auto_wakeup": True,
            "manual_send": manual,
            "browser": "Desktop" if desktop else "Chrome",
            "browser_profile": "Desktop:ChatGPT" if desktop else self.PROFILE,
            "prompt": "Continue isolated fixture",
            "text": "Continue isolated fixture",
            "target_model": "inherit",
            "reasoning_effort": "inherit",
            "status": "pending",
            "created_at": self.iso(self.now - 10),
        }

    def _poll(self, *, handover_claim=False):
        tab = self._tab()
        if handover_claim:
            tab["handover_msg_id"] = "msg_fixture"
        return shield.handle_web_bridge_poll(self.wb_path, self.tasks_root, {
            "browser": "Chrome",
            "browser_profile": self.PROFILE,
            "browser_instance_id": "fixture_browser_instance",
            "tabs": [tab],
        })

    def _retirement(self, *, legacy=False, manual=False, desktop=False, reason="guardian_handover"):
        rec = {
            "id": "ret_fixture",
            "session_key": self.TASK_ID,
            "provider": "chatgpt",
            "conv_uuid": self.CONV,
            "tab_id": shield.DesktopAppBridge.TAB_ID if desktop else self.TAB_ID,
            "browser_profile": "Desktop:ChatGPT" if desktop else self.PROFILE,
            "operation": "archive",
            "reason": reason,
            "stop_before_archive": True,
            "stop_before_action": True,
            "archive_conversation": True,
            "close_tab": True,
            "status": "pending",
            "created_at": self.iso(self.now - 10),
        }
        if not legacy:
            rec.update({"is_auto_wakeup": not manual, "parent_msg_id": "" if manual else "msg_fixture"})
        if manual:
            rec["manual_send"] = True
        return rec

    def _desktop_tick(self, *, before_deliver=None, before_state=None, before_stop=None):
        calls = {"deliver": [], "retire": [], "stop": 0}
        page = self._tab(desktop=True)
        owner = self

        class FakeSession:
            def __init__(self, evaluate, hook_source, sleeper):
                pass

            def read_state(self):
                if before_state:
                    before_state()
                return copy.deepcopy(page)

            def deliver(self, message):
                if before_deliver:
                    before_deliver()
                calls["deliver"].append(copy.deepcopy(message))
                return {"ok": True, "conv_uuid": owner.CONV}

            def stop_generation(self):
                calls["stop"] += 1
                if before_stop:
                    before_stop()
                return True

            def execute_retire_actions(self, actions):
                calls["retire"].extend(copy.deepcopy(actions))
                return [r["conv_uuid"] for r in actions]

        with mock.patch.object(shield.RelayCdp, "ChatGptDesktopSession", FakeSession):
            result = shield.DesktopAppBridge.tick(
                self.wb_path, tasks_root=self.tasks_root,
                eval_fn=lambda expression, kind: {},
                sleep_fn=lambda seconds: None,
            )
        return result, calls

    def test_snapshot_blocked_preserves_progress_and_user_switches(self):
        self._write_task("blocked")
        self._save(self._state())
        card = self._snapshot_card()
        self.assertTrue(card.get("IsBlocked"), "Blocked must be explicit in the actual snapshot")
        self.assertEqual(card.get("Lifecycle"), "blocked")
        self.assertFalse(card.get("IsActive"))
        self.assertFalse(card.get("IsCompleted"))
        self.assertFalse(card.get("IsArchived"))
        self.assertEqual(card.get("CompletedStepCount"), 1)
        self.assertEqual(card.get("TotalStepCount"), 2)
        self.assertTrue(card.get("AutoResendEnabled"))
        saved = self._load()
        self.assertTrue(saved["auto_resend_config"]["enabled"])
        self.assertTrue(saved["session_bindings"][self.TASK_ID]["auto_resend_enabled"])

    def test_active_guardian_positive_controls_for_both_modes(self):
        for unusable, mode in ((False, "in_place_wakeup"), (True, "new_window_handover")):
            with self.subTest(mode=mode):
                self._write_task("active")
                self._save(self._state(unusable=unusable))
                out = self._guardian()
                pending = [m for m in self._load()["queue"] if m.get("status") == "pending"]
                self.assertEqual(len(out.get("actions", [])), 1)
                self.assertEqual(len(pending), 1)
                self.assertEqual(pending[0]["mode"], mode)
                self.assertTrue(pending[0]["is_auto_wakeup"])

    def test_blocked_guardian_neither_wakes_nor_retires_room(self):
        for unusable in (False, True):
            with self.subTest(unusable=unusable):
                self._write_task("blocked")
                self._save(self._state(unusable=unusable))
                out = self._guardian()
                saved = self._load()
                self.assertEqual(out.get("actions"), [])
                self.assertEqual(saved["queue"], [])
                self.assertEqual(saved["retire_actions"], [])
                binding = saved["session_bindings"][self.TASK_ID]
                self.assertEqual(binding["conv_uuid"], self.CONV)
                self.assertNotIn(self.CONV, binding.get("retired_uuids", []))
                self.assertTrue(binding["auto_resend_enabled"])

    def test_new_guardian_retirement_records_automatic_parent(self):
        self._save(self._state(unusable=True))
        self._guardian()
        saved = self._load()
        pending = [m for m in saved["queue"] if m.get("status") == "pending"]
        retirements = [r for r in saved["retire_actions"] if r.get("status") == "pending"]
        self.assertEqual(len(pending), 1)
        self.assertEqual(len(retirements), 1)
        self.assertTrue(retirements[0].get("is_auto_wakeup"))
        self.assertEqual(retirements[0].get("parent_msg_id"), pending[0]["id"])

    def test_blocked_poll_refuses_prequeued_auto_in_place_and_handover(self):
        for mode, claim in (("in_place_wakeup", False), ("new_window_handover", False), ("new_window_handover", True)):
            with self.subTest(mode=mode, claim=claim):
                self._write_task("active")
                state = self._state()
                state["queue"] = [self._message(mode=mode)]
                self._save(state)
                self._write_task("blocked")
                out = self._poll(handover_claim=claim)
                self.assertEqual(out["messages"], [])
                self.assertEqual(out["dispatches"], [])
                msg = self._load()["queue"][0]
                self.assertNotEqual(msg.get("status"), "claimed")
                self.assertFalse(msg.get("claimed_tab_id"))
                self.assertFalse(msg.get("browser_tab_opened"))

    def test_blocked_poll_keeps_manual_send_priority(self):
        self._write_task("blocked")
        state = self._state()
        state["queue"] = [self._message(mode="custom_message", manual=True)]
        self._save(state)
        out = self._poll()
        self.assertEqual([m["id"] for m in out["messages"]], ["msg_fixture"])
        self.assertEqual(self._load()["queue"][0]["status"], "claimed")

    def test_poll_suppresses_new_and_legacy_automatic_retirement(self):
        for legacy, reason in ((False, "guardian_handover"), (True, "guardian_handover"), (True, "guardian_error_handover")):
            with self.subTest(legacy=legacy, reason=reason):
                self._write_task("blocked")
                state = self._state()
                state["retire_actions"] = [self._retirement(legacy=legacy, reason=reason)]
                self._save(state)
                out = self._poll()
                self.assertEqual(out["retire_actions"], [])
                self.assertEqual(self._load()["session_bindings"][self.TASK_ID]["conv_uuid"], self.CONV)

    def test_poll_keeps_explicit_manual_retirement(self):
        for provenance in ("explicit_non_auto", "manual_over_auto", "manual_over_legacy"):
            with self.subTest(provenance=provenance):
                self._write_task("blocked")
                state = self._state()
                record = self._retirement(manual=True, legacy=provenance == "manual_over_legacy")
                if provenance == "explicit_non_auto":
                    record.pop("manual_send")
                elif provenance == "manual_over_auto":
                    record["is_auto_wakeup"] = True
                state["retire_actions"] = [record]
                self._save(state)
                out = self._poll()
                self.assertEqual([r["id"] for r in out["retire_actions"]], ["ret_fixture"])

    def test_resume_same_temporary_task_allows_new_automatic_dispatch(self):
        self._write_task("blocked")
        state = self._state()
        state["queue"] = [self._message(msg_id="msg_before_block")]
        self._save(state)
        self._poll()
        request = {
            "jsonrpc": "2.0", "id": "fixture-resume", "method": "tools/call",
            "params": {"name": "task_manage",
                       "arguments": {"action": "resume", "task_id": self.TASK_ID, "summary": "Fixture dependency available"}},
        }
        reply = shield.handle_native_task_manage(
            json.dumps(request).encode("utf-8"), self.tasks_root, self.data_root,
            activity_path="", wb_path=self.wb_path,
        )
        self.assertIsNotNone(reply)
        self.assertNotIn("error", json.loads(reply))
        doc = json.loads(Path(self.tasks_root, self.TASK_ID + ".json").read_text(encoding="utf-8"))
        self.assertEqual(doc["id"], self.TASK_ID)
        self.assertEqual(doc["status"], "active")
        self.assertEqual(len(list(Path(self.tasks_root).glob("tsk_*.json"))), 1)
        self.now += 600
        state = self._load()
        state["tabs"][self.TAB_ID] = self._tab()
        self._save(state)
        out = self._guardian()
        self.assertEqual(len(out.get("actions", [])), 1)
        pending = [m for m in self._load()["queue"] if m.get("status") == "pending"]
        self.assertEqual(len(pending), 1)
        self.assertNotEqual(pending[0]["id"], "msg_before_block")
        self.assertEqual(pending[0]["session_key"], self.TASK_ID)
        self.assertTrue(pending[0]["is_auto_wakeup"])
        self.assertEqual(self._snapshot_card().get("Lifecycle"), "active")

    def test_completed_and_archived_guardian_gates_remain_closed(self):
        for status in ("completed", "archived"):
            with self.subTest(status=status):
                self._write_task("completed" if status == "completed" else "active", complete=status == "completed")
                self._save(self._state(unusable=True))
                if status == "archived":
                    shield.save_task_archive_state(self.data_root, self.TASK_ID, "archived", reason="fixture")
                out = self._guardian()
                self.assertEqual(out.get("actions"), [])
                self.assertEqual(self._load()["queue"], [])
                card = self._snapshot_card()
                self.assertTrue(card.get("IsCompleted" if status == "completed" else "IsArchived"))
                self.assertFalse(card.get("IsBlocked", False))

    def test_blocked_cold_start_suppresses_auto_but_keeps_manual(self):
        for manual in (False, True):
            with self.subTest(manual=manual):
                self._write_task("blocked")
                state = self._state(online=False)
                state["queue"] = [self._message(mode="custom_message" if manual else "in_place_wakeup", manual=manual)]
                self._save(state)
                launcher = mock.Mock(return_value=True)
                jobs = shield.cold_start_pending_hosts(
                    self.wb_path, tasks_root=self.tasks_root,
                    launch_fn=launcher, now_epoch=self.now,
                )
                self.assertEqual(launcher.call_count, 1 if manual else 0)
                self.assertEqual(len(jobs), 1 if manual else 0)
                if manual:
                    self.assertTrue(jobs[0]["ok"])
                else:
                    self.assertFalse(self._load()["queue"][0].get("browser_tab_opened"))

    def test_cold_start_rechecks_task_before_launching_selected_job(self):
        self._write_task("active")
        state = self._state(online=False)
        state["queue"] = [self._message()]
        self._save(state)
        original_save = shield._save_web_bridge_state
        blocked_after_selection = []

        def save_then_block(path, payload):
            result = original_save(path, payload)
            selected = any(m.get("id") == "msg_fixture" and m.get("cold_started_at")
                           for m in payload.get("queue", []) if isinstance(m, dict))
            if selected and not blocked_after_selection:
                blocked_after_selection.append(True)
                self._write_task("blocked")
            return result

        launcher = mock.Mock(return_value=True)
        with mock.patch.object(shield, "_save_web_bridge_state", side_effect=save_then_block):
            jobs = shield.cold_start_pending_hosts(
                self.wb_path, tasks_root=self.tasks_root,
                launch_fn=launcher, now_epoch=self.now,
            )
        self.assertEqual(blocked_after_selection, [True])
        launcher.assert_not_called()
        self.assertEqual(jobs, [])
        self.assertNotEqual(self._load()["queue"][0]["status"], "claimed")

    def test_desktop_blocked_auto_never_delivers_or_retires(self):
        for mode in ("in_place_wakeup", "new_window_handover"):
            with self.subTest(mode=mode):
                self._write_task("blocked")
                state = self._state(desktop=True)
                state["queue"] = [self._message(mode=mode, desktop=True)]
                state["retire_actions"] = [self._retirement(desktop=True)]
                self._save(state)
                out, calls = self._desktop_tick()
                self.assertEqual(calls, {"deliver": [], "retire": [], "stop": 0})
                self.assertEqual(out.get("processed"), 0)
                self.assertNotEqual(self._load()["queue"][0].get("status"), "claimed")
                self.assertEqual(self._load()["session_bindings"][self.TASK_ID]["conv_uuid"], self.CONV)

    def test_desktop_blocked_manual_still_delivers_and_retires(self):
        self._write_task("blocked")
        state = self._state(desktop=True)
        state["queue"] = [self._message(mode="custom_message", manual=True, desktop=True)]
        state["retire_actions"] = [self._retirement(manual=True, desktop=True)]
        self._save(state)
        out, calls = self._desktop_tick()
        self.assertEqual([m["id"] for m in calls["deliver"]], ["msg_fixture"])
        self.assertEqual([r["id"] for r in calls["retire"]], ["ret_fixture"])
        self.assertEqual(calls["stop"], 1)
        self.assertEqual(out.get("processed"), 2)
        self.assertEqual(self._load()["queue"][0]["status"], "delivered")

    def test_desktop_rechecks_block_after_initial_pending_selection(self):
        self._write_task("active")
        state = self._state(desktop=True)
        state["queue"] = [self._message(desktop=True)]
        state["retire_actions"] = [self._retirement(desktop=True)]
        self._save(state)
        out, calls = self._desktop_tick(before_state=lambda: self._write_task("blocked"))
        self.assertEqual(calls, {"deliver": [], "retire": [], "stop": 0})
        self.assertEqual(out.get("processed"), 0)

    def test_desktop_rechecks_its_own_claim_before_delivery(self):
        self._write_task("active")
        state = self._state(desktop=True)
        state["queue"] = [self._message(desktop=True)]
        state["retire_actions"] = [self._retirement(desktop=True)]
        self._save(state)
        original_save = shield._save_web_bridge_state
        blocked_after_claim = []

        def save_then_block(path, payload):
            result = original_save(path, payload)
            own_claim = any(
                m.get("id") == "msg_fixture" and m.get("status") == "claimed"
                and m.get("claimed_tab_id") == shield.DesktopAppBridge.TAB_ID
                for m in payload.get("queue", []) if isinstance(m, dict)
            )
            if own_claim and not blocked_after_claim:
                blocked_after_claim.append(True)
                self._write_task("blocked")
            return result

        with mock.patch.object(shield, "_save_web_bridge_state", side_effect=save_then_block):
            out, calls = self._desktop_tick()
        self.assertEqual(blocked_after_claim, [True])
        self.assertEqual(calls, {"deliver": [], "retire": [], "stop": 0})
        self.assertEqual(out.get("processed"), 0)
        msg = next(m for m in self._load()["queue"] if m["id"] == "msg_fixture")
        self.assertEqual(msg["status"], "cancelled")
        self.assertEqual(msg.get("last_error"), "task_blocked_before_delivery")

    def test_desktop_offline_launch_obeys_block_and_manual_priority(self):
        for manual in (False, True):
            with self.subTest(manual=manual):
                self._write_task("blocked")
                state = self._state(desktop=True, online=False)
                state["queue"] = [self._message(
                    mode="custom_message" if manual else "in_place_wakeup",
                    manual=manual, desktop=True,
                )]
                self._save(state)
                launcher = mock.Mock(return_value={"ok": True})
                endpoint = mock.Mock(return_value={"port": None, "running": False})
                with mock.patch.multiple(
                    shield.DesktopAppBridge, _cached_port=None, _last_launch_at=0.0,
                    _last_restart_at=0.0, _last_probe_at=0.0,
                ):
                    out = shield.DesktopAppBridge.tick(
                        self.wb_path, tasks_root=self.tasks_root,
                        endpoint_fn=endpoint, launcher_fn=launcher,
                        sleep_fn=lambda seconds: None,
                    )
                self.assertEqual(launcher.call_count, 1 if manual else 0)
                self.assertEqual(out.get("processed"), 0)

    def test_desktop_rechecks_block_after_offline_endpoint_probe(self):
        self._write_task("active")
        state = self._state(desktop=True, online=False)
        state["queue"] = [self._message(desktop=True)]
        self._save(state)
        launcher = mock.Mock(return_value={"ok": True})

        def endpoint_then_block(cached_port):
            self._write_task("blocked")
            return {"port": None, "running": False}

        with mock.patch.multiple(
            shield.DesktopAppBridge, _cached_port=None, _last_launch_at=0.0,
            _last_restart_at=0.0, _last_probe_at=0.0,
        ):
            out = shield.DesktopAppBridge.tick(
                self.wb_path, tasks_root=self.tasks_root,
                endpoint_fn=endpoint_then_block, launcher_fn=launcher,
                sleep_fn=lambda seconds: None,
            )
        launcher.assert_not_called()
        self.assertEqual(out.get("processed"), 0)
        self.assertEqual(self._load()["queue"][0]["status"], "cancelled")

    def test_desktop_rechecks_block_between_external_dispatch_stages(self):
        for block_during in ("deliver", "stop_generation"):
            with self.subTest(block_during=block_during):
                self._write_task("active")
                state = self._state(desktop=True)
                if block_during == "deliver":
                    state["queue"] = [self._message(desktop=True)]
                state["retire_actions"] = [self._retirement(desktop=True)]
                self._save(state)
                block_task = lambda: self._write_task("blocked")
                out, calls = self._desktop_tick(
                    before_deliver=block_task if block_during == "deliver" else None,
                    before_stop=block_task if block_during == "stop_generation" else None,
                )
                self.assertEqual(len(calls["deliver"]), 1 if block_during == "deliver" else 0)
                self.assertEqual(calls["stop"], 1 if block_during == "stop_generation" else 0)
                self.assertEqual(calls["retire"], [], "No automatic archive or close after the task becomes blocked")
                self.assertEqual(out.get("processed"), 1 if block_during == "deliver" else 0)
                saved = self._load()
                self.assertEqual(saved["retire_actions"][0]["status"], "cancelled")
                self.assertEqual(saved["retire_actions"][0].get("last_error"), "task_blocked")
                task = json.loads(Path(self.tasks_root, self.TASK_ID + ".json").read_text(encoding="utf-8"))
                self.assertEqual(task["status"], "blocked")

    def test_retirement_coalescing_preserves_manual_intent_in_both_orders(self):
        params = inspect.signature(shield._enqueue_retire_action).parameters
        self.assertIn("is_auto_wakeup", params, "Retire records need explicit automatic provenance")
        self.assertIn("parent_msg_id", params)
        for manual_first in (False, True):
            with self.subTest(manual_first=manual_first):
                state = self._state()
                kinds = (False, True) if manual_first else (True, False)
                for automatic in kinds:
                    shield._enqueue_retire_action(
                        state, self.TASK_ID, self.CONV, browser_profile=self.PROFILE,
                        reason="guardian_handover" if automatic else "manual_archive",
                        now_iso=self.iso(self.now), stop_before_archive=automatic,
                        is_auto_wakeup=automatic, parent_msg_id="msg_fixture" if automatic else "",
                    )
                self.assertEqual(len(state["retire_actions"]), 1)
                rec = state["retire_actions"][0]
                self.assertIs(rec.get("is_auto_wakeup"), False)
                self.assertFalse(rec.get("parent_msg_id"))
                self.assertFalse(rec.get("stop_before_archive"))
                self.assertFalse(rec.get("stop_before_action"))
                self._write_task("blocked")
                self._save(state)
                self.assertEqual(len(self._poll()["retire_actions"]), 1)

    def test_retirement_coalescing_does_not_mix_task_ownership(self):
        params = inspect.signature(shield._enqueue_retire_action).parameters
        self.assertIn("is_auto_wakeup", params, "Retire records need explicit automatic provenance")
        state = self._state()
        self._write_task("blocked")
        self._write_task("active", task_id=self.OTHER_TASK_ID)
        for task_id, automatic in ((self.TASK_ID, True), (self.OTHER_TASK_ID, False)):
            shield._enqueue_retire_action(
                state, task_id, self.CONV, browser_profile=self.PROFILE,
                reason="guardian_handover" if automatic else "manual_archive",
                now_iso=self.iso(self.now), is_auto_wakeup=automatic,
                parent_msg_id="msg_fixture" if automatic else "",
            )
        self.assertEqual(len(state["retire_actions"]), 2)
        self.assertEqual(len({r["id"] for r in state["retire_actions"]}), 2)
        self._save(state)
        out = self._poll()
        self.assertEqual([r["session_key"] for r in out["retire_actions"]], [self.OTHER_TASK_ID])


if __name__ == "__main__":
    print("Shield source:", SOURCE_PATH)
    print("Required parent deadline:", SUITE_DEADLINE_SECONDS, "seconds")
    unittest.main(verbosity=2)
