# 开发与维护指南

适用于红果漫剧 Mac 客户端 v3.6.0。主程序是 SwiftPM 可执行目标 `HongguoManjuMac`，音频处理位于本地 C 目标 `AudioDSP`。没有外部 Swift 包依赖。运行时使用本机 Android SDK、专用 AVD 和 scrcpy。

## 改动位置速查

下表中的 Swift 路径相对于 [Sources/HongguoManjuMac](./Sources/HongguoManjuMac)。

| 场景 | 从哪里开始 | 检查重点 |
| --- | --- | --- |
| 官网 APK 下载或版本识别异常 | `Core/APKUpdater.swift`、`Core/RuntimeConfig.swift` | 官网跳转、文件名版本解析、缓存。只更新 APK 时可直接用 `⌘U` 或拖入官方 APK。 |
| 启动、音量、横屏或首页返回异常 | `Core/AndroidCLIAdapter.swift` | AVD 名称、设备序列号、媒体音量读回、WindowManager 的焦点和旋转字段 |
| 主窗口关闭、待机、退出 | `HongguoManjuApp.swift`、`Core/HongguoController.swift`、`Core/EmulatorShutdown.swift` | 关闭行为偏好、AppKit 延迟退出、专用设备校验、数据同步和进程回收 |
| 首屏、旋转、休眠和重连 | `Core/HongguoController.swift`、`UI/TheaterWindowView.swift` | 首帧显示、原生全屏通知、旧会话的回调和延迟任务、系统活动断言 |
| Mac 原生输入法、软键盘隐藏与按键路由 | `Core/TextInputRouter.swift`、`UI/MetalVideoCanvasView.swift`、`UI/TheaterWindowView.swift`、`Core/AndroidCLIAdapter.swift` | `NSTextInputClient` 预编辑与候选词定位、ASCII 直注与非 ASCII 剪贴板粘贴、`hw.keyboard.lid=no`、`show_ime_with_hard_keyboard=0` 与 `dumpsys input_method` 焦点识别 |
| 视频传输、键盘与触摸 | `Stream/MetalMmapVideoClient.swift`、`Stream/StreamSocket.swift` | HTTP/2 分帧、图像大小、共享映射生命周期和输入流 |
| 横屏 1080P 快捷选择 | `Core/PlaybackQuality.swift`、`Core/HongguoController.swift` | 检查播放器焦点、归一化坐标和多个清晰度标签，避免无条件点击 |
| 首次全屏、颜色、缩放或点按偏移 | `UI/MetalVideoCanvasView.swift` | Metal 预热、全黑帧保护、绘制队列、旋转与触控反向映射、跨屏幕缩放倍率 |
| 混音直连、粘贴或强制旋转 | `Stream/ScrcpyAudioControlClient.swift` | 本机 scrcpy 与 server 版本、音频和控制套接字的握手顺序、临时转发清理 |
| 备用音频中断 | `Stream/GrpcAudioClient.swift` | 模拟器 `streamAudio` 协议和 PCM 数据边界 |
| 设备切换、音量、缓冲与断音 | `Stream/AudioOutput.swift`、[Sources/AudioDSP](./Sources/AudioDSP) | 输出设备重建、独立缓冲区、读写位置、插值、淡入淡出与限幅 |
| 配置兼容、快捷键和设置 | `Core/RuntimeConfig.swift`、`UI/SettingsSheet.swift`、`UI/TheaterWindowView.swift`、`UI/MenuBarView.swift` | 兼容旧配置，保持界面文案、快捷键和实际行为一致 |

## 关闭、退出和待机

- `RuntimeConfig.BackgroundPolicy` 控制自动待机。隐藏或最小化延迟 1 秒，完全遮挡默认延迟 5 秒。取消遮挡、恢复窗口、启动新会话和退出会取消未执行的任务。切换全屏、安装 APK、备份期间避免自动暂停，操作完成后重新检查。仅切换键盘焦点不会触发待机。
- 默认策略在自动待机 10 分钟后复用 `EmulatorShutdown` 同步并停止专用模拟器。若恢复或退出刚好遇到关机，等待同一任务完成。手动待机和关窗待机保留虚拟机。选择「继续播放」时不自动暂停。

- 主窗口红色关闭按钮和 `⌘W` 由 `windowShouldClose` 处理。默认行为是请求退出。若用户在「窗口」里选择关窗待机，则走 `enterStandby()`。`⌘Q` 和菜单中的退出命令始终请求退出。
- 旧版把关窗待机作为默认值，无法区分偏好与默认设置。加载没有 `closeBehaviorVersion` 的旧配置时，默认改为关窗退出。用户在新版中重新选择待机后，后续加载会保留这个选择。
- 正常退出时先隐藏应用、停止音视频，再由 `EmulatorShutdown` 在后台核对专用 AVD 名称。若设备已暂停，先短暂恢复以便同步数据，再请求关闭。AppKit 通过 `.terminateLater` 等待清理完成。进程回收应有时间上限，并限定在本用户的目标实例，避免影响其他设备。
- `⇧⌘H` 主动进入待机。核对专用设备后暂停虚拟机，保留其内存。点击程序坞图标恢复时，先等未完成的待机任务结束，再恢复设备并重连画面和声音。

## 音视频链路

### 启动与旋转

- 新装默认 2 核、2560 MB、900×1800 和 60 Hz。升级读取原有配置。「使用推荐配置」只改核心数、内存和画布。检查待机恢复、输入和滚动时均保留 60 Hz，实际视频帧率以片源为准。

- 专用 AVD 里的 `/data/local/tmp/hongguo-display-v36` 标记用于跳过重复的显示与输入法配置（含 `show_ime_with_hard_keyboard=0` 与停用 `com.android.inputmethod.latin`）。修改这些配置时一并检查标记版本。核实显示设置时要区分物理尺寸和 Android 的临时覆盖值。
- 通过 Android 的 MAIN 和 LAUNCHER 启动红果。窗口交接期间，`mCurrentFocus` 可能暂时为空，`mCurrentRotation` 仍有效。单独读取旋转状态，避免只因焦点丢失就重新启动红果。

- 首次连接时先看 `dumpsys window displays` 的焦点，启动器和开屏页最多等待约 8 秒。遇到系统对话框立即结束焦点检查。随后仅对共享缓冲区的空白画面短暂等待，重连时跳过。点击后的前两次旋转检查同样只查显示信息，弹窗和首页判断仍用完整窗口信息。
- 仅在安装或更新 APK 后请求 Android 为主程序执行 `speed` 编译。管理页显示设备实际报告的结果。安装结束时要核对包名和版本，通过后再原子替换缓存。

### 视频

启动期间在后台提前准备两个纹理槽，并用离屏目标试绘。不要让预热结果覆盖已连接的新会话。切换方向时短暂保留上一帧，过滤播放器交接时的全黑画面。保护必须有时限，确保正片中的暗场、渐隐和真正的黑场能正常显示。

1. 模拟器通过 `streamScreenshot` 将 RGBA8888 画面写入共享映射。协议字段以所用 SDK 的 `emulator/lib/emulator_controller.proto` 为准。
2. 帧尺寸相符且没有待呈现帧或旋转过渡时，先比较中间行，不同则直接更新，相同则逐行核实全部像素。相同画面无需再上传。新画面复制到最多三个 Metal 纹理槽之一。正在显示或 GPU 仍在读取的槽不能被覆盖。新画面优先，避免积压旧帧。
3. 根据实际输出像素选择采样方式。原尺寸对齐像素中心，小窗使用面积采样，放大使用带边界限制的 Catmull–Rom 插值。锐化使用局部亮度差，并限制在相邻亮度范围内。
4. `MTKView` 保持手动绘制。新帧、窗口变化、黑帧保护到期和绘制失败驱动后续绘制。主线程读取窗口状态和目标尺寸，渲染队列负责等待 `CAMetalLayer.nextDrawable()` 并提交绘制。连续缩放时合并请求，结束时即使播放器已暂停也要按新尺寸重绘。
5. 比较画质时固定剧集、剧内清晰度、窗口尺寸和显示器。默认 `900×1800` 指模拟器画布，具体视频分辨率由红果应用决定。屏幕刷新率也不能代表片源帧率。

### 音频

- `⇧⌘M` 只切换 Mac 客户端的静音状态，保留「播放」页的相对音量。检查切换耳机及重连后是否仍按当前静音状态输出。
- 优先通过 scrcpy 的 `audio_source=output`、`audio_codec=raw`、`video=false` 接收 Android 混音。备用路径使用模拟器的 `streamAudio`。两条路径输出 48 kHz 双声道 S16 PCM，同一时间只让当前来源写入。
- `AudioOutput` 为每个输出会话创建缓冲区。直连和备用通道的基础缓冲目标分别是 3,840 帧（80 ms）和 4,224 帧（88 ms）。启动或缓冲接近耗尽时，额外预留 2,304 帧（48 ms），新建通道后保留 32 秒，覆盖首页加载和首次横屏，后续遇到缓冲不足时保护 20 秒。稳定后通过微调采样时钟逐步消化余量。渲染时还会根据设备一次请求的帧数调整，蓝牙和硬件输出另有延迟。
- `AVAudioSourceNode` 调用 C11 的 `hg_render`。单个生产者写入环形缓冲区，单个音频回调读取。保持实时回调内无阻塞锁、动态分配、网络请求和日志写入。切换输出设备时重建播放链路，旧回调释放前保留它所引用的缓冲区。

## 如何查看播放诊断

按 `⌘,` 打开设置，选择「诊断」。先连续观察同一段正常播放的视频，再检查暂停、切集或蓝牙切换前后的变化。不同会话的计数可能重置。

| 指标 | 如何解读 |
| --- | --- |
| CPU 和内存 | 仅在「诊断」打开时使用 `Core/PlaybackResources.swift` 读取当前客户端及其启动的 QEMU 的 `proc_pid_rusage`。以两个样本的 CPU 时间差除以同单位的经过时间，100% 为单核。内存合计取 `ri_phys_footprint`，与 Android 配置容量或 RSS 口径不同。复用外部启动的模拟器时不显示合计。 |
| 绘制帧率与重复帧 | 统计 Metal 实际呈现和完全相同的帧。画面静止时每秒绘制 0 帧是正常的。 |
| 画布 | 当前收到的图像宽高。检查变更档位后是否重启了内核。 |
| 画面呈现与替换 | 呈现包含界面重绘。替换计数可包括绘制前被新帧取代、没有空槽、帧无效或 GPU 错误。偶发变化不能直接判定片源丢帧。 |
| 音频路径与缓冲 | 先区分 Android 混音直连和模拟器备用通道。观察缓冲是否总在降低，或长期超过目标。 |
| 欠载 | 回调没有足够采样，会淡出并等待重新预缓冲。若连续播放时反复增加，检查上游供给和系统负载。 |
| 重同步 | 积压过多时淡出、跳过旧数据再淡入。频繁增加时检查音频路由变化、设备回调和上游时钟。 |

## 验证和打包

使用 Apple Silicon Mac 和带 Swift 6 的 Xcode。在项目根目录执行以下命令。

```bash
swift test
swift test -c release
make app
open "dist/红果漫剧.app"
```

[测试目录](./Tests/HongguoManjuMacTests)包含独立于正式账户的回归用例。打开构建好的 App 会使用本机专用 AVD，请先退出同名旧版本。发布前还应在实际窗口检查以下场景。

- 先完全退出，再冷启动。第一次看到剧内「全屏观看」就进入横屏，记录从点击到出现正片的时间，观察是否出现全黑、画面侧转或明显停顿。再退出和重进全屏，比较两次表现。另测暗场、暂停画面和快速切换。
- 在启动中、普通窗口和原生全屏下分别验证红色关闭按钮、`⌘W` 和 `⌘Q`。默认设置下只操作一次，确认窗口消失，随后客户端与专用 QEMU 均退出，其他 Android 设备不受影响。
- 隐藏、最小化、短时和持续完全遮挡，核对专用 AVD 的状态及恢复后的画面与音频。测试自动待机超时后的退出和重新打开、关机中途恢复窗口以及选择继续后台播放。
- 将关闭行为改为待机，验证关窗和 `⇧⌘H` 都能隐藏窗口并停止播放。检查从程序坞快速恢复、待机中退出、退出后重新打开。最后恢复测试前的设置。
- 同一段对白连续播放，检查开始、暂停、切集、`⇧⌘M` 静音和恢复、调节音量以及更换音频设备时的声音。分别验证直连及备用路径。
- 对比默认画布和另一档画布。检查小窗字幕、全屏线条、切换外接显示器、旋转后点击、选集抽屉和 `⌘E` 三种取景方式。
- 验证旧配置可读取。不要为排查问题而清除用户的虚拟设备、登录数据或快照。备份镜像和日志中的个人内容都应留在本机。

公开发布使用项目生成的图标。先核对脚本默认版本、README 与更新日志，再构建发布包。

```bash
PUBLIC_RELEASE=1 VERSION=3.6.0 make dmg
codesign --verify --deep --strict "dist/红果漫剧.app"
hdiutil verify "dist/HongguoManjuMac-3.6.0-arm64.dmg"
shasum -a 256 "dist/HongguoManjuMac-3.6.0-arm64.dmg"
```

上述签名检查用于验证本地签名完整性，发布包未经 Apple 公证。发布前确认不包含本机缓存、账户镜像、私人图标、APK 或 Android 系统镜像。分发时遵守[非商用许可](./LICENSE)。
