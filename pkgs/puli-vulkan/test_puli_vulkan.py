#!/usr/bin/env python3
"""Numerical verification tests for puli-vulkan against official codec.py math."""

from __future__ import annotations

import gc
import json
import os
import struct
import tempfile
import unittest
from pathlib import Path

import numpy as np

import puli_local


def ref_unpack_ternary(q_base3: np.ndarray, s_u8: np.ndarray, g_u8: np.ndarray, r: np.ndarray, d: np.ndarray) -> np.ndarray:
    M, K128 = s_u8.shape
    K = K128 * 128
    # Unpack 5 trits per byte
    muls = np.array([1, 3, 9, 27, 81], dtype=np.int32)
    trits = ((q_base3.astype(np.int32)[:, None] // muls[None, :]) % 3).reshape(-1)[: M * K].reshape(M, K).astype(np.float32) - 1.0
    lut = np.array([0.62, 0.86, 1.12, 1.48], dtype=np.float32)
    gi = np.stack([(g_u8 >> (2 * i)) & 3 for i in range(4)], axis=-1).reshape(M, K // 16)
    gains = lut[gi]
    sc = np.exp2((s_u8.astype(np.float32) - 128.0) / 24.0) * r[:, None]
    w = (trits.reshape(M, K // 16, 16) * gains[:, :, None]).reshape(M, K128, 128) * sc[:, :, None]
    w = w.reshape(M, K)
    return puli_local.rot512_cpu(w) * d[None, :]


def ref_unpack_quant4(q_u8: np.ndarray, s_f16: np.ndarray, d: np.ndarray) -> np.ndarray:
    M, K64 = s_f16.shape
    K = K64 * 64
    lo = (q_u8 & 15).astype(np.float32)
    hi = (q_u8 >> 4).astype(np.float32)
    vals = np.stack([lo, hi], axis=-1).reshape(M, K64, 64) - 7.5
    w = (vals * s_f16.astype(np.float32)[:, :, None]).reshape(M, K)
    return puli_local.rot512_cpu(w) * d[None, :]


def ref_unpack_quant8(q_i8: np.ndarray, s_f16: np.ndarray, d: np.ndarray) -> np.ndarray:
    M, K64 = s_f16.shape
    K = K64 * 64
    w = (q_i8.astype(np.float32).reshape(M, K64, 64) * s_f16.astype(np.float32)[:, :, None]).reshape(M, K)
    return puli_local.rot512_cpu(w) * d[None, :]


class SafetensorsFileTest(unittest.TestCase):
    def test_close_with_lingering_array_and_double_close(self) -> None:
        header = json.dumps({"w": {"dtype": "U8", "shape": [4], "data_offsets": [0, 4]}}).encode()
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "tiny.st"
            path.write_bytes(struct.pack("<Q", len(header)) + header + b"abcd")
            with puli_local.SafetensorsFile(path) as sf:
                arr = sf.raw_array("w")
                self.assertEqual(arr.tolist(), [97, 98, 99, 100])
                # arr remains alive here; close must not raise BufferError.
                sf.close()
                sf.close()
            gc.collect()


class PuliVulkanTest(unittest.TestCase):
    def setUp(self) -> None:
        self.prefer_gpu = os.environ.get("PULI_TEST_PREFER_GPU", "1") == "1"
        self.vk = puli_local.VulkanEngine(prefer_gpu=self.prefer_gpu)

    def tearDown(self) -> None:
        self.vk.close()

    def test_ternary_matvec_and_batch_match_codec(self) -> None:
        rng = np.random.default_rng(123)
        M, K = 64, 1024
        q = rng.integers(0, 243, size=(M * K + 4) // 5, dtype=np.uint8)
        s = rng.integers(100, 156, size=(M, K // 128), dtype=np.uint8)
        g = rng.integers(0, 256, size=(M, K // 64), dtype=np.uint8)
        r = rng.uniform(0.02, 0.2, size=(M,)).astype(np.float32)
        d = rng.uniform(-1.5, 1.5, size=(K,)).astype(np.float32)

        mat = self.vk.upload_ternary(M, K, q, s, g, r, d)
        w_ref = ref_unpack_ternary(q, s, g, r, d)

        for W in (1, 3, 10):
            x = rng.standard_normal((W, K)).astype(np.float32)
            y_vk = self.vk.linear(mat, x)
            y_ref = x @ w_ref.T
            np.testing.assert_allclose(y_vk, y_ref, rtol=2e-2, atol=2e-2)

    def test_quant4_quant8_and_multi_match_codec(self) -> None:
        rng = np.random.default_rng(456)
        M, K = 48, 512
        q4 = rng.integers(0, 256, size=(M, K // 2), dtype=np.uint8)
        s4 = rng.uniform(0.01, 0.1, size=(M, K // 64)).astype(np.float16)
        d4 = rng.uniform(-1.0, 1.0, size=(K,)).astype(np.float32)
        m4 = self.vk.upload_quant(M, K, 4, q4, s4.view(np.uint16), d4)
        w4_ref = ref_unpack_quant4(q4, s4, d4)

        q8 = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        s8 = rng.uniform(0.005, 0.05, size=(M, K // 64)).astype(np.float16)
        d8 = rng.uniform(-1.0, 1.0, size=(K,)).astype(np.float32)
        m8 = self.vk.upload_quant(M, K, 8, q8, s8.view(np.uint16), d8)
        w8_ref = ref_unpack_quant8(q8, s8, d8)

        x = rng.standard_normal((2, K)).astype(np.float32)
        y4, y8 = self.vk.linear_multi([m4, m8], x)
        np.testing.assert_allclose(y4, x @ w4_ref.T, rtol=1e-2, atol=1e-2)
        np.testing.assert_allclose(y8, x @ w8_ref.T, rtol=1e-2, atol=1e-2)

    def test_atem_parser(self) -> None:
        raw = " to=self<|message|>thought<|eom|><|start|>assistant to=user<|message|>answer<|eot|>"
        parsed = puli_local.parse_atem_output(raw)
        self.assertEqual(parsed["reasoning_content"], "thought")
        self.assertEqual(parsed["content"], "answer")


if __name__ == "__main__":
    unittest.main()
