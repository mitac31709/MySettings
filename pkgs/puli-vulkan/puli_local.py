#!/usr/bin/env python3
"""Local Intel iGPU / Vulkan runner and OpenAI-compatible server for Loyal Puli 1.5 30B.

Uses libpulivk.so (Vulkan Compute shaders) for all packed ternary / 4-bit / 8-bit
matrix multiplications and 512-point Hadamard transforms, keeping weights at
~2.25 bits/weight in unified memory so Loyal-Puli-1.5-30B fits on 11+ GiB Vulkan iGPUs.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import http.server
import json
import math
import mmap
import os
import pathlib
import re
import struct
import sys
import threading
import time
import urllib.request
import uuid
from typing import Any

import numpy as np

HF_REPO = "LoyalAI/Loyal-Puli-1.5-30B"
HF_BASE_URL = f"https://huggingface.co/{HF_REPO}/resolve/main"
MODEL_ID = "loyal-puli-1.5-30b"
DEFAULT_PORT = 18926
DEFAULT_CTX_LEN = 4096
CENTERED_NORMS = {
    "input_layernorm",
    "post_attention_layernorm",
    "pre_feedforward_layernorm",
    "post_feedforward_layernorm",
}
STOP_TOKENS = (200001, 200008)

_INVOKE_RE = re.compile(r'<atem:invoke\s+name="([^"]+)">(.*?)</atem:invoke>', re.DOTALL)
_PARAM_RE = re.compile(r'<atem:parameter\s+name="([^"]+)">(.*?)</atem:parameter>', re.DOTALL)
_CHANNEL_RE = re.compile(
    r"(?:^|<\|start\|>assistant)\s*to=([^\s<]+)<\|message\|>(.*?)(?=<\|eom\|>|<\|eot\|>|<\|end_of_text\|>|\Z)",
    re.DOTALL,
)


def default_model_dir() -> pathlib.Path:
    env_dir = os.environ.get("PULI_MODEL_DIR", "").strip()
    if env_dir:
        return pathlib.Path(env_dir).expanduser()
    cache = os.environ.get("LOCAL_LLM_CACHE_DIR", "").strip()
    base = pathlib.Path(cache).expanduser() if cache else (pathlib.Path.home() / ".cache" / "local-llm")
    return base / "Loyal-Puli-1.5-30B"


def bf16_to_f32(raw_u16: np.ndarray) -> np.ndarray:
    u32 = raw_u16.astype(np.uint32) << 16
    return u32.view(np.float32)


class SafetensorsFile:
    """Zero-dependency mmap safetensors reader supporting BF16, F16, F32, U8, I8."""

    _NP_DTYPES = {
        "F32": np.float32,
        "F16": np.float16,
        "BF16": np.uint16,
        "U8": np.uint8,
        "I8": np.int8,
        "I32": np.int32,
        "U32": np.uint32,
    }

    def __init__(self, path: pathlib.Path) -> None:
        self.path = path
        self._fh = open(path, "rb")
        self._mm = mmap.mmap(self._fh.fileno(), 0, access=mmap.ACCESS_READ)
        header_len = struct.unpack("<Q", self._mm[:8])[0]
        self._data_offset = 8 + header_len
        meta = json.loads(self._mm[8 : 8 + header_len].decode("utf-8"))
        self.tensors: dict[str, dict[str, Any]] = {
            k: v for k, v in meta.items() if k != "__metadata__"
        }

    def keys(self) -> list[str]:
        return list(self.tensors.keys())

    def has(self, name: str) -> bool:
        return name in self.tensors

    def dtype(self, name: str) -> str:
        return str(self.tensors[name]["dtype"])

    def shape(self, name: str) -> tuple[int, ...]:
        return tuple(int(x) for x in self.tensors[name]["shape"])

    def raw_array(self, name: str) -> np.ndarray:
        info = self.tensors[name]
        dt = self._NP_DTYPES[info["dtype"]]
        start, end = info["data_offsets"]
        buf = memoryview(self._mm)[self._data_offset + start : self._data_offset + end]
        # Copy out of the mmap: a zero-copy view keeps the mmap's exported
        # buffer alive and makes close() raise BufferError.
        return np.frombuffer(buf, dtype=dt).reshape(info["shape"]).copy()

    def as_float32(self, name: str) -> np.ndarray:
        arr = self.raw_array(name)
        if self.dtype(name) == "BF16":
            return bf16_to_f32(arr)
        return np.ascontiguousarray(arr, dtype=np.float32)

    def as_float16_u16(self, name: str) -> np.ndarray:
        arr = self.raw_array(name)
        dt = self.dtype(name)
        if dt == "F16":
            return np.ascontiguousarray(arr).view(np.uint16)
        if dt == "BF16":
            f32 = bf16_to_f32(arr)
            return np.ascontiguousarray(f32, dtype=np.float16).view(np.uint16)
        return np.ascontiguousarray(arr, dtype=np.float16).view(np.uint16)

    def slice_rows(self, name: str, row_indices: np.ndarray) -> np.ndarray:
        arr = self.raw_array(name)
        picked = np.array(arr[row_indices], copy=True)
        if self.dtype(name) == "BF16":
            return bf16_to_f32(picked)
        return picked

    def close(self) -> None:
        mm = getattr(self, "_mm", None)
        if mm is not None:
            self._mm = None  # type: ignore[assignment]
            try:
                mm.close()
            except BufferError:
                pass
        fh = getattr(self, "_fh", None)
        if fh is not None:
            self._fh = None  # type: ignore[assignment]
            fh.close()

    def __enter__(self) -> "SafetensorsFile":
        return self

    def __exit__(self, *args: Any) -> None:
        self.close()


class VulkanEngine:
    """ctypes wrapper around libpulivk.so."""

    def __init__(self, lib_path: str | None = None, spv_dir: str | None = None, prefer_gpu: bool = True) -> None:
        here = pathlib.Path(__file__).resolve().parent
        lib_p = lib_path or os.environ.get("PULI_VK_LIB") or str(here / "libpulivk.so")
        spv_p = spv_dir or os.environ.get("PULI_VK_SPV_DIR") or str(here / "shaders")
        self._lib = ctypes.CDLL(lib_p)
        self._configure_signatures()
        self._ctx = self._lib.pulivk_init(spv_p.encode("utf-8"), 1 if prefer_gpu else 0)
        if not self._ctx:
            raise RuntimeError(f"Failed to initialize Vulkan compute context (lib={lib_p}, spv={spv_p})")
        self._matrices: list[tuple[int, int, int]] = []

    def _configure_signatures(self) -> None:
        c_vp = ctypes.c_void_p
        c_u32 = ctypes.c_uint32
        c_sz = ctypes.c_size_t
        c_u8p = ctypes.POINTER(ctypes.c_uint8)
        c_u16p = ctypes.POINTER(ctypes.c_uint16)
        c_f32p = ctypes.POINTER(ctypes.c_float)

        self._lib.pulivk_init.argtypes = [ctypes.c_char_p, ctypes.c_int]
        self._lib.pulivk_init.restype = c_vp
        self._lib.pulivk_destroy.argtypes = [c_vp]
        self._lib.pulivk_destroy.restype = None
        self._lib.pulivk_device_info.argtypes = [c_vp]
        self._lib.pulivk_device_info.restype = ctypes.c_char_p
        self._lib.pulivk_upload_ternary.argtypes = [c_vp, c_u32, c_u32, c_u8p, c_sz, c_u8p, c_u8p, c_f32p, c_f32p]
        self._lib.pulivk_upload_ternary.restype = c_vp
        self._lib.pulivk_upload_quant.argtypes = [c_vp, c_u32, c_u32, c_u32, c_u8p, c_sz, c_u16p, c_f32p]
        self._lib.pulivk_upload_quant.restype = c_vp
        self._lib.pulivk_free_matrix.argtypes = [c_vp, c_vp]
        self._lib.pulivk_free_matrix.restype = None
        self._lib.pulivk_linear.argtypes = [c_vp, c_vp, c_f32p, c_f32p, c_u32]
        self._lib.pulivk_linear.restype = ctypes.c_int
        self._lib.pulivk_linear_multi.argtypes = [
            c_vp,
            ctypes.POINTER(c_vp),
            c_u32,
            c_f32p,
            ctypes.POINTER(c_f32p),
            c_u32,
        ]
        self._lib.pulivk_linear_multi.restype = ctypes.c_int

    def device_info(self) -> dict[str, Any]:
        raw = self._lib.pulivk_device_info(self._ctx)
        return json.loads(raw.decode("utf-8")) if raw else {}

    def upload_ternary(
        self,
        M: int,
        K: int,
        q_base3: np.ndarray,
        s_u8: np.ndarray,
        g_u8: np.ndarray,
        r_f32: np.ndarray,
        d_f32: np.ndarray,
    ) -> tuple[int, int, int]:
        q_c = np.ascontiguousarray(q_base3, dtype=np.uint8)
        s_c = np.ascontiguousarray(s_u8, dtype=np.uint8)
        g_c = np.ascontiguousarray(g_u8, dtype=np.uint8)
        r_c = np.ascontiguousarray(r_f32, dtype=np.float32).reshape(-1)
        d_c = np.ascontiguousarray(d_f32, dtype=np.float32).reshape(-1)
        h = self._lib.pulivk_upload_ternary(
            self._ctx,
            M,
            K,
            q_c.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            q_c.nbytes,
            s_c.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            g_c.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            r_c.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            d_c.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        )
        if not h:
            raise RuntimeError(f"pulivk_upload_ternary failed for ({M}, {K})")
        item = (int(h), M, K)
        self._matrices.append(item)
        return item

    def upload_quant(
        self,
        M: int,
        K: int,
        bits: int,
        q_bytes: np.ndarray,
        s_f16_u16: np.ndarray,
        d_f32: np.ndarray,
    ) -> tuple[int, int, int]:
        q_c = np.ascontiguousarray(q_bytes).view(np.uint8).reshape(-1)
        s_c = np.ascontiguousarray(s_f16_u16, dtype=np.uint16).reshape(-1)
        d_c = np.ascontiguousarray(d_f32, dtype=np.float32).reshape(-1)
        h = self._lib.pulivk_upload_quant(
            self._ctx,
            M,
            K,
            bits,
            q_c.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            q_c.nbytes,
            s_c.ctypes.data_as(ctypes.POINTER(ctypes.c_uint16)),
            d_c.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        )
        if not h:
            raise RuntimeError(f"pulivk_upload_quant failed for ({M}, {K}, bits={bits})")
        item = (int(h), M, K)
        self._matrices.append(item)
        return item

    def linear(self, mat: tuple[int, int, int], x: np.ndarray) -> np.ndarray:
        handle, M, K = mat
        x_c = np.ascontiguousarray(x, dtype=np.float32)
        orig_shape = x_c.shape
        W = x_c.size // K
        y = np.empty((W, M), dtype=np.float32)
        rc = self._lib.pulivk_linear(
            self._ctx,
            ctypes.c_void_p(handle),
            x_c.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            y.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            W,
        )
        if rc != 0:
            raise RuntimeError(f"pulivk_linear failed with code {rc}")
        return y.reshape((*orig_shape[:-1], M))

    def linear_multi(self, mats: list[tuple[int, int, int]], x: np.ndarray) -> list[np.ndarray]:
        K = mats[0][2]
        x_c = np.ascontiguousarray(x, dtype=np.float32)
        orig_shape = x_c.shape
        W = x_c.size // K
        count = len(mats)
        mat_arr = (ctypes.c_void_p * count)(*(ctypes.c_void_p(m[0]) for m in mats))
        outs = [np.empty((W, m[1]), dtype=np.float32) for m in mats]
        y_arr = (ctypes.POINTER(ctypes.c_float) * count)(
            *(o.ctypes.data_as(ctypes.POINTER(ctypes.c_float)) for o in outs)
        )
        rc = self._lib.pulivk_linear_multi(
            self._ctx,
            mat_arr,
            count,
            x_c.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            y_arr,
            W,
        )
        if rc != 0:
            raise RuntimeError(f"pulivk_linear_multi failed with code {rc}")
        return [o.reshape((*orig_shape[:-1], m[1])) for o, m in zip(outs, mats)]

    def close(self) -> None:
        if getattr(self, "_ctx", None):
            for h, _, _ in self._matrices:
                self._lib.pulivk_free_matrix(self._ctx, ctypes.c_void_p(h))
            self._matrices.clear()
            self._lib.pulivk_destroy(self._ctx)
            self._ctx = None


def _hadamard512_matrix() -> np.ndarray:
    h = np.ones((1, 1), dtype=np.float32)
    for _ in range(9):
        h = np.block([[h, h], [h, -h]])
    return h / math.sqrt(512.0)


_HAD512 = _hadamard512_matrix()


def rot512_cpu(x: np.ndarray) -> np.ndarray:
    return (x.reshape(-1, 512) @ _HAD512).reshape(x.shape)


def rms_norm(x: np.ndarray, eps: float, w: np.ndarray | None = None) -> np.ndarray:
    inv = 1.0 / np.sqrt(np.mean(x * x, axis=-1, keepdims=True) + eps)
    y = x * inv
    return y * w if w is not None else y


def apply_rope(x: np.ndarray, offset: int, theta: float) -> np.ndarray:
    # x: (heads, seq, head_dim=128)
    seq = x.shape[1]
    dim = x.shape[2]
    half = dim // 2
    inv_freq = 1.0 / (theta ** (np.arange(0, dim, 2, dtype=np.float32) / dim))
    pos = np.arange(offset, offset + seq, dtype=np.float32)[:, None]
    angles = pos * inv_freq[None, :]
    cos = np.cos(angles)[None, :, :]
    sin = np.sin(angles)[None, :, :]
    x1 = x[..., :half]
    x2 = x[..., half:]
    return np.concatenate([x1 * cos - x2 * sin, x2 * cos + x1 * sin], axis=-1)


def sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(x, -40.0, 40.0)))


class LayerKVCache:
    def __init__(self, max_len: int, sliding: bool) -> None:
        self.max_len = max_len
        self.sliding = sliding
        self.k = np.empty((2, max_len, 128), dtype=np.float16)
        self.v = np.empty((2, max_len, 128), dtype=np.float16)
        self.length = 0
        self.offset = 0

    def update(self, k_new: np.ndarray, v_new: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        n = k_new.shape[1]
        kf = k_new.astype(np.float16)
        vf = v_new.astype(np.float16)
        if not self.sliding:
            if self.length + n > self.max_len:
                raise ValueError(f"Context limit exceeded ({self.length + n} > {self.max_len})")
            self.k[:, self.length : self.length + n, :] = kf
            self.v[:, self.length : self.length + n, :] = vf
            self.length += n
            self.offset += n
            return self.k[:, : self.length, :], self.v[:, : self.length, :]

        # Sliding window cache keeps the most recent max_len entries contiguous.
        if n >= self.max_len:
            self.k[:, :, :] = kf[:, -self.max_len :, :]
            self.v[:, :, :] = vf[:, -self.max_len :, :]
            self.length = self.max_len
        elif self.length + n <= self.max_len:
            self.k[:, self.length : self.length + n, :] = kf
            self.v[:, self.length : self.length + n, :] = vf
            self.length += n
        else:
            keep = self.max_len - n
            self.k[:, :keep, :] = self.k[:, self.length - keep : self.length, :]
            self.v[:, :keep, :] = self.v[:, self.length - keep : self.length, :]
            self.k[:, keep:, :] = kf
            self.v[:, keep:, :] = vf
            self.length = self.max_len
        self.offset += n
        return self.k[:, : self.length, :], self.v[:, : self.length, :]


def gqa_attention(q: np.ndarray, k: np.ndarray, v: np.ndarray, scale: float, sliding_window: int | None) -> np.ndarray:
    # q: (32, n, 128), k/v: (2, kv_len, 128) fp16
    n = q.shape[1]
    kv_len = k.shape[1]
    kf = k.astype(np.float32)
    vf = v.astype(np.float32)
    # 32 Q heads grouped into 2 KV groups of 16 heads each.
    qg = q.reshape(2, 16, n, 128)
    scores = np.einsum("ghnd,gkd->ghnk", qg, kf) * scale
    if n > 1:
        q_pos = (kv_len - n) + np.arange(n)[:, None]
        k_pos = np.arange(kv_len)[None, :]
        mask = k_pos > q_pos
        if sliding_window is not None:
            mask |= (q_pos - k_pos) >= sliding_window
        scores = np.where(mask[None, None, :, :], -1e9, scores)
    scores = scores - np.max(scores, axis=-1, keepdims=True)
    probs = np.exp(scores)
    probs /= np.sum(probs, axis=-1, keepdims=True)
    out = np.einsum("ghnk,gkd->ghnd", probs, vf)
    return out.reshape(32, n, 128).transpose(1, 0, 2).reshape(n, 4096)


class PuliVulkanModel:
    """Full Loyal Puli 1.5 30B inference engine backed by Vulkan compute shaders."""

    def __init__(self, model_dir: pathlib.Path, ctx_len: int = DEFAULT_CTX_LEN, prefer_gpu: bool = True) -> None:
        self.model_dir = model_dir
        self.cfg = json.loads((model_dir / "config.json").read_text(encoding="utf-8"))["text_config"]
        self.ctx_len = min(ctx_len, int(self.cfg["max_position_embeddings"]))
        self.vk = VulkanEngine(prefer_gpu=prefer_gpu)
        info = self.vk.device_info()
        print(
            f"[puli-local] Vulkan device: {info.get('device')} "
            f"(heap={info.get('heap_bytes', 0) / (1024**3):.2f} GiB)",
            file=sys.stderr,
            flush=True,
        )

        self.emb_file = SafetensorsFile(model_dir / "embedding.st")
        self.emb_d = self.emb_file.as_float32("model.language_model.embed_tokens.weight.d").reshape(-1)

        self.layers: list[dict[str, Any]] = []
        with SafetensorsFile(model_dir / "scales.st") as sc_file:
            n_layers = int(self.cfg["num_hidden_layers"])
            for i in range(n_layers):
                t0 = time.monotonic()
                layer_dict: dict[str, Any] = {
                    "local": self.cfg["layer_types"][i] == "sliding_attention",
                    "rope": float(self.cfg["layer_rope_theta"][i]),
                }
                for norm_name in CENTERED_NORMS:
                    vec = sc_file.as_float32(f"{i}.{norm_name}.weight")
                    layer_dict[norm_name] = vec + 1.0
                with SafetensorsFile(model_dir / f"layer-{i:02d}.st") as lf:
                    prefixes = sorted({k.split(".weight")[0] for k in lf.keys()})
                    for pref in prefixes:
                        wkey = pref + ".weight"
                        name = pref.split(".")[-1]
                        if lf.has(wkey):
                            vec = lf.as_float32(wkey)
                            if name in CENTERED_NORMS:
                                vec = vec + 1.0
                            layer_dict[name] = vec
                        elif lf.has(wkey + ".g"):
                            slot = name if name != "gate_proj" else (pref.split(".")[0] + "_gate")
                            q = lf.raw_array(wkey + ".q")
                            g = lf.raw_array(wkey + ".g")
                            s = sc_file.raw_array(f"{i}.{wkey}.s")
                            r = lf.as_float32(wkey + ".r")
                            d = sc_file.as_float32(f"{i}.{wkey}.d")
                            M, K = int(s.shape[0]), int(s.shape[1]) * 128
                            layer_dict[slot] = self.vk.upload_ternary(M, K, q, s, g, r, d)
                        else:
                            q = lf.raw_array(wkey + ".q")
                            bits = 8 if lf.dtype(wkey + ".q") == "I8" else 4
                            s_f16 = sc_file.as_float16_u16(f"{i}.{wkey}.s")
                            d = sc_file.as_float32(f"{i}.{wkey}.d")
                            M, K = int(s_f16.shape[0]), int(s_f16.shape[1]) * 64
                            layer_dict[name] = self.vk.upload_quant(M, K, bits, q, s_f16, d)
                self.layers.append(layer_dict)
                if (i + 1) % 13 == 0 or i == n_layers - 1:
                    print(
                        f"[puli-local] Loaded layers 0..{i} ({i + 1}/{n_layers}, {time.monotonic() - t0:.2f}s/layer)",
                        file=sys.stderr,
                        flush=True,
                    )

        with SafetensorsFile(model_dir / "head.st") as hf:
            self.final_norm = hf.as_float32("model.language_model.norm.weight")
            q = hf.raw_array("lm_head.weight.q")
            s_f16 = hf.as_float16_u16("lm_head.weight.s")
            d = hf.as_float32("lm_head.weight.d")
            M, K = int(s_f16.shape[0]), int(s_f16.shape[1]) * 64
            self.lm_head = self.vk.upload_quant(M, K, 4, q, s_f16, d)
        print("[puli-local] Model loaded into Vulkan memory.", file=sys.stderr, flush=True)

    def embed(self, token_ids: list[int]) -> np.ndarray:
        idx = np.asarray(token_ids, dtype=np.int64)
        q = self.emb_file.slice_rows("model.language_model.embed_tokens.weight.q", idx)
        s = self.emb_file.slice_rows("model.language_model.embed_tokens.weight.s", idx).astype(np.float32)
        q3 = q.reshape(len(token_ids), -1, 3).astype(np.uint32)
        y = q3[..., 0] | (q3[..., 1] << 8) | (q3[..., 2] << 16)
        shifts = (3 * np.arange(8, dtype=np.uint32))[None, None, :]
        a = ((y[..., None] >> shifts) & 7).astype(np.float32) - 3.5
        a = a.reshape(len(token_ids), -1, 64) * s[..., None]
        a = rot512_cpu(a.reshape(len(token_ids), -1)) * self.emb_d[None, :]
        return rms_norm(a, float(self.cfg["rms_norm_eps"]))

    def make_cache(self) -> list[LayerKVCache]:
        win = int(self.cfg["sliding_window"])
        return [
            LayerKVCache(win if L["local"] else self.ctx_len, sliding=L["local"])
            for L in self.layers
        ]

    def forward(self, token_ids: list[int], cache: list[LayerKVCache]) -> np.ndarray:
        c = self.cfg
        eps = float(c["rms_norm_eps"])
        pe = float(c["post_norm_eps"])
        qk_scale = float(c["qk_scale_factor"])
        win = int(c["sliding_window"])
        attn_scale = 128.0 ** -0.5

        x = self.embed(token_ids)  # (n, 6656)
        n = x.shape[0]
        for L, kv in zip(self.layers, cache):
            h = rms_norm(x, eps, L["input_layernorm"])
            at = kv.offset
            q_raw, k_raw, v_raw, gate_raw = self.vk.linear_multi(
                [L["q_proj"], L["k_proj"], L["v_proj"], L["self_attn_gate"]], h
            )
            q = rms_norm(q_raw.reshape(n, 32, 128), eps).transpose(1, 0, 2) * qk_scale
            k = rms_norm(k_raw.reshape(n, 2, 128), eps).transpose(1, 0, 2)
            v = v_raw.reshape(n, 2, 128).transpose(1, 0, 2)
            if L["rope"]:
                q = apply_rope(q, at, L["rope"])
                k = apply_rope(k, at, L["rope"])
            k_all, v_all = kv.update(k, v)
            y = gqa_attention(q, k_all, v_all, attn_scale, win if L["local"] else None)
            y = y * sigmoid(gate_raw)
            x = x + rms_norm(self.vk.linear(L["o_proj"], y), pe, L["post_attention_layernorm"])

            h2 = rms_norm(x, eps, L["pre_feedforward_layernorm"])
            g, u = self.vk.linear_multi([L["mlp_gate"], L["up_proj"]], h2)
            mlp_in = g * sigmoid(g) * u
            x = x + rms_norm(self.vk.linear(L["down_proj"], mlp_in), pe, L["post_feedforward_layernorm"])

        last = rms_norm(x[-1:, :], eps, self.final_norm)
        return self.vk.linear(self.lm_head, last)[0]

    def generate(self, prompt_ids: list[int], max_tokens: int, prefill_chunk: int = 8):
        cache = self.make_cache()
        logits = None
        for i in range(0, len(prompt_ids), prefill_chunk):
            logits = self.forward(prompt_ids[i : i + prefill_chunk], cache)
        assert logits is not None
        for _ in range(max_tokens):
            tok = int(np.argmax(logits))
            if tok in STOP_TOKENS:
                return
            yield tok
            logits = self.forward([tok], cache)

    def close(self) -> None:
        self.emb_file.close()
        self.vk.close()


def parse_atem_output(raw: str) -> dict[str, Any]:
    reasoning_parts: list[str] = []
    content_parts: list[str] = []
    tool_calls: list[dict[str, Any]] = []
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
            for inv in _INVOKE_RE.finditer(body):
                args: dict[str, Any] = {}
                for pm in _PARAM_RE.finditer(inv.group(2)):
                    val = pm.group(2)
                    try:
                        args[pm.group(1)] = json.loads(val.strip())
                    except Exception:
                        args[pm.group(1)] = val
                tool_calls.append(
                    {
                        "id": f"call_{uuid.uuid4().hex[:12]}",
                        "type": "function",
                        "function": {
                            "name": inv.group(1).strip(),
                            "arguments": json.dumps(args, ensure_ascii=False),
                        },
                    }
                )
    if not matched:
        content_parts.append(raw)
    return {
        "reasoning_content": "\n".join(reasoning_parts) if reasoning_parts else None,
        "content": "".join(content_parts),
        "tool_calls": tool_calls,
    }


def normalize_messages(messages: list[dict[str, Any]]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for msg in messages or []:
        if not isinstance(msg, dict):
            continue
        item = dict(msg)
        if not item.get("reasoning_content") and item.get("reasoning"):
            item["reasoning_content"] = item["reasoning"]
        if item.get("tool_calls"):
            fixed = []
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
                fixed.append(tc_copy)
            item["tool_calls"] = fixed
        out.append(item)
    return out


class _AtemStreamParser:
    """Incremental parser for Muse Glimmer ATEM channels during token streaming."""

    def __init__(self) -> None:
        self.state = "header"
        self.channel = "user"
        self.buf = ""
        self.tool_buf = ""
        self.tool_calls: list[dict[str, Any]] = []

    def _emit(self, text: str) -> list[tuple[str, Any]]:
        if not text:
            return []
        if self.channel == "self":
            return [("reasoning_content", text)]
        if self.channel == "user":
            return [("content", text)]
        self.tool_buf += text
        return []

    def _finish_channel(self) -> list[tuple[str, Any]]:
        events: list[tuple[str, Any]] = []
        if self.channel not in ("self", "user") and self.tool_buf:
            calls: list[dict[str, Any]] = []
            for inv in _INVOKE_RE.finditer(self.tool_buf):
                args: dict[str, Any] = {}
                for pm in _PARAM_RE.finditer(inv.group(2)):
                    val = pm.group(2)
                    try:
                        args[pm.group(1)] = json.loads(val.strip())
                    except Exception:
                        args[pm.group(1)] = val
                calls.append(
                    {
                        "id": f"call_{uuid.uuid4().hex[:12]}",
                        "type": "function",
                        "function": {
                            "name": inv.group(1).strip(),
                            "arguments": json.dumps(args, ensure_ascii=False),
                        },
                    }
                )
            if calls:
                self.tool_calls.extend(calls)
                events.append(("tool_calls", calls))
            elif self.tool_buf.strip():
                events.append(("content", self.tool_buf))
            self.tool_buf = ""
        return events

    def feed(self, chunk: str) -> list[tuple[str, Any]]:
        self.buf += chunk
        events: list[tuple[str, Any]] = []
        while self.buf:
            if self.state == "header":
                idx = self.buf.find("<|message|>")
                if idx == -1:
                    if len(self.buf) > 96 and "to=" not in self.buf:
                        self.channel = "user"
                        self.state = "body"
                        continue
                    break
                header = self.buf[:idx]
                self.buf = self.buf[idx + len("<|message|>") :]
                m = re.search(r"to=([^\s<]+)", header)
                self.channel = m.group(1).strip() if m else "user"
                self.state = "body"
            else:
                stop_pos = -1
                stop_tok = ""
                for tok in ("<|eom|>", "<|eot|>", "<|end_of_text|>"):
                    pos = self.buf.find(tok)
                    if pos != -1 and (stop_pos == -1 or pos < stop_pos):
                        stop_pos = pos
                        stop_tok = tok
                if stop_pos != -1:
                    events.extend(self._emit(self.buf[:stop_pos]))
                    events.extend(self._finish_channel())
                    self.buf = self.buf[stop_pos + len(stop_tok) :]
                    self.state = "header"
                    continue
                lt_idx = self.buf.rfind("<")
                if lt_idx != -1:
                    tail = self.buf[lt_idx:]
                    if (tail == "<" or tail.startswith("<|")) and len(tail) < 16:
                        safe = self.buf[:lt_idx]
                        self.buf = tail
                        events.extend(self._emit(safe))
                        break
                safe = self.buf
                self.buf = ""
                events.extend(self._emit(safe))
                break
        return events

    def flush(self) -> list[tuple[str, Any]]:
        events: list[tuple[str, Any]] = []
        if self.state == "body" and self.buf:
            events.extend(self._emit(self.buf))
            self.buf = ""
        events.extend(self._finish_channel())
        return events


def render_chat_prompt(
    model_dir: pathlib.Path,
    messages: list[dict[str, Any]],
    strength: str = "low",
    tools: list[dict[str, Any]] | None = None,
) -> list[int]:
    from jinja2 import Environment
    from tokenizers import Tokenizer

    tok_cfg = json.loads((model_dir / "tokenizer_config.json").read_text(encoding="utf-8"))
    tmpl_src = (model_dir / "chat_template.jinja").read_text(encoding="utf-8")
    # Puli 1.5 ships HF-only {% generation %} markers; strip them for local Jinja.
    tmpl_src = re.sub(r"\{%-?\s*(?:end)?generation\s*-?%\}", "", tmpl_src)
    env = Environment()
    env.filters["tojson"] = lambda v: json.dumps(v, ensure_ascii=False)
    tmpl = env.from_string(tmpl_src)
    rendered = tmpl.render(
        messages=normalize_messages(messages),
        tools=tools or None,
        bos_token=tok_cfg.get("bos_token", "<|begin_of_text|>"),
        eos_token=tok_cfg.get("eos_token", "<|end_of_text|>"),
        reasoning_strength=strength,
        add_generation_prompt=True,
        strftime_now=time.strftime,
    )
    tok = Tokenizer.from_file(str(model_dir / "tokenizer.json"))
    return tok.encode(rendered, add_special_tokens=False).ids


def download_model(model_dir: pathlib.Path) -> None:
    model_dir.mkdir(parents=True, exist_ok=True)
    sums_path = model_dir / "SHA256SUMS"
    print(f"[puli-local] Fetching SHA256SUMS from {HF_REPO}...", flush=True)
    urllib.request.urlretrieve(f"{HF_BASE_URL}/SHA256SUMS", sums_path)

    files: list[tuple[str, str]] = []
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        parts = line.strip().split()
        if len(parts) >= 2:
            files.append((parts[0], parts[1].lstrip("*")))

    extra = ["config.json", "tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "generation_config.json"]
    known = {name for _, name in files}
    for e in extra:
        if e not in known:
            files.append(("", e))

    for idx, (expected_sha, name) in enumerate(files, 1):
        dest = model_dir / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.exists() and expected_sha:
            h = hashlib.sha256()
            with open(dest, "rb") as f:
                for chunk in iter(lambda: f.read(1024 * 1024), b""):
                    h.update(chunk)
            if h.hexdigest() == expected_sha:
                continue
        elif dest.exists() and not expected_sha and dest.stat().st_size > 0:
            continue

        url = f"{HF_BASE_URL}/{name}"
        tmp = dest.with_suffix(dest.suffix + ".part")
        print(f"[puli-local] ({idx}/{len(files)}) Downloading {name}...", flush=True)
        req = urllib.request.Request(url, headers={"User-Agent": "puli-vulkan/1.0"})
        h = hashlib.sha256()
        with urllib.request.urlopen(req) as resp, open(tmp, "wb") as out:
            while True:
                buf = resp.read(1024 * 1024)
                if not buf:
                    break
                out.write(buf)
                h.update(buf)
        if expected_sha and h.hexdigest() != expected_sha:
            tmp.unlink(missing_ok=True)
            raise RuntimeError(f"SHA-256 mismatch for {name}")
        tmp.replace(dest)
    print(f"[puli-local] Download complete: {model_dir}", flush=True)


def cmd_status(args: argparse.Namespace) -> int:
    model_dir = pathlib.Path(args.model_dir)
    markers = ("config.json", "embedding.st", "head.st", "scales.st", "layer-51.st", "tokenizer.json")
    ready = all((model_dir / m).is_file() for m in markers)
    vk = VulkanEngine(prefer_gpu=not args.cpu_vk)
    info = vk.device_info()
    vk.close()
    print(
        json.dumps(
            {
                "model_id": MODEL_ID,
                "model_dir": str(model_dir),
                "downloaded": ready,
                "vulkan_device": info.get("device"),
                "vulkan_heap_gib": round(info.get("heap_bytes", 0) / (1024**3), 2),
            },
            indent=2,
            ensure_ascii=False,
        )
    )
    return 0


def cmd_bench(args: argparse.Namespace) -> int:
    vk = VulkanEngine(prefer_gpu=not args.cpu_vk)
    info = vk.device_info()
    M, K = 6656, 6656
    rng = np.random.default_rng(42)
    q = rng.integers(0, 243, size=(M * K + 4) // 5, dtype=np.uint8)
    s = rng.integers(100, 150, size=(M, K // 128), dtype=np.uint8)
    g = rng.integers(0, 256, size=(M, K // 64), dtype=np.uint8)
    r = np.ones((M,), dtype=np.float32) * 0.05
    d = np.ones((K,), dtype=np.float32)
    mat = vk.upload_ternary(M, K, q, s, g, r, d)
    x = rng.standard_normal((1, K)).astype(np.float32)
    vk.linear(mat, x)  # warmup
    iters = 20
    t0 = time.monotonic()
    for _ in range(iters):
        vk.linear(mat, x)
    dt = (time.monotonic() - t0) / iters
    bytes_read = M * (K // 4 + K // 64 + (K // 128) * 2)
    gbps = (bytes_read / dt) / 1e9
    est_tok_s = gbps / 7.0  # ~7 GB weights per decode token
    vk.close()
    print(
        json.dumps(
            {
                "device": info.get("device"),
                "matrix": f"{M}x{K}",
                "ms_per_matvec": round(dt * 1000.0, 2),
                "effective_gbps": round(gbps, 2),
                "estimated_decode_tok_s": round(est_tok_s, 2),
            },
            indent=2,
            ensure_ascii=False,
        )
    )
    return 0


def cmd_ask(args: argparse.Namespace) -> int:
    from tokenizers import Tokenizer

    model_dir = pathlib.Path(args.model_dir)
    if not (model_dir / "layer-51.st").is_file():
        print(f"Model not downloaded yet. Run: puli-local download", file=sys.stderr)
        return 1
    prompt = " ".join(args.prompt).strip()
    if not prompt:
        prompt = sys.stdin.read().strip()
    ids = render_chat_prompt(model_dir, [{"role": "user", "content": prompt}], strength=args.strength)
    tok = Tokenizer.from_file(str(model_dir / "tokenizer.json"))
    model = PuliVulkanModel(model_dir, ctx_len=args.ctx_size, prefer_gpu=not args.cpu_vk)
    try:
        t0 = time.monotonic()
        gen = list(model.generate(ids, max_tokens=args.max_tokens))
        dt = max(1e-6, time.monotonic() - t0)
        raw = tok.decode(gen, skip_special_tokens=False)
        if args.raw:
            print(raw)
        else:
            parsed = parse_atem_output(raw)
            print(parsed["content"] or raw)
        print(f"[{len(gen)} tokens in {dt:.1f}s ({len(gen)/dt:.2f} tok/s)]", file=sys.stderr)
    finally:
        model.close()
    return 0


def cmd_serve(args: argparse.Namespace) -> int:
    from tokenizers import Tokenizer

    model_dir = pathlib.Path(args.model_dir)
    if not (model_dir / "layer-51.st").is_file():
        print("Model not downloaded yet. Run: puli-local download", file=sys.stderr)
        return 1
    tok = Tokenizer.from_file(str(model_dir / "tokenizer.json"))
    model = PuliVulkanModel(model_dir, ctx_len=args.ctx_size, prefer_gpu=not args.cpu_vk)
    lock = threading.Lock()
    state = {"busy": False}

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _send_json(self, status: int, payload: Any) -> None:
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            path = self.path.split("?", 1)[0]
            if path in ("/health", "/healthz"):
                self._send_json(200, {"status": "ok", "model": MODEL_ID, "backend": "puli-vulkan"})
                return
            if path == "/slots":
                self._send_json(200, [{"id": 0, "is_processing": state["busy"]}])
                return
            if path == "/v1/models":
                self._send_json(
                    200,
                    {"object": "list", "data": [{"id": MODEL_ID, "object": "model", "owned_by": "local-vulkan"}]},
                )
                return
            self._send_json(404, {"error": {"message": f"Not found: {path}"}})

        def do_POST(self) -> None:
            if self.path.split("?", 1)[0] != "/v1/chat/completions":
                self._send_json(404, {"error": {"message": "Not found"}})
                return
            length = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(length).decode("utf-8"))
            messages = req.get("messages") or []
            tools = req.get("tools") or None
            stream_mode = bool(req.get("stream", False))
            max_tokens = int(req.get("max_completion_tokens") or req.get("max_tokens") or 1024)
            strength = args.strength
            ids = render_chat_prompt(model_dir, messages, strength=strength, tools=tools)
            cmpl_id = f"chatcmpl-{uuid.uuid4().hex[:12]}"
            created = int(time.time())

            if stream_mode:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()

                def send_sse(payload: dict[str, Any]) -> None:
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
                parser = _AtemStreamParser()
                gen_tokens: list[int] = []
                prev_text = ""
                tool_idx = 0
                with lock:
                    state["busy"] = True
                    try:
                        for t in model.generate(ids, max_tokens=max_tokens):
                            gen_tokens.append(t)
                            full = tok.decode(gen_tokens, skip_special_tokens=False)
                            piece = full[len(prev_text) :]
                            prev_text = full
                            if not piece:
                                continue
                            for kind, val in parser.feed(piece):
                                if kind == "tool_calls":
                                    deltas = []
                                    for tc in val:
                                        deltas.append({"index": tool_idx, **tc})
                                        tool_idx += 1
                                    send_sse(
                                        {
                                            "id": cmpl_id,
                                            "object": "chat.completion.chunk",
                                            "created": created,
                                            "model": MODEL_ID,
                                            "choices": [{"index": 0, "delta": {"tool_calls": deltas}, "finish_reason": None}],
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
                                deltas = []
                                for tc in val:
                                    deltas.append({"index": tool_idx, **tc})
                                    tool_idx += 1
                                send_sse(
                                    {
                                        "id": cmpl_id,
                                        "object": "chat.completion.chunk",
                                        "created": created,
                                        "model": MODEL_ID,
                                        "choices": [{"index": 0, "delta": {"tool_calls": deltas}, "finish_reason": None}],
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
                    finally:
                        state["busy"] = False

                finish_reason = "tool_calls" if parser.tool_calls else "stop"
                send_sse(
                    {
                        "id": cmpl_id,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": MODEL_ID,
                        "choices": [{"index": 0, "delta": {}, "finish_reason": finish_reason}],
                    }
                )
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return

            with lock:
                state["busy"] = True
                try:
                    gen = list(model.generate(ids, max_tokens=max_tokens))
                finally:
                    state["busy"] = False
            raw = tok.decode(gen, skip_special_tokens=False)
            parsed = parse_atem_output(raw)
            msg: dict[str, Any] = {"role": "assistant", "content": parsed["content"]}
            if parsed["reasoning_content"]:
                msg["reasoning_content"] = parsed["reasoning_content"]
            if parsed["tool_calls"]:
                msg["tool_calls"] = parsed["tool_calls"]
            finish_reason = "tool_calls" if parsed["tool_calls"] else "stop"
            self._send_json(
                200,
                {
                    "id": cmpl_id,
                    "object": "chat.completion",
                    "created": created,
                    "model": MODEL_ID,
                    "choices": [{"index": 0, "message": msg, "finish_reason": finish_reason}],
                },
            )

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    srv.daemon_threads = True
    print(f"[puli-local] OpenAI API listening on http://127.0.0.1:{args.port}/v1 (model={MODEL_ID})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
        model.close()
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="puli-local", description="Loyal Puli 1.5 30B local Intel iGPU / Vulkan runner")
    ap.add_argument("--model-dir", default=str(default_model_dir()))
    ap.add_argument("--ctx-size", type=int, default=DEFAULT_CTX_LEN)
    ap.add_argument("--cpu-vk", action="store_true", help="Prefer Vulkan CPU device (llvmpipe) over iGPU")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status", help="Show Vulkan device and model download status")
    sub.add_parser("bench", help="Benchmark packed ternary matvec on Vulkan iGPU")
    sub.add_parser("download", help="Download LoyalAI/Loyal-Puli-1.5-30B (~6.9 GB) with SHA-256 verification")

    p_ask = sub.add_parser("ask", help="Run a one-shot prompt locally on Vulkan")
    p_ask.add_argument("--max-tokens", type=int, default=512)
    p_ask.add_argument("--strength", choices=["low", "medium", "high", "xhigh"], default="low")
    p_ask.add_argument("--raw", action="store_true")
    p_ask.add_argument("prompt", nargs="*")

    p_srv = sub.add_parser("serve", help="Run OpenAI-compatible HTTP server")
    p_srv.add_argument("--port", type=int, default=DEFAULT_PORT)
    p_srv.add_argument("--strength", choices=["low", "medium", "high", "xhigh"], default="low")

    args = ap.parse_args(argv)
    if args.cmd == "status":
        return cmd_status(args)
    if args.cmd == "bench":
        return cmd_bench(args)
    if args.cmd == "download":
        download_model(pathlib.Path(args.model_dir))
        return 0
    if args.cmd == "ask":
        return cmd_ask(args)
    if args.cmd == "serve":
        return cmd_serve(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
