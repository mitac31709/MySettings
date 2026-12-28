#!/usr/bin/env python3
"""On-demand Google Colab llama-server proxy and lifecycle CLI.

Exposes a local OpenAI-compatible HTTP endpoint (default http://127.0.0.1:18924/v1).
- GET /health and GET /v1/models respond immediately without waking Colab.
- Inference requests (/v1/chat/completions, etc.) automatically provision a Colab
  GPU runtime via `google-colab-cli`, bootstrap prebuilt Unsloth `llama-server`
  (CUDA 12/13) with GGUF models on tmpfs (when host RAM >= 40 GiB), open an SSH
  port-forward tunnel (`colab ssh --proxy-mode`), and stream SSE responses back
  immediately via `read1` + upstream Keep-Alive pooling.
- After an idle timeout with no active requests, the tunnel and Colab runtime are
  automatically stopped so compute units are not wasted.
"""

from __future__ import annotations

import argparse
import collections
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

DEFAULT_LLAMA_FALLBACK_TAG = "b13146-mix-b2e591c"


@dataclasses.dataclass(frozen=True)
class ModelSpec:
    model_id: str
    hf_repo: str
    gguf_file: str
    draft_gguf: str | None = None
    mmproj_gguf: str | None = None
    backend: str = "llama-server"
    override_tensors: tuple[str, ...] = ()


DEFAULT_MODEL_SPECS: dict[str, ModelSpec] = {
    "inkling-2-mini": ModelSpec(
        model_id="inkling-2-mini",
        hf_repo="unsloth/Inkling-2-Mini-GGUF",
        gguf_file="Inkling-2-Mini-UD-Q4_K_M.gguf",
        draft_gguf="dspark-Inkling-2-Mini-Q8_0.gguf",
        mmproj_gguf="mmproj-BF16.gguf",
    ),
    "huihui-qwen3.8-27b-abliterated": ModelSpec(
        model_id="huihui-qwen3.8-27b-abliterated",
        hf_repo="huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF",
        gguf_file="Huihui-Qwen3.8-27B-abliterated-UD-DW-Q4_K_M.gguf",
        draft_gguf=None,
        mmproj_gguf="mmproj-model-bf16.gguf",
    ),
    "loyal-puli-30b": ModelSpec(
        model_id="loyal-puli-30b",
        hf_repo="LoyalAI/Loyal-Puli-30B",
        gguf_file="",
        backend="puli",
    ),
    "qwen3.5-9b": ModelSpec(
        model_id="qwen3.5-9b",
        hf_repo="unsloth/Qwen3.5-9B-GGUF",
        gguf_file="Qwen3.5-9B-Q4_K_M.gguf",
        draft_gguf=None,
        mmproj_gguf=None,
    ),
    "qwen4-35b-a3b": ModelSpec(
        model_id="qwen4-35b-a3b",
        hf_repo="unsloth/Qwen4-35B-A3B-GGUF",
        gguf_file="UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf",
        draft_gguf=None,
        mmproj_gguf="mmproj-BF16.gguf",
        override_tensors=("per_layer_token_embd=CPU",),
    ),
}

MODEL_ALIASES: dict[str, str] = {
    "inkling-2-mini": "inkling-2-mini",
    "huihui-qwen3.8-27b-abliterated": "huihui-qwen3.8-27b-abliterated",
    "huihui-ai/Huihui-Qwen3.8-27B-abliterated": "huihui-qwen3.8-27b-abliterated",
    "loyal-puli-30b": "loyal-puli-30b",
    "LoyalAI/Loyal-Puli-30B": "loyal-puli-30b",
    "loyalai/loyal-puli-30b": "loyal-puli-30b",
    "puli": "loyal-puli-30b",
    "qwen3.5-9b": "qwen3.5-9b",
    "unsloth/Qwen3.5-9B-GGUF": "qwen3.5-9b",
    "qwen4-35b-a3b": "qwen4-35b-a3b",
    "unsloth/Qwen4-35B-A3B-GGUF": "qwen4-35b-a3b",
}

EXPOSED_MODELS: tuple[str, ...] = (
    "inkling-2-mini",
    "huihui-qwen3.8-27b-abliterated",
    "loyal-puli-30b",
    "qwen3.5-9b",
    "qwen4-35b-a3b",
)


def resolve_model_spec(requested: str | None, default_model: str) -> ModelSpec:
    """Resolve a requested model name into a ModelSpec.

    Supports known aliases as well as direct `org/repo:file.gguf` specs.
    """
    raw = (requested or default_model).strip() or default_model
    canonical = MODEL_ALIASES.get(raw, raw)
    if canonical in DEFAULT_MODEL_SPECS:
        return DEFAULT_MODEL_SPECS[canonical]
    if ":" in canonical and "/" in canonical.split(":", 1)[0]:
        repo, gguf = canonical.split(":", 1)
        repo = repo.removeprefix("hf.co/").strip("/")
        return ModelSpec(model_id=canonical, hf_repo=repo, gguf_file=gguf.strip())
    return DEFAULT_MODEL_SPECS[MODEL_ALIASES.get(default_model, "inkling-2-mini")]


@dataclasses.dataclass(frozen=True)
class Config:
    host: str = "127.0.0.1"
    port: int = 18924
    tunnel_port: int = 18925
    remote_server_port: int = 11434
    session_name: str = "inkling"
    gpu: str = "L4"
    model: str = "inkling-2-mini"
    context_length: int = 0  # 0 = auto based on Colab GPU VRAM (32K on L4, 64K on A100+)
    kv_cache_type: str = "q8_0"
    parallel: int = 1
    reasoning_budget: int = -1  # <0 = model default, 0 = disable thinking
    enable_draft: bool = True
    enable_vision: bool = True
    llama_tag: str = "latest"  # "latest" or pinned tag like "b13146-mix-b2e591c"
    idle_timeout: int = 900  # 15 minutes
    disconnect_timeout: int = 180  # 3 minutes without laptop heartbeat -> Colab self-unassigns
    idle_check_interval: float = 15.0
    tunnel_probe_ttl: float = 30.0  # optimistic skip window for /health probe
    upstream_timeout: float = 600.0
    startup_timeout: float = 420.0
    session_timeout: float = 600.0  # `colab new` runtime allocation can take minutes
    stop_on_exit: bool = True
    colab_bin: str = ""
    ssh_bin: str = "ssh"
    ssh_keygen_bin: str = "ssh-keygen"
    ssh_key_path: str = ""
    hf_token: str = ""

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

        hf_token = (
            os.environ.get("COLAB_INKLING_HF_TOKEN", "").strip()
            or os.environ.get("HF_TOKEN", "").strip()
        )
        if not hf_token:
            token_file = pathlib.Path.home() / ".cache" / "huggingface" / "token"
            try:
                if token_file.is_file():
                    hf_token = token_file.read_text(encoding="utf-8").strip()
            except OSError:
                pass

        return cls(
            host=os.environ.get("COLAB_INKLING_HOST", "127.0.0.1").strip() or "127.0.0.1",
            port=env_int("COLAB_INKLING_PORT", 18924),
            tunnel_port=env_int("COLAB_INKLING_TUNNEL_PORT", 18925),
            remote_server_port=env_int("COLAB_INKLING_REMOTE_PORT", 11434),
            session_name=os.environ.get("COLAB_INKLING_SESSION", "inkling").strip() or "inkling",
            gpu=os.environ.get("COLAB_INKLING_GPU", "L4").strip() or "L4",
            model=os.environ.get("COLAB_INKLING_MODEL", "inkling-2-mini").strip() or "inkling-2-mini",
            context_length=env_int("COLAB_INKLING_CONTEXT_LENGTH", 0),
            kv_cache_type=os.environ.get("COLAB_INKLING_KV_CACHE_TYPE", "q8_0").strip() or "q8_0",
            parallel=max(1, env_int("COLAB_INKLING_PARALLEL", 1)),
            reasoning_budget=env_int("COLAB_INKLING_REASONING_BUDGET", -1),
            enable_draft=env_bool("COLAB_INKLING_ENABLE_DRAFT", True),
            enable_vision=env_bool("COLAB_INKLING_ENABLE_VISION", True),
            llama_tag=os.environ.get("COLAB_INKLING_LLAMA_TAG", "latest").strip() or "latest",
            idle_timeout=env_int("COLAB_INKLING_IDLE_TIMEOUT", 900),
            disconnect_timeout=env_int("COLAB_INKLING_DISCONNECT_TIMEOUT", 180),
            idle_check_interval=env_float("COLAB_INKLING_IDLE_CHECK_INTERVAL", 15.0),
            tunnel_probe_ttl=env_float("COLAB_INKLING_TUNNEL_PROBE_TTL", 30.0),
            upstream_timeout=env_float("COLAB_INKLING_UPSTREAM_TIMEOUT", 600.0),
            startup_timeout=env_float("COLAB_INKLING_STARTUP_TIMEOUT", 420.0),
            session_timeout=env_float("COLAB_INKLING_SESSION_TIMEOUT", 600.0),
            stop_on_exit=env_bool("COLAB_INKLING_STOP_ON_EXIT", True),
            colab_bin=os.environ.get("COLAB_INKLING_COLAB_BIN", "").strip(),
            ssh_bin=os.environ.get("COLAB_INKLING_SSH_BIN", "ssh").strip() or "ssh",
            ssh_keygen_bin=os.environ.get("COLAB_INKLING_SSH_KEYGEN_BIN", "ssh-keygen").strip() or "ssh-keygen",
            ssh_key_path=os.environ.get("COLAB_INKLING_SSH_KEY", "").strip(),
            hf_token=hf_token,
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


def _build_remote_puli_server_code() -> str:
    """Return the standalone OpenAI-compatible HTTP server for Loyal Puli 30B on CUDA."""
    return r'''#!/usr/bin/env python3
"""OpenAI-compatible HTTP server wrapping LoyalAI/Loyal-Puli-30B packed CUDA runner."""

import http.server
import json
import os
import re
import sys
import threading
import time
import uuid

MODEL_DIR = os.environ["PULI_MODEL_DIR"]
MODEL_ID = os.environ.get("PULI_MODEL_ID", "loyal-puli-30b")
PORT = int(os.environ.get("PULI_PORT", "11434"))
CTX_LEN = int(os.environ.get("PULI_CTX_LEN", "32768"))
PREFILL_CHUNK = int(os.environ.get("PULI_PREFILL", "1024"))

_INVOKE_RE = re.compile(
    r'<atem:invoke\s+name="([^"]+)">(.*?)</atem:invoke>',
    re.DOTALL,
)
_PARAM_RE = re.compile(
    r'<atem:parameter\s+name="([^"]+)">(.*?)</atem:parameter>',
    re.DOTALL,
)
_CHANNEL_RE = re.compile(
    r"(?:^|<\|start\|>assistant)\s*to=([^\s<]+)<\|message\|>(.*?)(?=<\|eom\|>|<\|eot\|>|<\|end_of_text\|>|\Z)",
    re.DOTALL,
)
_SPECIAL_MARKERS = ("<|eom|>", "<|eot|>", "<|end_of_text|>", "<|start|>")


def _param_type_map(tools):
    out = {}
    if not tools:
        return out
    for tool in tools:
        fn = tool.get("function", tool) if isinstance(tool, dict) else {}
        name = fn.get("name")
        params = fn.get("parameters") or {}
        props = params.get("properties") if isinstance(params, dict) else None
        if name and isinstance(props, dict):
            out[name] = {
                k: v.get("type") for k, v in props.items() if isinstance(v, dict)
            }
    return out


def parse_atem_tool_calls(body, tools=None):
    type_map = _param_type_map(tools)
    calls = []
    for inv in _INVOKE_RE.finditer(body):
        fn_name = inv.group(1).strip()
        inner = inv.group(2)
        fn_types = type_map.get(fn_name, {})
        args = {}
        for pm in _PARAM_RE.finditer(inner):
            pname = pm.group(1)
            raw_val = pm.group(2)
            expected = fn_types.get(pname)
            if expected == "string":
                args[pname] = raw_val
            else:
                stripped = raw_val.strip()
                try:
                    args[pname] = json.loads(stripped)
                except Exception:
                    args[pname] = raw_val
        calls.append(
            {
                "id": f"call_{uuid.uuid4().hex[:12]}",
                "type": "function",
                "function": {
                    "name": fn_name,
                    "arguments": json.dumps(args, ensure_ascii=False),
                },
            }
        )
    return calls


def parse_atem_output(raw, tools=None):
    reasoning_parts = []
    content_parts = []
    tool_calls = []
    matched = False
    for m in _CHANNEL_RE.finditer(raw):
        matched = True
        recipient = m.group(1).strip()
        body = m.group(2)
        if recipient == "self":
            if body:
                reasoning_parts.append(body)
        elif recipient == "user":
            if body:
                content_parts.append(body)
        else:
            parsed = parse_atem_tool_calls(body, tools=tools)
            if parsed:
                tool_calls.extend(parsed)
            elif body.strip():
                content_parts.append(body)
    if not matched:
        cleaned = raw
        for tok in _SPECIAL_MARKERS:
            cleaned = cleaned.replace(tok, "")
        content_parts.append(cleaned)
    return {
        "reasoning_content": "\n".join(reasoning_parts) if reasoning_parts else None,
        "content": "".join(content_parts),
        "tool_calls": tool_calls,
    }


def normalize_messages(messages):
    normalized = []
    for msg in messages or []:
        if not isinstance(msg, dict):
            continue
        item = dict(msg)
        if not item.get("reasoning_content") and item.get("reasoning"):
            item["reasoning_content"] = item["reasoning"]
        if item.get("tool_calls"):
            fixed_calls = []
            for tc in item["tool_calls"]:
                if not isinstance(tc, dict):
                    continue
                tc_copy = dict(tc)
                fn = dict(tc_copy.get("function") or {})
                args = fn.get("arguments")
                if isinstance(args, str):
                    try:
                        parsed = json.loads(args) if args.strip() else {}
                        fn["arguments"] = parsed if isinstance(parsed, dict) else {"value": parsed}
                    except Exception:
                        fn["arguments"] = {"raw": args}
                elif args is None:
                    fn["arguments"] = {}
                tc_copy["function"] = fn
                fixed_calls.append(tc_copy)
            item["tool_calls"] = fixed_calls
        normalized.append(item)
    return normalized


def resolve_strength(req_body):
    effort = req_body.get("reasoning_effort")
    if not effort and isinstance(req_body.get("reasoning"), dict):
        effort = req_body["reasoning"].get("effort")
    if isinstance(effort, str):
        low = effort.strip().lower()
        if low in ("low", "medium", "high", "xhigh"):
            return low
        if low in ("minimal", "none"):
            return "low"
    return "low"


class _AtemStreamParser:
    """Incremental parser for Muse Glimmer ATEM channels during token streaming."""

    def __init__(self, tools=None):
        self.tools = tools
        self.state = "header"  # header | body
        self.channel = "user"
        self.buf = ""
        self.tool_buf = ""
        self.tool_calls = []

    def _emit_events(self, text):
        if not text:
            return []
        if self.channel == "self":
            return [("reasoning_content", text)]
        if self.channel == "user":
            return [("content", text)]
        self.tool_buf += text
        return []

    def _finish_channel(self):
        events = []
        if self.channel not in ("self", "user") and self.tool_buf:
            calls = parse_atem_tool_calls(self.tool_buf, tools=self.tools)
            if calls:
                self.tool_calls.extend(calls)
                events.append(("tool_calls", calls))
            elif self.tool_buf.strip():
                events.append(("content", self.tool_buf))
            self.tool_buf = ""
        return events

    def feed(self, chunk):
        self.buf += chunk
        events = []
        while self.buf:
            if self.state == "header":
                msg_idx = self.buf.find("<|message|>")
                if msg_idx == -1:
                    if len(self.buf) > 96 and "to=" not in self.buf:
                        self.channel = "user"
                        self.state = "body"
                        continue
                    break
                header = self.buf[:msg_idx]
                self.buf = self.buf[msg_idx + len("<|message|>"):]
                m = re.search(r"to=([^\s<]+)", header)
                self.channel = m.group(1).strip() if m else "user"
                self.state = "body"
            else:
                stop_pos = -1
                stop_tok = ""
                for tok in ("<|eom|>", "<|eot|>", "<|end_of_text|>"):
                    idx = self.buf.find(tok)
                    if idx != -1 and (stop_pos == -1 or idx < stop_pos):
                        stop_pos = idx
                        stop_tok = tok
                if stop_pos != -1:
                    events.extend(self._emit_events(self.buf[:stop_pos]))
                    events.extend(self._finish_channel())
                    self.buf = self.buf[stop_pos + len(stop_tok):]
                    self.state = "header"
                    continue
                lt_idx = self.buf.rfind("<")
                if lt_idx != -1:
                    tail = self.buf[lt_idx:]
                    if (tail == "<" or tail.startswith("<|")) and len(tail) < 16:
                        safe = self.buf[:lt_idx]
                        self.buf = tail
                        events.extend(self._emit_events(safe))
                        break
                safe = self.buf
                self.buf = ""
                events.extend(self._emit_events(safe))
                break
        return events

    def flush(self):
        events = []
        if self.state == "body" and self.buf:
            events.extend(self._emit_events(self.buf))
            self.buf = ""
        events.extend(self._finish_channel())
        return events


def main():
    os.chdir(MODEL_DIR)
    if MODEL_DIR not in sys.path:
        sys.path.insert(0, MODEL_DIR)

    import torch
    from transformers import AutoTokenizer
    import chat as puli_chat
    from streaming import Stream

    print(f"[puli-server] Loading tokenizer and packed weights from {MODEL_DIR}...", flush=True)
    tokenizer = AutoTokenizer.from_pretrained(MODEL_DIR, local_files_only=True)
    model, head = puli_chat.load()
    infer_lock = threading.Lock()
    max_ctx = min(CTX_LEN, int(model.config.max_position_embeddings))
    print(f"[puli-server] Loaded {MODEL_ID} on CUDA (max_ctx={max_ctx})", flush=True)

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            print(f"[puli-server] {self.address_string()} - {fmt % args}", flush=True)

        def _send_json(self, status, payload):
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path in ("/health", "/healthz"):
                self._send_json(200, {"status": "ok", "model": MODEL_ID, "backend": "puli"})
                return
            if path == "/v1/models":
                self._send_json(
                    200,
                    {
                        "object": "list",
                        "data": [
                            {
                                "id": MODEL_ID,
                                "object": "model",
                                "created": int(time.time()),
                                "owned_by": "loyal-ai",
                            }
                        ],
                    },
                )
                return
            self._send_json(404, {"error": {"message": f"Not found: {path}"}})

        def do_POST(self):
            path = self.path.split("?", 1)[0]
            if path != "/v1/chat/completions":
                self._send_json(404, {"error": {"message": f"Not found: {path}"}})
                return
            length = int(self.headers.get("Content-Length", "0"))
            raw_body = self.rfile.read(length) if length > 0 else b"{}"
            try:
                req = json.loads(raw_body.decode("utf-8"))
            except Exception as exc:
                self._send_json(400, {"error": {"message": f"Invalid JSON: {exc}"}})
                return

            messages = normalize_messages(req.get("messages"))
            tools = req.get("tools") or None
            strength = resolve_strength(req)
            stream_mode = bool(req.get("stream", False))
            req_max = req.get("max_completion_tokens") or req.get("max_tokens") or 4096
            try:
                req_max = int(req_max)
            except Exception:
                req_max = 4096

            tmpl_kwargs = {
                "tokenize": True,
                "return_dict": False,
                "reasoning_strength": strength,
                "add_generation_prompt": True,
            }
            if tools:
                tmpl_kwargs["tools"] = tools

            try:
                prompt_ids = tokenizer.apply_chat_template(messages, **tmpl_kwargs)
            except Exception as exc:
                self._send_json(400, {"error": {"message": f"Chat template error: {exc}"}})
                return

            prompt_len = len(prompt_ids)
            free = max_ctx - prompt_len
            if free <= 0:
                self._send_json(
                    400,
                    {"error": {"message": f"Prompt ({prompt_len} tokens) exceeds context window ({max_ctx})"}},
                )
                return
            budget = max(1, min(req_max, free))
            cmpl_id = f"chatcmpl-{uuid.uuid4().hex[:16]}"
            created = int(time.time())

            if stream_mode:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()

                def send_sse(payload):
                    data = f"data: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8")
                    self.wfile.write(data)
                    self.wfile.flush()

                send_sse(
                    {
                        "id": cmpl_id,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": MODEL_ID,
                        "choices": [{"index": 0, "delta": {"role": "assistant"}, "finish_reason": None}],
                    }
                )

                parser = _AtemStreamParser(tools=tools)
                gen_tokens = []
                prev_text = ""
                tool_idx = 0
                with infer_lock:
                    ids_t = torch.tensor([prompt_ids], device="cuda")
                    st = Stream(model, head, prompt_len + budget)
                    for tok in st.generate(ids_t, budget, PREFILL_CHUNK, recover=False):
                        gen_tokens.append(tok)
                        full_text = tokenizer.decode(gen_tokens, skip_special_tokens=False)
                        piece = full_text[len(prev_text):]
                        prev_text = full_text
                        if not piece:
                            continue
                        for kind, val in parser.feed(piece):
                            if kind == "tool_calls":
                                tc_deltas = []
                                for tc in val:
                                    tc_deltas.append({"index": tool_idx, **tc})
                                    tool_idx += 1
                                send_sse(
                                    {
                                        "id": cmpl_id,
                                        "object": "chat.completion.chunk",
                                        "created": created,
                                        "model": MODEL_ID,
                                        "choices": [{"index": 0, "delta": {"tool_calls": tc_deltas}, "finish_reason": None}],
                                    }
                                )
                            else:
                                send_sse(
                                    {
                                        "id": cmpl_id,
                                        "object": "chat.completion.chunk",
                                        "created": created,
                                        "model": MODEL_ID,
                                        "choices": [{"index": 0, "delta": {kind: val}, "finish_reason": None}],
                                    }
                                )
                    for kind, val in parser.flush():
                        if kind == "tool_calls":
                            tc_deltas = []
                            for tc in val:
                                tc_deltas.append({"index": tool_idx, **tc})
                                tool_idx += 1
                            send_sse(
                                {
                                    "id": cmpl_id,
                                    "object": "chat.completion.chunk",
                                    "created": created,
                                    "model": MODEL_ID,
                                    "choices": [{"index": 0, "delta": {"tool_calls": tc_deltas}, "finish_reason": None}],
                                }
                            )
                        else:
                            send_sse(
                                {
                                    "id": cmpl_id,
                                    "object": "chat.completion.chunk",
                                    "created": created,
                                    "model": MODEL_ID,
                                    "choices": [{"index": 0, "delta": {kind: val}, "finish_reason": None}],
                                }
                            )

                finish_reason = "tool_calls" if parser.tool_calls else ("length" if len(gen_tokens) >= budget else "stop")
                send_sse(
                    {
                        "id": cmpl_id,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": MODEL_ID,
                        "choices": [{"index": 0, "delta": {}, "finish_reason": finish_reason}],
                        "usage": {
                            "prompt_tokens": prompt_len,
                            "completion_tokens": len(gen_tokens),
                            "total_tokens": prompt_len + len(gen_tokens),
                        },
                    }
                )
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return

            with infer_lock:
                ids_t = torch.tensor([prompt_ids], device="cuda")
                st = Stream(model, head, prompt_len + budget)
                gen_tokens = list(st.generate(ids_t, budget, PREFILL_CHUNK, recover=True))

            raw_out = tokenizer.decode(gen_tokens, skip_special_tokens=False)
            parsed = parse_atem_output(raw_out, tools=tools)
            msg_out = {
                "role": "assistant",
                "content": parsed["content"] if parsed["content"] or not parsed["tool_calls"] else None,
            }
            if parsed["reasoning_content"]:
                msg_out["reasoning_content"] = parsed["reasoning_content"]
            if parsed["tool_calls"]:
                msg_out["tool_calls"] = parsed["tool_calls"]
            finish_reason = "tool_calls" if parsed["tool_calls"] else ("length" if len(gen_tokens) >= budget else "stop")
            self._send_json(
                200,
                {
                    "id": cmpl_id,
                    "object": "chat.completion",
                    "created": created,
                    "model": MODEL_ID,
                    "choices": [{"index": 0, "message": msg_out, "finish_reason": finish_reason}],
                    "usage": {
                        "prompt_tokens": prompt_len,
                        "completion_tokens": len(gen_tokens),
                        "total_tokens": prompt_len + len(gen_tokens),
                    },
                },
            )

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    srv.daemon_threads = True
    print(f"[puli-server] Listening on http://127.0.0.1:{PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
'''


def _build_remote_puli_bootstrap_script(
    spec: ModelSpec,
    remote_port: int,
    context_length: int,
    *,
    idle_timeout: int = 900,
    disconnect_timeout: int = 180,
    hf_token: str = "",
) -> str:
    """Return a Python script that bootstraps Loyal Puli 30B packed CUDA server on Colab."""
    server_code = _build_remote_puli_server_code()
    return f"""import json, os, shutil, signal, subprocess, sys, time, urllib.request

MODEL_ID = {spec.model_id!r}
HF_REPO = {spec.hf_repo!r}
PORT = {remote_port!r}
CTX_OVERRIDE = {context_length!r}
IDLE_TIMEOUT = {idle_timeout!r}
DISCONNECT_TIMEOUT = {disconnect_timeout!r}
HF_TOKEN_ARG = {hf_token!r}

PID_FILE = "/tmp/llama-server.pid"
STATE_FILE = "/tmp/llama-current-model.json"
LOG_FILE = "/tmp/llama-server.log"
SERVER_SCRIPT = "/tmp/puli_server.py"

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

def detect_ram_gb():
    try:
        return (os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")) / (1024 ** 3)
    except Exception:
        return 0.0

def choose_models_dir():
    ram_gb = detect_ram_gb()
    if ram_gb >= 40.0:
        ram_dir = "/tmp/llama_models"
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
            return ram_dir, True
    fallback = "/content/llama_models"
    os.makedirs(fallback, exist_ok=True)
    return fallback, False

def server_health():
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{{PORT}}/health", timeout=2) as resp:
            if resp.status == 200:
                return json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:
        return None
    return None

def current_state():
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None

def stop_existing_server():
    if os.path.exists(PID_FILE):
        try:
            pid = int(open(PID_FILE, "r", encoding="utf-8").read().strip())
            os.kill(pid, signal.SIGTERM)
            for _ in range(20):
                try:
                    os.kill(pid, 0)
                    time.sleep(0.25)
                except OSError:
                    break
            else:
                os.kill(pid, signal.SIGKILL)
        except Exception:
            pass
        try:
            os.remove(PID_FILE)
        except OSError:
            pass

def prune_gguf_if_low(models_dir):
    usage = shutil.disk_usage(models_dir)
    if usage.free / (1024 ** 3) >= 15.0:
        return
    for name in os.listdir(models_dir):
        if name.endswith(".gguf"):
            try:
                os.remove(os.path.join(models_dir, name))
                print(f"[colab-inkling] Pruned {{name}} to make room for Loyal Puli 30B", flush=True)
            except OSError:
                pass

def ensure_puli_deps():
    check_code = "import torch, triton, safetensors, huggingface_hub; from transformers.models.muse_glimmer.modeling_muse_glimmer import MuseGlimmerTextModel"
    if subprocess.run([sys.executable, "-c", check_code], capture_output=True).returncode == 0:
        return
    print("[colab-inkling] Installing/upgrading transformers & safetensors for Muse Glimmer...", flush=True)
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "-q", "--upgrade", "transformers", "safetensors", "huggingface_hub"],
        check=False,
    )
    if subprocess.run([sys.executable, "-c", check_code], capture_output=True).returncode == 0:
        return
    print("[colab-inkling] Installing transformers from git main for muse_glimmer support...", flush=True)
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "-q", "--upgrade", "git+https://github.com/huggingface/transformers.git"],
        check=True,
    )
    subprocess.run([sys.executable, "-c", check_code], check=True)

def ensure_puli_weights(models_dir):
    dest = os.path.join(models_dir, "Loyal-Puli-30B")
    markers = ("chat.py", "embedding.st", "head.st", "scales.st", "layer-51.st")
    if all(os.path.exists(os.path.join(dest, m)) for m in markers):
        return dest
    os.makedirs(dest, exist_ok=True)
    print(f"[colab-inkling] Downloading {{HF_REPO}} (~6.9 GB) to {{dest}}...", flush=True)
    os.environ.setdefault("HF_XET_HIGH_PERFORMANCE", "1")
    os.environ.setdefault("HF_HUB_DISABLE_IMPLICIT_TOKEN", "1")
    hf_tok = HF_TOKEN_ARG or os.environ.get("HF_TOKEN") or False
    from huggingface_hub import snapshot_download
    snapshot_download(repo_id=HF_REPO, local_dir=dest, token=hf_tok)
    return dest

# Fast-path: if puli server is already healthy and serving the exact requested model, skip.
st = current_state()
if st and st.get("model_id") == MODEL_ID and st.get("backend") == "puli" and server_health() is not None:
    print(f"[colab-inkling] Already running: model={{MODEL_ID}} backend=puli ctx={{st.get('ctx_len')}}", flush=True)
    sys.exit(0)

vram_mb = detect_vram_mb()
if CTX_OVERRIDE > 0:
    ctx_len = CTX_OVERRIDE
elif vram_mb >= 38000:
    ctx_len = 65536
elif vram_mb >= 20000:
    ctx_len = 32768
else:
    ctx_len = 16384

models_dir, is_tmpfs = choose_models_dir()
prune_gguf_if_low(models_dir)
ensure_puli_deps()
puli_dir = ensure_puli_weights(models_dir)

stop_existing_server()

server_code = {server_code!r}
with open(SERVER_SCRIPT, "w", encoding="utf-8") as sf:
    sf.write(server_code)
os.chmod(SERVER_SCRIPT, 0o755)

env = os.environ.copy()
env["PULI_MODEL_DIR"] = puli_dir
env["PULI_MODEL_ID"] = MODEL_ID
env["PULI_PORT"] = str(PORT)
env["PULI_CTX_LEN"] = str(ctx_len)

print(
    f"[colab-inkling] Starting Loyal Puli 30B server (model={{MODEL_ID}}, VRAM={{vram_mb}}MB, ctx={{ctx_len}}, tmpfs={{is_tmpfs}})...",
    flush=True,
)
log_f = open(LOG_FILE, "ab")
proc = subprocess.Popen(
    [sys.executable, SERVER_SCRIPT],
    stdout=log_f,
    stderr=subprocess.STDOUT,
    env=env,
    start_new_session=True,
)
with open(PID_FILE, "w", encoding="utf-8") as pf:
    pf.write(str(proc.pid))

deadline = time.monotonic() + 240
ready = False
while time.monotonic() < deadline:
    if proc.poll() is not None:
        tail = open(LOG_FILE, "r", encoding="utf-8", errors="replace").read()[-2000:]
        raise RuntimeError(f"puli_server exited prematurely (code={{proc.returncode}}): {{tail}}")
    if server_health() is not None:
        ready = True
        break
    time.sleep(0.5)

if not ready:
    raise RuntimeError("puli_server did not become healthy within 240s")

with open(STATE_FILE, "w", encoding="utf-8") as sf:
    json.dump({{"model_id": MODEL_ID, "backend": "puli", "gguf_file": "", "ctx_len": ctx_len}}, sf)

watchdog_code = '''import os, sys, time, urllib.request

LOG_PATH = "/tmp/llama-server.log"
OUT_LOG = "/tmp/colab-inkling-watchdog.log"
DISCONNECT_TIMEOUT = {disconnect_timeout!r}
IDLE_TIMEOUT = {idle_timeout!r}

def log(msg):
    with open(OUT_LOG, "a", encoding="utf-8") as f:
        f.write(f"{{time.strftime('%Y-%m-%d %H:%M:%S')}} {{msg}}\\\\n")

def unassign_runtime(reason):
    log(f"Triggering self-unassign: {{reason}}")
    tbe = os.environ.get("TBE_RUNTIME_ADDR", "").strip()
    if tbe:
        try:
            req = urllib.request.Request(f"http://{{tbe}}/unassign", method="POST", data=b"")
            with urllib.request.urlopen(req, timeout=10) as resp:
                log(f"TBE_RUNTIME_ADDR /unassign -> HTTP {{resp.status}}")
        except Exception as exc:
            log(f"TBE_RUNTIME_ADDR /unassign error: {{exc}}")
    try:
        from google.colab import runtime
        runtime.unassign()
        log("google.colab.runtime.unassign() called")
    except Exception as exc:
        log(f"google.colab.runtime.unassign() error: {{exc}}")

now = time.monotonic()
last_heartbeat = now
last_inference = now
pos = os.path.getsize(LOG_PATH) if os.path.exists(LOG_PATH) else 0
log(f"Watchdog started (disconnect={{DISCONNECT_TIMEOUT}}s, idle={{IDLE_TIMEOUT}}s, tbe={{os.environ.get('TBE_RUNTIME_ADDR', '')}})")

while True:
    time.sleep(5)
    now = time.monotonic()
    try:
        if os.path.exists(LOG_PATH):
            size = os.path.getsize(LOG_PATH)
            if size < pos:
                pos = 0
            if size > pos:
                with open(LOG_PATH, "r", encoding="utf-8", errors="replace") as f:
                    f.seek(pos)
                    chunk = f.read()
                    pos = f.tell()
                for line in chunk.splitlines():
                    if 'GET /health' in line or 'GET /v1/models' in line:
                        last_heartbeat = now
                    elif 'POST ' in line or 'slot ' in line or 'processing task' in line:
                        last_heartbeat = now
                        last_inference = now
    except Exception as exc:
        log(f"log read error: {{exc}}")

    if DISCONNECT_TIMEOUT > 0 and (now - last_heartbeat) >= DISCONNECT_TIMEOUT:
        unassign_runtime(f"no laptop heartbeat for {{int(now - last_heartbeat)}}s (>= {{DISCONNECT_TIMEOUT}}s)")
        sys.exit(0)
    if IDLE_TIMEOUT > 0 and (now - last_inference) >= (IDLE_TIMEOUT + 60):
        unassign_runtime(f"no inference activity for {{int(now - last_inference)}}s (>= {{IDLE_TIMEOUT + 60}}s)")
        sys.exit(0)
'''

wd_pid_file = "/tmp/colab-inkling-watchdog.pid"
if os.path.exists(wd_pid_file):
    try:
        old_wd_pid = int(open(wd_pid_file, "r", encoding="utf-8").read().strip())
        os.kill(old_wd_pid, signal.SIGTERM)
    except Exception:
        pass
with open("/tmp/colab_inkling_watchdog.py", "w", encoding="utf-8") as wf:
    wf.write(watchdog_code)
wd_proc = subprocess.Popen(
    [sys.executable, "/tmp/colab_inkling_watchdog.py"],
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
    env=os.environ.copy(),
    start_new_session=True,
)
with open(wd_pid_file, "w", encoding="utf-8") as pf:
    pf.write(str(wd_proc.pid))

try:
    used = subprocess.check_output(
        ["nvidia-smi", "--query-gpu=memory.used,memory.total", "--format=csv,noheader"],
        text=True,
        stderr=subprocess.DEVNULL,
    ).strip()
    print(f"[colab-inkling] GPU VRAM: {{used}}", flush=True)
except Exception:
    pass

print(f"[colab-inkling] Ready: model={{MODEL_ID}} backend=puli vram_mb={{vram_mb}} ctx={{ctx_len}}", flush=True)
"""


def build_remote_bootstrap_script(
    spec: ModelSpec,
    remote_port: int,
    context_length: int,
    *,
    kv_cache_type: str = "q8_0",
    parallel: int = 1,
    reasoning_budget: int = -1,
    enable_draft: bool = True,
    enable_vision: bool = True,
    llama_tag: str = "latest",
    idle_timeout: int = 900,
    disconnect_timeout: int = 180,
    hf_token: str = "",
) -> str:
    """Return a Python script executed inside the Colab runtime via `colab exec`."""
    if spec.backend == "puli":
        return _build_remote_puli_bootstrap_script(
            spec,
            remote_port,
            context_length,
            idle_timeout=idle_timeout,
            disconnect_timeout=disconnect_timeout,
            hf_token=hf_token,
        )
    draft_file = spec.draft_gguf if enable_draft else None
    mmproj_file = spec.mmproj_gguf if enable_vision else None
    return f"""import concurrent.futures, json, os, re, shutil, signal, subprocess, sys, time, urllib.request

MODEL_ID = {spec.model_id!r}
HF_REPO = {spec.hf_repo!r}
GGUF_FILE = {spec.gguf_file!r}
DRAFT_FILE = {draft_file!r}
MMPROJ_FILE = {mmproj_file!r}
OVERRIDE_TENSORS = {list(spec.override_tensors)!r}
PORT = {remote_port!r}
CTX_OVERRIDE = {context_length!r}
KV_CACHE_TYPE = {kv_cache_type!r}
PARALLEL_SLOTS = {parallel!r}
REASONING_BUDGET = {reasoning_budget!r}
LLAMA_TAG_REQ = {llama_tag!r}
FALLBACK_TAG = {DEFAULT_LLAMA_FALLBACK_TAG!r}
IDLE_TIMEOUT = {idle_timeout!r}
DISCONNECT_TIMEOUT = {disconnect_timeout!r}
HF_TOKEN_ARG = {hf_token!r}

LLAMA_DIR = "/tmp/llama_cpp"
PID_FILE = "/tmp/llama-server.pid"
STATE_FILE = "/tmp/llama-current-model.json"
LOG_FILE = "/tmp/llama-server.log"

def detect_gpu_info():
    vram_mb = 0
    cuda_major = 12
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip().splitlines()
        vram_mb = max(int(x.strip()) for x in out if x.strip().isdigit())
    except Exception:
        pass
    try:
        smi = subprocess.check_output(["nvidia-smi"], text=True, stderr=subprocess.DEVNULL)
        m = re.search(r"CUDA Version:\\s*(\\d+)\\.(\\d+)", smi)
        if m:
            cuda_major = 13 if int(m.group(1)) >= 13 else 12
    except Exception:
        pass
    return vram_mb, cuda_major

def detect_ram_gb():
    try:
        return (os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")) / (1024 ** 3)
    except Exception:
        return 0.0

def choose_models_dir():
    ram_gb = detect_ram_gb()
    if ram_gb >= 40.0:
        ram_dir = "/tmp/llama_models"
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
            return ram_dir, True
    fallback = "/content/llama_models"
    os.makedirs(fallback, exist_ok=True)
    return fallback, False

def server_health():
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{{PORT}}/health", timeout=2) as resp:
            if resp.status == 200:
                return json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:
        return None
    return None

def current_state():
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None

def find_llama_server():
    for root, _dirs, files in os.walk(LLAMA_DIR):
        if "llama-server" in files:
            p = os.path.join(root, "llama-server")
            os.chmod(p, 0o755)
            return p
    return None

def resolve_release_url(cuda_major):
    tag = LLAMA_TAG_REQ
    if tag == "latest":
        try:
            req = urllib.request.Request(
                "https://api.github.com/repos/unslothai/llama.cpp/releases/latest",
                headers={{"Accept": "application/vnd.github+json", "User-Agent": "colab-inkling"}},
            )
            with urllib.request.urlopen(req, timeout=15) as r:
                rel = json.loads(r.read().decode("utf-8"))
                tag = rel["tag_name"]
        except Exception as e:
            print(f"[colab-inkling] GitHub API fallback ({{e}}); using {{FALLBACK_TAG}}", flush=True)
            tag = FALLBACK_TAG
    asset = f"app-{{tag}}-linux-x64-cuda{{cuda_major}}-portable.tar.gz"
    return tag, f"https://github.com/unslothai/llama.cpp/releases/download/{{tag}}/{{asset}}"

def ensure_llama_server(cuda_major):
    existing = find_llama_server()
    if existing:
        return existing
    tag, url = resolve_release_url(cuda_major)
    os.makedirs(LLAMA_DIR, exist_ok=True)
    tar_path = "/tmp/llama_cpp_portable.tar.gz"
    print(f"[colab-inkling] Downloading prebuilt Unsloth llama.cpp ({{tag}}, cuda{{cuda_major}})...", flush=True)
    subprocess.run(["curl", "-fL", "--retry", "3", "-o", tar_path, url], check=True)
    subprocess.run(["tar", "-xzf", tar_path, "-C", LLAMA_DIR], check=True)
    try:
        os.remove(tar_path)
    except OSError:
        pass
    bin_path = find_llama_server()
    if not bin_path:
        raise RuntimeError("llama-server binary not found after extracting portable archive")
    return bin_path

def stop_existing_server():
    if os.path.exists(PID_FILE):
        try:
            pid = int(open(PID_FILE, "r", encoding="utf-8").read().strip())
            os.kill(pid, signal.SIGTERM)
            for _ in range(20):
                try:
                    os.kill(pid, 0)
                    time.sleep(0.25)
                except OSError:
                    break
            else:
                os.kill(pid, signal.SIGKILL)
        except Exception:
            pass
        try:
            os.remove(PID_FILE)
        except OSError:
            pass

def prune_unused_models(models_dir, keep_names):
    usage = shutil.disk_usage(models_dir)
    free_gb = usage.free / (1024 ** 3)
    if free_gb >= 20.0:
        return
    for name in os.listdir(models_dir):
        if name.endswith(".gguf") and name not in keep_names:
            path = os.path.join(models_dir, name)
            try:
                os.remove(path)
                print(f"[colab-inkling] Pruned unused model {{name}} to keep tmpfs headroom", flush=True)
            except OSError:
                pass

def download_hf_file(repo, filename, dest_dir):
    dest = os.path.join(dest_dir, filename)
    if os.path.exists(dest) and os.path.getsize(dest) > 1024 * 1024:
        return dest
    print(f"[colab-inkling] Downloading {{repo}}/{{filename}}...", flush=True)
    # Prefer huggingface_hub (uses hf_xet high performance transfer), fallback to curl.
    hf_tok = HF_TOKEN_ARG or os.environ.get("HF_TOKEN") or False
    try:
        os.environ.setdefault("HF_XET_HIGH_PERFORMANCE", "1")
        os.environ.setdefault("HF_HUB_DISABLE_IMPLICIT_TOKEN", "1")
        from huggingface_hub import hf_hub_download
        cached = hf_hub_download(
            repo_id=repo,
            filename=filename,
            local_dir=dest_dir,
            token=hf_tok,
        )
        if os.path.exists(cached):
            return cached
    except Exception as e:
        print(f"[colab-inkling] hf_hub_download unavailable/failed ({{e}}); falling back to curl", flush=True)
    url = f"https://huggingface.co/{{repo}}/resolve/main/{{filename}}"
    tmp = dest + ".part"
    curl_cmd = ["curl", "-fL", "--retry", "3"]
    if isinstance(hf_tok, str) and hf_tok:
        curl_cmd.extend(["-H", f"Authorization: Bearer {{hf_tok}}"])
    curl_cmd.extend(["-o", tmp, url])
    subprocess.run(curl_cmd, check=True)
    os.replace(tmp, dest)
    return dest

# Fast-path: if llama-server is already healthy and serving the exact requested model, skip.
st = current_state()
if st and st.get("model_id") == MODEL_ID and st.get("gguf_file") == GGUF_FILE and server_health() is not None:
    print(f"[colab-inkling] Already running: model={{MODEL_ID}} ctx={{st.get('ctx_len')}}", flush=True)
    sys.exit(0)

vram_mb, cuda_major = detect_gpu_info()
if CTX_OVERRIDE > 0:
    ctx_len = CTX_OVERRIDE
elif vram_mb >= 38000:
    ctx_len = 65536
elif vram_mb >= 20000:
    ctx_len = 32768
else:
    ctx_len = 8192

models_dir, is_tmpfs = choose_models_dir()

def expand_gguf_shards(fname):
    m = re.match(r"^(.+)-(\\d+)-of-(\\d+)(\\.gguf)$", fname)
    if not m:
        return [fname]
    prefix, _idx, total_s, ext = m.groups()
    width = len(total_s)
    total = int(total_s)
    return [f"{{prefix}}-{{i:0{{width}}d}}-of-{{total_s}}{{ext}}" for i in range(1, total + 1)]

gguf_shards = expand_gguf_shards(GGUF_FILE)
keep_files = {{f for f in (*gguf_shards, DRAFT_FILE, MMPROJ_FILE) if f}}
prune_unused_models(models_dir, keep_files)

# Download llama.cpp (GitHub) in parallel with sequential HF Xet downloads
# (concurrent hf_hub_download calls can contend on hf_xet and fall back to slow HTTP).
def download_all_hf():
    shard_paths = [download_hf_file(HF_REPO, sf, models_dir) for sf in gguf_shards]
    main_p = shard_paths[0]
    draft_p = download_hf_file(HF_REPO, DRAFT_FILE, models_dir) if DRAFT_FILE else None
    mmproj_p = download_hf_file(HF_REPO, MMPROJ_FILE, models_dir) if MMPROJ_FILE else None
    return main_p, draft_p, mmproj_p

with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    fut_llama = pool.submit(ensure_llama_server, cuda_major)
    fut_hf = pool.submit(download_all_hf)
    llama_bin = fut_llama.result()
    main_path, draft_path, mmproj_path = fut_hf.result()

stop_existing_server()

cmd = [
    llama_bin,
    "--host", "127.0.0.1",
    "--port", str(PORT),
    "-m", main_path,
    "--alias", MODEL_ID,
    "-ngl", "99",
    "-fa", "on",
    "-ctk", KV_CACHE_TYPE,
    "-ctv", KV_CACHE_TYPE,
    "-c", str(ctx_len),
    "-np", str(PARALLEL_SLOTS),
    "--cache-reuse", "256",
    "--jinja",
]
if REASONING_BUDGET >= 0:
    cmd.extend(["--reasoning-budget", str(REASONING_BUDGET)])
for ot in OVERRIDE_TENSORS:
    cmd.extend(["-ot", ot])
if draft_path:
    cmd.extend(["--model-draft", draft_path])
if mmproj_path:
    cmd.extend(["--mmproj", mmproj_path])

lib_dir = os.path.dirname(llama_bin)
env = os.environ.copy()
env["LD_LIBRARY_PATH"] = f"{{lib_dir}}:{{env.get('LD_LIBRARY_PATH', '')}}".rstrip(":")

print(
    f"[colab-inkling] Starting llama-server (model={{MODEL_ID}}, VRAM={{vram_mb}}MB, ctx={{ctx_len}}, "
    f"kv={{KV_CACHE_TYPE}}, draft={{bool(draft_path)}}, vision={{bool(mmproj_path)}}, tmpfs={{is_tmpfs}})...",
    flush=True,
)
log_f = open(LOG_FILE, "ab")
proc = subprocess.Popen(
    cmd,
    stdout=log_f,
    stderr=subprocess.STDOUT,
    env=env,
    start_new_session=True,
)
with open(PID_FILE, "w", encoding="utf-8") as pf:
    pf.write(str(proc.pid))

deadline = time.monotonic() + 180
ready = False
while time.monotonic() < deadline:
    if proc.poll() is not None:
        tail = open(LOG_FILE, "r", encoding="utf-8", errors="replace").read()[-2000:]
        raise RuntimeError(f"llama-server exited prematurely (code={{proc.returncode}}): {{tail}}")
    if server_health() is not None:
        ready = True
        break
    time.sleep(0.5)

if not ready:
    raise RuntimeError("llama-server did not become healthy within 180s")

with open(STATE_FILE, "w", encoding="utf-8") as sf:
    json.dump({{"model_id": MODEL_ID, "gguf_file": GGUF_FILE, "ctx_len": ctx_len}}, sf)

# Launch / refresh remote dead-man's-switch watchdog inside Colab VM so that if the
# laptop powers off, sleeps, or loses network, Colab self-unassigns automatically.
watchdog_code = '''import os, sys, time, urllib.request

LOG_PATH = "/tmp/llama-server.log"
OUT_LOG = "/tmp/colab-inkling-watchdog.log"
DISCONNECT_TIMEOUT = {disconnect_timeout!r}
IDLE_TIMEOUT = {idle_timeout!r}

def log(msg):
    with open(OUT_LOG, "a", encoding="utf-8") as f:
        f.write(f"{{time.strftime('%Y-%m-%d %H:%M:%S')}} {{msg}}\\\\n")

def unassign_runtime(reason):
    log(f"Triggering self-unassign: {{reason}}")
    tbe = os.environ.get("TBE_RUNTIME_ADDR", "").strip()
    if tbe:
        try:
            req = urllib.request.Request(f"http://{{tbe}}/unassign", method="POST", data=b"")
            with urllib.request.urlopen(req, timeout=10) as resp:
                log(f"TBE_RUNTIME_ADDR /unassign -> HTTP {{resp.status}}")
        except Exception as exc:
            log(f"TBE_RUNTIME_ADDR /unassign error: {{exc}}")
    try:
        from google.colab import runtime
        runtime.unassign()
        log("google.colab.runtime.unassign() called")
    except Exception as exc:
        log(f"google.colab.runtime.unassign() error: {{exc}}")

now = time.monotonic()
last_heartbeat = now
last_inference = now
pos = os.path.getsize(LOG_PATH) if os.path.exists(LOG_PATH) else 0
log(f"Watchdog started (disconnect={{DISCONNECT_TIMEOUT}}s, idle={{IDLE_TIMEOUT}}s, tbe={{os.environ.get('TBE_RUNTIME_ADDR', '')}})")

while True:
    time.sleep(5)
    now = time.monotonic()
    try:
        if os.path.exists(LOG_PATH):
            size = os.path.getsize(LOG_PATH)
            if size < pos:
                pos = 0
            if size > pos:
                with open(LOG_PATH, "r", encoding="utf-8", errors="replace") as f:
                    f.seek(pos)
                    chunk = f.read()
                    pos = f.tell()
                for line in chunk.splitlines():
                    if 'GET /health' in line or 'GET /v1/models' in line:
                        last_heartbeat = now
                    elif 'POST ' in line or 'slot ' in line or 'processing task' in line:
                        last_heartbeat = now
                        last_inference = now
    except Exception as exc:
        log(f"log read error: {{exc}}")

    if DISCONNECT_TIMEOUT > 0 and (now - last_heartbeat) >= DISCONNECT_TIMEOUT:
        unassign_runtime(f"no laptop heartbeat for {{int(now - last_heartbeat)}}s (>= {{DISCONNECT_TIMEOUT}}s)")
        sys.exit(0)
    if IDLE_TIMEOUT > 0 and (now - last_inference) >= (IDLE_TIMEOUT + 60):
        unassign_runtime(f"no inference activity for {{int(now - last_inference)}}s (>= {{IDLE_TIMEOUT + 60}}s)")
        sys.exit(0)
'''

wd_pid_file = "/tmp/colab-inkling-watchdog.pid"
if os.path.exists(wd_pid_file):
    try:
        old_wd_pid = int(open(wd_pid_file, "r", encoding="utf-8").read().strip())
        os.kill(old_wd_pid, signal.SIGTERM)
    except Exception:
        pass
with open("/tmp/colab_inkling_watchdog.py", "w", encoding="utf-8") as wf:
    wf.write(watchdog_code)
wd_proc = subprocess.Popen(
    [sys.executable, "/tmp/colab_inkling_watchdog.py"],
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
    env=os.environ.copy(),
    start_new_session=True,
)
with open(wd_pid_file, "w", encoding="utf-8") as pf:
    pf.write(str(wd_proc.pid))

try:
    used = subprocess.check_output(
        ["nvidia-smi", "--query-gpu=memory.used,memory.total", "--format=csv,noheader"],
        text=True,
        stderr=subprocess.DEVNULL,
    ).strip()
    print(f"[colab-inkling] GPU VRAM: {{used}}", flush=True)
except Exception:
    pass

print(f"[colab-inkling] Ready: model={{MODEL_ID}} vram_mb={{vram_mb}} ctx={{ctx_len}}", flush=True)
"""


class _UpstreamPool:
    """Thread-safe HTTP/1.1 Keep-Alive connection pool for the local SSH tunnel."""

    def __init__(self, host: str, port: int, timeout: float, max_idle: int = 4) -> None:
        self._host = host
        self._port = port
        self._timeout = timeout
        self._max_idle = max_idle
        self._lock = threading.Lock()
        self._idle: collections.deque[http.client.HTTPConnection] = collections.deque()

    def acquire(self) -> http.client.HTTPConnection:
        with self._lock:
            while self._idle:
                conn = self._idle.pop()
                if conn.sock is not None:
                    return conn
        return http.client.HTTPConnection(self._host, self._port, timeout=self._timeout)

    def release(self, conn: http.client.HTTPConnection) -> None:
        with self._lock:
            if len(self._idle) < self._max_idle and conn.sock is not None:
                self._idle.append(conn)
                return
        try:
            conn.close()
        except Exception:
            pass

    def close_all(self) -> None:
        with self._lock:
            while self._idle:
                conn = self._idle.pop()
                try:
                    conn.close()
                except Exception:
                    pass


class ColabBackend:
    """Manages Google Colab runtime, remote llama-server bootstrap, and SSH tunnel."""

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
        self._last_tunnel_ok: float = 0.0
        self._alloc_failures: int = 0
        self._alloc_circuit_open_until: float = 0.0
        self._alloc_cooldown_sec: float = 600.0
        self._active_requests: int = 0
        self._tunnel_proc: subprocess.Popen[Any] | None = None
        self._active_model: str | None = None
        self.pool = _UpstreamPool("127.0.0.1", cfg.tunnel_port, cfg.upstream_timeout)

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
        return self._runner(
            cmd,
            input=input_text,
            stdin=subprocess.DEVNULL if input_text is None else None,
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
        for path in ("/health", "/v1/models"):
            url = f"http://127.0.0.1:{self.cfg.tunnel_port}{path}"
            try:
                with urllib.request.urlopen(url, timeout=timeout) as resp:
                    if resp.status == 200:
                        return True
            except Exception:
                continue
        return False

    def invalidate_tunnel_health(self) -> None:
        with self._lock:
            self._last_tunnel_ok = 0.0
            self.pool.close_all()

    def mark_tunnel_ok(self) -> None:
        with self._lock:
            self._last_tunnel_ok = self._clock()
            self._last_activity = self._last_tunnel_ok

    def _stop_tunnel_locked(self) -> None:
        self.pool.close_all()
        self._last_tunnel_ok = 0.0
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

    def _spawn_tunnel_locked(self, key_path: pathlib.Path) -> None:
        self._stop_tunnel_locked()
        colab_proxy_cmd = shlex.join(
            resolve_colab_cmd(self.cfg) + ["ssh", "--proxy-mode", "-s", self.cfg.session_name]
        )
        ssh_cmd = [
            self.cfg.ssh_bin,
            "-N",
            "-L",
            f"127.0.0.1:{self.cfg.tunnel_port}:127.0.0.1:{self.cfg.remote_server_port}",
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
            self.cfg.remote_server_port,
            self.cfg.session_name,
        )
        self._tunnel_proc = self._spawner(
            ssh_cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )

    def _wait_tunnel_ready_locked(self, timeout: float = 45.0) -> None:
        assert self._tunnel_proc is not None
        deadline = self._clock() + timeout
        while self._clock() < deadline:
            if self._tunnel_proc.poll() is not None:
                err = ""
                if self._tunnel_proc.stderr:
                    err = self._tunnel_proc.stderr.read().strip()
                raise RuntimeError(
                    f"SSH tunnel exited prematurely (code={self._tunnel_proc.returncode}): {err}"
                )
            if self._probe_tunnel(timeout=2.0):
                self._last_tunnel_ok = self._clock()
                return
            time.sleep(0.25)
        self._stop_tunnel_locked()
        raise RuntimeError("Timed out waiting for SSH tunnel to reach Colab llama-server")

    def _start_tunnel_locked(self, key_path: pathlib.Path) -> None:
        self._spawn_tunnel_locked(key_path)
        self._wait_tunnel_ready_locked()

    def ensure_ready(self, model: str | None = None, *, force_probe: bool = False) -> ModelSpec:
        """Ensure Colab GPU session, llama-server + requested model, and SSH tunnel are up."""
        spec = resolve_model_spec(model, self.cfg.model)
        with self._lock:
            now = self._clock()
            tunnel_alive = self._tunnel_proc is not None and self._tunnel_proc.poll() is None

            # Optimistic fast path: skip blocking HTTP probe when recently verified healthy.
            if (
                tunnel_alive
                and self._active_model == spec.model_id
                and not force_probe
                and (now - self._last_tunnel_ok) < self.cfg.tunnel_probe_ttl
            ):
                self._state = "running"
                self._last_activity = now
                return spec

            tunnel_ok = tunnel_alive and self._probe_tunnel(timeout=2.0)
            if tunnel_ok:
                self._last_tunnel_ok = self._clock()
            if tunnel_ok and self._active_model == spec.model_id:
                self._state = "running"
                self._last_activity = self._clock()
                return spec

            self._state = "starting"
            self._last_error = None
            try:
                key_path = self.ensure_ssh_key()
                if not self._session_exists():
                    now_alloc = self._clock()
                    if now_alloc < self._alloc_circuit_open_until:
                        rem = int(self._alloc_circuit_open_until - now_alloc)
                        raise RuntimeError(
                            f"Colab allocation circuit breaker open ({rem}s cooldown remaining) "
                            "to protect the account from anti-abuse blocks after repeated 503/refusal errors."
                        )
                    LOG.info(
                        "Provisioning Colab runtime (session=%s, gpu=%s)...",
                        self.cfg.session_name,
                        self.cfg.gpu,
                    )
                    self._active_model = None
                    try:
                        self._run_colab(
                            ["new", "-s", self.cfg.session_name, "--gpu", self.cfg.gpu],
                            timeout=self.cfg.session_timeout,
                            check=True,
                        )
                    except Exception as alloc_exc:
                        msg = str(alloc_exc)
                        is_hard_block = "outcome" in msg and "5" in msg
                        is_alloc_err = any(
                            k in msg for k in ("HTTP 503", "Allocation refused", "precondition failed")
                        )
                        if is_hard_block or is_alloc_err:
                            self._alloc_failures += 1
                            if is_hard_block or self._alloc_failures >= 2:
                                self._alloc_circuit_open_until = self._clock() + self._alloc_cooldown_sec
                                LOG.warning(
                                    "Tripped Colab allocation circuit breaker for %ds after %d consecutive failure(s).",
                                    int(self._alloc_cooldown_sec),
                                    self._alloc_failures,
                                )
                        raise
                    self._alloc_failures = 0
                    self._alloc_circuit_open_until = 0.0
                else:
                    LOG.info("Reusing existing Colab session %s", self.cfg.session_name)

                # Overlap SSH tunnel negotiation with remote download & llama-server startup.
                if not tunnel_alive:
                    self._spawn_tunnel_locked(key_path)

                if spec.backend == "puli":
                    LOG.info(
                        "Bootstrapping Loyal Puli 30B CUDA server (%s, %s) on Colab...",
                        spec.model_id,
                        spec.hf_repo,
                    )
                else:
                    LOG.info(
                        "Bootstrapping Unsloth llama-server with %s (%s/%s) on Colab...",
                        spec.model_id,
                        spec.hf_repo,
                        spec.gguf_file,
                    )
                bootstrap_py = build_remote_bootstrap_script(
                    spec,
                    self.cfg.remote_server_port,
                    self.cfg.context_length,
                    kv_cache_type=self.cfg.kv_cache_type,
                    parallel=self.cfg.parallel,
                    reasoning_budget=self.cfg.reasoning_budget,
                    enable_draft=self.cfg.enable_draft,
                    enable_vision=self.cfg.enable_vision,
                    llama_tag=self.cfg.llama_tag,
                    idle_timeout=self.cfg.idle_timeout,
                    disconnect_timeout=self.cfg.disconnect_timeout,
                    hf_token=self.cfg.hf_token,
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

                if self._tunnel_proc is None or self._tunnel_proc.poll() is not None:
                    # Tunnel exited early during bootstrap (e.g., transient SSH init); re-spawn.
                    self._start_tunnel_locked(key_path)
                else:
                    self._wait_tunnel_ready_locked()
                self._active_model = spec.model_id
                self._state = "running"
                self._last_activity = self._clock()
                LOG.info("Colab llama-server backend is ready (model=%s)", spec.model_id)
                return spec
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
            self._active_model = None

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

    def send_heartbeat(self) -> bool:
        """Send a lightweight /health ping over the tunnel to keep remote watchdog alive."""
        with self._lock:
            if self._state != "running":
                return False
            port = self.cfg.tunnel_port
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=3.0) as resp:
                return resp.status == 200
        except Exception:
            return False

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
            active_spec = resolve_model_spec(self._active_model, self.cfg.model)
            return {
                "status": "ok",
                "backend": active_spec.backend,
                "state": self._state,
                "session": self.cfg.session_name,
                "gpu": self.cfg.gpu,
                "model": self._active_model or self.cfg.model,
                "proxy_url": f"http://{self.cfg.host}:{self.cfg.port}/v1",
                "tunnel_port": self.cfg.tunnel_port,
                "active_requests": self._active_requests,
                "idle_timeout_seconds": self.cfg.idle_timeout,
                "disconnect_timeout_seconds": self.cfg.disconnect_timeout,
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

    def _send_upstream(
        self,
        backend: ColabBackend,
        method: str,
        body: bytes,
        forward_headers: dict[str, str],
        requested_model: str | None,
    ) -> tuple[http.client.HTTPConnection, http.client.HTTPResponse]:
        last_exc: Exception | None = None
        for attempt in range(2):
            conn = backend.pool.acquire()
            try:
                conn.request(
                    method,
                    self.path,
                    body=body if body else None,
                    headers=forward_headers,
                )
                resp = conn.getresponse()
                return conn, resp
            except (http.client.HTTPException, OSError) as exc:
                last_exc = exc
                try:
                    conn.close()
                except Exception:
                    pass
                if attempt == 0:
                    LOG.warning("Upstream connection error (%s); re-verifying tunnel...", exc)
                    backend.invalidate_tunnel_health()
                    backend.ensure_ready(model=requested_model, force_probe=True)
                    continue
                raise
        assert last_exc is not None
        raise last_exc

    def _proxy_request(self, method: str) -> None:
        backend: ColabBackend = self.server.backend  # type: ignore[attr-defined]
        body = self._read_request_body()
        requested_model: str | None = None
        if body and "json" in (self.headers.get("Content-Type") or "").lower():
            try:
                parsed = json.loads(body.decode("utf-8"))
                if isinstance(parsed, dict) and isinstance(parsed.get("model"), str):
                    requested_model = parsed["model"]
                    spec = resolve_model_spec(requested_model, backend.cfg.model)
                    if spec.model_id != requested_model:
                        parsed["model"] = spec.model_id
                        body = json.dumps(parsed, ensure_ascii=False).encode("utf-8")
            except (UnicodeDecodeError, json.JSONDecodeError):
                pass
        backend.begin_request()
        conn: http.client.HTTPConnection | None = None
        reusable = False
        try:
            try:
                backend.ensure_ready(model=requested_model)
            except Exception as exc:
                LOG.error("Failed to wake Colab backend: %s", exc)
                self._send_json(
                    503,
                    {
                        "error": {
                            "message": f"Failed to start Google Colab llama-server backend: {exc}",
                            "type": "colab_startup_error",
                        }
                    },
                )
                return

            forward_headers = {
                k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP_HEADERS
            }
            forward_headers["Host"] = f"127.0.0.1:{backend.cfg.tunnel_port}"
            forward_headers["Connection"] = "keep-alive"
            if body:
                forward_headers["Content-Length"] = str(len(body))

            conn, resp = self._send_upstream(
                backend, method, body, forward_headers, requested_model
            )
            backend.mark_tunnel_ok()

            self.send_response(resp.status, resp.reason)
            content_length: str | None = None
            upstream_conn_hdr = ""
            for header, value in resp.getheaders():
                low = header.lower()
                if low == "connection":
                    upstream_conn_hdr = value.lower()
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

            read_chunk = getattr(resp, "read1", resp.read)
            while True:
                chunk = read_chunk(4096)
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

            if not resp.isclosed():
                resp.read()
            if "close" not in upstream_conn_hdr and not resp.will_close and resp.isclosed():
                reusable = True
        except (BrokenPipeError, ConnectionResetError):
            LOG.debug("Client disconnected while streaming response")
        except (http.client.HTTPException, OSError) as exc:
            LOG.error("Upstream proxy error: %s", exc)
            try:
                self._send_json(
                    502,
                    {
                        "error": {
                            "message": f"Upstream Colab llama-server error: {exc}",
                            "type": "colab_upstream_error",
                        }
                    },
                )
            except OSError:
                pass
        finally:
            if conn is not None:
                if reusable:
                    backend.pool.release(conn)
                else:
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
                if not backend.check_idle():
                    backend.send_heartbeat()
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
        "Listening on http://%s:%d/v1 (backend=llama-server, model=%s, gpu=%s, session=%s, idle=%ds)",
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
                "backend": "llama-server",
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
        description="On-demand Google Colab llama-server proxy and lifecycle manager",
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
