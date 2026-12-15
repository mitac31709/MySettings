#!/usr/bin/env python3
"""merge_cache.py <hts-cache dir>

httrack keeps in new.zip only the URLs it touched in its LAST run. After a run
on a small URL list the cache of the earlier mirror would be gone. This appends
every entry of old.zip (the previous cache) that is missing in new.zip to
new.zip, byte-for-byte (local header incl. httrack's metadata in the extra field
+ compressed data), so the cache stays complete. Writes a temp file, verifies
it, then replaces new.zip. Never touches old.zip.
"""
import os
import struct
import sys
import time
import zipfile


def _central_records(path):
    """-> (zipfile.ZipFile, bytes, list of (ZipInfo, raw central record bytes))"""
    z = zipfile.ZipFile(path)
    with open(path, "rb") as f:
        data = f.read()
    pos, out = z.start_dir, []
    for zi in z.infolist():
        (sig,) = struct.unpack_from("<I", data, pos)
        assert sig == 0x02014B50, "bad central record"
        n, e, c = struct.unpack_from("<HHH", data, pos + 28)
        ln = 46 + n + e + c
        out.append((zi, data[pos : pos + ln]))
        pos += ln
    return z, data, out


def merge_cache(cache_dir):
    new_p = os.path.join(cache_dir, "new.zip")
    old_p = os.path.join(cache_dir, "old.zip")
    if not (os.path.exists(new_p) and os.path.exists(old_p)):
        return "merge-cache: nothing to merge"

    zn, ndata, nrec = _central_records(new_p)
    zo, odata, orec = _central_records(old_p)
    try:
        have = {zi.filename for zi, _ in nrec}
        missing = [(zi, raw) for zi, raw in orec if zi.filename not in have]
        if not missing:
            return "merge-cache: nothing missing (%d entries)" % len(nrec)

        eocd_pos = ndata.rfind(b"PK\x05\x06")
        clen = struct.unpack_from("<H", ndata, eocd_pos + 20)[0]
        assert eocd_pos >= zn.start_dir and eocd_pos + 22 + clen == len(
            ndata
        ), "unexpected EOCD layout"
        comment = ndata[eocd_pos + 22 :]  # httrack stores its cache marker here; keep it
        body = bytearray(ndata[: zn.start_dir])
        central = bytearray(ndata[zn.start_dir : eocd_pos])
        for zi, raw in missing:
            n, e = struct.unpack_from("<HH", odata, zi.header_offset + 26)
            block = odata[
                zi.header_offset : zi.header_offset + 30 + n + e + zi.compress_size
            ]
            assert zi.flag_bits & 8 == 0, "data descriptor not supported"
            rec = bytearray(raw)
            struct.pack_into("<I", rec, 42, len(body))
            body += block
            central += rec
        total = len(nrec) + len(missing)
        eocd = (
            struct.pack(
                "<IHHHHIIH",
                0x06054B50,
                0,
                0,
                total,
                total,
                len(central),
                len(body),
                len(comment),
            )
            + comment
        )
        tmp = new_p + ".merge"
        with open(tmp, "wb") as f:
            f.write(bytes(body) + bytes(central) + eocd)

        with zipfile.ZipFile(tmp) as zt:
            assert zt.testzip() is None
            names = [zi.filename for zi in zt.infolist()]
            assert zt.comment == comment, "comment lost"
            assert len(names) == total and set(names) == have | {
                zi.filename for zi, _ in missing
            }, "entry mismatch"
            for zi, _ in missing[:25]:
                assert zt.read(zi.filename) == zo.read(zi.filename)
    finally:
        zn.close()
        zo.close()

    for attempt in range(20):
        try:
            os.replace(tmp, new_p)
            break
        except PermissionError:
            if attempt == 19:
                raise
            time.sleep(0.5)
    return "merge-cache: added %d old entries, total %d" % (len(missing), total)


def main():
    if len(sys.argv) != 2:
        sys.stderr.write("Usage: webmirror-merge-cache <hts-cache dir>\n")
        sys.exit(2)
    print(merge_cache(sys.argv[1]))


if __name__ == "__main__":
    main()
