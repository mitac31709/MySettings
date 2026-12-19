#!/usr/bin/env python3
"""Lecture recorder for the USB document camera mic (Pi side).

Subcommands:
  tick                 called every minute by lecture-recorder.timer; records the class in progress
  record NAME SECONDS  manual recording (same pipeline), e.g. `record test 20`
  upload               send queued .opus files to ubuntu (rsync over ssh/Tailscale)
  today [YYYY-MM-DD]   show the schedule for a day
"""
import datetime as dt
import fcntl
import hashlib
import json
import os
import queue
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

import yaml

CONF = os.environ.get("LECREC_TIMETABLE", "/etc/lecture-recorder/timetable.yaml")
UPLOAD_CONF = os.environ.get("LECREC_UPLOAD", "/etc/lecture-recorder/upload.conf")
STATE = os.environ.get("LECREC_STATE", "/var/lib/lecrec")
QUEUE = os.path.join(STATE, "queue")      # finished recordings waiting for upload
WORK = os.path.join(STATE, "work")        # recordings in progress
DEVICE = "hw:CARD=Camera,DEV=0"
CARD = "Camera"
RATE = 48000
BITRATE = "32k"                            # 2026-11-18: 24k試用後、ユーザー希望で32kに戻す
DISCARD_SEC = 1.0                          # startup pop
MIN_FREE_MB = 500
DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
DEFAULT_API_URL = "https://timetable-bot.margherita-peperoncino.workers.dev/api/timetable"
DEFAULT_API_ENV = "/etc/lecture-recorder/timetable.env"
# API period (45 min) -> pipeline 限 (90 min): 1+2=1限, 3+4=2限, 5+6=3限, 7+8=4限
# Must set a UA; Python-urllib's default is rejected with 403 by the API.
API_UA = "lecrec/1.0"

STREAM_CONF = os.environ.get("LECREC_STREAM_CONF", "/etc/lecture-recorder/stream.conf")


def load_stream_conf():
    """Optional live-stream sidecar config (KEY=VALUE), disabled when absent."""
    cfg = {"ENABLED": "0", "HOST": "100.124.196.22", "PORT": "8734"}
    try:
        with open(STREAM_CONF, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                cfg[k.strip().upper()] = v.strip()
    except OSError:
        pass
    enabled = cfg.get("ENABLED", "").lower() in ("1", "true", "yes", "on")
    try:
        port = int(cfg.get("PORT", "8734"))
    except ValueError:
        port = 8734
    return enabled, cfg.get("HOST", "100.124.196.22"), port


def relay_has_listeners(host, port, timeout=2.0):
    """Query relay status port (port + 1); True iff at least one non-bot user is in the VC."""
    try:
        with socket.create_connection((host, port + 1), timeout=timeout) as s:
            s.settimeout(timeout)
            resp = s.recv(32)
        return resp.strip() == b"ACTIVE"
    except OSError:
        return False


def log(msg):
    print(msg, flush=True)


def load_tt():
    with open(CONF, encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


def hm(s, day):
    h, m = map(int, str(s).split(":"))
    return dt.datetime.combine(day, dt.time(h, m))


def safe(name):
    return re.sub(r'[\\/:*?"<>|\s]+', "_", str(name)).strip("_") or "class"


def koma_of_period(period):
    p = int(period)
    if p < 1:
        return None
    return (p + 1) // 2


def no_record_names(tt):
    return {str(x).strip() for x in (tt.get("no_record") or []) if str(x).strip()}


def alias_map(tt):
    raw = tt.get("aliases") or {}
    if not isinstance(raw, dict):
        return {}
    return {str(k): str(v) for k, v in raw.items()}


def apply_alias(tt, name):
    """Return (display_name, api_name, known). known is True if api_name is a key in aliases."""
    api_name = str(name)
    aliases = alias_map(tt)
    if api_name in aliases:
        return aliases[api_name], api_name, True
    return api_name, api_name, False


def margins(tt):
    before = dt.timedelta(minutes=int(tt.get("margin_before_min", 2)))
    after = dt.timedelta(minutes=int(tt.get("margin_after_min", 3)))
    return before, after


def api_conf(tt):
    return tt.get("api") or {}


def cache_dir(tt):
    return api_conf(tt).get("cache_dir") or os.path.join(STATE, "timetable-cache")


def cache_path(tt, day):
    return os.path.join(cache_dir(tt), f"{day.isoformat()}.json")


def load_api_key(tt):
    """Read the key from the environment or a chmod-restricted env file. Never log it."""
    k = os.environ.get("TIMETABLE_BOT_API_KEY")
    if k and k.strip():
        return k.strip()
    path = os.path.expanduser(api_conf(tt).get("env_file") or DEFAULT_API_ENV)
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                name, val = line.split("=", 1)
                if name.strip() == "TIMETABLE_BOT_API_KEY":
                    return val.strip().strip("'").strip('"')
    except OSError:
        return None
    return None


def read_cache(tt, day):
    path = cache_path(tt, day)
    try:
        with open(path, encoding="utf-8") as f:
            wrap = json.load(f)
    except (OSError, json.JSONDecodeError, TypeError):
        return None
    if not isinstance(wrap, dict) or not isinstance(wrap.get("data"), dict):
        return None
    if "slots" not in wrap["data"]:
        return None
    return wrap


def write_cache(tt, day, data):
    d = cache_dir(tt)
    try:
        os.makedirs(d, exist_ok=True)
        path = cache_path(tt, day)
        tmp = path + ".tmp"
        wrap = {
            "fetched_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "data": data,
        }
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(wrap, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except OSError as e:
        log(f"[timetable] cache write failed: {type(e).__name__}")


def cache_age_s(wrap):
    try:
        ts = dt.datetime.fromisoformat(wrap.get("fetched_at", ""))
        if ts.tzinfo is not None:
            ts = ts.astimezone().replace(tzinfo=None)
        return (dt.datetime.now() - ts).total_seconds()
    except (TypeError, ValueError):
        return 1e12


def fetch_api(day, tt):
    key = load_api_key(tt)
    if not key:
        log("[timetable] API key missing; using cache or weekly fallback")
        return None
    base = (api_conf(tt).get("url") or DEFAULT_API_URL).rstrip("?")
    url = f"{base}?date={day.isoformat()}"
    timeout = float(api_conf(tt).get("timeout_s", 5))
    req = urllib.request.Request(url, headers={
        "X-API-Key": key,
        "Accept": "application/json",
        "User-Agent": API_UA,
    })
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
        data = json.loads(raw.decode("utf-8"))
    except urllib.error.HTTPError as e:
        log(f"[timetable] API HTTP {e.code} for {day.isoformat()}")
        return None
    except Exception as e:
        log(f"[timetable] API fetch failed for {day.isoformat()}: {type(e).__name__}")
        return None
    if not isinstance(data, dict) or "slots" not in data:
        log(f"[timetable] unexpected API response for {day.isoformat()}")
        return None
    return data


def load_day_timetable(day, tt, force_refresh=False):
    """Return (api_data_or_None, source) where source is api, cache, or weekly."""
    source = str(tt.get("source") or "api").lower()
    if source not in ("api", "weekly"):
        source = "api"
    if source != "api":
        return None, "weekly"
    ttl_s = int(api_conf(tt).get("cache_ttl_min", 15)) * 60
    cached = read_cache(tt, day)
    if cached and not force_refresh and cache_age_s(cached) <= ttl_s:
        return cached["data"], "cache"
    data = fetch_api(day, tt)
    if data is not None:
        write_cache(tt, day, data)
        return data, "api"
    if cached:
        return cached["data"], "cache"
    return None, "weekly"


def class_entry(day, tt, label, name, start_hm, end_hm, record, extra=None):
    before, after = margins(tt)
    item = {
        "label": label,
        "name": str(name),
        "start": hm(start_hm, day) - before,
        "end": hm(end_hm, day) + after,
        "record": bool(record),
        "room": "",
        "changed": False,
        "cancelled": False,
        "note": None,
        "source": None,
    }
    if extra:
        item.update(extra)
    return item


def schedule_from_weekly(day, tt):
    """Static weekly timetable (fallback, and source: weekly)."""
    out = []
    periods = {int(k): v for k, v in (tt.get("periods") or {}).items()}
    items = list((tt.get("weekly") or {}).get(DAYS[day.weekday()]) or [])
    skip_names = no_record_names(tt)
    for it in items:
        if "period" in it and int(it["period"]) in periods:
            p = periods[int(it["period"])]
            start, end, label = it.get("start", p["start"]), it.get("end", p["end"]), f"{int(it['period'])}限"
        elif "start" in it and "end" in it:
            start, end, label = it["start"], it["end"], str(it["start"]).replace(":", "")
        else:
            continue
        name = str(it.get("name", "class"))
        record = bool(it.get("record", True)) and name not in skip_names
        out.append(class_entry(day, tt, label, name, start, end, record, {"source": "weekly"}))
    return out


def schedule_from_api(day, tt, data):
    """Group API 45-minute slots into pipeline 限. Cancelled 限 are omitted from the tick list."""
    groups = {}
    for slot in data.get("slots") or []:
        if not isinstance(slot, dict) or slot.get("period") is None or not slot.get("start") or not slot.get("end"):
            continue
        koma = koma_of_period(slot["period"])
        if koma is None:
            continue
        groups.setdefault(koma, []).append(slot)

    skip_names = no_record_names(tt)
    out = []
    cancelled_out = []
    for koma in sorted(groups):
        slots = sorted(groups[koma], key=lambda s: int(s["period"]))
        active = [s for s in slots if not s.get("cancelled")]
        cancelled = [s for s in slots if s.get("cancelled")]
        if not active:
            s0 = cancelled[0]
            cname, _, _ = apply_alias(tt, s0.get("subject") or "class")
            cancelled_out.append({
                "label": f"{koma}限",
                "name": cname,
                "room": str(s0.get("room") or ""),
                "start": s0.get("start"),
                "end": (cancelled[-1] or s0).get("end"),
                "note": s0.get("note"),
            })
            continue
        # Split a 限 only when the two halves are different subjects.
        clusters = []
        for s in active:
            if clusters and str(clusters[-1][-1].get("subject") or "") == str(s.get("subject") or ""):
                clusters[-1].append(s)
            else:
                clusters.append([s])
        multi = len(clusters) > 1
        for i, cluster in enumerate(clusters):
            raw = str(cluster[0].get("subject") or "class")
            subject, api_name, alias_known = apply_alias(tt, raw)
            if multi:
                label = f"{koma}限前" if i == 0 else f"{koma}限後"
            else:
                label = f"{koma}限"
            notes = []
            for s in cluster:
                n = s.get("note")
                if n and str(n) not in notes:
                    notes.append(str(n))
            out.append(class_entry(
                day, tt, label, subject,
                cluster[0]["start"], cluster[-1]["end"],
                subject not in skip_names and api_name not in skip_names,
                {
                    "room": str(cluster[0].get("room") or ""),
                    "changed": any(bool(s.get("changed")) for s in cluster),
                    "cancelled": False,
                    "note": " / ".join(notes) if notes else None,
                    "source": "api",
                    "api_name": api_name,
                    "alias_known": alias_known,
                },
            ))
        # If only one half was cancelled, mention it in today but do not occupy the tick window.
        if cancelled and active:
            for s in cancelled:
                cname, _, _ = apply_alias(tt, s.get("subject") or "class")
                cancelled_out.append({
                    "label": f"{koma}限",
                    "name": cname,
                    "room": str(s.get("room") or ""),
                    "start": s.get("start"),
                    "end": s.get("end"),
                    "note": s.get("note"),
                })
    return out, cancelled_out


def apply_extras(day, tt, out):
    before, after = margins(tt)
    periods = {int(k): v for k, v in (tt.get("periods") or {}).items()}
    skip_names = no_record_names(tt)
    for it in tt.get("extra") or []:
        if str(it.get("date")) != day.isoformat():
            continue
        if "period" in it and int(it["period"]) in periods:
            p = periods[int(it["period"])]
            start, end, label = it.get("start", p["start"]), it.get("end", p["end"]), f"{int(it['period'])}限"
        elif "start" in it and "end" in it:
            start, end, label = it["start"], it["end"], str(it["start"]).replace(":", "")
        else:
            continue
        name = str(it.get("name", "class"))
        record = bool(it.get("record", True)) and name not in skip_names
        out.append(class_entry(day, tt, label, name, start, end, record, {"source": "extra", "room": str(it.get("room") or "")}))
    out.sort(key=lambda x: x["start"])
    return out


def resolve_schedule(day, tt, force_refresh=False):
    """Return (classes, meta) for a day. classes is what tick uses."""
    meta = {"source": "weekly", "special": None, "cancelled": [], "error": None}
    if not tt.get("enabled", True):
        meta["source"] = "disabled"
        return [], meta
    skip = {str(d) for d in (tt.get("skip_dates") or [])}
    if day.isoformat() in skip:
        meta["source"] = "skip_dates"
        return [], meta
    data, source = load_day_timetable(day, tt, force_refresh=force_refresh)
    meta["source"] = source
    if data is not None:
        classes, cancelled = schedule_from_api(day, tt, data)
        meta["special"] = data.get("special")
        meta["cancelled"] = cancelled
        if source == "cache":
            cached = read_cache(tt, day)
            if cached:
                meta["cached_at"] = cached.get("fetched_at")
    else:
        classes = schedule_from_weekly(day, tt)
    classes = apply_extras(day, tt, classes)
    unknown = []
    for c in classes:
        if c.get("source") == "api" and c.get("alias_known") is False:
            n = c.get("api_name") or c["name"]
            if n not in unknown:
                unknown.append(n)
    meta["unaliased"] = unknown
    return classes, meta


def schedule_for(day, tt):
    """Return list of dicts: label, name, start, end (with margins), record."""
    classes, _meta = resolve_schedule(day, tt, force_refresh=False)
    return classes


def camera_present():
    try:
        with open("/proc/asound/cards") as f:
            return re.search(r"\[" + CARD + r"\s*\]", f.read()) is not None
    except OSError:
        return False


def free_mb(path):
    return shutil.disk_usage(path).free // (1024 * 1024)


def once_flag(key):
    """True the first time `key` is seen today (to avoid log spam every minute)."""
    p = os.path.join(STATE, "flags")
    os.makedirs(p, exist_ok=True)
    f = os.path.join(p, safe(key))
    if os.path.exists(f):
        return False
    open(f, "w").close()
    # clean old flags
    for n in os.listdir(p):
        fp = os.path.join(p, n)
        if time.time() - os.path.getmtime(fp) > 86400 * 2:
            os.unlink(fp)
    return True


class _OnDemandStreamTee:
    """Best-effort live stream tee that only encodes/sends while the VC has listeners.

    feed() is non-blocking (drops audio if busy) so it can never stall file recording.
    """

    def __init__(self, host, port):
        self.host = host
        self.port = port
        self._stop = threading.Event()
        self._active = threading.Event()
        self._pcm_q = queue.Queue(maxsize=32)
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def feed(self, chunk):
        if not self._active.is_set():
            return
        try:
            self._pcm_q.put_nowait(chunk)
        except queue.Full:
            pass

    def close(self):
        self._stop.set()
        self._active.clear()
        try:
            self._pcm_q.put_nowait(None)
        except queue.Full:
            pass
        self._thread.join(timeout=8)

    def _drain_q(self):
        while True:
            try:
                self._pcm_q.get_nowait()
            except queue.Empty:
                break

    def _stream_session(self):
        try:
            sock = socket.create_connection((self.host, self.port), timeout=5)
        except OSError as e:
            log(f"[stream] relay connect failed ({e})")
            return
        log(f"[stream] listeners detected -> {self.host}:{self.port}")
        ff_proc = subprocess.Popen(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
             "-f", "s16le", "-ar", str(RATE), "-ac", "1", "-i", "pipe:0",
             "-c:a", "libopus", "-b:a", BITRATE, "-application", "voip",
             "-page_duration", "100000", "-flush_packets", "1",
             "-f", "ogg", "pipe:1"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        )
        assert ff_proc.stdin is not None and ff_proc.stdout is not None
        ff_in, ff_out = ff_proc.stdin, ff_proc.stdout
        dead = threading.Event()

        def _sender():
            try:
                fd = ff_out.fileno()
                while not dead.is_set():
                    data = os.read(fd, 4096)
                    if not data:
                        break
                    sock.sendall(data)
            except (OSError, ValueError):
                pass
            finally:
                dead.set()
                try:
                    sock.close()
                except OSError:
                    pass

        st = threading.Thread(target=_sender, daemon=True)
        st.start()
        self._drain_q()
        self._active.set()
        try:
            while not self._stop.is_set() and not dead.is_set():
                try:
                    chunk = self._pcm_q.get(timeout=0.5)
                except queue.Empty:
                    continue
                if chunk is None:
                    break
                try:
                    ff_in.write(chunk)
                    ff_in.flush()
                except (BrokenPipeError, OSError, ValueError):
                    break
        finally:
            self._active.clear()
            dead.set()
            try:
                ff_in.close()
            except Exception:
                pass
            try:
                sock.close()
            except OSError:
                pass
            try:
                ff_proc.wait(timeout=5)
            except Exception:
                ff_proc.terminate()
            st.join(timeout=3)
            log("[stream] session ended (file recording continues)")

    def _run(self):
        while not self._stop.is_set():
            if relay_has_listeners(self.host, self.port):
                self._stream_session()
            self._stop.wait(3.0)


def _record_once(basename, seconds):
    """Record `seconds` (after discarding the first DISCARD_SEC) to QUEUE/basename.opus. Returns path or None."""
    os.makedirs(QUEUE, exist_ok=True)
    os.makedirs(WORK, exist_ok=True)
    if not camera_present():
        log(f"[skip] camera '{CARD}' not found; not recording {basename}")
        return None
    if free_mb(STATE) < MIN_FREE_MB:
        log(f"[skip] low disk ({free_mb(STATE)} MB free); not recording {basename}")
        return None
    final = os.path.join(QUEUE, basename + ".opus")
    n = 2
    while os.path.exists(final):  # e.g. recording restarted after a crash/reboot
        final = os.path.join(QUEUE, f"{basename}_part{n}.opus")
        n += 1
    tmp = os.path.join(WORK, os.path.basename(final) + ".part")
    subprocess.run(["amixer", "-q", "-c", CARD, "cset", "name=Mic Capture Volume", "0"], check=False)
    total = int(seconds + DISCARD_SEC + 1)
    log(f"[rec] {os.path.basename(final)} for {int(seconds)}s from {DEVICE}")
    arec = subprocess.Popen(["arecord", "-q", "-D", DEVICE, "-f", "S16_LE", "-r", str(RATE), "-c", "1",
                             "-t", "raw", "-d", str(total)], stdout=subprocess.PIPE)
    ff_args = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
               "-f", "s16le", "-ar", str(RATE), "-ac", "1", "-i", "pipe:0",
               "-af", f"atrim=start={DISCARD_SEC}:duration={seconds}",
               "-c:a", "libopus", "-b:a", BITRATE, "-application", "voip"]
    stream_on, stream_host, stream_port = load_stream_conf()
    tee = _OnDemandStreamTee(stream_host, stream_port) if stream_on else None
    if tee is not None:
        ff = subprocess.Popen(ff_args + ["-f", "ogg", tmp], stdin=subprocess.PIPE)
    else:
        ff = subprocess.Popen(ff_args + ["-f", "ogg", tmp], stdin=arec.stdout)
        arec.stdout.close()

    def stop(sig, frm):
        log(f"[rec] signal {sig}: finishing file early")
        arec.terminate()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    if tee is not None:
        # Splitter mode: file encoder is primary; on-demand stream tee is best-effort.
        try:
            while True:
                chunk = arec.stdout.read(16384)
                if not chunk:
                    break
                ff.stdin.write(chunk)
                ff.stdin.flush()
                tee.feed(chunk)
        except (BrokenPipeError, OSError) as e:
            log(f"[warn] splitter loop error: {e}")
        finally:
            try:
                ff.stdin.close()
            except Exception:
                pass
    rc_a = arec.wait()
    rc_f = ff.wait()
    if tee is not None:
        tee.close()
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    size = os.path.getsize(tmp) if os.path.exists(tmp) else 0
    if rc_a not in (0, -13, -15):  # -13 = SIGPIPE after ffmpeg reached the duration
        log(f"[warn] arecord exited {rc_a} (camera unplugged?)")
    if rc_f != 0 or size < 2000:
        log(f"[error] ffmpeg rc={rc_f}, size={size}; discarding")
        if os.path.exists(tmp):
            os.unlink(tmp)
        return None
    os.replace(tmp, final)
    log(f"[rec] done {final} ({size // 1024} KB)")
    return final


def record(basename, seconds):
    """Record with lockfile + busy-retry (handover from the ambient streamer)."""
    lock_path = os.path.join(STATE, "recording.active")
    try:
        with open(lock_path, "w") as f:
            f.write(str(os.getpid()))
    except OSError:
        pass
    try:
        for _attempt in range(4):
            _start = time.time()
            result = _record_once(basename, seconds)
            if result:
                return result
            if time.time() - _start > 20 or not camera_present():
                break
            log("[rec] retrying after short failure (device handover?)")
            time.sleep(3)
        return None
    finally:
        try:
            os.unlink(lock_path)
        except OSError:
            pass


def cmd_tick():
    tt = load_tt()
    now = dt.datetime.now()
    classes, meta = resolve_schedule(now.date(), tt, force_refresh=False)
    if meta["source"] == "weekly" and once_flag(f"{now.date()}_tt_weekly_fallback"):
        log(f"[timetable] API unavailable and no cache; weekly fallback for {now.date()}")
    elif meta["source"] == "cache" and once_flag(f"{now.date()}_tt_cache"):
        log(f"[timetable] using cached timetable for {now.date()}"
            + (f" (fetched {meta.get('cached_at')})" if meta.get("cached_at") else ""))
    for n in meta.get("unaliased") or []:
        if once_flag(f"{now.date()}_tt_noalias_{n}"):
            log(f"[timetable] no alias for {n!r}; using API name as is")
    for c in classes:
        if c["start"] <= now < c["end"]:
            key = f"{now.date()}_{c['label']}_{c['name']}"
            if not c["record"]:
                if once_flag(key + "_norec"):
                    log(f"[info] {key}: record=false, skipping")
                return 0
            if not camera_present():
                if once_flag(key + "_nocam"):
                    log(f"[skip] {key}: camera not found (will keep checking every minute)")
                return 0
            secs = (c["end"] - now).total_seconds() - DISCARD_SEC
            if secs < 30:
                return 0
            base = f"{now.date()}_{c['label']}_{safe(c['name'])}"
            if record(base, secs):
                try:
                    cmd_upload()
                except Exception as e:  # upload timer will retry
                    log(f"[upload] error {e!r}; will retry from timer")
            return 0
    return 0


def read_upload_conf():
    conf = {}
    with open(UPLOAD_CONF) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                conf[k.strip()] = v.strip()
    return conf


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def cmd_upload():
    os.makedirs(QUEUE, exist_ok=True)
    lockf = open(os.path.join(STATE, "upload.lock"), "w")
    try:
        fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("[upload] another upload running")
        return 0
    files = sorted(f for f in os.listdir(QUEUE) if f.endswith(".opus"))
    if not files:
        return 0
    c = read_upload_conf()
    ssh = (f"ssh -i {c['KEY']} -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 "
           f"-o UserKnownHostsFile={c['KNOWN_HOSTS']} -o StrictHostKeyChecking=yes")
    failed = 0
    for f in files:
        p = os.path.join(QUEUE, f)
        side = p + ".sha256"
        digest = sha256(p)
        with open(side, "w") as s:
            s.write(f"{digest}  {f}\n")
        # sidecar first, then audio (ubuntu ingests when the audio appears and checks the sidecar)
        ok = True
        for src in (side, p):
            r = subprocess.run(["rsync", "-t", "--partial-dir=.rsync-partial", "--timeout=120",
                                "-e", ssh, src, f"{c['DEST']}"], capture_output=True, text=True)
            if r.returncode != 0:
                log(f"[upload] FAILED {os.path.basename(src)} rc={r.returncode}: {r.stderr.strip()[:300]}")
                ok = False
                break
        if not ok:
            failed += 1
            continue
        # rsync already verifies a whole-file checksum per transfer. Double-check with a checksum dry-run:
        #   no output        -> identical file in inbox
        #   "<f+++++++++"    -> not in inbox any more = ubuntu ingest already verified the sha256 and moved it
        #   anything else    -> mismatch, keep and retry
        r = subprocess.run(["rsync", "-n", "-c", "-i", "-e", ssh, p, c["DEST"]], capture_output=True, text=True)
        out = r.stdout.strip()
        verified = r.returncode == 0 and (out == "" or out.startswith("<f+++++++++"))
        if verified:
            os.unlink(p)
            os.unlink(side)
            log(f"[upload] ok {f} sha256={digest[:12]}… (local copy deleted)")
        else:
            failed += 1
            log(f"[upload] verify failed for {f}; keeping in queue")
    return 1 if failed else 0


def _fmt_special(special):
    if not special or not isinstance(special, dict):
        return ""
    label = special.get("label") or special.get("type") or "special"
    typ = special.get("type")
    note = special.get("note")
    parts = [str(label)]
    if typ and typ != label:
        parts.append(f"({typ})")
    if note:
        parts.append(str(note))
    return " ".join(parts)


def cmd_today(arg=None):
    day = dt.date.fromisoformat(arg) if arg else dt.date.today()
    tt = load_tt()
    classes, meta = resolve_schedule(day, tt, force_refresh=True)
    print(f"{day} ({DAYS[day.weekday()]})  camera={'yes' if camera_present() else 'NO'}  source={meta['source']}")
    if meta.get("cached_at") and meta["source"] == "cache":
        print(f"  cached_at: {meta['cached_at']}")
    special = _fmt_special(meta.get("special"))
    if special:
        print(f"  special: {special}")
    for n in meta.get("unaliased") or []:
        print(f"  [timetable] no alias for {n!r}; using API name as is")
    if meta["source"] == "skip_dates":
        print("  skip_dates: この日は録音しない")
    if meta["source"] == "disabled":
        print("  enabled: false（録音全体を停止）")
    for c in classes:
        rec = "録音" if c["record"] else "録音しない"
        room = f"  {c['room']}" if c.get("room") else ""
        flags = []
        if c.get("changed"):
            flags.append("変更")
        if c.get("note"):
            flags.append(str(c["note"]))
        flag = ("  " + " ".join(flags)) if flags else ""
        print(f"  {c['start']:%H:%M}-{c['end']:%H:%M}  {c['label']} {c['name']}{room}  {rec}{flag}")
    for c in meta.get("cancelled") or []:
        room = f"  {c['room']}" if c.get("room") else ""
        span = ""
        if c.get("start") and c.get("end"):
            span = f"{c['start']}-{c['end']}  "
        note = ""
        if c.get("note") and str(c["note"]) not in ("休講", "cancelled"):
            note = f"  {c['note']}"
        print(f"  {span}{c['label']} {c['name']}{room}  休講{note}")
    if not classes and not (meta.get("cancelled") or []):
        if meta.get("special") and (meta.get("special") or {}).get("type") == "exam":
            print("  (テスト期間・授業スロットなし、授業名での録音はしない)")
        else:
            print("  (授業なし)")
    q = [f for f in os.listdir(QUEUE)] if os.path.isdir(QUEUE) else []
    print(f"upload queue: {len([f for f in q if f.endswith('.opus')])} file(s)")


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__)
        return 2
    if a[0] == "tick":
        return cmd_tick()
    if a[0] == "record" and len(a) == 3:
        base = f"{dt.date.today()}_{safe(a[1])}"
        return 0 if record(base, float(a[2])) else 1
    if a[0] == "upload":
        return cmd_upload()
    if a[0] == "today":
        return cmd_today(a[1] if len(a) > 1 else None)
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
