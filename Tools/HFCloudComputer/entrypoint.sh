#!/usr/bin/env bash
set -euo pipefail

export DISPLAY="${DISPLAY:-:99}"
export HOME="${HOME:-/home/pwuser}"
mkdir -p /workspace/goals /workspace/.gateway /workspace/apps /workspace/apps-storage /tmp

if [ -z "${MOBILELLM_API_KEY:-}" ]; then
  echo "WARNING: MOBILELLM_API_KEY is not set; generating an ephemeral key for this session."
  export MOBILELLM_API_KEY="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
  echo "EPHEMERAL MOBILELLM_API_KEY=${MOBILELLM_API_KEY}"
fi

VNC_PASS="${MOBILELLM_VNC_PASSWORD:-${MOBILELLM_API_KEY:0:8}}"
WEB_USER="${MOBILELLM_WEB_USER:-mobilellm}"
WEB_PASS="${MOBILELLM_WEB_PASSWORD:-${MOBILELLM_API_KEY}}"

# 1. Start virtual X display + lightweight window manager
Xvfb "${DISPLAY}" -screen 0 1280x800x24 -ac +extension GLX +render -noreset >/tmp/xvfb.log 2>&1 &
sleep 1
openbox-session >/tmp/openbox.log 2>&1 &

# 2. Start x11vnc + noVNC/websockify on 127.0.0.1:6080
mkdir -p "${HOME}/.vnc"
x11vnc -storepasswd "${VNC_PASS}" "${HOME}/.vnc/passwd" >/dev/null 2>&1
x11vnc -display "${DISPLAY}" -rfbauth "${HOME}/.vnc/passwd" -listen 127.0.0.1 -rfbport 5900 -forever -shared -noxdamage -wait 50 -defer 50 >/tmp/x11vnc.log 2>&1 &
websockify --web=/usr/share/novnc/ 127.0.0.1:6080 127.0.0.1:5900 >/tmp/novnc.log 2>&1 &

# 3. Start ttyd web terminal on 127.0.0.1:7681 (with basic auth)
ttyd -i 127.0.0.1 -p 7681 -W -c "${WEB_USER}:${WEB_PASS}" bash >/tmp/ttyd.log 2>&1 &

# 4. Start mobileLLM single-container gateway on 127.0.0.1:8000 and Nginx on 0.0.0.0:7860
python3 /opt/mobilellm/gateway.py >/tmp/gateway.log 2>&1 &
GATEWAY_PID=$!
nginx -c /etc/nginx/nginx.conf -g 'daemon off;' &
NGINX_PID=$!

trap 'kill -TERM "${GATEWAY_PID}" "${NGINX_PID}" 2>/dev/null || true' TERM INT

# Exit container if either core service crashes so HF Spaces can restart it
wait -n "${GATEWAY_PID}" "${NGINX_PID}"
exit $?
