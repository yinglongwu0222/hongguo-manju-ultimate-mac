import AppKit
import Combine
import Foundation
import MediaPlayer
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

@MainActor
final class HongguoController: ObservableObject {
    @Published var config: RuntimeConfig
    @Published var envStatus: EnvironmentStatus
    @Published var state: TheaterState = .launching("正在进入红果漫剧...")
    @Published var androidRotation: Int = 0
    @Published var isLandscapeVideo: Bool = false
    @Published var isWindowFullScreen: Bool = false
    @Published var showSettings = false
    @Published var installedVersion: String?
    @Published var latestOfficialRelease: OfficialAPKRelease?
    @Published var availableUpdateVersion: String?
    @Published var isCheckingUpdate: Bool = false
    @Published var toastMessage: String?
    @Published var logs: [String] = []

    let cli = AndroidCLIAdapter()
    let updater = APKUpdater()
    let metalRenderer = MetalFrameRenderer()
    let videoClient = MetalMmapVideoClient(port: RuntimeConfig.grpcPort)
    let audioClient = AudioOutput()
    private let fallback = GrpcAudioClient()
    let controlClient = ScrcpyAudioControlClient()

    weak var mainWindow: NSWindow?

    private var activeSerial: String?
    private var emulatorProcess: Process?
    private var sleepActivity: NSObjectProtocol?
    private var watchdogTask: Task<Void, Never>?
    private var interactionCheckTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var hasBootedOnce = false
    private var isInStandby = false
    private var wasFullScreenBeforeLandscape = false
    private var portraitFrame: NSRect?
    private var isCurrentlyOnRootHome = true
    private var mediaGeneration = 0
    private var isLaunching = false
    private var isTerminating = false
    private var polling = false
    private var qualityTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var sleeping = false
    private var standbyTask: Task<Void, Never>?
    private var lastDisconnect: Date?
    private var toastTask: Task<Void, Never>?

    init() {
        self.config = RuntimeConfig.load()
        self.envStatus = cli.inspectEnvironment()
        audioClient.setVolumeGain(config.volumeBoost)
        metalRenderer.sharpenStrength = config.enableCasSharpening ? Float(config.casStrength) : 0
        wireMediaCallbacks()
        registerSystemWorkspaceObservers()
        registerMediaKeys()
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
        updateWindowAspectLock()
        fitWindowToOrientation()

        NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isWindowFullScreen = true
                self?.updateWindowAspectLock()
                self?.metalRenderer.requestRedraw()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isWindowFullScreen = false
                self.updateWindowAspectLock()
                self.fitWindowToOrientation()
                self.mainWindow?.level = self.config.alwaysOnTop ? .floating : .normal
                self.metalRenderer.requestRedraw()
            }
        }
    }

    /// Locks portrait windowed mode to exact 18:9 aspect ratio so resizing never shows ugly sidebars; unlocks in full screen/landscape.
    private func updateWindowAspectLock() {
        guard let win = mainWindow else { return }
        if isWindowFullScreen || isLandscapeVideo {
            win.resizeIncrements = NSSize(width: 1, height: 1)
        } else {
            win.contentAspectRatio = NSSize(width: 9, height: 18)
        }
    }

    /// Keep a landscape player usable after manually leaving native full screen.
    /// Restore the previous portrait window when returning to the feed.
    private func fitWindowToOrientation() {
        guard let win = mainWindow, !isWindowFullScreen, !win.styleMask.contains(.fullScreen),
              let visible = win.screen?.visibleFrame else { return }
        let current = win.frame
        var target = current
        if isLandscapeVideo {
            guard current.width < current.height else { return }
            portraitFrame = current
            let width = min(visible.width * 0.88, visible.height * 1.8, max(800, current.height * 1.3)).rounded(.down)
            target = NSRect(x: current.midX - width / 2, y: current.midY - width / 4,
                            width: width, height: width / 2)
        } else if let saved = portraitFrame {
            portraitFrame = nil
            target = saved
        } else if current.width > current.height {
            let height = min(visible.height, 860)
            target = NSRect(x: current.midX - height / 4, y: current.midY - height / 2,
                            width: height / 2, height: height)
        } else {
            return
        }
        target.origin.x = max(visible.minX, min(target.minX, visible.maxX - target.width))
        target.origin.y = max(visible.minY, min(target.minY, visible.maxY - target.height))
        win.setFrame(target.integral, display: true, animate: false)
    }

    // MARK: - Launch Pipeline

    func launchTheater() async {
        guard !isLaunching, !isTerminating else { return }
        isLaunching = true
        defer { isLaunching = false }
        isInStandby = false
        stopMedia()
        envStatus = cli.inspectEnvironment()
        state = .launching("正在唤醒红果漫剧...")
        appendLog("启动红果剧场 · Metal 渲染 · 48 kHz 立体声")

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
            let existingAVD = await cli.activeEmulatorSerial()
            if let existingAVD { await cli.resumeIfPaused(serial: existingAVD) }
            if let existing = existingAVD,
               let adb = cli.findADB(),
               let boot = try? await cli.run(executable: adb, arguments: ["-s", existing, "shell", "getprop", "sys.boot_completed"], timeoutSeconds: 4),
               boot.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                serial = existing
                appendLog("复用已就绪内核：\(serial)")
            } else {
                // Boot with automatic 1-time self-healing retry if an old lock/orphan caused instant exit
                var bootedSerial: String?
                var lastErr: Error?
                for attempt in 1...2 {
                    state = .launching(attempt == 1 ? "正在唤醒 M 芯片内核（1/3 · 加载系统）..." : "检测到残留锁，正在自动清理并重试启动...")
                    await cli.ensureNoOrphanedEmulatorProcess()

                    do {
                        let proc = try cli.spawnHeadlessEmulator(config: config) { [weak self] out in
                            if out.contains("ERROR") || out.contains("FATAL") {
                                Task { @MainActor in self?.appendLog("[Kernel] \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
                            }
                        }
                        emulatorProcess = proc
                        let s = try await cli.waitForEmulatorBoot(emulatorProcess: proc, timeoutSeconds: 45) { [weak self] elapsed, adbOnline in
                            Task { @MainActor in
                                guard let self, case .launching = self.state else { return }
                                if adbOnline {
                                    self.state = .launching("正在唤醒 M 芯片内核（2/3 · 初始化画面与音频 · \(elapsed)s）...")
                                } else {
                                    self.state = .launching("正在唤醒 M 芯片内核（1/3 · 加载系统 · \(elapsed)s）...")
                                }
                            }
                        }
                        bootedSerial = s
                        break
                    } catch {
                        lastErr = error
                        appendLog("第 \(attempt) 次启动未就绪：\(error.localizedDescription)")
                        await cli.ensureNoOrphanedEmulatorProcess()
                    }
                }
                guard let readySerial = bootedSerial else {
                    throw lastErr ?? NSError(domain: "HongguoController", code: 7001, userInfo: [NSLocalizedDescriptionKey: "内核启动失败，请点击重试。"])
                }
                serial = readySerial
                appendLog("AOSP 14 内核就绪（\(config.cpuCores) 核）：\(serial)")
            }
            activeSerial = serial

            // Preserve the installed APK and its user data across restarts.
            var version = await cli.installedHongguoVersion(serial: serial)
            if version == nil {
                await cli.applyGuestPerformanceTweaks(serial: serial)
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
                state = .launching("正在安装并 ARM64 全量原生编译...")
                try await cli.installAPK(serial: serial, apkURL: apkURL)
                await cli.optimizeHongguoAOT(serial: serial, fullSpeed: true)
                version = await cli.installedHongguoVersion(serial: serial)
            }
            installedVersion = version

            guard !isInStandby, !isTerminating else { return }
            state = .launching("正在进入红果漫剧（3/3）...")
            let id = mediaGeneration
            async let tweaks: Void = cli.applyGuestPerformanceTweaks(serial: serial)
            async let launch: Void = cli.launchHongguoApp(serial: serial)
            try await connectMedia(serial: serial, id: id)
            _ = await (tweaks, launch)
            guard isActive(id) else { return }
            scheduleSilentUpdateCheck()
        } catch is CancellationError {
            if !isInStandby, !isTerminating, !state.isStreaming, activeSerial != nil {
                await reconnectMedia()
            }
        } catch {
            if !isInStandby { reportMediaError(error) }
        }
    }

    private func isActive(_ id: Int) -> Bool {
        mediaGeneration == id && !isInStandby && !isTerminating && !Task.isCancelled
    }

    private func stopMedia() {
        mediaGeneration += 1
        qualityTask?.cancel()
        reconnectTask?.cancel()
        reconnectTask = nil
        watchdogTask?.cancel()
        interactionCheckTask?.cancel()
        updateTask?.cancel()
        stopAudio()
        metalRenderer.setDisplayLinkPaused(true)
        videoClient.stop()
        stopSleepAssertion()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func stopAudio() {
        audioTask?.cancel()
        audioTask = nil
        controlClient.stop()
        fallback.stop()
        audioClient.stop()
    }

    private func reportMediaError(_ error: Error) {
        stopMedia()
        state = .error(error.localizedDescription)
        appendLog("连接失败：\(error.localizedDescription)")
    }

    private func connectMedia(serial: String, id: Int) async throws {
        guard isActive(id) else { throw CancellationError() }
        startAudio(serial: serial)
        do {
            try await videoClient.start()
        } catch {
            guard isActive(id), let adb = cli.findADB() else { throw CancellationError() }
            appendLog("等待画面，正在唤醒显示并重试")
            _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "input", "keyevent", "224"], timeoutSeconds: 3)
            guard isActive(id) else { throw CancellationError() }
            try await videoClient.start()
        }
        guard isActive(id) else { throw CancellationError() }
        state = .streaming
        metalRenderer.setDisplayLinkPaused(false)
        startSleepAssertion()
        startDisplayAndKioskWatchdog()
        updateNowPlayingInfo()
        appendLog("Metal 画面已连接")
    }

    // Negotiate audio independently. The video surface and input survive audio failures.
    private func startAudio(serial: String, preferDirect: Bool = true, delay: Int = 0) {
        stopAudio()
        let id = mediaGeneration
        audioClient.setVolumeGain(config.volumeBoost)
        audioTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard let self, self.isActive(id) else { return }
            let enabled = self.config.enableAudio
            if preferDirect && self.envStatus.scrcpyPath != nil {
                do {
                    if enabled { try self.audioClient.start(.direct) }
                    try await self.controlClient.start(cli: self.cli, serial: serial, enableAudio: enabled)
                    guard self.isActive(id), enabled else { return }
                    // Output mix and speaker have independent volume indices on AOSP.
                    _ = await self.cli.ensureMaxGuestMediaVolume(serial: serial)
                    guard self.isActive(id) else { return }
                    self.appendLog("音频已连接 · Android 混音直连 · 48 kHz 双声道")
                    return
                } catch {
                    guard self.isActive(id) else { return }
                    self.audioClient.stop()
                    self.appendLog("混音或控制通道不可用：\(error.localizedDescription)")
                }
            }
            guard enabled, self.isActive(id) else { return }
            do {
                try self.audioClient.start(.fallback)
                try await self.fallback.start()
                guard self.isActive(id) else { return }
                _ = await self.cli.ensureMaxGuestMediaVolume(serial: serial)
                guard self.isActive(id) else { return }
                self.appendLog("音频已切到模拟器备用通道")
                if self.envStatus.scrcpyPath != nil {
                    try? await self.controlClient.start(cli: self.cli, serial: serial, enableAudio: false)
                }
            } catch {
                guard self.isActive(id) else { return }
                self.audioClient.stop()
                self.fallback.stop()
                self.showToast("声音连接失败，请在菜单栏重新连接")
                self.appendLog(error.localizedDescription)
            }
        }
    }

    func enterStandby() {
        guard !isInStandby else { return }
        isInStandby = true
        let canPause = state.isStreaming
        stopMedia()
        if canPause, let serial = activeSerial, let adb = cli.findADB() {
            // Media key 127 is ignored by some episodes. Freeze the dedicated
            // VM instead, so a hidden window cannot keep playing or decoding.
            let previous = standbyTask
            standbyTask = Task { [weak self] in
                await previous?.value
                guard let self, self.isInStandby, !self.isTerminating,
                      await self.cli.activeEmulatorSerial() == serial else { return }
                _ = try? await self.cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 3)
                guard self.isInStandby, !self.isTerminating else { return }
                _ = try? await self.cli.run(executable: adb, arguments: ["-s", serial, "emu", "avd", "stop"], timeoutSeconds: 3)
            }
        }
        mainWindow?.orderOut(nil)
        appendLog("待机中，音视频与防休眠已停止")
    }

    func wakeFromStandby() {
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        guard isInStandby else { return }
        isInStandby = false
        // A boot still in progress will enter connectMedia itself.
        if isLaunching && !state.isStreaming { return }
        Task { await reconnectMedia() }
    }

    func reconnectMedia() async {
        guard !isTerminating, !isInStandby else { return }
        guard let serial = activeSerial else {
            await launchTheater()
            return
        }
        stopMedia()
        let id = mediaGeneration
        state = .launching("正在重连画面与声音...")
        await standbyTask?.value
        guard isActive(id) else { return }
        let current = await cli.activeEmulatorSerial()
        guard isActive(id) else { return }
        guard serial == current else {
            activeSerial = nil
            await launchTheater()
            return
        }
        do {
            await cli.resumeIfPaused(serial: serial)
            try await connectMedia(serial: serial, id: id)
        } catch {
            if isActive(id) { reportMediaError(error) }
        }
    }

    func restartKernelAndStream() async {
        guard !isLaunching, !isTerminating else { return }
        stopMedia()
        let id = mediaGeneration
        state = .launching("正在同步保存账户数据并应用新配置...")
        if let serial = activeSerial, await cli.activeEmulatorSerial() == serial {
            if let adb = cli.findADB() {
                _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
            }
            await cli.gracefulStopEmulator(serial: serial)
        }
        await cli.ensureNoOrphanedEmulatorProcess()
        activeSerial = nil
        if isActive(id) { await launchTheater() }
    }

    func calibrateMaxVolume() async {
        guard let serial = activeSerial else { return }
        let verified = await cli.ensureMaxGuestMediaVolume(serial: serial)
        audioClient.setVolumeGain(config.volumeBoost)
        showToast(verified ? "已校准 Android 媒体音量" : "未能确认 Android 媒体音量，请稍后重试")
    }

    func synchronousShutdownForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        stopMedia()
        var graceful = false
        if let adb = cli.findADB(), let serial = activeSerial {
            // Validate ownership again in case another emulator reused the serial.
            func run(_ args: [String], timeout: TimeInterval) -> String? {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: adb)
                p.arguments = ["-s", serial] + args
                p.environment = cli.buildEnvironment()
                let output = Pipe()
                p.standardOutput = output
                p.standardError = FileHandle.nullDevice
                let finished = DispatchSemaphore(value: 0)
                p.terminationHandler = { _ in finished.signal() }
                do { try p.run() } catch { return nil }
                guard finished.wait(timeout: .now() + timeout) == .success else {
                    if p.isRunning { p.terminate() }
                    return nil
                }
                guard p.terminationStatus == 0 else { return nil }
                return String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
            }
            if let name = run(["emu", "avd", "name"], timeout: 1.5), AndroidCLIAdapter.isDedicatedAVD(name) {
                if run(["emu", "avd", "status"], timeout: 1)?.contains("stopped") == true {
                    _ = run(["emu", "avd", "start"], timeout: 2)
                }
                _ = run(["shell", "sync"], timeout: 4)
                graceful = run(["emu", "kill"], timeout: 2) != nil
            }
        }
        if !graceful, let process = emulatorProcess, process.isRunning { process.terminate() }
        if emulatorProcess != nil || activeSerial != nil {
            cli.synchronousKillAllForAVD(waitGracefullyFirst: graceful)
        }
    }

    // MARK: - Back navigation and native full screen

    func handleSmartBack() {
        if isWindowFullScreen && !isLandscapeVideo {
            toggleNativeFullScreen()
            return
        }

        if isLandscapeVideo {
            videoClient.sendHardwareKey(evdevCode: 158)
            scheduleInteractionStateCheck()
            return
        }

        if isCurrentlyOnRootHome {
            showToast("已在红果漫剧首页（按 ⌘Q 退出软件）")
            return
        }

        videoClient.sendHardwareKey(evdevCode: 158)
        scheduleInteractionStateCheck()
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
        config.landscapeDisplayMode = config.landscapeDisplayMode.next
        config.save()
        showToast(config.landscapeDisplayMode.shortToast)
    }

    /// Never change the episode or press a fixed screen location. Only interact
    /// with recognized controls in the foreground landscape player.
    func selectHD() {
        guard isLandscapeVideo, state.isStreaming, let serial = activeSerial, let adb = cli.findADB() else {
            showToast("请先在剧内点「全屏观看」")
            return
        }
        qualityTask?.cancel()
        let id = mediaGeneration
        let renderer = metalRenderer
        qualityTask = Task { [weak self] in
            guard let self else { return }
            var openedMenu = false
            for attempt in 0...2 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(350)) }
                guard self.isActive(id), self.isLandscapeVideo else { return }
                let began = ContinuousClock.now
                let accurate = attempt > 0 && !openedMenu || attempt == 2
                let action = await Task.detached(priority: .userInitiated) {
                    renderer.inspectQualityControls(accurate: accurate)
                }.value
                guard self.isActive(id), self.isLandscapeVideo else { return }
                let point: CGPoint
                switch action {
                case let .open(position) where !openedMenu && attempt < 2:
                    openedMenu = true
                    point = position
                case let .select(position): point = position
                case .alreadySelected:
                    self.showToast("当前已选 1080P")
                    return
                case .unavailable:
                    self.showToast("当前菜单未提供 1080P，请在剧内选择")
                    return
                default:
                    if attempt < 2 { continue }
                    self.showToast("轻点画面显示清晰度按钮，再按 ⇧⌘1")
                    return
                }
                let focus = try? await self.cli.run(executable: adb, arguments: [
                    "-s", serial, "shell", "dumpsys window | grep 'mCurrentFocus='"
                ], timeoutSeconds: 2)
                guard self.isActive(id), self.isLandscapeVideo else { return }
                guard focus?.stdout.contains("com.kylin.read/") == true,
                      focus?.stdout.contains("ShortSeriesLandActivity") == true,
                      began.duration(to: .now) < .milliseconds(850) else {
                    self.showToast("播放器状态已变化，请在剧内选择清晰度")
                    return
                }
                let pt = renderer.panelPoint(fromLogicalU: point.x, v: point.y)
                self.videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 3)
                try? await Task.sleep(for: .milliseconds(30))
                self.videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 3)
                if case .select = action {
                    self.showToast("已点选 1080P，实际画质由片源和网络决定")
                    return
                }
            }
        }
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
    func toggleRotate() {
        controlClient.sendRotateDevice()
        scheduleInteractionStateCheck()
    }

    private func sendHardwareSwipe(fromV: CGFloat, toV: CGFloat, durationMs: Int = 115) {
        let renderer = metalRenderer
        let client = videoClient
        let steps = 10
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
        metalRenderer.sharpenStrength = config.enableCasSharpening ? Float(config.casStrength) : 0
        if state.isStreaming, !isInStandby, let serial = activeSerial,
           config.enableAudio != (audioClient.source != nil) {
            startAudio(serial: serial)
        }
        if let win = mainWindow, !win.styleMask.contains(.fullScreen) {
            win.level = config.alwaysOnTop ? .floating : .normal
        }
    }

    // MARK: - Display rotation and foreground monitoring

    /// Called right after mouse click or Back key so Full Screen rotation & Kiosk Guard respond in ~220ms
    /// without spamming `dumpsys window` 4x every second during passive video playback!
    func scheduleInteractionStateCheck() {
        qualityTask?.cancel()
        interactionCheckTask?.cancel()
        interactionCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.pollDisplayAndKioskState()
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            await self.pollDisplayAndKioskState()
        }
    }

    private func startDisplayAndKioskWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollDisplayAndKioskState()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func pollDisplayAndKioskState() async {
        guard !polling, let serial = activeSerial, state.isStreaming, !isInStandby else { return }
        polling = true
        defer { polling = false }
        let id = mediaGeneration
        guard let info = await cli.queryDisplayAndFocusState(serial: serial), isActive(id) else { return }

        isCurrentlyOnRootHome = info.isRootHomeFeed

        if !info.isHongguoForeground && !isLaunching {
            appendLog("检测到意外切出红果，自动拉回前台")
            await cli.launchHongguoApp(serial: serial)
            guard isActive(id) else { return }
        }

        if info.rotation != androidRotation {
            androidRotation = info.rotation
            let nowLandscape = (info.rotation == 1 || info.rotation == 3)
            let wasLandscape = isLandscapeVideo
            isLandscapeVideo = nowLandscape
            updateWindowAspectLock()

            if !config.autoFullScreenOnLandscape || !nowLandscape {
                Task { @MainActor [weak self] in self?.fitWindowToOrientation() }
            }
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

    // MARK: - macOS Media Keys, AirPods & System Sleep/Power-Off Vault Protection

    private func registerMediaKeys() {
        let center = MPRemoteCommandCenter.shared()
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextEpisode() }
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousEpisode() }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "红果漫剧",
            MPMediaItemPropertyArtist: "Apple Silicon 原生专版",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0
        ]
    }

    private func registerSystemWorkspaceObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        let sleepObs = ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state.isStreaming, !self.isInStandby else { return }
                // Pause video and flush userdata before MacBook lid sleep
                self.sleeping = true
                self.stopMedia()
                if let serial = self.activeSerial, let adb = self.cli.findADB() {
                    _ = try? await self.cli.run(executable: adb, arguments: ["-s", serial, "shell", "input keyevent 127; sync"], timeoutSeconds: 5)
                }
            }
        }
        let powerOffObs = ws.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.synchronousShutdownForTermination()
            }
        }
        let wakeObs = ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sleeping else { return }
                self.sleeping = false
                await self.reconnectMedia()
            }
        }
        workspaceObservers = [sleepObs, wakeObs, powerOffObs]
    }

    // MARK: - Official APK Update & User Account Backup

    private func scheduleSilentUpdateCheck() {
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if let release = try? await self.updater.checkLatestOfficialRelease(), !Task.isCancelled,
               let latest = release.parsedVersion,
               let cur = self.installedVersion,
               latest.compare(cur, options: .numeric) == .orderedDescending {
                self.latestOfficialRelease = release
                self.availableUpdateVersion = latest
                self.appendLog("检测到红果漫剧官网新版：v\(latest)（当前 v\(cur)）")
            }
        }
    }

    func checkAndUpdateFromOfficialSite() async {
        isCheckingUpdate = true
        showToast("正在检查红果漫剧官网最新版本...")
        defer { isCheckingUpdate = false }
        do {
            let release = try await updater.checkLatestOfficialRelease()
            latestOfficialRelease = release
            let latest = release.parsedVersion ?? release.filename
            if let cur = installedVersion, let version = release.parsedVersion,
               version.compare(cur, options: .numeric) != .orderedDescending {
                availableUpdateVersion = nil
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
        showToast("正在无损覆盖安装并全量 ARM64 编译（保留登录态）...")
        do {
            try await cli.installAPK(serial: serial, apkURL: apkURL)
            await cli.optimizeHongguoAOT(serial: serial, fullSpeed: true)
            installedVersion = await cli.installedHongguoVersion(serial: serial)
            availableUpdateVersion = nil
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
        let renderer = metalRenderer
        videoClient.onMmapAttached = { renderer.attachMmap(pointer: $0, length: $1) }
        videoClient.onMmapWillDetach = { renderer.detachMmap() }
        videoClient.onFrame = { renderer.uploadFrame($0) }
        videoClient.onDisconnected = { [weak self] streamID in
            Task { @MainActor in
                guard let self, self.videoClient.isCurrent(streamID), !self.isInStandby else { return }
                self.appendLog("画面已断开，正在自动重连")
                self.reconnectTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self, !Task.isCancelled, self.videoClient.isCurrent(streamID) else { return }
                    self.reconnectTask = nil
                    await self.reconnectMedia()
                }
            }
        }

        let output = audioClient
        controlClient.onPCM = { output.receive($0, from: .direct) }
        fallback.onPCM = { output.receive($0, from: .fallback) }
        controlClient.onDisconnected = { [weak self] in
            Task { @MainActor in
                guard let self, let serial = self.activeSerial, !self.isInStandby,
                      self.audioClient.source == .direct, !self.controlClient.isStreamingAudio else { return }
                self.recoverSound(serial: serial)
            }
        }
        fallback.onDisconnected = { [weak self] in
            Task { @MainActor in
                guard let self, let serial = self.activeSerial, !self.isInStandby,
                      self.audioClient.source == .fallback else { return }
                self.recoverSound(serial: serial)
            }
        }
        audioClient.onFailure = { [weak self] in
            guard let self, let serial = self.activeSerial, !self.isInStandby else { return }
            self.recoverSound(serial: serial)
        }
        fallback.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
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

    private func recoverSound(serial: String) {
        let repeated = lastDisconnect.map { Date().timeIntervalSince($0) < 10 } ?? false
        lastDisconnect = Date()
        appendLog("音频断开，正在恢复")
        startAudio(serial: serial, preferDirect: !repeated, delay: repeated ? 1500 : 250)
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
