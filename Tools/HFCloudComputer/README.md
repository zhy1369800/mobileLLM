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
