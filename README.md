# 红果漫剧 macOS 原生专版（Apple Silicon 开源版 v1.0）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**单一原生窗口「红果漫剧（`com.kylin.read`）」桌面客户端**。

彻底告别“点完启动器再弹模拟器窗口”的割裂感：
- **一键直达**：双击 `/Applications/红果漫剧.app` → 自动唤醒静默后台内核 → 在**同一个原生 macOS 窗口**里直接进入红果漫剧；
- **真正 macOS 原生全屏（16:9 零双黑边）**：采用标准 `1080×1920`（9:16 / 16:9）原生画布 + `1:1` 零缩水 24Mbps 原画流；点击剧内「全屏观看」自动切入 **macOS 原生独立全屏空间**铺满屏幕，按 `⌘E` 更可一键无黑边铺满 16:10 整屏；退出横屏自动回到竖屏小窗；
- **原生 M 芯片硬件渲染与音频**：纯 Swift 实现 **VideoToolbox 硬解 → Retina HiDPI `AVSampleBufferDisplayLayer`** 与 **`AVAudioEngine` 立体声输出**，零第三方 Swift 依赖，打包仅 1.1 MB；
- **登录态永久持久保留**：退出软件自动执行 `adb shell sync` 落盘与快速快照保存，登录账户、追剧进度与收藏永久不丢，并支持设置内一键备份账户数据；
- **MacBook 触控板原生手感**：双指上下轻滑 1:1 跟手切集，支持 `↑`/`↓` 切集、`Space` 暂停、`Esc`/右键返回、`⌘T` 置顶小窗、`⌘V` 秒贴验证码/搜索词。

## 快速构建与安装

```bash
# 编译并直接安装到系统 /Applications/红果漫剧.app
make install

# 启动（或在启动台 / Spotlight 搜索「红果漫剧」）
open /Applications/红果漫剧.app

# 可选：打包 DMG 用于 GitHub Release 分发
make dmg
```

## 架构概览（极简模块化，便于 AI 长期维护）

| 模块 | 文件 | 职责 |
| :--- | :--- | :--- |
| 单一剧场窗口 | `Sources/HongguoManjuMac/UI/TheaterWindowView.swift` | 自动启动过渡动画、自动隐藏顶栏、自动触发 macOS 原生全屏、拖拽 APK 升级 |
| 原生渲染与手势画布 | `Sources/HongguoManjuMac/UI/VideoCanvasView.swift` | `AVSampleBufferDisplayLayer` 画布、触控板双指 1:1 跟手滑动、键盘快捷键与剪贴板粘贴 |
| 纯 Swift 音视频与控制协议 | `Sources/HongguoManjuMac/Stream/ScrcpyNativeSession.swift` | `scrcpy-server` 5.1 二进制流直连、VideoToolbox H.264 硬解、48kHz PCM 音频、毫秒级触控通道 |
| 底层命令行唯一适配层 | `Sources/HongguoManjuMac/Core/AndroidCLIAdapter.swift` | 隔离全部 `emulator` / `adb` / `avdmanager` 调用（纯净 AOSP 14，零 Google 弹窗） |
| 官网 APK 检测升级 | `Sources/HongguoManjuMac/Core/APKUpdater.swift` | 从 `yuyuedushu.com` 官方分发源检查/下载原版 APK 并 `adb install -r` 无损覆盖升级 |

## 合规声明

- MIT 协议开源，仓库**不包含、不分发**任何红果漫剧 APK 或 Google 闭源镜像。
- 仅编排本地官方运行环境，不改包、不重签名、不逆向任何私有接口或加密协议。

详见 AI 维护指南：[MAINTENANCE.md](./MAINTENANCE.md)。
