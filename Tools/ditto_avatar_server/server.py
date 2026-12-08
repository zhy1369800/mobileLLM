# SPDX-License-Identifier: MIT
"""Lightweight FastAPI + WebSocket streaming server for mobileLLM remote digital human.

Supports:
1. Bearer token authentication (`--token` or `AVATAR_API_TOKEN`) on `/health` and `/ws/avatar`.
2. `--mode mock` for zero-GPU end-to-end integration testing on any laptop.
3. `--mode ditto` bridging `antgroup/ditto-talkinghead` (`StreamSDK`) for real-time GPU rendering.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import contextlib
import copy
import hmac
import io
import json
import logging
import os
import queue
import struct
import subprocess
import sys
import time
import wave
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Awaitable, Callable, Optional, Sequence

import numpy as np
from fastapi import FastAPI, Header, HTTPException, WebSocket, WebSocketDisconnect, status
from fastapi.responses import JSONResponse
from PIL import Image, ImageDraw
from starlette.websockets import WebSocketState

logger = logging.getLogger("uvicorn.error")

CLIP_AUDIO_MAGIC = b"MLCA"
CLIP_FRAME_MAGIC = b"MLCF"


def parse_clip_audio_packet(raw: bytes) -> Optional[tuple[str, str, bytes]]:
    """Parses an `MLCA` clip audio packet; returns None for raw streaming PCM chunks."""
    if len(raw) < 6 or not raw.startswith(CLIP_AUDIO_MAGIC):
        return None
    (header_len,) = struct.unpack(">H", raw[4:6])
    if 6 + header_len > len(raw):
        raise ValueError("Invalid MLCA packet header length")
    header = json.loads(raw[6 : 6 + header_len].decode("utf-8"))
    clip_id = str(header.get("clip_id") or "").strip()
    if not clip_id:
        raise ValueError("Missing clip_id in MLCA header")
    audio_format = str(header.get("format") or "mp3").strip().lower()
    return clip_id, audio_format, raw[6 + header_len :]


def encode_clip_frame_packet(clip_id: str, idx: int, fps: float, jpeg_bytes: bytes) -> bytes:
    """Packs a rendered JPEG frame with clip metadata (`MLCF` + 2-byte len + JSON + JPEG)."""
    header_bytes = json.dumps(
        {"clip_id": clip_id, "idx": int(idx), "fps": round(float(fps), 3)},
        separators=(",", ":"),
    ).encode("utf-8")
    return CLIP_FRAME_MAGIC + struct.pack(">H", len(header_bytes)) + header_bytes + jpeg_bytes


def decode_audio_to_float32_16k(audio_bytes: bytes, audio_format: str) -> np.ndarray:
    """Decodes encoded TTS audio (`mp3`/`wav`/`m4a`/`pcm`) into mono 16kHz float32 samples."""
    if not audio_bytes:
        return np.zeros((0,), dtype=np.float32)

    fmt = (audio_format or "").strip().lower()
    if fmt == "pcm":
        return np.frombuffer(audio_bytes, dtype="<i2").astype(np.float32) / 32768.0

    if fmt == "wav":
        try:
            with wave.open(io.BytesIO(audio_bytes), "rb") as wf:
                if wf.getsampwidth() == 2:
                    channels = max(1, wf.getnchannels())
                    src_rate = max(1, wf.getframerate())
                    raw_pcm = wf.readframes(wf.getnframes())
                    samples = np.frombuffer(raw_pcm, dtype="<i2").astype(np.float32) / 32768.0
                    if channels > 1:
                        samples = samples[: (samples.size // channels) * channels].reshape(-1, channels).mean(axis=1)
                    if src_rate != 16000 and samples.size > 0:
                        out_len = max(1, int(round(samples.size * 16000.0 / float(src_rate))))
                        x_old = np.linspace(0.0, 1.0, samples.size, endpoint=False)
                        x_new = np.linspace(0.0, 1.0, out_len, endpoint=False)
                        samples = np.interp(x_new, x_old, samples).astype(np.float32)
                    return samples
        except Exception:
            pass

    proc = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            "pipe:0",
            "-f",
            "f32le",
            "-acodec",
            "pcm_f32le",
            "-ac",
            "1",
            "-ar",
            "16000",
            "pipe:1",
        ],
        input=audio_bytes,
        capture_output=True,
    )
    if proc.returncode != 0:
        err_msg = proc.stderr.decode("utf-8", errors="ignore").strip()
        raise RuntimeError(f"ffmpeg decode failed ({fmt}): {err_msg}")
    return np.frombuffer(proc.stdout, dtype="<f4").copy()


def verify_bearer_token(expected_token: str, authorization: Optional[str]) -> bool:
    """Verifies an `Authorization: Bearer <token>` header in constant time."""
    if not expected_token:
        return True
    if not authorization:
        return False
    parts = authorization.strip().split(None, 1)
    if len(parts) != 2 or parts[0].lower() != "bearer":
        return False
    return hmac.compare_digest(parts[1].strip(), expected_token)


@dataclass
class SessionState:
    model_id: str = "ditto-default"
    fps: int = 25
    sample_rate: int = 16000
    voice_state: str = "idle"
    expression: Optional[str] = None
    expression_intensity: float = 0.0
    expression_until: float = 0.0
    audio_level: float = 0.0
    last_audio_at: float = 0.0
    portrait_image: Optional[Image.Image] = None
    interrupted_seq: int = 0
    expression_seq: int = 0
    frame_index: int = 0
    pcm_queue: asyncio.Queue[bytes] = field(default_factory=lambda: asyncio.Queue(maxsize=512))


class AvatarRenderBackend:
    name: str = "base"
    streams_audio_independently: bool = False

    async def prepare_session(self, state: SessionState) -> None:
        return None

    async def ingest_pcm(self, state: SessionState, pcm_bytes: bytes) -> None:
        return None

    async def on_interrupt(self, state: SessionState) -> None:
        return None

    async def on_voice_state_change(self, state: SessionState, prev_state: str, new_state: str) -> None:
        return None

    async def on_expression_change(
        self,
        state: SessionState,
        is_cancelled: Callable[[], bool],
        on_preview_frame: Callable[[bytes], Awaitable[None]],
        on_idle_reset: Optional[Callable[[], Awaitable[None]]] = None,
    ) -> None:
        return None

    async def render_next_frame(self, state: SessionState, pcm_chunk: Optional[bytes]) -> bytes:
        raise NotImplementedError

    async def render_clip(
        self,
        state: SessionState,
        clip_id: str,
        audio_bytes: bytes,
        audio_format: str,
        is_cancelled: Callable[[], bool],
        on_frame: Callable[[int, float, bytes], Awaitable[None]],
    ) -> tuple[int, float]:
        raise NotImplementedError

    async def close_session(self, state: SessionState) -> None:
        return None


class MockAvatarBackend(AvatarRenderBackend):
    """CPU-only mock renderer that echoes portrait + live audio energy + state/expression overlays."""

    name = "ditto-mock"

    def __init__(self, default_source: Optional[Path] = None, debug_overlay: bool = False) -> None:
        self.debug_overlay = debug_overlay
        self.default_portrait: Optional[Image.Image] = None
        if default_source and default_source.is_file():
            with Image.open(default_source) as img:
                self.default_portrait = img.convert("RGB").resize((512, 512), Image.Resampling.LANCZOS)

    @staticmethod
    def _build_placeholder() -> Image.Image:
        img = Image.new("RGB", (512, 512), (24, 27, 34))
        draw = ImageDraw.Draw(img)
        draw.ellipse((146, 90, 366, 330), fill=(52, 58, 72), outline=(120, 140, 175), width=3)
        draw.ellipse((200, 175, 224, 199), fill=(220, 226, 238))
        draw.ellipse((288, 175, 312, 199), fill=(220, 226, 238))
        draw.arc((210, 235, 302, 285), start=15, end=165, fill=(215, 130, 145), width=4)
        return img

    async def prepare_session(self, state: SessionState) -> None:
        if state.portrait_image is None:
            state.portrait_image = (self.default_portrait or self._build_placeholder()).copy()

    async def on_interrupt(self, state: SessionState) -> None:
        state.audio_level = 0.0

    def _render_portrait_frame(self, state: SessionState, now: float) -> bytes:
        base = state.portrait_image or self.default_portrait or self._build_placeholder()
        frame = base.copy()
        state.frame_index += 1

        if self.debug_overlay:
            draw = ImageDraw.Draw(frame, "RGBA")
            w, h = frame.size

            # Draw in the center vertical safe-band so overlays remain visible even on tall portraits.
            bar_w = int(w * 0.48)
            bar_x0 = (w - bar_w) // 2
            bar_y0 = int(h * 0.64)
            draw.rounded_rectangle((bar_x0, bar_y0, bar_x0 + bar_w, bar_y0 + 10), radius=5, fill=(15, 18, 24, 175))
            fill_w = int(bar_w * min(max(state.audio_level, 0.04), 1.0))
            fill_color = (94, 210, 164, 240) if state.voice_state == "speaking" else (130, 165, 225, 210)
            draw.rounded_rectangle((bar_x0, bar_y0, bar_x0 + fill_w, bar_y0 + 10), radius=5, fill=fill_color)

            active_expr = None
            if state.expression and now <= state.expression_until:
                active_expr = f"{state.expression} ({state.expression_intensity:.2f})"
            label = f"STATE: {state.voice_state.upper()}"
            if active_expr:
                label += f"  |  EXPR: {active_expr}"
            badge_w = min(w - 32, len(label) * 7 + 24)
            badge_x0 = max(16, (w - badge_w) // 2)
            badge_y0 = int(h * 0.32)
            draw.rounded_rectangle(
                (badge_x0, badge_y0, badge_x0 + badge_w, badge_y0 + 26),
                radius=8,
                fill=(15, 18, 24, 185),
            )
            draw.text((badge_x0 + 12, badge_y0 + 7), label, fill=(240, 244, 250, 250))

        buf = io.BytesIO()
        frame.save(buf, format="JPEG", quality=84)
        return buf.getvalue()

    async def render_next_frame(self, state: SessionState, pcm_chunk: Optional[bytes]) -> bytes:
        now = time.monotonic()
        if pcm_chunk:
            samples = np.frombuffer(pcm_chunk, dtype=np.int16).astype(np.float32) / 32768.0
            if samples.size > 0:
                rms = float(np.sqrt(np.mean(samples * samples)))
                state.audio_level = min(1.0, max(state.audio_level * 0.35, rms * 4.5))
                state.last_audio_at = now
        elif now - state.last_audio_at > 0.12:
            state.audio_level *= 0.65

        return self._render_portrait_frame(state, now)

    async def render_clip(
        self,
        state: SessionState,
        clip_id: str,
        audio_bytes: bytes,
        audio_format: str,
        is_cancelled: Callable[[], bool],
        on_frame: Callable[[int, float, bytes], Awaitable[None]],
    ) -> tuple[int, float]:
        samples = await asyncio.to_thread(decode_audio_to_float32_16k, audio_bytes, audio_format)
        fps = float(max(10, min(state.fps, 25)))
        total_frames = max(1, int(round(float(samples.size) / 16000.0 * fps)))
        step = max(1, samples.size // total_frames) if samples.size > 0 else 0
        sent = 0
        for idx in range(total_frames):
            if is_cancelled():
                break
            now = time.monotonic()
            if step > 0:
                start = min(idx * step, max(0, samples.size - 1))
                end = min(samples.size, start + step)
                segment = samples[start:end]
                rms = float(np.sqrt(np.mean(segment * segment))) if segment.size > 0 else 0.0
                state.audio_level = min(1.0, max(state.audio_level * 0.35, rms * 4.5))
                state.last_audio_at = now
            jpeg_bytes = self._render_portrait_frame(state, now)
            await on_frame(idx, fps, jpeg_bytes)
            sent += 1
        return sent, fps


class _MemoryFrameSink:
    """Replaces Ditto's disk VideoWriter so rendered RGB frames stream straight to WebSocket."""

    def __init__(
        self,
        max_frames: int = 48,
        max_dimension: int = 512,
        jpeg_quality: int = 72,
    ) -> None:
        self.frames: queue.Queue[bytes] = queue.Queue(maxsize=max_frames)
        self.max_dimension = max_dimension
        self.jpeg_quality = jpeg_quality
        self.rendered_count: int = 0
        self.dropped_count: int = 0

    @staticmethod
    def encode_jpeg(img: Image.Image, max_dimension: int, quality: int) -> bytes:
        rgb = img if img.mode == "RGB" else img.convert("RGB")
        if max(rgb.size) > max_dimension:
            rgb = rgb.copy()
            rgb.thumbnail((max_dimension, max_dimension), Image.Resampling.BILINEAR)
        buf = io.BytesIO()
        rgb.save(buf, format="JPEG", quality=quality, optimize=False)
        return buf.getvalue()

    def __call__(self, img_rgb: np.ndarray, fmt: str = "rgb") -> None:
        jpeg_bytes = self.encode_jpeg(Image.fromarray(img_rgb), self.max_dimension, self.jpeg_quality)
        self.rendered_count += 1
        if self.frames.full():
            with contextlib.suppress(queue.Empty):
                self.frames.get_nowait()
                self.dropped_count += 1
        with contextlib.suppress(queue.Full):
            self.frames.put_nowait(jpeg_bytes)

    def pop_latest_or_next(self, max_lag_frames: int = 2) -> Optional[bytes]:
        while self.frames.qsize() > max_lag_frames:
            try:
                self.frames.get_nowait()
                self.dropped_count += 1
            except queue.Empty:
                break
        return self.pop_exact_next()

    def pop_exact_next(self) -> Optional[bytes]:
        try:
            return self.frames.get_nowait()
        except queue.Empty:
            return None

    def clear(self) -> None:
        while not self.frames.empty():
            with contextlib.suppress(queue.Empty):
                self.frames.get_nowait()

    def close(self) -> None:
        self.clear()


class _FP16CallableProxy:
    """Runs a PyTorch Ditto submodule under inference_mode + CUDA FP16 autocast."""

    def __init__(self, target: Any, cast_out_fp32: bool = False) -> None:
        self._target = target
        self._cast_out_fp32 = cast_out_fp32

    def reset_phase(self) -> None:
        self._seen = 0

    def __getattr__(self, name: str) -> Any:
        return getattr(self._target, name)

    def __call__(self, *args: Any, **kwargs: Any) -> Any:
        import torch

        with torch.inference_mode(), torch.amp.autocast("cuda", dtype=torch.float16):
            out = self._target(*args, **kwargs)
        if self._cast_out_fp32 and isinstance(out, np.ndarray) and out.dtype == np.float16:
            out = out.astype(np.float32)
        return out


class _StrideQueueProxy:
    """Decimates frames pushed into warp_f3d_queue so GPU rendering matches real-time playback."""

    def __init__(self, inner_queue: Any, stride: int = 2) -> None:
        self._inner = inner_queue
        self.stride = max(1, int(stride))
        self._seen = 0
        self._skip_head = 0
        self.skipped_count = 0

    def put(self, item: Any, *args: Any, **kwargs: Any) -> None:
        if item is None:
            self._inner.put(None, *args, **kwargs)
            return
        idx = self._seen
        self._seen += 1
        if idx < self._skip_head or (idx - self._skip_head) % self.stride != 0:
            self.skipped_count += 1
            return
        self._inner.put(item, *args, **kwargs)

    def reset_phase(self, skip_head: int = 0) -> None:
        self._seen = 0
        self._skip_head = max(0, int(skip_head))

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)


class DittoStreamBackend(AvatarRenderBackend):
    """Bridges `antgroup/ditto-talkinghead` StreamSDK for GPU real-time talking-head synthesis."""

    name = "ditto-talkinghead"
    streams_audio_independently = True
    CHUNKSIZE = (3, 5, 2)
    WINDOW_SAMPLES = sum(CHUNKSIZE) * 640 + 80  # 6480 samples (~405ms @ 16kHz)
    STEP_SAMPLES = CHUNKSIZE[1] * 640          # 3200 samples (200ms stride)
    ONLINE_OVERLAP_V2 = 70                     # valid_clip_len = 80 - 70 = 10 frames (0.4s)
    MAX_PENDING_WARP_FRAMES = 6                # Cap queued warp frames to prevent buildup
    MAX_DOWNSTREAM_FRAMES = 3                  # Cap decode/putback/writer queues during playback
    STOP_TAIL_WARP_FRAMES = 2                  # Keep only ~2 tail frames when speech ends
    CLIP_CLOSE_MOUTH_PAD_SAMPLES = 3200        # Append 0.20s silence so mouth closes smoothly at clip end
    EXPRESSION_PREVIEW_HOLD_SECONDS = 1.2
    EXPRESSION_RESET_BLEND_STEPS = 4
    EXPRESSION_RESET_BLEND_INTERVAL = 0.045
    DEFAULT_TAIL_AMBIENT_NOISE_STD = 0.001

    @staticmethod
    def _make_ambient_silence(count: int, noise_std: float) -> np.ndarray:
        if count <= 0:
            return np.zeros((0,), dtype=np.float32)
        std = max(0.0, min(float(noise_std), 0.005))
        if std <= 0.0:
            return np.zeros((count,), dtype=np.float32)
        noise = np.random.default_rng().normal(0.0, std, size=count).astype(np.float32)
        return np.clip(noise, -std * 3.0, std * 3.0)

    # Official Ditto condition_handler 8-dim emo indices:
    # ['Angry', 'Disgust', 'Fear', 'Happy', 'Neutral', 'Sad', 'Surprise', 'Contempt']
    # Verified on Ditto pipeline: delta_pitch > 0 tilts chin up, < 0 tilts chin down.
    EXPRESSION_PRESETS: dict[str, dict[str, Any]] = {
        "neutral": {"emo": [4]},
        "smile": {"emo": [3], "delta_pitch": 2.0, "delta_roll": 3.0},
        "wink": {"emo": [3], "delta_pitch": 1.5, "delta_yaw": -3.0, "delta_roll": 5.0, "wink_left": True},
        "pout": {"emo": [5, 7], "delta_pitch": -2.5, "delta_roll": -5.0},
        "puff_cheeks": {"emo": [0, 7], "delta_pitch": -2.0, "delta_yaw": 4.0},
        "shy": {"emo": [3, 2], "delta_pitch": -5.0, "delta_yaw": 6.5, "delta_roll": -3.5},
        "surprised": {"emo": [6], "delta_pitch": 5.0, "eye_open_scale": 1.15},
        "thinking": {"emo": [4, 7], "delta_pitch": 3.5, "delta_yaw": -4.0, "delta_roll": 6.5},
    }

    @staticmethod
    def _softmax_emo(indices: Sequence[int]) -> np.ndarray:
        logits = np.zeros((8,), dtype=np.float32)
        for idx in indices:
            if 0 <= int(idx) < 8:
                logits[int(idx)] = 8.0
        shifted = logits - np.max(logits)
        exp_vals = np.exp(shifted)
        return (exp_vals / np.sum(exp_vals)).astype(np.float32)

    @classmethod
    def _build_emo_vector(cls, indices: Sequence[int], intensity: float) -> np.ndarray:
        alpha = max(0.0, min(float(intensity), 1.0))
        neutral_vec = cls._softmax_emo([4])
        target_vec = cls._softmax_emo(indices)
        blended = (1.0 - alpha) * neutral_vec + alpha * target_vec
        return blended.reshape(1, 8).astype(np.float32)

    @staticmethod
    def _blend_jpeg_transition(
        src_jpeg: bytes,
        dst_jpeg: bytes,
        steps: int = 4,
        quality: int = 68,
    ) -> list[bytes]:
        if not dst_jpeg:
            return []
        if not src_jpeg or steps <= 1:
            return [dst_jpeg]
        try:
            with Image.open(io.BytesIO(src_jpeg)) as src_im, Image.open(io.BytesIO(dst_jpeg)) as dst_im:
                src_rgb = src_im.convert("RGB")
                dst_rgb = dst_im.convert("RGB")
                if src_rgb.size != dst_rgb.size:
                    src_rgb = src_rgb.resize(dst_rgb.size, Image.Resampling.BILINEAR)
                frames: list[bytes] = []
                for step in range(1, steps):
                    alpha = float(step) / float(steps)
                    mixed = Image.blend(src_rgb, dst_rgb, alpha)
                    buf = io.BytesIO()
                    mixed.save(buf, format="JPEG", quality=quality, optimize=False)
                    frames.append(buf.getvalue())
                frames.append(dst_jpeg)
                return frames
        except Exception:
            return [dst_jpeg]

    @staticmethod
    def _snapshot_expression_defaults(sdk: Any) -> dict[str, Any]:
        ch = getattr(sdk, "condition_handler", None)
        motion_stitch = getattr(sdk, "motion_stitch", None)

        base_ctrl: dict[str, Any] = {}
        raw_ctrl = getattr(motion_stitch, "overall_ctrl_info", None)
        if not isinstance(raw_ctrl, dict):
            raw_ctrl = getattr(sdk, "overall_ctrl_info", None)
        if isinstance(raw_ctrl, dict):
            base_ctrl = copy.deepcopy(raw_ctrl)

        eye_open_lst = getattr(ch, "eye_open_lst", None) if ch is not None else None
        eye_open_first = None
        if isinstance(eye_open_lst, np.ndarray) and eye_open_lst.ndim == 2 and len(eye_open_lst) > 0:
            eye_open_first = eye_open_lst[0].copy()

        emo_lst = getattr(ch, "emo_lst", None) if ch is not None else None
        emo_seq = getattr(ch, "emo_seq", None) if ch is not None else None
        eye_open_seq = getattr(ch, "eye_open_seq", None) if ch is not None else None

        return {
            "emo_lst": emo_lst.copy() if isinstance(emo_lst, np.ndarray) else copy.deepcopy(emo_lst),
            "num_emo": getattr(ch, "num_emo", 1) if ch is not None else 1,
            "emo_seq": emo_seq.copy() if isinstance(emo_seq, np.ndarray) else copy.deepcopy(emo_seq),
            "eye_open_seq": eye_open_seq.copy() if isinstance(eye_open_seq, np.ndarray) else copy.deepcopy(eye_open_seq),
            "eye_open_first": eye_open_first,
            "seq_frames": int(getattr(ch, "seq_frames", 80)) if ch is not None else 80,
            "overall_ctrl_info": base_ctrl,
        }

    @staticmethod
    def _apply_overall_ctrl_info(sdk: Any, new_ctrl: dict[str, Any]) -> None:
        for owner in (sdk, getattr(sdk, "motion_stitch", None)):
            if owner is None:
                continue
            target = getattr(owner, "overall_ctrl_info", None)
            if isinstance(target, dict):
                target.clear()
                target.update(new_ctrl)
            elif hasattr(owner, "overall_ctrl_info"):
                setattr(owner, "overall_ctrl_info", dict(new_ctrl))

    def _sync_expression_to_sdk(
        self,
        state: SessionState,
        sdk: Any,
        now: Optional[float] = None,
    ) -> str:
        defaults = getattr(state, "_ditto_expr_defaults", None)
        if not isinstance(defaults, dict):
            defaults = self._snapshot_expression_defaults(sdk)
            setattr(state, "_ditto_expr_defaults", defaults)

        ch = getattr(sdk, "condition_handler", None)
        ts = time.monotonic() if now is None else now
        raw_expr = (state.expression or "").strip().lower()
        is_active = (
            bool(raw_expr)
            and raw_expr != "neutral"
            and raw_expr in self.EXPRESSION_PRESETS
            and ts <= state.expression_until
        )

        if not is_active:
            if ch is not None:
                if defaults.get("emo_lst") is not None and hasattr(ch, "emo_lst"):
                    ch.emo_lst = defaults["emo_lst"].copy() if isinstance(defaults["emo_lst"], np.ndarray) else copy.deepcopy(defaults["emo_lst"])
                if hasattr(ch, "num_emo"):
                    ch.num_emo = defaults.get("num_emo", 1)
                if hasattr(ch, "emo_seq"):
                    raw_emo_seq = defaults.get("emo_seq")
                    ch.emo_seq = raw_emo_seq.copy() if isinstance(raw_emo_seq, np.ndarray) else copy.deepcopy(raw_emo_seq)
                if hasattr(ch, "eye_open_seq"):
                    raw_eye_seq = defaults.get("eye_open_seq")
                    ch.eye_open_seq = raw_eye_seq.copy() if isinstance(raw_eye_seq, np.ndarray) else copy.deepcopy(raw_eye_seq)
            self._apply_overall_ctrl_info(sdk, dict(defaults.get("overall_ctrl_info") or {}))
            return "neutral"

        preset = self.EXPRESSION_PRESETS[raw_expr]
        intensity = max(0.0, min(float(state.expression_intensity or 0.8), 1.0))

        if ch is not None:
            seq_frames = max(1, int(getattr(ch, "seq_frames", defaults.get("seq_frames", 80))))
            emo_vec = self._build_emo_vector(preset["emo"], intensity)
            if hasattr(ch, "emo_lst"):
                ch.emo_lst = emo_vec
            if hasattr(ch, "num_emo"):
                ch.num_emo = 1
            if hasattr(ch, "emo_seq"):
                ch.emo_seq = np.repeat(emo_vec, seq_frames, axis=0)

            if hasattr(ch, "eye_open_seq"):
                base_eye_seq = defaults.get("eye_open_seq")
                eye_seq = None
                if isinstance(base_eye_seq, np.ndarray) and base_eye_seq.ndim == 2:
                    eye_seq = base_eye_seq.copy()
                else:
                    first_eye = defaults.get("eye_open_first")
                    if isinstance(first_eye, np.ndarray):
                        eye_seq = np.stack([first_eye.copy()] * seq_frames, axis=0)

                if eye_seq is not None and eye_seq.shape[1] >= 1:
                    if preset.get("wink_left"):
                        wink_val = float(eye_seq[0, 0]) * (1.0 - intensity) + 0.05 * intensity
                        eye_seq[:, 0] = min(float(eye_seq[0, 0]), wink_val)
                    elif "eye_open_scale" in preset:
                        scale = 1.0 + (float(preset["eye_open_scale"]) - 1.0) * intensity
                        eye_seq = eye_seq * scale
                ch.eye_open_seq = eye_seq

        new_ctrl = dict(defaults.get("overall_ctrl_info") or {})
        for key in ("delta_pitch", "delta_yaw", "delta_roll"):
            if key in preset:
                new_ctrl[key] = float(new_ctrl.get(key, 0.0)) + float(preset[key]) * intensity
        self._apply_overall_ctrl_info(sdk, new_ctrl)
        return raw_expr

    @staticmethod
    def _enable_cuda_fast_math_and_fp16(sdk: Any) -> bool:
        try:
            import torch

            if not torch.cuda.is_available():
                return False
            torch.backends.cudnn.benchmark = True
            torch.backends.cuda.matmul.allow_tf32 = True
            torch.backends.cudnn.allow_tf32 = True
            torch.set_float32_matmul_precision("high")
            if getattr(sdk, "audio2motion", None) is not None:
                sdk.audio2motion = _FP16CallableProxy(sdk.audio2motion)
            if getattr(sdk, "warp_f3d", None) is not None:
                sdk.warp_f3d = _FP16CallableProxy(sdk.warp_f3d)
            if getattr(sdk, "decode_f3d", None) is not None:
                sdk.decode_f3d = _FP16CallableProxy(sdk.decode_f3d, cast_out_fp32=True)
            return True
        except Exception:
            return False

    @staticmethod
    def _drain_queue_keep_tail(q: Any, keep: int) -> int:
        if q is None or not hasattr(q, "qsize") or not hasattr(q, "get_nowait"):
            return 0
        dropped = 0
        while q.qsize() > keep:
            try:
                item = q.get_nowait()
            except queue.Empty:
                break
            if item is None:
                # Preserve StreamSDK shutdown sentinel if close() is in flight.
                with contextlib.suppress(queue.Full):
                    q.put_nowait(None)
                break
            dropped += 1
        return dropped

    @classmethod
    def _trim_sdk_queues(cls, sdk: Any, keep_warp: int = 6, flush_all: bool = False) -> int:
        if flush_all:
            total = 0
            for attr in (
                "audio2motion_queue",
                "motion_stitch_queue",
                "warp_f3d_queue",
                "decode_f3d_queue",
                "putback_queue",
                "writer_queue",
            ):
                total += cls._drain_queue_keep_tail(getattr(sdk, attr, None), keep=0)
            return total

        total = cls._drain_queue_keep_tail(getattr(sdk, "warp_f3d_queue", None), keep=keep_warp)
        for attr in ("decode_f3d_queue", "putback_queue", "writer_queue"):
            total += cls._drain_queue_keep_tail(getattr(sdk, attr, None), keep=cls.MAX_DOWNSTREAM_FRAMES)
        return total

    @classmethod
    def _flush_speech_tail(cls, sdk: Any, keep_tail: int = 2) -> int:
        total = 0
        for attr in ("audio2motion_queue", "motion_stitch_queue"):
            total += cls._drain_queue_keep_tail(getattr(sdk, attr, None), keep=0)
        for attr in ("warp_f3d_queue", "decode_f3d_queue", "putback_queue", "writer_queue"):
            total += cls._drain_queue_keep_tail(getattr(sdk, attr, None), keep=keep_tail)
        return total

    def __init__(
        self,
        ditto_repo: Path,
        cfg_pkl: Path,
        data_root: Path,
        default_source: Optional[Path] = None,
        sampling_timesteps: int = 8,
        overlap_v2: int = 70,
        render_stride: int = 2,
        jpeg_max_size: int = 480,
        jpeg_quality: int = 68,
        lip_sync_lead_ms: int = 200,
        tail_ambient_noise_std: float = DEFAULT_TAIL_AMBIENT_NOISE_STD,
    ) -> None:
        self.ditto_repo = ditto_repo
        self.cfg_pkl = cfg_pkl
        self.data_root = data_root
        self.default_source = default_source
        self.sampling_timesteps = max(2, min(int(sampling_timesteps), 50))
        self.overlap_v2 = max(50, min(int(overlap_v2), 75))
        self.render_stride = max(1, min(int(render_stride), 4))
        self.jpeg_max_size = max(256, min(int(jpeg_max_size), 1024))
        self.jpeg_quality = max(45, min(int(jpeg_quality), 95))
        self.lip_sync_lead_ms = max(0, min(int(lip_sync_lead_ms), 400))
        self.lip_sync_lead_frames = int(round(self.lip_sync_lead_ms / 40.0))
        self.tail_ambient_noise_std = max(0.0, min(float(tail_ambient_noise_std), 0.005))
        self._sdk_cls: Any = None
        self._load_sdk_class()

    @staticmethod
    def _is_low_vram_gpu() -> bool:
        try:
            import torch

            if torch.cuda.is_available():
                total_bytes = int(torch.cuda.get_device_properties(0).total_memory)
                return total_bytes < 18 * 1024 * 1024 * 1024
        except Exception:
            pass
        return False

    @staticmethod
    def _normalize_ort_providers(
        providers: Any,
        model_path: Any = None,
        low_vram_gpu: bool = False,
    ) -> Any:
        if low_vram_gpu and model_path is not None and "hubert" in str(model_path).lower():
            return ["CPUExecutionProvider"]
        if not providers:
            return providers
        safe_cuda_opts = {
            "cudnn_conv_algo_search": "HEURISTIC",
            "cudnn_conv_use_max_workspace": "0",
            "arena_extend_strategy": "kSameAsRequested",
        }
        normalized = []
        for entry in providers:
            if entry == "CUDAExecutionProvider":
                normalized.append(("CUDAExecutionProvider", dict(safe_cuda_opts)))
            elif (
                isinstance(entry, (tuple, list))
                and len(entry) == 2
                and entry[0] == "CUDAExecutionProvider"
                and isinstance(entry[1], dict)
            ):
                merged = dict(safe_cuda_opts)
                merged.update(entry[1])
                normalized.append(("CUDAExecutionProvider", merged))
            else:
                normalized.append(entry)
        return normalized

    @classmethod
    def _patch_onnxruntime_cuda_options(cls) -> None:
        """Prevents ORT CUDAExecutionProvider from requesting >16GB cuDNN workspace on 15GB T4."""
        try:
            import onnxruntime as ort

            orig_init = ort.InferenceSession.__init__
            if getattr(orig_init, "_mobilellm_patched", False):
                return
            low_vram = cls._is_low_vram_gpu()

            def _safe_ort_init(self_sess: Any, *args: Any, **kwargs: Any) -> Any:
                model_path = args[0] if args else kwargs.get("path_or_bytes")
                if low_vram and model_path is not None and "hubert" in str(model_path).lower():
                    logger.info(
                        "[Ditto] routing %s to CPUExecutionProvider on <18GB GPU",
                        Path(str(model_path)).name,
                    )
                    if len(args) >= 3:
                        args_list = list(args)
                        args_list[2] = ["CPUExecutionProvider"]
                        args = tuple(args_list)
                    else:
                        kwargs["providers"] = ["CPUExecutionProvider"]
                elif "providers" in kwargs and kwargs["providers"] is not None:
                    kwargs["providers"] = cls._normalize_ort_providers(
                        kwargs["providers"], model_path=model_path, low_vram_gpu=low_vram
                    )
                elif len(args) >= 3 and args[2] is not None:
                    args_list = list(args)
                    args_list[2] = cls._normalize_ort_providers(
                        args_list[2], model_path=model_path, low_vram_gpu=low_vram
                    )
                    args = tuple(args_list)
                return orig_init(self_sess, *args, **kwargs)

            setattr(_safe_ort_init, "_mobilellm_patched", True)
            ort.InferenceSession.__init__ = _safe_ort_init  # type: ignore[method-assign]
        except Exception:
            pass

    def _load_sdk_class(self) -> None:
        self._patch_onnxruntime_cuda_options()
        if not self.ditto_repo.exists():
            raise RuntimeError(f"未找到 Ditto 仓库目录：{self.ditto_repo}")
        repo_str = str(self.ditto_repo.resolve())
        if repo_str not in sys.path:
            sys.path.insert(0, repo_str)
        try:
            from stream_pipeline_online import StreamSDK  # type: ignore
        except Exception as exc:  # pragma: no cover - requires Ditto GPU repo
            raise RuntimeError(
                f"无法从 {repo_str} 导入 StreamSDK，请确认已按 antgroup/ditto-talkinghead 安装依赖：{exc}"
            ) from exc
        self._sdk_cls = StreamSDK

    async def prepare_session(self, state: SessionState) -> None:
        if getattr(state, "_ditto_sdk", None) is not None:
            return

        runtime_dir = Path(os.getenv("TMPDIR", "/tmp")) / "mobilellm_ditto_sessions"
        runtime_dir.mkdir(parents=True, exist_ok=True)
        source_path: Optional[Path] = self.default_source
        if state.portrait_image is not None:
            session_img = runtime_dir / f"portrait_{id(state)}.jpg"
            state.portrait_image.save(session_img, format="JPEG", quality=92)
            source_path = session_img
        if source_path is None or not source_path.is_file():
            raise RuntimeError("Ditto 模式需要底图：请在 App 导入人像底图，或启动时传入 --source-image。")

        def _init_sdk() -> tuple[Any, _MemoryFrameSink, bytes, bool]:
            self._patch_onnxruntime_cuda_options()
            sdk = self._sdk_cls(str(self.cfg_pkl), str(self.data_root))
            fp16_enabled = self._enable_cuda_fast_math_and_fp16(sdk)
            output_stub = str(runtime_dir / f"stream_{id(state)}.mp4")
            sdk.setup(
                str(source_path),
                output_stub,
                online_mode=True,
                overlap_v2=self.overlap_v2,
                sampling_timesteps=self.sampling_timesteps,
            )

            # Close unused disk writer and redirect rendered frames into memory sink.
            with contextlib.suppress(Exception):
                sdk.writer.close()
            with contextlib.suppress(Exception):
                if hasattr(sdk, "tmp_output_path") and os.path.exists(sdk.tmp_output_path):
                    os.remove(sdk.tmp_output_path)

            lead_frames = int(getattr(self, "lip_sync_lead_frames", 0))
            if (self.render_stride > 1 or lead_frames > 0) and getattr(sdk, "warp_f3d_queue", None) is not None:
                sdk.warp_f3d_queue = _StrideQueueProxy(sdk.warp_f3d_queue, stride=self.render_stride)

            sink = _MemoryFrameSink(
                max_frames=256,
                max_dimension=self.jpeg_max_size,
                jpeg_quality=self.jpeg_quality,
            )
            sdk.writer = sink
            # Warm up motion + CUDA kernels (d0 + cuDNN benchmark) before first spoken word.
            valid_clip_len = max(5, 80 - self.overlap_v2)
            warmup_chunks = max(2, (valid_clip_len + 4) // 5) * 2
            warmup_window = np.zeros((self.WINDOW_SAMPLES,), dtype=np.float32)
            for _ in range(warmup_chunks):
                sdk.run_chunk(warmup_window, chunksize=self.CHUNKSIZE)
            if getattr(sdk, "thread_list", None):
                deadline = time.monotonic() + 8.0
                while sink.rendered_count < 1 and time.monotonic() < deadline:
                    if getattr(sdk, "worker_exception", None) is not None:
                        break
                    time.sleep(0.05)
                self._trim_sdk_queues(sdk, flush_all=True)
                sink.clear()
                sink.rendered_count = 0
                sink.dropped_count = 0
                warp_q = getattr(sdk, "warp_f3d_queue", None)
                if hasattr(warp_q, "skipped_count"):
                    warp_q.skipped_count = 0

            fallback_jpeg = b""
            with Image.open(source_path) as img:
                fallback_jpeg = _MemoryFrameSink.encode_jpeg(img, self.jpeg_max_size, self.jpeg_quality)
            return sdk, sink, fallback_jpeg, fp16_enabled

        sdk, sink, fallback_jpeg, fp16_enabled = await asyncio.to_thread(_init_sdk)
        setattr(state, "_ditto_sdk", sdk)
        setattr(state, "_ditto_sink", sink)
        setattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        setattr(state, "_ditto_last_jpeg", fallback_jpeg)
        setattr(state, "_ditto_sent_initial_fallback", state.portrait_image is not None)
        setattr(state, "_ditto_fed_windows", 0)
        setattr(state, "_ditto_sent_frames", 0)
        setattr(state, "_ditto_skipped_warp_frames", 0)
        setattr(state, "_ditto_clip_lock", asyncio.Lock())
        setattr(state, "_ditto_clip_mode", False)
        setattr(state, "_ditto_needs_quiet_drain", False)
        setattr(state, "_ditto_expr_defaults", self._snapshot_expression_defaults(sdk))
        logger.info(
            "[Ditto] StreamSDK ready (overlap_v2=%d steps=%d stride=%d fp16=%s jpeg=%dpx@q%d lead_ms=%d(%df))",
            self.overlap_v2,
            self.sampling_timesteps,
            self.render_stride,
            fp16_enabled,
            self.jpeg_max_size,
            self.jpeg_quality,
            int(getattr(self, "lip_sync_lead_ms", 0)),
            int(getattr(self, "lip_sync_lead_frames", 0)),
        )

    async def on_interrupt(self, state: SessionState) -> None:
        state.audio_level = 0.0
        setattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        setattr(state, "_ditto_needs_quiet_drain", True)
        sdk = getattr(state, "_ditto_sdk", None)
        if sdk is not None:
            self._trim_sdk_queues(sdk, flush_all=True)
        sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
        if sink is not None:
            sink.clear()

    async def _drain_after_cancel_if_needed(
        self,
        state: SessionState,
        sdk: Any,
        sink: _MemoryFrameSink,
    ) -> None:
        if not getattr(state, "_ditto_needs_quiet_drain", False):
            return
        self._trim_sdk_queues(sdk, flush_all=True)
        sink.clear()

        if getattr(sdk, "thread_list", None):
            queue_attrs = (
                "audio2motion_queue",
                "motion_stitch_queue",
                "warp_f3d_queue",
                "decode_f3d_queue",
                "putback_queue",
                "writer_queue",
            )
            quiet_since = time.monotonic()
            deadline = quiet_since + 0.9
            while time.monotonic() < deadline:
                trimmed = self._trim_sdk_queues(sdk, flush_all=True)
                had_sink_frames = sink.pop_exact_next() is not None
                if had_sink_frames:
                    sink.clear()
                any_non_empty = any(
                    (q := getattr(sdk, attr, None)) is not None and hasattr(q, "empty") and not q.empty()
                    for attr in queue_attrs
                )
                if trimmed > 0 or had_sink_frames or any_non_empty:
                    quiet_since = time.monotonic()
                elif time.monotonic() - quiet_since >= 0.12:
                    break
                await asyncio.sleep(0.02)

        setattr(state, "_ditto_needs_quiet_drain", False)

    async def on_voice_state_change(self, state: SessionState, prev_state: str, new_state: str) -> None:
        if prev_state == "speaking" and new_state in ("listening", "idle"):
            setattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
            sdk = getattr(state, "_ditto_sdk", None)
            if sdk is not None:
                skipped = self._flush_speech_tail(sdk, keep_tail=self.STOP_TAIL_WARP_FRAMES)
                if skipped:
                    prev_skipped = int(getattr(state, "_ditto_skipped_warp_frames", 0))
                    setattr(state, "_ditto_skipped_warp_frames", prev_skipped + skipped)

    async def close_session(self, state: SessionState) -> None:
        sdk = getattr(state, "_ditto_sdk", None)
        if sdk is not None:
            setattr(state, "_ditto_sdk", None)
            worker_exc = getattr(sdk, "worker_exception", None)
            if worker_exc is not None:
                logger.warning("[Ditto] worker exception before close: %s", worker_exc)
            try:
                await asyncio.to_thread(sdk.close)
            except Exception as exc:
                logger.warning("[Ditto] close error: %s", exc)

    @staticmethod
    def _raise_if_worker_failed(sdk: Any) -> None:
        worker_exc = getattr(sdk, "worker_exception", None)
        if worker_exc is not None:
            logger.error("[Ditto] worker exception: %s", worker_exc)
            raise RuntimeError(f"Ditto 后台渲染线程异常: {worker_exc}")

    async def ingest_pcm(self, state: SessionState, pcm_bytes: bytes) -> None:
        if not pcm_bytes:
            return
        setattr(state, "_ditto_clip_mode", False)
        sdk = getattr(state, "_ditto_sdk", None)
        if sdk is None:
            raise RuntimeError("Ditto StreamSDK 尚未初始化。")
        self._raise_if_worker_failed(sdk)

        incoming = np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0
        if incoming.size == 0:
            return

        audio_buf: np.ndarray = getattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        audio_buf = np.concatenate([audio_buf, incoming])

        def _feed_windows(buf: np.ndarray) -> tuple[np.ndarray, int, float]:
            fed_count = 0
            last_rms = 0.0
            while buf.size >= self.WINDOW_SAMPLES:
                window = buf[: self.WINDOW_SAMPLES]
                last_rms = float(np.sqrt(np.mean(window * window)))
                sdk.run_chunk(window, chunksize=self.CHUNKSIZE)
                fed_count += 1
                buf = buf[self.STEP_SAMPLES :]
            return buf, fed_count, last_rms

        if audio_buf.size >= self.WINDOW_SAMPLES:
            audio_buf, fed_count, last_rms = await asyncio.to_thread(_feed_windows, audio_buf)
            if fed_count > 0:
                prev_fed = int(getattr(state, "_ditto_fed_windows", 0))
                total_fed = prev_fed + fed_count
                setattr(state, "_ditto_fed_windows", total_fed)
                if prev_fed == 0 or (prev_fed // 10) != (total_fed // 10):
                    logger.info(
                        "[Ditto] fed_windows=%d rms=%.4f buf_samples=%d",
                        total_fed,
                        last_rms,
                        int(audio_buf.size),
                    )
        setattr(state, "_ditto_audio_buf", audio_buf)
        skipped = self._trim_sdk_queues(sdk, keep_warp=self.MAX_PENDING_WARP_FRAMES, flush_all=False)
        if skipped:
            prev_skipped = int(getattr(state, "_ditto_skipped_warp_frames", 0))
            setattr(state, "_ditto_skipped_warp_frames", prev_skipped + skipped)
        self._raise_if_worker_failed(sdk)

    async def render_next_frame(self, state: SessionState, pcm_chunk: Optional[bytes]) -> bytes:
        sdk = getattr(state, "_ditto_sdk", None)
        sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
        if sdk is None or sink is None:
            raise RuntimeError("Ditto StreamSDK 尚未初始化。")

        if pcm_chunk:
            await self.ingest_pcm(state, pcm_chunk)

        if getattr(state, "_ditto_clip_mode", False):
            self._raise_if_worker_failed(sdk)
            if not getattr(state, "_ditto_sent_initial_fallback", False):
                setattr(state, "_ditto_sent_initial_fallback", True)
                return getattr(state, "_ditto_last_jpeg", b"")
            return b""

        skipped = self._trim_sdk_queues(sdk, keep_warp=self.MAX_PENDING_WARP_FRAMES, flush_all=False)
        if skipped:
            prev_skipped = int(getattr(state, "_ditto_skipped_warp_frames", 0))
            setattr(state, "_ditto_skipped_warp_frames", prev_skipped + skipped)

        self._raise_if_worker_failed(sdk)

        frame_jpeg = sink.pop_latest_or_next()
        if frame_jpeg:
            setattr(state, "_ditto_sent_initial_fallback", True)
            sent_frames = int(getattr(state, "_ditto_sent_frames", 0)) + 1
            setattr(state, "_ditto_sent_frames", sent_frames)
            if sent_frames == 1 or sent_frames % 25 == 0:
                stride_skipped = int(getattr(getattr(sdk, "warp_f3d_queue", None), "skipped_count", 0))
                total_skipped = stride_skipped + int(getattr(state, "_ditto_skipped_warp_frames", 0))
                logger.info(
                    "[Ditto] rendered_frames=%d sent=%d dropped=%d skipped_warp=%d queued=%d kb=%.1f",
                    sink.rendered_count,
                    sent_frames,
                    sink.dropped_count,
                    total_skipped,
                    sink.frames.qsize(),
                    len(frame_jpeg) / 1024.0,
                )
            setattr(state, "_ditto_last_jpeg", frame_jpeg)
            return frame_jpeg

        if not getattr(state, "_ditto_sent_initial_fallback", False):
            setattr(state, "_ditto_sent_initial_fallback", True)
            return getattr(state, "_ditto_last_jpeg", b"")
        return b""

    async def render_clip(
        self,
        state: SessionState,
        clip_id: str,
        audio_bytes: bytes,
        audio_format: str,
        is_cancelled: Callable[[], bool],
        on_frame: Callable[[int, float, bytes], Awaitable[None]],
    ) -> tuple[int, float]:
        out_fps = 25.0 / float(self.render_stride)
        if is_cancelled():
            return 0, out_fps

        clip_lock = getattr(state, "_ditto_clip_lock", None)
        if clip_lock is None:
            clip_lock = asyncio.Lock()
            setattr(state, "_ditto_clip_lock", clip_lock)

        async with clip_lock:
            setattr(state, "_ditto_clip_mode", True)
            setattr(state, "_ditto_sent_initial_fallback", True)
            sdk = getattr(state, "_ditto_sdk", None)
            sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
            if sdk is None or sink is None:
                raise RuntimeError("Ditto StreamSDK 尚未初始化。")
            self._raise_if_worker_failed(sdk)
            await self._drain_after_cancel_if_needed(state, sdk, sink)
            self._sync_expression_to_sdk(state, sdk)

            samples = await asyncio.to_thread(decode_audio_to_float32_16k, audio_bytes, audio_format)
            if is_cancelled():
                return 0, out_fps

            noise_std = float(getattr(self, "tail_ambient_noise_std", self.DEFAULT_TAIL_AMBIENT_NOISE_STD))
            if samples.size > 0:
                samples = np.concatenate(
                    [samples, self._make_ambient_silence(self.CLIP_CLOSE_MOUTH_PAD_SAMPLES, noise_std)]
                )

            lead_frames = int(getattr(self, "lip_sync_lead_frames", 0))
            raw_frames = max(1, int(round(float(samples.size) / 640.0)))
            valid_clip_len = max(5, 80 - self.overlap_v2)
            total_input_frames = raw_frames + lead_frames
            padded_frames = ((total_input_frames + valid_clip_len - 1) // valid_clip_len) * valid_clip_len
            num_chunks = max(1, padded_frames // 5)
            chunks_per_batch = max(1, valid_clip_len // 5)

            left_pad = np.zeros((self.CHUNKSIZE[0] * 640,), dtype=np.float32)
            body_len = max(int(samples.size), padded_frames * 640)
            body = np.zeros((body_len,), dtype=np.float32)
            if samples.size > 0:
                body[: samples.size] = samples
            if body_len > samples.size:
                body[samples.size :] = self._make_ambient_silence(body_len - int(samples.size), noise_std)
            right_pad = np.zeros((self.CHUNKSIZE[2] * 640 + 80,), dtype=np.float32)
            padded_audio = np.concatenate([left_pad, body, right_pad])

            sink.clear()
            warp_q = getattr(sdk, "warp_f3d_queue", None)
            if hasattr(warp_q, "reset_phase"):
                warp_q.reset_phase(skip_head=lead_frames)

            rem_total_frames = max(0, padded_frames - lead_frames)
            expected_total_sink_frames = (
                (rem_total_frames + self.render_stride - 1) // self.render_stride
                if rem_total_frames > 0
                else 0
            )
            expected_emit_frames = min(
                expected_total_sink_frames,
                (raw_frames + self.render_stride - 1) // self.render_stride,
            )

            def _feed_batches() -> None:
                for batch_start in range(0, num_chunks, chunks_per_batch):
                    if is_cancelled() or getattr(sdk, "worker_exception", None) is not None:
                        break
                    batch_end = min(num_chunks, batch_start + chunks_per_batch)
                    for idx in range(batch_start, batch_end):
                        start = idx * self.STEP_SAMPLES
                        window = padded_audio[start : start + self.WINDOW_SAMPLES]
                        sdk.run_chunk(window, chunksize=self.CHUNKSIZE)

            t0 = time.monotonic()
            deadline = t0 + max(15.0, float(raw_frames) * 0.45)
            feed_task = asyncio.create_task(asyncio.to_thread(_feed_batches))
            received = 0
            sent_frames = 0
            total_bytes = 0
            try:
                while received < expected_total_sink_frames and time.monotonic() < deadline:
                    self._raise_if_worker_failed(sdk)
                    if is_cancelled():
                        setattr(state, "_ditto_needs_quiet_drain", True)
                        await feed_task
                        self._trim_sdk_queues(sdk, flush_all=True)
                        sink.clear()
                        break
                    jpeg_bytes = sink.pop_exact_next()
                    if jpeg_bytes is None:
                        await asyncio.sleep(0.005)
                        continue
                    if received < expected_emit_frames:
                        await on_frame(sent_frames, out_fps, jpeg_bytes)
                        sent_frames += 1
                        total_bytes += len(jpeg_bytes)
                    received += 1
                await feed_task
            except BaseException:
                with contextlib.suppress(Exception):
                    await feed_task
                raise

            if not is_cancelled() and received < expected_total_sink_frames:
                logger.warning(
                    "[Ditto] clip=%s timed out waiting frames (%d/%d)",
                    clip_id,
                    received,
                    expected_total_sink_frames,
                )
                self._trim_sdk_queues(sdk, flush_all=True)
                sink.clear()

            elapsed = time.monotonic() - t0
            avg_kb = (total_bytes / 1024.0 / sent_frames) if sent_frames > 0 else 0.0
            logger.info(
                "[Ditto] clip=%s done frames=%d/%d fps=%.1f elapsed=%.2fs avg_kb=%.1f",
                clip_id,
                sent_frames,
                expected_emit_frames,
                out_fps,
                elapsed,
                avg_kb,
            )
            return sent_frames, out_fps

    async def on_expression_change(
        self,
        state: SessionState,
        is_cancelled: Callable[[], bool],
        on_preview_frame: Callable[[bytes], Awaitable[None]],
        on_idle_reset: Optional[Callable[[], Awaitable[None]]] = None,
    ) -> None:
        sdk = getattr(state, "_ditto_sdk", None)
        sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
        if sdk is None or sink is None:
            return

        active_expr = self._sync_expression_to_sdk(state, sdk)
        clip_lock = getattr(state, "_ditto_clip_lock", None)
        if clip_lock is None:
            clip_lock = asyncio.Lock()
            setattr(state, "_ditto_clip_lock", clip_lock)

        if is_cancelled() or state.voice_state == "speaking" or clip_lock.locked():
            return

        if active_expr == "neutral":
            fallback_jpeg = getattr(state, "_ditto_last_jpeg", b"")
            if fallback_jpeg and not is_cancelled():
                await on_preview_frame(fallback_jpeg)
            if on_idle_reset is not None and not is_cancelled():
                await on_idle_reset()
            return

        out_fps = 25.0 / float(self.render_stride)
        completed_preview = False
        last_preview_jpeg = b""
        async with clip_lock:
            if is_cancelled() or state.voice_state == "speaking":
                return
            setattr(state, "_ditto_clip_mode", True)
            setattr(state, "_ditto_sent_initial_fallback", True)
            self._raise_if_worker_failed(sdk)
            await self._drain_after_cancel_if_needed(state, sdk, sink)
            if is_cancelled() or state.voice_state == "speaking":
                return

            active_expr = self._sync_expression_to_sdk(state, sdk)
            if active_expr == "neutral":
                fallback_jpeg = getattr(state, "_ditto_last_jpeg", b"")
                if fallback_jpeg and not is_cancelled():
                    await on_preview_frame(fallback_jpeg)
                if on_idle_reset is not None and not is_cancelled():
                    await on_idle_reset()
                return

            valid_clip_len = max(5, 80 - self.overlap_v2)
            padded_frames = 2 * valid_clip_len
            num_chunks = max(1, padded_frames // 5)
            chunks_per_batch = max(1, valid_clip_len // 5)

            left_pad = np.zeros((self.CHUNKSIZE[0] * 640,), dtype=np.float32)
            noise_std = float(getattr(self, "tail_ambient_noise_std", self.DEFAULT_TAIL_AMBIENT_NOISE_STD))
            body = self._make_ambient_silence(padded_frames * 640, noise_std)
            right_pad = np.zeros((self.CHUNKSIZE[2] * 640 + 80,), dtype=np.float32)
            padded_audio = np.concatenate([left_pad, body, right_pad])

            sink.clear()
            warp_q = getattr(sdk, "warp_f3d_queue", None)
            if hasattr(warp_q, "reset_phase"):
                warp_q.reset_phase(skip_head=0)

            expected_total_sink_frames = (padded_frames + self.render_stride - 1) // self.render_stride

            def _feed_preview_batches() -> None:
                for batch_start in range(0, num_chunks, chunks_per_batch):
                    if is_cancelled() or getattr(sdk, "worker_exception", None) is not None:
                        break
                    batch_end = min(num_chunks, batch_start + chunks_per_batch)
                    for idx in range(batch_start, batch_end):
                        start = idx * self.STEP_SAMPLES
                        window = padded_audio[start : start + self.WINDOW_SAMPLES]
                        sdk.run_chunk(window, chunksize=self.CHUNKSIZE)

            t0 = time.monotonic()
            deadline = t0 + 8.0
            feed_task = asyncio.create_task(asyncio.to_thread(_feed_preview_batches))
            received = 0
            sent_frames = 0
            last_emit_at = 0.0
            pace_cap = min(0.06, 1.0 / max(1.0, out_fps))
            try:
                while received < expected_total_sink_frames and time.monotonic() < deadline:
                    self._raise_if_worker_failed(sdk)
                    if is_cancelled():
                        setattr(state, "_ditto_needs_quiet_drain", True)
                        await feed_task
                        self._trim_sdk_queues(sdk, flush_all=True)
                        sink.clear()
                        break
                    jpeg_bytes = sink.pop_exact_next()
                    if jpeg_bytes is None:
                        await asyncio.sleep(0.005)
                        continue
                    now_emit = time.monotonic()
                    if last_emit_at > 0.0:
                        wait_s = pace_cap - (now_emit - last_emit_at)
                        if wait_s > 0.002:
                            await asyncio.sleep(wait_s)
                            if is_cancelled():
                                setattr(state, "_ditto_needs_quiet_drain", True)
                                await feed_task
                                self._trim_sdk_queues(sdk, flush_all=True)
                                sink.clear()
                                break
                    last_emit_at = time.monotonic()
                    await on_preview_frame(jpeg_bytes)
                    last_preview_jpeg = jpeg_bytes
                    sent_frames += 1
                    received += 1
                await feed_task
            except BaseException:
                setattr(state, "_ditto_needs_quiet_drain", True)
                with contextlib.suppress(BaseException):
                    await feed_task
                self._trim_sdk_queues(sdk, flush_all=True)
                sink.clear()
                raise

            if not is_cancelled() and received < expected_total_sink_frames:
                self._trim_sdk_queues(sdk, flush_all=True)
                sink.clear()

            completed_preview = (not is_cancelled()) and sent_frames > 0
            logger.info(
                "[Ditto] expression preview expr=%s frames=%d/%d elapsed=%.2fs",
                active_expr,
                sent_frames,
                expected_total_sink_frames,
                time.monotonic() - t0,
            )

        if completed_preview:
            fallback_jpeg = getattr(state, "_ditto_last_jpeg", b"")
            if fallback_jpeg:
                hold_s = max(0.0, min(float(self.EXPRESSION_PREVIEW_HOLD_SECONDS), state.expression_until - time.monotonic()))
                hold_deadline = time.monotonic() + hold_s
                while time.monotonic() < hold_deadline:
                    if is_cancelled() or state.voice_state == "speaking" or clip_lock.locked():
                        return
                    await asyncio.sleep(min(0.05, max(0.005, hold_deadline - time.monotonic())))
                if not is_cancelled() and state.voice_state != "speaking" and not clip_lock.locked():
                    transition_frames = self._blend_jpeg_transition(
                        last_preview_jpeg,
                        fallback_jpeg,
                        steps=self.EXPRESSION_RESET_BLEND_STEPS,
                        quality=self.jpeg_quality,
                    )
                    for idx, frame_jpeg in enumerate(transition_frames):
                        if is_cancelled() or state.voice_state == "speaking" or clip_lock.locked():
                            return
                        await on_preview_frame(frame_jpeg)
                        if idx + 1 < len(transition_frames):
                            await asyncio.sleep(self.EXPRESSION_RESET_BLEND_INTERVAL)
                    if (
                        on_idle_reset is not None
                        and not is_cancelled()
                        and state.voice_state != "speaking"
                        and not clip_lock.locked()
                    ):
                        await on_idle_reset()


def effective_render_interval(state: SessionState, now: float) -> float:
    """Throttles background frame pushes to 2 fps while thinking/idle with no active audio or expression."""
    base_interval = 1.0 / max(10, min(state.fps, 30))
    has_active_expression = bool(state.expression and now <= state.expression_until)
    if state.voice_state in ("thinking", "idle") and not has_active_expression and state.pcm_queue.empty():
        return 0.5
    return base_interval


def decode_portrait_base64(raw_b64: Optional[str]) -> Optional[Image.Image]:
    if not raw_b64:
        return None
    raw_bytes = base64.b64decode(raw_b64)
    with Image.open(io.BytesIO(raw_bytes)) as img:
        rgb = img.convert("RGB")
        rgb.thumbnail((768, 768), Image.Resampling.LANCZOS)
        return rgb


def create_app(backend: AvatarRenderBackend, api_token: str = "") -> FastAPI:
    app = FastAPI(title="mobileLLM Ditto Avatar Server", version="1.0.0")
    expected_token = api_token.strip()

    @app.get("/health")
    async def health(authorization: Optional[str] = Header(default=None)) -> JSONResponse:
        if not verify_bearer_token(expected_token, authorization):
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid or missing Bearer token")
        return JSONResponse(
            {
                "status": "ok",
                "mode": backend.name,
                "auth_required": bool(expected_token),
            }
        )

    @app.websocket("/ws/avatar")
    async def ws_avatar(websocket: WebSocket) -> None:
        await websocket.accept()
        auth_header = websocket.headers.get("authorization")
        if not verify_bearer_token(expected_token, auth_header):
            await websocket.close(code=4401, reason="Unauthorized")
            return

        state = SessionState()
        prepared = False
        sender_task: Optional[asyncio.Task[None]] = None
        ingest_task: Optional[asyncio.Task[None]] = None
        clip_task: Optional[asyncio.Task[None]] = None
        expr_preview_task: Optional[asyncio.Task[None]] = None
        clip_queue: asyncio.Queue[tuple[int, str, str, bytes]] = asyncio.Queue(maxsize=16)
        clip_generation = 0
        active_clip_count = 0
        send_lock = asyncio.Lock()
        closed_event = asyncio.Event()
        audio_chunks_received = 0
        audio_bytes_received = 0

        async def safe_send_text(text_payload: str) -> None:
            if closed_event.is_set() or websocket.client_state != WebSocketState.CONNECTED:
                return
            async with send_lock:
                if closed_event.is_set() or websocket.client_state != WebSocketState.CONNECTED:
                    return
                await websocket.send_text(text_payload)

        async def safe_send_bytes(byte_payload: bytes) -> bool:
            if closed_event.is_set() or websocket.client_state != WebSocketState.CONNECTED:
                return False
            async with send_lock:
                if closed_event.is_set() or websocket.client_state != WebSocketState.CONNECTED:
                    return False
                await websocket.send_bytes(byte_payload)
                return True

        async def audio_ingest_loop() -> None:
            nonlocal prepared
            try:
                while not closed_event.is_set():
                    first_chunk = await state.pcm_queue.get()
                    if closed_event.is_set():
                        break
                    parts = [first_chunk]
                    while not state.pcm_queue.empty():
                        try:
                            parts.append(state.pcm_queue.get_nowait())
                        except asyncio.QueueEmpty:
                            break
                    merged_pcm = parts[0] if len(parts) == 1 else b"".join(parts)
                    if not prepared:
                        await backend.prepare_session(state)
                        prepared = True
                    await backend.ingest_pcm(state, merged_pcm)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                logger.warning("[AvatarWS] audio ingest error: %s", exc)
                with contextlib.suppress(Exception):
                    await safe_send_text(json.dumps({"type": "error", "message": str(exc)}))
                closed_event.set()

        async def render_loop() -> None:
            nonlocal prepared
            last_emit_at = 0.0
            try:
                while not closed_event.is_set():
                    if active_clip_count > 0:
                        await asyncio.sleep(0.05)
                        continue
                    base_interval = 1.0 / max(10, min(state.fps, 30))
                    if backend.streams_audio_independently:
                        if not prepared:
                            await backend.prepare_session(state)
                            prepared = True
                        jpeg_bytes = await backend.render_next_frame(state, None)
                        if not jpeg_bytes:
                            await asyncio.sleep(0.02)
                            continue
                        elapsed = time.monotonic() - last_emit_at
                        if elapsed < base_interval:
                            await asyncio.sleep(base_interval - elapsed)
                            if closed_event.is_set():
                                break
                        last_emit_at = time.monotonic()
                        sent = await safe_send_bytes(jpeg_bytes)
                        if not sent:
                            break
                        continue

                    interval = effective_render_interval(state, time.monotonic())
                    chunk: Optional[bytes] = None
                    try:
                        chunk = await asyncio.wait_for(state.pcm_queue.get(), timeout=interval)
                    except asyncio.TimeoutError:
                        chunk = None

                    if closed_event.is_set():
                        break

                    # Pace frame emission to base_interval and coalesce bursty small PCM packets.
                    elapsed = time.monotonic() - last_emit_at
                    if elapsed < base_interval:
                        await asyncio.sleep(base_interval - elapsed)
                        if closed_event.is_set():
                            break

                    if chunk is not None:
                        parts = [chunk]
                        while not state.pcm_queue.empty():
                            try:
                                parts.append(state.pcm_queue.get_nowait())
                            except asyncio.QueueEmpty:
                                break
                        if len(parts) > 1:
                            chunk = b"".join(parts)

                    if not prepared:
                        await backend.prepare_session(state)
                        prepared = True

                    last_emit_at = time.monotonic()
                    jpeg_bytes = await backend.render_next_frame(state, chunk)
                    if jpeg_bytes:
                        sent = await safe_send_bytes(jpeg_bytes)
                        if not sent:
                            break
            except asyncio.CancelledError:
                raise
            except (WebSocketDisconnect, RuntimeError, ConnectionResetError, AssertionError):
                closed_event.set()

        async def clip_worker_loop() -> None:
            nonlocal prepared, active_clip_count
            try:
                while not closed_event.is_set():
                    gen, clip_id, audio_fmt, audio_bytes = await clip_queue.get()
                    if closed_event.is_set():
                        break
                    if gen != clip_generation:
                        with contextlib.suppress(Exception):
                            await safe_send_text(
                                json.dumps(
                                    {
                                        "type": "clip_end",
                                        "clip_id": clip_id,
                                        "total_frames": 0,
                                        "fps": float(state.fps),
                                        "cancelled": True,
                                    }
                                )
                            )
                        continue

                    active_clip_count += 1
                    try:
                        if not prepared:
                            await backend.prepare_session(state)
                            prepared = True

                        async def _emit_frame(idx: int, out_fps: float, jpeg_bytes: bytes) -> None:
                            if closed_event.is_set() or gen != clip_generation:
                                return
                            pkt = encode_clip_frame_packet(clip_id, idx, out_fps, jpeg_bytes)
                            await safe_send_bytes(pkt)

                        total_frames, out_fps = await backend.render_clip(
                            state=state,
                            clip_id=clip_id,
                            audio_bytes=audio_bytes,
                            audio_format=audio_fmt,
                            is_cancelled=lambda: closed_event.is_set() or gen != clip_generation,
                            on_frame=_emit_frame,
                        )
                        await safe_send_text(
                            json.dumps(
                                {
                                    "type": "clip_end",
                                    "clip_id": clip_id,
                                    "total_frames": total_frames,
                                    "fps": round(out_fps, 3),
                                    "cancelled": bool(closed_event.is_set() or gen != clip_generation),
                                }
                            )
                        )
                    except asyncio.CancelledError:
                        raise
                    except Exception as exc:
                        logger.warning("[AvatarWS] clip=%s render error: %s", clip_id, exc)
                        with contextlib.suppress(Exception):
                            await safe_send_text(
                                json.dumps(
                                    {
                                        "type": "clip_end",
                                        "clip_id": clip_id,
                                        "total_frames": 0,
                                        "fps": float(state.fps),
                                        "cancelled": True,
                                    }
                                )
                            )
                            await safe_send_text(json.dumps({"type": "error", "message": str(exc)}))
                    finally:
                        active_clip_count = max(0, active_clip_count - 1)
            except asyncio.CancelledError:
                raise

        try:
            while True:
                message = await websocket.receive()
                if message["type"] == "websocket.disconnect":
                    closed_event.set()
                    break

                if "text" in message and message["text"] is not None:
                    payload = json.loads(message["text"])
                    msg_type = payload.get("type")
                    if msg_type == "hello":
                        state.model_id = str(payload.get("model_id") or "ditto-default")
                        state.fps = int(payload.get("fps") or 25)
                        state.sample_rate = int(payload.get("sample_rate") or 16000)
                        portrait_b64 = payload.get("portrait_jpeg_base64")
                        has_portrait = False
                        if portrait_b64:
                            try:
                                state.portrait_image = decode_portrait_base64(portrait_b64)
                                has_portrait = state.portrait_image is not None
                            except Exception:
                                pass
                        await backend.prepare_session(state)
                        prepared = True
                        logger.info(
                            "[AvatarWS] hello model=%s fps=%d sample_rate=%d portrait=%s",
                            state.model_id,
                            state.fps,
                            state.sample_rate,
                            has_portrait,
                        )
                        await safe_send_text(json.dumps({"type": "ready", "backend": backend.name}))
                        if backend.streams_audio_independently and ingest_task is None:
                            ingest_task = asyncio.create_task(audio_ingest_loop())
                        if clip_task is None:
                            clip_task = asyncio.create_task(clip_worker_loop())
                        if sender_task is None:
                            sender_task = asyncio.create_task(render_loop())
                    elif msg_type == "state":
                        prev_state = state.voice_state
                        state.voice_state = str(payload.get("state") or "idle")
                        await backend.on_voice_state_change(state, prev_state, state.voice_state)
                        logger.info("[AvatarWS] state -> %s", state.voice_state)
                    elif msg_type == "expression":
                        state.expression = payload.get("name")
                        state.expression_intensity = float(payload.get("intensity") or 0.8)
                        duration = float(payload.get("duration") or 3.0)
                        state.expression_until = time.monotonic() + max(0.2, duration)
                        state.expression_seq += 1
                        my_expr_seq = state.expression_seq
                        if expr_preview_task is not None and not expr_preview_task.done():
                            expr_preview_task.cancel()
                        logger.info(
                            "[AvatarWS] expression=%s intensity=%.2f duration=%.1fs",
                            state.expression,
                            state.expression_intensity,
                            duration,
                        )

                        async def _run_expression_preview(seq: int) -> None:
                            if not prepared:
                                return
                            try:
                                async def _send_preview(frame_bytes: bytes) -> None:
                                    if (
                                        closed_event.is_set()
                                        or state.expression_seq != seq
                                        or state.voice_state == "speaking"
                                        or not clip_queue.empty()
                                    ):
                                        return
                                    await safe_send_bytes(frame_bytes)

                                async def _send_idle_reset() -> None:
                                    if (
                                        closed_event.is_set()
                                        or state.expression_seq != seq
                                        or state.voice_state == "speaking"
                                        or not clip_queue.empty()
                                    ):
                                        return
                                    await safe_send_text(json.dumps({"type": "idle_reset"}))

                                await backend.on_expression_change(
                                    state=state,
                                    is_cancelled=lambda: (
                                        closed_event.is_set()
                                        or state.expression_seq != seq
                                        or state.voice_state == "speaking"
                                        or not clip_queue.empty()
                                    ),
                                    on_preview_frame=_send_preview,
                                    on_idle_reset=_send_idle_reset,
                                )
                            except asyncio.CancelledError:
                                raise
                            except Exception as exc:
                                logger.warning("[AvatarWS] expression preview error: %s", exc)

                        expr_preview_task = asyncio.create_task(_run_expression_preview(my_expr_seq))
                    elif msg_type == "interrupt":
                        state.expression_seq += 1
                        if expr_preview_task is not None and not expr_preview_task.done():
                            expr_preview_task.cancel()
                        clip_generation += 1
                        cancelled_clips = 0
                        while not clip_queue.empty():
                            try:
                                _, stale_clip_id, _, _ = clip_queue.get_nowait()
                                cancelled_clips += 1
                                with contextlib.suppress(Exception):
                                    await safe_send_text(
                                        json.dumps(
                                            {
                                                "type": "clip_end",
                                                "clip_id": stale_clip_id,
                                                "total_frames": 0,
                                                "fps": float(state.fps),
                                                "cancelled": True,
                                            }
                                        )
                                    )
                            except asyncio.QueueEmpty:
                                break
                        dropped = 0
                        while not state.pcm_queue.empty():
                            try:
                                state.pcm_queue.get_nowait()
                                dropped += 1
                            except asyncio.QueueEmpty:
                                break
                        await backend.on_interrupt(state)
                        logger.info(
                            "[AvatarWS] interrupt (dropped_pcm_chunks=%d cancelled_clips=%d)",
                            dropped,
                            cancelled_clips,
                        )

                elif "bytes" in message and message["bytes"] is not None:
                    pcm_bytes = message["bytes"]
                    if not pcm_bytes:
                        continue
                    parsed_clip = parse_clip_audio_packet(pcm_bytes)
                    if parsed_clip is not None:
                        clip_id, audio_fmt, audio_bytes = parsed_clip
                        state.expression_seq += 1
                        if expr_preview_task is not None and not expr_preview_task.done():
                            expr_preview_task.cancel()
                        if clip_task is None:
                            clip_task = asyncio.create_task(clip_worker_loop())
                        if clip_queue.full():
                            with contextlib.suppress(asyncio.QueueEmpty):
                                clip_queue.get_nowait()
                        await clip_queue.put((clip_generation, clip_id, audio_fmt, audio_bytes))
                        logger.info(
                            "[AvatarWS] queued clip=%s format=%s kb=%.1f",
                            clip_id,
                            audio_fmt,
                            len(audio_bytes) / 1024.0,
                        )
                        continue
                    audio_chunks_received += 1
                    audio_bytes_received += len(pcm_bytes)
                    if audio_chunks_received == 1 or audio_chunks_received % 25 == 0:
                        logger.info(
                            "[AvatarWS] audio chunks=%d total_kb=%.1f",
                            audio_chunks_received,
                            audio_bytes_received / 1024.0,
                        )
                    if state.pcm_queue.full():
                        with contextlib.suppress(asyncio.QueueEmpty):
                            state.pcm_queue.get_nowait()
                    await state.pcm_queue.put(pcm_bytes)

        except WebSocketDisconnect:
            closed_event.set()
        except Exception as exc:
            closed_event.set()
            logger.warning("[AvatarWS] session error: %s", exc)
            with contextlib.suppress(Exception):
                await safe_send_text(json.dumps({"type": "error", "message": str(exc)}))
        finally:
            closed_event.set()
            for task in (expr_preview_task, clip_task, ingest_task, sender_task):
                if task is not None:
                    task.cancel()
                    with contextlib.suppress(BaseException):
                        await task
            await backend.close_session(state)
            logger.info(
                "[AvatarWS] closed (audio_chunks=%d total_kb=%.1f)",
                audio_chunks_received,
                audio_bytes_received / 1024.0,
            )

    return app


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="mobileLLM Ditto Remote Avatar Streaming Server")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--token", default=os.getenv("AVATAR_API_TOKEN", ""))
    parser.add_argument("--mode", choices=["mock", "ditto"], default="mock")
    parser.add_argument("--source-image", type=Path, default=None)
    parser.add_argument("--debug-overlay", action="store_true", help="Draw mock state & audio level overlay onto frames")
    parser.add_argument("--ditto-repo", type=Path, default=Path("./ditto-talkinghead"))
    parser.add_argument("--cfg-pkl", type=Path, default=Path("./ditto-talkinghead/checkpoints/ditto_cfg/v0.4_hubert_cfg_trt_online.pkl"))
    parser.add_argument("--data-root", type=Path, default=Path("./ditto-talkinghead/checkpoints/ditto_trt_Ampere_Plus"))
    parser.add_argument("--sampling-timesteps", type=int, default=8, help="Diffusion steps for Ditto (lower is faster)")
    parser.add_argument("--overlap-v2", type=int, default=70, help="Online overlap frames 50-75")
    parser.add_argument("--render-stride", type=int, default=2, help="Render every Nth frame on GPU (2 = 12.5fps real-time)")
    parser.add_argument("--jpeg-max-size", type=int, default=480, help="Max edge px for streamed JPEG frames (Ditto mode)")
    parser.add_argument("--jpeg-quality", type=int, default=68, help="JPEG quality 45-95 for streamed frames (Ditto mode)")
    parser.add_argument("--lip-sync-lead-ms", type=int, default=200, help="Advance lip motion by N ms (0-400, 40ms step) to cancel pipeline/UI lag")
    parser.add_argument(
        "--tail-ambient-noise-std",
        type=float,
        default=DittoStreamBackend.DEFAULT_TAIL_AMBIENT_NOISE_STD,
        help="Micro ambient noise std (0.0-0.005, ~-60dB) on Ditto tail silence to keep subtle head motion",
    )
    return parser.parse_args()


def select_ws_backend() -> str:
    """Prefers sans-io WebSocket implementations to avoid websockets.legacy close drain AssertionError."""
    import importlib.util
    from uvicorn.config import WS_PROTOCOLS

    if "websockets-sansio" in WS_PROTOCOLS:
        return "websockets-sansio"
    if "wsproto" in WS_PROTOCOLS and importlib.util.find_spec("wsproto") is not None:
        return "wsproto"
    return "auto"


def main() -> None:
    import uvicorn

    args = parse_args()
    if args.mode == "mock":
        backend: AvatarRenderBackend = MockAvatarBackend(
            default_source=args.source_image,
            debug_overlay=args.debug_overlay,
        )
    else:
        backend = DittoStreamBackend(
            ditto_repo=args.ditto_repo,
            cfg_pkl=args.cfg_pkl,
            data_root=args.data_root,
            default_source=args.source_image,
            sampling_timesteps=args.sampling_timesteps,
            overlap_v2=args.overlap_v2,
            render_stride=args.render_stride,
            jpeg_max_size=args.jpeg_max_size,
            jpeg_quality=args.jpeg_quality,
            lip_sync_lead_ms=args.lip_sync_lead_ms,
            tail_ambient_noise_std=args.tail_ambient_noise_std,
        )

    ws_backend = select_ws_backend()
    logger.info("[AvatarServer] starting mode=%s ws=%s", backend.name, ws_backend)
    app = create_app(backend=backend, api_token=args.token)
    uvicorn.run(app, host=args.host, port=args.port, log_level="info", ws=ws_backend)


if __name__ == "__main__":
    main()
