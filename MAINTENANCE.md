# AI 极简维护手册（MAINTENANCE.md）

本项目专为「个人独立开发者 + AI 长期低成本维护」设计。所有容易随上游变动的代码都做了强隔离。

## 文件职责速查表（遇到更新直接把对应文件丢给 AI）

| 变动场景 | 只需查看/修改的文件 | 备注 |
| :--- | :--- | :--- |
| 红果漫剧发布新版 APK | **无需改代码** | 直接在 App 内点「官网下载并升级」或拖入新版 `.apk` |
| 红果官网下载跳转链接或包名变化 | `Sources/HongguoManjuMac/Core/RuntimeConfig.swift`<br>`Sources/HongguoManjuMac/Core/APKUpdater.swift` | 修改 `officialAPKRedirectURL` 或版本号正则即可 |
| Google Android SDK / `emulator` / `adb` / `scrcpy` 命令行参数变化 | `Sources/HongguoManjuMac/Core/AndroidCLIAdapter.swift` | **所有外部命令调用全部集中在这一个文件里** |
| 升级 Android 镜像大版本（如 Android 14 → 15 / 16） | `Sources/HongguoManjuMac/Core/RuntimeConfig.swift`<br>`Sources/HongguoManjuMac/Core/AndroidCLIAdapter.swift` | 替换 `defaultSystemImage`（如 `system-images;android-35;google_apis;arm64-v8a`）并建新测试 AVD 验证 |
| macOS 大版本更新导致 SwiftUI / AppKit 警告或窗口行为变化 | `Sources/HongguoManjuMac/UI/*.swift`<br>`Sources/HongguoManjuMac/HongguoManjuApp.swift` | 仅使用公开原生 SwiftUI/AppKit API，零第三方 Swift 依赖 |

## 给 AI 的标准维护提示词模板

```text
请检查并更新 HongguoManjuMac 项目：
1. 现象/上游变更：<粘贴报错日志或新版 CLI 变更说明>
2. 约束：保持零第三方 Swift 依赖，只修改必要的适配层文件（优先 AndroidCLIAdapter.swift / RuntimeConfig.swift），不要改动用户数据存储路径。
3. 修改后执行 `make app` 验证编译打包通过。
```
