# 红果漫剧 macOS 原生专版（Apple Silicon 开源版 v3.0）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**单一原生窗口「红果漫剧（`com.kylin.read`）」统一内存零拷贝 Metal 客户端**。

## 核心架构（v3.0 Unified Memory 零拷贝 Metal + gRPC 声卡直出）

- **真·统一内存零拷贝 Metal 渲染（0% H.264 压缩模糊 + 0.00ms CPU 显存拷贝）**：
  - 通过 Google Emulator 官方本地 gRPC 共享显存（`ImageTransport.MMAP` + `RGBA8888`），直接将共享内存页绑定为 Apple Silicon **`MTLBuffer(bytesNoCopy:)` + `MTLTexture`**，Metal GPU 直接零拷贝采样渲染，彻底消除 CPU `memcpy` 与视频压缩发糊。
  - 无头 ARM64 内核由 `/usr/bin/caffeinate -i -m -s` 护航，**彻底杜绝 macOS 45 秒后 App Nap 后台降频掉帧**；默认分配 **8 核 + 6GB 内存**。
- **原生满格立体声音量（修复音量偏小 + 零捕获延迟）**：
  - 启动时自动将内核 `STREAM_MUSIC` 校准至 `15/15` 满格（相比默认 `5/15` 提升 **+35 dB**，与 Mac 原生视频音量 1:1 一致）；
  - 全新 [GrpcAudioClient.swift](Sources/HongguoManjuMac/Stream/GrpcAudioClient.swift) 直采虚拟声卡 48kHz 立体声 PCM 送入 `AVAudioEngine`，并支持设置页 80%–150% 柔限幅响度增益。
- **真·无敌全屏（三档 18:9 均保留「全屏观看」键 + 横屏零四面黑框）**：
  - `900×1800`（默认高帧均衡）/ `1080×2160`（无损原画）/ `720×1440`（60FPS 极速）三档 18:9 分辨率全部保留剧内 **「全屏观看」** 按钮；
  - 点击自动切入 **macOS 原生独立全屏空间**，Metal 着色器自动裁除安卓左右留白并 1:1 映射硬件触控（`streamInputEvent`）；按 **`⌘E`** 可一键零黑边铺满 16:10 屏幕。
- **0.1 秒秒开待机 + 永不掉登录 + 永不误退安卓桌面**：
  - 点红叉关闭窗口自动静音暂停、进入极速待机，再点程序坞图标 **0.1 秒秒开**；
  - 按 **`⌘Q`** 彻底退出时自动执行 `adb shell sync` 落盘持久化 `/data` 镜像，账号、收藏、观看进度永久保留；
  - 弹窗感知智能 `Esc` + 250ms 前台守护 + 禁用安卓谷歌搜索栏，无论按多少次返回绝不退回安卓桌面。

## 快速构建与安装

```bash
make install
open /Applications/红果漫剧.app
```

## 合规与 AI 维护

- MIT 开源，零第三方 Swift 依赖，仓库不含任何第三方 APK 或闭源镜像。
- AI 维护指南见 [MAINTENANCE.md](./MAINTENANCE.md)。
