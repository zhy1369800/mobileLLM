FROM mcr.microsoft.com/playwright/python:v1.64.1-noble@sha256:330d401ae23c905896a0c26c66c36fc971b621519e7b11b435a8328d7bf6e031
LABEL org.mobilellm.role="hf-cloud-computer" org.mobilellm.image-version="1.0.0"

USER root
ARG TARGETARCH=amd64

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl xz-utils git \
    nginx xvfb x11vnc openbox xterm novnc websockify ttyd \
    && rm -rf /var/lib/apt/lists/* \
    && case "$TARGETARCH" in \
         arm64) node_arch=arm64; node_sha=dbabf7a1cbf947e6059ffad2c27b80041db97dea1e553b62afdee7f13fca336e ;; \
         amd64) node_arch=x64; node_sha=6c172a9ab6718f7b801fb5a7bd486af2ee5e32758086a04b84fcce2aa77095e6 ;; \
         *) exit 1 ;; esac \
    && curl -fsS "https://nodejs.org/dist/v24.22.1/node-v24.22.1-linux-$node_arch.tar.xz" -o /tmp/node.tar.xz \
    && printf '%s  /tmp/node.tar.xz\n' "$node_sha" | sha256sum -c - \
    && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
    && rm /tmp/node.tar.xz

COPY requirements.txt /opt/mobilellm/requirements.txt
RUN python3 -m pip install --no-cache-dir -r /opt/mobilellm/requirements.txt

COPY guest.py gateway.py apps_manager.py /opt/mobilellm/
COPY nginx.conf /etc/nginx/nginx.conf
COPY entrypoint.sh /opt/mobilellm/entrypoint.sh

RUN mkdir -p /workspace/goals /workspace/.gateway /workspace/apps /workspace/apps-storage \
    && chmod 0755 /opt/mobilellm/entrypoint.sh /opt/mobilellm/gateway.py /opt/mobilellm/guest.py /opt/mobilellm/apps_manager.py \
    && chown -R 1000:1000 /workspace /opt/mobilellm

USER 1000
EXPOSE 7860

ENTRYPOINT ["/opt/mobilellm/entrypoint.sh"]
