#!/usr/bin/env python3
"""make_index.py: Linux/NixOS port of D:\\Web\\_tools\\make-index.ps1.

Builds a top page (<web_root>/index.html) listing only the URLs of one run,
linking to the local httrack mirror. Translates Windows paths recorded in
Windows-era url-records.tsv / hts-cache/new.txt (e.g. ``D:\\Web\\subs\\...``)
onto ``web_root`` so existing mirrors resolve seamlessly on Linux.
"""
import argparse
import datetime as _dt
import html as _html
import os
import re
import shutil
import urllib.parse

MARKER = "<!--fetch-new-index-->"
_WIN_WEB_RX = re.compile(r"^[A-Za-z]:[/\\]Web[/\\](.*)$", re.IGNORECASE)
_CHARSET_RX = re.compile(r'charset\s*=\s*["\']?\s*([A-Za-z0-9_\-]+)', re.IGNORECASE)
_TITLE_RX = re.compile(r"<title[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)


def read_rules(path):
    rules = []
    if path and os.path.isfile(path):
        with open(path, "r", encoding="utf-8-sig") as f:
            for idx, line in enumerate(f, 1):
                t = line.strip()
                if not t or t.startswith("#"):
                    continue
                m = re.match(r"^(.*?)\s=>\s*(.*)$", t)
                if not m:
                    raise ValueError(
                        f"rewrite rule syntax error at line {idx}: {line.rstrip()} "
                        "(expected: pattern => replacement)"
                    )
                rules.append((re.compile(m.group(1).strip()), m.group(2).strip()))
    return rules


def _valid_http_url(u):
    if not re.match(r"^https?://", u):
        return False
    p = urllib.parse.urlsplit(u)
    return bool(p.scheme in ("http", "https") and p.netloc)


def read_url_list(file_path, rules):
    items = []
    seen = set()
    bad = raw = changed = dups = 0
    title = ""
    with open(file_path, "r", encoding="utf-8-sig") as f:
        for line in f:
            l = line.strip()
            if not l:
                title = ""
                continue
            if l.startswith("#"):
                title = l[1:].strip()
                continue
            l = l.split("#", 1)[0].strip()
            if not _valid_http_url(l):
                bad += 1
                title = ""
                continue
            raw += 1
            orig = l
            new = orig
            for rx, rep in rules:
                new = rx.sub(rep, new)
            if not _valid_http_url(new):
                bad += 1
                title = ""
                continue
            if new != orig:
                changed += 1
            if new in seen:
                dups += 1
                title = ""
                continue
            seen.add(new)
            items.append({"url": new, "orig": orig, "title": title})
            title = ""
    return {
        "items": items,
        "bad": bad,
        "raw": raw,
        "changed": changed,
        "dups": dups,
    }


def resolve_record_path(raw_path, web_root):
    """Map a recorded local path (Windows ``D:\\Web\\...`` or POSIX) onto web_root."""
    norm = raw_path.strip()
    m = _WIN_WEB_RX.match(norm)
    if m:
        rel = m.group(1).replace("\\", "/")
        return os.path.join(web_root, *([p for p in rel.split("/") if p]))
    if os.path.isabs(norm):
        return norm
    rel = norm.replace("\\", "/")
    return os.path.join(web_root, *([p for p in rel.split("/") if p]))


def load_records(files, web_root):
    rec_map = {}
    for path in files:
        if not path or not os.path.isfile(path):
            continue
        with open(path, "r", encoding="utf-8-sig", errors="replace") as f:
            for ln in f:
                c = ln.rstrip("\r\n").split("\t")
                if len(c) < 9 or not re.match(r"^https?://", c[7]):
                    continue
                if c[7] not in rec_map:
                    rec_map[c[7]] = {
                        "file": resolve_record_path(c[8], web_root),
                        "code": c[3],
                        "status": c[4],
                    }
    return rec_map


def _find_local(url, rec_map, project_dir):
    variants = [url]
    variants.append(url[:-1] if url.endswith("/") else url + "/")
    if url.startswith("https://"):
        variants.append("http://" + url[8:])
    elif url.startswith("http://"):
        variants.append("https://" + url[7:])
    for v in variants:
        if v in rec_map:
            r = rec_map[v]
            if os.path.isfile(r["file"]):
                return r["file"], ""
            return None, f"HTTP {r['code']} {r['status']}"
    parsed = urllib.parse.urlsplit(url)
    if not parsed.query and parsed.hostname:
        path = urllib.parse.unquote(parsed.path).lstrip("/")
        base = os.path.join(project_dir, parsed.hostname)
        if not path or path.endswith("/"):
            cands = [os.path.join(base, path, "index.html")]
        else:
            cands = [
                os.path.join(base, path),
                os.path.join(base, path + ".html"),
                os.path.join(base, path, "index.html"),
            ]
        for c in cands:
            if os.path.isfile(c):
                return c, ""
    return None, ""


def _get_local_title(path):
    try:
        with open(path, "rb") as f:
            buf = f.read(102400)
        ascii_head = buf.decode("ascii", errors="ignore")
        enc = "utf-8"
        m = _CHARSET_RX.search(ascii_head)
        if m:
            enc = m.group(1)
        try:
            txt = buf.decode(enc, errors="replace")
        except LookupError:
            txt = buf.decode("utf-8", errors="replace")
        tm = _TITLE_RX.search(txt)
        if tm:
            t = re.sub(r"\s+", " ", _html.unescape(tm.group(1))).strip()
            if len(t) > 200:
                t = t[:200] + "..."
            return t
    except OSError:
        pass
    return ""


def build_index(
    list_file,
    project_dir=None,
    web_root=None,
    tools_dir=None,
    out_file=None,
    page_title="",
    run_dir="",
    map_file="",
    rewrite_file="",
):
    web_root = os.path.abspath(
        web_root or os.environ.get("WEBMIRROR_ROOT") or "/mnt/data-d/Web"
    )
    project_dir = os.path.abspath(project_dir or os.path.join(web_root, "subs"))
    tools_dir = os.path.abspath(tools_dir or os.path.join(web_root, "_tools"))
    out_file = os.path.abspath(out_file or os.path.join(web_root, "index.html"))

    entries = []
    if map_file and os.path.isfile(map_file):
        with open(map_file, "r", encoding="utf-8-sig") as f:
            for ln in f:
                c = ln.rstrip("\r\n").split("\t")
                if len(c) >= 2 and re.match(r"^https?://", c[0]):
                    entries.append(
                        {"url": c[0], "orig": c[1], "title": c[2] if len(c) >= 3 else ""}
                    )
    else:
        rw = rewrite_file or os.path.join(tools_dir, "rewrite.txt")
        entries = read_url_list(list_file, read_rules(rw))["items"]

    if not entries:
        raise ValueError("no valid URL in list")

    record_sources = [
        os.path.join(project_dir, "hts-cache", "new.txt"),
        os.path.join(tools_dir, "url-records.tsv"),
        os.path.join(project_dir, "hts-cache", "old.txt"),
    ]
    if os.path.isdir(tools_dir):
        backups = sorted(
            (
                d
                for d in os.listdir(tools_dir)
                if d.startswith("hts-cache-backup-")
                and os.path.isdir(os.path.join(tools_dir, d))
            ),
            reverse=True,
        )
        for bk in backups:
            record_sources.append(os.path.join(tools_dir, bk, "new.txt"))

    rec_map = load_records(record_sources, web_root)

    root_real = os.path.realpath(web_root)
    rows = []
    ok = miss = 0
    for entry in entries:
        u = entry["url"]
        local_file, note = _find_local(u, rec_map, project_dir)
        href = ""
        title = ""
        if local_file:
            local_real = os.path.realpath(local_file)
            if local_real.startswith(root_real + os.sep):
                rel = os.path.relpath(local_real, root_real)
                href = "/".join(urllib.parse.quote(p) for p in rel.split(os.sep))
                title = entry["title"] or _get_local_title(local_file) or os.path.basename(local_file)
                ok += 1
            else:
                miss += 1
        else:
            miss += 1
        rows.append(
            {
                "url": u,
                "orig": entry["orig"],
                "href": href,
                "title": title,
                "etitle": entry["title"],
                "note": note,
            }
        )

    esc = _html.escape
    name = page_title or "今回のダウンロード"
    now = _dt.datetime.now().strftime("%Y-%m-%d %H:%M")
    lines = [
        "<!DOCTYPE html>",
        '<html lang="ja"><head><meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width, initial-scale=1">',
        MARKER,
        f"<title>{esc(name)}</title>",
        '<style>body{font-family:system-ui,"Yu Gothic UI",Meiryo,sans-serif;max-width:60rem;margin:1.5rem auto;padding:0 1rem;line-height:1.5;color:#222}',
        "li{margin:.6rem 0}a{color:#0645ad;word-break:break-all}small{color:#666;word-break:break-all}.miss{color:#a00}.meta{color:#555}footer{margin-top:2rem;font-size:.9rem}</style>",
        "</head><body>",
        f"<h1>{esc(name)}</h1>",
        '<p><a href="/_progress">ダウンロード進捗を見る</a></p>',
        f'<p class="meta">{now} 作成 / URL {len(entries)} 件(取得済み {ok} / 未取得 {miss})</p>',
        "<ol>",
    ]
    for x in rows:
        orig_note = (
            f" (元: {esc(x['orig'])})"
            if x["orig"] and x["orig"] != x["url"]
            else ""
        )
        if x["href"]:
            lines.append(
                f'<li><a href="{esc(x["href"])}">{esc(x["title"])}</a><br>'
                f"<small>{esc(x['url'])}{orig_note}</small></li>"
            )
        else:
            n2 = f" ({esc(x['note'])})" if x["note"] else ""
            et = f" {esc(x['etitle'])}" if x["etitle"] else ""
            lines.append(
                f'<li class="miss"><b>未取得</b>{n2}{et}<br>'
                f"<small>{esc(x['url'])}{orig_note}</small></li>"
            )
    lines.append("</ol>")

    proj_real = os.path.realpath(project_dir)
    proj_rel = ""
    if proj_real.startswith(root_real + os.sep):
        rel = os.path.relpath(proj_real, root_real)
        proj_rel = "/".join(urllib.parse.quote(p) for p in rel.split(os.sep))
    lines.append("<footer>")
    if proj_rel and os.path.isfile(os.path.join(project_dir, "index.html")):
        lines.append(f'<a href="{proj_rel}/index.html">過去分を含む全ミラー一覧</a>')
    prev_path = os.path.join(os.path.dirname(out_file), "index.prev.html")
    if os.path.isfile(prev_path):
        lines.append(' / <a href="index.prev.html">以前のトップページ</a>')
    lines.append("</footer></body></html>")
    content = "\n".join(lines) + "\n"

    if os.path.isfile(out_file):
        with open(out_file, "r", encoding="utf-8-sig", errors="replace") as f:
            old = f.read()
        if MARKER not in old:
            dst = prev_path
            idx = 1
            while os.path.exists(dst):
                dst = os.path.join(
                    os.path.dirname(out_file), f"index.prev{idx}.html"
                )
                idx += 1
            shutil.copy2(out_file, dst)
            print(f"old top page saved as {dst}")

    os.makedirs(os.path.dirname(out_file), exist_ok=True)
    with open(out_file, "w", encoding="utf-8") as f:
        f.write(content)
    if run_dir:
        with open(os.path.join(run_dir, "index.html"), "w", encoding="utf-8") as f:
            f.write(content)
    msg = f"index written: {out_file}  (found {ok} / missing {miss} of {len(entries)})"
    print(msg)
    return {"ok": ok, "miss": miss, "total": len(entries), "out_file": out_file}


def main():
    p = argparse.ArgumentParser(description="Build WebMirror index.html for a URL list")
    p.add_argument("--list-file", required=True)
    p.add_argument("--project-dir", default="")
    p.add_argument("--web-root", default="")
    p.add_argument("--tools-dir", default="")
    p.add_argument("--out-file", default="")
    p.add_argument("--page-title", default="")
    p.add_argument("--run-dir", default="")
    p.add_argument("--map-file", default="")
    p.add_argument("--rewrite-file", default="")
    a = p.parse_args()
    build_index(
        list_file=a.list_file,
        project_dir=a.project_dir or None,
        web_root=a.web_root or None,
        tools_dir=a.tools_dir or None,
        out_file=a.out_file or None,
        page_title=a.page_title,
        run_dir=a.run_dir,
        map_file=a.map_file,
        rewrite_file=a.rewrite_file,
    )


if __name__ == "__main__":
    main()
