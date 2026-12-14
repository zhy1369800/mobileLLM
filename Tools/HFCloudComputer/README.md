---
title: mobileLLM Cloud Computer
emoji: 💻
colorFrom: blue
colorTo: indigo
sdk: docker
app_port: 7860
---

# mobileLLM HF Cloud Computer

Single-container, single-port (`7860`) cloud computer prototype for **mobileLLM** on Hugging Face Docker Spaces.

## Exposed routes (behind port `7860`)

| Path | Service | Purpose |
| --- | --- | --- |
| `/` | Portal | Landing page linking to desktop, terminal, and preview tips |
| `/sandbox-api/*` | FastAPI gateway (`127.0.0.1:8000`) | Compatible with mobileLLM's `OpenSandboxGateway` `/v1/*` contract |
| `/desktop/` | noVNC + Xvfb + Openbox (`127.0.0.1:6080`) | Graphical Linux desktop in a browser |
| `/terminal/` | ttyd (`127.0.0.1:7681`) | Web terminal (basic-auth protected) |
| `/preview/<port>/` | Dynamic reverse proxy | Preview agent-started web apps on ports `1024–32767` |
| `/healthz` | Health check | Unauthenticated readiness probe |

## Environment variables / HF Space Secrets

Set these in **Space Settings → Variables and secrets**:

- `MOBILELLM_API_KEY` (**required**): Bearer token used by mobileLLM (`Settings → Tools → Execution environment`) and default password for `ttyd`.
- `MOBILELLM_SERVER_ID` (optional): Fixed UUID for environment identity; derived deterministically from `MOBILELLM_API_KEY` if omitted.
- `MOBILELLM_VNC_PASSWORD` (optional): VNC password for `/desktop/`; defaults to the first 8 characters of `MOBILELLM_API_KEY`.
- `MOBILELLM_WEB_USER` / `MOBILELLM_WEB_PASSWORD` (optional): Basic-auth credentials for `/terminal/`; defaults to `mobilellm` / `MOBILELLM_API_KEY`.
- `MOBILELLM_MAX_WORKSPACES` (optional, default `4`): Maximum concurrent goal workspaces.
- `MOBILELLM_BROWSER_HEADLESS` (optional, default `1`): Set to `0` to render Playwright `sandbox_browser` checks visibly on the noVNC desktop.
- `MOBILELLM_APPS_STORAGE_DIR` (optional): Persistent App Space storage directory. Automatically uses `/data/apps` when an HF Storage Bucket is mounted writable at `/data`, otherwise falls back to `/workspace/apps-storage`.
- `MOBILELLM_APPS_RUNTIME_DIR` (optional, default `/workspace/apps`): Local container directory where launched App Space apps install dependencies and run.

## App Space API (`/v1/apps/*`)

All `/v1/apps/*` routes share the same `Authorization: Bearer` + `X-MobileLLM-Server-ID` authentication as `/v1/operations/*`:

- `GET /v1/apps`: List saved apps and live running status (`port`, `previewPath`, `storageBackend`).
- `POST /v1/apps/import`: Save a Goal workspace (`workspaceID`) or inline `files` into persistent storage (`/data/apps/<appID>`), excluding `node_modules`/`.git` caches.
- `GET /v1/apps/{appID}`: Inspect a single saved app.
- `POST /v1/apps/{appID}/launch`: Copy code to `/workspace/apps/<appID>`, run `installCommand` if needed, start `startCommand` on an allocated port (`10000–19999`), wait for HTTP readiness, and return `previewPath` (`/preview/<port>/`).
- `POST /v1/apps/{appID}/sync`: Persist runtime `MOBILELLM_DATA_DIR` back to `/data/apps/<appID>/data`.
- `POST /v1/apps/{appID}/stop`: Stop the running app process and sync its data directory back to persistent storage.
- `DELETE /v1/apps/{appID}`: Stop the app and remove both runtime and persistent files.

## Connect from mobileLLM

1. Deploy this directory (`Tools/HFCloudComputer/`) to a Hugging Face Docker Space (recommended: **Private** Space).
2. Set `MOBILELLM_API_KEY` in Space Secrets:
   - **Private Space (Plan A)**: Create a fine-grained Hugging Face token (`hf_...`) scoped to reading this Space, and set `MOBILELLM_API_KEY` to that same `hf_...` token so both the Hugging Face gateway and `gateway.py` accept the single `Authorization: Bearer` header.
   - **Public Space**: Use any strong random secret for `MOBILELLM_API_KEY`.
3. In mobileLLM, open **Settings → Tools → Execution environment**, set:
   - **Endpoint**: `https://<your-user>-<your-space>.hf.space/sandbox-api`
   - **API Key**: your `MOBILELLM_API_KEY` (or the `hf_...` token in Plan A)
4. Tap **Check and connect**.
5. Once connected, tap **Open desktop** or **Open terminal** inside **Execution environment** to open the embedded WebView (login cookies for Private Spaces persist across app restarts, and `ttyd`/`noVNC` credentials are filled automatically from your saved API key).
