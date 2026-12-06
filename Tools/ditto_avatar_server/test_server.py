# SPDX-License-Identifier: MIT

import asyncio
import base64
import io
import json
import os
import queue
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from fastapi.testclient import TestClient
from PIL import Image
from starlette.websockets import WebSocketDisconnect

from server import (
    DittoStreamBackend,
    MockAvatarBackend,
    SessionState,
    _StrideQueueProxy,
    create_app,
    effective_render_interval,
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
        backend.sampling_timesteps = 4
        backend.overlap_v2 = 65
        backend.render_stride = 2
        backend.jpeg_max_size = 512
        backend.jpeg_quality = 72
        backend._sdk_cls = _FakeStreamSDK

        state = SessionState(portrait_image=Image.new("RGB", (64, 64), (100, 120, 140)))

        async def _exercise() -> None:
            await backend.prepare_session(state)
            sdk = _FakeStreamSDK.last_instance
            self.assertIsNotNone(sdk)
            assert sdk is not None
            self.assertTrue(sdk.setup_kwargs.get("online_mode"))
            self.assertEqual(sdk.setup_kwargs.get("overlap_v2"), 65)
            self.assertEqual(sdk.setup_kwargs.get("sampling_timesteps"), 4)
            self.assertEqual(sdk.run_chunks, [(6480, (3, 5, 2))] * 6)

            # 1. Without new rendered frames: 1st call yields initial fallback, 2nd yields empty bytes.
            first_fallback = await backend.render_next_frame(state, None)
            self.assertEqual(first_fallback[:2], b"\xff\xd8")
            second_idle = await backend.render_next_frame(state, None)
            self.assertEqual(second_idle, b"")

            # 2. ingest_pcm with 6480 sine PCM16 samples triggers 1 more run_chunk call.
            t = np.arange(6480, dtype=np.float32) / 16000.0
            pcm = (np.sin(2.0 * np.pi * 440.0 * t) * 16000.0).astype(np.int16).tobytes()
            await backend.ingest_pcm(state, pcm)
            self.assertEqual(len(sdk.run_chunks), 7)
            self.assertEqual(sdk.run_chunks[-1], (6480, (3, 5, 2)))

            # 3. _StrideQueueProxy keeps every Nth frame and preserves None sentinel.
            raw_q: queue.Queue = queue.Queue()
            stride_q = _StrideQueueProxy(raw_q, stride=2)
            for idx in range(6):
                stride_q.put(f"item_{idx}")
            stride_q.put(None)
            self.assertEqual(stride_q.skipped_count, 3)
            self.assertEqual(raw_q.qsize(), 4)
            self.assertEqual([raw_q.get_nowait() for _ in range(4)], ["item_0", "item_2", "item_4", None])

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


if __name__ == "__main__":
    unittest.main()
