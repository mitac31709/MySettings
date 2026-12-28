#!/usr/bin/env python3
"""Filter X-liked images to keep only 2D illustrations using local ONNX models.

Two lightweight MobileNetV3 ONNX classifiers (CPU-only, ~17 MB each):
  1. deepghs/anime_real_cls      -> reject real photographs
  2. deepghs/anime_classification -> keep only `illustration` (reject comic/3d/bangumi/not_painting)

Reads image paths from CLI arguments or stdin (one path per line) and prints
tab-separated lines:
  <keep|reject|error>\t<reason>\t<path>
"""

import argparse
import os
import sys
from typing import Iterable, Tuple

import numpy as np
import onnxruntime as ort
from PIL import Image, ImageOps

REAL_LABELS = ("anime", "real")
CLS_LABELS = ("3d", "bangumi", "comic", "illustration", "not_painting")


def open_session(model_path: str, threads: int) -> Tuple[ort.InferenceSession, str, Tuple[int, int]]:
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = threads
    opts.inter_op_num_threads = 1
    opts.log_severity_level = 3
    sess = ort.InferenceSession(model_path, sess_options=opts, providers=["CPUExecutionProvider"])
    inp = sess.get_inputs()[0]
    h, w = inp.shape[2], inp.shape[3]
    size = (w, h) if isinstance(w, int) and isinstance(h, int) else (384, 384)
    return sess, inp.name, size


def encode_image(path: str, size: Tuple[int, int]) -> np.ndarray:
    with Image.open(path) as raw:
        img = ImageOps.exif_transpose(raw)
        if img.mode in ("RGBA", "LA") or (img.mode == "P" and "transparency" in img.info):
            bg = Image.new("RGB", img.size, (255, 255, 255))
            rgba = img.convert("RGBA")
            bg.paste(rgba, mask=rgba.split()[3])
            img = bg
        else:
            img = img.convert("RGB")
        img = img.resize(size, Image.Resampling.BILINEAR)
        arr = np.asarray(img, dtype=np.float32) / 255.0
    arr = (arr.transpose(2, 0, 1) - 0.5) / 0.5
    return arr[None, ...]


def iter_paths(cli_paths: list[str]) -> Iterable[str]:
    if cli_paths:
        yield from cli_paths
        return
    for line in sys.stdin:
        path = line.rstrip("\r\n")
        if path:
            yield path


def main() -> int:
    parser = argparse.ArgumentParser(description="Classify images as 2D illustration or not.")
    parser.add_argument(
        "--real-model",
        default=os.environ.get("X_LIKES_ANIME_REAL_MODEL", ""),
        help="Path to deepghs/anime_real_cls ONNX model",
    )
    parser.add_argument(
        "--cls-model",
        default=os.environ.get("X_LIKES_ANIME_CLS_MODEL", ""),
        help="Path to deepghs/anime_classification ONNX model",
    )
    parser.add_argument(
        "--min-anime",
        type=float,
        default=float(os.environ.get("X_LIKES_MIN_ANIME_SCORE", "0.5")),
        help="Minimum anime score from anime_real_cls",
    )
    parser.add_argument(
        "--min-illustration",
        type=float,
        default=float(os.environ.get("X_LIKES_MIN_ILLUSTRATION_SCORE", "0.5")),
        help="Minimum illustration score from anime_classification",
    )
    parser.add_argument(
        "--threads",
        type=int,
        default=int(os.environ.get("X_LIKES_CLASSIFY_THREADS", "2")),
        help="CPU threads for ONNX Runtime",
    )
    parser.add_argument("paths", nargs="*", help="Image paths (defaults to reading lines from stdin)")
    args = parser.parse_args()

    if not args.real_model or not args.cls_model:
        print("x-likes-classify: model paths are required", file=sys.stderr)
        return 2

    real_sess, real_in, real_size = open_session(args.real_model, args.threads)
    cls_sess, cls_in, cls_size = open_session(args.cls_model, args.threads)

    for path in iter_paths(args.paths):
        try:
            x_real = encode_image(path, real_size)
        except Exception as exc:
            print(f"error\t{type(exc).__name__}: {exc}\t{path}", flush=True)
            continue

        real_out = real_sess.run(["output"], {real_in: x_real})[0][0]
        anime_score = float(real_out[0])
        real_score = float(real_out[1])
        if anime_score < args.min_anime:
            print(f"reject\treal={real_score:.3f},anime={anime_score:.3f}\t{path}", flush=True)
            continue

        x_cls = x_real if cls_size == real_size else encode_image(path, cls_size)
        cls_out = cls_sess.run(["output"], {cls_in: x_cls})[0][0]
        top_idx = int(np.argmax(cls_out))
        top_label = CLS_LABELS[top_idx]
        top_score = float(cls_out[top_idx])
        illus_score = float(cls_out[3])

        if top_label == "illustration" and illus_score >= args.min_illustration:
            print(
                f"keep\tillustration={illus_score:.3f},anime={anime_score:.3f}\t{path}",
                flush=True,
            )
        else:
            print(
                f"reject\t{top_label}={top_score:.3f},illustration={illus_score:.3f}\t{path}",
                flush=True,
            )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
