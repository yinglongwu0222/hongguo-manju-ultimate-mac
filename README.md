# 红果漫剧 macOS 原生专版（Apple Silicon 开源版 v3.2）

专为 Apple Silicon（M1 / M2 / M3 / M4）Mac 打造的**单一原生窗口「红果漫剧（`com.kylin.read`）」ProMotion 120Hz 零拷贝 Metal 客户端**。

## 核心特性（v3.2 ProMotion 零拷贝 + CAS 动漫锐化 + YouTube 响度校准）

- **ProMotion 120Hz 硬件 VSync 锁帧 + 统一内存零拷贝 Metal 渲染**：
  - `MTLBuffer(bytesNoCopy:)` 零拷贝直绑共享显存，配合 120Hz ProMotion DisplayLink 精准排帧（静止画面 0% GPU 功耗）；
  - 内置 5-tap **AMD FidelityFX CAS 对比度自适应锐化**（Metal 片元着色器实时执行，0% CPU 开销），让 900P/720P 漫剧线条与字幕媲美原画超清；
  - `/usr/bin/caffeinate -i -m -s` 禁用 macOS 45 秒 App Nap 降频 + 事件驱动状态监听（减少 90% 后台锁争抢）+ 红果全量 ARM64 `speed` 机器码预编译。
- **YouTube `-14 LUFS` 标准响度校准**：
  - 内核音量锁定 `15/15` 保留完整动态范围，客户端 gRPC 48kHz 声卡直采默认校准至 `-14.4 dBFS`（同系统音量下与 YouTube / B 站完全一致），并支持 50%–180% 实时滑动微调。
- **Mac 原生交互体验**：
  - 物理 1:1 触控板双指滑切 + 惯性投射、Mac 物理媒体键/AirPods 切集暂停、全屏 2 秒自动隐藏鼠标指针、竖屏 18:9 无黑边磁吸缩放、横屏 `←`/`→` 快退快进、老板键 `⌥⌘H` 一键静音秒藏、点红叉 0.1 秒极速待机；
  - `⌘Q` 及 macOS 关机/重启（`willPowerOff`）自动 `sync` 落盘 `/data` 登录态保险箱，账号永不丢失；启动静默检查官网新版并显示更新角标。

## 快速构建与安装

```bash
make install
open /Applications/红果漫剧.app
```

## 合规与 AI 维护

- MIT 开源，零第三方 Swift 依赖，仓库不含任何第三方 APK 或闭源镜像。
- AI 维护指南见 [MAINTENANCE.md](./MAINTENANCE.md)。
