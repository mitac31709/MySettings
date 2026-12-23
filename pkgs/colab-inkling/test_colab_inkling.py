#!/usr/bin/env python3
"""Unit tests for colab_inkling llama-server proxy, lazy wake, streaming, and idle auto-stop."""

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
    health_hits = 0

    def log_message(self, format: str, *args: Any) -> None:
        pass

    def do_GET(self) -> None:
        if self.path == "/health":
            FakeUpstreamHandler.health_hits += 1
            body = json.dumps({"status": "ok"}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/v1/models":
            body = json.dumps({"object": "list", "data": [{"id": "inkling-2-mini"}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/api/version":
            body = json.dumps({"version": "0.40.22"}).encode()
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
            for part in (b'data: {"delta":"hi"}\n\n', b"data: [DONE]\n\n"):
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
        FakeUpstreamHandler.health_hits = 0
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeUpstreamHandler)
        self.upstream_port = self.upstream.server_address[1]
        self.upstream_thread = threading.Thread(target=self.upstream.serve_forever, daemon=True)
        self.upstream_thread.start()

        self.tmpdir = tempfile.TemporaryDirectory()
        self.key_path = pathlib.Path(self.tmpdir.name) / "id_ed25519"
        self.key_path.write_text("dummy-key", encoding="utf-8")

        self.clock = FakeClock()
        self.commands: list[list[str]] = []
        self.exec_scripts: list[str] = []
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
                if kwargs.get("input"):
                    self.exec_scripts.append(kwargs["input"])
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
            tunnel_probe_ttl=30.0,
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
        self.backend.pool.close_all()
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
        self.assertEqual(health["backend"], "llama-server")
        self.assertEqual(self.commands, [])

        with urllib.request.urlopen(self._url("/v1/models")) as resp:
            models = json.loads(resp.read().decode())
        ids = [m["id"] for m in models["data"]]
        self.assertIn("inkling-2-mini", ids)
        self.assertIn("huihui-qwen3.8-27b-abliterated", ids)
        self.assertIn("loyal-puli-30b", ids)
        self.assertEqual(self.commands, [])

    def test_bootstrap_script_contains_llama_server_optimizations(self) -> None:
        spec = colab_inkling.resolve_model_spec("inkling-2-mini", "inkling-2-mini")
        script = colab_inkling.build_remote_bootstrap_script(spec, 11434, 0)
        self.assertIn("unslothai/llama.cpp", script)
        self.assertIn("Inkling-2-Mini-UD-Q4_K_M.gguf", script)
        self.assertIn("dspark-Inkling-2-Mini-Q8_0.gguf", script)
        self.assertIn("--cache-reuse", script)
        self.assertIn("--jinja", script)
        self.assertIn("ctx_len = 32768", script)

    def test_alias_model_rewrites_and_switches_on_demand(self) -> None:
        req = urllib.request.Request(
            self._url("/v1/chat/completions"),
            data=json.dumps(
                {"model": "huihui-ai/Huihui-Qwen3.8-27B-abliterated", "messages": []}
            ).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req) as resp:
            data = json.loads(resp.read().decode())
        self.assertEqual(data["model"], "huihui-qwen3.8-27b-abliterated")
        self.assertTrue(
            any("Huihui-Qwen3.8-27B-abliterated-UD-DW-Q4_K_M.gguf" in s for s in self.exec_scripts)
        )
        self.assertTrue(self.backend.send_heartbeat())
        self.backend.stop()
        self.assertFalse(self.backend.send_heartbeat())

    def test_bootstrap_and_remote_watchdog_compile(self) -> None:
        spec = colab_inkling.resolve_model_spec("inkling-2-mini", "inkling-2-mini")
        script = colab_inkling.build_remote_bootstrap_script(
            spec,
            11434,
            0,
            idle_timeout=900,
            disconnect_timeout=180,
            hf_token="hf_test_secret_token",
        )
        compile(script, "bootstrap.py", "exec")
        self.assertIn("HF_TOKEN_ARG = 'hf_test_secret_token'", script)
        # Ensure health/status never exposes hf_token
        self.assertNotIn("hf_token", json.dumps(self.backend.status_dict()))
        # Also verify the embedded watchdog script compiles after f-string evaluation
        ns: dict[str, Any] = {}
        start = script.index("watchdog_code = '''")
        end = script.index("\nwd_pid_file = ", start)
        exec(script[start:end], ns)
        compile(ns["watchdog_code"], "colab_inkling_watchdog.py", "exec")
        self.assertIn("DISCONNECT_TIMEOUT = 180", ns["watchdog_code"])
        self.assertIn("IDLE_TIMEOUT = 900", ns["watchdog_code"])
        self.assertIn("/tmp/llama-server.log", ns["watchdog_code"])
        self.assertIn("TBE_RUNTIME_ADDR", ns["watchdog_code"])
        self.assertIn("runtime.unassign()", ns["watchdog_code"])

    def test_chat_completions_wakes_skips_redundant_probe_streams_and_auto_stops(self) -> None:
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

        # Streaming request within tunnel_probe_ttl skips extra /health probe and `colab new`
        new_count_before = sum(1 for c in self.commands if "new" in c)
        health_hits_before = FakeUpstreamHandler.health_hits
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
        self.assertEqual(FakeUpstreamHandler.health_hits, health_hits_before)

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

    def test_loyal_puli_30b_alias_bootstrap_and_atem_parsing(self) -> None:
        req = urllib.request.Request(
            self._url("/v1/chat/completions"),
            data=json.dumps(
                {"model": "LoyalAI/Loyal-Puli-30B", "messages": [{"role": "user", "content": "hi"}]}
            ).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req) as resp:
            data = json.loads(resp.read().decode())
        self.assertEqual(data["model"], "loyal-puli-30b")
        self.assertEqual(self.backend.status_dict()["backend"], "puli")
        self.assertTrue(any("LoyalAI/Loyal-Puli-30B" in s and "puli_server.py" in s for s in self.exec_scripts))

        spec = colab_inkling.resolve_model_spec("puli", "inkling-2-mini")
        self.assertEqual(spec.model_id, "loyal-puli-30b")
        self.assertEqual(spec.backend, "puli")

        script = colab_inkling.build_remote_bootstrap_script(
            spec,
            11434,
            0,
            idle_timeout=900,
            disconnect_timeout=180,
            hf_token="hf_puli_test",
        )
        compile(script, "puli_bootstrap.py", "exec")

        server_code = colab_inkling._build_remote_puli_server_code()
        compile(server_code, "puli_server.py", "exec")

        ns: dict[str, Any] = {}
        import os as _os
        old_dir = _os.environ.get("PULI_MODEL_DIR")
        _os.environ["PULI_MODEL_DIR"] = "/tmp/dummy-puli"
        try:
            exec(server_code, ns)
        finally:
            if old_dir is None:
                _os.environ.pop("PULI_MODEL_DIR", None)
            else:
                _os.environ["PULI_MODEL_DIR"] = old_dir

        tools = [
            {
                "type": "function",
                "function": {
                    "name": "read_file",
                    "parameters": {
                        "type": "object",
                        "properties": {
                            "path": {"type": "string"},
                            "limit": {"type": "integer"},
                        },
                    },
                },
            }
        ]
        raw = (
            " to=self<|message|>Let me check the file.<|eom|>"
            "<|start|>assistant to=read_file<|message|>"
            '<atem:function_calls>\n<atem:invoke name="read_file">\n'
            '<atem:parameter name="path">007</atem:parameter>\n'
            '<atem:parameter name="limit">42</atem:parameter>\n'
            "</atem:invoke>\n</atem:function_calls><|eot|>"
        )
        parsed = ns["parse_atem_output"](raw, tools=tools)
        self.assertEqual(parsed["reasoning_content"], "Let me check the file.")
        self.assertEqual(parsed["content"], "")
        self.assertEqual(len(parsed["tool_calls"]), 1)
        fn = parsed["tool_calls"][0]["function"]
        self.assertEqual(fn["name"], "read_file")
        self.assertEqual(json.loads(fn["arguments"]), {"path": "007", "limit": 42})

        # Incremental stream parser across split special tokens
        stream_parser = ns["_AtemStreamParser"](tools=tools)
        stream_raw = " to=self<|message|>think<|eom|><|start|>assistant to=user<|message|>Hello world!<|eot|>"
        events: list[tuple[str, Any]] = []
        for i in range(0, len(stream_raw), 3):
            events.extend(stream_parser.feed(stream_raw[i : i + 3]))
        events.extend(stream_parser.flush())
        reasoning = "".join(v for k, v in events if k == "reasoning_content")
        content = "".join(v for k, v in events if k == "content")
        self.assertEqual(reasoning, "think")
        self.assertEqual(content, "Hello world!")

        # normalize_messages turns JSON string tool arguments into dicts for Puli jinja template
        norm = ns["normalize_messages"](
            [
                {
                    "role": "assistant",
                    "tool_calls": [
                        {"id": "c1", "type": "function", "function": {"name": "f", "arguments": '{"a": 1}'}}
                    ],
                }
            ]
        )
        self.assertEqual(norm[0]["tool_calls"][0]["function"]["arguments"], {"a": 1})


if __name__ == "__main__":
    unittest.main()
