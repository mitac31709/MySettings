#!/usr/bin/env python3
"""Sync Apple iCloud CalDAV calendars via vdirsyncer and export Colorshell JSON."""

from __future__ import annotations

import argparse
from datetime import date, datetime, time, timedelta
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
from typing import Any

from icalendar import Calendar
import recurring_ical_events

DEFAULT_CALDAV_URL = "https://caldav.icloud.com/"
OUTPUT_FILENAME = "icloud-calendar-events.json"
PAST_DAYS = 60
FUTURE_DAYS = 180


def runtime_dir() -> Path:
    return Path(os.environ.get("XDG_RUNTIME_DIR") or "/tmp")


def cache_dir() -> Path:
    base = os.environ.get("XDG_CACHE_HOME") or str(Path.home() / ".cache")
    return Path(base) / "icloud-calendar"


def output_path() -> Path:
    override = os.environ.get("ICLOUD_CALENDAR_OUTPUT")
    if override:
        return Path(override)
    return runtime_dir() / OUTPUT_FILENAME


def find_env_file() -> Path | None:
    candidates = []
    if os.environ.get("ICLOUD_CALENDAR_ENV"):
        candidates.append(Path(os.environ["ICLOUD_CALENDAR_ENV"]))
    candidates.extend(
        [
            Path("/run/agenix/icloud-calendar-env"),
            Path.home() / ".config" / "icloud-calendar" / "env",
        ]
    )
    for path in candidates:
        if path.is_file() and os.access(path, os.R_OK):
            return path
    return None


def parse_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for raw_line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export ") :].strip()
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if not key:
            continue
        try:
            tokens = shlex.split(val, comments=True)
            val = tokens[0] if tokens else ""
        except ValueError:
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
        values[key] = val
    return values


def normalize_color(raw: str | None) -> str:
    if not raw:
        return ""
    text = raw.strip()
    m = re.match(r"^#([0-9a-fA-F]{6})([0-9a-fA-F]{2})?$", text)
    if m:
        return f"#{m.group(1).lower()}"
    return ""


def write_json_atomic(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(
        prefix=".icloud-calendar-", suffix=".tmp", dir=str(path.parent)
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False, separators=(",", ":"))
            fh.write("\n")
        os.chmod(tmp_name, 0o600)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def to_local_datetime(value: datetime, local_tz: Any) -> datetime:
    if value.tzinfo is None:
        return value.replace(tzinfo=local_tz)
    return value.astimezone(local_tz)


def export_calendars(calendars_root: Path, now: datetime) -> tuple[list[dict[str, str]], dict[str, list[dict[str, Any]]]]:
    local_tz = now.tzinfo
    window_start_date = now.date() - timedelta(days=PAST_DAYS)
    window_end_date = now.date() + timedelta(days=FUTURE_DAYS)
    window_start_dt = datetime.combine(window_start_date, time.min, tzinfo=local_tz)
    window_end_dt = datetime.combine(window_end_date + timedelta(days=1), time.min, tzinfo=local_tz)

    calendars_meta: list[dict[str, str]] = []
    days: dict[str, list[dict[str, Any]]] = {}

    if not calendars_root.is_dir():
        return calendars_meta, days

    for col_dir in sorted(calendars_root.iterdir()):
        if not col_dir.is_dir():
            continue
        display_file = col_dir / "displayname"
        color_file = col_dir / "color"
        cal_name = (
            display_file.read_text(encoding="utf-8", errors="replace").strip()
            if display_file.is_file()
            else col_dir.name
        ) or col_dir.name
        cal_color = (
            normalize_color(color_file.read_text(encoding="utf-8", errors="replace"))
            if color_file.is_file()
            else ""
        )
        calendars_meta.append(
            {
                "id": col_dir.name,
                "name": cal_name,
                "color": cal_color,
            }
        )

        for ics_path in sorted(col_dir.glob("*.ics")):
            try:
                cal = Calendar.from_ical(ics_path.read_bytes())
                events = recurring_ical_events.of(cal).between(window_start_dt, window_end_dt)
            except Exception as err:
                print(f"warn: failed to parse {ics_path}: {err}", file=sys.stderr)
                continue

            for ev in events:
                status = str(ev.get("STATUS", "")).strip().upper()
                if status == "CANCELLED":
                    continue
                dtstart_prop = ev.get("DTSTART")
                if dtstart_prop is None:
                    continue
                dtstart = dtstart_prop.dt
                dtend_prop = ev.get("DTEND")
                dtend = dtend_prop.dt if dtend_prop is not None else None
                duration_prop = ev.get("DURATION")

                summary = str(ev.get("SUMMARY", "")).strip() or "(無題)"
                location = str(ev.get("LOCATION", "")).strip()
                uid = str(ev.get("UID", "")).strip()

                if isinstance(dtstart, date) and not isinstance(dtstart, datetime):
                    start_day = dtstart
                    if isinstance(dtend, datetime):
                        end_day = to_local_datetime(dtend, local_tz).date()
                    elif isinstance(dtend, date):
                        end_day = dtend - timedelta(days=1)
                    elif duration_prop is not None:
                        end_day = (
                            datetime.combine(start_day, time.min) + duration_prop.dt
                        ).date() - timedelta(days=1)
                    else:
                        end_day = start_day
                    if end_day < start_day:
                        end_day = start_day

                    cur = max(start_day, window_start_date)
                    last = min(end_day, window_end_date)
                    while cur <= last:
                        key = cur.isoformat()
                        days.setdefault(key, []).append(
                            {
                                "uid": uid,
                                "summary": summary,
                                "start": "",
                                "end": "",
                                "all_day": True,
                                "location": location,
                                "calendar": cal_name,
                                "color": cal_color,
                                "_sort": (0, "", summary),
                            }
                        )
                        cur += timedelta(days=1)
                elif isinstance(dtstart, datetime):
                    start_dt = to_local_datetime(dtstart, local_tz)
                    if isinstance(dtend, datetime):
                        end_dt = to_local_datetime(dtend, local_tz)
                    elif isinstance(dtend, date):
                        end_dt = datetime.combine(dtend, time.min, tzinfo=local_tz)
                    elif duration_prop is not None:
                        end_dt = start_dt + duration_prop.dt
                    else:
                        end_dt = start_dt

                    if end_dt < start_dt:
                        end_dt = start_dt

                    start_day = start_dt.date()
                    # Treat midnight end on a later day as ending on the previous day.
                    if end_dt > start_dt and end_dt.time() == time.min:
                        end_day = (end_dt - timedelta(seconds=1)).date()
                    else:
                        end_day = end_dt.date()

                    cur = max(start_day, window_start_date)
                    last = min(end_day, window_end_date)
                    while cur <= last:
                        key = cur.isoformat()
                        if cur == start_day and cur == end_day:
                            s_str = start_dt.strftime("%H:%M")
                            e_str = end_dt.strftime("%H:%M") if end_dt > start_dt else ""
                            all_day = False
                            sort_key = (1, s_str, summary)
                        elif cur == start_day:
                            s_str = start_dt.strftime("%H:%M")
                            e_str = "24:00"
                            all_day = False
                            sort_key = (1, s_str, summary)
                        elif cur == end_day:
                            s_str = "00:00"
                            e_str = end_dt.strftime("%H:%M")
                            all_day = False
                            sort_key = (1, s_str, summary)
                        else:
                            s_str = ""
                            e_str = ""
                            all_day = True
                            sort_key = (0, "", summary)

                        days.setdefault(key, []).append(
                            {
                                "uid": uid,
                                "summary": summary,
                                "start": s_str,
                                "end": e_str,
                                "all_day": all_day,
                                "location": location,
                                "calendar": cal_name,
                                "color": cal_color,
                                "_sort": sort_key,
                            }
                        )
                        cur += timedelta(days=1)

    sorted_days: dict[str, list[dict[str, Any]]] = {}
    for day_key in sorted(days.keys()):
        items = sorted(days[day_key], key=lambda item: item["_sort"])
        for item in items:
            item.pop("_sort", None)
        sorted_days[day_key] = items

    return calendars_meta, sorted_days


def run_vdirsyncer(
    vdirsyncer_bin: str,
    cdir: Path,
    url: str,
    username: str,
    password: str,
) -> tuple[bool, str]:
    status_path = cdir / "status"
    calendars_path = cdir / "calendars"
    status_path.mkdir(parents=True, exist_ok=True)
    calendars_path.mkdir(parents=True, exist_ok=True)

    conf_text = "\n".join(
        [
            "[general]",
            f'status_path = "{status_path}/"',
            "",
            "[pair icloud]",
            'a = "icloud_local"',
            'b = "icloud_remote"',
            'collections = ["from b"]',
            'metadata = ["displayname", "color"]',
            'conflict_resolution = "b wins"',
            "",
            "[storage icloud_local]",
            'type = "filesystem"',
            f'path = "{calendars_path}/"',
            'fileext = ".ics"',
            "",
            "[storage icloud_remote]",
            'type = "caldav"',
            f'url = "{url}"',
            f'username = "{username}"',
            'password.fetch = ["command", "/bin/sh", "-c", "printf \'%s\' \\"$ICLOUD_CALDAV_PASSWORD\\""]',
            "read_only = true",
            "",
        ]
    )

    env = os.environ.copy()
    env["ICLOUD_CALDAV_PASSWORD"] = password

    fd, conf_path = tempfile.mkstemp(prefix="vdirsyncer-", suffix=".conf", dir=str(runtime_dir()))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(conf_text)
        os.chmod(conf_path, 0o600)

        for step, subcmd in (
            ("discover", [vdirsyncer_bin, "-c", conf_path, "discover", "icloud"]),
            ("sync", [vdirsyncer_bin, "-c", conf_path, "sync", "icloud"]),
            ("metasync", [vdirsyncer_bin, "-c", conf_path, "metasync", "icloud"]),
        ):
            proc = subprocess.run(
                subcmd,
                input="y\n" * 64 if step == "discover" else None,
                text=True,
                capture_output=True,
                env=env,
                timeout=120,
                check=False,
            )
            if proc.returncode != 0:
                detail = (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip()
                last_line = detail.splitlines()[-1] if detail else f"exit {proc.returncode}"
                return False, f"vdirsyncer {step}: {last_line}"
        return True, ""
    except subprocess.TimeoutExpired:
        return False, "vdirsyncer タイムアウト"
    except Exception as err:
        return False, str(err)
    finally:
        try:
            os.unlink(conf_path)
        except OSError:
            pass


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync Apple iCloud CalDAV for Colorshell")
    parser.add_argument(
        "--export-only",
        action="store_true",
        help="Skip CalDAV network sync and rebuild JSON from local cache only",
    )
    parser.add_argument(
        "--vdirsyncer",
        default=os.environ.get("VDIRSYNCER_BIN", "vdirsyncer"),
        help="Path to vdirsyncer executable",
    )
    args = parser.parse_args()

    cdir = cache_dir()
    cdir.mkdir(parents=True, exist_ok=True)
    lock_file = cdir / "sync.lock"

    with lock_file.open("w", encoding="utf-8") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        now = datetime.now().astimezone()
        out = output_path()
        calendars_root = cdir / "calendars"

        if args.export_only:
            calendars_meta, days = export_calendars(calendars_root, now)
            write_json_atomic(
                out,
                {
                    "status": "ok" if calendars_meta else "unconfigured",
                    "updated_at": now.isoformat(timespec="seconds"),
                    "error": "" if calendars_meta else "未同期（設定後に同期してください）",
                    "calendars": calendars_meta,
                    "days": days,
                },
            )
            return 0

        env_file = find_env_file()
        creds = parse_env_file(env_file) if env_file else {}
        username = creds.get("ICLOUD_CALDAV_USERNAME") or os.environ.get("ICLOUD_CALDAV_USERNAME", "")
        password = creds.get("ICLOUD_CALDAV_PASSWORD") or os.environ.get("ICLOUD_CALDAV_PASSWORD", "")
        url = creds.get("ICLOUD_CALDAV_URL") or os.environ.get("ICLOUD_CALDAV_URL") or DEFAULT_CALDAV_URL

        if not username or not password:
            calendars_meta, days = export_calendars(calendars_root, now)
            write_json_atomic(
                out,
                {
                    "status": "unconfigured",
                    "updated_at": now.isoformat(timespec="seconds"),
                    "error": "secrets edit icloud-calendar-env.age で Apple ID とアプリ用パスワードを設定してください",
                    "calendars": calendars_meta,
                    "days": days,
                },
            )
            return 0

        ok, err_msg = run_vdirsyncer(args.vdirsyncer, cdir, url, username, password)
        calendars_meta, days = export_calendars(calendars_root, now)
        write_json_atomic(
            out,
            {
                "status": "ok" if ok else "error",
                "updated_at": now.isoformat(timespec="seconds"),
                "error": "" if ok else err_msg,
                "calendars": calendars_meta,
                "days": days,
            },
        )
        if not ok:
            print(f"icloud-calendar-sync: {err_msg}", file=sys.stderr)
            return 1
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
