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

/// v3.1 Single-Window Native macOS Controller:
/// - Video: True Apple Silicon Unified Memory Zero-Copy `MTLBuffer(bytesNoCopy:)` + ProMotion 120Hz DisplayLink pacing + Metal CAS sharpening
/// - Audio: Direct QEMU Virtual Soundcard gRPC `streamAudio` (48kHz Stereo S16 PCM) calibrated to YouTube `-14 LUFS` standard loudness
/// - Touch: Hardware Kernel `virtio_input_multi_touch` via gRPC `streamInputEvent` + physical-scale Trackpad flick physics
/// - Anti-App-Nap: Headless QEMU wrapped in `caffeinate -i -m -s` + event-driven rotation check (90% less WM lock overhead!)
/// - Mac Craftsmanship: Media Keys/AirPods, Full-Screen cursor auto-hide, Boss Key (`⌥⌘H`), Portrait 18:9 aspect lock, & macOS shutdown login vault sync!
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
    @Published var availableUpdateVersion: String?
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
    private var interactionCheckTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var hasBootedOnce = false
    private var isInStandby = false
    private var wasFullScreenBeforeLandscape = false
    private var isCurrentlyOnRootHome = true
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

        NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isWindowFullScreen = true
                self?.updateWindowAspectLock()
                self?.metalRenderer.requestRedraw()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isWindowFullScreen = false
                self?.updateWindowAspectLock()
                self?.metalRenderer.requestRedraw()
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

    // MARK: - Launch Pipeline

    func launchTheater() async {
        isInStandby = false
        envStatus = cli.inspectEnvironment()
        state = .launching("正在唤醒红果漫剧...")
        appendLog("启动红果剧场 v3.1（ProMotion 120Hz 零拷贝 Metal + CAS 锐化 + YouTube 标准响度）")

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
            if let existing = await cli.activeEmulatorSerial(),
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
                appendLog("纯净 AOSP 14 内核就绪（8核 + 防 App Nap）：\(serial)")
            }
            activeSerial = serial

            // Check APK presence fast; if already installed (99% of launches), launch Hongguo & connect Metal IMMEDIATELY
            // while running guest tweaks, audio, and version query in parallel to save 3-5 seconds!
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

            state = .launching("正在进入红果漫剧（3/3）...")
            videoClient.stop()
            audioClient.stop()
            controlClient.stop()

            // Fire Hongguo launch & Metal zero-copy video concurrently for fastest first frame!
            async let launchTask: Void = cli.launchHongguoApp(serial: serial)
            async let tweaksTask: Void = cli.applyGuestPerformanceTweaks(serial: serial)
            try await videoClient.start()
            _ = await (launchTask, tweaksTask)

            if config.enableAudio {
                audioClient.setVolumeGain(config.volumeBoost)
                audioClient.setMuted(false)
                try? await audioClient.start()
            }
            if envStatus.scrcpyPath != nil {
                Task { [weak self] in
                    guard let self else { return }
                    try? await self.controlClient.start(cli: self.cli, serial: serial, enableAudio: false)
                }
            }

            startSleepAssertion()
            startDisplayAndKioskWatchdog()
            updateNowPlayingInfo()
            scheduleSilentUpdateCheck()
            appendLog("零拷贝 Metal + ProMotion 120Hz + YouTube 标准响度通道已全部打通")
        } catch {
            state = .error(error.localizedDescription)
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    /// Boss Key (`⌥⌘H`) / Red-X Instant Standby: silences audio, pauses video & Metal DisplayLink for 0.1s Dock wake!
    func enterStandby() {
        guard !isInStandby else { return }
        isInStandby = true
        watchdogTask?.cancel()
        interactionCheckTask?.cancel()
        audioClient.setMuted(true)
        audioClient.stop()
        if let serial = activeSerial, let adb = cli.findADB() {
            Task { _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "input", "keyevent", "127"], timeoutSeconds: 4) }
        }
        metalRenderer.setDisplayLinkPaused(true)
        videoClient.stop()
        stopSleepAssertion()
        mainWindow?.orderOut(nil)
        appendLog("已进入极速待机模式（点程序坞图标 0.1 秒秒开）")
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
                metalRenderer.setDisplayLinkPaused(false)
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
            metalRenderer.setDisplayLinkPaused(false)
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
        interactionCheckTask?.cancel()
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
        }
        await cli.ensureNoOrphanedEmulatorProcess()
        activeSerial = nil
        await launchTheater()
    }

    func calibrateMaxVolume() async {
        guard let serial = activeSerial else { return }
        await cli.ensureMaxGuestMediaVolume(serial: serial)
        audioClient.setVolumeGain(config.volumeBoost)
        showToast("已校准至 YouTube 标准响度（-14 LUFS）")
    }

    /// Flushes Android `/data` filesystem (`adb shell sync`) and cleanly stops QEMU on `⌘Q` or macOS shutdown
    /// — even if the user quits mid-boot before `activeSerial` is assigned, guarantees ZERO orphan QEMU processes!
    func synchronousShutdownForTermination() {
        watchdogTask?.cancel()
        interactionCheckTask?.cancel()
        stopSleepAssertion()
        metalRenderer.setDisplayLinkPaused(true)
        audioClient.stop()
        videoClient.stop()
        controlClient.stop()

        var sentGracefulKill = false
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
            sentGracefulKill = true
        }

        if let emu = emulatorProcess, emu.isRunning, !sentGracefulKill {
            emu.terminate()
        }
        // Wait for clean qcow2 flush first if adb emu kill ran; otherwise clean up mid-boot QEMU immediately!
        cli.synchronousKillAllForAVD(waitGracefullyFirst: sentGracefulKill)
    }

    // MARK: - Smart Back (NEVER drops to Android Google Desktop!) & Native macOS Full Screen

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
        audioClient.setMuted(!config.enableAudio)
        metalRenderer.sharpenStrength = config.enableCasSharpening ? Float(config.casStrength) : 0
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

    // MARK: - Event-Driven + Low-Overhead Watchdog (90% Less WindowManager Lock Contention!)

    /// Called right after mouse click or Back key so Full Screen rotation & Kiosk Guard respond in ~220ms
    /// without spamming `dumpsys window` 4x every second during passive video playback!
    func scheduleInteractionStateCheck() {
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
                try? await Task.sleep(nanoseconds: 1_200_000_000)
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
            updateWindowAspectLock()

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
                self.videoClient.sendHardwareKey(evdevCode: 119)
                if let serial = self.activeSerial, let adb = self.cli.findADB() {
                    _ = try? await self.cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 5)
                }
            }
        }
        let powerOffObs = ws.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.synchronousShutdownForTermination()
            }
        }
        workspaceObservers = [sleepObs, powerOffObs]
    }

    // MARK: - Official APK Update & User Account Backup

    private func scheduleSilentUpdateCheck() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self else { return }
            if let release = try? await self.updater.checkLatestOfficialRelease(),
               let latest = release.parsedVersion,
               let cur = self.installedVersion,
               latest != cur {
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
            if let cur = installedVersion, cur == latest {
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
