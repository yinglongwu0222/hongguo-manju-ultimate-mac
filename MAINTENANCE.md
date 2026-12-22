# AI 极简维护手册（MAINTENANCE.md）

本项目专为「个人独立开发者 + AI 长期低成本维护」设计，零第三方 Swift 依赖。

## 变动场景速查表（遇到更新直接把对应文件丢给 AI）

| 变动场景 | 只需修改的文件 | 说明 |
| :--- | :--- | :--- |
| 红果漫剧发布新版 APK | **无需改代码** | 菜单栏点「从官网检查红果新版」或直接把新版 `.apk` 拖进观剧窗口 |
| 红果官网下载链接变化 | `Sources/HongguoManjuMac/Core/RuntimeConfig.swift`<br>`Sources/HongguoManjuMac/Core/APKUpdater.swift` | 修改 `officialAPKRedirectURL` 或版本号正则 |
| Google Android SDK / Emulator / ADB 命令变动 | `Sources/HongguoManjuMac/Core/AndroidCLIAdapter.swift` | 所有外部命令全部隔离在此文件 |
| Emulator gRPC 共享显存 / 硬件触控与按键协议变化 | `Sources/HongguoManjuMac/Stream/MetalMmapVideoClient.swift` | 对照 `$ANDROID_SDK_ROOT/emulator/lib/emulator_controller.proto` 同步字段 |
| Emulator gRPC 48kHz 立体声音频流协议变化 | `Sources/HongguoManjuMac/Stream/GrpcAudioClient.swift` | 对应 `EmulatorController/streamAudio` 与 `AVAudioEngine` 柔限幅增益 |
| `scrcpy-server` 升级导致粘贴/旋转通道变化（可选组件） | `Sources/HongguoManjuMac/Stream/ScrcpyAudioControlClient.swift` | 仅承担 `video=false, audio=false` 的控制粘贴辅助，缺失时可纯 gRPC 运行 |
| macOS 大版本更新导致窗口/全屏/Metal API 变化 | `Sources/HongguoManjuMac/UI/TheaterWindowView.swift`<br>`Sources/HongguoManjuMac/UI/MetalVideoCanvasView.swift` | 仅使用公开 AppKit / SwiftUI / MetalKit / AVFoundation 原生 API |

## 给 AI 的标准升级提示词

```text
请升级 hongguo-manju-ultimate-mac（v3.2 ProMotion 120Hz 零拷贝 Metal 单窗口原生版）：
1. 变更现象/报错：<粘贴运行日志或上游更新说明>
2. 约束：保持单窗口原生 macOS 体验、统一内存零拷贝 Metal 直出与零第三方 Swift 依赖，优先只在对应适配文件内修改，绝对不动用户 AVD userdata 账户数据。
3. 改完执行 `make install` 验证零警告编译并安装到 `/Applications/红果漫剧.app`。
```
