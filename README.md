# 红果漫剧 macOS 原生专版（Apple Silicon 开源版 v2.0）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**单一原生窗口「红果漫剧（`com.kylin.read`）」零压缩 Direct Metal 客户端**。

## 核心突破（v2.0 Direct Metal 零拷贝显存引擎）

- **零压缩、无损 1080P 原画（彻底告别 H.264 模糊与软编卡顿）**：
  - 彻底抛弃传统模拟器投屏的 H.264 软编码；
  - 通过 Google Emulator 官方本地 gRPC 共享显存通道（`ImageTransport.MMAP` + `RGBA8888`），将未压缩的 1080P 原画像素零拷贝送入 **Apple Metal `MTKView` 着色器**直出 Retina 屏（帧率提升近 2 倍，画面零压缩模糊）；
  - 音频与触控通道独立运行（`video=false`，0% 视频编码开销），48kHz 立体声直连 `AVAudioEngine`。
- **真·无敌全屏（竖屏保留「全屏观看」键 + 横屏零四面黑框）**：
  - 竖屏采用 `1080×2160 @ 420dpi`（18:9），原生视频下方始终清晰显示 **「全屏观看」** 按钮；
  - 点击「全屏观看」自动旋转并切入 **macOS 原生独立全屏空间**，Metal 片元着色器自动裁除安卓左右空黑边，**真 `1920×1080` 铺满整屏宽度**；按 **`⌘E`** 更可一键无黑边铺满 16:10 屏幕。
- **永不误退回安卓桌面（Kiosk 锁死红果）**：
  - 智能 `Esc`/右键返回 + 前台守护进程 + 禁用安卓谷歌搜索栏，无论按多少次返回都不会跳到安卓桌面。
- **永久记住登录账户**：
  - 退出软件自动 `adb shell sync` 落盘持久化 `/data` 镜像，账号、收藏、追剧进度永久不丢，并支持设置内一键备份账户数据。
- **官方原版图标 + 一键直达**：
  - 双击 `/Applications/红果漫剧.app` 直接进入剧场，无启动器中转、无第二窗口。

## 快速构建与安装

```bash
make install
open /Applications/红果漫剧.app
```

## 合规与 AI 维护

- MIT 开源，仓库不含任何第三方 APK 或闭源镜像。
- AI 维护指南见 [MAINTENANCE.md](./MAINTENANCE.md)。
