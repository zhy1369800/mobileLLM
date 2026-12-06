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
    pcm_queue: asyncio.Queue[bytes] = field(default_factory=lambda: asyncio.Queue(maxsize=32))


class AvatarRenderBackend:
    name: str = "base"

    async def prepare_session(self, state: SessionState) -> None:
        return None

    async def on_interrupt(self, state: SessionState) -> None:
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

    def __init__(self, max_frames: int = 48) -> None:
        self.frames: queue.Queue[bytes] = queue.Queue(maxsize=max_frames)
        self.rendered_count: int = 0

    def __call__(self, img_rgb: np.ndarray, fmt: str = "rgb") -> None:
        buf = io.BytesIO()
        Image.fromarray(img_rgb).save(buf, format="JPEG", quality=85)
        jpeg_bytes = buf.getvalue()
        self.rendered_count += 1
        if self.frames.full():
            with contextlib.suppress(queue.Empty):
                self.frames.get_nowait()
        with contextlib.suppress(queue.Full):
            self.frames.put_nowait(jpeg_bytes)

    def pop_latest_or_next(self) -> Optional[bytes]:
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


class DittoStreamBackend(AvatarRenderBackend):
    """Bridges `antgroup/ditto-talkinghead` StreamSDK for GPU real-time talking-head synthesis."""

    name = "ditto-talkinghead"
    CHUNKSIZE = (3, 5, 2)
    WINDOW_SAMPLES = sum(CHUNKSIZE) * 640 + 80  # 6480 samples (~405ms @ 16kHz)
    STEP_SAMPLES = CHUNKSIZE[1] * 640          # 3200 samples (200ms stride)
    ONLINE_OVERLAP_V2 = 70                     # valid_clip_len = 80 - 70 = 10 frames (0.4s)
    WARMUP_CHUNKS = 2                          # 2 chunks (10 frames) to initialize d0

    def __init__(
        self,
        ditto_repo: Path,
        cfg_pkl: Path,
        data_root: Path,
        default_source: Optional[Path] = None,
        sampling_timesteps: int = 10,
    ) -> None:
        self.ditto_repo = ditto_repo
        self.cfg_pkl = cfg_pkl
        self.data_root = data_root
        self.default_source = default_source
        self.sampling_timesteps = max(2, min(int(sampling_timesteps), 50))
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

        def _init_sdk() -> tuple[Any, _MemoryFrameSink, bytes]:
            sdk = self._sdk_cls(str(self.cfg_pkl), str(self.data_root))
            output_stub = str(runtime_dir / f"stream_{id(state)}.mp4")
            sdk.setup(
                str(source_path),
                output_stub,
                online_mode=True,
                overlap_v2=self.ONLINE_OVERLAP_V2,
                sampling_timesteps=self.sampling_timesteps,
            )

            # Close unused disk writer and redirect rendered frames into memory sink.
            with contextlib.suppress(Exception):
                sdk.writer.close()
            with contextlib.suppress(Exception):
                if hasattr(sdk, "tmp_output_path") and os.path.exists(sdk.tmp_output_path):
                    os.remove(sdk.tmp_output_path)

            sink = _MemoryFrameSink()
            sdk.writer = sink
            # Warm up motion chunks so audio2motion initializes `d0` before first spoken word.
            warmup_window = np.zeros((self.WINDOW_SAMPLES,), dtype=np.float32)
            for _ in range(self.WARMUP_CHUNKS):
                sdk.run_chunk(warmup_window, chunksize=self.CHUNKSIZE)

            fallback_jpeg = b""
            with Image.open(source_path) as img:
                buf = io.BytesIO()
                img.convert("RGB").save(buf, format="JPEG", quality=85)
                fallback_jpeg = buf.getvalue()
            return sdk, sink, fallback_jpeg

        sdk, sink, fallback_jpeg = await asyncio.to_thread(_init_sdk)
        setattr(state, "_ditto_sdk", sdk)
        setattr(state, "_ditto_sink", sink)
        setattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        setattr(state, "_ditto_last_jpeg", fallback_jpeg)
        logger.info(
            "[Ditto] StreamSDK ready (window=%d step=%d overlap_v2=%d steps=%d)",
            self.WINDOW_SAMPLES,
            self.STEP_SAMPLES,
            self.ONLINE_OVERLAP_V2,
            self.sampling_timesteps,
        )

    async def on_interrupt(self, state: SessionState) -> None:
        state.audio_level = 0.0
        setattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
        if sink is not None:
            sink.clear()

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

    async def render_next_frame(self, state: SessionState, pcm_chunk: Optional[bytes]) -> bytes:
        sdk = getattr(state, "_ditto_sdk", None)
        sink: Optional[_MemoryFrameSink] = getattr(state, "_ditto_sink", None)
        if sdk is None or sink is None:
            raise RuntimeError("Ditto StreamSDK 尚未初始化。")

        self._raise_if_worker_failed(sdk)

        audio_buf: np.ndarray = getattr(state, "_ditto_audio_buf", np.zeros((0,), dtype=np.float32))
        if pcm_chunk:
            incoming = np.frombuffer(pcm_chunk, dtype=np.int16).astype(np.float32) / 32768.0
            if incoming.size > 0:
                audio_buf = np.concatenate([audio_buf, incoming])

        def _feed_windows(buf: np.ndarray) -> np.ndarray:
            while buf.size >= self.WINDOW_SAMPLES:
                window = buf[: self.WINDOW_SAMPLES]
                sdk.run_chunk(window, chunksize=self.CHUNKSIZE)
                buf = buf[self.STEP_SAMPLES :]
            return buf

        if audio_buf.size >= self.WINDOW_SAMPLES:
            audio_buf = await asyncio.to_thread(_feed_windows, audio_buf)
        setattr(state, "_ditto_audio_buf", audio_buf)

        self._raise_if_worker_failed(sdk)

        frame_jpeg = sink.pop_latest_or_next()
        if frame_jpeg:
            sent_frames = int(getattr(state, "_ditto_sent_frames", 0)) + 1
            setattr(state, "_ditto_sent_frames", sent_frames)
            if sent_frames == 1 or sent_frames % 25 == 0:
                logger.info(
                    "[Ditto] rendered_frames=%d sent=%d queued=%d",
                    sink.rendered_count,
                    sent_frames,
                    sink.frames.qsize(),
                )
            setattr(state, "_ditto_last_jpeg", frame_jpeg)
            return frame_jpeg

        return getattr(state, "_ditto_last_jpeg", b"")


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

        async def render_loop() -> None:
            nonlocal prepared
            last_emit_at = 0.0
            try:
                while not closed_event.is_set():
                    interval = effective_render_interval(state, time.monotonic())
                    base_interval = 1.0 / max(10, min(state.fps, 30))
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
                        if sender_task is None:
                            sender_task = asyncio.create_task(render_loop())
                    elif msg_type == "state":
                        state.voice_state = str(payload.get("state") or "idle")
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
            if sender_task is not None:
                sender_task.cancel()
                with contextlib.suppress(BaseException):
                    await sender_task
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
    parser.add_argument("--sampling-timesteps", type=int, default=10, help="Diffusion steps for Ditto (lower is faster)")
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
        )

    ws_backend = select_ws_backend()
    logger.info("[AvatarServer] starting mode=%s ws=%s", backend.name, ws_backend)
    app = create_app(backend=backend, api_token=args.token)
    uvicorn.run(app, host=args.host, port=args.port, log_level="info", ws=ws_backend)


if __name__ == "__main__":
    main()
