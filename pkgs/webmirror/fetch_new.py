#!/usr/bin/env python3
"""fetch_new.py: Linux/NixOS port of D:\\Web\\_tools\\fetch-new.ps1.

Runs ``httrack`` one URL at a time inside the existing project
(default ``/mnt/data-d/Web/subs``) with ``-i C1 -X0``, preserving cumulative
cache via ``merge_cache.py`` and cumulative ledger via ``url-records.tsv``,
honouring quiet hours (default 20:00-01:00) and emitting the exact ``run.log``
format parsed by ``server.py`` (``/_progress``).
"""
import argparse
import collections
import csv
import datetime as _dt
import fcntl
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.parse

import make_index
import merge_cache


def _parse_hhmm(s):
    parts = [int(x) for x in s.split(":")]
    return _dt.time(parts[0], parts[1], parts[2] if len(parts) > 2 else 0)


def _in_quiet(now, quiet_start, quiet_end):
    if not quiet_start or not quiet_end:
        return False
    qs, qe = _parse_hhmm(quiet_start), _parse_hhmm(quiet_end)
    t = now.time()
    return (qs <= t < qe) if qs <= qe else (t >= qs or t < qe)


def _quiet_end(now, quiet_end):
    qe = _parse_hhmm(quiet_end)
    d = _dt.datetime.combine(now.date(), qe)
    return d if d > now else d + _dt.timedelta(days=1)


def _httrack_argv(httrack_bin, project_dir, connections, url):
    return [
        httrack_bin,
        "-qwr1%e1C1%Pns0u65535%s%uN0%I0H0%kf2%f#f",
        "-F",
        "",
        "-%F",
        "",
        "-%l",
        "ja, en, *",
        "-O1",
        project_dir,
        "+*.png",
        "+*.gif",
        "+*.jpg",
        "+*.jpeg",
        "+*.css",
        "+*.js",
        "-ad.doubleclick.net/*",
        "-mime:application/foobar",
        "-i",
        "-X0",
        f"-c{connections}",
        url,
    ]


def _snapshot(project_dir):
    snap = {}
    root = os.path.abspath(project_dir)
    cache_prefix = os.path.join(root, "hts-cache") + os.sep
    for dirpath, _dirnames, filenames in os.walk(root):
        if dirpath == root:
            continue
        if dirpath == os.path.join(root, "hts-cache") or dirpath.startswith(
            cache_prefix
        ):
            continue
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            try:
                st = os.stat(full)
            except OSError:
                continue
            rel = os.path.relpath(full, root)
            snap[rel] = (st.st_size, st.st_mtime_ns)
    return snap


def _load_known(paths, web_root):
    known = {}
    for src in paths:
        if not src or not os.path.isfile(src):
            continue
        with open(src, "r", encoding="utf-8-sig", errors="replace") as f:
            for ln in f:
                c = ln.rstrip("\r\n").split("\t")
                if len(c) >= 9 and re.match(r"^https?://", c[7]):
                    known[c[7]] = make_index.resolve_record_path(c[8], web_root)
    return known


def _dir_stats(path, exclude_prefix=None):
    count = 0
    total_size = 0
    for dirpath, _dirnames, filenames in os.walk(path):
        if exclude_prefix and (
            dirpath == exclude_prefix or dirpath.startswith(exclude_prefix + os.sep)
        ):
            continue
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            try:
                total_size += os.path.getsize(full)
                count += 1
            except OSError:
                pass
    return count, total_size


def main():
    p = argparse.ArgumentParser(
        description="Mirror a URL list into the existing WebMirror HTTrack project"
    )
    p.add_argument("--list-file", required=True)
    p.add_argument("--project-dir", default="")
    p.add_argument("--web-root", default="")
    p.add_argument("--tools-dir", default="")
    p.add_argument("--httrack-bin", default="httrack")
    p.add_argument("--rewrite-file", default="")
    p.add_argument("--connections", type=int, default=4)
    p.add_argument("--interval-sec", type=int, default=0)
    p.add_argument("--safety-margin-sec", type=int, default=0)
    p.add_argument("--quiet-start", default="20:00")
    p.add_argument("--quiet-end", default="01:00")
    p.add_argument("--resume-if-needed", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--no-index", action="store_true")
    a = p.parse_args()

    if not (1 <= a.connections <= 16):
        raise SystemExit("--connections must be 1..16")
    if not (0 <= a.interval_sec <= 3600):
        raise SystemExit("--interval-sec must be 0..3600")
    if not (0 <= a.safety_margin_sec <= 60):
        raise SystemExit("--safety-margin-sec must be 0..60")

    web_root = os.path.abspath(
        a.web_root or os.environ.get("WEBMIRROR_ROOT") or "/mnt/data-d/Web"
    )
    project_dir = os.path.abspath(a.project_dir or os.path.join(web_root, "subs"))
    tools_dir = os.path.abspath(a.tools_dir or os.path.join(web_root, "_tools"))
    hts_cache = os.path.join(project_dir, "hts-cache")

    if not os.path.isfile(a.list_file):
        raise SystemExit(f"list file not found: {a.list_file}")
    httrack_exe = shutil.which(a.httrack_bin) or (
        a.httrack_bin if os.path.isfile(a.httrack_bin) else None
    )
    if not httrack_exe:
        raise SystemExit(f"httrack binary not found: {a.httrack_bin}")
    if not os.path.isdir(hts_cache):
        raise SystemExit(f"project cache not found: {hts_cache}")

    if a.quiet_start or a.quiet_end:
        _parse_hhmm(a.quiet_start)
        _parse_hhmm(a.quiet_end)

    rewrite_file = a.rewrite_file or os.path.join(tools_dir, "rewrite.txt")
    rules = make_index.read_rules(rewrite_file)
    parsed = make_index.read_url_list(a.list_file, rules)
    items = parsed["items"]
    if not items:
        raise SystemExit("no valid http(s) URL in the list")
    print(
        f"list: {parsed['raw']} URLs read, {parsed['bad']} ignored lines, "
        f"{parsed['changed']} rewritten by {len(rules)} rule(s), "
        f"{parsed['dups']} duplicates removed -> {len(items)} URLs"
    )

    rec_file = os.path.join(tools_dir, "url-records.tsv")
    new_txt = os.path.join(hts_cache, "new.txt")

    if a.dry_run:
        known = _load_known([rec_file, new_txt], web_root)
        todo = [
            it
            for it in items
            if not (it["url"] in known and os.path.isfile(known[it["url"]]))
        ]
        have = len(items) - len(todo)
        print(f"already mirrored (skipped): {have} / to fetch: {len(todo)}")
        dom_all = collections.Counter(
            urllib.parse.urlsplit(it["url"]).hostname or "" for it in items
        )
        print("URLs per domain (after rewrite, all):")
        for host, cnt in dom_all.most_common():
            print(f"  {cnt:4d}  {host}")
        dom_todo = collections.Counter(
            urllib.parse.urlsplit(it["url"]).hostname or "" for it in todo
        )
        print("URLs per domain (to fetch):")
        for host, cnt in dom_todo.most_common():
            print(f"  {cnt:4d}  {host}")
        print("DRY RUN - nothing changed. First command:")
        print(" ".join(_httrack_argv(httrack_exe, project_dir, a.connections, items[0]["url"])))
        return

    os.makedirs(tools_dir, exist_ok=True)
    lock_path = os.path.join(tools_dir, ".fetch-new.lock")
    lock_fd = open(lock_path, "w", encoding="utf-8")
    try:
        fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        if a.resume_if_needed:
            return
        raise SystemExit("another webmirror-fetch worker is already running")

    try:
        if a.resume_if_needed:
            known_check = _load_known([rec_file], web_root)
            left = sum(
                1
                for it in items
                if not (
                    it["url"] in known_check and os.path.isfile(known_check[it["url"]])
                )
            )
            if left == 0:
                print("nothing left to fetch")
                return
            print(f"resume: {left} URLs left")

        ts = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        run_dir = os.path.join(tools_dir, "runs", ts)
        os.makedirs(run_dir, exist_ok=True)
        shutil.copy2(a.list_file, os.path.join(run_dir, "list-original.txt"))
        urls_path = os.path.join(run_dir, "urls.txt")
        with open(urls_path, "w", encoding="utf-8") as f:
            for it in items:
                f.write(it["url"] + "\n")
        map_path = os.path.join(run_dir, "urls.map.tsv")
        with open(map_path, "w", encoding="utf-8") as f:
            for it in items:
                clean_title = re.sub(r"[\t\r\n]", " ", it["title"])
                f.write(f"{it['url']}\t{it['orig']}\t{clean_title}\n")
        if os.path.isfile(rewrite_file):
            shutil.copy2(rewrite_file, os.path.join(run_dir, "rewrite-used.txt"))

        if not os.path.isfile(rec_file):
            seed_rows = []
            if os.path.isfile(new_txt):
                with open(new_txt, "r", encoding="utf-8-sig", errors="replace") as f:
                    for ln in f:
                        c = ln.rstrip("\r\n").split("\t")
                        if len(c) >= 9 and re.match(r"^https?://", c[7]):
                            seed_rows.append(ln.rstrip("\r\n"))
            with open(rec_file, "w", encoding="utf-8") as f:
                for row in seed_rows:
                    f.write(row + "\n")
            print(f"url-records.tsv seeded from hts-cache/new.txt: {len(seed_rows)} rows")

        # Backup hts-cache + project files and verify count & total bytes
        bk = os.path.join(tools_dir, f"hts-cache-backup-{ts}")
        shutil.copytree(hts_cache, bk)
        ex = os.path.join(bk, "_project-files")
        os.makedirs(ex, exist_ok=True)
        for fn in ("index.html", "hts-log.txt", "cookies.txt"):
            src = os.path.join(project_dir, fn)
            if os.path.isfile(src):
                shutil.copy2(src, os.path.join(ex, fn))
        src_cnt, src_sum = _dir_stats(hts_cache)
        bk_cnt, bk_sum = _dir_stats(bk, exclude_prefix=ex)
        if src_cnt != bk_cnt or src_sum != bk_sum:
            raise RuntimeError(
                f"backup verification failed ({src_cnt}/{src_sum} vs {bk_cnt}/{bk_sum})"
            )
        print(f"backup OK: {bk} ({src_cnt} files)")

        before = _snapshot(project_dir)
        with open(os.path.join(run_dir, "before.csv"), "w", encoding="utf-8", newline="") as f:
            w = csv.writer(f)
            w.writerow(["p", "s", "t"])
            for rel, (sz, mt) in sorted(before.items()):
                w.writerow([rel, sz, mt])

        log_path = os.path.join(run_dir, "run.log")

        def wl(msg):
            line = f"{_dt.datetime.now().strftime('%Y-%m-%d %H:%M:%S')} {msg}\n"
            with open(log_path, "a", encoding="utf-8") as lf:
                lf.write(line)

        wl(f"queued; backup={bk}")
        qtxt = f", Quiet={a.quiet_start}-{a.quiet_end}" if (a.quiet_start and a.quiet_end) else ""
        wl(
            f"start: {len(items)} URLs{qtxt}, SafetyMarginSec={a.safety_margin_sec}, "
            f"project={project_dir}, IntervalSec={a.interval_sec}, Connections={a.connections}"
        )

        try:
            known = _load_known([rec_file], web_root)
            wl(f"known mirrored URLs in records: {len(known)}")
            last_net_start = None
            net_count = skip_count = fail_count = 0
            for idx, it in enumerate(items, 1):
                u = it["url"]
                if u in known and os.path.isfile(known[u]):
                    skip_count += 1
                    wl(f"[{idx}/{len(items)}] SKIP already mirrored (no request, no wait) {u}")
                    continue
                if _in_quiet(_dt.datetime.now(), a.quiet_start, a.quiet_end):
                    until = _quiet_end(_dt.datetime.now(), a.quiet_end)
                    wl(
                        f"PAUSED (quiet hours {a.quiet_start}-{a.quiet_end}) "
                        f"until {until.strftime('%Y-%m-%d %H:%M')} before [{idx}/{len(items)}]"
                    )
                    while _in_quiet(_dt.datetime.now(), a.quiet_start, a.quiet_end):
                        time.sleep(20)
                    wl("RESUMED after quiet hours")
                    last_net_start = None
                if last_net_start is not None:
                    wait = (
                        a.interval_sec
                        + a.safety_margin_sec
                        - (time.monotonic() - last_net_start)
                    )
                    if wait > 0:
                        time.sleep(wait)
                t0_wall = _dt.datetime.now()
                t0 = time.monotonic()
                argv = _httrack_argv(httrack_exe, project_dir, a.connections, u)
                with open(os.path.join(run_dir, f"httrack-{idx}.out"), "wb") as out_f, open(
                    os.path.join(run_dir, f"httrack-{idx}.err"), "wb"
                ) as err_f:
                    proc = subprocess.run(
                        argv, cwd=project_dir, stdout=out_f, stderr=err_f
                    )
                last_net_start = t0
                net_count += 1
                if proc.returncode != 0:
                    fail_count += 1
                try:
                    wl("  " + merge_cache.merge_cache(hts_cache))
                except Exception as ex_mc:
                    wl(f"  WARNING: merge-cache error: {ex_mc}")
                added = []
                if os.path.isfile(new_txt):
                    with open(new_txt, "r", encoding="utf-8-sig", errors="replace") as nf:
                        for ln in nf:
                            ln_clean = ln.rstrip("\r\n")
                            c = ln_clean.split("\t")
                            if (
                                len(c) >= 9
                                and re.match(r"^https?://", c[7])
                                and not c[4].lower().startswith("untouched")
                            ):
                                added.append(ln_clean)
                                known[c[7]] = make_index.resolve_record_path(c[8], web_root)
                if added:
                    with open(rec_file, "a", encoding="utf-8") as rf:
                        for row in added:
                            rf.write(row + "\n")
                took = round(time.monotonic() - t0, 1)
                wl(
                    f"[{idx}/{len(items)}] page-start {t0_wall.strftime('%H:%M:%S.%f')[:12]} "
                    f"exit={proc.returncode} took={took}s records+={len(added)} {u}"
                )

            wl(
                f"httrack runs finished: fetched={net_count} "
                f"skipped(already mirrored)={skip_count} nonzero-exit={fail_count}"
            )
            after = _snapshot(project_dir)
            new_cnt = mod_cnt = del_cnt = size_chg = 0
            mod_list, del_list = [], []
            for k, (sz, mt) in after.items():
                if k not in before:
                    new_cnt += 1
                elif before[k] != (sz, mt):
                    mod_cnt += 1
                    mod_list.append(k)
                    if before[k][0] != sz:
                        size_chg += 1
            for k in before:
                if k not in after:
                    del_cnt += 1
                    del_list.append(k)
            wl(
                f"files (excl. project-root files and hts-cache): new={new_cnt} "
                f"touched-existing={mod_cnt} (of which size changed={size_chg}) deleted={del_cnt}"
            )
            if mod_list:
                wl("MODIFIED (first 50): " + " | ".join(mod_list[:50]))
            if del_list:
                wl("DELETED (first 50): " + " | ".join(del_list[:50]))
            if not a.no_index:
                wl("make-index start")
                res = make_index.build_index(
                    list_file=urls_path,
                    project_dir=project_dir,
                    web_root=web_root,
                    tools_dir=tools_dir,
                    run_dir=run_dir,
                    map_file=map_path,
                )
                wl(
                    f"index written: {res['out_file']} "
                    f"(found {res['ok']} / missing {res['miss']} of {res['total']})"
                )
            wl("STATUS: DONE")
        except Exception as ex:
            wl(f"STATUS: ERROR {ex}")
            raise
    finally:
        fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN)
        lock_fd.close()


if __name__ == "__main__":
    main()
