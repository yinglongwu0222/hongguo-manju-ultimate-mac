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

/// Zero-click single-window controller for 红果漫剧 macOS 原生专版.
/// Opens the app -> silently boots headless ARM64 Pure AOSP 14 -> renders live VideoToolbox video
/// directly inside the single native macOS window -> auto-enters real macOS Full Screen on landscape!
@MainActor
final class HongguoController: ObservableObject {
    @Published var config: RuntimeConfig
    @Published var envStatus: EnvironmentStatus
    @Published var state: TheaterState = .launching("正在进入红果漫剧...")
    @Published var videoSize: CGSize = CGSize(width: 1080, height: 1920)
    @Published var isLandscapeVideo: Bool = false
    @Published var isWindowFullScreen: Bool = false
    @Published var installedVersion: String?
    @Published var latestOfficialRelease: OfficialAPKRelease?
    @Published var isCheckingUpdate: Bool = false
    @Published var toastMessage: String?
    @Published var logs: [String] = []

    let cli = AndroidCLIAdapter()
    let updater = APKUpdater()
    let streamSession = ScrcpyNativeSession()

    weak var mainWindow: NSWindow?

    private var activeSerial: String?
    private var emulatorProcess: Process?
    private var sleepActivity: NSObjectProtocol?
    private var hasBootedOnce = false
    private var wasFullScreenBeforeLandscape = false
    private var toastTask: Task<Void, Never>?

    init() {
        self.config = RuntimeConfig.load()
        self.envStatus = cli.inspectEnvironment()
        wireStreamCallbacks()
    }

    func startAutomaticallyIfNeeded() {
        guard !hasBootedOnce else { return }
        hasBootedOnce = true
        Task {
            await launchTheater()
        }
    }

    func attachMainWindow(_ window: NSWindow) {
        if mainWindow === window { return }
        mainWindow = window
        window.title = RuntimeConfig.appDisplayName
        window.backgroundColor = .black
        window.isOpaque = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isMovableByWindowBackground = false
        window.level = config.alwaysOnTop ? .floating : .normal

        NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.isWindowFullScreen = true }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.isWindowFullScreen = false }
        }
    }

    // MARK: - Core Single-Window Boot Pipeline

    func launchTheater(coldBoot: Bool = false) async {
        envStatus = cli.inspectEnvironment()
        state = .launching("正在唤醒红果漫剧...")
        appendLog("启动红果剧场（Single-Window VideoToolbox Mode）")

        do {
            // 1. Auto-bootstrap if fresh Mac
            if !envStatus.isReadyForPureWindow {
                state = .launching("首次打开，正在自动配置 Apple Silicon 运行环境...")
                try await cli.bootstrapMissingTools { [weak self] msg in
                    Task { @MainActor in
                        self?.state = .launching(msg)
                        self?.appendLog(msg)
                    }
                }
                envStatus = cli.inspectEnvironment()
            }

            // 2. Start or reuse silent headless ARM64 Pure AOSP 14 kernel
            let serial: String
            if let existing = await cli.activeEmulatorSerial() {
                serial = existing
                appendLog("秒连已运行的后台内核：\(serial)")
            } else {
                state = .launching("正在启动 M 芯片专用引擎（首次约 8 秒，后续 3 秒）...")
                let proc = try cli.spawnHeadlessEmulator(config: config, coldBoot: coldBoot) { [weak self] out in
                    if out.contains("ERROR") || out.contains("FATAL") {
                        Task { @MainActor in self?.appendLog("[Kernel] \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
                    }
                }
                emulatorProcess = proc
                serial = try await cli.waitForEmulatorBoot(timeoutSeconds: 95)
                appendLog("内核启动完成：\(serial)")
            }
            activeSerial = serial

            // 3. Apply clean Pure AOSP 14 UX settings
            await cli.applyGuestPerformanceTweaks(serial: serial)

            // 4. Ensure official Hongguo Manju APK is installed
            var version = await cli.installedHongguoVersion(serial: serial)
            if version == nil {
                var apkURL = RuntimeConfig.latestAPKFile
                if !FileManager.default.fileExists(atPath: apkURL.path) {
                    state = .downloadingAPK(0, "首次使用，正在从官网拉取红果漫剧正版...")
                    let release = try await updater.checkLatestOfficialRelease()
                    latestOfficialRelease = release
                    apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, rec, tot in
                        Task { @MainActor in
                            let mbR = Double(rec) / 1_048_576
                            let mbT = Double(tot) / 1_048_576
                            self?.state = .downloadingAPK(fraction, String(format: "正在下载官网红果漫剧：%.1f / %.1f MB", mbR, mbT))
                        }
                    }
                }
                state = .launching("正在安装并 ARM64 预编译红果漫剧...")
                try await cli.installAPK(serial: serial, apkURL: apkURL)
                await cli.optimizeHongguoAOT(serial: serial, fullSpeed: false)
                version = await cli.installedHongguoVersion(serial: serial)
            }
            installedVersion = version

            // 5. Launch com.kylin.read straight into foreground
            state = .launching("正在打开红果漫剧...")
            await cli.launchHongguoApp(serial: serial)

            // 6. Connect native VideoToolbox + AVAudioEngine + Control channel inside THIS window!
            streamSession.stop()
            try await streamSession.start(
                cli: cli,
                serial: serial,
                maxSize: config.streamQuality.rawValue,
                maxFPS: config.maxFPS,
                bitrateMbps: config.videoBitrateMbps,
                enableAudio: config.enableAudio
            )

            startSleepAssertion()
            appendLog("原生 VideoToolbox 画面与音频通道已连接")
        } catch {
            state = .error(error.localizedDescription)
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    func reconnectStream() async {
        guard let serial = activeSerial else {
            await launchTheater()
            return
        }
        streamSession.stop()
        state = .launching("正在重连红果画面...")
        do {
            await cli.launchHongguoApp(serial: serial)
            try await streamSession.start(
                cli: cli,
                serial: serial,
                maxSize: config.streamQuality.rawValue,
                maxFPS: config.maxFPS,
                bitrateMbps: config.videoBitrateMbps,
                enableAudio: config.enableAudio
            )
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func restartKernelAndStream() async {
        streamSession.stop()
        state = .launching("正在应用新设置并重启引擎...")
        if let serial = activeSerial {
            if let adb = cli.findADB() {
                _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
            }
            await cli.gracefulStopEmulator(serial: serial)
            for _ in 0..<30 {
                if await cli.queryEmulatorResourceUsage() == nil { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        activeSerial = nil
        await launchTheater(coldBoot: true)
    }

    /// Flushes Android filesystem (`adb shell sync`) and waits for Quick Boot snapshot + userdata disk flush
    /// so ByteDance login tokens, cookies, and watch history NEVER get lost on quit!
    func synchronousShutdownForTermination() {
        stopSleepAssertion()
        streamSession.stop()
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

            // Wait up to 10s for QEMU to finish saving Quick Boot snapshot & closing userdata-qemu.img.qcow2 cleanly
            if let emu = emulatorProcess {
                let deadline = Date().addingTimeInterval(10.0)
                while emu.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        } else if let emu = emulatorProcess, emu.isRunning {
            emu.terminate()
        }
    }

    func toggleVideoFillMode() {
        config.fillEntireScreenInFullScreen.toggle()
        config.save()
        showToast(config.fillEntireScreenInFullScreen ? "全屏模式：无黑边铺满屏幕" : "全屏模式：16:9 完整原比例")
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
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let dest = RuntimeConfig.backupDirectory.appendingPathComponent("hongguo-userdata-\(formatter.string(from: Date())).qcow2")
            try fm.copyItem(at: userdata, to: dest)
            showToast("已备份登录态与追剧数据至 \(dest.lastPathComponent)")
        } catch {
            showToast("备份失败：\(error.localizedDescription)")
        }
    }

    // MARK: - True Native macOS Full Screen & Window Controls

    func toggleNativeFullScreen() {
        guard let win = mainWindow else { return }
        if win.level == .floating && !win.styleMask.contains(.fullScreen) {
            // macOS Spaces full screen requires normal window level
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

    func nextEpisode() {
        streamSession.sendSmoothSwipe(fromYRatio: 0.78, toYRatio: 0.22)
    }

    func previousEpisode() {
        streamSession.sendSmoothSwipe(fromYRatio: 0.24, toYRatio: 0.78)
    }

    func togglePlayPause() {
        streamSession.sendTapCenter()
    }

    func goBack() {
        streamSession.sendBack()
    }

    func toggleRotate() {
        streamSession.sendRotateDevice()
    }

    func bringHongguoToFront() {
        guard let serial = activeSerial else { return }
        Task { await cli.launchHongguoApp(serial: serial) }
    }

    func saveConfig() {
        config.save()
        try? cli.applyAVDConfig(config: config)
        if let win = mainWindow, !win.styleMask.contains(.fullScreen) {
            win.level = config.alwaysOnTop ? .floating : .normal
        }
    }

    // MARK: - Official APK Update (Zero Data Loss)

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

            showToast("发现官网新版 v\(latest)，正在后台下载...")
            let apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, _, _ in
                if Int(fraction * 100) % 25 == 0 {
                    Task { @MainActor in
                        self?.showToast(String(format: "正在下载官网新版 v%@（%.0f%%）...", latest, fraction * 100))
                    }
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
        guard let serial = activeSerial else {
            showToast("已缓存 APK，启动后自动安装")
            return
        }
        showToast("正在无损覆盖安装（保留账号与追剧进度）...")
        do {
            try await cli.installAPK(serial: serial, apkURL: apkURL)
            await cli.optimizeHongguoAOT(serial: serial, fullSpeed: false)
            installedVersion = await cli.installedHongguoVersion(serial: serial)
            await cli.launchHongguoApp(serial: serial)
            showToast("红果漫剧已升级至 v\(installedVersion ?? "最新版")")
        } catch {
            showToast("升级失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Stream Callbacks (Auto Native macOS Full Screen on Landscape!)

    private func wireStreamCallbacks() {
        streamSession.onFirstFrameRendered = { [weak self] in
            Task { @MainActor in
                self?.state = .streaming
            }
        }

        streamSession.onVideoSizeChanged = { [weak self] newSize in
            Task { @MainActor in
                self?.handleVideoSizeChange(newSize)
            }
        }

        streamSession.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                guard let self else { return }
                if case .streaming = self.state {
                    self.appendLog("视频流断开：\(reason ?? "正常断开")，正在自动重连...")
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    await self.reconnectStream()
                }
            }
        }

        streamSession.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg)
            }
        }
    }

    private func handleVideoSizeChange(_ newSize: CGSize) {
        let wasLandscape = isLandscapeVideo
        let nowLandscape = newSize.width > newSize.height
        videoSize = newSize
        isLandscapeVideo = nowLandscape

        guard config.autoFullScreenOnLandscape, let win = mainWindow else { return }

        if !wasLandscape && nowLandscape {
            // Hongguo switched to horizontal fullscreen drama -> automatically enter REAL macOS Full Screen Space!
            wasFullScreenBeforeLandscape = win.styleMask.contains(.fullScreen)
            if !wasFullScreenBeforeLandscape {
                if win.level == .floating { win.level = .normal }
                win.toggleFullScreen(nil)
            }
        } else if wasLandscape && !nowLandscape {
            // Exited horizontal drama -> smoothly exit macOS Full Screen back to sleek portrait window!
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

    // MARK: - Helpers

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        appendLog(message)
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled {
                self?.toastMessage = nil
            }
        }
    }

    func appendLog(_ message: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        logs.append("[\(f.string(from: Date()))] \(message)")
        if logs.count > 200 { logs.removeFirst(logs.count - 200) }
    }

    private func startSleepAssertion() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated],
            reason: "正在使用红果漫剧观剧"
        )
    }

    private func stopSleepAssertion() {
        if let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }
}
