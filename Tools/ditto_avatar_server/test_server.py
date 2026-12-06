# SPDX-License-Identifier: MIT

import base64
import io
import json
import unittest

import numpy as np
from fastapi.testclient import TestClient
from PIL import Image
from starlette.websockets import WebSocketDisconnect

from server import MockAvatarBackend, SessionState, create_app, effective_render_interval, verify_bearer_token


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


if __name__ == "__main__":
    unittest.main()
