import base64
import http.client
import os
import tempfile
import threading
import unittest
import zipfile
from functools import partial
from http.server import ThreadingHTTPServer

import make_index
import merge_cache
import server


class WebMirrorTest(unittest.TestCase):
    def test_load_expected_fail_closed(self):
        with tempfile.TemporaryDirectory() as td:
            self.assertIsNone(server.load_expected(os.path.join(td, "missing")))
            p = os.path.join(td, "auth")
            for bad in (b"", b"nocolon\n", b":nopass\n", b"nouser:\n"):
                with open(p, "wb") as f:
                    f.write(bad)
                self.assertIsNone(server.load_expected(p))
            with open(p, "wb") as f:
                f.write(b"\xef\xbb\xbfalice:s3cr3t\r\n")
            self.assertEqual(server.load_expected(p), b"alice:s3cr3t")

    def test_blocked_parts(self):
        self.assertTrue(server.blocked_parts(["_tools", "urls.txt"]))
        self.assertTrue(server.blocked_parts(["subs", "hts-cache", "new.zip"]))
        self.assertTrue(server.blocked_parts(["PROGRA~1"]))
        self.assertTrue(server.blocked_parts(["foo:stream"]))
        self.assertFalse(server.blocked_parts(["subs", "example.com", "index.html"]))

    def test_http_auth_and_blocking(self):
        with tempfile.TemporaryDirectory() as td:
            with open(os.path.join(td, "index.html"), "w", encoding="utf-8") as f:
                f.write("<h1>ok</h1>")
            os.makedirs(os.path.join(td, "_tools", "runs", "20261215-010000"))
            with open(
                os.path.join(td, "_tools", "runs", "20261215-010000", "run.log"),
                "w",
                encoding="utf-8",
            ) as f:
                f.write(
                    "2026-12-15 01:00:00 start: 1 URLs, Quiet=20:00-01:00\n"
                    "2026-12-15 01:00:05 [1/1] page-start 01:00:01 exit=0 took=4.0s records+=1 https://example.com/\n"
                    "2026-12-15 01:00:06 STATUS: DONE\n"
                )
            old_expected = server.EXPECTED
            old_runs = server.RUNS_DIR
            old_log = server.LOG_FILE
            server.EXPECTED = b"u:p"
            server.RUNS_DIR = os.path.join(td, "_tools", "runs")
            server.LOG_FILE = os.path.join(td, "access.log")
            srv = ThreadingHTTPServer(("127.0.0.1", 0), partial(server.Handler, directory=td))
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            try:
                port = srv.server_address[1]
                hdr = {"Authorization": "Basic " + base64.b64encode(b"u:p").decode()}

                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("GET", "/")
                self.assertEqual(c.getresponse().status, 401)
                c.close()

                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("GET", "/", headers=hdr)
                r = c.getresponse()
                self.assertEqual(r.status, 200)
                self.assertIn(b"<h1>ok</h1>", r.read())
                c.close()

                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("GET", "/_tools/runs/20261215-010000/run.log", headers=hdr)
                self.assertEqual(c.getresponse().status, 403)
                c.close()

                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("GET", "/_progress.json", headers=hdr)
                r = c.getresponse()
                self.assertEqual(r.status, 200)
                self.assertIn(b'"status": "DONE"', r.read())
                c.close()

                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                c.request("POST", "/", headers=hdr)
                self.assertEqual(c.getresponse().status, 405)
                c.close()
            finally:
                srv.shutdown()
                srv.server_close()
                server.EXPECTED = old_expected
                server.RUNS_DIR = old_runs
                server.LOG_FILE = old_log

    def test_windows_path_resolution_and_make_index(self):
        with tempfile.TemporaryDirectory() as td:
            subs = os.path.join(td, "subs", "example.com")
            tools = os.path.join(td, "_tools")
            os.makedirs(subs)
            os.makedirs(tools)
            page = os.path.join(subs, "index.html")
            with open(page, "w", encoding="utf-8") as f:
                f.write("<html><head><title>Sample Page</title></head></html>")
            self.assertEqual(
                make_index.resolve_record_path(r"D:\Web\subs\example.com\index.html", td),
                page,
            )
            urls_txt = os.path.join(tools, "urls.txt")
            with open(urls_txt, "w", encoding="utf-8") as f:
                f.write("# My Title\nhttps://example.com/\n")
            rec_tsv = os.path.join(tools, "url-records.tsv")
            with open(rec_tsv, "w", encoding="utf-8") as f:
                f.write("0\t0\t0\t200\tadded\t0\t0\thttps://example.com/\tD:\\Web\\subs\\example.com\\index.html\n")
            res = make_index.build_index(list_file=urls_txt, web_root=td)
            self.assertEqual(res["ok"], 1)
            self.assertEqual(res["miss"], 0)
            with open(os.path.join(td, "index.html"), "r", encoding="utf-8") as f:
                html_out = f.read()
            self.assertIn("subs/example.com/index.html", html_out)
            self.assertIn("My Title", html_out)

    def test_merge_cache(self):
        with tempfile.TemporaryDirectory() as td:
            old_zip = os.path.join(td, "old.zip")
            new_zip = os.path.join(td, "new.zip")
            with zipfile.ZipFile(old_zip, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("a.txt", b"old-a")
                z.writestr("b.txt", b"old-b")
            with zipfile.ZipFile(new_zip, "w", zipfile.ZIP_DEFLATED) as z:
                z.comment = b"HTTrack-marker"
                z.writestr("b.txt", b"new-b")
            msg = merge_cache.merge_cache(td)
            self.assertIn("added 1 old entries, total 2", msg)
            with zipfile.ZipFile(new_zip) as z:
                self.assertEqual(z.comment, b"HTTrack-marker")
                self.assertEqual(z.read("a.txt"), b"old-a")
                self.assertEqual(z.read("b.txt"), b"new-b")


if __name__ == "__main__":
    unittest.main()
