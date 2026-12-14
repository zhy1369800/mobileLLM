#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Single-container, authenticated mobileLLM gateway for Hugging Face Spaces.

Implements the same /v1/* HTTP contract as OpenSandboxGateway without requiring
Docker-in-Docker, isolating each goal workspace under its own directory and
process group inside the container.
"""
import argparse
import asyncio
import base64
from contextlib import asynccontextmanager
import hashlib
import hmac
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import sqlite3
import sys
import time
import uuid

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse
import uvicorn

from apps_manager import AppSpaceManager

TERMINAL = {'completed', 'failed', 'cancelled', 'uncertain'}
ACTIONS = {'write', 'read', 'list', 'exec', 'start', 'process', 'stop', 'browser', 'download', 'export'}
GUEST_SCRIPT = Path(__file__).resolve().with_name('guest.py')


class ConfirmedOperationFailure(Exception):
    def __init__(self, message, output=None):
        super().__init__(message)
        self.output = output


def identity(value):
    try:
        return str(uuid.UUID(value))
    except (ValueError, TypeError, AttributeError):
        raise HTTPException(400, 'Invalid operation or workspace identity')


def now_ms():
    return int(time.time() * 1000)


class Store:
    def __init__(self, path):
        self.db = sqlite3.connect(path, isolation_level=None, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000;
          CREATE TABLE IF NOT EXISTS workspaces(id TEXT PRIMARY KEY, sandbox TEXT, state TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY, workspace TEXT NOT NULL,
            fingerprint TEXT NOT NULL, request TEXT NOT NULL, state TEXT NOT NULL, version INTEGER NOT NULL,
            accepted INTEGER NOT NULL, started INTEGER, finished INTEGER, command TEXT, output TEXT, error TEXT);
          CREATE TABLE IF NOT EXISTS processes(id TEXT PRIMARY KEY, workspace TEXT NOT NULL, command TEXT NOT NULL, port INTEGER);
          CREATE TABLE IF NOT EXISTS cancellations(id TEXT PRIMARY KEY, operation TEXT NOT NULL,
            expected INTEGER NOT NULL, response TEXT NOT NULL);
        ''')

    def operation(self, operation):
        value = self.db.execute('SELECT * FROM operations WHERE id=?', (operation,)).fetchone()
        if value is None:
            raise HTTPException(404, 'Unknown operation')
        return dict(value)

    def accept(self, operation, body):
        encoded = json.dumps(body, sort_keys=True, ensure_ascii=False, separators=(',', ':'))
        fingerprint = hashlib.sha256(encoded.encode()).hexdigest()
        with self.db:
            old = self.db.execute('SELECT fingerprint FROM operations WHERE id=?', (operation,)).fetchone()
            if old:
                if old['fingerprint'] != fingerprint:
                    raise HTTPException(409, 'Operation identity was already bound to a different request')
                return False
            self.db.execute(
                'INSERT INTO operations(id,workspace,fingerprint,request,state,version,accepted) VALUES(?,?,?,?,?,1,?)',
                (operation, body['workspaceID'], fingerprint, encoded, 'accepted', now_ms()),
            )
        return True

    def transition(self, operation, state, **fields):
        allowed = {'started', 'finished', 'command', 'output', 'error'}
        if not set(fields).issubset(allowed):
            raise ValueError('Invalid stored operation field')
        assignments = ','.join(['state=?', 'version=version+1'] + [key + '=?' for key in fields])
        self.db.execute('UPDATE operations SET ' + assignments + ' WHERE id=?', [state, *fields.values(), operation])

    def public(self, operation):
        row = self.operation(operation)
        return {
            'operationID': row['id'],
            'workspaceID': row['workspace'],
            'state': row['state'],
            'version': row['version'],
            'acceptedAtMS': row['accepted'],
            'startedAtMS': row['started'],
            'finishedAtMS': row['finished'],
            'error': row['error'],
            'submitted': row['command'] is not None,
            'output': json.loads(row['output']) if row['output'] else None,
        }


class ProcessHandle:
    def __init__(self, command_id, proc, log_path=None):
        self.command_id = command_id
        self.proc = proc
        self.log_path = log_path
        self.exit_code = None
        self.error = None
        self.finished_at = None
        self.done_event = asyncio.Event()
        self._waiter = None

    @property
    def running(self):
        return self.proc.returncode is None

    async def monitor(self):
        try:
            self.exit_code = await self.proc.wait()
        except Exception as exc:
            self.error = str(exc)
        finally:
            self.finished_at = time.monotonic()
            self.done_event.set()


class Gateway:
    def __init__(self, config):
        self.config = config
        self.state_dir = Path(config['stateDirectory']).resolve()
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.workspaces_dir = Path(config.get('workspacesDirectory', '/workspace/goals')).resolve()
        self.workspaces_dir.mkdir(parents=True, exist_ok=True, mode=0o755)
        self.max_workspaces = int(config.get('maxWorkspaces', 4))
        self.store = Store(self.state_dir / 'gateway.sqlite')
        self.handles = {}
        self.locks = {}
        self.tasks = {}
        self.closing = False

    def authenticate(self, authorization, server_id, discovery=False):
        if not authorization or not hmac.compare_digest(authorization, 'Bearer ' + self.config['apiKey']):
            raise HTTPException(401, 'Authentication required')
        if not discovery and server_id != self.config['serverID']:
            raise HTTPException(409, 'Execution environment identity changed; reconnect explicitly')

    def workspace_paths(self, workspace):
        root = self.workspaces_dir / workspace
        return root / 'project', root / 'data'

    def workspace_env(self, workspace):
        project_dir, data_dir = self.workspace_paths(workspace)
        allowlist = (
            'PATH', 'HOME', 'USER', 'LANG', 'LC_ALL', 'TERM', 'DISPLAY',
            'MOBILELLM_BROWSER_HEADLESS', 'PLAYWRIGHT_BROWSERS_PATH',
        )
        env = {key: os.environ[key] for key in allowlist if key in os.environ}
        env['MOBILELLM_WORKSPACE_ROOT'] = str(project_dir)
        env['MOBILELLM_DATA_DIR'] = str(data_dir)
        env['NPM_CONFIG_CACHE'] = str(data_dir / 'npm-cache')
        env['NPM_CONFIG_AUDIT'] = 'false'
        env['NPM_CONFIG_FUND'] = 'false'
        return env

    async def ensure_workspace(self, workspace):
        row = self.store.db.execute('SELECT * FROM workspaces WHERE id=?', (workspace,)).fetchone()
        if row and row['state'] == 'destroyed':
            raise RuntimeError('Workspace was destroyed')
        project_dir, data_dir = self.workspace_paths(workspace)
        if row and row['state'] == 'running':
            project_dir.mkdir(parents=True, exist_ok=True)
            data_dir.mkdir(parents=True, exist_ok=True)
            return project_dir, data_dir
        active = self.store.db.execute(
            "SELECT count(*) FROM workspaces WHERE state IN ('creating','running')"
        ).fetchone()[0]
        if active >= self.max_workspaces:
            raise RuntimeError(
                f'The {self.max_workspaces}-workspace resource limit is reached; close a workspace before creating another'
            )
        project_dir.mkdir(parents=True, exist_ok=True)
        data_dir.mkdir(parents=True, exist_ok=True)
        self.store.db.execute('INSERT OR REPLACE INTO workspaces VALUES(?,?,?)', (workspace, workspace, 'running'))
        return project_dir, data_dir

    async def spawn_process(self, argv, cwd, env, log_file=None):
        command_id = uuid.uuid4().hex
        kwargs = {
            'cwd': str(cwd),
            'env': env,
            'stdout': log_file if log_file is not None else asyncio.subprocess.DEVNULL,
            'stderr': asyncio.subprocess.STDOUT if log_file is not None else asyncio.subprocess.DEVNULL,
        }
        if os.name == 'posix':
            kwargs['start_new_session'] = True
        proc = await asyncio.create_subprocess_exec(*argv, **kwargs)
        handle = ProcessHandle(command_id, proc)
        handle._waiter = asyncio.create_task(handle.monitor())
        self.handles[command_id] = handle
        self._prune_handles()
        return handle

    def _prune_handles(self, max_handles=200, max_age_seconds=3600):
        if len(self.handles) <= max_handles:
            return
        cutoff = time.monotonic() - max_age_seconds
        stale = [
            cid for cid, h in self.handles.items()
            if not h.running and h.finished_at is not None and h.finished_at < cutoff
        ]
        for cid in stale:
            self.handles.pop(cid, None)

    async def run_guest_sync(self, workspace, payload, timeout=20):
        project_dir, _ = self.workspace_paths(workspace)
        encoded = base64.b64encode(json.dumps(payload, ensure_ascii=False).encode()).decode()
        env = self.workspace_env(workspace)
        proc = await asyncio.create_subprocess_exec(
            sys.executable, str(GUEST_SCRIPT), encoded,
            cwd=str(project_dir),
            env=env,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()
            raise RuntimeError('Guest helper timed out')
        text = stdout.decode('utf-8', errors='replace').strip()
        if not text:
            text = stderr.decode('utf-8', errors='replace').strip()
        return proc.returncode, text

    def get_status(self, command_id):
        handle = self.handles.get(command_id)
        if handle is None:
            return {'running': False, 'exitCode': None, 'error': 'Process handle not active (container restarted)'}
        return {'running': handle.running, 'exitCode': handle.exit_code, 'error': handle.error}

    async def interrupt_running(self, command_id):
        handle = self.handles.get(command_id)
        if handle is None or not handle.running:
            return self.get_status(command_id)
        try:
            if os.name == 'posix':
                os.killpg(handle.proc.pid, signal.SIGTERM)
            else:
                handle.proc.terminate()
        except ProcessLookupError:
            pass
        try:
            await asyncio.wait_for(handle.done_event.wait(), timeout=2.0)
        except asyncio.TimeoutError:
            try:
                if os.name == 'posix':
                    os.killpg(handle.proc.pid, signal.SIGKILL)
                else:
                    handle.proc.kill()
            except ProcessLookupError:
                pass
            try:
                await asyncio.wait_for(handle.done_event.wait(), timeout=2.0)
            except asyncio.TimeoutError:
                raise RuntimeError('The process has not confirmed its exit')
        return self.get_status(command_id)

    def schedule(self, operation):
        if operation not in self.tasks:
            task = asyncio.create_task(self.execute(operation))
            self.tasks[operation] = task
            task.add_done_callback(lambda _: self.tasks.pop(operation, None))

    async def recover(self):
        for row in self.store.db.execute(
            'SELECT id,state,command FROM operations WHERE state NOT IN (?,?,?,?)', tuple(TERMINAL)
        ).fetchall():
            if row['state'] in {'starting', 'running', 'cancelling'} and row['command']:
                self.store.transition(
                    row['id'],
                    'uncertain',
                    finished=now_ms(),
                    error='The gateway restarted during command execution. Execution was not repeated.',
                )
            else:
                self.schedule(row['id'])

    async def execute(self, operation):
        row = self.store.operation(operation)
        lock = self.locks.setdefault(row['workspace'], asyncio.Lock())
        async with lock:
            row = self.store.operation(operation)
            if row['state'] in TERMINAL:
                return
            body = json.loads(row['request'])
            payload = body['payload']
            try:
                project_dir, _ = await self.ensure_workspace(row['workspace'])
                row = self.store.operation(operation)
                if row['state'] in TERMINAL:
                    return

                if payload['action'] in {'process', 'stop'}:
                    process = self.store.db.execute(
                        'SELECT * FROM processes WHERE id=? AND workspace=?',
                        (identity(payload['processID']), row['workspace']),
                    ).fetchone()
                    if process is None:
                        raise ValueError('Unknown process in this workspace')
                    if payload['action'] == 'stop':
                        self.store.transition(operation, 'starting', started=now_ms(), command=process['command'])
                        await self.interrupt_running(process['command'])
                    status = self.get_status(process['command'])
                    self.store.transition(
                        operation,
                        'completed',
                        started=now_ms(),
                        finished=now_ms(),
                        output=json.dumps({
                            'processID': process['id'],
                            'running': status['running'],
                            'exitCode': status['exitCode'],
                            'error': status['error'],
                        }),
                    )
                    return

                if payload['action'] == 'browser':
                    processes = self.store.db.execute(
                        'SELECT command FROM processes WHERE workspace=? AND port=? ORDER BY rowid DESC',
                        (row['workspace'], payload.get('port')),
                    ).fetchall()
                    live = any(self.get_status(p['command'])['running'] is True for p in processes)
                    if not live:
                        raise ConfirmedOperationFailure('Start an application on the selected port before inspecting it')

                command = row['command']
                if not command:
                    self.store.transition(operation, 'starting', started=now_ms())
                    env = self.workspace_env(row['workspace'])
                    if payload['action'] == 'start':
                        text = payload['command']
                        port = payload.get('port')
                        if not isinstance(port, int) or not 1024 <= port <= 32767:
                            raise ValueError('Application ports must be between 1024 and 32767')
                        if not isinstance(text, str) or not text.strip() or len(text.encode()) > 131072:
                            raise ValueError('Invalid command')
                        for existing in self.store.db.execute(
                            'SELECT * FROM processes WHERE workspace=? AND port=?',
                            (row['workspace'], port),
                        ).fetchall():
                            if self.get_status(existing['command'])['running'] is True:
                                raise ConfirmedOperationFailure(
                                    f"Port {port} is already used by process {existing['id']}. "
                                    "Stop that process with sandbox_stop, or choose a different port."
                                )
                        exit_code, out_text = await self.run_guest_sync(
                            row['workspace'], {'action': 'port-check', 'port': port}, timeout=10
                        )
                        occupancy = json.loads(out_text)
                        if occupancy.get('occupied') is True:
                            raise ConfirmedOperationFailure(
                                f'Port {port} already has a listener. Stop it or choose a different port.',
                                occupancy,
                            )
                        if exit_code != 0:
                            raise ConfirmedOperationFailure('Could not inspect the application port.', occupancy)

                        log_dir = project_dir / '.mobilellm' / 'processes'
                        log_dir.mkdir(parents=True, exist_ok=True)
                        log_path = log_dir / f'{operation}.log'
                        script = f'ulimit -f 65536; exec /bin/bash --noprofile --norc -e -o pipefail -c {shlex.quote(text)}'
                        argv = ['/bin/bash', '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', script]
                        with open(log_path, 'wb') as log_fp:
                            handle = await self.spawn_process(argv, project_dir, env, log_file=log_fp)
                        handle.log_path = log_path
                        command = handle.command_id
                        self.store.transition(operation, 'running', command=command)
                        self.store.db.execute(
                            'INSERT OR IGNORE INTO processes(id,workspace,command,port) VALUES(?,?,?,?)',
                            (operation, row['workspace'], command, port),
                        )
                    else:
                        value = dict(payload, operationID=operation)
                        value['timeoutSeconds'] = min(120, body['timeoutSeconds'], payload.get('timeoutSeconds', 120))
                        encoded = base64.b64encode(json.dumps(value, ensure_ascii=False).encode()).decode()
                        argv = [sys.executable, str(GUEST_SCRIPT), encoded]
                        handle = await self.spawn_process(argv, project_dir, env)
                        command = handle.command_id
                        self.store.transition(operation, 'running', command=command)

                if payload['action'] == 'start':
                    handle = self.handles.get(command)
                    if handle is None or not handle.running:
                        _, snap_text = await self.run_guest_sync(row['workspace'], {'action': 'digest'}, timeout=10)
                        log_tail = ''
                        if handle and handle.log_path and handle.log_path.exists():
                            log_tail = handle.log_path.read_text(errors='replace')[-2000:]
                        raise ConfirmedOperationFailure('The service process exited: ' + log_tail, json.loads(snap_text))

                    exit_code, probe_text = await self.run_guest_sync(
                        row['workspace'], {'action': 'probe', 'port': payload['port']}, timeout=20
                    )
                    if exit_code != 0:
                        await self.interrupt_running(command)
                        raise ConfirmedOperationFailure(
                            'The started application failed its HTTP readiness check: ' + probe_text[:2000],
                            json.loads(probe_text),
                        )
                    verified = json.loads(probe_text)
                    if not handle.running:
                        raise ConfirmedOperationFailure('The launched process exited during the HTTP readiness check.', verified)
                    self.store.transition(
                        operation,
                        'completed',
                        finished=now_ms(),
                        output=json.dumps({
                            'processID': operation,
                            'running': True,
                            'port': payload['port'],
                            'sourceDigest': verified['sourceDigest'],
                            'logPath': '.mobilellm/processes/' + operation + '.log',
                        }),
                    )
                    return

                handle = self.handles.get(command)
                if handle is None:
                    raise RuntimeError('Process handle disappeared before completion')

                timeout_limit = min(120, body['timeoutSeconds']) + 10
                try:
                    await asyncio.wait_for(handle.done_event.wait(), timeout=timeout_limit)
                except asyncio.TimeoutError:
                    await self.interrupt_running(command)
                    raise RuntimeError('Operation timed out')

                result_path = project_dir / '.mobilellm' / 'operations' / f'{operation}.json'
                if not result_path.exists():
                    raise RuntimeError('Guest operation did not produce a result file')
                raw_bytes = result_path.read_bytes()
                if len(raw_bytes) > 850000:
                    raise RuntimeError('Sandbox result exceeds the response limit')
                try:
                    output = json.loads(raw_bytes.decode('utf-8'))
                except json.JSONDecodeError:
                    raise RuntimeError('The saved sandbox result is not valid JSON')

                if payload['action'] == 'list' and output.get('path', payload.get('path', '.')) == '.':
                    output['processes'] = []
                    rows = self.store.db.execute(
                        'SELECT * FROM processes WHERE workspace=? ORDER BY rowid DESC LIMIT 12',
                        (row['workspace'],),
                    ).fetchall()
                    for proc_row in rows:
                        current = self.get_status(proc_row['command'])
                        output['processes'].append({
                            'processID': proc_row['id'],
                            'port': proc_row['port'],
                            'running': current['running'],
                            'exitCode': current['exitCode'],
                        })

                cancelled = self.store.operation(operation)['state'] == 'cancelling'
                good = handle.exit_code == 0 and output.get('exitCode', 0) == 0 and 'error' not in output
                final = 'cancelled' if cancelled else 'completed' if good else 'failed'
                diagnostic = '\n'.join(str(output[key]) for key in ('error', 'stderr', 'stdout') if output.get(key))
                diagnostic = diagnostic or handle.error or 'Command exited unsuccessfully'
                error = None if good else f'Read .mobilellm/operations/{operation}.json for the complete result. ' + diagnostic[-4000:]
                self.store.transition(
                    operation,
                    final,
                    finished=now_ms(),
                    output=json.dumps(output, ensure_ascii=False),
                    error=error,
                )
            except asyncio.CancelledError:
                raise
            except Exception as error:
                latest = self.store.operation(operation)
                if latest['state'] not in TERMINAL:
                    uncertain = not isinstance(error, ConfirmedOperationFailure) and latest['state'] in {
                        'starting', 'running', 'cancelling'
                    }
                    self.store.transition(
                        operation,
                        'uncertain' if uncertain else 'failed',
                        finished=now_ms(),
                        error=str(error)[:8000],
                        output=json.dumps(error.output) if isinstance(error, ConfirmedOperationFailure) and error.output else None,
                    )

    async def cancel(self, operation, command_id, expected):
        old = self.store.db.execute('SELECT * FROM cancellations WHERE id=?', (command_id,)).fetchone()
        if old:
            if old['operation'] != operation or old['expected'] != expected:
                raise HTTPException(409, 'Cancellation identity mismatch')
            return json.loads(old['response'])
        row = self.store.operation(operation)
        if row['version'] != expected:
            raise HTTPException(409, 'Operation state changed; read its current version')
        if row['state'] not in TERMINAL:
            if row['state'] == 'accepted':
                self.store.transition(operation, 'cancelled', finished=now_ms(), error='Cancelled before submission')
            else:
                self.store.transition(operation, 'cancelling', error='Cancellation requested')
                if row['command']:
                    await self.interrupt_running(row['command'])
        response = self.store.public(operation)
        self.store.db.execute('INSERT INTO cancellations VALUES(?,?,?,?)', (command_id, operation, expected, json.dumps(response)))
        return response

    async def destroy(self, workspace):
        row = self.store.db.execute('SELECT * FROM workspaces WHERE id=?', (workspace,)).fetchone()
        if row is None or row['state'] == 'destroyed':
            return
        for proc_row in self.store.db.execute('SELECT command FROM processes WHERE workspace=?', (workspace,)).fetchall():
            await self.interrupt_running(proc_row['command'])
        for operation in self.store.db.execute('SELECT id,state FROM operations WHERE workspace=?', (workspace,)).fetchall():
            if operation['state'] not in TERMINAL:
                self.store.transition(operation['id'], 'cancelled', finished=now_ms(), error='The workspace was stopped by its owner')
                if task := self.tasks.get(operation['id']):
                    task.cancel()
        workspace_root = self.workspaces_dir / workspace
        if workspace_root.exists():
            shutil.rmtree(workspace_root, ignore_errors=True)
        self.store.db.execute('UPDATE workspaces SET state=? WHERE id=?', ('destroyed', workspace))


PORTAL_HTML = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>mobileLLM HF Cloud Computer</title>
<style>
  :root { color-scheme: dark; --bg: #0f1115; --card: #181b22; --border: #2a2f3a; --text: #e6e8ec; --muted: #9aa0aa; --accent: #5b9cf6; }
  body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: var(--bg); color: var(--text); padding: 24px; }
  .wrap { max-width: 760px; margin: 0 auto; }
  h1 { font-size: 22px; margin: 0 0 8px; }
  p.sub { color: var(--muted); margin: 0 0 24px; font-size: 14px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 14px; }
  a.card { display: block; text-decoration: none; color: inherit; background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 16px; transition: border-color .15s; }
  a.card:hover { border-color: var(--accent); }
  .card h2 { font-size: 16px; margin: 0 0 6px; color: var(--accent); }
  .card p { font-size: 13px; color: var(--muted); margin: 0; line-height: 1.45; }
  .info { margin-top: 24px; background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 16px; font-size: 13px; color: var(--muted); }
  code { background: #0b0d11; padding: 2px 6px; border-radius: 4px; color: var(--text); }
</style>
</head>
<body>
<div class="wrap">
  <h1>mobileLLM Cloud Computer</h1>
  <p class="sub">Single-port Hugging Face Space environment for mobileLLM agents and interactive control.</p>
  <div class="grid">
    <a class="card" href="/desktop/vnc.html?autoconnect=true&resize=scale&path=desktop/websockify">
      <h2>Desktop (noVNC)</h2>
      <p>Open the live Linux graphical desktop to inspect Chromium or handle manual logins.</p>
    </a>
    <a class="card" href="/terminal/">
      <h2>Web Terminal (ttyd)</h2>
      <p>Fast mobile-friendly shell access inside the container.</p>
    </a>
  </div>
  <div class="info">
    <div><strong>mobileLLM Endpoint:</strong> Append <code>/sandbox-api</code> to this Space URL in <em>Settings → Tools → Execution environment</em>.</div>
    <div style="margin-top:8px;"><strong>App Preview:</strong> Agent-started web services on port <code>3000</code> (1024–32767) are reachable at <code>/preview/3000/</code>.</div>
  </div>
</div>
</body>
</html>
"""


def create_app(config):
    gateway = Gateway(config)
    apps = AppSpaceManager(config)

    @asynccontextmanager
    async def lifecycle(app):
        await gateway.recover()
        yield
        gateway.closing = True
        pending = list(gateway.tasks.values())
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
        await apps.shutdown()
        for handle in list(gateway.handles.values()):
            if handle.running:
                try:
                    await gateway.interrupt_running(handle.command_id)
                except Exception:
                    pass
        gateway.store.db.close()

    app = FastAPI(lifespan=lifecycle, docs_url=None, redoc_url=None, openapi_url=None)

    @app.middleware('http')
    async def guard(request, call_next):
        if request.url.path in {'/', '/healthz'}:
            return await call_next(request)
        try:
            gateway.authenticate(
                request.headers.get('authorization'),
                request.headers.get('x-mobilellm-server-id'),
                discovery=request.url.path == '/v1/capabilities' and request.method == 'GET',
            )
            if int(request.headers.get('content-length', '0')) > 300000:
                raise HTTPException(413, 'Request exceeds limit')
        except HTTPException as error:
            return JSONResponse({'error': error.detail}, status_code=error.status_code)
        return await call_next(request)

    @app.get('/healthz')
    async def healthz():
        return {'status': 'ok', 'backend': 'HFCloudComputer'}

    @app.get('/', response_class=HTMLResponse)
    async def portal():
        return PORTAL_HTML

    @app.get('/v1/capabilities')
    async def capabilities():
        return {
            'protocolVersion': 1,
            'serverID': config['serverID'],
            'backend': 'OpenSandbox',
            'backendVersion': '1.1.1-hf',
            'image': config.get('image', 'hf-cloud-computer:1.0.0'),
            'features': ['workspaceFiles', 'codeExecution', 'applicationInspection'],
            'maximumConcurrentWorkspaces': gateway.max_workspaces,
            'allowedHosts': config.get('allowedHosts', []),
        }

    @app.post('/v1/operations/{operation}')
    async def start(operation: str, request: Request):
        operation = identity(operation)
        raw = await request.body()
        if len(raw) > 300000:
            raise HTTPException(413, 'Request exceeds limit')
        try:
            body = json.loads(raw)
            if set(body) != {'workspaceID', 'requestFingerprint', 'payload', 'timeoutSeconds'}:
                raise ValueError('Invalid request fields')
            body['workspaceID'] = identity(body['workspaceID'])
            if not isinstance(body['payload'], dict) or body['payload'].get('action') not in ACTIONS:
                raise ValueError('Invalid operation')
            if not isinstance(body['timeoutSeconds'], int) or not 1 <= body['timeoutSeconds'] <= 120:
                raise ValueError('Invalid timeout')
            if not isinstance(body['requestFingerprint'], str) or len(body['requestFingerprint']) != 64:
                raise ValueError('Invalid request binding')
        except (ValueError, TypeError, KeyError) as error:
            raise HTTPException(400, str(error))
        if gateway.store.accept(operation, body):
            gateway.schedule(operation)
        return gateway.store.public(operation)

    @app.get('/v1/operations/{operation}')
    async def status(operation: str):
        return gateway.store.public(identity(operation))

    @app.post('/v1/operations/{operation}/cancel')
    async def cancel(operation: str, request: Request):
        body = await request.json()
        return await gateway.cancel(identity(operation), identity(body['commandID']), body['expectedVersion'])

    @app.delete('/v1/workspaces/{workspace}')
    async def destroy(workspace: str):
        await gateway.destroy(identity(workspace))
        return {'deleted': True}

    @app.get('/v1/workspaces')
    async def workspaces():
        return {'workspaces': [dict(row) for row in gateway.store.db.execute('SELECT * FROM workspaces')]}

    @app.get('/v1/apps')
    async def list_apps():
        return {
            'apps': apps.list_apps(),
            'storageBackend': apps.storage_backend,
            'storageDirectory': str(apps.storage_dir),
        }

    @app.post('/v1/apps/import')
    async def import_app(request: Request):
        raw = await request.body()
        if len(raw) > 300000:
            raise HTTPException(413, 'Request exceeds limit')
        try:
            body = json.loads(raw)
        except json.JSONDecodeError as error:
            raise HTTPException(400, str(error))
        return await apps.import_app(body)

    @app.get('/v1/apps/{app_id}')
    async def get_app(app_id: str):
        return apps.get_app(app_id)

    @app.post('/v1/apps/{app_id}/launch')
    async def launch_app(app_id: str):
        return await apps.launch_app(app_id)

    @app.post('/v1/apps/{app_id}/stop')
    async def stop_app(app_id: str):
        return await apps.stop_app(app_id)

    @app.post('/v1/apps/{app_id}/sync')
    async def sync_app(app_id: str):
        return await apps.sync_app_data(app_id)

    @app.delete('/v1/apps/{app_id}')
    async def delete_app(app_id: str):
        return await apps.delete_app(app_id)

    return app


def config_from_env():
    api_key = os.environ.get('MOBILELLM_API_KEY')
    if not api_key:
        raise RuntimeError('MOBILELLM_API_KEY must be set when running without --config')
    server_id = os.environ.get('MOBILELLM_SERVER_ID') or str(
        uuid.uuid5(uuid.NAMESPACE_URL, 'mobilellm-hf-cloud-computer:' + api_key)
    )
    return {
        'apiKey': api_key,
        'serverID': server_id,
        'stateDirectory': os.environ.get('MOBILELLM_STATE_DIR', '/workspace/.gateway'),
        'workspacesDirectory': os.environ.get('MOBILELLM_WORKSPACES_DIR', '/workspace/goals'),
        'appsStorageDirectory': os.environ.get('MOBILELLM_APPS_STORAGE_DIR'),
        'appsRuntimeDirectory': os.environ.get('MOBILELLM_APPS_RUNTIME_DIR', '/workspace/apps'),
        'maxWorkspaces': int(os.environ.get('MOBILELLM_MAX_WORKSPACES', '4')),
        'maxRunningApps': int(os.environ.get('MOBILELLM_MAX_RUNNING_APPS', '4')),
        'port': int(os.environ.get('MOBILELLM_GATEWAY_PORT', '8000')),
    }


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--config', help='Optional JSON config file; otherwise reads MOBILELLM_* env vars')
    options = parser.parse_args()
    settings = json.loads(Path(options.config).read_text()) if options.config else config_from_env()
    uvicorn.run(
        create_app(settings),
        host=settings.get('host', '127.0.0.1'),
        port=settings.get('port', 8000),
        access_log=False,
    )
