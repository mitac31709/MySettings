#!/usr/bin/env python3
"""Always-on ambient mic streamer (Pi side).

Captures the USB camera mic continuously and sends Ogg/Opus over TCP to
the ubuntu relay (see `load_stream_conf` in lecrec.py), EXCEPT while the
lecture recorder is recording: during a class the recorder's own tee
streams the same mic, so this daemon steps aside (detected via the
`recording.active` lockfile written by `lecrec.record`) and resumes when
the recording ends. The recorder retries short failures, which covers
the brief device handover at class start.
"""
import os
import signal
import socket
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lecrec

LOCK_PATH = os.path.join(lecrec.STATE, "recording.active")
stop_requested = threading.Event()
procs = []


def _term(p):
    try:
        p.terminate()
    except Exception:
        pass


def _on_signal(sig, frm):
    stop_requested.set()
    for p in list(procs):
        _term(p)


def recorder_active():
    return os.path.exists(LOCK_PATH)


def stream_once(host, port):
    """Connect and stream until the recorder starts or the relay drops."""
    try:
        sock = socket.create_connection((host, port), timeout=5)
    except OSError as e:
        lecrec.log(f"[streamer] relay connect failed ({e}); retrying in 10s")
        time.sleep(10)
        return False
    lecrec.log(f"[streamer] connected -> {host}:{port}")
    arec = subprocess.Popen(
        ["arecord", "-q", "-D", lecrec.DEVICE, "-f", "S16_LE",
         "-r", str(lecrec.RATE), "-c", "1", "-t", "raw"],
        stdout=subprocess.PIPE,
    )
    ff = subprocess.Popen(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
         "-f", "s16le", "-ar", str(lecrec.RATE), "-ac", "1", "-i", "pipe:0",
         "-af", f"atrim=start={lecrec.DISCARD_SEC}",
         "-c:a", "libopus", "-b:a", lecrec.BITRATE, "-application", "voip",
         "-page_duration", "100000", "-flush_packets", "1",
         "-f", "ogg", "pipe:1"],
        stdin=arec.stdout, stdout=subprocess.PIPE,
    )
    arec.stdout.close()
    procs[:] = [arec, ff]
    halt = threading.Event()

    def monitor():
        while not halt.wait(1.0):
            if stop_requested.is_set() or recorder_active():
                _term(arec)
                return

    mt = threading.Thread(target=monitor, daemon=True)
    mt.start()
    sent = 0
    try:
        while not stop_requested.is_set():
            data = os.read(ff.stdout.fileno(), 4096)
            if not data:
                break
            sock.sendall(data)
            sent += len(data)
    except (BrokenPipeError, OSError, ValueError) as e:
        lecrec.log(f"[streamer] send/read error: {e}")
    finally:
        halt.set()
        for p in procs:
            _term(p)
        for p in procs:
            try:
                p.wait(timeout=5)
            except Exception:
                try:
                    p.kill()
                except Exception:
                    pass
        procs.clear()
        try:
            sock.close()
        except OSError:
            pass
    mt.join(timeout=3)
    lecrec.log(f"[streamer] segment ended (sent {sent // 1024} KiB)")
    return sent > 0


def main():
    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)
    while not stop_requested.is_set():
        enabled, host, port = lecrec.load_stream_conf()
        if not enabled:
            time.sleep(10)
            continue
        if recorder_active():
            time.sleep(3)
            continue
        if not lecrec.relay_has_listeners(host, port):
            time.sleep(3)
            continue
        stream_once(host, port)
        time.sleep(2)
    lecrec.log("[streamer] stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
