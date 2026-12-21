# 红果漫剧 macOS 专用客户端（Apple Silicon 开源版）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**红果漫剧（`com.kylin.read`）原生桌面专用客户端**。

核心设计：**官方原版安卓 APK 做内核 × Apple Silicon 120Hz Metal ASG 零拷贝直出 × macOS 磨砂玻璃悬浮控剧条**。不改包、不重签名、不逆向任何接口，更新维护极轻。

## 核心特性（v0.2 极致丝滑版）

- **Apple Silicon 深度性能压榨**：
  - **零软编码直出**：默认由 M 芯片 Metal GPU 直接合成输出，彻底消除投屏软件编码卡顿；
  - **ASG 零拷贝显存通道**（`hw.gltransport = asg`）+ 关闭 `GLPipeChecksum` 校验开销；
  - **120Hz ProMotion 高刷支持**（`hw.lcd.vsync = 120`，可在设置中切换 120/90/60Hz）；
  - **自动禁用 GMS 后台常驻**（红果不依赖 Google 服务，显著降低 CPU 与发热）；
  - **ARM64 原生 AOT 预编译**（安装/升级 APK 后自动编译为原生 ARM64 机器码）。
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
# 编译并打包为原生「红果漫剧.app」
make app

# 启动应用
open dist/红果漫剧.app

# 可选：打包为 DMG 用于 GitHub Release 分发
make dmg
```

## 合规与开源声明

- 本项目以 **MIT License** 开源，**不包含、不分发**任何红果漫剧 APK 文件或 Google 闭源 SDK / 系统镜像。
- 仅提供本地运行环境编排与官方渠道安装引导，不绕过任何身份验证、DRM 或安全机制。

详见 AI 长期维护指南：[MAINTENANCE.md](./MAINTENANCE.md)。
