#!/usr/bin/env python3
"""Unit tests for colab_inkling proxy, lazy wake, streaming, and idle auto-stop."""

from __future__ import annotations

import http.server
import json
import pathlib
import subprocess
import tempfile
import threading
import unittest
import urllib.request
from typing import Any

import colab_inkling


class FakeClock:
    def __init__(self, start: float = 1000.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class FakeTunnelProc:
    def __init__(self) -> None:
        self.pid = 424242
        self._terminated = False
        self.returncode: int | None = None
        self.stderr = None

    def poll(self) -> int | None:
        return self.returncode

    def terminate(self) -> None:
        self._terminated = True
        self.returncode = 0

    def kill(self) -> None:
        self._terminated = True
        self.returncode = -9

    def wait(self, timeout: float | None = None) -> int:
        self.returncode = 0
        return 0


class FakeUpstreamHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:
        pass

    def do_GET(self) -> None:
        if self.path == "/v1/models":
            body = json.dumps({"object": "list", "data": [{"id": "inkling-2-mini"}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        req_body = json.loads(self.rfile.read(length).decode("utf-8"))
        if req_body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for part in (b"data: {\"delta\":\"hi\"}\n\n", b"data: [DONE]\n\n"):
                self.wfile.write(f"{len(part):x}\r\n".encode("ascii") + part + b"\r\n")
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return

        body = json.dumps(
            {
                "id": "chatcmpl-test",
                "model": req_body.get("model", "inkling-2-mini"),
                "choices": [{"message": {"role": "assistant", "content": "pong"}}],
            }
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class ColabInklingTest(unittest.TestCase):
    def setUp(self) -> None:
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeUpstreamHandler)
        self.upstream_port = self.upstream.server_address[1]
        self.upstream_thread = threading.Thread(target=self.upstream.serve_forever, daemon=True)
        self.upstream_thread.start()

        self.tmpdir = tempfile.TemporaryDirectory()
        self.key_path = pathlib.Path(self.tmpdir.name) / "id_ed25519"
        self.key_path.write_text("dummy-key", encoding="utf-8")

        self.clock = FakeClock()
        self.commands: list[list[str]] = []
        self.session_alive = False

        def fake_runner(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
            self.commands.append(cmd)
            if "sessions" in cmd:
                out = (
                    "[inkling] gpu-l4-test | Hardware: L4 | Shape: Standard | Variant: GPU\n"
                    if self.session_alive
                    else "[colab] No active sessions found on server.\n"
                )
                return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")
            if "new" in cmd:
                self.session_alive = True
                return subprocess.CompletedProcess(cmd, 0, stdout="created\n", stderr="")
            if "exec" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout="Ready\n", stderr="")
            if "stop" in cmd:
                self.session_alive = False
                return subprocess.CompletedProcess(cmd, 0, stdout="stopped\n", stderr="")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        def fake_spawner(cmd: list[str], **kwargs: Any) -> FakeTunnelProc:
            self.commands.append(cmd)
            return FakeTunnelProc()

        self.cfg = colab_inkling.Config(
            host="127.0.0.1",
            port=0,
            tunnel_port=self.upstream_port,
            idle_timeout=60,
            colab_bin="colab",
            ssh_key_path=str(self.key_path),
        )
        self.backend = colab_inkling.ColabBackend(
            self.cfg,
            clock=self.clock,
            runner=fake_runner,
            spawner=fake_spawner,
        )
        self.proxy = colab_inkling.ProxyHTTPServer(("127.0.0.1", 0), self.backend)
        self.proxy_port = self.proxy.server_address[1]
        self.proxy_thread = threading.Thread(target=self.proxy.serve_forever, daemon=True)
        self.proxy_thread.start()

    def tearDown(self) -> None:
        self.proxy.shutdown()
        self.proxy.server_close()
        self.upstream.shutdown()
        self.upstream.server_close()
        self.tmpdir.cleanup()

    def _url(self, path: str) -> str:
        return f"http://127.0.0.1:{self.proxy_port}{path}"

    def test_models_and_health_do_not_wake_colab(self) -> None:
        with urllib.request.urlopen(self._url("/health")) as resp:
            health = json.loads(resp.read().decode())
        self.assertEqual(health["state"], "stopped")
        self.assertEqual(self.commands, [])

        with urllib.request.urlopen(self._url("/v1/models")) as resp:
            models = json.loads(resp.read().decode())
        ids = [m["id"] for m in models["data"]]
        self.assertIn("inkling-2-mini", ids)
        self.assertIn("huihui-qwen3.8-27b-abliterated", ids)
        self.assertEqual(self.commands, [])

    def test_alias_model_rewrites_and_pulls_on_demand(self) -> None:
        req = urllib.request.Request(
            self._url("/v1/chat/completions"),
            data=json.dumps(
                {"model": "huihui-qwen3.8-27b-abliterated", "messages": []}
            ).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req) as resp:
            data = json.loads(resp.read().decode())
        self.assertEqual(
            data["model"],
            "hf.co/huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF:Q4_K_M",
        )

    def test_chat_completions_wakes_colab_streams_and_auto_stops_on_idle(self) -> None:
        # Non-streaming request wakes Colab
        req = urllib.request.Request(
            self._url("/v1/chat/completions"),
            data=json.dumps({"model": "inkling-2-mini", "messages": []}).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req) as resp:
            data = json.loads(resp.read().decode())
        self.assertEqual(data["choices"][0]["message"]["content"], "pong")
        self.assertEqual(self.backend.status_dict()["state"], "running")

        # Streaming request reuses warm tunnel without spawning a second `colab new`
        new_count_before = sum(1 for c in self.commands if "new" in c)
        req_stream = urllib.request.Request(
            self._url("/v1/chat/completions"),
            data=json.dumps({"model": "inkling-2-mini", "stream": True, "messages": []}).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req_stream) as resp:
            raw = resp.read().decode()
        self.assertIn("data: [DONE]", raw)
        self.assertEqual(sum(1 for c in self.commands if "new" in c), new_count_before)

        # Wait for the handler thread to finish its finally block before advancing FakeClock
        for _ in range(100):
            if self.backend.status_dict()["active_requests"] == 0:
                break
            import time as _time
            _time.sleep(0.01)
        self.assertEqual(self.backend.status_dict()["active_requests"], 0)

        # Idle check before timeout does NOT stop
        self.clock.advance(30)
        self.assertFalse(self.backend.check_idle())
        self.assertEqual(self.backend.status_dict()["state"], "running")

        # Idle check after timeout auto-stops Colab
        self.clock.advance(35)
        self.assertTrue(self.backend.check_idle())
        self.assertEqual(self.backend.status_dict()["state"], "stopped")
        self.assertTrue(any("stop" in c for c in self.commands))


if __name__ == "__main__":
    unittest.main()
