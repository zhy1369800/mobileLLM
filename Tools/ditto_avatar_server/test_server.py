# SPDX-License-Identifier: MIT

import asyncio
import base64
import io
import json
import os
import queue
import struct
import tempfile
import time
import unittest
import wave
from pathlib import Path
from typing import Any
from unittest import mock

import numpy as np
from fastapi.testclient import TestClient
from PIL import Image
from starlette.websockets import WebSocketDisconnect

from server import (
    CLIP_AUDIO_MAGIC,
    CLIP_FRAME_MAGIC,
    DittoStreamBackend,
    MockAvatarBackend,
    SessionState,
    _StrideQueueProxy,
    create_app,
    decode_audio_to_float32_16k,
    effective_render_interval,
    encode_clip_frame_packet,
    parse_clip_audio_packet,
    verify_bearer_token,
)


class DittoAvatarServerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.token = "test-secret-123"
        self.app = create_app(backend=MockAvatarBackend(), api_token=self.token)
        self.client = TestClient(self.app)

    def test_verify_bearer_token(self) -> None:
        self.assertTrue(verify_bearer_token("", None))
        self.assertFalse(verify_bearer_token("abc", None))
        self.assertFalse(verify_bearer_token("abc", "Basic abc"))
        self.assertFalse(verify_bearer_token("abc", "Bearer wrong"))
        self.assertTrue(verify_bearer_token("abc", "Bearer abc"))
        self.assertTrue(verify_bearer_token("abc", "bearer   abc "))

    def test_health_auth_enforcement(self) -> None:
        resp_missing = self.client.get("/health")
        self.assertEqual(resp_missing.status_code, 401)

        resp_wrong = self.client.get("/health", headers={"Authorization": "Bearer bad"})
        self.assertEqual(resp_wrong.status_code, 401)

        resp_ok = self.client.get("/health", headers={"Authorization": f"Bearer {self.token}"})
        self.assertEqual(resp_ok.status_code, 200)
        body = resp_ok.json()
        self.assertEqual(body["status"], "ok")
        self.assertEqual(body["mode"], "ditto-mock")
        self.assertTrue(body["auth_required"])

    def test_websocket_rejects_unauthorized(self) -> None:
        with self.assertRaises(WebSocketDisconnect) as ctx:
            with self.client.websocket_connect("/ws/avatar", headers={"Authorization": "Bearer wrong"}) as ws:
                ws.receive_text()
        self.assertEqual(ctx.exception.code, 4401)

    def test_websocket_hello_pcm_expression_interrupt_and_jpeg_stream(self) -> None:
        # Build a small synthetic portrait PNG and encode base64
        img = Image.new("RGB", (128, 128), (180, 110, 140))
        buf = io.BytesIO()
        img.save(buf, format="JPEG")
        portrait_b64 = base64.b64encode(buf.getvalue()).decode("ascii")

        with self.client.websocket_connect(
            "/ws/avatar", headers={"Authorization": f"Bearer {self.token}"}
        ) as ws:
            ws.send_text(
                json.dumps(
                    {
                        "type": "hello",
                        "model_id": "ditto-girl-v1",
                        "fps": 25,
                        "sample_rate": 16000,
                        "portrait_jpeg_base64": portrait_b64,
                    }
                )
            )
            ready_msg = json.loads(ws.receive_text())
            self.assertEqual(ready_msg["type"], "ready")
            self.assertEqual(ready_msg["backend"], "ditto-mock")

            ws.send_text(json.dumps({"type": "state", "state": "speaking"}))
            ws.send_text(
                json.dumps({"type": "expression", "name": "wink", "intensity": 0.9, "duration": 2.5})
            )

            # Send 40ms of 16kHz sine PCM16 audio
            t = np.arange(640, dtype=np.float32) / 16000.0
            pcm = (np.sin(2.0 * np.pi * 440.0 * t) * 16000.0).astype(np.int16).tobytes()
            ws.send_bytes(pcm)

            frame_bytes = ws.receive_bytes()
            self.assertGreater(len(frame_bytes), 500)
            # Valid JPEG SOI marker
            self.assertEqual(frame_bytes[:2], b"\xff\xd8")

            ws.send_text(json.dumps({"type": "interrupt"}))
            ws.send_bytes(pcm)
            next_frame = ws.receive_bytes()
            self.assertEqual(next_frame[:2], b"\xff\xd8")

    def test_effective_render_interval_throttles_thinking_and_idle(self) -> None:
        state = SessionState(fps=25, voice_state="thinking")
        self.assertAlmostEqual(effective_render_interval(state, now=10.0), 0.5)

        state.voice_state = "idle"
        self.assertAlmostEqual(effective_render_interval(state, now=10.0), 0.5)

        # Active micro-expression restores full frame rate
        state.expression = "wink"
        state.expression_until = 12.0
        self.assertAlmostEqual(effective_render_interval(state, now=10.0), 1.0 / 25.0)

        # Speaking state always runs at full frame rate
        state.expression = None
        state.voice_state = "speaking"
        self.assertAlmostEqual(effective_render_interval(state, now=10.0), 1.0 / 25.0)

    def test_ditto_stream_backend_setup_passes_online_overlap_and_warmup(self) -> None:
        class _DummyWriter:
            def close(self) -> None:
                pass

        class _FakeStreamSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.cfg_pkl = cfg_pkl
                self.data_root = data_root
                self.setup_kwargs: dict = {}
                self.run_chunks: list[tuple[int, tuple[int, int, int]]] = []
                self.writer = _DummyWriter()
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue: queue.Queue = queue.Queue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.closed = False
                _FakeStreamSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                self.setup_kwargs = dict(kwargs)

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.run_chunks.append((int(audio_chunk.shape[0]), tuple(chunksize)))

            def close(self) -> None:
                self.closed = True

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 8
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend._sdk_cls = _FakeStreamSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _FakeStreamSDK.last_instance
            self.assertIsNotNone(sdk)
            assert sdk is not None
            self.assertTrue(sdk.setup_kwargs.get("online_mode"))
            self.assertEqual(sdk.setup_kwargs.get("overlap_v2"), 70)
            self.assertEqual(sdk.setup_kwargs.get("sampling_timesteps"), 8)
            self.assertEqual(sdk.run_chunks, [(6480, (3, 5, 2))] * 4)

            # 1. With client portrait_image, render_next_frame skips redundant initial fallback.
            first_with_client_portrait = await backend.render_next_frame(state, None)
            self.assertEqual(first_with_client_portrait, b"")

            # Without client portrait_image (default_source mode), 1st call yields fallback, 2nd empty.
            default_img_path = Path(tmpdir) / "default_source.jpg"
            Image.new("RGB", (64, 64), (100, 120, 140)).save(default_img_path, format="JPEG")
            backend.default_source = default_img_path
            no_client_state = SessionState(portrait_image=None)
            await backend.prepare_session(no_client_state)
            first_fallback = await backend.render_next_frame(no_client_state, None)
            self.assertEqual(first_fallback[:2], b"\xff\xd8")
            second_idle = await backend.render_next_frame(no_client_state, None)
            self.assertEqual(second_idle, b"")
            await backend.close_session(no_client_state)
            backend.default_source = None

            # 2. ingest_pcm with 6480 sine PCM16 samples triggers 1 more run_chunk call.
            t = np.arange(6480, dtype=np.float32) / 16000.0
            pcm = (np.sin(2.0 * np.pi * 440.0 * t) * 16000.0).astype(np.int16).tobytes()
            await backend.ingest_pcm(state, pcm)
            self.assertEqual(len(sdk.run_chunks), 5)
            self.assertEqual(sdk.run_chunks[-1], (6480, (3, 5, 2)))

            # 3. _StrideQueueProxy keeps every Nth frame, respects skip_head, and preserves None sentinel.
            raw_q: queue.Queue = queue.Queue()
            stride_q = _StrideQueueProxy(raw_q, stride=2)
            for idx in range(6):
                stride_q.put(f"item_{idx}")
            stride_q.put(None)
            self.assertEqual(stride_q.skipped_count, 3)
            self.assertEqual(raw_q.qsize(), 4)
            self.assertEqual([raw_q.get_nowait() for _ in range(4)], ["item_0", "item_2", "item_4", None])

            stride_3_q: queue.Queue = queue.Queue()
            proxy_3 = _StrideQueueProxy(stride_3_q, stride=3)
            proxy_3.reset_phase(skip_head=3)
            for idx in range(11):
                proxy_3.put(f"f_{idx}")
            proxy_3.put(None)
            self.assertEqual(
                [stride_3_q.get_nowait() for _ in range(stride_3_q.qsize())],
                ["f_3", "f_6", "f_9", None],
            )

            stride_1_q: queue.Queue = queue.Queue()
            proxy_1 = _StrideQueueProxy(stride_1_q, stride=1)
            proxy_1.reset_phase(skip_head=2)
            for idx in range(5):
                proxy_1.put(f"s1_{idx}")
            proxy_1.put(None)
            self.assertEqual(
                [stride_1_q.get_nowait() for _ in range(stride_1_q.qsize())],
                ["s1_2", "s1_3", "s1_4", None],
            )

            # 4. Pushing 16 warp frames (8 kept after stride-2) caps queue at 6, and oversized frames resize <= 512px.
            for idx in range(16):
                sdk.warp_f3d_queue.put(f"frame_{idx}")
            for idx in range(6):
                frame_arr = np.full((600, 800, 3), idx * 30, dtype=np.uint8)
                sdk.writer(frame_arr, fmt="rgb")
            sink = getattr(state, "_ditto_sink")
            self.assertEqual(sink.rendered_count, 6)

            frame = await backend.render_next_frame(state, None)
            self.assertEqual(frame[:2], b"\xff\xd8")
            with Image.open(io.BytesIO(frame)) as decoded:
                self.assertLessEqual(max(decoded.size), 512)
            self.assertGreater(sink.dropped_count, 0)
            self.assertLessEqual(sdk.warp_f3d_queue.qsize(), 6)

            # Ending speech flushes upstream queues and trims downstream warp queue to <= 2 tail frames.
            sdk.audio2motion_queue.put("aud_tail")
            sdk.motion_stitch_queue.put("stitch_tail")
            await backend.on_voice_state_change(state, "speaking", "listening")
            self.assertTrue(sdk.audio2motion_queue.empty())
            self.assertTrue(sdk.motion_stitch_queue.empty())
            self.assertLessEqual(sdk.warp_f3d_queue.qsize(), 2)

            # 5. _drain_queue_keep_tail preserves shutdown sentinel None.
            sentinel_q: queue.Queue = queue.Queue()
            sentinel_q.put("old_1")
            sentinel_q.put("old_2")
            sentinel_q.put(None)
            DittoStreamBackend._drain_queue_keep_tail(sentinel_q, keep=0)
            self.assertEqual(sentinel_q.get_nowait(), None)
            self.assertTrue(sentinel_q.empty())

            # 6. on_interrupt flushes pending SDK warp & sink queues.
            sdk.warp_f3d_queue.put("stale_a")
            sdk.warp_f3d_queue.put("stale_b")
            await backend.on_interrupt(state)
            self.assertTrue(sdk.warp_f3d_queue.empty())
            self.assertTrue(sink.frames.empty())

            sdk.worker_exception = ValueError("boom")
            with self.assertRaises(RuntimeError):
                await backend.render_next_frame(state, None)

            await backend.close_session(state)
            self.assertTrue(sdk.closed)

        with tempfile.TemporaryDirectory() as tmpdir:
            with mock.patch.dict(os.environ, {"TMPDIR": tmpdir}):
                asyncio.run(_exercise())

    @staticmethod
    def _make_wav_bytes(duration_sec: float = 0.4, sample_rate: int = 16000) -> bytes:
        count = max(1, int(round(duration_sec * sample_rate)))
        t = np.arange(count, dtype=np.float32) / float(sample_rate)
        pcm = (np.sin(2.0 * np.pi * 330.0 * t) * 16000.0).astype("<i2").tobytes()
        buf = io.BytesIO()
        with wave.open(buf, "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(sample_rate)
            wf.writeframes(pcm)
        return buf.getvalue()

    def test_websocket_clip_audio_roundtrip_and_interrupt(self) -> None:
        wav_bytes = self._make_wav_bytes(duration_sec=0.4, sample_rate=16000)
        decoded = decode_audio_to_float32_16k(wav_bytes, "wav")
        self.assertEqual(decoded.size, 6400)

        header = json.dumps({"clip_id": "clip_roundtrip_1", "format": "wav"}).encode("utf-8")
        mlca_pkt = CLIP_AUDIO_MAGIC + struct.pack(">H", len(header)) + header + wav_bytes
        parsed = parse_clip_audio_packet(mlca_pkt)
        self.assertEqual(parsed, ("clip_roundtrip_1", "wav", wav_bytes))
        self.assertIsNone(parse_clip_audio_packet(b"\xff\xd8\xff"))

        with self.client.websocket_connect(
            "/ws/avatar", headers={"Authorization": f"Bearer {self.token}"}
        ) as ws:
            ws.send_text(
                json.dumps({"type": "hello", "model_id": "ditto-mock", "fps": 25, "sample_rate": 16000})
            )
            ready_msg = json.loads(ws.receive_text())
            self.assertEqual(ready_msg["type"], "ready")

            ws.send_bytes(mlca_pkt)

            received_indices: list[int] = []
            clip_end_msg = None
            for _ in range(40):
                msg = ws.receive()
                if "bytes" in msg and msg["bytes"] is not None:
                    raw_bytes = msg["bytes"]
                    if raw_bytes.startswith(CLIP_FRAME_MAGIC):
                        (hdr_len,) = struct.unpack(">H", raw_bytes[4:6])
                        hdr = json.loads(raw_bytes[6 : 6 + hdr_len].decode("utf-8"))
                        jpeg_bytes = raw_bytes[6 + hdr_len :]
                        self.assertEqual(hdr["clip_id"], "clip_roundtrip_1")
                        self.assertEqual(jpeg_bytes[:2], b"\xff\xd8")
                        received_indices.append(hdr["idx"])
                elif "text" in msg and msg["text"] is not None:
                    payload = json.loads(msg["text"])
                    if payload.get("type") == "clip_end" and payload.get("clip_id") == "clip_roundtrip_1":
                        clip_end_msg = payload
                        break

            self.assertIsNotNone(clip_end_msg)
            assert clip_end_msg is not None
            self.assertFalse(clip_end_msg["cancelled"])
            self.assertEqual(clip_end_msg["total_frames"], 10)
            self.assertEqual(received_indices, list(range(10)))

            # Trigger interrupt and verify websocket stays healthy.
            ws.send_text(json.dumps({"type": "interrupt"}))
            enc = encode_clip_frame_packet("clip_test", 2, 12.5, b"\xff\xd8\xff\xd9")
            self.assertTrue(enc.startswith(CLIP_FRAME_MAGIC))

    def test_ditto_render_clip_exact_frames_and_phase_reset(self) -> None:
        class _DummyWriter:
            def close(self) -> None:
                pass

        class _ClipFakeStreamSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.cfg_pkl = cfg_pkl
                self.data_root = data_root
                self.writer = _DummyWriter()
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue: queue.Queue = queue.Queue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.chunk_counter = 0
                _ClipFakeStreamSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                pass

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.chunk_counter += 1
                # Each 2-chunk batch (valid_clip_len=10) yields 10 motion frames through warp_f3d_queue.
                if self.chunk_counter % 2 == 0:
                    for i in range(10):
                        self.warp_f3d_queue.put(f"kp_{self.chunk_counter}_{i}")
                    while not self.warp_f3d_queue.empty():
                        _ = self.warp_f3d_queue.get_nowait()
                        self.writer(np.full((64, 64, 3), 128, dtype=np.uint8), fmt="rgb")

            def close(self) -> None:
                pass

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 8
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend._sdk_cls = _ClipFakeStreamSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))
        wav_bytes = self._make_wav_bytes(duration_sec=0.28, sample_rate=16000)  # 7 raw frames -> padded 10

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _ClipFakeStreamSDK.last_instance
            assert sdk is not None
            sink = getattr(state, "_ditto_sink")

            # Shift stride phase by 1 before calling render_clip to confirm reset_phase() aligns frame 0.
            sdk.warp_f3d_queue.put("odd_phase_probe")
            sdk.warp_f3d_queue.get_nowait()

            emitted: list[tuple[int, float, bytes]] = []

            async def _on_frame(idx: int, fps: float, jpeg_bytes: bytes) -> None:
                emitted.append((idx, fps, jpeg_bytes))

            total, out_fps = await backend.render_clip(
                state=state,
                clip_id="clip_028",
                audio_bytes=wav_bytes,
                audio_format="wav",
                is_cancelled=lambda: False,
                on_frame=_on_frame,
            )
            # 7 raw frames + 5 close-mouth pad frames = 12 frames (padded to 20 -> 10 sink frames) -> ceil(12/2) = 6 emitted.
            self.assertEqual(total, 6)
            self.assertAlmostEqual(out_fps, 12.5)
            self.assertEqual([item[0] for item in emitted], [0, 1, 2, 3, 4, 5])
            self.assertTrue(all(item[2][:2] == b"\xff\xd8" for item in emitted))
            self.assertIsNone(sink.pop_exact_next())

            # render_next_frame returns empty bytes while in clip mode (no sink contention).
            idle_bytes = await backend.render_next_frame(state, None)
            self.assertEqual(idle_bytes, b"")

            # After interrupt, stale items queued by lagging workers are drained before next clip.
            await backend.on_interrupt(state)
            self.assertTrue(getattr(state, "_ditto_needs_quiet_drain", False))
            sdk.audio2motion_queue.put("stale_lmdm_tail")
            sink.frames.put_nowait(b"\xff\xd8stale")
            emitted_after_cancel: list[tuple[int, float, bytes]] = []

            async def _on_frame_after_cancel(idx: int, fps: float, jpeg_bytes: bytes) -> None:
                emitted_after_cancel.append((idx, fps, jpeg_bytes))

            total_2, _ = await backend.render_clip(
                state=state,
                clip_id="clip_after_cancel",
                audio_bytes=wav_bytes,
                audio_format="wav",
                is_cancelled=lambda: False,
                on_frame=_on_frame_after_cancel,
            )
            self.assertFalse(getattr(state, "_ditto_needs_quiet_drain", True))
            self.assertTrue(sdk.audio2motion_queue.empty())
            self.assertEqual(total_2, 6)
            self.assertEqual([item[0] for item in emitted_after_cancel], [0, 1, 2, 3, 4, 5])

        with tempfile.TemporaryDirectory() as tmpdir:
            with mock.patch.dict(os.environ, {"TMPDIR": tmpdir}):
                asyncio.run(_exercise())

    def test_ditto_clip_render_with_lip_sync_lead(self) -> None:
        class _RecordingQueue(queue.Queue):
            def __init__(self) -> None:
                super().__init__()
                self.kept_items: list[Any] = []

            def put(self, item: Any, *args: Any, **kwargs: Any) -> None:
                self.kept_items.append(item)
                super().put(item, *args, **kwargs)

        class _LeadFakeStreamSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue = _RecordingQueue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.chunk_counter = 0
                self.raw_frame_idx = 0
                _LeadFakeStreamSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                pass

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.chunk_counter += 1
                if self.chunk_counter % 2 == 0:
                    for _ in range(10):
                        self.warp_f3d_queue.put(f"raw_{self.raw_frame_idx}")
                        self.raw_frame_idx += 1
                    while not self.warp_f3d_queue.empty():
                        _ = self.warp_f3d_queue.get_nowait()
                        self.writer(np.full((64, 64, 3), 128, dtype=np.uint8), fmt="rgb")

            def close(self) -> None:
                pass

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 8
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend.lip_sync_lead_ms = 120
        backend.lip_sync_lead_frames = 3
        backend._sdk_cls = _LeadFakeStreamSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))
        wav_bytes = self._make_wav_bytes(duration_sec=0.28, sample_rate=16000)  # 7 raw + 5 close-mouth = 12 frames

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _LeadFakeStreamSDK.last_instance
            assert sdk is not None
            sink = getattr(state, "_ditto_sink")
            inner_q = sdk.warp_f3d_queue._inner
            inner_q.kept_items.clear()
            sdk.chunk_counter = 0
            sdk.raw_frame_idx = 0

            emitted: list[tuple[int, float, bytes]] = []

            async def _on_frame(idx: int, fps: float, jpeg_bytes: bytes) -> None:
                emitted.append((idx, fps, jpeg_bytes))

            total, out_fps = await backend.render_clip(
                state=state,
                clip_id="clip_lead_120",
                audio_bytes=wav_bytes,
                audio_format="wav",
                is_cancelled=lambda: False,
                on_frame=_on_frame,
            )
            # 12 raw frames + 3 lead frames = 15 input -> padded to 20; skip_head=3, stride=2 => raw_3,5,...,19 (9 sink frames).
            # expected_emit_frames = ceil(12/2) = 6.
            self.assertEqual(total, 6)
            self.assertAlmostEqual(out_fps, 12.5)
            self.assertEqual([item[0] for item in emitted], [0, 1, 2, 3, 4, 5])
            self.assertEqual(inner_q.kept_items[:4], ["raw_3", "raw_5", "raw_7", "raw_9"])
            self.assertEqual(len(inner_q.kept_items), 9)
            self.assertIsNone(sink.pop_exact_next())

        with tempfile.TemporaryDirectory() as tmpdir:
            with mock.patch.dict(os.environ, {"TMPDIR": tmpdir}):
                asyncio.run(_exercise())

    def test_normalize_ort_providers_caps_cudnn_workspace(self) -> None:
        normalized = DittoStreamBackend._normalize_ort_providers(
            [
                "CUDAExecutionProvider",
                ("CUDAExecutionProvider", {"device_id": 0, "cudnn_conv_use_max_workspace": "1"}),
                "CPUExecutionProvider",
            ]
        )
        self.assertEqual(normalized[0][0], "CUDAExecutionProvider")
        self.assertEqual(normalized[0][1]["cudnn_conv_algo_search"], "HEURISTIC")
        self.assertEqual(normalized[0][1]["cudnn_conv_use_max_workspace"], "0")
        self.assertEqual(normalized[0][1]["arena_extend_strategy"], "kSameAsRequested")

        self.assertEqual(normalized[1][1]["device_id"], 0)
        self.assertEqual(normalized[1][1]["cudnn_conv_use_max_workspace"], "1")
        self.assertEqual(normalized[1][1]["cudnn_conv_algo_search"], "HEURISTIC")
        self.assertEqual(normalized[2], "CPUExecutionProvider")

        # On <18GB GPUs (e.g. 15GB T4), HuBERT ONNX is routed to CPU to avoid 16GB Conv_584 OOM.
        hubert_t4 = DittoStreamBackend._normalize_ort_providers(
            ["CUDAExecutionProvider", "CPUExecutionProvider"],
            model_path="/content/ditto_pytorch/aux_models/hubert_streaming_fix_kv.onnx",
            low_vram_gpu=True,
        )
        self.assertEqual(hubert_t4, ["CPUExecutionProvider"])

        # On >=18GB GPUs (e.g. 24GB L4), HuBERT stays on CUDA with safe workspace options.
        hubert_l4 = DittoStreamBackend._normalize_ort_providers(
            ["CUDAExecutionProvider", "CPUExecutionProvider"],
            model_path="/content/ditto_pytorch/aux_models/hubert_streaming_fix_kv.onnx",
            low_vram_gpu=False,
        )
        self.assertEqual(hubert_l4[0][0], "CUDAExecutionProvider")

    def test_make_ambient_silence_bounds(self) -> None:
        zeros = DittoStreamBackend._make_ambient_silence(1600, 0.0)
        self.assertEqual(zeros.shape, (1600,))
        self.assertTrue(np.all(zeros == 0.0))

        ambient = DittoStreamBackend._make_ambient_silence(3200, 0.001)
        self.assertEqual(ambient.shape, (3200,))
        rms = float(np.sqrt(np.mean(ambient * ambient)))
        self.assertGreater(rms, 0.0005)
        self.assertLess(rms, 0.002)
        self.assertLessEqual(float(np.max(np.abs(ambient))), 0.003 + 1e-6)

        clamped = DittoStreamBackend._make_ambient_silence(3200, 1.0)
        self.assertLessEqual(float(np.max(np.abs(clamped))), 0.015 + 1e-6)

    def test_ditto_expression_mapping_and_preview_rendering(self) -> None:
        # 1. Verify 8-dim softmax mapping aligns with official Ditto condition_handler order.
        smile_vec = DittoStreamBackend._build_emo_vector([3], 1.0)
        self.assertEqual(smile_vec.shape, (1, 8))
        self.assertEqual(int(np.argmax(smile_vec[0])), 3)

        surprised_vec = DittoStreamBackend._build_emo_vector([6], 1.0)
        self.assertEqual(int(np.argmax(surprised_vec[0])), 6)

        neutral_vec = DittoStreamBackend._build_emo_vector([4], 1.0)
        self.assertEqual(int(np.argmax(neutral_vec[0])), 4)

        half_smile = DittoStreamBackend._build_emo_vector([3], 0.5)
        self.assertAlmostEqual(float(half_smile[0, 3]), float(half_smile[0, 4]), places=5)

        class _FakeConditionHandler:
            def __init__(self) -> None:
                self.seq_frames = 80
                base_emo = DittoStreamBackend._softmax_emo([4]).reshape(1, 8)
                self.emo_lst = base_emo.copy()
                self.num_emo = 1
                self.emo_seq = np.repeat(base_emo, 80, axis=0)
                self.eye_open_lst = np.array([[0.85, 0.85]], dtype=np.float32)
                self.eye_open_seq = np.repeat(self.eye_open_lst, 80, axis=0)

        class _FakeMotionStitch:
            def __init__(self, ctrl: dict[str, Any]) -> None:
                self.overall_ctrl_info = ctrl

        class _ExprFakeStreamSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue: queue.Queue = queue.Queue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.chunk_counter = 0
                self.condition_handler = _FakeConditionHandler()
                self.overall_ctrl_info: dict[str, Any] = {"delta_pitch": 2}
                self.motion_stitch = _FakeMotionStitch(self.overall_ctrl_info)
                _ExprFakeStreamSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                pass

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.chunk_counter += 1
                if self.chunk_counter % 2 == 0:
                    for i in range(10):
                        self.warp_f3d_queue.put(f"expr_{self.chunk_counter}_{i}")
                    while not self.warp_f3d_queue.empty():
                        _ = self.warp_f3d_queue.get_nowait()
                        self.writer(np.full((64, 64, 3), 128, dtype=np.uint8), fmt="rgb")

            def close(self) -> None:
                pass

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 8
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend.lip_sync_lead_ms = 0
        backend.lip_sync_lead_frames = 0
        backend._sdk_cls = _ExprFakeStreamSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))
        wav_bytes = self._make_wav_bytes(duration_sec=0.28, sample_rate=16000)

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _ExprFakeStreamSDK.last_instance
            assert sdk is not None
            sdk.chunk_counter = 0

            # 2. Idle wink triggers Happy emo, low left eye_open, head roll/pitch (+ = tilt up),
            # emits 10 preview frames, then 4 blended transition frames back to fallback JPEG.
            state.voice_state = "listening"
            state.expression = "wink"
            state.expression_intensity = 1.0
            state.expression_until = time.monotonic() + 5.0
            preview_frames: list[bytes] = []
            idle_reset_count = 0

            async def _on_preview(jpeg_bytes: bytes) -> None:
                preview_frames.append(jpeg_bytes)

            async def _on_idle_reset() -> None:
                nonlocal idle_reset_count
                idle_reset_count += 1

            await backend.on_expression_change(
                state,
                lambda: False,
                _on_preview,
                on_idle_reset=_on_idle_reset,
            )
            self.assertEqual(len(preview_frames), 10)
            self.assertEqual(idle_reset_count, 1)
            self.assertTrue(all(frame[:2] == b"\xff\xd8" for frame in preview_frames))
            self.assertGreater(float(sdk.condition_handler.emo_seq[0, 3]), 0.9)
            self.assertAlmostEqual(float(sdk.condition_handler.eye_open_seq[0, 0]), 0.05, places=4)
            self.assertAlmostEqual(float(sdk.condition_handler.eye_open_seq[0, 1]), 0.85, places=4)
            self.assertAlmostEqual(float(sdk.motion_stitch.overall_ctrl_info["delta_roll"]), 5.0, places=4)
            self.assertAlmostEqual(float(sdk.motion_stitch.overall_ctrl_info["delta_pitch"]), 3.5, places=4)

            # 3. Switching back to neutral restores defaults and triggers idle_reset without redundant fallback JPEG.
            state.expression = "neutral"
            neutral_frames: list[bytes] = []
            neutral_reset_count = 0

            async def _on_neutral(jpeg_bytes: bytes) -> None:
                neutral_frames.append(jpeg_bytes)

            async def _on_neutral_reset() -> None:
                nonlocal neutral_reset_count
                neutral_reset_count += 1

            await backend.on_expression_change(
                state,
                lambda: False,
                _on_neutral,
                on_idle_reset=_on_neutral_reset,
            )
            self.assertEqual(len(neutral_frames), 0)
            self.assertEqual(neutral_reset_count, 1)
            self.assertGreater(float(sdk.condition_handler.emo_seq[0, 4]), 0.9)
            self.assertAlmostEqual(float(sdk.condition_handler.eye_open_seq[0, 0]), 0.85, places=4)
            self.assertEqual(sdk.motion_stitch.overall_ctrl_info, {"delta_pitch": 2})

            # 4. During speaking, on_expression_change updates emo/pose without preview bursts or idle_reset.
            state.voice_state = "speaking"
            state.expression = "shy"
            state.expression_intensity = 1.0
            state.expression_until = time.monotonic() + 5.0
            speaking_previews: list[bytes] = []
            speaking_reset_count = 0

            async def _on_speaking_preview(jpeg_bytes: bytes) -> None:
                speaking_previews.append(jpeg_bytes)

            async def _on_speaking_reset() -> None:
                nonlocal speaking_reset_count
                speaking_reset_count += 1

            await backend.on_expression_change(
                state,
                lambda: False,
                _on_speaking_preview,
                on_idle_reset=_on_speaking_reset,
            )
            self.assertEqual(speaking_previews, [])
            self.assertEqual(speaking_reset_count, 0)
            self.assertAlmostEqual(float(sdk.motion_stitch.overall_ctrl_info["delta_pitch"]), -1.5, places=4)

            state.expression = "surprised"
            await backend.on_expression_change(state, lambda: False, _on_speaking_preview)
            self.assertEqual(speaking_previews, [])
            self.assertAlmostEqual(float(sdk.motion_stitch.overall_ctrl_info["delta_pitch"]), 5.0, places=4)
            self.assertGreater(float(sdk.condition_handler.emo_seq[0, 6]), 0.9)

            state.expression = "smile"
            await backend.on_expression_change(state, lambda: False, _on_speaking_preview)
            self.assertEqual(speaking_previews, [])
            self.assertGreater(float(sdk.condition_handler.emo_seq[0, 3]), 0.9)
            self.assertAlmostEqual(float(sdk.motion_stitch.overall_ctrl_info["delta_roll"]), 3.0, places=4)

            # 5. Once expression expires, render_clip restores defaults automatically.
            state.expression_until = time.monotonic() - 1.0
            clip_frames: list[bytes] = []

            async def _on_clip_frame(idx: int, fps: float, jpeg_bytes: bytes) -> None:
                clip_frames.append(jpeg_bytes)

            await backend.render_clip(
                state=state,
                clip_id="clip_after_expr_expiry",
                audio_bytes=wav_bytes,
                audio_format="wav",
                is_cancelled=lambda: False,
                on_frame=_on_clip_frame,
            )
            self.assertEqual(len(clip_frames), 6)
            self.assertGreater(float(sdk.condition_handler.emo_seq[0, 4]), 0.9)
            self.assertEqual(sdk.motion_stitch.overall_ctrl_info, {"delta_pitch": 2})

        with tempfile.TemporaryDirectory() as tmpdir:
            with (
                mock.patch.dict(os.environ, {"TMPDIR": tmpdir}),
                mock.patch.object(DittoStreamBackend, "EXPRESSION_PREVIEW_HOLD_SECONDS", 0.01),
                mock.patch.object(DittoStreamBackend, "EXPRESSION_PREVIEW_QUIET_TIMEOUT", 0.05),
            ):
                asyncio.run(_exercise())

    def test_ditto_render_clip_finishes_on_quiet_timeout_when_short_frames(self) -> None:
        class _ShortClipFakeSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue: queue.Queue = queue.Queue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.chunk_counter = 0
                _ShortClipFakeSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                pass

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.chunk_counter += 1
                # Only emit 4 frames total instead of expected_total_sink_frames (~8 frames).
                if self.chunk_counter == 2:
                    for _ in range(4):
                        self.writer(np.full((64, 64, 3), 100, dtype=np.uint8), fmt="rgb")

            def close(self) -> None:
                pass

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 5
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend.lip_sync_lead_ms = 0
        backend.lip_sync_lead_frames = 0
        backend._sdk_cls = _ShortClipFakeSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))
        wav_bytes = self._make_wav_bytes(duration_sec=0.4, sample_rate=16000)

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _ShortClipFakeSDK.last_instance
            assert sdk is not None
            sdk.chunk_counter = 0
            emitted: list[bytes] = []

            async def _on_frame(idx: int, fps: float, jpeg_bytes: bytes) -> None:
                emitted.append(jpeg_bytes)

            t0 = time.monotonic()
            total, _ = await backend.render_clip(
                state=state,
                clip_id="clip_short_quiet_exit",
                audio_bytes=wav_bytes,
                audio_format="wav",
                is_cancelled=lambda: False,
                on_frame=_on_frame,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(total, 4)
            self.assertEqual(len(emitted), 4)
            self.assertLess(elapsed, 2.0)

        with tempfile.TemporaryDirectory() as tmpdir:
            with (
                mock.patch.dict(os.environ, {"TMPDIR": tmpdir}),
                mock.patch.object(DittoStreamBackend, "CLIP_RENDER_QUIET_TIMEOUT", 0.08),
            ):
                asyncio.run(_exercise())

    def test_ditto_expression_rapid_retrigger_does_not_drop_and_finishes_quietly(self) -> None:
        class _FakeConditionHandler:
            def __init__(self) -> None:
                self.seq_frames = 80
                base_emo = DittoStreamBackend._softmax_emo([4]).reshape(1, 8)
                self.emo_lst = base_emo.copy()
                self.num_emo = 1
                self.emo_seq = np.repeat(base_emo, 80, axis=0)
                self.eye_open_lst = np.array([[0.85, 0.85]], dtype=np.float32)
                self.eye_open_seq = np.repeat(self.eye_open_lst, 80, axis=0)

        class _FakeMotionStitch:
            def __init__(self, ctrl: dict[str, Any]) -> None:
                self.overall_ctrl_info = ctrl

        class _PartialOutputFakeSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue: queue.Queue = queue.Queue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.chunk_counter = 0
                self.condition_handler = _FakeConditionHandler()
                self.overall_ctrl_info: dict[str, Any] = {}
                self.motion_stitch = _FakeMotionStitch(self.overall_ctrl_info)
                _PartialOutputFakeSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                pass

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.chunk_counter += 1
                # Simulate fewer frames emitted than expected_total_sink_frames (6 frames instead of 10).
                if self.chunk_counter % 2 == 0 and self.chunk_counter <= 2:
                    for _ in range(6):
                        self.writer(np.full((64, 64, 3), 120, dtype=np.uint8), fmt="rgb")

            def close(self) -> None:
                pass

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 5
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend.lip_sync_lead_ms = 0
        backend.lip_sync_lead_frames = 0
        backend._sdk_cls = _PartialOutputFakeSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _PartialOutputFakeSDK.last_instance
            assert sdk is not None
            sdk.chunk_counter = 0
            clip_lock: asyncio.Lock = getattr(state, "_ditto_clip_lock")

            state.voice_state = "listening"
            state.expression = "smile"
            state.expression_intensity = 1.0
            state.expression_until = time.monotonic() + 5.0

            # Occupy clip_lock briefly so rapid retrigger must wait instead of silently dropping.
            await clip_lock.acquire()

            async def _release_lock_soon() -> None:
                await asyncio.sleep(0.05)
                clip_lock.release()

            release_task = asyncio.create_task(_release_lock_soon())
            retrigger_frames: list[bytes] = []
            retrigger_resets = 0

            async def _on_frame(frame: bytes) -> None:
                retrigger_frames.append(frame)

            async def _on_reset() -> None:
                nonlocal retrigger_resets
                retrigger_resets += 1

            t_start = time.monotonic()
            await backend.on_expression_change(
                state,
                lambda: False,
                _on_frame,
                on_idle_reset=_on_reset,
            )
            elapsed = time.monotonic() - t_start
            await release_task

            self.assertEqual(len(retrigger_frames), 6)
            self.assertEqual(retrigger_resets, 1)
            self.assertLess(elapsed, 2.0)

        with tempfile.TemporaryDirectory() as tmpdir:
            with (
                mock.patch.dict(os.environ, {"TMPDIR": tmpdir}),
                mock.patch.object(DittoStreamBackend, "EXPRESSION_PREVIEW_HOLD_SECONDS", 0.01),
                mock.patch.object(DittoStreamBackend, "EXPRESSION_PREVIEW_QUIET_TIMEOUT", 0.05),
            ):
                asyncio.run(_exercise())

    def test_ditto_render_clip_finishes_on_quiet_timeout_when_short_frames(self) -> None:
        class _ShortClipFakeSDK:
            last_instance = None

            def __init__(self, cfg_pkl: str, data_root: str) -> None:
                self.audio2motion_queue: queue.Queue = queue.Queue()
                self.motion_stitch_queue: queue.Queue = queue.Queue()
                self.warp_f3d_queue: queue.Queue = queue.Queue()
                self.decode_f3d_queue: queue.Queue = queue.Queue()
                self.worker_exception = None
                self.chunk_counter = 0
                _ShortClipFakeSDK.last_instance = self

            def setup(self, source_path: str, output_path: str, **kwargs) -> None:
                pass

            def run_chunk(self, audio_chunk: np.ndarray, chunksize: tuple[int, int, int] = (3, 5, 2)) -> None:
                self.chunk_counter += 1
                # Only emit 4 frames total instead of expected_total_sink_frames (~8 frames).
                if self.chunk_counter == 2:
                    for _ in range(4):
                        self.writer(np.full((64, 64, 3), 100, dtype=np.uint8), fmt="rgb")

            def close(self) -> None:
                pass

        backend = DittoStreamBackend.__new__(DittoStreamBackend)
        backend.ditto_repo = Path(".")
        backend.cfg_pkl = Path("cfg.pkl")
        backend.data_root = Path("data")
        backend.default_source = None
        backend.sampling_timesteps = 5
        backend.overlap_v2 = 70
        backend.render_stride = 2
        backend.jpeg_max_size = 448
        backend.jpeg_quality = 68
        backend.lip_sync_lead_ms = 0
        backend.lip_sync_lead_frames = 0
        backend._sdk_cls = _ShortClipFakeSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))
        wav_bytes = self._make_wav_bytes(duration_sec=0.4, sample_rate=16000)

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _ShortClipFakeSDK.last_instance
            assert sdk is not None
            sdk.chunk_counter = 0
            emitted: list[bytes] = []

            async def _on_frame(idx: int, fps: float, jpeg_bytes: bytes) -> None:
                emitted.append(jpeg_bytes)

            t0 = time.monotonic()
            total, _ = await backend.render_clip(
                state=state,
                clip_id="clip_short_quiet_exit",
                audio_bytes=wav_bytes,
                audio_format="wav",
                is_cancelled=lambda: False,
                on_frame=_on_frame,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(total, 4)
            self.assertEqual(len(emitted), 4)
            self.assertLess(elapsed, 2.0)

        with tempfile.TemporaryDirectory() as tmpdir:
            with (
                mock.patch.dict(os.environ, {"TMPDIR": tmpdir}),
                mock.patch.object(DittoStreamBackend, "CLIP_RENDER_QUIET_TIMEOUT", 0.08),
            ):
                asyncio.run(_exercise())


if __name__ == "__main__":
    unittest.main()
