# AI 极简维护手册（MAINTENANCE.md）

本项目专为「个人独立开发者 + AI 长期低成本维护」设计，零第三方 Swift 依赖。

## 变动场景速查表（遇到更新直接把对应文件丢给 AI）

| 变动场景 | 只需修改的文件 | 说明 |
| :--- | :--- | :--- |
| 红果漫剧发布新版 APK | **无需改代码** | 菜单栏点「从官网检查红果新版」或直接把新版 `.apk` 拖进观剧窗口 |
| 红果官网下载链接变化 | `Sources/HongguoManjuMac/Core/RuntimeConfig.swift`<br>`Sources/HongguoManjuMac/Core/APKUpdater.swift` | 修改 `officialAPKRedirectURL` 或版本号正则 |
| Google Android SDK / Emulator / ADB 命令变动 | `Sources/HongguoManjuMac/Core/AndroidCLIAdapter.swift` | 所有外部命令全部隔离在此文件 |
| `scrcpy-server` 升级导致二进制帧头/控制消息变化 | `Sources/HongguoManjuMac/Stream/ScrcpyNativeSession.swift` | 对照上游 `DesktopConnection.java` / `Streamer.java` / `ControlMessageReader.java` 同步字节格式 |
| macOS 大版本更新导致窗口/全屏/手势 API 变化 | `Sources/HongguoManjuMac/UI/TheaterWindowView.swift`<br>`Sources/HongguoManjuMac/UI/VideoCanvasView.swift` | 仅使用公开 AppKit / SwiftUI / AVFoundation 原生 API |

## 给 AI 的标准升级提示词

```text
请升级 HongguoManjuMac（v1.0 单窗口原生版）：
1. 变更现象/报错：<粘贴运行日志或上游更新说明>
2. 约束：保持单窗口原生 macOS 体验与零第三方 Swift 依赖，优先只在对应适配文件内修改，不动用户数据目录。
3. 改完执行 `make install` 验证零警告编译并安装到 `/Applications/红果漫剧.app`。
```
