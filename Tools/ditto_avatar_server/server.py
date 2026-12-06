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
import hmac
import io
import json
import logging
import os
import queue
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

import numpy as np
from fastapi import FastAPI, Header, HTTPException, WebSocket, WebSocketDisconnect, status
from fastapi.responses import JSONResponse
from PIL import Image, ImageDraw
from starlette.websockets import WebSocketState

logger = logging.getLogger("uvicorn.error")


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

    async def render_next_frame(self, state: SessionState, pcm_chunk: Optional[bytes]) -> bytes:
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
        self.skipped_count = 0

    def put(self, item: Any, *args: Any, **kwargs: Any) -> None:
        if item is None:
            self._inner.put(None, *args, **kwargs)
            return
        idx = self._seen
        self._seen += 1
        if idx % self.stride != 0:
            self.skipped_count += 1
            return
        self._inner.put(item, *args, **kwargs)

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)


class DittoStreamBackend(AvatarRenderBackend):
    """Bridges `antgroup/ditto-talkinghead` StreamSDK for GPU real-time talking-head synthesis."""

    name = "ditto-talkinghead"
    streams_audio_independently = True
    CHUNKSIZE = (3, 5, 2)
    WINDOW_SAMPLES = sum(CHUNKSIZE) * 640 + 80  # 6480 samples (~405ms @ 16kHz)
    STEP_SAMPLES = CHUNKSIZE[1] * 640          # 3200 samples (200ms stride)
    ONLINE_OVERLAP_V2 = 65                     # valid_clip_len = 80 - 65 = 15 frames (0.6s)
    MAX_PENDING_WARP_FRAMES = 6                # Cap queued warp frames to prevent buildup
    MAX_DOWNSTREAM_FRAMES = 3                  # Cap decode/putback/writer queues during playback
    STOP_TAIL_WARP_FRAMES = 2                  # Keep only ~2 tail frames when speech ends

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
        sampling_timesteps: int = 4,
        overlap_v2: int = 65,
        render_stride: int = 2,
        jpeg_max_size: int = 512,
        jpeg_quality: int = 72,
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
        self._sdk_cls: Any = None
        self._load_sdk_class()

    def _load_sdk_class(self) -> None:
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

            if self.render_stride > 1 and getattr(sdk, "warp_f3d_queue", None) is not None:
                sdk.warp_f3d_queue = _StrideQueueProxy(sdk.warp_f3d_queue, stride=self.render_stride)

            sink = _MemoryFrameSink(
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
        setattr(state, "_ditto_sent_initial_fallback", False)
        setattr(state, "_ditto_fed_windows", 0)
        setattr(state, "_ditto_sent_frames", 0)
        setattr(state, "_ditto_skipped_warp_frames", 0)
        logger.info(
            "[Ditto] StreamSDK ready (overlap_v2=%d steps=%d stride=%d fp16=%s jpeg=%dpx@q%d)",
            self.overlap_v2,
            self.sampling_timesteps,
            self.render_stride,
            fp16_enabled,
            self.jpeg_max_size,
            self.jpeg_quality,
        )

    async def on_interrupt(self, state: SessionState) -> None:
        state.audio_level = 0.0
        setattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        sdk = getattr(state, "_ditto_sdk", None)
        if sdk is not None:
            self._trim_sdk_queues(sdk, flush_all=True)
        sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
        if sink is not None:
            sink.clear()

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
                        logger.info(
                            "[AvatarWS] expression=%s intensity=%.2f duration=%.1fs",
                            state.expression,
                            state.expression_intensity,
                            duration,
                        )
                    elif msg_type == "interrupt":
                        dropped = 0
                        while not state.pcm_queue.empty():
                            try:
                                state.pcm_queue.get_nowait()
                                dropped += 1
                            except asyncio.QueueEmpty:
                                break
                        await backend.on_interrupt(state)
                        logger.info("[AvatarWS] interrupt (dropped_pcm_chunks=%d)", dropped)

                elif "bytes" in message and message["bytes"] is not None:
                    pcm_bytes = message["bytes"]
                    if not pcm_bytes:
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
            for task in (ingest_task, sender_task):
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
    parser.add_argument("--sampling-timesteps", type=int, default=4, help="Diffusion steps for Ditto (lower is faster)")
    parser.add_argument("--overlap-v2", type=int, default=65, help="Online overlap frames 50-75 (lower boosts LMDM FPS)")
    parser.add_argument("--render-stride", type=int, default=2, help="Render every Nth frame on GPU (2 = 12.5fps real-time)")
    parser.add_argument("--jpeg-max-size", type=int, default=512, help="Max edge px for streamed JPEG frames (Ditto mode)")
    parser.add_argument("--jpeg-quality", type=int, default=72, help="JPEG quality 45-95 for streamed frames (Ditto mode)")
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
        )

    ws_backend = select_ws_backend()
    logger.info("[AvatarServer] starting mode=%s ws=%s", backend.name, ws_backend)
    app = create_app(backend=backend, api_token=args.token)
    uvicorn.run(app, host=args.host, port=args.port, log_level="info", ws=ws_backend)


if __name__ == "__main__":
    main()
