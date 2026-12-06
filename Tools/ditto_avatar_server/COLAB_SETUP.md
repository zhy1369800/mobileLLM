# Google Colab 一键部署与重连恢复指南

Google Colab 每次分配新虚拟机时都会清空 `/content/` 目录与临时安装的 Python 包（只有挂载的 Google Drive `/content/drive/MyDrive` 会保留）。

按下面步骤建好 Notebook 单元格后，可在任意新 Colab GPU（建议 **L4 24GB**）上快速恢复远端 Ditto 数字人服务；在 Colab 中点击单元格右上角 `⋮ -> 表单 -> 隐藏代码` 即可折叠成一键运行按钮。

---

## 一、单元格 1：一键安装依赖、拉取代码与下载权重

> 仅在新建或重连后的空环境跑一次（约 2~3 分钟）。已避开 `cuda-python 13.x` 导入兼容问题和旧版 `huggingface-cli` 废弃问题。

```python
#@title 🚀 1. 一键安装 Ditto 依赖与权重（新会话跑一次）
import os

!pip -q install -U fastapi uvicorn wsproto pillow numpy filetype mediapipe polygraphy huggingface_hub onnxruntime-gpu
!pip -q install "cuda-python==12.8.0"

if not os.path.exists("/content/ditto-talkinghead"):
    !git clone https://github.com/antgroup/ditto-talkinghead.git /content/ditto-talkinghead

!hf download digital-avatar/ditto-talkinghead --local-dir /content/ditto-talkinghead/checkpoints

# 下载 Cloudflare 免费内网穿透工具
!wget -q -O /usr/local/bin/cloudflared https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
!chmod +x /usr/local/bin/cloudflared
print("✅ 环境与权重全部就绪！请把本地 Tools/ditto_avatar_server/server.py 上传到 /content/server.py。")
```

### 可选：用 Google Drive 持久化 6.9GB 权重（重连 30 秒复活）

如果不想每次重连都重新下载 `checkpoints`，可在首次下载完后把权重拷进 Google Drive，以后每次重连只需软链接过去：

```python
#@title 💾 可选：挂载 Google Drive 复用权重缓存
import os
from google.colab import drive

drive.mount("/content/drive")
drive_ckpt = "/content/drive/MyDrive/ditto_checkpoints"
local_ckpt = "/content/ditto-talkinghead/checkpoints"

if os.path.exists(drive_ckpt) and not os.path.exists(local_ckpt):
    os.symlink(drive_ckpt, local_ckpt)
    print("✅ 已从 Google Drive 秒挂载权重！")
elif os.path.exists(local_ckpt) and not os.path.exists(drive_ckpt):
    !cp -r {local_ckpt} {drive_ckpt}
    print("✅ 已备份权重到 Google Drive！")
```

---

## 二、单元格 2：上传 `server.py` 后一键启动服务与隧道

先将本地仓库中的 [server.py](./server.py) 拖入 Colab 左侧文件栏 `/content/` 目录覆盖，再运行此单元格：

```python
#@title 🔄 2. 启动 Ditto 服务 + Cloudflare 隧道
!pkill -f server.py || true
!pkill -f cloudflared || true
!sleep 1

!nohup python -u /content/server.py \
  --host 127.0.0.1 \
  --port 8765 \
  --mode ditto \
  --token my-secret-token \
  --sampling-timesteps 5 \
  --overlap-v2 65 \
  --render-stride 3 \
  --jpeg-max-size 480 \
  --jpeg-quality 68 \
  --lip-sync-lead-ms 200 \
  --ditto-repo /content/ditto-talkinghead \
  --cfg-pkl /content/ditto-talkinghead/checkpoints/ditto_cfg/v0.4_hubert_cfg_pytorch.pkl \
  --data-root /content/ditto-talkinghead/checkpoints/ditto_pytorch \
  > /content/server.log 2>&1 &

!nohup cloudflared tunnel --url http://127.0.0.1:8765 > /content/cf.log 2>&1 &

import time, re
time.sleep(5)
!cat /content/server.log
cf_text = open("/content/cf.log").read()
urls = re.findall(r"https://[a-zA-Z0-9-]+\.trycloudflare\.com", cf_text)
print("\n🌐 本次手机填写的地址:", urls[-1] if urls else "暂未获取到，请稍后查看 /content/cf.log")
```

### L4 与 T4 显卡通用说明

本指南中的代码、依赖与权重在 **NVIDIA L4** 和 **NVIDIA T4** 上 **100% 通用**，无需改动任何脚本。由于 T4 的 FP16 算力约为 L4 的一半（且不支持 TF32，服务端会自动兼容降级），按实际分配到的显卡微调启动参数即可：

| 显卡型号 | 推荐参数组合 | 目标帧率 |
| :--- | :--- | :--- |
| **L4 (24GB)** | `--sampling-timesteps 5 --overlap-v2 65 --render-stride 3 --jpeg-max-size 480 --jpeg-quality 68 --lip-sync-lead-ms 200` | **8.3 fps**（跨国隧道实测清晰且稳） |
| **T4 (16GB)** | `--sampling-timesteps 4 --overlap-v2 65 --render-stride 3 --jpeg-max-size 360 --jpeg-quality 60 --lip-sync-lead-ms 200` | **8.3 fps**（防止算力不足卡顿） |

> 如果平时经常在 Colab 抽到 T4，可直接把单元格 2 写成 T4 那组参数，L4 也能无缝通用；若国内直连带宽充裕且仅用 L4，可将 `--render-stride` 调回 `2`（12.5 fps）。

### 常用参数说明

| 参数 | 当前推荐值 | 说明 |
| :--- | :--- | :--- |
| `--token` | `my-secret-token` | Bearer 鉴权密钥，需与 App「数字人管理」一致 |
| `--sampling-timesteps` | `5` | 扩散步数（`4~10`，越小越快，画质略降） |
| `--overlap-v2` | `65` | 在线滑动窗口重叠帧（`65` 对应每批 15 帧，`70` 对应每批 10 帧） |
| `--render-stride` | `3` | 渲染抽帧步长（`2` = 12.5 fps，`3` = 8.3 fps，跨国隧道推荐 `3`） |
| `--jpeg-max-size` | `480` | 下发图片长边像素上限（`360~512`，T4 或弱网可降至 `360`） |
| `--jpeg-quality` | `68` | 下发 JPEG 压缩质量（`55~72`，T4 或弱网可降至 `60`） |
| `--lip-sync-lead-ms` | `200` | 嘴型相位提前量（`0~400` ms，按 40ms 步进，抵消管道/UI 滞后；觉得嘴型还慢就改 `240`，略超前则改 `160`） |

> 每次 `cloudflared` 重启会分配新的 `https://xxxx.trycloudflare.com` 临时域名，需在 App「数字人管理 → 远端服务地址」同步更新后点一次「测试连接」。

---

## 三、单元格 3：查看实时服务日志

```python
#@title 📋 3. 查看最新服务日志
!tail -n 45 /content/server.log
```

---

## 四、国内 TensorRT 8 GPU 服务器部署参考（25 fps 满血版）

如果迁移到国内带 **TensorRT 8 + CUDA 11/12** 环境的云服务器（如 AutoDL、阿里云、腾讯云的 L4 / 3090 / 4090），[server.py](./server.py) 无需修改，只需做以下调整即可解锁 **25 fps 满速高清**：

1. **安装依赖与镜像下载权重**（无需 `cloudflared` 和 Google Drive）：
   ```bash
   pip install -U fastapi uvicorn wsproto pillow numpy filetype mediapipe polygraphy huggingface_hub onnxruntime-gpu
   pip install "cuda-python==12.8.0"

   git clone https://github.com/antgroup/ditto-talkinghead.git
   export HF_ENDPOINT=https://hf-mirror.com
   hf download digital-avatar/ditto-talkinghead --local-dir ./ditto-talkinghead/checkpoints
   ```

2. **使用 TensorRT 配置与满血参数启动**：
   ```bash
   python -u server.py \
     --host 0.0.0.0 \
     --port 8765 \
     --mode ditto \
     --token my-secret-token \
     --sampling-timesteps 10 \
     --overlap-v2 70 \
     --render-stride 1 \
     --jpeg-max-size 512 \
     --jpeg-quality 80 \
     --ditto-repo ./ditto-talkinghead \
     --cfg-pkl ./ditto-talkinghead/checkpoints/ditto_cfg/v0.4_hubert_cfg_trt_online.pkl \
     --data-root ./ditto-talkinghead/checkpoints/ditto_trt_Ampere_Plus
   ```
   - **L4 / 30系 / 40系（Ampere+）**：直接复用权重包自带的 `ditto_trt_Ampere_Plus`；
   - **T4 等老架构显卡**：需先在目标机器运行 `ditto-talkinghead/scripts/cvt_onnx_to_trt.py` 转换出本地 TensorRT engine；
   - **公网接入**：直接用服务器公网 IP（`http://<IP>:8765`）或 Nginx 反代配置 `wss://` 域名，在 App「数字人管理」填入即可。

---

## 五、后续视频通道演进方向：H.264 + 原生 `VideoToolbox`

当迁移到支持 25~40 fps 满血渲染的 TensorRT 8 GPU 后，如需进一步拉高画质（如 720p@25fps）并大幅压低带宽，**无需引入重型 WebRTC 或商业 RTC SDK**，只需把现有 WebSocket 的视频帧格式从 JPEG 升级为 **H.264**：

### 核心架构

- **视频通道**：服务端以零延迟配置（NVENC / `libx264 -tune zerolatency`）编为 H.264 流，通过现有 WebSocket 下发；客户端用系统原生 `VideoToolbox` 硬解 + `AVSampleBufferDisplayLayer` 渲染。
- **音频与打断**：完全复用现有 `AVAudioEngine` + VPIO 硬件 AEC + 关键词/自由打断 + 三套 TTS（Apple / 本地 MLX / 云端 TTS），**一行不改**。

### 核心收益

| 对比维度 | 相比当前 JPEG 方案 | 相比引入 WebRTC / 商业 RTC SDK |
| :--- | :--- | :--- |
| **App 包体增量** | 仍为 **0 MB**（纯系统框架） | 省去 5~150 MB 第三方库与编译维护 |
| **带宽与画质** | 带宽降 **3~5 倍**，720p@25fps 仅需 **~60 KB/s** | 同等极低码率 |
| **音频与 AEC** | 零影响 | 彻底避免 `RTCAudioSession` 抢占 `AVAudioSession` 导致回声或打断失效 |
| **硬件功耗与开源** | `VideoToolbox` 硬解功耗更低，画面更锐利 | 完全开源可控，无厂商账号与按分钟计费绑定 |

### 保证“秒打断、不花屏”的关键要点

1. **零 B 帧编码**：强制关闭 B 帧（`bf=0`、Baseline Profile），消除解码重排延迟；
2. **首帧与打断后强制 IDR**：每句 `clip` 开头或打断重开时第一帧必发带 SPS/PPS 的 IDR 关键帧（平时 GOP 设 0.5~1s），避免马赛克/绿屏；
3. **客户端即时清层**：打断瞬间调用 `AVSampleBufferDisplayLayer.flushAndRemoveImage()` 清空硬解缓冲，切回本地自然闭嘴人像底图，并重置 `CMTimebase` 音画时钟。

---

## 六、后续“活人感”与表情神态演进方向

行业头部 2D 实时数字人体验自然流畅的核心不是重型 3D 建模，而是 **「2D 实时说话驱动 + 预制状态短视频 + 实时情绪偏置 + 高情感语音」** 的工程组合。基于当前 Ditto 底座，可按以下三个高性价比方向渐进追平：

### 三项演进方向与收益对比

| 升级方向 | 预期观感提升 | 核心做法 | 主要收益与成本 |
| :--- | :---: | :--- | :--- |
| **1. 满帧率 + 高清编码** | **~60%** | 迁往国内 TensorRT 8 GPU（`--render-stride 1 --sampling-timesteps 10 --jpeg-max-size 512`），并结合第五节升级为 WebSocket H.264 + 原生 `VideoToolbox` | 摆脱 Colab 跨国隧道 `8.3 fps / 360px` 限制，解锁 `25 fps` 细腻口型、微表情过渡与自然头部摆动 |
| **2. 预制状态短视频（告别静态底图）** | **~25%** | 用图生视频基于同一角色底图预先生成 5~8 秒无缝循环短片：<br>- **`Listening / Idle`**：自然眨眼、呼吸、轻微偏头；<br>- **`Thinking / ToolCall`**：如戴耳机敲电脑、托腮思考等专属动作。<br>客户端在非说话态用原生 `AVPlayer` 本地循环播放，并与说话流平滑淡入淡出衔接（国内算力充裕时也可用 Ditto 静音微驱动维持 25fps 连续流） | **0 GPU 额外开销、0 远端下行流量**，彻底消除倾听与思考时的“静止照片”僵硬感 |
| **3. 实时情绪向量 + 高情感语音** | **~15%** | 服务端将客户端已下发的 WebSocket `expression` 消息真正映射至 Ditto `audio2motion` 的 8 维 `emo` 驱动参数（并联动 `drive_eye` / `overall_ctrl_info`），同时搭配情感起伏丰富的云端 TTS（如豆包 / MiniMax 等带气声、停顿、轻笑的音色） | 声学起伏越丰富，Audio2Motion 自动生成的挑眉、微笑、重音点头越自然，且无需增加客户端包体 |

### 停顿与句尾“防僵硬”连贯感要点

- **底层原理**：`HuBERT` 遇到绝对数学零静音（`0.0`）时特征完全平坦，模型倾向输出静止僵硬帧；而微弱声学扰动会诱发 `LMDM` 补出自然的微呼吸与头部惯性。
- **常见避坑**：**绝不要**直接往手机端播放的 TTS 音频里插入杂音——既损伤听感，且杂音幅值偏大时会被 `HuBERT` 误判为气声/辅音，导致没有声音时嘴巴仍在乱动。
- **轻量方案（纯服务端，零听感污染）**：仅在服务端喂给 Ditto 推理的句尾闭嘴静音段（约 `0.35~0.40s`）叠加极微弱 `-60 dB` 环境底噪（`std ≈ 0.001`，手机扬声器播出的仍是纯净原声），在句尾合嘴的同时保留一点头部自然惯性。
- **治本方案（零杂音、全程活人）**：将客户端双层视图的底层静态 JPG 升级为 5 秒无缝循环的「自然闭嘴 + 眨眼 + 微呼吸」本地短视频（`AVPlayer` 本地循环、0 GPU、0 流量），配合已落地的 `0.42s` 双层淡入淡出，实现说话与停顿/倾听之间的无缝“活人”衔接。
