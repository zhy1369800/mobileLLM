# Ditto 远端数字人流服务端（mobileLLM 配套）

本目录提供与 **mobileLLM「远端数字人流 / API（`remoteStream`）」** 对接的轻量 FastAPI + WebSocket 服务端，支持 **Bearer Token 鉴权**、**AI 人像底图上传**、**16kHz PCM 音频驱动**、**实时语音打断（`interrupt`）** 与 **8 种微表情同步**。

---

## 1. 安装依赖

```bash
cd Tools/ditto_avatar_server
pip install -r requirements.txt
```

---

## 2. 快速联调（无 GPU `--mode mock`）

无需显卡，在本地电脑即可打通手机端全链路：

```bash
# 设置你自己的鉴权密钥
export AVATAR_API_TOKEN="my-secret-token"

python server.py --host 0.0.0.0 --port 8765 --mode mock
```

---

## 3. 正式部署 Ditto（带 NVIDIA GPU）

1. 克隆官方 Ditto 仓库并下载权重（`digital-avatar/ditto-talkinghead`）：
   ```bash
   git clone https://github.com/antgroup/ditto-talkinghead.git
   ```
2. 按官方说明安装 `ditto-talkinghead` 环境后，启动服务端：
   ```bash
   export AVATAR_API_TOKEN="my-secret-token"
   python server.py \
     --host 0.0.0.0 \
     --port 8765 \
     --mode ditto \
     --ditto-repo ./ditto-talkinghead \
     --cfg-pkl ./ditto-talkinghead/checkpoints/ditto_cfg/v0.4_hubert_cfg_trt_online.pkl \
     --data-root ./ditto-talkinghead/checkpoints/ditto_trt_Ampere_Plus
   ```
   *(可选：通过 `--source-image ./girl.jpg` 指定默认底图；若已在 App 内导入人像底图，握手时会自动上传覆盖。)*

---

## 4. 在 mobileLLM App 中连接

1. 进入语音聊天 → 右上角切到数字人模式 → 点击舞台右侧「管理图标」打开 **数字人管理**。
2. 将渲染引擎切换为 **「远端 API」**。
3. 填写：
   - **远端数字人服务地址**：`http://<你的电脑局域网IP>:8765`（公网可走 `https://`）
   - **鉴权 Token**：填入上面的 `my-secret-token`（安全保存在系统 Keychain）
4. 点击 **「测试连接与鉴权」**，提示 `已连接 · ditto-mock`（或 `ditto-talkinghead`）即配置完成。
5. 在下方角色卡片点击 **「导入人像底图」**，选中你的 AI 美女图片并设为当前角色，即可开始带表情的视频语音对话。
