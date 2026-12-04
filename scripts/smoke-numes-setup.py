#!/usr/bin/env python3
"""Claim a FRESH Compose install and verify its Numes configuration.

Only for disposable CI stacks: generates an unreported admin password. Never run
against an existing production instance. No scanning tasks are created.
"""
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
BASE = "http://127.0.0.1:8787"


def request(method, path, body=None, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(
        BASE + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=150) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        # Do not echo upstream responses: they can contain credentials.
        raise RuntimeError(f"{method} {path}: HTTP {exc.code}") from None


def wait_for_health():
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        try:
            if request("GET", "/api/health").get("ok") is True:
                return
        except (OSError, RuntimeError, ValueError):
            pass
        time.sleep(2)
    raise RuntimeError("ARTEX did not become healthy within 180 seconds")


def check_profile(saved, expected):
    for key, value in expected.items():
        if key == "api_key":
            continue
        if saved.get(key) != value:
            raise RuntimeError(f"Profile round-trip mismatch for {key}")
    if "api_key" in saved:
        raise RuntimeError("Profile API exposed the API key")


def main():
    wait_for_health()
    # The unauthenticated health endpoint alone doesn't verify the UI/auth/DB.
    with urllib.request.urlopen(BASE + "/setup/", timeout=15) as response:
        if b"<html" not in response.read().lower():
            raise RuntimeError("Embedded setup UI was not served")
    try:
        request("GET", "/api/llm/profiles")
    except RuntimeError as exc:
        if "HTTP 401" not in str(exc):
            raise
    else:
        raise RuntimeError("Profile API must require authentication")

    logs = subprocess.check_output(
        ["docker", "compose", "logs", "--no-color", "artex"],
        cwd=ROOT, text=True, stderr=subprocess.STDOUT,
    )
    matches = re.findall(r"Setup token for the /setup page:\s*(\S+)", logs)
    if not matches:
        raise RuntimeError("No first-run setup token found; use a fresh CI stack")
    auth = request("POST", "/api/auth/init", {
        "setup_token": matches[-1], "password": secrets.token_urlsafe(32),
    })
    token = auth["token"]
    profile = json.loads((ROOT / "config/numes-profile.json").read_text())
    api_key = os.environ.get("NUMES_API_KEY", "").strip()
    profile_id = request("POST", "/api/llm/profiles", {
        **profile, "api_key": api_key,
    }, token)["id"]
    request("POST", "/api/llm/profiles/active", {"id": profile_id}, token)
    # Limit workers AND concurrent tasks; RPM limiting is shared by the profile.
    settings = request("PUT", "/api/settings", {
        "workers": 2,
        "task_concurrency_enabled": True,
        "task_concurrency_limit": 1,
    }, token)
    if settings["workers"] != 2 or settings["task_concurrency_limit"] != 1:
        raise RuntimeError("Concurrency settings were not applied")

    subprocess.run(["docker", "compose", "restart", "artex"], cwd=ROOT, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait_for_health()
    profiles = request("GET", "/api/llm/profiles", token=token)["profiles"]
    saved = next(p for p in profiles if str(p["id"]) == str(profile_id))
    check_profile(saved, profile)
    if saved.get("is_default") is not True:
        raise RuntimeError("Numes profile did not remain active after restart")
    settings = request("GET", "/api/settings", token=token)
    if (settings["workers"] != 2 or not settings["task_concurrency_enabled"]
            or settings["task_concurrency_limit"] != 1):
        raise RuntimeError("Concurrency settings did not survive restart")

    live_status = "SKIPPED (NUMES_API_KEY repository secret not supplied)"
    if api_key:
        result = request("POST", "/api/llm/test", {"profile_id": profile_id}, token)
        if result.get("ok") is not True:
            raise RuntimeError("Live Numes connection test failed")
        live_status = "PASS (stored profile chat-completions connection test)"

    # Only this allowlisted summary is uploaded. Never upload DB/data/keys/.env/logs.
    summary = (
        "ARTEX Docker Compose setup: PASS\n"
        "PostgreSQL, embedded UI, authentication: PASS\n"
        "Numes profile persistence and active selection after restart: PASS\n"
        "OpenAI Chat Completions; reasoning_effort=none; max_tokens=2048\n"
        "Rate limits: 2 requests/second, 120 requests/minute\n"
        "Workers: 2; concurrent tasks: 1\n"
        f"Live Numes API: {live_status}\n"
        "Runner is ephemeral; no public console or persistent hosting is provided.\n"
    )
    (ROOT / "dist").mkdir(exist_ok=True)
    (ROOT / "dist/setup-report.txt").write_text(summary)
    print(summary, end="")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # No traceback/response dumps with secret-bearing request context.
        raise SystemExit(f"Setup smoke test failed ({type(exc).__name__}): {exc}")
