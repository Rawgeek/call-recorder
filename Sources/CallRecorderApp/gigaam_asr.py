#!/usr/bin/env python3
"""Transcribe one recording with GigaAM-Multilingual-v2 on Apple MLX.

This script loads weights strictly from a local folder (zero network calls), reads the 16 kHz
mono 16-bit PCM WAV produced by Call Recorder directly through Python's standard `wave` module
(no `ffmpeg` lookup on `PATH`), splits long audio at quiet points, and decodes each piece with
word-level timestamp alignment. A piece that raises or loops is retried as both of its halves
with exact call-clock offsets; genuine silence exits cleanly with zero segments while complete
decoder failure exits with code 4.

Usage:
  python3 -B gigaam_asr.py --model <folder> --audio <wav> --output <json> [--language auto|ru|en|ru-en]
  python3 -B gigaam_asr.py --self-check
  python3 -B gigaam_asr.py --retry-check
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import wave
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")

SCRIPT_DIR = str(Path(__file__).resolve().parent)
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

#: What an import the reading needs failed with, or None when everything is in place.
RUNTIME_IMPORT_ERROR: str | None = None

try:
    import mlx.core as mx
    import numpy as np
    import sentencepiece  # noqa: F401 - verified for runtime completeness
except Exception as error:  # noqa: BLE001 - reported, not swallowed
    RUNTIME_IMPORT_ERROR = str(error)
    mx = None
    np = None

SUPPORTED_LANGUAGES: tuple[str, ...] = (
    "ru",
    "en",
    "kk",
    "ky",
    "uz",
    "be",
    "fr",
    "es",
    "ba",
    "ka",
    "hy",
    "ro",
    "tk",
    "az",
    "tg",
    "de",
    "it",
    "nl",
    "pl",
    "pt",
    "tt",
)

#: Share of one repeated word above which an answer is read as a loop rather than as speech.
REPEAT_SHARE_LIMIT = 0.25

#: A loop is a long answer with no variety, so the check is only worth running past this length.
REPEAT_COUNT_FLOOR = 40

#: Copies of one phrase inside an answer that are a decoder loop rather than emphasis.
PHRASE_COPY_FLOOR = 3
PHRASE_MINIMUM_WORDS = 2
PHRASE_MAXIMUM_WORDS = 8
PHRASE_SHARE_LIMIT = 0.5

#: Peak amplitude below which a chunk is treated as silence rather than speech.
SILENCE_PEAK_FLOOR = 1e-4


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Read a recording with GigaAM Multilingual v2.")
    parser.add_argument("--model", help="Folder holding the local MLX model files.")
    parser.add_argument("--audio", help="16 kHz mono 16-bit PCM WAV to read.")
    parser.add_argument("--output", help="Where the JSON transcript payload goes.")
    parser.add_argument(
        "--language",
        default="auto",
        help="Language code, mixture (e.g. ru-en), or auto.",
    )
    parser.add_argument("--chunk-seconds", type=float, default=20.0)
    parser.add_argument(
        "--dtype",
        default="float16",
        choices=("float16", "float32"),
        help="Compute precision for the encoder and RNN-T decoder (language layers stay FP32).",
    )
    parser.add_argument(
        "--hotwords",
        default="",
        help="Accepted for CLI compatibility; post-decode glossary correction runs in the app.",
    )
    parser.add_argument(
        "--self-check",
        action="store_true",
        help="Answer the loop and language questions for the built-in examples, without a model",
    )
    parser.add_argument(
        "--retry-check",
        action="store_true",
        help="Answer the retry question for the built-in scenarios, without a model",
    )
    return parser.parse_args()


def resolve_language(requested: str) -> str:
    """Normalize a requested language tag for GigaAM-Multilingual-v2, falling back to auto."""
    cleaned = (requested or "").strip().lower()
    if cleaned in ("", "auto", "unknown"):
        return "auto"
    parts = [part.strip() for part in cleaned.split("-") if part.strip()]
    if not parts:
        return "auto"
    supported = set(SUPPORTED_LANGUAGES)
    if all(part in supported for part in parts):
        unique_ordered = list(dict.fromkeys(parts))
        return "-".join(unique_ordered)
    print(
        f"unsupported local language '{requested}'; falling back to auto",
        file=sys.stderr,
    )
    return "auto"


def read_wav_16k_mono(path: str) -> "np.ndarray":
    """Read a 16 kHz mono 16-bit signed PCM WAV directly without invoking ffmpeg."""
    with wave.open(path, "rb") as handle:
        channels = handle.getnchannels()
        sample_width = handle.getsampwidth()
        sample_rate = handle.getframerate()
        if channels != 1 or sample_width != 2 or sample_rate != 16_000:
            raise ValueError(
                f"expected 16 kHz mono 16-bit PCM WAV, got {sample_rate} Hz, "
                f"{channels} channel(s), {sample_width * 8}-bit"
            )
        frames = handle.readframes(handle.getnframes())
    if not frames:
        return np.zeros((0,), dtype=np.float32)
    return np.frombuffer(frames, dtype="<i2").astype(np.float32) / 32768.0


def spoken_words(text: str) -> list[str]:
    return [word for word in (text or "").replace("\n", " ").split(" ") if word]


def is_looping(text: str) -> bool:
    """Whether an answer is a decoder loop rather than speech."""
    tokens = spoken_words(text)
    if len(tokens) >= REPEAT_COUNT_FLOOR * 2:
        counts: dict[str, int] = {}
        for token in tokens:
            counts[token] = counts.get(token, 0) + 1
        if max(counts.values()) / len(tokens) >= REPEAT_SHARE_LIMIT:
            return True
    return repeated_phrase_copies(tokens) >= PHRASE_COPY_FLOOR


def non_overlapping_copies(phrase: tuple[str, ...], tokens: list[str]) -> int:
    """How many copies of one phrase sit end to end, the way the app's cleaning pass takes them."""
    count = 0
    index = 0
    length = len(phrase)
    while index + length <= len(tokens):
        if tuple(tokens[index : index + length]) == phrase:
            count += 1
            index += length
        else:
            index += 1
    return count


def repeated_phrase_copies(tokens: list[str]) -> int:
    """The copies the longest repeated phrase makes up, when they are most of the answer."""
    if len(tokens) < PHRASE_MINIMUM_WORDS * PHRASE_COPY_FLOOR:
        return 0
    longest = min(PHRASE_MAXIMUM_WORDS, len(tokens) // PHRASE_COPY_FLOOR)
    for length in range(longest, PHRASE_MINIMUM_WORDS - 1, -1):
        checked: set[tuple[str, ...]] = set()
        for start in range(0, len(tokens) - length + 1):
            phrase = tuple(tokens[start : start + length])
            if phrase in checked:
                continue
            checked.add(phrase)
            copies = non_overlapping_copies(phrase, tokens)
            if copies < PHRASE_COPY_FLOOR:
                continue
            if (copies - 1) * length / len(tokens) >= PHRASE_SHARE_LIMIT:
                return copies
    return 0


def self_check() -> int:
    """Answer the loop question for the built-in examples, so the rule can be read without a model."""
    examples = [
        ("a phrase three times and nothing else", True, "Thank you. Thank you. Thank you."),
        ("a phrase twice is a person", False, "Thank you. Thank you."),
        (
            "a person agreeing six times in one breath",
            False,
            "да да да да да да просто действительно столько стоит конечно лучше казаться они а может быть",
        ),
        ("one word said eighteen times", True, " ".join(["да"] * 18)),
        ("a short answer with one word repeated", False, "Yes, yes, that is right."),
        (
            "ordinary speech",
            False,
            "The warehouse will ship it on Friday and I will check the numbers.",
        ),
        ("a language written without spaces", False, "ใช่ค่ะแต่ว่าเมื่อก่อนปกติเวลาที่คุณครูใส่ไปในกูเกิล"),
        ("a long answer that repeats one word", True, " ".join(["hello"] * 120)),
    ]
    answers = {
        name: {"looping": is_looping(text), "expected": expected}
        for name, expected, text in examples
    }
    print(json.dumps(answers, ensure_ascii=False, indent=2, sort_keys=True))
    return 0 if all(answer["looping"] == answer["expected"] for answer in answers.values()) else 1


@dataclass
class DecodeAnswer:
    """What one decoded window answered with."""

    text: str
    start: float
    end: float
    generation_tokens: int = 0
    language: str = ""


@dataclass
class PieceReading:
    """What one piece of the call answered with, over every window it was read in."""

    segments: list[dict[str, object]]
    tokens: int = 0
    unreadable: int = 0
    failed_attempts: int = 0
    detected: str = ""


def read_piece(
    decoder: Callable[[float, float], object],
    start: float,
    end: float,
    *,
    index: int,
) -> PieceReading:
    """Reads one piece of the call, halving it when the whole of it cannot be kept."""
    reading = PieceReading(segments=[])

    def attempt(window_start: float, window_end: float, number: int) -> dict[str, object] | None:
        try:
            result = decoder(window_start, window_end)
        except Exception as error:  # noqa: BLE001 - reported, not swallowed
            print(f"piece {index} attempt {number} failed: {error}", file=sys.stderr)
            reading.failed_attempts += 1
            return None
        reading.tokens += int(getattr(result, "generation_tokens", 0) or 0)
        text = (getattr(result, "text", "") or "").strip()
        if is_looping(text):
            print(f"piece {index} attempt {number} looped", file=sys.stderr)
            reading.unreadable += 1
            return None
        if not text:
            return None
        seg_start = float(getattr(result, "start", window_start))
        seg_end = float(getattr(result, "end", window_end))
        seg_start = max(window_start, min(seg_start, window_end))
        seg_end = max(seg_start, min(seg_end, window_end))
        if seg_end <= seg_start:
            seg_start, seg_end = window_start, window_end
        return {"start": round(seg_start, 3), "end": round(seg_end, 3), "text": text}

    whole = attempt(start, end, 0)
    if whole is not None:
        reading.segments.append(whole)
        return reading

    middle = start + (end - start) / 2
    for number, (half_start, half_end) in enumerate(((start, middle), (middle, end)), start=1):
        half = attempt(half_start, half_end, number)
        if half is not None:
            reading.segments.append(half)
    return reading


class ScriptedAnswer:
    """What the model answered with, for a check that reads no audio."""

    def __init__(self, text: str, language: str = "ru", start: float | None = None, end: float | None = None) -> None:
        self.text = text
        self.language = language
        self.generation_tokens = len(text.split())
        if start is not None:
            self.start = start
        if end is not None:
            self.end = end


class ScriptedDecoder:
    """A model that answers by window, and records every window it was asked about."""

    def __init__(self, answers: dict[tuple[float, float], object]) -> None:
        self.answers = answers
        self.calls: list[tuple[float, float]] = []

    def __call__(self, start: float, end: float) -> object:
        self.calls.append((start, end))
        answer = self.answers.get((start, end))
        if isinstance(answer, Exception):
            raise answer
        if answer is None:
            raise LookupError(f"a window no scenario named: {start}-{end}")
        return answer


def retry_check() -> int:
    """Answer the retry question for the built-in scenarios, so the rule reads without a model."""
    piece = (0.0, 15.0)
    whole = ScriptedAnswer("the whole piece answers")
    looped = ScriptedAnswer("Thank you. Thank you. Thank you.")
    silent = ScriptedAnswer("")
    failed = RuntimeError("the decoder fell over")
    first = ScriptedAnswer("the first half of the piece")
    second = ScriptedAnswer("the second half of the piece")
    scenarios = [
        (
            "a whole piece that answers is read once",
            {piece: whole},
            ([(0.0, 15.0)], [(0.0, 15.0)], 0, 0),
        ),
        (
            "a whole piece that loops is read as both halves",
            {piece: looped, (0.0, 7.5): first, (7.5, 15.0): second},
            ([(0.0, 15.0), (0.0, 7.5), (7.5, 15.0)], [(0.0, 7.5), (7.5, 15.0)], 1, 0),
        ),
        (
            "a whole piece that failed is read as both halves",
            {piece: failed, (0.0, 7.5): first, (7.5, 15.0): second},
            ([(0.0, 15.0), (0.0, 7.5), (7.5, 15.0)], [(0.0, 7.5), (7.5, 15.0)], 0, 1),
        ),
        (
            "a half that failed keeps the half that answered",
            {piece: failed, (0.0, 7.5): failed, (7.5, 15.0): second},
            ([(0.0, 15.0), (0.0, 7.5), (7.5, 15.0)], [(7.5, 15.0)], 0, 2),
        ),
        (
            "a whole piece that said nothing is read as both halves",
            {piece: silent, (0.0, 7.5): silent, (7.5, 15.0): silent},
            ([(0.0, 15.0), (0.0, 7.5), (7.5, 15.0)], [], 0, 0),
        ),
    ]
    answered: dict[str, dict[str, object]] = {}
    for name, answers, expected in scenarios:
        decoder = ScriptedDecoder(answers)
        reading = read_piece(decoder, piece[0], piece[1], index=0)
        observed = (
            [(call[0], call[1]) for call in decoder.calls],
            [(segment["start"], segment["end"]) for segment in reading.segments],
            reading.unreadable,
            reading.failed_attempts,
        )
        answered[name] = {
            "calls": [list(window) for window in observed[0]],
            "segments": [list(window) for window in observed[1]],
            "texts": [segment["text"] for segment in reading.segments],
            "unreadable": reading.unreadable,
            "failedAttempts": reading.failed_attempts,
            "dropped": 0 if reading.segments else 1,
            "kept": observed == expected,
        }
    print(json.dumps(answered, ensure_ascii=False, indent=2, sort_keys=True))
    return 0 if all(answer["kept"] for answer in answered.values()) else 1


def main() -> int:
    args = parse_args()
    started = time.time()

    if args.self_check:
        return self_check()
    if args.retry_check:
        return retry_check()
    if args.model is None or args.audio is None or args.output is None:
        print(
            "--model, --audio and --output are required unless a check is used",
            file=sys.stderr,
        )
        return 2

    if RUNTIME_IMPORT_ERROR is not None:
        print(f"the speech runtime cannot read audio: {RUNTIME_IMPORT_ERROR}", file=sys.stderr)
        return 2
    try:
        from gigaam_mlx import (
            SAMPLE_RATE,
            WIN_LENGTH,
            compute_frame_shift,
            compute_mel,
            frames_to_words,
            load_local_multilingual_model,
            split_audio,
        )
    except Exception as error:  # noqa: BLE001 - reported, not swallowed
        print(f"the speech runtime cannot load gigaam_mlx: {error}", file=sys.stderr)
        return 2

    model_dir = Path(args.model)
    required = ("config.json", "tokenizer.model", "weights.safetensors")
    if any(not (model_dir / name).exists() for name in required):
        print(f"the model folder is incomplete: {args.model}", file=sys.stderr)
        return 3

    resolved_language = resolve_language(args.language)
    model, tokenizer = load_local_multilingual_model(
        str(model_dir),
        dtype=args.dtype,
        language=resolved_language,
    )
    audio = read_wav_16k_mono(args.audio)
    duration = len(audio) / SAMPLE_RATE

    chunks = split_audio(audio, max_chunk_sec=args.chunk_seconds, sr=SAMPLE_RATE) if len(audio) else []
    print(
        f"reading {duration:.1f}s of audio in {len(chunks)} piece(s) "
        f"(language={resolved_language}, dtype={args.dtype})",
        file=sys.stderr,
    )

    segments: list[dict[str, object]] = []
    dropped = 0
    unreadable = 0
    failed_attempts = 0
    tokens = 0

    def decode(from_seconds: float, to_seconds: float) -> DecodeAnswer:
        start_sample = max(0, int(round(from_seconds * SAMPLE_RATE)))
        end_sample = min(len(audio), int(round(to_seconds * SAMPLE_RATE)))
        chunk_audio = audio[start_sample:end_sample]
        if len(chunk_audio) < WIN_LENGTH or float(np.max(np.abs(chunk_audio))) < SILENCE_PEAK_FLOOR:
            return DecodeAnswer(text="", start=from_seconds, end=to_seconds, generation_tokens=0)

        mel = compute_mel(chunk_audio, sr=SAMPLE_RATE)
        if mel.shape[0] == 0:
            return DecodeAnswer(text="", start=from_seconds, end=to_seconds, generation_tokens=0)

        encoded, seq_len = model.encode(mx.array(mel[np.newaxis]), language=resolved_language)
        mx.eval(encoded)
        seq_len_int = int(seq_len)
        token_ids, frames = model.decode_with_timestamps(encoded, seq_len_int)
        text = tokenizer.decode(list(token_ids)).strip()
        if not text:
            return DecodeAnswer(text="", start=from_seconds, end=to_seconds, generation_tokens=len(token_ids))

        seg_start = from_seconds
        seg_end = to_seconds
        frame_shift = compute_frame_shift(len(chunk_audio), seq_len_int)
        words = frames_to_words(tokenizer, token_ids, frames, frame_shift)
        if words:
            first_start = max(from_seconds, min(from_seconds + words[0]["start"], to_seconds))
            last_end = max(first_start, min(from_seconds + words[-1]["end"], to_seconds))
            if last_end > first_start:
                seg_start = first_start
                seg_end = last_end

        return DecodeAnswer(
            text=text,
            start=seg_start,
            end=seg_end,
            generation_tokens=len(token_ids),
        )

    for index, chunk in enumerate(chunks):
        start = float(chunk["start_sec"])
        end = float(chunk["end_sec"])
        chunk_audio = audio[int(chunk["start_sample"]) : int(chunk["end_sample"])]
        if len(chunk_audio) < WIN_LENGTH or float(np.max(np.abs(chunk_audio))) < SILENCE_PEAK_FLOOR:
            dropped += 1
            continue
        reading = read_piece(decode, start, end, index=index)
        mx.clear_cache()
        tokens += reading.tokens
        if reading.segments:
            segments.extend(reading.segments)
        else:
            dropped += 1
        unreadable += reading.unreadable
        failed_attempts += reading.failed_attempts

    payload = {
        "language": resolved_language,
        "detectedLanguage": "",
        "duration": duration,
        "segments": segments,
        "dropped": dropped,
        "generationTokens": tokens,
        "seconds": time.time() - started,
    }
    with open(args.output, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False)
    print(
        f"wrote {len(segments)} piece(s), dropped {dropped}, {tokens} tokens "
        f"in {time.time() - started:.1f}s",
        file=sys.stderr,
    )
    if not segments and (unreadable or failed_attempts):
        print(
            f"no piece of {len(chunks)} could be read: {unreadable} answer(s) repeated instead of "
            f"speaking, {failed_attempts} attempt(s) raised. The runtime or the model is not "
            "reading this audio.",
            file=sys.stderr,
        )
        return 4
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
