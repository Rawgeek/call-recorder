"""Minimal offline MLX inference package for GigaAM-Multilingual-v2.

Vendored from https://github.com/aystream/gigaam-mlx at commit
3cc96995b7e5d8b5e427933f35b089670567eef6 (v0.4.1, MIT License; see LICENSE in this directory).
"""

from __future__ import annotations

import os
from typing import Optional, Union

import mlx.core as mx

from .audio import SAMPLE_RATE, WIN_LENGTH, compute_mel, split_audio
from .language import MULTILINGUAL_V2_LANGUAGES, LanguageEmbedding, LanguageSpec
from .timestamps import compute_frame_shift, frames_to_words
from .zapformer import GigaAMMultilingualV2MLX

__version__ = "0.4.1"

__all__ = [
    "GigaAMMultilingualV2MLX",
    "LanguageEmbedding",
    "MULTILINGUAL_V2_LANGUAGES",
    "SAMPLE_RATE",
    "WIN_LENGTH",
    "compute_frame_shift",
    "compute_mel",
    "frames_to_words",
    "load_local_multilingual_model",
    "split_audio",
]

_KEEP_FP32_PREFIXES = ("language_embedding.", "language_fusion.")


def _parse_dtype(dtype: Optional[Union[str, mx.Dtype]]) -> mx.Dtype:
    if dtype is None or dtype == "float16" or dtype == mx.float16:
        return mx.float16
    if dtype == "float32" or dtype == mx.float32:
        return mx.float32
    raise ValueError(f"Unsupported dtype '{dtype}'. Use 'float16' or 'float32'.")


def _cast_weights(weights: dict, dtype: Optional[Union[str, mx.Dtype]]) -> list[tuple[str, mx.array]]:
    target = _parse_dtype(dtype)
    casted: list[tuple[str, mx.array]] = []
    for key, value in weights.items():
        desired = mx.float32 if key.startswith(_KEEP_FP32_PREFIXES) else target
        if mx.issubdtype(value.dtype, mx.floating) and value.dtype != desired:
            casted.append((key, value.astype(desired)))
        else:
            casted.append((key, value))
    return casted


def load_local_multilingual_model(
    model_dir: str,
    *,
    dtype: Optional[Union[str, mx.Dtype]] = "float16",
    language: Optional[LanguageSpec] = "auto",
):
    """Load GigaAM-Multilingual-v2 and its SentencePiece tokenizer strictly from a local folder."""
    from sentencepiece import SentencePieceProcessor

    weights_path = os.path.join(model_dir, "weights.safetensors")
    tokenizer_path = os.path.join(model_dir, "tokenizer.model")
    if not os.path.exists(weights_path):
        raise FileNotFoundError(f"Missing weights.safetensors in {model_dir}")
    if not os.path.exists(tokenizer_path):
        raise FileNotFoundError(f"Missing tokenizer.model in {model_dir}")

    weights = mx.load(weights_path)
    model = GigaAMMultilingualV2MLX(default_language=language)
    model.load_weights(_cast_weights(weights, dtype))
    mx.eval(model.parameters())

    tokenizer = SentencePieceProcessor()
    tokenizer.load(tokenizer_path)
    return model, tokenizer
