#!/usr/bin/env python3
"""Offline regression tests for the disposable setup helper."""
import contextlib
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "smoke", Path(__file__).with_name("smoke-numes-setup.py")
)
smoke = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(smoke)
PROFILE = json.loads((smoke.ROOT / "config/numes-profile.json").read_text())


class SetupTest(unittest.TestCase):
    def test_profile_guardrails(self):
        self.assertEqual(PROFILE["format"], "openai")
        self.assertEqual(PROFILE["reasoning_effort"], "none")
        self.assertEqual(PROFILE["base_url"], "https://api.numes.ai/api/v1")
        self.assertTrue(PROFILE["model"].endswith(":free"))
        self.assertLessEqual(PROFILE["max_tokens"], 2048)
        self.assertLessEqual(PROFILE["rate_per_minute"], 120)
        self.assertNotIn("api_key", PROFILE)

    def test_rejects_missing_effort(self):
        bad = copy.deepcopy(PROFILE)
        del bad["reasoning_effort"]
        with self.assertRaisesRegex(RuntimeError, "reasoning_effort"):
            smoke.check_profile(bad, PROFILE)

    def test_rejects_exposed_key(self):
        with self.assertRaisesRegex(RuntimeError, "exposed"):
            smoke.check_profile({**PROFILE, "api_key": "synthetic"}, PROFILE)

    def test_rejects_unpersisted_retry(self):
        bad = copy.deepcopy(PROFILE)
        bad["retry"]["connect"]["attempts"] = 0
        with self.assertRaisesRegex(RuntimeError, "retry"):
            smoke.check_profile(bad, PROFILE)

    def run_flow(self, key="", live_ok=True):
        calls = []

        def fake_request(method, path, body=None, token=None):
            calls.append((method, path, body, token))
            if path == "/api/auth/init":
                self.assertEqual(body["setup_token"], "synthetic-setup-token")
                self.assertGreaterEqual(len(body["password"]), 32)
                return {"token": "synthetic-session"}
            if path == "/api/llm/profiles" and method == "GET":
                if not token:
                    raise RuntimeError("GET /api/llm/profiles: HTTP 401")
                # API returns an envelope and string IDs, not raw database rows.
                return {"profiles": [{**PROFILE, "id": "42", "is_default": True}]}
            if path == "/api/llm/profiles" and method == "POST":
                self.assertEqual(body["api_key"], key)
                return {"id": 42}
            if path == "/api/settings":
                return {"workers": 2, "task_concurrency_enabled": True,
                        "task_concurrency_limit": 1}
            if path == "/api/llm/test":
                self.assertEqual(body, {"profile_id": 42})
                return {"ok": live_ok}
            if path == "/api/llm/profiles/active":
                return {"ok": True}
            self.fail(f"Unexpected request {method} {path}")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            (root / "config/numes-profile.json").write_text(json.dumps(PROFILE))
            output = io.StringIO()
            with (patch.object(smoke, "ROOT", root),
                  patch.object(smoke, "wait_for_health"),
                  patch.object(smoke, "request", side_effect=fake_request),
                  patch.object(smoke.urllib.request, "urlopen") as ui,
                  patch.object(smoke.subprocess, "check_output", return_value=(
                      "artex | Setup token for the /setup page: synthetic-setup-token\n")),
                  patch.object(smoke.subprocess, "run") as restart,
                  patch.dict(os.environ, {"NUMES_API_KEY": key}),
                  contextlib.redirect_stdout(output)):
                ui.return_value.__enter__.return_value.read.return_value = b"<html>setup</html>"
                smoke.main()
                restart.assert_called_once()
            report = (root / "dist/setup-report.txt").read_text()
            for secret in ("synthetic-setup-token", "synthetic-session", key):
                if secret:
                    self.assertNotIn(secret, report + output.getvalue())
            return calls, report

    def test_no_secret_skips_only_live_test(self):
        calls, report = self.run_flow()
        self.assertIn("SKIPPED", report)
        self.assertFalse(any(path == "/api/llm/test" for _, path, _, _ in calls))

    def test_secret_enables_live_test(self):
        calls, report = self.run_flow(key="synthetic-numes-key")
        self.assertIn("Live Numes API: PASS", report)
        self.assertTrue(any(path == "/api/llm/test" for _, path, _, _ in calls))

    def test_live_failure_fails_setup(self):
        with self.assertRaisesRegex(RuntimeError, "Live Numes connection test failed"):
            self.run_flow(key="synthetic-numes-key", live_ok=False)


if __name__ == "__main__":
    unittest.main()
