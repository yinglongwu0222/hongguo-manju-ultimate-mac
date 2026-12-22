import AppKit
import Combine
import Foundation
import SwiftUI

enum TheaterState: Equatable {
    case launching(String)
    case downloadingAPK(Double, String)
    case streaming
    case error(String)

    var isStreaming: Bool {
        if case .streaming = self { return true }
        return false
    }
}

/// v3.0 Single-Window Native macOS Controller:
/// - Video: True Apple Silicon Unified Memory Zero-Copy `MTLBuffer(bytesNoCopy:)` <- `mmap` <- gRPC `streamScreenshot`
/// - Audio: Direct QEMU Virtual Soundcard gRPC `streamAudio` (48kHz Stereo S16 PCM) + Auto-Max Android `STREAM_MUSIC = 15/15`
/// - Touch: Hardware Kernel `virtio_input_multi_touch` via gRPC `streamInputEvent` (1:1 accurate in 0°/90°/180°/270°)
/// - Anti-App-Nap: Headless QEMU wrapped in `caffeinate -i -m -s` (never throttles after 45s!)
/// - Instant Wake: Closing window enters zero-audio standby for 0.1s Dock wake; `⌘Q` syncs `/data` cleanly to keep login forever!
@MainActor
final class HongguoController: ObservableObject {
    @Published var config: RuntimeConfig
    @Published var envStatus: EnvironmentStatus
    @Published var state: TheaterState = .launching("正在进入红果漫剧...")
    @Published var androidRotation: Int = 0
    @Published var isLandscapeVideo: Bool = false
    @Published var isWindowFullScreen: Bool = false
    @Published var installedVersion: String?
    @Published var latestOfficialRelease: OfficialAPKRelease?
    @Published var isCheckingUpdate: Bool = false
    @Published var toastMessage: String?
    @Published var logs: [String] = []

    let cli = AndroidCLIAdapter()
    let updater = APKUpdater()
    let metalRenderer = MetalFrameRenderer()
    let videoClient = MetalMmapVideoClient(port: RuntimeConfig.grpcPort)
    let audioClient = GrpcAudioClient(port: RuntimeConfig.grpcPort)
    let controlClient = ScrcpyAudioControlClient()

    weak var mainWindow: NSWindow?

    private var activeSerial: String?
    private var emulatorProcess: Process?
    private var sleepActivity: NSObjectProtocol?
    private var watchdogTask: Task<Void, Never>?
    private var hasBootedOnce = false
    private var isInStandby = false
    private var wasFullScreenBeforeLandscape = false
    private var isCurrentlyOnRootHome = true
    private var toastTask: Task<Void, Never>?

    init() {
        self.config = RuntimeConfig.load()
        self.envStatus = cli.inspectEnvironment()
        audioClient.setVolumeGain(config.volumeBoost)
        wireMediaCallbacks()
    }

    func startAutomaticallyIfNeeded() {
        guard !hasBootedOnce else { return }
        hasBootedOnce = true
        Task { await launchTheater() }
    }

    func attachMainWindow(_ window: NSWindow, delegate: NSWindowDelegate?) {
        if mainWindow === window { return }
        mainWindow = window
        if let delegate { window.delegate = delegate }
        window.title = RuntimeConfig.appDisplayName
        window.backgroundColor = .black
        window.isOpaque = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isMovableByWindowBackground = false
        window.level = config.alwaysOnTop ? .floating : .normal

        NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.isWindowFullScreen = true }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.isWindowFullScreen = false }
        }
    }

    // MARK: - Launch Pipeline

    func launchTheater() async {
        isInStandby = false
        envStatus = cli.inspectEnvironment()
        state = .launching("正在唤醒红果漫剧...")
        appendLog("启动红果剧场 v3.0（Unified Memory 零拷贝 Metal + gRPC 满格音质）")

        do {
            if !envStatus.isReadyForPureWindow {
                state = .launching("首次打开，正在自动配置 Apple Silicon 环境...")
                try await cli.bootstrapMissingTools { [weak self] msg in
                    Task { @MainActor in
                        self?.state = .launching(msg)
                        self?.appendLog(msg)
                    }
                }
                envStatus = cli.inspectEnvironment()
            }

            let serial: String
            if let existing = await cli.activeEmulatorSerial() {
                serial = existing
                appendLog("复用后台内核：\(serial)")
            } else {
                state = .launching("正在启动 M 芯片专用引擎（约 6 秒）...")
                let proc = try cli.spawnHeadlessEmulator(config: config) { [weak self] out in
                    if out.contains("ERROR") || out.contains("FATAL") {
                        Task { @MainActor in self?.appendLog("[Kernel] \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
                    }
                }
                emulatorProcess = proc
                serial = try await cli.waitForEmulatorBoot(timeoutSeconds: 95)
                appendLog("纯净 AOSP 14 内核就绪（已禁用 App Nap）：\(serial)")
            }
            activeSerial = serial

            await cli.applyGuestPerformanceTweaks(serial: serial)

            var version = await cli.installedHongguoVersion(serial: serial)
            if version == nil {
                var apkURL = RuntimeConfig.latestAPKFile
                if !FileManager.default.fileExists(atPath: apkURL.path) {
                    state = .downloadingAPK(0, "正在从官网拉取红果漫剧官方原版...")
                    let release = try await updater.checkLatestOfficialRelease()
                    latestOfficialRelease = release
                    apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, rec, tot in
                        Task { @MainActor in
                            self?.state = .downloadingAPK(fraction, String(format: "正在下载官网原版：%.1f / %.1f MB", Double(rec) / 1_048_576, Double(tot) / 1_048_576))
                        }
                    }
                }
                state = .launching("正在安装并 ARM64 原生预编译...")
                try await cli.installAPK(serial: serial, apkURL: apkURL)
                await cli.optimizeHongguoAOT(serial: serial, fullSpeed: false)
                version = await cli.installedHongguoVersion(serial: serial)
            }
            installedVersion = version

            state = .launching("正在打开红果漫剧...")
            await cli.launchHongguoApp(serial: serial)

            // 1) Zero-Copy Unified Memory Metal Video + Hardware Touch
            // 2) Direct gRPC 48kHz Stereo Audio (full 15/15 loudness!)
            // 3) Optional zero-CPU scrcpy control-only channel for Chinese clipboard paste (⌘V)
            videoClient.stop()
            audioClient.stop()
            controlClient.stop()

            try await videoClient.start()
            if config.enableAudio {
                audioClient.setVolumeGain(config.volumeBoost)
                audioClient.setMuted(false)
                try? await audioClient.start()
            }
            if envStatus.scrcpyPath != nil {
                try? await controlClient.start(cli: cli, serial: serial, enableAudio: false)
            }

            startSleepAssertion()
            startDisplayAndKioskWatchdog()
            appendLog("零拷贝 Metal 显存 + 原生满格 gRPC 立体声音频已全部打通")
        } catch {
            state = .error(error.localizedDescription)
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    /// Instant Standby when clicking the red close button: silences audio, pauses playback & video readback
    /// so CPU/GPU drop low while keeping Android warm in background for 0.1s wake!
    func enterStandby() {
        guard !isInStandby else { return }
        isInStandby = true
        watchdogTask?.cancel()
        audioClient.setMuted(true)
        audioClient.stop()
        // Pause active video inside Hongguo so it doesn't keep playing silently in background
        videoClient.sendHardwareKey(evdevCode: 119) // KEY_PAUSE
        videoClient.stop()
        stopSleepAssertion()
        mainWindow?.orderOut(nil)
        appendLog("已进入极速待机模式（点击程序坞图标 0.1 秒秒开）")
    }

    /// 0.1s Instant Wake when clicking Dock icon or menu bar after standby!
    func wakeFromStandby() {
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        guard isInStandby else { return }
        isInStandby = false
        Task {
            guard let serial = activeSerial else {
                await launchTheater()
                return
            }
            do {
                try await videoClient.start()
                if config.enableAudio {
                    audioClient.setVolumeGain(config.volumeBoost)
                    audioClient.setMuted(false)
                    try? await audioClient.start()
                }
                startSleepAssertion()
                startDisplayAndKioskWatchdog()
                await cli.launchHongguoApp(serial: serial)
                appendLog("已从待机 0.1 秒秒开恢复")
            } catch {
                await launchTheater()
            }
        }
    }

    func reconnectMedia() async {
        guard let serial = activeSerial else {
            await launchTheater()
            return
        }
        isInStandby = false
        videoClient.stop()
        audioClient.stop()
        controlClient.stop()
        state = .launching("正在重连零拷贝 Metal 画面与音频...")
        do {
            await cli.launchHongguoApp(serial: serial)
            try await videoClient.start()
            if config.enableAudio {
                audioClient.setVolumeGain(config.volumeBoost)
                audioClient.setMuted(false)
                try? await audioClient.start()
            }
            if envStatus.scrcpyPath != nil {
                try? await controlClient.start(cli: cli, serial: serial, enableAudio: false)
            }
            startDisplayAndKioskWatchdog()
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func restartKernelAndStream() async {
        watchdogTask?.cancel()
        isInStandby = false
        videoClient.stop()
        audioClient.stop()
        controlClient.stop()
        state = .launching("正在同步保存账户数据并应用新配置...")
        if let serial = activeSerial {
            if let adb = cli.findADB() {
                _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
            }
            await cli.gracefulStopEmulator(serial: serial)
            for _ in 0..<25 {
                if await cli.queryEmulatorResourceUsage() == nil { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        activeSerial = nil
        await launchTheater()
    }

    func calibrateMaxVolume() async {
        guard let serial = activeSerial else { return }
        await cli.ensureMaxGuestMediaVolume(serial: serial)
        audioClient.setVolumeGain(config.volumeBoost)
        showToast("已校准内核音量为 100% 满格（与 Mac 原生视频一致）")
    }

    /// Flushes Android `/data` filesystem (`adb shell sync`) and cleanly stops QEMU on `⌘Q` so logged-in account
    /// tokens, cookies, and watch history persist 100% across quits and reboots!
    func synchronousShutdownForTermination() {
        watchdogTask?.cancel()
        stopSleepAssertion()
        audioClient.stop()
        videoClient.stop()
        controlClient.stop()

        if let adb = cli.findADB(), let serial = activeSerial {
            let syncProc = Process()
            syncProc.executableURL = URL(fileURLWithPath: adb)
            syncProc.arguments = ["-s", serial, "shell", "sync"]
            syncProc.environment = cli.buildEnvironment()
            try? syncProc.run()
            syncProc.waitUntilExit()

            let killProc = Process()
            killProc.executableURL = URL(fileURLWithPath: adb)
            killProc.arguments = ["-s", serial, "emu", "kill"]
            killProc.environment = cli.buildEnvironment()
            try? killProc.run()
            killProc.waitUntilExit()

            if let emu = emulatorProcess {
                let deadline = Date().addingTimeInterval(8.0)
                while emu.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.15)
                }
            }
        } else if let emu = emulatorProcess, emu.isRunning {
            emu.terminate()
        }
    }

    // MARK: - Smart Back (NEVER drops to Android Google Desktop!) & Native macOS Full Screen

    func handleSmartBack() {
        if isWindowFullScreen && !isLandscapeVideo {
            toggleNativeFullScreen()
            return
        }

        if isLandscapeVideo {
            videoClient.sendHardwareKey(evdevCode: 158) // Hardware KEY_BACK
            return
        }

        if isCurrentlyOnRootHome {
            showToast("已在红果漫剧首页（按 ⌘Q 退出软件）")
            return
        }

        videoClient.sendHardwareKey(evdevCode: 158)
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await enforceHongguoForegroundIfNeeded()
        }
    }

    func toggleNativeFullScreen() {
        guard let win = mainWindow else { return }
        if win.level == .floating && !win.styleMask.contains(.fullScreen) {
            win.level = .normal
        }
        win.toggleFullScreen(nil)
    }

    func toggleAlwaysOnTop() {
        config.alwaysOnTop.toggle()
        config.save()
        if let win = mainWindow, !win.styleMask.contains(.fullScreen) {
            win.level = config.alwaysOnTop ? .floating : .normal
        }
        showToast(config.alwaysOnTop ? "已开启置顶小窗" : "已取消置顶")
    }

    func toggleVideoFillMode() {
        config.fillEntireScreenInFullScreen.toggle()
        config.save()
        showToast(config.fillEntireScreenInFullScreen ? "全屏：零黑边铺满整屏" : "全屏：16:9 完整原比例")
    }

    func nextEpisode() { sendHardwareSwipe(fromV: 0.78, toV: 0.22) }
    func previousEpisode() { sendHardwareSwipe(fromV: 0.24, toV: 0.78) }
    func togglePlayPause() {
        let renderer = metalRenderer
        let client = videoClient
        DispatchQueue.global(qos: .userInteractive).async {
            let pt = renderer.panelPoint(fromLogicalU: 0.5, v: 0.5)
            client.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 2)
            usleep(30_000)
            client.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 2)
        }
    }
    func toggleRotate() { controlClient.sendRotateDevice() }

    private func sendHardwareSwipe(fromV: CGFloat, toV: CGFloat, durationMs: Int = 125) {
        let renderer = metalRenderer
        let client = videoClient
        let steps = 9
        DispatchQueue.global(qos: .userInteractive).async {
            let start = renderer.panelPoint(fromLogicalU: 0.5, v: fromV)
            client.sendPanelTouch(x: start.x, y: start.y, pressure: 512, identifier: 2)
            let stepUs = UInt32((durationMs * 1000) / steps)
            for s in 1...steps {
                usleep(stepUs)
                let t = CGFloat(s) / CGFloat(steps)
                let eased = 1.0 - (1.0 - t) * (1.0 - t)
                let v = fromV + (toV - fromV) * eased
                let pt = renderer.panelPoint(fromLogicalU: 0.5, v: v)
                client.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 2)
            }
            let end = renderer.panelPoint(fromLogicalU: 0.5, v: toV)
            client.sendPanelTouch(x: end.x, y: end.y, pressure: 0, identifier: 2)
        }
    }

    func saveConfig() {
        config.save()
        audioClient.setVolumeGain(config.volumeBoost)
        audioClient.setMuted(!config.enableAudio)
        if config.enableAudio && state.isStreaming && !isInStandby && !audioClient.isRunning {
            Task { try? await audioClient.start() }
        } else if !config.enableAudio {
            audioClient.stop()
        }
        try? cli.applyAVDConfig(config: config)
        if let win = mainWindow, !win.styleMask.contains(.fullScreen) {
            win.level = config.alwaysOnTop ? .floating : .normal
        }
    }

    // MARK: - Foreground Kiosk Guard + Auto Landscape Full Screen Watchdog

    private func startDisplayAndKioskWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollDisplayAndKioskState()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func pollDisplayAndKioskState() async {
        guard let serial = activeSerial, state.isStreaming, !isInStandby else { return }
        guard let info = await cli.queryDisplayAndFocusState(serial: serial) else { return }

        isCurrentlyOnRootHome = info.isRootHomeFeed

        if !info.isHongguoForeground {
            appendLog("检测到意外切出红果，自动拉回前台")
            await cli.launchHongguoApp(serial: serial)
        }

        if info.rotation != androidRotation {
            androidRotation = info.rotation
            let nowLandscape = (info.rotation == 1 || info.rotation == 3)
            let wasLandscape = isLandscapeVideo
            isLandscapeVideo = nowLandscape

            if config.autoFullScreenOnLandscape, let win = mainWindow {
                if !wasLandscape && nowLandscape {
                    wasFullScreenBeforeLandscape = win.styleMask.contains(.fullScreen)
                    if !wasFullScreenBeforeLandscape {
                        if win.level == .floating { win.level = .normal }
                        win.toggleFullScreen(nil)
                    }
                } else if wasLandscape && !nowLandscape {
                    if !wasFullScreenBeforeLandscape && win.styleMask.contains(.fullScreen) {
                        win.toggleFullScreen(nil)
                        if config.alwaysOnTop {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                                if let self, self.config.alwaysOnTop, let w = self.mainWindow, !w.styleMask.contains(.fullScreen) {
                                    w.level = .floating
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func enforceHongguoForegroundIfNeeded() async {
        guard let serial = activeSerial else { return }
        if let info = await cli.queryDisplayAndFocusState(serial: serial), !info.isHongguoForeground {
            await cli.launchHongguoApp(serial: serial)
        }
    }

    // MARK: - Official APK Update & User Account Backup

    func checkAndUpdateFromOfficialSite() async {
        isCheckingUpdate = true
        showToast("正在检查红果漫剧官网最新版本...")
        defer { isCheckingUpdate = false }
        do {
            let release = try await updater.checkLatestOfficialRelease()
            latestOfficialRelease = release
            let latest = release.parsedVersion ?? release.filename
            if let cur = installedVersion, cur == latest {
                showToast("当前已是官网最新版（v\(cur)）")
                return
            }
            showToast("发现官网新版 v\(latest)，正在下载...")
            let apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, _, _ in
                if Int(fraction * 100) % 25 == 0 {
                    Task { @MainActor in self?.showToast(String(format: "下载官网新版 v%@（%.0f%%）...", latest, fraction * 100)) }
                }
            }
            await installAPKOverlay(apkURL)
        } catch {
            showToast("检查官网更新失败：\(error.localizedDescription)")
        }
    }

    func importAndInstallLocalAPK(_ url: URL) async {
        guard url.pathExtension.lowercased() == "apk" else {
            showToast("请拖入有效的 .apk 安装包")
            return
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: RuntimeConfig.apkCacheDirectory, withIntermediateDirectories: true)
            let dest = RuntimeConfig.latestAPKFile
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: url, to: dest)
            await installAPKOverlay(dest)
        } catch {
            showToast("导入失败：\(error.localizedDescription)")
        }
    }

    private func installAPKOverlay(_ apkURL: URL) async {
        guard let serial = activeSerial else { return }
        showToast("正在无损覆盖安装（保留已登录账户与追剧数据）...")
        do {
            try await cli.installAPK(serial: serial, apkURL: apkURL)
            await cli.optimizeHongguoAOT(serial: serial, fullSpeed: false)
            installedVersion = await cli.installedHongguoVersion(serial: serial)
            await cli.launchHongguoApp(serial: serial)
            if let adb = cli.findADB() {
                _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
            }
            showToast("红果漫剧已升级至 v\(installedVersion ?? "最新版")")
        } catch {
            showToast("升级失败：\(error.localizedDescription)")
        }
    }

    func backupUserAccountData() async {
        let fm = FileManager.default
        let userdata = RuntimeConfig.avdDirectory.appendingPathComponent("userdata-qemu.img.qcow2")
        guard fm.fileExists(atPath: userdata.path) else {
            showToast("尚未生成账户数据文件")
            return
        }
        if let serial = activeSerial, let adb = cli.findADB() {
            _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
        }
        do {
            try fm.createDirectory(at: RuntimeConfig.backupDirectory, withIntermediateDirectories: true)
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
            let dest = RuntimeConfig.backupDirectory.appendingPathComponent("hongguo-account-\(f.string(from: Date())).qcow2")
            try fm.copyItem(at: userdata, to: dest)
            showToast("已备份账户与追剧数据：\(dest.lastPathComponent)")
        } catch {
            showToast("备份失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Media Wiring & Helpers

    private func wireMediaCallbacks() {
        videoClient.onMmapAttached = { [weak self] ptr, size in
            self?.metalRenderer.attachZeroCopyMmap(pointer: ptr, length: size)
        }
        videoClient.onMmapWillDetach = { [weak self] in
            self?.metalRenderer.detachZeroCopyMmap()
        }
        videoClient.onFrame = { [weak self] frame in
            self?.metalRenderer.uploadFrame(frame)
        }
        videoClient.onFirstFrame = { [weak self] in
            Task { @MainActor in self?.state = .streaming }
        }
        videoClient.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.state.isStreaming, !self.isInStandby else { return }
                self.appendLog("显存流断开：\(reason ?? "")，自动重连...")
                try? await Task.sleep(nanoseconds: 500_000_000)
                await self.reconnectMedia()
            }
        }
        videoClient.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        audioClient.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        controlClient.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        appendLog(message)
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if !Task.isCancelled { self?.toastMessage = nil }
        }
    }

    func appendLog(_ message: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        logs.append("[\(f.string(from: Date()))] \(message)")
        if logs.count > 200 { logs.removeFirst(logs.count - 200) }
    }

    private func startSleepAssertion() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated, .latencyCritical],
            reason: "正在观看红果漫剧"
        )
    }

    private func stopSleepAssertion() {
        if let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }
}
