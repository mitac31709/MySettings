#!/usr/bin/env python3
"""dosei: ActivityWatch から YouTube / X の利用区間だけを JSON に書く（タイトルは書かない）。
~/dosei-aw/out/YYYY-MM-DD.json（当日と前日）。15分ごとに systemd user timer で実行。"""
import datetime as dt, json, os, re, socket, sys, urllib.request
API = "http://127.0.0.1:5600/api/0"
OUT = os.path.expanduser("~/dosei-aw/out")
XRE = re.compile(r"( / X$|X上の|on X: |^X$|x\.com|Twitter)")
os.makedirs(OUT, exist_ok=True)
for i in range(2):
    day = dt.datetime.now().astimezone().replace(hour=0, minute=0, second=0, microsecond=0) - dt.timedelta(days=i)
    q = {"timeperiods": [f"{day.isoformat()}/{(day + dt.timedelta(days=1)).isoformat()}"], "query": [
        'afk = flood(query_bucket(find_bucket("aw-watcher-afk_")));',
        'win = flood(query_bucket(find_bucket("aw-watcher-window_")));',
        'win = filter_period_intersect(win, filter_keyvals(afk, "status", ["not-afk"]));', 'RETURN = win;']}
    try:
        req = urllib.request.Request(API + "/query/", data=json.dumps(q).encode(), headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            res = json.load(resp)[0]
    except Exception as exc:
        sys.stderr.write(f"dosei-aw-export: failed for {day.strftime('%Y-%m-%d')}: {exc}\n")
        continue
    evs = []
    for e in res:
        t = e["data"].get("title", "") or ""
        kind = "youtube" if "YouTube" in t else ("x" if XRE.search(t) else None)
        if not kind:
            continue
        s = dt.datetime.fromisoformat(e["timestamp"]).astimezone(day.tzinfo)
        evs.append({"start": s.isoformat(timespec="seconds"), "end": (s + dt.timedelta(seconds=e["duration"])).isoformat(timespec="seconds"),
                    "kind": kind, "app": e["data"].get("app", "")})
    name = day.strftime("%Y-%m-%d") + ".json"
    tmp = os.path.join(OUT, "." + name + ".tmp")
    payload = {
        "device": socket.gethostname(),
        "date": day.strftime("%Y-%m-%d"),
        "exported_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "events": evs,
    }
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
    os.replace(tmp, os.path.join(OUT, name))
