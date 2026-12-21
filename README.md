# 红果漫剧 macOS 专用客户端（Apple Silicon 开源版）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**红果漫剧（`com.kylin.read`）原生桌面专用客户端**。

核心设计：**官方原版安卓 APK 做内核 × Apple Silicon ARM64 原生硬件虚拟化 × Metal 纯净 Mac 窗口展示**。不改包、不重签名、不逆向任何接口，且与数据完全分离，更新维护极轻。

## 核心特性

- **真正专属于红果漫剧**：一键启动直达 `com.kylin.read`，跳过安卓桌面与多余系统界面。
- **Apple Silicon 原生加速**：ARM64-on-ARM64 硬件虚拟化 + Metal GPU 加速 + 安装后自动执行 `dexopt` ARM64 原生预编译（`speed-profile`），减少滑动卡顿。
- **纯净 Mac 窗口体验**：默认后台静默跑内核、前台以 Metal 独立窗口呈现红果画面（支持 60fps、Opus 低延迟音频转发、无边框、摸鱼置顶小窗与防息屏）；同时保留「原生内核直显」备选模式。
- **为刷漫剧定制的快捷键与菜单栏控制**：
  - `⌘⇧L`：一键启动 / 切回红果漫剧
  - `⌘↑` / `⌘↓`：上一集 / 下一集
  - `⌘P`：暂停 / 播放
  - `⌘[`：返回上一页
  - `⌘R`：一键切换竖屏 / 横屏
  - `⌘T`：一键开启 / 取消置顶小窗
  - `⌘U`：检查官网红果漫剧最新版本
- **极简更新与零数据丢失**：
  - 支持直接检测官网（`yuyuedushu.com`）最新官方原版 APK 并一键 `adb install -r` 覆盖升级，保留全部登录状态与追剧数据；
  - 支持将本地 `.apk` 直接拖进客户端窗口覆盖安装；
  - 客户端本体（`红果漫剧.app`）与 Android SDK、虚拟设备数据、APK 缓存完全分离。

## 架构概览

| 层级 | 组件 | 说明 |
| :--- | :--- | :--- |
| Mac 客户端壳 | SwiftUI + AppKit (`Sources/HongguoManjuMac`) | 原生 ARM64 极简控制中心、菜单栏快捷控制、快捷键、官网 APK 检测更新 |
| 画面展示层 | Metal 独立窗口 (`scrcpy` / SDL3 Metal) | 隐藏安卓桌面与开发栏，支持置顶、无边框、60fps 与实时音频 |
| 运行内核 | Google ARM64 Android Emulator + Android 14 ARM64 | 仅使用官方公开工具与 ARM64 硬件虚拟化 |
| 业务应用 | 官方原版红果漫剧 APK (`com.kylin.read`) | 不内置在开源仓库中，首次启动由用户从官网或本地导入 |

## 快速构建与运行

系统要求：Apple Silicon Mac（M1 及以上）、macOS 14+、Xcode / Swift 6、Homebrew。

```bash
# 1. 编译并打包为可双击运行的原生「红果漫剧.app」
make app

# 2. 打开应用
open dist/红果漫剧.app

# 3. 可选：打包为用于 GitHub Release 分发的 DMG
make dmg
```

首次打开后，若本机尚未安装 OpenJDK 17、Android ARM64 引擎或 `scrcpy`，直接点击主界面的**「一键启动红果漫剧」**或**「一键补全缺失环境」**即可自动完成配置。

## 合规与开源声明

- 本项目以 **MIT License** 开源，**不包含、不分发**任何红果漫剧 APK 文件或 Google 闭源 SDK / 系统镜像。
- 应用仅提供本地运行环境编排与官方渠道安装引导，不绕过任何身份验证、DRM 或应用安全机制。
- “红果漫剧”及相关商标与内容版权归原权利人所有。

## AI 长期维护指南

本项目专门按“单人 + AI 极低成本维护”进行了模块化拆分，详见 [MAINTENANCE.md](./MAINTENANCE.md)。
