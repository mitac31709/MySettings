#!/usr/bin/env python3
"""WebMirror: serve Web mirror read-only over HTTP with Basic auth (stdlib only).

Linux/NixOS port of Windows ``C:\\Users\\Mitac\\.webmirror\\server.py``.

Credentials: one line ``user:password`` in ``WEBMIRROR_CRED_FILE``
(default ``$XDG_CONFIG_HOME/webmirror/basic_auth``), read once at startup.
Missing / empty / malformed file => every request is denied (fail closed).
"""
import base64
import datetime as _dt
import hmac
import html as _html
import json
import os
import re
import subprocess
import time
import urllib.parse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

XDG_CONFIG_HOME = os.environ.get("XDG_CONFIG_HOME") or os.path.join(
    os.path.expanduser("~"), ".config"
)
XDG_STATE_HOME = os.environ.get("XDG_STATE_HOME") or os.path.join(
    os.path.expanduser("~"), ".local", "state"
)

ROOT = os.environ.get("WEBMIRROR_ROOT") or "/mnt/data-d/Web"
RUNS_DIR = os.environ.get("WEBMIRROR_RUNS_DIR") or os.path.join(ROOT, "_tools", "runs")
CRED_FILE = os.environ.get("WEBMIRROR_CRED_FILE") or os.path.join(
    XDG_CONFIG_HOME, "webmirror", "basic_auth"
)
LOG_FILE = os.environ.get("WEBMIRROR_LOG_FILE") or os.path.join(
    XDG_STATE_HOME, "webmirror", "access.log"
)
BIND = os.environ.get("WEBMIRROR_BIND") or "0.0.0.0"
PORT = int(os.environ.get("WEBMIRROR_PORT") or "8080")
REALM = "WebMirror"
BLOCKED = {"_tools", "hts-cache", "cookies.txt", "hts-log.txt", ".webmirror"}


def load_expected(cred_file=None):
    path = CRED_FILE if cred_file is None else cred_file
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError:
        return None
    if raw.startswith(b"\xef\xbb\xbf"):
        raw = raw[3:]
    raw = raw.strip(b"\r\n")
    if b":" not in raw:
        return None
    user, password = raw.split(b":", 1)
    if len(user) == 0 or len(password) == 0:
        return None
    return raw  # b"user:password"


EXPECTED = load_expected()


def blocked_parts(parts):
    for seg in parts:
        s = seg.strip().rstrip(". ").lower()
        if s in BLOCKED or "~" in s or ":" in s:  # ~ = 8.3 short names, : = NTFS streams
            return True
    return False


class Handler(SimpleHTTPRequestHandler):
    server_version = "WebMirror"
    sys_version = ""

    def log_message(self, fmt, *args):
        try:
            log_dir = os.path.dirname(LOG_FILE)
            if log_dir:
                os.makedirs(log_dir, exist_ok=True)
            with open(LOG_FILE, "a", encoding="utf-8") as f:
                f.write(
                    "%s %s %s\n"
                    % (
                        time.strftime("%Y-%m-%d %H:%M:%S"),
                        self.client_address[0],
                        fmt % args,
                    )
                )
        except Exception:
            pass

    def _authorized(self):
        if EXPECTED is None:
            return False
        h = self.headers.get("Authorization", "")
        if h[:6].lower() != "basic ":
            return False
        try:
            got = base64.b64decode(h[6:].strip(), validate=True)
        except Exception:
            return False
        return hmac.compare_digest(got, EXPECTED)

    def parse_request(self):
        # runs for every request, whatever the method
        if not super().parse_request():
            return False
        if not self._authorized():
            time.sleep(0.5)
            body = b"401 Unauthorized\n"
            self.send_response(401)
            self.send_header(
                "WWW-Authenticate", 'Basic realm="%s", charset="UTF-8"' % REALM
            )
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            self.close_connection = True
            return False
        return True

    def _path_denied(self):
        p = urllib.parse.urlsplit(self.path).path
        p = urllib.parse.unquote(p).replace("\\", "/")
        if blocked_parts([x for x in p.split("/") if x]):
            return True
        real = os.path.realpath(self.translate_path(self.path))
        root = os.path.realpath(self.directory)
        if os.path.normcase(real) != os.path.normcase(root) and not os.path.normcase(
            real
        ).startswith(os.path.normcase(root) + os.sep):
            return True
        rel = os.path.relpath(real, root)
        return rel != "." and blocked_parts(rel.split(os.sep))

    def send_head(self):
        if self._path_denied():
            self.send_error(403, "Forbidden")
            return None
        return super().send_head()

    def _progress_route(self, head_only):
        p = urllib.parse.urlsplit(self.path).path.rstrip("/")
        if p not in ("/_progress", "/_progress.json"):
            return False
        try:
            d = build_progress()
            if p.endswith(".json"):
                body = json.dumps(d, ensure_ascii=False).encode("utf-8")
                ctype = "application/json; charset=utf-8"
            else:
                body = render_progress(d)
                ctype = "text/html; charset=utf-8"
        except Exception as ex:  # never leak internals, keep the server alive
            body = ("progress error: %s\n" % type(ex).__name__).encode("utf-8")
            ctype = "text/plain; charset=utf-8"
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if not head_only:
            self.wfile.write(body)
        return True

    def do_GET(self):
        if not self._progress_route(False):
            super().do_GET()

    def do_HEAD(self):
        if not self._progress_route(True):
            super().do_HEAD()

    def do_POST(self):
        self.send_error(405, "Method Not Allowed")

    do_PUT = do_DELETE = do_PATCH = do_POST


# ---------------------------------------------------------------- progress page (/_progress, /_progress.json)
_LINE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (.*)$")
_RX_START = re.compile(r"^start: (\d+) URLs")
_RX_PAUSE = re.compile(r"^PAUSED .*? until (\d{4}-\d\d-\d\d \d\d:\d\d)")
_RX_QUIET = re.compile(r"Quiet=(\d\d:\d\d(?::\d\d)?)-(\d\d:\d\d(?::\d\d)?)")
_RX_SKIP = re.compile(r"^\[(\d+)/(\d+)\] SKIP .*?(https?://\S+)$")
_RX_PAGE = re.compile(
    r"^\[(\d+)/(\d+)\] page-start (\d\d:\d\d:\d\d)(?:\.\d+)? exit=(-?\d+) took=([\d.]+)s records\+=(\d+) (https?://\S+)$"
)
_title_cache = {}


def _read_text(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8-sig", errors="replace")


def _titles(run_dir):
    p = os.path.join(run_dir, "urls.map.tsv")
    try:
        mt = os.path.getmtime(p)
    except OSError:
        return {}
    c = _title_cache.get(p)
    if c and c[0] == mt:
        return c[1]
    d = {}
    for ln in _read_text(p).splitlines():
        parts = ln.split("\t")
        if len(parts) >= 3 and parts[0]:
            d[parts[0]] = parts[2]
    _title_cache[p] = (mt, d)
    return d


def _urls(run_dir):
    try:
        return [
            x.strip()
            for x in _read_text(os.path.join(run_dir, "urls.txt")).splitlines()
            if x.strip()
        ]
    except OSError:
        return []


def _httrack_running():
    try:
        r = subprocess.run(
            ["pgrep", "-x", "httrack"], capture_output=True, timeout=5
        )
        return r.returncode == 0
    except Exception:
        return None


def _fmt_dur(sec):
    sec = int(max(0, sec))
    h, r = divmod(sec, 3600)
    m, s = divmod(r, 60)
    return ("%d時間%02d分" % (h, m)) if h else ("%d分%02d秒" % (m, s))


def _t(s):
    p = [int(x) for x in s.split(":")]
    return _dt.time(p[0], p[1], p[2] if len(p) > 2 else 0)


def _add_work(t, secs, quiet):
    """finish time of 'secs' seconds of work starting at t, skipping the daily quiet window"""
    if not quiet:
        return t + _dt.timedelta(seconds=secs)
    qs, qe = quiet

    def inq(x):
        tt = x.time()
        return (qs <= tt < qe) if qs <= qe else (tt >= qs or tt < qe)

    def nxt(x, tm):
        d = _dt.datetime.combine(x.date(), tm)
        return d if d > x else d + _dt.timedelta(days=1)

    for _ in range(400):
        if secs <= 0:
            break
        if inq(t):
            t = nxt(t, qe)
            continue
        ns = nxt(t, qs)
        avail = (ns - t).total_seconds()
        if secs <= avail:
            return t + _dt.timedelta(seconds=secs)
        secs -= avail
        t = ns
    return t


def build_progress(run_name=None, _depth=0, runs_dir=None):
    rdir = RUNS_DIR if runs_dir is None else runs_dir
    now = _dt.datetime.now()
    try:
        runs = sorted(
            d
            for d in os.listdir(rdir)
            if os.path.isfile(os.path.join(rdir, d, "run.log"))
        )
    except OSError:
        runs = []
    if not runs:
        return {
            "error": "run.log が見つかりません",
            "now": now.strftime("%Y-%m-%d %H:%M:%S"),
        }
    run = run_name or runs[-1]
    run_dir = os.path.join(rdir, run)
    log_path = os.path.join(run_dir, "run.log")
    titles = _titles(run_dir)
    urls = _urls(run_dir)
    text = _read_text(log_path)
    mtime = _dt.datetime.fromtimestamp(os.path.getmtime(log_path))

    total = len(urls) or None
    started = None
    entries, problems = [], []
    status = None
    last_ts = None
    first_page_start = None
    last_page_ts = None
    quiet = None
    pause_open = None
    resume_at = None
    paused_total = 0.0
    done_idx = 0
    for raw in text.splitlines():
        m = _LINE.match(raw.strip("\r\n"))
        if not m:
            continue
        ts = _dt.datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S")
        msg = m.group(2)
        last_ts = ts
        if started is None:
            started = ts
        mm = _RX_START.match(msg)
        if mm:
            total = int(mm.group(1))
            q = _RX_QUIET.search(msg)
            if q:
                quiet = (_t(q.group(1)), _t(q.group(2)))
            continue
        mm = _RX_PAUSE.match(msg)
        if mm:
            pause_open = ts
            resume_at = _dt.datetime.strptime(mm.group(1), "%Y-%m-%d %H:%M")
            continue
        if msg.startswith("RESUMED"):
            if pause_open is not None:
                paused_total += (ts - pause_open).total_seconds()
            pause_open = None
            resume_at = None
            continue
        mm = _RX_SKIP.match(msg)
        if mm:
            i, n, u = int(mm.group(1)), int(mm.group(2)), mm.group(3)
            total = total or n
            done_idx = max(done_idx, i)
            entries.append(
                {
                    "i": i,
                    "kind": "skip",
                    "url": u,
                    "title": titles.get(u, ""),
                    "files": 0,
                    "took": 0.0,
                    "at": ts.strftime("%H:%M:%S"),
                    "exit": 0,
                }
            )
            continue
        mm = _RX_PAGE.match(msg)
        if mm:
            i, n = int(mm.group(1)), int(mm.group(2))
            total = total or n
            done_idx = max(done_idx, i)
            ps = _dt.datetime.strptime(
                ts.strftime("%Y-%m-%d ") + mm.group(3), "%Y-%m-%d %H:%M:%S"
            )
            if ps - ts > _dt.timedelta(hours=1):
                ps -= _dt.timedelta(days=1)
            if first_page_start is None:
                first_page_start = ps
            last_page_ts = ts
            u = mm.group(7)
            e = {
                "i": i,
                "kind": "fetch",
                "url": u,
                "title": titles.get(u, ""),
                "files": int(mm.group(6)),
                "took": float(mm.group(5)),
                "at": ts.strftime("%H:%M:%S"),
                "exit": int(mm.group(4)),
            }
            entries.append(e)
            if e["exit"] != 0:
                problems.append(
                    "%s [%d] 終了コード %d %s"
                    % (ts.strftime("%H:%M:%S"), i, e["exit"], u)
                )
            continue
        if msg.startswith("STATUS:"):
            status = msg[7:].strip()
            if status.startswith("ERROR"):
                problems.append("%s %s" % (ts.strftime("%H:%M:%S"), msg))
            continue
        if (
            msg.lstrip().startswith("WARNING")
            or "Traceback" in msg
            or re.search(r"merge-cache:.*(error|fail)", msg, re.I)
        ):
            problems.append("%s %s" % (ts.strftime("%H:%M:%S"), msg.strip()[:200]))

    fetched = [e for e in entries if e["kind"] == "fetch"]
    skipped = [e for e in entries if e["kind"] == "skip"]
    done = len(entries)
    pct = (100.0 * done / total) if total else 0.0
    avg_took = (sum(e["took"] for e in fetched) / len(fetched)) if fetched else None
    cycle = None
    if fetched and first_page_start and last_page_ts and last_page_ts > first_page_start:
        cycle = (
            max(1.0, (last_page_ts - first_page_start).total_seconds() - paused_total)
            / len(fetched)
        )
    cycle_est = False
    if cycle is None and _depth < 3:
        ri = runs.index(run)
        if ri > 0:
            pv = build_progress(runs[ri - 1], _depth + 1, runs_dir=rdir)
            if pv.get("avg_cycle_sec"):
                cycle = pv["avg_cycle_sec"]
                cycle_est = True
    eta = None
    remaining = (total - done) if total else None
    paused = status is None and pause_open is not None
    if status is None and cycle and remaining is not None:
        base = max(resume_at, now) if paused and resume_at else (last_page_ts or now)
        eta = _add_work(base, cycle * remaining, quiet)
    running_ht = _httrack_running()
    age = (now - mtime).total_seconds()
    alive = bool(running_ht) or age < 120 or (pause_open is not None and age < 6 * 3600)
    if status and status.startswith("DONE"):
        alive = False
    cur = None
    if status is None and total and done_idx < total and done_idx < len(urls):
        u = urls[done_idx]
        cur = {
            "i": done_idx + 1,
            "url": u,
            "title": titles.get(u, ""),
            "elapsed": None if paused else (now - (last_ts or now)).total_seconds(),
        }
    return {
        "run": run,
        "now": now.strftime("%Y-%m-%d %H:%M:%S"),
        "started": started.strftime("%Y-%m-%d %H:%M:%S") if started else None,
        "total": total,
        "done": done,
        "fetched": len(fetched),
        "skipped": len(skipped),
        "percent": round(pct, 1),
        "current": cur,
        "avg_took_sec": round(avg_took, 1) if avg_took is not None else None,
        "avg_cycle_sec": round(cycle, 1) if cycle else None,
        "cycle_estimated": cycle_est,
        "eta": eta.strftime("%Y-%m-%d %H:%M") if eta else None,
        "paused": paused,
        "resume_at": resume_at.strftime("%Y-%m-%d %H:%M")
        if paused and resume_at
        else None,
        "quiet": (
            "%s-%s" % (quiet[0].strftime("%H:%M"), quiet[1].strftime("%H:%M"))
        )
        if quiet
        else None,
        "status": status,
        "worker_alive": alive,
        "httrack_running": running_ht,
        "log_age_sec": int(age),
        "problems_count": len(problems),
        "problems": problems[-5:],
        "recent": list(reversed(entries[-20:])),
    }


def render_progress(d):
    e = _html.escape
    if d.get("error"):
        body = "<p>%s</p>" % e(d["error"])
    else:
        st = d["status"] or ""
        if st.startswith("DONE"):
            state = '<b style="color:#080">完了 (STATUS: DONE)</b>'
        elif st.startswith("ERROR"):
            state = '<b style="color:#a00">%s</b>' % e(st)
        elif d.get("paused"):
            state = (
                '<b style="color:#06c">一時停止中(混雑時間帯 %s を避けています) — %s に自動再開</b>'
                % (e(d.get("quiet") or ""), e(d.get("resume_at") or "?"))
            )
        elif d["worker_alive"]:
            state = '<b style="color:#080">実行中</b>'
        else:
            state = (
                '<b style="color:#a60">ワーカーが止まっている可能性 (最終更新 %s 前)</b>'
                % _fmt_dur(d["log_age_sec"])
            )
        cur = d["current"]
        cur_html = ""
        if cur:
            if cur["elapsed"] is None:
                cur_html = (
                    "<p>次に取得: [%d/%s] <b>%s</b><br><small>%s</small></p>"
                    % (
                        cur["i"],
                        d["total"],
                        e(cur["title"] or "(タイトル不明)"),
                        e(cur["url"]),
                    )
                )
            else:
                cur_html = (
                    "<p>取得中: [%d/%s] <b>%s</b><br><small>%s</small><br>経過 %s</p>"
                    % (
                        cur["i"],
                        d["total"],
                        e(cur["title"] or "(タイトル不明)"),
                        e(cur["url"]),
                        _fmt_dur(cur["elapsed"]),
                    )
                )
        rows = []
        for r in d["recent"]:
            kind = (
                "スキップ"
                if r["kind"] == "skip"
                else ("取得" if r["exit"] == 0 else "エラー(%d)" % r["exit"])
            )
            rows.append(
                "<tr><td>%d</td><td>%s</td><td>%s<br><small>%s</small></td><td>%s</td><td>%s</td><td>%s</td></tr>"
                % (
                    r["i"],
                    kind,
                    e(r["title"] or r["url"]),
                    e(r["url"]) if r["title"] else "",
                    r["files"] if r["kind"] == "fetch" else "-",
                    ("%ds" % round(r["took"])) if r["kind"] == "fetch" else "-",
                    r["at"],
                )
            )
        probs = "".join("<li>%s</li>" % e(x) for x in d["problems"]) or "<li>なし</li>"
        body = """
<p>%s　開始 %s　(更新 %s)</p>
<div class="bar"><div style="width:%s%%"></div></div>
<p><b>%d / %s</b> 件 (%s%%)　取得 %d・スキップ %d</p>
%s
<p>平均 %s/ページ(取得分の所要)・実測ペース %s/ページ<br>完了予定: <b>%s JST</b>(残りを全て新規と仮定・混雑時間帯の停止を含む)</p>
<h3>最近の20件</h3>
<table><tr><th>#</th><th>状態</th><th>タイトル/URL</th><th>files</th><th>時間</th><th>完了</th></tr>%s</table>
<h3>警告・エラー: %d 件</h3><ul>%s</ul>
""" % (
            state,
            e(d["started"] or "-"),
            e(d["now"]),
            d["percent"],
            d["done"],
            d["total"] or "?",
            d["percent"],
            d["fetched"],
            d["skipped"],
            cur_html,
            ("%.0f秒" % d["avg_took_sec"]) if d["avg_took_sec"] is not None else "-",
            ("%.0f秒" % d["avg_cycle_sec"]) if d["avg_cycle_sec"] else "-",
            e(d["eta"] or "-"),
            "".join(rows),
            d["problems_count"],
            probs,
        )
    return (
        """<!DOCTYPE html><html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="15"><title>ダウンロード進捗</title>
<style>body{font-family:system-ui,"Yu Gothic UI",Meiryo,sans-serif;max-width:60rem;margin:1rem auto;padding:0 .8rem;line-height:1.5;color:#222}
.bar{background:#ddd;border-radius:6px;height:16px;overflow:hidden}.bar div{background:#2a7;height:100%%}
table{border-collapse:collapse;width:100%%;font-size:.85rem}td,th{border-bottom:1px solid #ddd;padding:3px 5px;text-align:left;vertical-align:top;word-break:break-all}
small{color:#666}h3{margin-bottom:.3rem}</style></head><body><h2>ダウンロード進捗</h2>%s
<p><a href="/">トップページ</a></p></body></html>"""
        % body
    ).encode("utf-8")


def main():
    handler = partial(Handler, directory=ROOT)
    srv = ThreadingHTTPServer((BIND, PORT), handler)
    srv.daemon_threads = True
    srv.serve_forever()


if __name__ == "__main__":
    main()
