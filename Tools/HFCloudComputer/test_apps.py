#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""End-to-end tests for /v1/apps/* App Space lifecycle."""
import os
from pathlib import Path
import sys
import tempfile
import unittest
import urllib.request
import uuid

from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gateway  # noqa: E402


SERVER_SCRIPT = """import http.server, os, pathlib
port = int(os.environ['PORT'])
data_dir = pathlib.Path(os.environ['MOBILELLM_DATA_DIR'])
data_dir.mkdir(parents=True, exist_ok=True)
(data_dir / 'state.json').write_text('{"saved":true}', encoding='utf-8')
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
http.server.ThreadingHTTPServer(('127.0.0.1', port), Handler).serve_forever()
"""


class AppSpaceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.server_id = str(uuid.uuid4())
        self.api_key = 'app-space-secret'
        self.config = {
            'apiKey': self.api_key,
            'serverID': self.server_id,
            'stateDirectory': str(self.root / 'state'),
            'workspacesDirectory': str(self.root / 'goals'),
            'appsStorageDirectory': str(self.root / 'bucket' / 'apps'),
            'appsRuntimeDirectory': str(self.root / 'runtime' / 'apps'),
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

    def test_apps_require_auth_and_server_id(self):
        self.assertEqual(self.client.get('/v1/apps').status_code, 401)
        bad = {'Authorization': f'Bearer {self.api_key}', 'X-MobileLLM-Server-ID': str(uuid.uuid4())}
        self.assertEqual(self.client.get('/v1/apps', headers=bad).status_code, 409)

    def test_import_from_workspace_excludes_caches_and_runs_full_lifecycle(self):
        ws_id = str(uuid.uuid4())
        ws_project = self.root / 'goals' / ws_id / 'project'
        (ws_project / 'node_modules' / 'pkg').mkdir(parents=True)
        (ws_project / 'node_modules' / 'pkg' / 'index.js').write_text('ignored', encoding='utf-8')
        (ws_project / '.git').mkdir(parents=True)
        (ws_project / '.git' / 'HEAD').write_text('ref: refs/heads/main', encoding='utf-8')
        (ws_project / 'index.html').write_text('<h1>Hello App Space</h1>', encoding='utf-8')
        (ws_project / 'server.py').write_text(SERVER_SCRIPT, encoding='utf-8')

        start_cmd = f'"{sys.executable}" server.py'
        imported = self.client.post(
            '/v1/apps/import',
            headers=self.headers,
            json={
                'appID': 'demo-web',
                'name': 'Demo Web',
                'description': 'Test persisted web app',
                'workspaceID': ws_id,
                'startCommand': start_cmd,
            },
        )
        self.assertEqual(imported.status_code, 200, imported.text)
        app_info = imported.json()
        self.assertEqual(app_info['appID'], 'demo-web')
        self.assertEqual(app_info['fileCount'], 2)
        self.assertFalse(app_info['running'])

        storage_project = self.root / 'bucket' / 'apps' / 'demo-web' / 'project'
        self.assertTrue((storage_project / 'index.html').is_file())
        self.assertFalse((storage_project / 'node_modules').exists())
        self.assertFalse((storage_project / '.git').exists())

        listed = self.client.get('/v1/apps', headers=self.headers)
        self.assertEqual(listed.status_code, 200)
        self.assertEqual(len(listed.json()['apps']), 1)

        launched = self.client.post('/v1/apps/demo-web/launch', headers=self.headers)
        self.assertEqual(launched.status_code, 200, launched.text)
        launched_info = launched.json()
        self.assertTrue(launched_info['running'])
        port = launched_info['port']
        self.assertTrue(10000 <= port <= 19999)
        self.assertEqual(launched_info['previewPath'], f'/preview/{port}/')

        with urllib.request.urlopen(f'http://127.0.0.1:{port}/index.html', timeout=3) as resp:
            self.assertEqual(resp.status, 200)
            self.assertIn(b'Hello App Space', resp.read())

        # Second launch reuses running instance and same port
        relaunched = self.client.post('/v1/apps/demo-web/launch', headers=self.headers)
        self.assertEqual(relaunched.status_code, 200)
        self.assertEqual(relaunched.json()['port'], port)

        synced = self.client.post('/v1/apps/demo-web/sync', headers=self.headers)
        self.assertEqual(synced.status_code, 200)
        self.assertTrue(synced.json()['synced'])
        persisted_state = self.root / 'bucket' / 'apps' / 'demo-web' / 'data' / 'state.json'
        self.assertEqual(persisted_state.read_text(encoding='utf-8'), '{"saved":true}')

        stopped = self.client.post('/v1/apps/demo-web/stop', headers=self.headers)
        self.assertEqual(stopped.status_code, 200)
        self.assertFalse(stopped.json()['running'])
        self.assertIsNone(stopped.json()['port'])

        deleted = self.client.delete('/v1/apps/demo-web', headers=self.headers)
        self.assertEqual(deleted.status_code, 200)
        self.assertTrue(deleted.json()['deleted'])
        self.assertFalse((self.root / 'bucket' / 'apps' / 'demo-web').exists())
        self.assertFalse((self.root / 'runtime' / 'apps' / 'demo-web').exists())

    def test_concurrent_running_apps_limit_enforced(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            server_id = str(uuid.uuid4())
            cfg = {
                'apiKey': self.api_key,
                'serverID': server_id,
                'stateDirectory': str(root / 'state'),
                'workspacesDirectory': str(root / 'goals'),
                'appsStorageDirectory': str(root / 'bucket' / 'apps'),
                'appsRuntimeDirectory': str(root / 'runtime' / 'apps'),
                'maxRunningApps': 1,
            }
            hdrs = {'Authorization': f'Bearer {self.api_key}', 'X-MobileLLM-Server-ID': server_id}
            start_cmd = f'"{sys.executable}" server.py'
            with TestClient(gateway.create_app(cfg)) as client:
                for aid in ('app-one', 'app-two'):
                    res = client.post(
                        '/v1/apps/import',
                        headers=hdrs,
                        json={
                            'appID': aid,
                            'name': aid,
                            'startCommand': start_cmd,
                            'files': [{'path': 'server.py', 'content': SERVER_SCRIPT}],
                        },
                    )
                    self.assertEqual(res.status_code, 200, res.text)

                self.assertEqual(client.post('/v1/apps/app-one/launch', headers=hdrs).status_code, 200)
                blocked = client.post('/v1/apps/app-two/launch', headers=hdrs)
                self.assertEqual(blocked.status_code, 429)

                self.assertEqual(client.post('/v1/apps/app-one/stop', headers=hdrs).status_code, 200)
                self.assertEqual(client.post('/v1/apps/app-two/launch', headers=hdrs).status_code, 200)


if __name__ == '__main__':
    unittest.main()
