# 红果漫剧 macOS 专用客户端（Apple Silicon 开源版）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**红果漫剧（`com.kylin.read`）原生桌面专用客户端**。

核心设计：**官方原版安卓 APK 做内核 × Apple Silicon 120Hz Metal ASG 零拷贝直出 × macOS 磨砂玻璃悬浮控剧条**。不改包、不重签名、不逆向任何接口，更新维护极轻。

## 核心特性（v0.2 极致丝滑版）

- **Apple Silicon 深度性能与稳定压榨**：
  - **纯净 AOSP Android 14 ARM64 内核**（`system-images;android-34;default;arm64-v8a`）：原生支持 macOS Metal GLES 3.0 加速，彻底消除 Google Play Services 弹窗与后台寄生占用；
  - **零软编码直出**：默认由 M 芯片 Metal GPU 直接合成输出，彻底消除投屏软编码卡顿；
  - **无打孔全面屏**：纯平 720×1600 无边框/无挖孔显示 + 现代全面屏手势条；
  - **ARM64 原生 AOT 预编译** + **6GB 零 Swap 内存配额**。
- **macOS 剧场式极简界面 + 悬浮玻璃控制条**：
  - 进入剧场后主控台自动退隐，桌面上仅保留**红果画面 + 不抢焦点的 macOS 磨砂玻璃悬浮控制条**；
  - 全部技术依赖与日志收纳于设置抽屉，日常零打扰。
- **为刷漫剧定制的快捷键与菜单栏控制**：
  - `⌘⇧L`：进入 / 切回红果剧场
  - `⌘↑` / `⌘↓`：上一集 / 下一集
  - `⌘P`：暂停 / 播放
  - `⌘[`：返回上一页
  - `⌘R`：切换竖屏 / 横屏
  - `⌘T`：切换悬浮小窗置顶（小窗模式下）
  - `⌘U`：检查官网红果漫剧最新版本
- **极简更新与零数据丢失**：
  - 支持直接检测官网（`yuyuedushu.com`）最新官方原版 APK 并一键 `adb install -r` 无损覆盖升级；
  - 支持将本地 `.apk` 直接拖进窗口安装；
  - 客户端本体（`红果漫剧.app`）与 SDK、AVD 数据、APK 缓存完全分离。

## 快速构建与运行

系统要求：Apple Silicon Mac（M1 及以上）、macOS 14+、Xcode / Swift 6、Homebrew。

```bash
# 编译并安装到系统 /Applications/红果漫剧.app
make install

# 启动应用
open /Applications/红果漫剧.app

# 可选：打包为 DMG 用于 GitHub Release 分发
make dmg
```

## 合规与开源声明

- 本项目以 **MIT License** 开源，**不包含、不分发**任何红果漫剧 APK 文件或 Google 闭源 SDK / 系统镜像。
- 仅提供本地运行环境编排与官方渠道安装引导，不绕过任何身份验证、DRM 或安全机制。

详见 AI 长期维护指南：[MAINTENANCE.md](./MAINTENANCE.md)。
