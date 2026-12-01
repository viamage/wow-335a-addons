#!/usr/bin/env python3
"""
wg-upload.py — Upload WintergraspAssist battle recordings to wow.ciemnosc.com.

Pure Python 3 standard library (no pip packages required).
First run opens your browser to sign in with WavePath and mints a personal API token
stored in ~/.config/wga-reporter/config.json (chmod 600).
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.request
import webbrowser
from pathlib import Path
from typing import Any

DEFAULT_API_BASE = "https://wow.ciemnosc.com"
CONFIG_PATH = Path.home() / ".config" / "wga-reporter" / "config.json"

LUA_STRING_RE = re.compile(r'^\s*"((?:\\.|[^"\\])*)"\s*,')
LUA_RECORD_RE = re.compile(r'\["record"\]\s*=\s*(true|false)')


def load_config() -> dict[str, Any]:
    if not CONFIG_PATH.is_file():
        return {}
    try:
        data = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def save_config(cfg: dict[str, Any]) -> None:
    CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = CONFIG_PATH.with_suffix(".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(cfg, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, CONFIG_PATH)
    os.chmod(CONFIG_PATH, 0o600)


def http_json(
    url: str,
    payload: dict[str, Any] | None = None,
    token: str | None = None,
    timeout: int = 20,
) -> tuple[int, dict[str, Any]]:
    headers = {
        "Accept": "application/json",
        "User-Agent": "wg-upload.py/1.0",
    }
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data is not None else "GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as err:
        raw = err.read().decode("utf-8", errors="replace")
        try:
            body = json.loads(raw) if raw.strip() else {}
        except json.JSONDecodeError:
            body = {"message": raw[:200]}
        return err.code, body


def discover_saved_vars(explicit: str | None, cfg: dict[str, Any]) -> Path | None:
    candidates: list[Path] = []
    if explicit:
        p = Path(explicit).expanduser()
        return p if p.is_file() else None

    saved = cfg.get("saved_vars_path")
    if isinstance(saved, str) and Path(saved).is_file():
        return Path(saved)

    # 1. Relative to this script inside Interface/AddOns/_tools/wg-upload.py
    here = Path(__file__).resolve()
    if len(here.parents) >= 4:
        wow_root = here.parents[3]
        for match in glob.glob(str(wow_root / "WTF" / "Account" / "*" / "SavedVariables" / "WintergraspAssist.lua")):
            candidates.append(Path(match))

    # 2. Common Linux Wine / Lutris / Steam locations
    if not candidates:
        home = Path.home()
        patterns = [
            str(home / "Games" / "*" / "drive_c" / "*" / "WTF" / "Account" / "*" / "SavedVariables" / "WintergraspAssist.lua"),
            str(home / "Games" / "*" / "WTF" / "Account" / "*" / "SavedVariables" / "WintergraspAssist.lua"),
            str(home / ".wine" / "drive_c" / "*" / "WTF" / "Account" / "*" / "SavedVariables" / "WintergraspAssist.lua"),
        ]
        for pat in patterns:
            for match in glob.glob(pat):
                candidates.append(Path(match))

    if not candidates:
        return None

    # Pick the most recently modified SavedVariables file
    candidates.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    return candidates[0]


def unescape_lua_string(raw: str) -> str:
    return (
        raw.replace(r"\\", "\\")
        .replace(r"\"", '"')
        .replace(r"\n", "\n")
        .replace(r"\r", "\r")
        .replace(r"\t", "\t")
    )


def parse_saved_vars(path: Path) -> tuple[bool | None, list[str]]:
    text = path.read_text(encoding="utf-8", errors="replace")
    rec_match = LUA_RECORD_RE.search(text)
    record_enabled = (rec_match.group(1) == "true") if rec_match else None

    in_log = False
    lines: list[str] = []
    for raw_line in text.splitlines():
        if not in_log:
            if '["log"]' in raw_line and "{" in raw_line:
                in_log = True
            continue
        if re.match(r"^\s*\}\s*,?\s*$", raw_line):
            break
        m = LUA_STRING_RE.match(raw_line)
        if m:
            lines.append(unescape_lua_string(m.group(1)))

    return record_enabled, lines


def extract_completed_battles(lines: list[str]) -> list[dict[str, Any]]:
    battles: list[dict[str, Any]] = []
    current: list[str] | None = None
    started_at: int | None = None
    faction: str = "?"

    for line in lines:
        parts = line.split("|")
        kind = parts[1] if len(parts) >= 3 else ""
        data = parts[2] if len(parts) >= 3 else ""

        if kind == "battle" and data == "start":
            current = [line]
            started_at = int(parts[3]) if len(parts) >= 4 and parts[3].isdigit() else None
            faction = parts[4] if len(parts) >= 5 and parts[4] else "?"
        elif current is not None:
            current.append(line)
            if kind == "battle" and data == "end":
                ended_at = int(parts[3]) if len(parts) >= 4 and parts[3].isdigit() else None
                log_hash = hashlib.sha256("\n".join(current).encode("utf-8")).hexdigest()
                battles.append(
                    {
                        "lines": current,
                        "started_at": started_at,
                        "ended_at": ended_at,
                        "faction": faction,
                        "start_clock": current[0].split("|", 1)[0],
                        "end_clock": current[-1].split("|", 1)[0],
                        "hash": log_hash,
                    }
                )
                current = None
                started_at = None
                faction = "?"

    return battles


def authenticate(api_base: str, cfg: dict[str, Any]) -> str:
    label = f"{os.getenv('USER', 'user')}@{socket.gethostname()}"
    status, data = http_json(f"{api_base}/api/cli-auth/start", {"label": label})
    if status != 201 or not data.get("auth_url"):
        raise RuntimeError(f"Failed to start CLI auth (HTTP {status}): {data.get('message', data)}")

    auth_url = str(data["auth_url"])
    session_id = str(data["session_id"])
    poll_secret = str(data["poll_secret"])
    expires_in = int(data.get("expires_in", 600))

    print(f"Opening WavePath login page in your browser:\n  {auth_url}")
    try:
        webbrowser.open(auth_url)
    except Exception:
        pass
    print("Waiting for authorization (Ctrl+C to cancel)...")

    deadline = time.time() + min(expires_in, 600)
    while time.time() < deadline:
        time.sleep(2)
        p_status, p_data = http_json(
            f"{api_base}/api/cli-auth/poll",
            {"session_id": session_id, "poll_secret": poll_secret},
        )
        state = p_data.get("status")
        if p_status == 200 and state == "approved" and p_data.get("token"):
            token = str(p_data["token"])
            user = str(p_data.get("user") or "WavePath user")
            cfg["token"] = token
            cfg["api_base"] = api_base
            save_config(cfg)
            print(f"Authenticated as {user}. Token saved to {CONFIG_PATH}")
            return token
        if state == "denied":
            raise RuntimeError("Authorization denied (account is not in the authorized guild community).")
        if state in ("expired", "claimed"):
            raise RuntimeError(f"Login session {state}. Please try again.")

    raise RuntimeError("Login timed out. Please re-run wg-upload.py.")


def upload_battles(
    sv_path: Path,
    api_base: str,
    cfg: dict[str, Any],
    *,
    last_only: bool = False,
    force: bool = False,
    dry_run: bool = False,
) -> int:
    record_enabled, lines = parse_saved_vars(sv_path)
    if record_enabled is False:
        print("Note: recording is currently OFF in WintergraspAssist — run `/wga record` in-game to record future battles.")

    battles = extract_completed_battles(lines)
    if not battles:
        print(f"No completed Wintergrasp battles found in {sv_path}")
        return 0

    if last_only:
        battles = [battles[-1]]

    uploaded: set[str] = set(cfg.get("uploaded_hashes", []))
    to_send = battles if force else [b for b in battles if b["hash"] not in uploaded]

    if not to_send:
        print(f"All {len(battles)} completed battle(s) in {sv_path.name} have already been uploaded.")
        return 0

    if dry_run:
        print(f"[dry-run] Found {len(to_send)} battle(s) in {sv_path}:")
        for b in to_send:
            print(
                f"  - {b['start_clock']} -> {b['end_clock']} "
                f"({len(b['lines'])} lines, started_at={b['started_at']}, faction={b['faction']})"
            )
        return len(to_send)

    token = cfg.get("token")
    if not isinstance(token, str) or not token:
        token = authenticate(api_base, cfg)

    sent_count = 0
    for b in to_send:
        payload: dict[str, Any] = {
            "lines": b["lines"],
            "faction": b["faction"],
        }
        if b["started_at"] is not None:
            payload["started_at"] = b["started_at"]
        if b["ended_at"] is not None:
            payload["ended_at"] = b["ended_at"]

        status, resp = http_json(f"{api_base}/api/reports", payload, token=token)
        if status == 401:
            print("Saved token was rejected or revoked; re-authenticating...")
            token = authenticate(api_base, cfg)
            status, resp = http_json(f"{api_base}/api/reports", payload, token=token)

        msg = resp.get("message") or resp.get("error") or f"HTTP {status}"
        print(f"[{b['start_clock']}-{b['end_clock']}] {msg}")

        if status in (200, 202):
            uploaded.add(b["hash"])
            cfg["uploaded_hashes"] = list(uploaded)[-200:]
            save_config(cfg)
            sent_count += 1

    return sent_count


def main() -> int:
    parser = argparse.ArgumentParser(description="Upload WintergraspAssist battle logs to wow.ciemnosc.com")
    parser.add_argument("--file", help="Path to SavedVariables/WintergraspAssist.lua")
    parser.add_argument("--api-base", help=f"Server base URL (default: {DEFAULT_API_BASE})")
    parser.add_argument("--login", action="store_true", help="Force WavePath login and mint a fresh API token")
    parser.add_argument("--last", action="store_true", help="Only upload the most recent completed battle")
    parser.add_argument("--force", action="store_true", help="Re-upload even if already uploaded locally")
    parser.add_argument("--dry-run", action="store_true", help="Parse and list battles without uploading")
    parser.add_argument("--watch", action="store_true", help="Watch WintergraspAssist.lua and upload automatically on /reload or logout")
    args = parser.parse_args()

    cfg = load_config()
    api_base = (args.api_base or cfg.get("api_base") or DEFAULT_API_BASE).rstrip("/")

    if args.login:
        try:
            authenticate(api_base, cfg)
        except (RuntimeError, KeyboardInterrupt) as e:
            print(f"Error: {e}", file=sys.stderr)
            return 1
        if not args.watch and not args.file:
            return 0

    sv_path = discover_saved_vars(args.file, cfg)
    if sv_path is None:
        print(
            "Could not find SavedVariables/WintergraspAssist.lua automatically.\n"
            "Pass --file /path/to/WTF/Account/<ACCOUNT>/SavedVariables/WintergraspAssist.lua once to save it.",
            file=sys.stderr,
        )
        return 1

    if cfg.get("saved_vars_path") != str(sv_path):
        cfg["saved_vars_path"] = str(sv_path)
        save_config(cfg)

    if args.watch:
        print(f"Watching {sv_path} (Ctrl+C to stop)...")
        last_mtime = 0.0
        try:
            while True:
                mtime = sv_path.stat().st_mtime
                if mtime != last_mtime:
                    last_mtime = mtime
                    try:
                        upload_battles(sv_path, api_base, cfg, last_only=args.last, force=False, dry_run=args.dry_run)
                    except Exception as e:
                        print(f"Upload error: {e}", file=sys.stderr)
                time.sleep(5)
        except KeyboardInterrupt:
            print("\nStopped.")
            return 0

    try:
        upload_battles(sv_path, api_base, cfg, last_only=args.last, force=args.force, dry_run=args.dry_run)
    except (RuntimeError, KeyboardInterrupt) as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
