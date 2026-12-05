"""Disposable OAuth + Shield + native MCP regression (not a live Google test).

Run with python tests/test_optional_skill_gateway.py [--exe path-to-candidate].
All HTTP traffic stays on loopback; no browser, real OAuth grant, or real Google
callback is used. The temporary client follows the gateway's Gemini consent path.
"""
import argparse
import os
from pathlib import Path
import shutil
import tempfile
import time
import urllib.parse
from unittest import mock

import test_public_mcp_native_core as harness


def check(core_exe):
    if os.name != "nt":
        raise RuntimeError("The native Windows core is required")
    callback_uri = "https://oauth-redirect.googleusercontent.com/r/relay-fixture"
    with tempfile.TemporaryDirectory(prefix="optional-skill-gateway-") as folder, mock.patch.object(harness, "WORK", Path(folder)):
        candidate = harness.Candidate({"stages": {}})
        try:
            candidate.prepare()
            shutil.copy2(core_exe, candidate.executable)
            missing = candidate.run_root / "not-a-skill-library"
            candidate.env["RELAYCORE_EXTERNAL_SKILLS_DIR"] = str(missing)
            candidate.start_core_and_verify()
            candidate.start_shield()
            route = harness.LocalPublicRoute(candidate)

            def fixture_consent(url, remaining):
                harness.require(harness.client._origin(url) == harness.PUBLIC_ORIGIN, "wrong_fixture_origin")
                parsed = urllib.parse.urlsplit(url)
                status, _, _ = harness.raw_http(candidate.base, "GET", parsed.path + "?" + parsed.query,
                    headers={"Host": urllib.parse.urlsplit(harness.PUBLIC_ORIGIN).netloc, "X-Forwarded-Proto": "https"})
                harness.require(status == 200, "expected_desktop_approval_path")
                pending = candidate.local("GET", "/studio/oauth/pending")
                rows = (pending.value or {}).get("requests", [])
                harness.require(len(rows) == 1 and rows[0]["platform"] == "gemini", "not_gemini_branch")
                # This owner token was minted by this test for this disposable server.
                approved = candidate.local("POST", "/studio/oauth/decision",
                    {"request_id": rows[0]["request_id"], "decision": "allow", "permission": "read", "lifetime": "1h"})
                local_url = (approved.value or {}).get("continue_url", "")
                harness.require(approved.status == 200 and harness.client._origin(local_url) == candidate.base,
                                "not_a_local_completion")
                result = harness.client.Transport(time.monotonic() + min(remaining, 8)).request("GET", local_url)
                redirect = result.headers.get("location", "")
                harness.require(result.status == 303 and redirect.partition("?")[0] == callback_uri, "wrong_callback")
                return redirect  # Parse the code locally. Do not visit the callback.

            probe = harness.client.MCPAcceptance(harness.PUBLIC_ORIGIN + "/mcp", transport=route,
                read_tool="read_file", arguments={"path": str(candidate.marker_path)},
                evidence_kind="disposable_native_core_simulated_gemini")
            report = probe.run(redirect_uri=callback_uri, consent=fixture_consent)
            harness.require(report["status"] == "pass", "fixture_protocol_failed")
            harness.require(harness.tool_object(route.read_result).get("content") == candidate.marker, "marker_mismatch")
            harness.require(not missing.exists(), "missing_source_was_created")
        finally:
            candidate.close()
            candidate.remove_files()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=harness.ROOT / "bin" / "relaystudio-core.exe")
    check(parser.parse_args().exe.resolve(strict=True))
    print("PASS: simulated Gemini consent, real Shield + core initialize/list/read; missing library not created. No Google connection.")
