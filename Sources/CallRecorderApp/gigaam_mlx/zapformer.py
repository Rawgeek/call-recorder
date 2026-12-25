"""GigaAM Multilingual v2 — full-context Zapformer encoder + RNN-T on Apple MLX.

Vendored and pruned from aystream/gigaam-mlx commit 3cc96995b7e5d8b5e427933f35b089670567eef6
(MIT License; see LICENSE in this directory). Unused CTC, character tokenizer, v4-only, and
streaming paths have been removed while preserving all Multilingual-v2 parameter names and math.
"""

from typing import Callable, List, Optional, Tuple, Union

import mlx.core as mx
import mlx.nn as nn

from .language import (
    MULTILINGUAL_V2_LANGUAGES,
    LanguageEmbedding,
    LanguageFiLM,
    LanguageLateFusion,
    LanguageSpec,
)
from .model import (
    RNNTDecoder,
    RNNTJoint,
    rnnt_greedy_decode_step_with_frames,
)


# ── Zapformer Activations, Norms, Projections & Interleaved RoPE ──

def swish_l(x: mx.array) -> mx.array:
    return (
        nn.silu(0.639521598815918 * x - 2.087040662765503)
        - 0.021007252857089043 * x
        + 0.2303316444158554
    )


def swish_r(x: mx.array) -> mx.array:
    return (
        nn.silu(0.683202862739563 * x - 0.31602001190185547)
        - 0.012898006476461887 * x
        + 0.133248575988922
    )


def _zap_activation(name: str, variant: str = "r") -> Callable[[mx.array], mx.array]:
    if name.lower() == "silu":
        return nn.silu
    return swish_l if variant == "l" else swish_r


class RMSNorm(nn.Module):
    """Per-feature RMSNorm matching PyTorch RMSNormTorch."""

    def __init__(self, dim: int, eps: float = 1e-6):
        super().__init__()
        self.eps = eps
        self.weight = mx.ones((dim,))

    def __call__(self, x: mx.array) -> mx.array:
        return mx.fast.rms_norm(x, self.weight, self.eps)


class ScalarRmsNorm(nn.Module):
    """Scalar-parameterized RMSNorm matching PyTorch RmsNorm (encoder out_norm)."""

    def __init__(self):
        super().__init__()
        self.scale = mx.array(0.2)
        self.eps = mx.array(0.1)

    def __call__(self, x: mx.array) -> mx.array:
        x_f = x.astype(mx.float32)
        eps = self.eps.astype(mx.float32)
        scale = self.scale.astype(mx.float32)
        x_sq = mx.mean(x_f * x_f, axis=-1, keepdims=True) + eps * eps
        return (x_f * (scale * mx.rsqrt(x_sq))).astype(x.dtype)


class OrthogonalLinear(nn.Module):
    """Scaled linear layer reused in forward and transposed bypass paths."""

    def __init__(self, in_channels: int, out_channels: int, weight_rms: float = 0.3):
        super().__init__()
        self.weight = mx.zeros((out_channels, in_channels))
        self.weight_scale = (in_channels ** -0.5) / weight_rms

    def __call__(self, x: mx.array, transpose: bool = False) -> mx.array:
        weight = self.weight * self.weight_scale
        return x @ weight if transpose else x @ weight.T


_ROPE_CACHE: dict[Tuple[int, float], Tuple[mx.array, mx.array]] = {}


def create_zapformer_rope(
    length: int, dim: int = 32, base: float = 10000.0
) -> Tuple[mx.array, mx.array]:
    """Return cached F16-rounded interleaved RoPE tables (cos, sin) of shape (1, 1, length, dim // 2)."""
    key = (dim, base)
    cached = _ROPE_CACHE.get(key)
    if cached is None or cached[0].shape[2] < length:
        alloc_len = max(length, 2048 if cached is None else cached[0].shape[2] * 2)
        inv_freq = 1.0 / (base ** (mx.arange(0, dim, 2, dtype=mx.float32) / dim))
        t = mx.arange(alloc_len, dtype=mx.float32)
        freqs = mx.outer(t, inv_freq)
        # Round through float16 to match ai-sage/GigaAM checkpoint rope_bank tables
        cos = mx.cos(freqs).astype(mx.float16).astype(mx.float32)[None, None, :, :]
        sin = mx.sin(freqs).astype(mx.float16).astype(mx.float32)[None, None, :, :]
        mx.eval(cos, sin)
        cached = (cos, sin)
        _ROPE_CACHE[key] = cached
    return cached[0][:, :, :length, :], cached[1][:, :, :length, :]


def apply_zapformer_rope(x: mx.array, cos: mx.array, sin: mx.array) -> mx.array:
    """Apply interleaved RoPE to tensor of shape (B, H, S, D)."""
    B, H, S, D = x.shape
    c = cos[:, :, :S, :].astype(x.dtype)
    s = sin[:, :, :S, :].astype(x.dtype)
    x_pair = x.reshape(B, H, S, D // 2, 2)
    x0 = x_pair[..., 0]
    x1 = x_pair[..., 1]
    y0 = x0 * c - x1 * s
    y1 = x0 * s + x1 * c
    return mx.stack([y0, y1], axis=-1).reshape(B, H, S, D)


# ── Zapformer Frontend & Layer Blocks ────────────────────────────

class ZapformerConvNeXt(nn.Module):
    """Causal 2D ConvNeXt block operating on NHWC tensors."""

    def __init__(self, channels: int = 128, activation: str = "swish"):
        super().__init__()
        self.depthwise_conv = nn.Conv2d(channels, channels, kernel_size=3, groups=channels, padding=0)
        self.pointwise_conv1 = nn.Conv2d(channels, channels * 3, kernel_size=1)
        self.pointwise_conv2 = nn.Conv2d(channels * 3, channels, kernel_size=1)
        self._act = _zap_activation(activation, "l")

    def __call__(self, x: mx.array) -> mx.array:
        residual = x
        x = mx.pad(x, [(0, 0), (2, 0), (1, 1), (0, 0)])
        x = self.depthwise_conv(x)
        x = self._act(self.pointwise_conv1(x))
        return residual + self.pointwise_conv2(x)


class ZapformerFrontend(nn.Module):
    """Causal 2D Conv + ConvNeXt 4x time-frequency subsampling frontend."""

    def __init__(
        self,
        feat_in: int = 64,
        dim: int = 1024,
        channels: Tuple[int, int, int] = (16, 64, 128),
        activation: str = "swish",
    ):
        super().__init__()
        c1, c2, c3 = channels
        self.conv1 = nn.Conv2d(1, c1, kernel_size=3, stride=1, padding=0)
        self.conv2 = nn.Conv2d(c1, c2, kernel_size=3, stride=2, padding=(1, 0))
        self.conv3 = nn.Conv2d(c2, c3, kernel_size=3, stride=2, padding=(1, 0))
        self.convnext = ZapformerConvNeXt(c3, activation=activation)
        freq_out = ((feat_in - 1) // 2 - 1) // 2
        self.out = nn.Linear(c3 * freq_out, dim)
        self._act = _zap_activation(activation, "r")

    def _flatten_nhwc(self, x: mx.array) -> mx.array:
        B, T, F, C = x.shape
        return mx.transpose(x, (0, 1, 3, 2)).reshape(B, T, C * F)

    def __call__(
        self, x: mx.array, lengths: Optional[mx.array] = None
    ) -> Tuple[mx.array, Union[int, mx.array]]:
        if lengths is None:
            x = mx.expand_dims(x, axis=-1)  # (B, T, 64, 1)
            x = self._act(self.conv1(mx.pad(x, [(0, 0), (2, 0), (1, 1), (0, 0)])))
            x = self._act(self.conv2(x))
            x = self._act(self.conv3(x))
            x = self.convnext(x)
            x = self._flatten_nhwc(x)
            return self.out(x), x.shape[1]

        cur_len = mx.maximum(lengths.astype(mx.int32), 0)
        valid = mx.arange(x.shape[1])[None, :] < cur_len[:, None]
        x = mx.expand_dims(x * valid[..., None].astype(x.dtype), axis=-1)

        x = self._act(self.conv1(mx.pad(x, [(0, 0), (2, 0), (1, 1), (0, 0)])))
        x = x * valid[:, :, None, None].astype(x.dtype)

        x = self._act(self.conv2(x))
        cur_len = (cur_len + 1) // 2
        valid = mx.arange(x.shape[1])[None, :] < cur_len[:, None]
        x = x * valid[:, :, None, None].astype(x.dtype)

        x = self._act(self.conv3(x))
        cur_len = (cur_len + 1) // 2
        valid = mx.arange(x.shape[1])[None, :] < cur_len[:, None]
        x = x * valid[:, :, None, None].astype(x.dtype)

        x = self.convnext(x)
        x = self._flatten_nhwc(x)
        return self.out(x) * valid[..., None].astype(x.dtype), cur_len


class ZapformerFeedForward(nn.Module):
    def __init__(self, dim: int, multiple: int, activation: str = "swish"):
        super().__init__()
        self.in_proj = nn.Linear(dim, dim * multiple)
        self.out_proj = nn.Linear(dim * multiple, dim)
        self._act = _zap_activation(activation, "r")

    def __call__(self, x: mx.array) -> mx.array:
        return self.out_proj(self._act(self.in_proj(x)))


class ZapformerAttention(nn.Module):
    """Gated multi-head self-attention with RMSNorm + interleaved RoPE on Q/K."""

    def __init__(self, dim: int, heads: int, qdim: int = 64, vdim: int = 64):
        super().__init__()
        self.heads = heads
        self.qdim = qdim
        self.vdim = vdim
        self.scale = qdim ** -0.5
        self.in_norm = RMSNorm(dim)
        self.qk_in_proj = nn.Linear(dim, 2 * heads * qdim)
        self.vg_in_proj = nn.Linear(dim, 3 * heads * vdim)
        self.out_proj = nn.Linear(heads * vdim, dim)

    def __call__(
        self,
        x_qk: mx.array,
        x_vg: mx.array,
        cos: mx.array,
        sin: mx.array,
        attn_mask: Optional[mx.array] = None,
        offset: int = 0,
        all_masked: Optional[mx.array] = None,
    ) -> mx.array:
        B, T, _ = x_qk.shape
        q, k = mx.split(self.qk_in_proj(self.in_norm(x_qk)), 2, axis=-1)
        q = apply_zapformer_rope(
            q.reshape(B, T, self.heads, self.qdim).transpose(0, 2, 1, 3), cos, sin
        )
        k = apply_zapformer_rope(
            k.reshape(B, T, self.heads, self.qdim).transpose(0, 2, 1, 3), cos, sin
        )

        v, gate_in, gate_out = mx.split(self.vg_in_proj(x_vg), 3, axis=-1)
        v = (v * mx.sigmoid(gate_in)).reshape(B, T, self.heads, self.vdim).transpose(0, 2, 1, 3)

        q_slice = q[:, :, offset:, :]
        if all_masked is not None:
            q_slice = mx.where(all_masked, 0.0, q_slice)
            if attn_mask is not None:
                attn_mask = attn_mask | all_masked

        out = mx.fast.scaled_dot_product_attention(
            q_slice, k, v, scale=self.scale, mask=attn_mask
        )
        out = out.transpose(0, 2, 1, 3).reshape(B, T - offset, self.heads * self.vdim)
        return self.out_proj(out * mx.sigmoid(gate_out[:, offset:, :]))


class ZapformerConvolution(nn.Module):
    """Depthwise Conv1d + context-weighted mean pooling + gated activation projection."""

    def __init__(self, dim: int, kernel: int = 5, activation: str = "swish"):
        super().__init__()
        self.radius = (kernel - 1) // 2
        self.in_proj = nn.Linear(dim, 2 * dim)
        self.depthwise_conv = nn.Conv1d(
            dim, dim, kernel_size=kernel, padding=self.radius, groups=dim
        )
        self.weighted_mean_weights = mx.zeros((dim,))
        self.out_proj = nn.Linear(dim, dim)
        self._act = _zap_activation(activation, "r")

    def __call__(self, x: mx.array, valid: mx.array) -> mx.array:
        x, gate = mx.split(self.in_proj(x), 2, axis=-1)
        x = x * valid[..., None].astype(x.dtype)

        valid_f = valid.astype(mx.float32)
        denom = mx.maximum(mx.sum(valid_f, axis=1, keepdims=True), 1.0)[..., None]
        mean = (
            mx.sum(x.astype(mx.float32), axis=1, keepdims=True) / denom
        ).astype(x.dtype) * self.weighted_mean_weights

        y = self.depthwise_conv(x)
        return self.out_proj(self._act((y + mean) * mx.sigmoid(gate)))


class ZapformerLayer(nn.Module):
    def __init__(
        self,
        dim: int,
        heads: int,
        qdim: int,
        vdim: int,
        multiple: int,
        kernel: int,
        activation: str = "swish",
    ):
        super().__init__()
        self.feed_forward1 = ZapformerFeedForward(dim, multiple, activation=activation)
        self.self_attn = ZapformerAttention(dim, heads, qdim, vdim)
        self.conv_module = (
            ZapformerConvolution(dim, kernel, activation=activation) if kernel > 0 else None
        )
        self.feed_forward2 = (
            ZapformerFeedForward(dim, multiple, activation=activation) if kernel > 0 else None
        )
        self.norm = RMSNorm(dim)

    def __call__(
        self,
        x: mx.array,
        cos: mx.array,
        sin: mx.array,
        valid: mx.array,
        attn_mask: Optional[mx.array],
        all_masked: Optional[mx.array] = None,
    ) -> mx.array:
        residual = x
        qk = x
        x = x + self.feed_forward1(x)
        x = x + self.self_attn(qk, x, cos, sin, attn_mask, all_masked=all_masked)
        if self.conv_module is not None:
            x = x + self.conv_module(x, valid)
        if self.feed_forward2 is not None:
            x = x + self.feed_forward2(x)
        return self.norm(residual + 0.25 * (x - residual))


class ZapformerStack(nn.Module):
    def __init__(
        self,
        input_dim: int,
        dim: int,
        n_layers: int,
        heads: int,
        qdim: int,
        vdim: int,
        multiple: int,
        kernel: int,
        activation: str = "swish",
    ):
        super().__init__()
        self.proj = OrthogonalLinear(input_dim, dim)
        self.layers = [
            ZapformerLayer(dim, heads, qdim, vdim, multiple, kernel, activation=activation)
            for _ in range(n_layers)
        ]
        self.residual_scales = mx.zeros((n_layers + 1,))
        self.input_scale = mx.ones((1,))

    def __call__(
        self,
        x: mx.array,
        cos: mx.array,
        sin: mx.array,
        valid: mx.array,
        attn_mask: Optional[mx.array],
        all_masked: Optional[mx.array] = None,
        layer_hook: Optional[Callable[[mx.array, int], mx.array]] = None,
    ) -> mx.array:
        residual = x
        x = self.proj(x)
        bypass = self.residual_scales[0] * x
        x = self.input_scale * x
        for i, layer in enumerate(self.layers):
            x = layer(x, cos, sin, valid, attn_mask, all_masked=all_masked)
            if layer_hook is not None:
                x = layer_hook(x, i)
            bypass = bypass + self.residual_scales[i + 1] * x
        return residual + self.proj(bypass, transpose=True)


# ── GigaAM Multilingual v2 Encoder & Model ───────────────────────

MULTILINGUAL_V2_FRONTEND_CHANNELS = (16, 64, 128)
MULTILINGUAL_V2_EMBED_DIM = 1024
MULTILINGUAL_V2_STAGES = (
    # (downsampling, dim, layers, heads, qdim, vdim, mult, conv_kernel)
    (1, 1024, 7, 16, 64, 64, 4, 5),
    (2, 1280, 12, 20, 64, 64, 3, 3),
    (1, 1024, 6, 16, 64, 64, 4, 5),
)
MULTILINGUAL_V2_RNNT_CLASSES = 4027
MULTILINGUAL_V2_MAX_SYMBOLS = 3


class ZapformerEncoder(nn.Module):
    """3-stage full-context Zapformer encoder with FiLM language conditioning."""

    def __init__(
        self,
        feat_in: int = 64,
        frontend_channels: Tuple[int, int, int] = MULTILINGUAL_V2_FRONTEND_CHANNELS,
        embed_dim: int = MULTILINGUAL_V2_EMBED_DIM,
        stages: Tuple[Tuple[int, int, int, int, int, int, int, int], ...] = MULTILINGUAL_V2_STAGES,
        activation: str = "swish",
        language_film: Optional[LanguageFiLM] = None,
    ):
        super().__init__()
        self.feat_in = feat_in
        self.feat_out = embed_dim
        self.downsampling_factor = tuple(s[0] for s in stages)
        self.qdims = tuple(s[4] for s in stages)
        self.layer_dims = [dim for (_, dim, layers, _, _, _, _, _) in stages for _ in range(layers)]
        self.language_film = language_film

        self.encoder_embed = ZapformerFrontend(
            feat_in, embed_dim, frontend_channels, activation=activation
        )
        self.encoders = [
            ZapformerStack(
                ds * embed_dim, dim, layers, heads, qdim, vdim, mult, kernel, activation=activation
            )
            for (ds, dim, layers, heads, qdim, vdim, mult, kernel) in stages
        ]
        self.out_norm = ScalarRmsNorm()

    def __call__(
        self,
        features: mx.array,
        lengths: Optional[mx.array] = None,
        lang_embedding: Optional[mx.array] = None,
    ) -> Tuple[mx.array, Union[int, mx.array]]:
        """Encode mel spectrogram (B, T, 64). Pass `lengths` for variable-length batches."""
        features = features.astype(self.out_norm.scale.dtype)
        B = features.shape[0]
        if features.shape[1] < 1:
            out = mx.zeros((B, self.feat_out, 0), dtype=features.dtype)
            return (out, 0) if lengths is None else (out, mx.zeros((B,), dtype=mx.int32))

        has_lengths = lengths is not None
        if has_lengths:
            if not isinstance(lengths, mx.array):
                lengths = mx.array(lengths, dtype=mx.int32)
            x, out_lengths = self.encoder_embed(features, lengths=lengths)
        else:
            x, _ = self.encoder_embed(features)

        original_t = x.shape[1]
        max_ds = max(self.downsampling_factor)
        pad_t = (-original_t) % max_ds
        if pad_t > 0:
            x = mx.pad(x, [(0, 0), (0, pad_t), (0, 0)])

        T_pad = x.shape[1]
        if has_lengths:
            valid_full = mx.arange(T_pad)[None, :] < out_lengths[:, None]
        else:
            valid_full = mx.arange(T_pad)[None, :] < original_t

        layer_offset = 0
        film = self.language_film
        for ds, qdim, stack in zip(self.downsampling_factor, self.qdims, self.encoders):
            if ds > 1:
                x = x * valid_full[..., None].astype(x.dtype)
            x = x.reshape(B, -1, x.shape[-1] * ds)
            valid = valid_full[:, ::ds]
            cos, sin = create_zapformer_rope(x.shape[1], qdim)
            if has_lengths:
                all_masked = (~mx.any(valid, axis=-1, keepdims=True))[:, None, :, None]
                attn_mask = valid[:, None, None, :]
            else:
                all_masked = None
                attn_mask = valid[:, None, None, :] if (pad_t > 0 and ds == 1) else None
            hook = (
                (lambda value, index, off=layer_offset: film(value, off + index, lang_embedding))
                if film is not None and lang_embedding is not None
                else None
            )
            x = stack(x, cos, sin, valid, attn_mask, all_masked=all_masked, layer_hook=hook)
            layer_offset += len(stack.layers)
            x = x.reshape(B, -1, x.shape[-1] // ds)

        out = self.out_norm(x[:, :original_t, :])
        return mx.transpose(out, (0, 2, 1)), (out_lengths if has_lengths else original_t)


class GigaAMMultilingualV2MLX(nn.Module):
    """GigaAM Multilingual v2 e2e on Apple MLX (771M active params, Zapformer + RNN-T)."""

    def __init__(self, default_language: Optional[LanguageSpec] = None):
        super().__init__()
        self.model_type = "rnnt"
        self.num_classes = MULTILINGUAL_V2_RNNT_CLASSES
        self.max_symbols_per_step = MULTILINGUAL_V2_MAX_SYMBOLS
        self.default_language = default_language

        layer_dims = [
            dim
            for (_, dim, layers, _, _, _, _, _) in MULTILINGUAL_V2_STAGES
            for _ in range(layers)
        ]
        language_film = LanguageFiLM(
            layer_dims, embedding_dim=128, every_n=4, placement="every_n"
        )
        self.encoder = ZapformerEncoder(
            frontend_channels=MULTILINGUAL_V2_FRONTEND_CHANNELS,
            embed_dim=MULTILINGUAL_V2_EMBED_DIM,
            stages=MULTILINGUAL_V2_STAGES,
            activation="swish",
            language_film=language_film,
        )
        self.language_embedding = LanguageEmbedding(
            languages=MULTILINGUAL_V2_LANGUAGES,
            num_slots=32,
            embedding_dim=128,
            default_tag=default_language,
        )
        self.language_fusion = LanguageLateFusion(
            width=MULTILINGUAL_V2_EMBED_DIM,
            embedding_dim=128,
            hidden=2048,
        )
        self.decoder = RNNTDecoder(pred_hidden=320, num_classes=self.num_classes)
        self.joint = RNNTJoint(
            enc_hidden=MULTILINGUAL_V2_EMBED_DIM,
            pred_hidden=320,
            joint_hidden=320,
            num_classes=self.num_classes,
        )

    def encode_language(self, language=None, batch_size: int = 1) -> mx.array:
        """Encode language tag(s)/mixtures for FiLM and late fusion."""
        resolved = self.default_language if language is None else language
        return self.language_embedding(resolved, batch_size=batch_size)

    def encode(
        self,
        features: mx.array,
        lengths: Optional[mx.array] = None,
        language=None,
    ) -> Tuple[mx.array, Union[int, mx.array]]:
        """Run Zapformer encoder in full-context mode. Input: (B, T, 64) mel spectrogram."""
        lang_emb = self.encode_language(language, features.shape[0])
        encoded, out_lens = self.encoder(features, lengths=lengths, lang_embedding=lang_emb)
        if encoded.shape[2] > 0:
            encoded = self.language_fusion(encoded, lang_emb)
        return encoded, out_lens

    def decode_with_timestamps(
        self, encoded: mx.array, seq_len: int
    ) -> Tuple[List[int], List[int]]:
        """Decode (batch=1) returning (token_ids, token_frames)."""
        tokens, frames, _, _, _, _ = rnnt_greedy_decode_step_with_frames(
            self.decoder, self.joint, encoded, seq_len, max_symbols=self.max_symbols_per_step
        )
        return tokens, frames
