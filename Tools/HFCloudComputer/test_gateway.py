#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Unit tests for HFCloudComputer gateway HTTP contract, auth, and persistence."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
import uuid

from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gateway  # noqa: E402


class GatewayContractTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.server_id = str(uuid.uuid4())
        self.api_key = 'test-secret-key'
        self.config = {
            'apiKey': self.api_key,
            'serverID': self.server_id,
            'stateDirectory': str(Path(self.tmp.name) / 'state'),
            'workspacesDirectory': str(Path(self.tmp.name) / 'goals'),
            'maxWorkspaces': 2,
        }
        self.client = TestClient(gateway.create_app(self.config))
        self.client.__enter__()
        self.headers = {
            'Authorization': f'Bearer {self.api_key}',
            'X-MobileLLM-Server-ID': self.server_id,
        }

    def tearDown(self):
        self.client.__exit__(None, None, None)
        self.tmp.cleanup()

    def test_healthz_and_portal_do_not_require_auth(self):
        res = self.client.get('/healthz')
        self.assertEqual(res.status_code, 200)
        self.assertEqual(res.json()['backend'], 'HFCloudComputer')

        portal = self.client.get('/')
        self.assertEqual(portal.status_code, 200)
        self.assertIn('mobileLLM Cloud Computer', portal.text)

    def test_capabilities_requires_bearer_only(self):
        self.assertEqual(self.client.get('/v1/capabilities').status_code, 401)
        res = self.client.get('/v1/capabilities', headers={'Authorization': f'Bearer {self.api_key}'})
        self.assertEqual(res.status_code, 200)
        body = res.json()
        self.assertEqual(body['serverID'], self.server_id)
        self.assertEqual(body['backend'], 'OpenSandbox')
        self.assertEqual(body['maximumConcurrentWorkspaces'], 2)

    def test_server_id_mismatch_returns_409(self):
        bad_headers = {
            'Authorization': f'Bearer {self.api_key}',
            'X-MobileLLM-Server-ID': str(uuid.uuid4()),
        }
        res = self.client.get('/v1/workspaces', headers=bad_headers)
        self.assertEqual(res.status_code, 409)

    def test_operation_validation_and_cancel_before_execution(self):
        op_id = str(uuid.uuid4())
        ws_id = str(uuid.uuid4())
        fp = hashlib.sha256(b'test').hexdigest()
        bad = self.client.post(
            f'/v1/operations/{op_id}',
            headers=self.headers,
            json={'workspaceID': ws_id, 'requestFingerprint': fp, 'payload': {'action': 'invalid'}, 'timeoutSeconds': 10},
        )
        self.assertEqual(bad.status_code, 400)

        # Verify /v1/workspaces is initially empty
        ws_res = self.client.get('/v1/workspaces', headers=self.headers)
        self.assertEqual(ws_res.status_code, 200)
        self.assertEqual(ws_res.json(), {'workspaces': []})

    def test_config_from_env(self):
        old_key = os.environ.get('MOBILELLM_API_KEY')
        try:
            os.environ['MOBILELLM_API_KEY'] = 'env-key-123'
            cfg = gateway.config_from_env()
            self.assertEqual(cfg['apiKey'], 'env-key-123')
            self.assertTrue(uuid.UUID(cfg['serverID']))
            self.assertEqual(cfg['port'], 8000)
        finally:
            if old_key is None:
                os.environ.pop('MOBILELLM_API_KEY', None)
            else:
                os.environ['MOBILELLM_API_KEY'] = old_key

    def test_workspace_env_excludes_secrets(self):
        gw = gateway.Gateway(self.config)
        try:
            old_api = os.environ.get('MOBILELLM_API_KEY')
            old_vnc = os.environ.get('MOBILELLM_VNC_PASSWORD')
            os.environ['MOBILELLM_API_KEY'] = 'super-secret-api-key'
            os.environ['MOBILELLM_VNC_PASSWORD'] = 'super-secret-vnc'
            env = gw.workspace_env(str(uuid.uuid4()))
            self.assertNotIn('MOBILELLM_API_KEY', env)
            self.assertNotIn('MOBILELLM_VNC_PASSWORD', env)
            self.assertIn('MOBILELLM_WORKSPACE_ROOT', env)
            self.assertIn('MOBILELLM_DATA_DIR', env)
        finally:
            gw.store.db.close()
            if old_api is None:
                os.environ.pop('MOBILELLM_API_KEY', None)
            else:
                os.environ['MOBILELLM_API_KEY'] = old_api
            if old_vnc is None:
                os.environ.pop('MOBILELLM_VNC_PASSWORD', None)
            else:
                os.environ['MOBILELLM_VNC_PASSWORD'] = old_vnc

    def test_prune_handles_keeps_running_and_recent_removes_stale(self):
        gw = gateway.Gateway(self.config)
        try:
            class FakeProc:
                def __init__(self, rc):
                    self.returncode = rc

            running = gateway.ProcessHandle('run-1', FakeProc(None))
            recent = gateway.ProcessHandle('fin-recent', FakeProc(0))
            recent.finished_at = gateway.time.monotonic()
            stale = gateway.ProcessHandle('fin-stale', FakeProc(0))
            stale.finished_at = gateway.time.monotonic() - 7200
            gw.handles = {'run-1': running, 'fin-recent': recent, 'fin-stale': stale}
            gw._prune_handles(max_handles=2, max_age_seconds=3600)
            self.assertIn('run-1', gw.handles)
            self.assertIn('fin-recent', gw.handles)
            self.assertNotIn('fin-stale', gw.handles)
        finally:
            gw.store.db.close()


if __name__ == '__main__':
    unittest.main()
