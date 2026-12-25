"""RNN-T decoder, joint network, and greedy decoding with frame alignment for GigaAM-Multilingual-v2.

Vendored and pruned from aystream/gigaam-mlx commit 3cc96995b7e5d8b5e427933f35b089670567eef6
(MIT License; see LICENSE in this directory). Legacy Conformer, CTC, and batched decoders not used
by GigaAM-Multilingual-v2 have been removed.
"""

from typing import List, Optional, Tuple

import mlx.core as mx
import mlx.nn as nn


class RNNTDecoder(nn.Module):
    def __init__(self, pred_hidden: int = 320, num_classes: int = 4027):
        super().__init__()
        self.pred_hidden = pred_hidden
        self.blank_id = num_classes - 1
        self.embed = nn.Embedding(num_classes, pred_hidden)
        self.lstm = nn.LSTM(pred_hidden, pred_hidden)

    def predict(
        self, x: Optional[mx.array], state: Optional[Tuple[mx.array, mx.array]]
    ) -> Tuple[mx.array, Tuple[mx.array, mx.array]]:
        if x is not None:
            emb = self.embed(x)
        else:
            emb = mx.zeros((1, 1, self.pred_hidden), dtype=self.embed.weight.dtype)
        if state is not None:
            h, c = state
            all_hidden, all_cell = self.lstm(emb, h, c)
        else:
            all_hidden, all_cell = self.lstm(emb)
        return all_hidden, (all_hidden[:, -1, :], all_cell[:, -1, :])


class RNNTJoint(nn.Module):
    def __init__(
        self,
        enc_hidden: int = 1024,
        pred_hidden: int = 320,
        joint_hidden: int = 320,
        num_classes: int = 4027,
    ):
        super().__init__()
        self.enc_proj = nn.Linear(enc_hidden, joint_hidden)
        self.pred_proj = nn.Linear(pred_hidden, joint_hidden)
        self.out = nn.Linear(joint_hidden, num_classes)

    def __call__(self, enc: mx.array, pred: mx.array) -> mx.array:
        e = mx.expand_dims(self.enc_proj(enc), axis=2)
        p = mx.expand_dims(self.pred_proj(pred), axis=1)
        joint = nn.relu(e + p)
        logits = self.out(joint)
        return logits - mx.logsumexp(logits, axis=-1, keepdims=True)


def rnnt_greedy_decode_step_with_frames(
    decoder: RNNTDecoder,
    joint: RNNTJoint,
    encoded: mx.array,
    seq_len: int,
    max_symbols: int = 3,
    last_label: Optional[int] = None,
    state: Optional[Tuple[mx.array, mx.array]] = None,
    pred_p: Optional[mx.array] = None,
    new_state: Optional[Tuple[mx.array, mx.array]] = None,
    window: int = 32,
) -> Tuple[
    List[int],
    List[int],
    Optional[int],
    Optional[Tuple[mx.array, mx.array]],
    Optional[mx.array],
    Optional[Tuple[mx.array, mx.array]],
]:
    """RNNT greedy decoding (batch=1) returning tokens, emission frames, and decoder state."""
    if encoded.shape[0] != 1:
        raise ValueError(f"Greedy decoding expects batch size 1, got {encoded.shape[0]}")
    if seq_len <= 0 or max_symbols <= 0:
        return [], [], last_label, state, pred_p, new_state

    blank_id = decoder.blank_id
    enc_frames = encoded[0, :, :seq_len].T.astype(joint.enc_proj.weight.dtype)
    enc_proj = joint.enc_proj(enc_frames)
    mx.eval(enc_proj)

    tokens: List[int] = []
    token_frames: List[int] = []
    t = 0
    symbols = 0
    while t < seq_len:
        if pred_p is None:
            x_tok = mx.array([[last_label]]) if last_label is not None else None
            g, new_state = decoder.predict(x_tok, state)
            pred_p = joint.pred_proj(g)[0, 0]
            mx.eval(pred_p, new_state[0], new_state[1])

        end = min(t + window, seq_len)
        logits = joint.out(nn.relu(enc_proj[t:end] + pred_p))
        ks = mx.argmax(logits, axis=-1).tolist()

        found = -1
        for delta, k in enumerate(ks):
            if k != blank_id:
                found = delta
                break

        if found == -1:
            t = end
            symbols = 0
        else:
            t += found
            symbols = 1 if found > 0 else symbols + 1
            k = ks[found]
            tokens.append(k)
            token_frames.append(t)
            last_label = k
            state = new_state
            pred_p = None
            if symbols >= max_symbols:
                t += 1
                symbols = 0

    return tokens, token_frames, last_label, state, pred_p, new_state
