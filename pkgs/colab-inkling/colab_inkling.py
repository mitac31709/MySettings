#!/usr/bin/env python3
"""On-demand Google Colab Inkling 2 Mini proxy and lifecycle CLI.

Exposes a local OpenAI-compatible HTTP endpoint (default http://127.0.0.1:18924/v1).
- GET /health and GET /v1/models respond immediately without waking Colab.
- Inference requests (/v1/chat/completions, etc.) automatically provision a Colab
  GPU runtime via `google-colab-cli`, bootstrap Ollama + `inkling-2-mini`, open an
  SSH port-forward tunnel (`colab ssh --proxy-mode`), and stream responses back.
- After an idle timeout with no active requests, the tunnel and Colab runtime are
  automatically stopped so compute units are not wasted.
"""

from __future__ import annotations

import argparse
import dataclasses
import http.client
import http.server
import json
import logging
import os
import pathlib
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from typing import Any, Callable

LOG = logging.getLogger("colab-inkling")

HOP_BY_HOP_HEADERS = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailers",
        "transfer-encoding",
        "upgrade",
        "host",
    }
)


DEFAULT_MODEL_ALIASES: dict[str, str] = {
    "inkling-2-mini": "inkling-2-mini",
    "huihui-qwen3.8-27b-abliterated": "hf.co/huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF:Q4_K_M",
    "huihui-ai/Huihui-Qwen3.8-27B-abliterated": "hf.co/huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF:Q4_K_M",
}

EXPOSED_MODELS: tuple[str, ...] = (
    "inkling-2-mini",
    "huihui-qwen3.8-27b-abliterated",
)


def resolve_ollama_model(requested: str | None, default_model: str) -> str:
    if not requested:
        return DEFAULT_MODEL_ALIASES.get(default_model, default_model)
    return DEFAULT_MODEL_ALIASES.get(requested, requested)


@dataclasses.dataclass(frozen=True)
class Config:
    host: str = "127.0.0.1"
    port: int = 18924
    tunnel_port: int = 18925
    remote_ollama_port: int = 11434
    session_name: str = "inkling"
    gpu: str = "L4"
    model: str = "inkling-2-mini"
    context_length: int = 0  # 0 = auto based on Colab GPU VRAM
    idle_timeout: int = 900  # 15 minutes
    idle_check_interval: float = 15.0
    upstream_timeout: float = 600.0
    startup_timeout: float = 420.0
    stop_on_exit: bool = True
    colab_bin: str = ""
    ssh_bin: str = "ssh"
    ssh_keygen_bin: str = "ssh-keygen"
    ssh_key_path: str = ""

    @classmethod
    def from_env(cls) -> "Config":
        def env_int(name: str, default: int) -> int:
            raw = os.environ.get(name, "").strip()
            return int(raw) if raw else default

        def env_float(name: str, default: float) -> float:
            raw = os.environ.get(name, "").strip()
            return float(raw) if raw else default

        def env_bool(name: str, default: bool) -> bool:
            raw = os.environ.get(name, "").strip().lower()
            if not raw:
                return default
            return raw in ("1", "true", "yes", "on")

        return cls(
            host=os.environ.get("COLAB_INKLING_HOST", "127.0.0.1").strip() or "127.0.0.1",
            port=env_int("COLAB_INKLING_PORT", 18924),
            tunnel_port=env_int("COLAB_INKLING_TUNNEL_PORT", 18925),
            remote_ollama_port=env_int("COLAB_INKLING_REMOTE_PORT", 11434),
            session_name=os.environ.get("COLAB_INKLING_SESSION", "inkling").strip() or "inkling",
            gpu=os.environ.get("COLAB_INKLING_GPU", "L4").strip() or "L4",
            model=os.environ.get("COLAB_INKLING_MODEL", "inkling-2-mini").strip() or "inkling-2-mini",
            context_length=env_int("COLAB_INKLING_CONTEXT_LENGTH", 0),
            idle_timeout=env_int("COLAB_INKLING_IDLE_TIMEOUT", 900),
            idle_check_interval=env_float("COLAB_INKLING_IDLE_CHECK_INTERVAL", 15.0),
            upstream_timeout=env_float("COLAB_INKLING_UPSTREAM_TIMEOUT", 600.0),
            startup_timeout=env_float("COLAB_INKLING_STARTUP_TIMEOUT", 420.0),
            stop_on_exit=env_bool("COLAB_INKLING_STOP_ON_EXIT", True),
            colab_bin=os.environ.get("COLAB_INKLING_COLAB_BIN", "").strip(),
            ssh_bin=os.environ.get("COLAB_INKLING_SSH_BIN", "ssh").strip() or "ssh",
            ssh_keygen_bin=os.environ.get("COLAB_INKLING_SSH_KEYGEN_BIN", "ssh-keygen").strip() or "ssh-keygen",
            ssh_key_path=os.environ.get("COLAB_INKLING_SSH_KEY", "").strip(),
        )


def resolve_colab_cmd(cfg: Config) -> list[str]:
    """Return argv prefix to invoke google-colab-cli."""
    if cfg.colab_bin:
        return shlex.split(cfg.colab_bin)
    found = shutil.which("colab")
    if found:
        return [found]
    uvx = shutil.which("uvx")
    if uvx:
        return [uvx, "--from", "google-colab-cli", "colab"]
    raise RuntimeError(
        "google-colab-cli (`colab`) not found on PATH and `uvx` is unavailable. "
        "Install with: uv tool install google-colab-cli"
    )


def build_remote_bootstrap_script(model: str, remote_port: int, context_length: int) -> str:
    """Return a Python script executed inside the Colab runtime via `colab exec`."""
    return f"""import json, os, shutil, subprocess, sys, time, urllib.request

MODEL = {model!r}
PORT = {remote_port!r}
CTX_OVERRIDE = {context_length!r}

def detect_vram_mb():
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip().splitlines()
        return max(int(x.strip()) for x in out if x.strip().isdigit())
    except Exception:
        return 0

def ollama_healthy():
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{{PORT}}/api/tags", timeout=3) as resp:
            if resp.status == 200:
                return json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:
        return None
    return None

if not shutil.which("ollama"):
    print("[colab-inkling] Installing Ollama (ensuring zstd)...", flush=True)
    subprocess.run(
        [
            "bash",
            "-lc",
            "command -v zstd >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq zstd); "
            "curl -fsSL https://ollama.com/install.sh | sh",
        ],
        check=True,
    )

vram_mb = detect_vram_mb()
if CTX_OVERRIDE > 0:
    ctx_len = CTX_OVERRIDE
elif vram_mb >= 38000:
    ctx_len = 65536
elif vram_mb >= 20000:
    ctx_len = 16384
else:
    ctx_len = 8192

def detect_ram_gb():
    try:
        return (os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")) / (1024 ** 3)
    except Exception:
        return 0.0

def choose_models_dir():
    # Colab L4/A100 VMs have 53–83 GiB RAM; using tmpfs avoids 200 MB/s virtual disk I/O
    # during both `ollama pull` and `llama-server` model load into VRAM.
    ram_gb = detect_ram_gb()
    if ram_gb >= 40.0:
        ram_dir = "/tmp/ollama_ram"
        os.makedirs(ram_dir, exist_ok=True)
        mounted = False
        try:
            with open("/proc/mounts", "r", encoding="utf-8") as mf:
                mounted = any(f" {{ram_dir}} tmpfs " in line for line in mf)
        except Exception:
            mounted = False
        if not mounted:
            res = subprocess.run(
                ["mount", "-t", "tmpfs", "-o", "size=40G", "tmpfs", ram_dir],
                capture_output=True,
                text=True,
            )
            mounted = res.returncode == 0
        if mounted:
            return ram_dir
    fallback = "/content/ollama_models"
    os.makedirs(fallback, exist_ok=True)
    return fallback

tags = ollama_healthy()
models_dir = choose_models_dir()
base_env = os.environ.copy()
base_env["OLLAMA_HOST"] = f"127.0.0.1:{{PORT}}"
base_env["OLLAMA_MODELS"] = models_dir
base_env["OLLAMA_NUM_PARALLEL"] = "1"
base_env["OLLAMA_MAX_LOADED_MODELS"] = "1"
base_env["OLLAMA_FLASH_ATTENTION"] = "1"
base_env["OLLAMA_KV_CACHE_TYPE"] = "q8_0"
base_env["OLLAMA_CONTEXT_LENGTH"] = str(ctx_len)
base_env["OLLAMA_KEEP_ALIVE"] = "-1"
base_env["OLLAMA_LOAD_TIMEOUT"] = "10m"

if tags is None:
    print(f"[colab-inkling] Starting ollama serve (VRAM={{vram_mb}}MB, ctx={{ctx_len}}, dir={{models_dir}})...", flush=True)
    log_f = open("/tmp/ollama-serve.log", "ab")
    subprocess.Popen(
        ["ollama", "serve"],
        stdout=log_f,
        stderr=subprocess.STDOUT,
        env=base_env,
        start_new_session=True,
    )
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        tags = ollama_healthy()
        if tags is not None:
            break
        time.sleep(1)
    if tags is None:
        raise RuntimeError("Ollama server failed to start within 60s")

models = [m.get("name", "") for m in (tags or {{}}).get("models", [])]
has_model = any(name == MODEL or name.startswith(MODEL + ":") for name in models)
if not has_model:
    print(f"[colab-inkling] Pulling model {{MODEL}}...", flush=True)
    subprocess.run(["ollama", "pull", MODEL], env=base_env, check=True)

# Kick off model preload into GPU VRAM in background so it overlaps with SSH tunnel setup.
preload_payload = json.dumps({{"model": MODEL, "prompt": "", "keep_alive": -1}})
subprocess.Popen(
    [
        "curl",
        "-sf",
        f"http://127.0.0.1:{{PORT}}/api/generate",
        "-H",
        "Content-Type: application/json",
        "-d",
        preload_payload,
    ],
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
    start_new_session=True,
)

print(f"[colab-inkling] Ready: model={{MODEL}} vram_mb={{vram_mb}} ctx={{ctx_len}}", flush=True)
"""


class ColabBackend:
    """Manages Google Colab runtime, remote Ollama bootstrap, and SSH tunnel."""

    def __init__(
        self,
        cfg: Config,
        *,
        clock: Callable[[], float] = time.monotonic,
        runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
        spawner: Callable[..., subprocess.Popen[Any]] = subprocess.Popen,
    ) -> None:
        self.cfg = cfg
        self._clock = clock
        self._runner = runner
        self._spawner = spawner
        self._lock = threading.RLock()
        self._state = "stopped"  # stopped | starting | running | error
        self._last_error: str | None = None
        self._last_activity: float = 0.0
        self._active_requests: int = 0
        self._tunnel_proc: subprocess.Popen[Any] | None = None
        self._bootstrapped_models: set[str] = set()

    def _ssh_key_path(self) -> pathlib.Path:
        if self.cfg.ssh_key_path:
            return pathlib.Path(self.cfg.ssh_key_path).expanduser()
        return pathlib.Path.home() / ".ssh" / "id_ed25519"

    def ensure_ssh_key(self) -> pathlib.Path:
        key_path = self._ssh_key_path()
        if key_path.exists():
            return key_path
        key_path.parent.mkdir(parents=True, exist_ok=True)
        LOG.info("Generating ED25519 SSH key at %s (Colab rejects RSA keys)", key_path)
        self._runner(
            [self.cfg.ssh_keygen_bin, "-t", "ed25519", "-N", "", "-f", str(key_path)],
            check=True,
            capture_output=True,
            text=True,
        )
        return key_path

    def _run_colab(
        self,
        args: list[str],
        *,
        input_text: str | None = None,
        timeout: float = 120.0,
        check: bool = True,
    ) -> subprocess.CompletedProcess[str]:
        cmd = resolve_colab_cmd(self.cfg) + args
        LOG.debug("Running: %s", shlex.join(cmd))
        env = os.environ.copy()
        env.setdefault("COLAB_CLI_PUBLIC_API", "1")
        return self._runner(
            cmd,
            input=input_text,
            stdin=subprocess.DEVNULL if input_text is None else None,
            env=env,
            text=True,
            capture_output=True,
            timeout=timeout,
            check=check,
        )

    def _session_exists(self) -> bool:
        proc = self._run_colab(["sessions"], timeout=30.0, check=False)
        if proc.returncode != 0:
            return False
        target = self.cfg.session_name
        bracketed = f"[{target}]"
        for line in proc.stdout.splitlines():
            tokens = line.split()
            if target in tokens or bracketed in tokens:
                return True
        return False

    def _probe_tunnel(self, timeout: float = 2.0) -> bool:
        url = f"http://127.0.0.1:{self.cfg.tunnel_port}/v1/models"
        try:
            with urllib.request.urlopen(url, timeout=timeout) as resp:
                return resp.status == 200
        except Exception:
            return False

    def _stop_tunnel_locked(self) -> None:
        proc = self._tunnel_proc
        self._tunnel_proc = None
        if proc is None:
            return
        if proc.poll() is None:
            LOG.info("Stopping SSH tunnel (pid=%s)", proc.pid)
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)

    def _start_tunnel_locked(self, key_path: pathlib.Path) -> None:
        self._stop_tunnel_locked()
        colab_proxy_cmd = shlex.join(
            resolve_colab_cmd(self.cfg) + ["ssh", "--proxy-mode", "-s", self.cfg.session_name]
        )
        ssh_cmd = [
            self.cfg.ssh_bin,
            "-N",
            "-L",
            f"127.0.0.1:{self.cfg.tunnel_port}:127.0.0.1:{self.cfg.remote_ollama_port}",
            "-i",
            str(key_path),
            "-o",
            "IdentitiesOnly=yes",
            "-o",
            f"ProxyCommand={colab_proxy_cmd}",
            "-o",
            "StrictHostKeyChecking=no",
            "-o",
            "UserKnownHostsFile=/dev/null",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "ServerAliveInterval=30",
            "-o",
            "ServerAliveCountMax=3",
            "root@colab-runtime",
        ]
        LOG.info(
            "Starting SSH tunnel 127.0.0.1:%d -> colab:%d (session=%s)",
            self.cfg.tunnel_port,
            self.cfg.remote_ollama_port,
            self.cfg.session_name,
        )
        env = os.environ.copy()
        env.setdefault("COLAB_CLI_PUBLIC_API", "1")
        self._tunnel_proc = self._spawner(
            ssh_cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = self._clock() + 45.0
        while self._clock() < deadline:
            if self._tunnel_proc.poll() is not None:
                err = ""
                if self._tunnel_proc.stderr:
                    err = self._tunnel_proc.stderr.read().strip()
                raise RuntimeError(
                    f"SSH tunnel exited prematurely (code={self._tunnel_proc.returncode}): {err}"
                )
            if self._probe_tunnel(timeout=2.0):
                return
            time.sleep(0.5)
        self._stop_tunnel_locked()
        raise RuntimeError("Timed out waiting for SSH tunnel to reach Colab Ollama server")

    def ensure_ready(self, model: str | None = None) -> None:
        """Ensure Colab GPU session, Ollama + requested model, and SSH tunnel are up."""
        target_model = resolve_ollama_model(model, self.cfg.model)
        with self._lock:
            tunnel_ok = (
                self._tunnel_proc is not None
                and self._tunnel_proc.poll() is None
                and self._probe_tunnel(timeout=2.0)
            )
            if tunnel_ok and target_model in self._bootstrapped_models:
                self._state = "running"
                self._last_activity = self._clock()
                return

            self._state = "starting"
            self._last_error = None
            try:
                key_path = self.ensure_ssh_key()
                if not self._session_exists():
                    LOG.info(
                        "Provisioning Colab runtime (session=%s, gpu=%s)...",
                        self.cfg.session_name,
                        self.cfg.gpu,
                    )
                    self._bootstrapped_models.clear()
                    self._run_colab(
                        ["new", "-s", self.cfg.session_name, "--gpu", self.cfg.gpu],
                        timeout=180.0,
                        check=True,
                    )
                else:
                    LOG.info("Reusing existing Colab session %s", self.cfg.session_name)

                LOG.info("Bootstrapping Ollama and model %s on Colab...", target_model)
                bootstrap_py = build_remote_bootstrap_script(
                    target_model,
                    self.cfg.remote_ollama_port,
                    self.cfg.context_length,
                )
                proc = self._run_colab(
                    [
                        "exec",
                        "-s",
                        self.cfg.session_name,
                        "--timeout",
                        str(int(self.cfg.startup_timeout)),
                    ],
                    input_text=bootstrap_py,
                    timeout=self.cfg.startup_timeout + 30.0,
                    check=True,
                )
                if proc.stdout.strip():
                    for line in proc.stdout.strip().splitlines():
                        LOG.info("remote: %s", line)

                if not tunnel_ok:
                    self._start_tunnel_locked(key_path)
                self._bootstrapped_models.add(target_model)
                self._state = "running"
                self._last_activity = self._clock()
                LOG.info("Colab backend is ready (model=%s)", target_model)
            except subprocess.CalledProcessError as exc:
                detail = (exc.stderr or exc.stdout or str(exc)).strip()
                self._state = "error"
                self._last_error = detail
                self._stop_tunnel_locked()
                raise RuntimeError(f"Colab bootstrap failed: {detail}") from exc
            except Exception as exc:
                self._state = "error"
                self._last_error = str(exc)
                self._stop_tunnel_locked()
                raise

    def stop(self) -> None:
        """Tear down SSH tunnel and stop the Colab session."""
        with self._lock:
            self._stop_tunnel_locked()
            try:
                proc = self._run_colab(["stop", "-s", self.cfg.session_name], timeout=60.0, check=False)
                if proc.returncode == 0:
                    LOG.info("Stopped Colab session %s", self.cfg.session_name)
                else:
                    LOG.debug(
                        "colab stop returned %d: %s",
                        proc.returncode,
                        (proc.stderr or proc.stdout).strip(),
                    )
            except Exception as exc:
                LOG.warning("Failed to stop Colab session cleanly: %s", exc)
            self._state = "stopped"
            self._last_activity = 0.0
            self._bootstrapped_models.clear()

    def begin_request(self) -> None:
        with self._lock:
            self._active_requests += 1
            self._last_activity = self._clock()

    def touch_activity(self) -> None:
        with self._lock:
            self._last_activity = self._clock()

    def end_request(self) -> None:
        with self._lock:
            self._active_requests = max(0, self._active_requests - 1)
            self._last_activity = self._clock()

    def check_idle(self) -> bool:
        """Stop Colab if idle beyond idle_timeout. Returns True if stopped."""
        with self._lock:
            if self._state != "running" or self._active_requests > 0:
                return False
            if self.cfg.idle_timeout <= 0:
                return False
            elapsed = self._clock() - self._last_activity
            if elapsed < self.cfg.idle_timeout:
                return False
            LOG.info(
                "Idle for %.0fs (>= %ds); auto-stopping Colab session %s",
                elapsed,
                self.cfg.idle_timeout,
                self.cfg.session_name,
            )
            self.stop()
            return True

    def status_dict(self) -> dict[str, Any]:
        with self._lock:
            idle_remaining: int | None = None
            if self._state == "running" and self.cfg.idle_timeout > 0:
                if self._active_requests > 0:
                    idle_remaining = self.cfg.idle_timeout
                else:
                    elapsed = self._clock() - self._last_activity
                    idle_remaining = max(0, int(self.cfg.idle_timeout - elapsed))
            return {
                "status": "ok",
                "state": self._state,
                "session": self.cfg.session_name,
                "gpu": self.cfg.gpu,
                "model": self.cfg.model,
                "proxy_url": f"http://{self.cfg.host}:{self.cfg.port}/v1",
                "tunnel_port": self.cfg.tunnel_port,
                "active_requests": self._active_requests,
                "idle_timeout_seconds": self.cfg.idle_timeout,
                "idle_seconds_remaining": idle_remaining,
                "last_error": self._last_error,
            }


class ProxyHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], backend: ColabBackend) -> None:
        self.backend = backend
        super().__init__(server_address, ProxyHandler)


class ProxyHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:
        LOG.info("%s - %s", self.address_string(), format % args)

    def _send_json(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _read_request_body(self) -> bytes:
        length_header = self.headers.get("Content-Length")
        if length_header:
            return self.rfile.read(int(length_header))
        return b""

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        backend: ColabBackend = self.server.backend  # type: ignore[attr-defined]
        if path in ("/health", "/healthz"):
            self._send_json(200, backend.status_dict())
            return
        if path == "/v1/models":
            model_ids = list(dict.fromkeys([backend.cfg.model, *EXPOSED_MODELS]))
            self._send_json(
                200,
                {
                    "object": "list",
                    "data": [
                        {
                            "id": mid,
                            "object": "model",
                            "created": 1763000000,
                            "owned_by": "colab-ondemand",
                        }
                        for mid in model_ids
                    ],
                },
            )
            return
        self._proxy_request("GET")

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0]
        backend: ColabBackend = self.server.backend  # type: ignore[attr-defined]
        if path == "/admin/start":
            try:
                backend.ensure_ready()
                self._send_json(200, backend.status_dict())
            except Exception as exc:
                self._send_json(503, {"error": str(exc), **backend.status_dict()})
            return
        if path == "/admin/stop":
            backend.stop()
            self._send_json(200, backend.status_dict())
            return
        self._proxy_request("POST")

    def do_DELETE(self) -> None:
        self._proxy_request("DELETE")

    def _proxy_request(self, method: str) -> None:
        backend: ColabBackend = self.server.backend  # type: ignore[attr-defined]
        body = self._read_request_body()
        requested_model: str | None = None
        if body and "json" in (self.headers.get("Content-Type") or "").lower():
            try:
                parsed = json.loads(body.decode("utf-8"))
                if isinstance(parsed, dict) and isinstance(parsed.get("model"), str):
                    requested_model = parsed["model"]
                    resolved = resolve_ollama_model(requested_model, backend.cfg.model)
                    if resolved != requested_model:
                        parsed["model"] = resolved
                        body = json.dumps(parsed, ensure_ascii=False).encode("utf-8")
            except (UnicodeDecodeError, json.JSONDecodeError):
                pass
        backend.begin_request()
        conn: http.client.HTTPConnection | None = None
        try:
            try:
                backend.ensure_ready(model=requested_model)
            except Exception as exc:
                LOG.error("Failed to wake Colab backend: %s", exc)
                self._send_json(
                    503,
                    {
                        "error": {
                            "message": f"Failed to start Google Colab Inkling 2 Mini backend: {exc}",
                            "type": "colab_startup_error",
                        }
                    },
                )
                return

            forward_headers = {
                k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP_HEADERS
            }
            forward_headers["Host"] = f"127.0.0.1:{backend.cfg.tunnel_port}"
            if body:
                forward_headers["Content-Length"] = str(len(body))

            conn = http.client.HTTPConnection(
                "127.0.0.1",
                backend.cfg.tunnel_port,
                timeout=backend.cfg.upstream_timeout,
            )
            conn.request(method, self.path, body=body if body else None, headers=forward_headers)
            resp = conn.getresponse()

            self.send_response(resp.status, resp.reason)
            content_length: str | None = None
            for header, value in resp.getheaders():
                low = header.lower()
                if low in HOP_BY_HOP_HEADERS:
                    continue
                if low == "content-length":
                    content_length = value
                self.send_header(header, value)

            use_chunked = content_length is None
            if use_chunked:
                self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()

            while True:
                chunk = resp.read(4096)
                if not chunk:
                    break
                backend.touch_activity()
                if use_chunked:
                    self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                else:
                    self.wfile.write(chunk)
                self.wfile.flush()

            if use_chunked:
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            LOG.debug("Client disconnected while streaming response")
        except (http.client.HTTPException, OSError) as exc:
            LOG.error("Upstream proxy error: %s", exc)
            try:
                self._send_json(
                    502,
                    {
                        "error": {
                            "message": f"Upstream Colab Ollama error: {exc}",
                            "type": "colab_upstream_error",
                        }
                    },
                )
            except OSError:
                pass
        finally:
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass
            backend.end_request()


def _proxy_admin_request(cfg: Config, method: str, path: str, timeout: float = 5.0) -> dict[str, Any] | None:
    url = f"http://{cfg.host}:{cfg.port}{path}"
    req = urllib.request.Request(url, method=method, data=b"" if method == "POST" else None)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, socket.timeout, ConnectionError, OSError):
        return None


def cmd_serve(cfg: Config) -> int:
    backend = ColabBackend(cfg)
    server = ProxyHTTPServer((cfg.host, cfg.port), backend)
    stop_event = threading.Event()

    def watchdog() -> None:
        while not stop_event.wait(cfg.idle_check_interval):
            try:
                backend.check_idle()
            except Exception as exc:
                LOG.warning("Idle watchdog error: %s", exc)

    t = threading.Thread(target=watchdog, name="idle-watchdog", daemon=True)
    t.start()

    def handle_signal(signum: int, _frame: Any) -> None:
        LOG.info("Received signal %d; shutting down...", signum)
        stop_event.set()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, handle_signal)
    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, handle_signal)

    LOG.info(
        "Listening on http://%s:%d/v1 (model=%s, gpu=%s, session=%s, idle=%ds)",
        cfg.host,
        cfg.port,
        cfg.model,
        cfg.gpu,
        cfg.session_name,
        cfg.idle_timeout,
    )
    try:
        server.serve_forever()
    finally:
        stop_event.set()
        server.server_close()
        if cfg.stop_on_exit:
            backend.stop()
        else:
            backend._stop_tunnel_locked()
    return 0


def cmd_start(cfg: Config) -> int:
    res = _proxy_admin_request(cfg, "POST", "/admin/start", timeout=cfg.startup_timeout + 30.0)
    if res is not None:
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return 0 if res.get("state") == "running" else 1
    backend = ColabBackend(cfg)
    backend.ensure_ready()
    print(json.dumps(backend.status_dict(), indent=2, ensure_ascii=False))
    print(
        "Note: proxy daemon is not running; tunnel is only alive while `colab-inkling serve` runs.",
        file=sys.stderr,
    )
    return 0


def cmd_stop(cfg: Config) -> int:
    res = _proxy_admin_request(cfg, "POST", "/admin/stop", timeout=70.0)
    if res is not None:
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return 0
    backend = ColabBackend(cfg)
    backend.stop()
    print(json.dumps(backend.status_dict(), indent=2, ensure_ascii=False))
    return 0


def cmd_status(cfg: Config) -> int:
    res = _proxy_admin_request(cfg, "GET", "/health", timeout=3.0)
    if res is not None:
        print(json.dumps({"proxy": "running", **res}, indent=2, ensure_ascii=False))
        return 0
    print(
        json.dumps(
            {
                "proxy": "stopped",
                "proxy_url": f"http://{cfg.host}:{cfg.port}/v1",
                "session": cfg.session_name,
                "gpu": cfg.gpu,
                "model": cfg.model,
            },
            indent=2,
            ensure_ascii=False,
        )
    )
    return 0


def cmd_auth(cfg: Config) -> int:
    # `colab sessions` initiates local OAuth2 login when no token is cached.
    # (`colab auth` is for GCP auth inside a running VM, not local login.)
    cmd = resolve_colab_cmd(cfg) + ["sessions"]
    LOG.info("Running interactive Colab authentication: %s", shlex.join(cmd))
    proc = subprocess.run(cmd, check=False)
    return proc.returncode


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="colab-inkling",
        description="On-demand Google Colab Inkling 2 Mini proxy and lifecycle manager",
    )
    parser.add_argument("-v", "--verbose", action="store_true", help="Enable debug logging")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve", help="Run the on-demand OpenAI-compatible HTTP proxy")
    sub.add_parser("start", help="Eagerly start Colab GPU + Inkling 2 Mini")
    sub.add_parser("stop", help="Stop SSH tunnel and terminate Colab session")
    sub.add_parser("status", help="Show proxy and Colab session status")
    sub.add_parser("auth", help="Authenticate google-colab-cli interactively")

    args = parser.parse_args(argv)
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    cfg = Config.from_env()

    if args.command == "serve":
        return cmd_serve(cfg)
    if args.command == "start":
        return cmd_start(cfg)
    if args.command == "stop":
        return cmd_stop(cfg)
    if args.command == "status":
        return cmd_status(cfg)
    if args.command == "auth":
        return cmd_auth(cfg)
    return 2


if __name__ == "__main__":
    sys.exit(main())
