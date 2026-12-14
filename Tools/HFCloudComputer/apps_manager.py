#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Persistent App Space manager for single-container HF Cloud Computer.

Stores clean source + JSON metadata + persisted data snapshots under `storage_dir`
(e.g. `/data/apps` on a Hugging Face Storage Bucket), while installing dependencies
and executing apps on the container's local filesystem (`runtime_dir`, `/workspace/apps`).
"""
import asyncio
from dataclasses import dataclass, field
import os
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import signal
import socket
import time
import urllib.error
import urllib.request
import uuid

from fastapi import HTTPException

APP_ID_RE = re.compile(r'^[a-z0-9][a-z0-9-]{1,47}$')
IGNORED_DIRS = {'node_modules', '.git', '.mobilellm', '.venv', '__pycache__', '.next', 'dist', 'build', 'npm-cache'}
IGNORED_DATA_SUFFIXES = ('.wal', '.shm', '.journal', '.lock')
MAX_TREE_BYTES = 50 * 1024 * 1024
MAX_TREE_FILES = 2000
MAX_LOG_BYTES = 2 * 1024 * 1024


def now_ms() -> int:
    return int(time.time() * 1000)


def validate_app_id(value: str) -> str:
    if not isinstance(value, str) or not APP_ID_RE.match(value):
        raise HTTPException(400, 'Invalid appID; use 2-48 lowercase letters, digits, or hyphens')
    return value


def generate_app_id(name: str) -> str:
    slug = re.sub(r'[^a-z0-9]+', '-', name.lower()).strip('-')[:36].strip('-')
    if not slug:
        slug = 'app'
    return f'{slug}-{uuid.uuid4().hex[:6]}'


def validate_rel_path(raw: str) -> PurePosixPath:
    if not isinstance(raw, str) or not raw or '\x00' in raw or len(raw) > 512:
        raise HTTPException(400, 'Invalid file path')
    p = PurePosixPath(raw)
    if p.is_absolute() or '..' in p.parts:
        raise HTTPException(400, 'File path must stay inside project root')
    parts = [part for part in p.parts if part not in ('', '.')]
    if not parts:
        raise HTTPException(400, 'File path cannot be empty')
    return PurePosixPath(*parts)


def copy_clean_tree(
    src: Path,
    dst: Path,
    *,
    max_bytes: int = MAX_TREE_BYTES,
    max_files: int = MAX_TREE_FILES,
    skip_suffixes: tuple[str, ...] = (),
) -> tuple[int, int]:
    if not src.exists():
        dst.mkdir(parents=True, exist_ok=True)
        return 0, 0
    dst.mkdir(parents=True, exist_ok=True)
    total_bytes = 0
    total_files = 0
    for root, dirs, files in os.walk(src, followlinks=False):
        dirs[:] = sorted(d for d in dirs if d not in IGNORED_DIRS and not Path(root, d).is_symlink())
        rel_root = Path(root).relative_to(src)
        target_dir = dst / rel_root
        target_dir.mkdir(parents=True, exist_ok=True)
        for fname in sorted(files):
            if skip_suffixes and fname.endswith(skip_suffixes):
                continue
            src_file = Path(root, fname)
            if src_file.is_symlink():
                continue
            size = src_file.stat().st_size
            total_bytes += size
            total_files += 1
            if total_bytes > max_bytes or total_files > max_files:
                raise HTTPException(413, 'App tree exceeds size or file count limit')
            shutil.copy2(src_file, target_dir / fname)
    return total_files, total_bytes


def atomic_write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f'.{path.name}.{uuid.uuid4().hex}.tmp')
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding='utf-8')
    os.replace(tmp, path)


def is_port_in_use(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.2)
        return sock.connect_ex(('127.0.0.1', port)) == 0


def default_storage_dir() -> Path:
    env_dir = os.environ.get('MOBILELLM_APPS_STORAGE_DIR')
    if env_dir:
        return Path(env_dir)
    bucket_root = Path('/data')
    if bucket_root.is_dir() and os.access(bucket_root, os.W_OK):
        return bucket_root / 'apps'
    return Path('/workspace/apps-storage')


@dataclass
class RunningApp:
    app_id: str
    port: int
    proc: asyncio.subprocess.Process
    log_path: Path
    started_at_ms: int
    waiter: asyncio.Task = field(repr=False)
    exit_code: int | None = None

    @property
    def running(self) -> bool:
        return self.proc.returncode is None


class AppSpaceManager:
    def __init__(self, config: dict):
        storage_cfg = config.get('appsStorageDirectory')
        runtime_cfg = config.get('appsRuntimeDirectory')
        self.storage_dir = (Path(storage_cfg) if storage_cfg else default_storage_dir()).resolve()
        self.runtime_dir = Path(runtime_cfg or os.environ.get('MOBILELLM_APPS_RUNTIME_DIR', '/workspace/apps')).resolve()
        self.workspaces_dir = Path(config.get('workspacesDirectory', '/workspace/goals')).resolve()
        self.max_running_apps = int(config.get('maxRunningApps') or os.environ.get('MOBILELLM_MAX_RUNNING_APPS', '4'))
        self.storage_dir.mkdir(parents=True, exist_ok=True)
        self.runtime_dir.mkdir(parents=True, exist_ok=True)
        self.running: dict[str, RunningApp] = {}
        self.locks: dict[str, asyncio.Lock] = {}

    @property
    def storage_backend(self) -> str:
        return 'bucket' if str(self.storage_dir).startswith('/data') else 'local'

    def _lock(self, app_id: str) -> asyncio.Lock:
        return self.locks.setdefault(app_id, asyncio.Lock())

    def _storage_paths(self, app_id: str) -> tuple[Path, Path, Path, Path]:
        root = self.storage_dir / app_id
        return root, root / 'app.json', root / 'project', root / 'data'

    def _runtime_paths(self, app_id: str) -> tuple[Path, Path, Path]:
        root = self.runtime_dir / app_id
        return root, root / 'project', root / 'data'

    def _app_env(self, port: int | None, data_dir: Path) -> dict[str, str]:
        allowlist = (
            'PATH', 'HOME', 'USER', 'LANG', 'LC_ALL', 'TERM', 'DISPLAY',
            'SYSTEMROOT', 'COMSPEC', 'PATHEXT', 'TMP', 'TEMP',
        )
        env = {key: os.environ[key] for key in allowlist if key in os.environ}
        env['HOST'] = '127.0.0.1'
        env['MOBILELLM_DATA_DIR'] = str(data_dir)
        env['NPM_CONFIG_CACHE'] = str(data_dir / 'npm-cache')
        env['NPM_CONFIG_AUDIT'] = 'false'
        env['NPM_CONFIG_FUND'] = 'false'
        if port is not None:
            env['PORT'] = str(port)
            env['MOBILELLM_PORT'] = str(port)
        return env

    def _load_manifest(self, app_id: str) -> dict:
        _, manifest_path, _, _ = self._storage_paths(app_id)
        if not manifest_path.is_file():
            raise HTTPException(404, f'Unknown app: {app_id}')
        try:
            return json.loads(manifest_path.read_text(encoding='utf-8'))
        except Exception as exc:
            raise HTTPException(500, f'Corrupted app manifest for {app_id}: {exc}')

    def _public_app(self, manifest: dict) -> dict:
        app_id = manifest['appID']
        handle = self.running.get(app_id)
        is_running = bool(handle and handle.running)
        port = handle.port if is_running else None
        return {
            **manifest,
            'running': is_running,
            'port': port,
            'previewPath': f'/preview/{port}/' if is_running and port else None,
            'startedAtMS': handle.started_at_ms if is_running and handle else None,
            'storageBackend': self.storage_backend,
        }

    def list_apps(self) -> list[dict]:
        items = []
        if not self.storage_dir.exists():
            return items
        for entry in self.storage_dir.iterdir():
            if not entry.is_dir():
                continue
            manifest_path = entry / 'app.json'
            if not manifest_path.is_file():
                continue
            try:
                manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
                if 'appID' in manifest:
                    items.append(self._public_app(manifest))
            except Exception:
                continue
        items.sort(key=lambda item: item.get('updatedAtMS', 0), reverse=True)
        return items

    def get_app(self, app_id: str) -> dict:
        app_id = validate_app_id(app_id)
        return self._public_app(self._load_manifest(app_id))

    async def import_app(self, body: dict) -> dict:
        if not isinstance(body, dict):
            raise HTTPException(400, 'Invalid JSON body')
        name = body.get('name')
        start_cmd = body.get('startCommand')
        if not isinstance(name, str) or not 1 <= len(name.strip()) <= 80:
            raise HTTPException(400, 'name must be 1-80 characters')
        if not isinstance(start_cmd, str) or not 1 <= len(start_cmd.strip()) <= 4096:
            raise HTTPException(400, 'startCommand must be 1-4096 characters')
        install_cmd = body.get('installCommand')
        if install_cmd is not None and (not isinstance(install_cmd, str) or len(install_cmd) > 4096):
            raise HTTPException(400, 'Invalid installCommand')
        description = body.get('description', '')
        if not isinstance(description, str) or len(description) > 500:
            raise HTTPException(400, 'Invalid description')
        icon = body.get('icon', 'app.dashed')
        if not isinstance(icon, str) or not 1 <= len(icon) <= 64:
            raise HTTPException(400, 'Invalid icon')

        app_id = (
            validate_app_id(body['appID'])
            if 'appID' in body and body['appID'] is not None
            else generate_app_id(name.strip())
        )

        has_workspace = 'workspaceID' in body and body['workspaceID'] is not None
        has_files = 'files' in body and body['files'] is not None
        if has_workspace == has_files:
            raise HTTPException(400, 'Provide exactly one of workspaceID or files')
        workspace_id = body.get('workspaceID')
        files = body.get('files')

        async with self._lock(app_id):
            handle = self.running.get(app_id)
            if handle and handle.running:
                await self._terminate_handle(handle)

            app_root, manifest_path, storage_project, storage_data = self._storage_paths(app_id)
            created_at = now_ms()
            if manifest_path.is_file():
                try:
                    created_at = json.loads(manifest_path.read_text(encoding='utf-8')).get('createdAtMS', created_at)
                except Exception:
                    pass

            tmp_project = app_root / f'.project.{uuid.uuid4().hex}.tmp'
            try:
                if workspace_id:
                    try:
                        ws_uuid = str(uuid.UUID(workspace_id))
                    except (ValueError, TypeError, AttributeError):
                        raise HTTPException(400, 'Invalid workspaceID')
                    src_root = self.workspaces_dir / ws_uuid
                    src_project = src_root / 'project'
                    if not src_project.is_dir():
                        raise HTTPException(404, f'Workspace project not found: {ws_uuid}')
                    file_count, total_bytes = await asyncio.to_thread(copy_clean_tree, src_project, tmp_project)
                    src_data = src_root / 'data'
                    if src_data.is_dir():
                        await asyncio.to_thread(
                            copy_clean_tree, src_data, storage_data, skip_suffixes=IGNORED_DATA_SUFFIXES
                        )
                else:
                    if not isinstance(files, list) or not 1 <= len(files) <= 200:
                        raise HTTPException(400, 'files must contain 1-200 entries')
                    tmp_project.mkdir(parents=True, exist_ok=True)
                    file_count = 0
                    total_bytes = 0
                    for entry in files:
                        if not isinstance(entry, dict) or not isinstance(entry.get('content'), str):
                            raise HTTPException(400, 'Each file entry requires path and content')
                        rel = validate_rel_path(entry['path'])
                        data = entry['content'].encode('utf-8')
                        total_bytes += len(data)
                        file_count += 1
                        if total_bytes > MAX_TREE_BYTES:
                            raise HTTPException(413, 'App files exceed size limit')
                        target = tmp_project.joinpath(*rel.parts)
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(data)

                if file_count == 0:
                    raise HTTPException(400, 'Cannot import an empty project')

                if storage_project.exists():
                    await asyncio.to_thread(shutil.rmtree, storage_project, True)
                app_root.mkdir(parents=True, exist_ok=True)
                await asyncio.to_thread(os.replace, tmp_project, storage_project)
                storage_data.mkdir(parents=True, exist_ok=True)
            finally:
                if tmp_project.exists():
                    await asyncio.to_thread(shutil.rmtree, tmp_project, True)

            manifest = {
                'appID': app_id,
                'name': name.strip(),
                'description': description.strip(),
                'icon': icon.strip(),
                'startCommand': start_cmd.strip(),
                'installCommand': install_cmd.strip() if isinstance(install_cmd, str) and install_cmd.strip() else None,
                'sourceWorkspaceID': workspace_id if workspace_id else None,
                'fileCount': file_count,
                'sourceBytes': total_bytes,
                'createdAtMS': created_at,
                'updatedAtMS': now_ms(),
            }
            atomic_write_json(manifest_path, manifest)

            runtime_root, _, _ = self._runtime_paths(app_id)
            synced_marker = runtime_root / '.synced_at'
            if synced_marker.exists():
                synced_marker.unlink(missing_ok=True)

            return self._public_app(manifest)

    def _allocate_port(self) -> int:
        used_ports = {h.port for h in self.running.values() if h.running}
        for port in range(10000, 20000):
            if port in used_ports:
                continue
            if not is_port_in_use(port):
                return port
        raise HTTPException(503, 'No free application port available in 10000-19999')

    async def _run_install(self, install_cmd: str, cwd: Path, env: dict[str, str]) -> None:
        if os.name == 'posix':
            argv = ['/bin/bash', '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', install_cmd]
            proc = await asyncio.create_subprocess_exec(
                *argv,
                cwd=str(cwd),
                env=env,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.STDOUT,
                start_new_session=True,
            )
        else:
            proc = await asyncio.create_subprocess_shell(
                install_cmd,
                cwd=str(cwd),
                env=env,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.STDOUT,
            )
        try:
            stdout, _ = await asyncio.wait_for(proc.communicate(), timeout=180)
        except asyncio.TimeoutError:
            if os.name == 'posix':
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            else:
                proc.kill()
            await proc.wait()
            raise HTTPException(502, 'App installCommand timed out after 180s')
        if proc.returncode != 0:
            tail = (stdout or b'').decode('utf-8', errors='replace')[-2000:]
            raise HTTPException(502, f'App installCommand failed (exit {proc.returncode}): {tail}')

    async def _terminate_handle(self, handle: RunningApp) -> None:
        if not handle.running:
            return
        try:
            if os.name == 'posix':
                os.killpg(handle.proc.pid, signal.SIGTERM)
            else:
                import subprocess
                await asyncio.to_thread(
                    subprocess.run,
                    ['taskkill', '/F', '/T', '/PID', str(handle.proc.pid)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
        except ProcessLookupError:
            pass
        try:
            await asyncio.wait_for(handle.waiter, timeout=2.0)
        except asyncio.TimeoutError:
            try:
                if os.name == 'posix':
                    os.killpg(handle.proc.pid, signal.SIGKILL)
                else:
                    handle.proc.kill()
            except ProcessLookupError:
                pass
            try:
                await asyncio.wait_for(handle.waiter, timeout=2.0)
            except asyncio.TimeoutError:
                pass

    async def launch_app(self, app_id: str) -> dict:
        app_id = validate_app_id(app_id)
        async with self._lock(app_id):
            manifest = self._load_manifest(app_id)
            existing = self.running.get(app_id)
            if existing and existing.running:
                return self._public_app(manifest)
            active_count = sum(1 for h in self.running.values() if h.running)
            if active_count >= self.max_running_apps:
                raise HTTPException(
                    429,
                    f'The {self.max_running_apps}-app concurrent limit is reached; stop a running app first',
                )

            _, _, storage_project, storage_data = self._storage_paths(app_id)
            runtime_root, runtime_project, runtime_data = self._runtime_paths(app_id)
            runtime_root.mkdir(parents=True, exist_ok=True)
            runtime_data.mkdir(parents=True, exist_ok=True)

            synced_marker = runtime_root / '.synced_at'
            installed_marker = runtime_root / '.installed'
            version_str = str(manifest.get('updatedAtMS', 0))
            if not runtime_project.is_dir() or not synced_marker.is_file() or synced_marker.read_text(encoding='utf-8').strip() != version_str:
                if runtime_project.exists():
                    await asyncio.to_thread(shutil.rmtree, runtime_project, True)
                await asyncio.to_thread(copy_clean_tree, storage_project, runtime_project)
                synced_marker.write_text(version_str, encoding='utf-8')
                installed_marker.unlink(missing_ok=True)

            if storage_data.is_dir() and not any(runtime_data.iterdir()):
                await asyncio.to_thread(
                    copy_clean_tree, storage_data, runtime_data, skip_suffixes=IGNORED_DATA_SUFFIXES
                )

            install_cmd = manifest.get('installCommand')
            if install_cmd and not installed_marker.is_file():
                await self._run_install(install_cmd, runtime_project, self._app_env(None, runtime_data))
                installed_marker.write_text(version_str, encoding='utf-8')

            port = self._allocate_port()
            env = self._app_env(port, runtime_data)
            start_cmd = manifest['startCommand']
            log_path = runtime_root / 'app.log'
            with open(log_path, 'wb') as log_fp:
                if os.name == 'posix':
                    script = f'ulimit -f 65536; exec /bin/bash --noprofile --norc -e -o pipefail -c {shlex_quote(start_cmd)}'
                    argv = ['/bin/bash', '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', script]
                    proc = await asyncio.create_subprocess_exec(
                        *argv,
                        cwd=str(runtime_project),
                        env=env,
                        stdout=log_fp,
                        stderr=asyncio.subprocess.STDOUT,
                        start_new_session=True,
                    )
                else:
                    proc = await asyncio.create_subprocess_shell(
                        start_cmd,
                        cwd=str(runtime_project),
                        env=env,
                        stdout=log_fp,
                        stderr=asyncio.subprocess.STDOUT,
                    )

            async def _wait_proc() -> int:
                return await proc.wait()

            handle = RunningApp(
                app_id=app_id,
                port=port,
                proc=proc,
                log_path=log_path,
                started_at_ms=now_ms(),
                waiter=asyncio.create_task(_wait_proc()),
            )
            self.running[app_id] = handle

            ready = await self._probe_http(handle, timeout_seconds=15.0)
            if not ready:
                await self._terminate_handle(handle)
                self.running.pop(app_id, None)
                tail = ''
                if log_path.is_file():
                    tail = log_path.read_text(encoding='utf-8', errors='replace')[-2000:]
                raise HTTPException(502, f'App failed HTTP readiness check on port {port}: {tail}')

            return self._public_app(manifest)

    async def _probe_http(self, handle: RunningApp, timeout_seconds: float = 15.0) -> bool:
        deadline = time.monotonic() + timeout_seconds
        url = f'http://127.0.0.1:{handle.port}/'

        def _check_once() -> bool:
            try:
                with urllib.request.urlopen(url, timeout=1.0) as resp:
                    return resp.status < 500
            except urllib.error.HTTPError as err:
                return err.code < 500
            except OSError:
                return False

        while time.monotonic() < deadline:
            if not handle.running:
                return False
            if await asyncio.to_thread(_check_once):
                return True
            await asyncio.sleep(0.2)
        return False

    def _sync_runtime_data_to_storage(self, app_id: str) -> bool:
        _, _, _, storage_data = self._storage_paths(app_id)
        _, _, runtime_data = self._runtime_paths(app_id)
        if not runtime_data.is_dir():
            return False
        tmp_data = storage_data.with_name(f'.data.{uuid.uuid4().hex}.tmp')
        try:
            copy_clean_tree(runtime_data, tmp_data, skip_suffixes=IGNORED_DATA_SUFFIXES)
            if storage_data.exists():
                shutil.rmtree(storage_data, ignore_errors=True)
            storage_data.parent.mkdir(parents=True, exist_ok=True)
            os.replace(tmp_data, storage_data)
            return True
        finally:
            if tmp_data.exists():
                shutil.rmtree(tmp_data, ignore_errors=True)

    async def sync_app_data(self, app_id: str) -> dict:
        app_id = validate_app_id(app_id)
        async with self._lock(app_id):
            self._load_manifest(app_id)
            synced = await asyncio.to_thread(self._sync_runtime_data_to_storage, app_id)
            return {'appID': app_id, 'synced': synced, 'syncedAtMS': now_ms()}

    async def stop_app(self, app_id: str) -> dict:
        app_id = validate_app_id(app_id)
        async with self._lock(app_id):
            manifest = self._load_manifest(app_id)
            handle = self.running.pop(app_id, None)
            if handle:
                await self._terminate_handle(handle)
            await asyncio.to_thread(self._sync_runtime_data_to_storage, app_id)
            return self._public_app(manifest)

    async def delete_app(self, app_id: str) -> dict:
        app_id = validate_app_id(app_id)
        async with self._lock(app_id):
            self._load_manifest(app_id)
            handle = self.running.pop(app_id, None)
            if handle:
                await self._terminate_handle(handle)
            runtime_root, _, _ = self._runtime_paths(app_id)
            if runtime_root.exists():
                await asyncio.to_thread(shutil.rmtree, runtime_root, True)
            storage_root, _, _, _ = self._storage_paths(app_id)
            if storage_root.exists():
                await asyncio.to_thread(shutil.rmtree, storage_root, True)
            return {'deleted': True, 'appID': app_id}

    async def shutdown(self) -> None:
        for app_id, handle in list(self.running.items()):
            try:
                await self._terminate_handle(handle)
                await asyncio.to_thread(self._sync_runtime_data_to_storage, app_id)
            except Exception:
                pass
        self.running.clear()


def shlex_quote(text: str) -> str:
    import shlex
    return shlex.quote(text)
