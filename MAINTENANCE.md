# 开发与维护指南

适用于红果漫剧 Mac 客户端 v3.4.0。主程序是 SwiftPM 可执行目标 `HongguoManjuMac`，音频处理位于本地 C 目标 `AudioDSP`。没有外部 Swift 包依赖。运行时使用本机 Android SDK、专用 AVD 和 scrcpy。

## 改动位置速查

下表中的 Swift 路径相对于 [Sources/HongguoManjuMac](./Sources/HongguoManjuMac)。

| 场景 | 从哪里开始 | 检查重点 |
| --- | --- | --- |
| 官网 APK 下载或版本识别异常 | `Core/APKUpdater.swift`、`Core/RuntimeConfig.swift` | 官网跳转、文件名版本解析、缓存。只更新 APK 时可直接用 `⌘U` 或拖入官方 APK。 |
| 启动、音量、横屏或首页返回异常 | `Core/AndroidCLIAdapter.swift` | AVD 名称、设备序列号、媒体音量读回、WindowManager 的焦点和旋转字段 |
| 待机、退出、音频切换或重连 | `Core/HongguoController.swift`、`HongguoManjuApp.swift` | 旧会话的回调和延迟任务、活动断言、系统休眠及退出时的数据同步 |
| 视频传输、键盘与触摸 | `Stream/MetalMmapVideoClient.swift`、`Stream/StreamSocket.swift` | HTTP/2 分帧、图像大小、共享映射生命周期和输入流 |
| 横屏 1080P 快捷选择 | `Core/PlaybackQuality.swift`、`Core/HongguoController.swift` | 检查播放器焦点、归一化坐标和多个清晰度标签，避免无条件点击 |
| 颜色、缩放、裁切或点按偏移 | `UI/MetalVideoCanvasView.swift` | 纹理槽、像素坐标、旋转与触控反向映射、跨屏幕缩放倍率 |
| 混音直连、粘贴或强制旋转 | `Stream/ScrcpyAudioControlClient.swift` | 本机 scrcpy 与 server 版本、音频和控制套接字的握手顺序、临时转发清理 |
| 备用音频中断 | `Stream/GrpcAudioClient.swift` | 模拟器 `streamAudio` 协议和 PCM 数据边界 |
| 设备切换、音量、缓冲与断音 | `Stream/AudioOutput.swift`、[Sources/AudioDSP](./Sources/AudioDSP) | 输出设备重建、独立缓冲区、读写位置、插值、淡入淡出与限幅 |
| 配置兼容、快捷键和设置 | `Core/RuntimeConfig.swift`、`UI/SettingsSheet.swift`、`UI/TheaterWindowView.swift`、`UI/MenuBarView.swift` | 兼容旧配置，保持界面文案、快捷键和实际行为一致 |

## 音视频链路

### 视频

1. 模拟器通过 `streamScreenshot` 将 RGBA8888 画面写入共享映射。协议字段以所用 SDK 的 `emulator/lib/emulator_controller.proto` 为准。
2. 收到有效帧后复制到最多三个 Metal 纹理槽之一。正在显示或 GPU 仍在读取的槽不能被覆盖。新画面优先，避免积压旧帧。
3. 根据实际输出像素选择采样方式。原尺寸对齐像素中心，小窗使用面积采样，放大使用带边界限制的 Catmull–Rom 插值。锐化使用局部亮度差，并限制在相邻亮度范围内。
4. 比较画质时固定剧集、剧内清晰度、窗口尺寸和显示器。默认 `1080×2160` 指模拟器画布，具体视频分辨率由红果应用决定。屏幕刷新率也不能代表片源帧率。

### 音频

- 优先通过 scrcpy 的 `audio_source=output`、`audio_codec=raw`、`video=false` 接收 Android 混音。备用路径使用模拟器的 `streamAudio`。两条路径输出 48 kHz 双声道 S16 PCM，同一时间只让当前来源写入。
- `AudioOutput` 为每个输出会话创建缓冲区。直连和备用通道的基础缓冲目标分别是 3,840 帧（80 ms）和 4,224 帧（88 ms）。启动或缓冲接近耗尽时，额外预留 2,304 帧（48 ms），稳定 20 秒后用采样时钟微调逐步消化余量。渲染时还会根据设备一次请求的帧数调整，蓝牙和硬件输出另有延迟。
- `AVAudioSourceNode` 调用 C11 的 `hg_render`。单个生产者写入环形缓冲区，单个音频回调读取。保持实时回调内无阻塞锁、动态分配、网络请求和日志写入。切换输出设备时重建播放链路，旧回调释放前保留它所引用的缓冲区。

## 如何看运行日志

在「设置 → 运行日志」连续观察同一段正常播放的视频，再检查暂停、切集或蓝牙切换前后的变化。不同会话的计数可能重置。

| 指标 | 如何解读 |
| --- | --- |
| 画布 | 当前收到的图像宽高。检查变更档位后是否重启了内核。 |
| 画面呈现与替换 | 呈现包含界面重绘。替换计数可包括绘制前被新帧取代、没有空槽、帧无效或 GPU 错误。偶发变化不能直接判定片源丢帧。 |
| 音频路径与缓冲 | 先区分 Android 混音直连和模拟器备用通道。观察缓冲是否总在降低，或长期超过目标。 |
| 欠载 | 回调没有足够采样，会淡出并等待重新预缓冲。若连续播放时反复增加，检查上游供给和系统负载。 |
| 重同步 | 积压过多时淡出、跳过旧数据再淡入。频繁增加时检查音频路由变化、设备回调和上游时钟。 |

## 验证和打包

使用 Apple Silicon Mac 和带 Swift 6 的 Xcode。在项目根目录执行以下命令。

```bash
swift test
make app
open "dist/红果漫剧.app"
```

[测试目录](./Tests/HongguoManjuMacTests)包含独立于正式账户的回归用例。打开构建好的 App 会使用本机专用 AVD，请先退出同名旧版本。发布前还应在实际窗口检查以下场景。

- 冷启动、进入待机、快速唤醒、退出再打开。确认退出后专用 QEMU 已停止，其他 Android 设备不受影响。
- 同一段对白连续播放，检查开始、暂停、切集、调节音量和更换音频设备时的声音。分别验证直连及备用路径。
- 对比默认画布和另一档画布。检查小窗字幕、全屏线条、切换外接显示器、旋转后点击、选集抽屉和 `⌘E` 三种取景方式。
- 验证旧配置可读取。不要为排查问题而清除用户的虚拟设备、登录数据或快照。备份镜像和日志中的个人内容都应留在本机。

公开发布使用项目生成的图标。先核对脚本默认版本、README 与更新日志，再构建发布包。

```bash
PUBLIC_RELEASE=1 VERSION=3.4.0 make dmg
codesign --verify --deep --strict "dist/红果漫剧.app"
hdiutil verify "dist/HongguoManjuMac-3.4.0-arm64.dmg"
shasum -a 256 "dist/HongguoManjuMac-3.4.0-arm64.dmg"
```

上述签名检查用于验证本地签名完整性，发布包未经 Apple 公证。发布前确认不包含本机缓存、账户镜像、私人图标、APK 或 Android 系统镜像。分发时遵守[非商用许可](./LICENSE)。
