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
    @Published var isTextInputActive: Bool = false
    @Published var showSettings = false
    @Published var installedVersion: String?
    @Published private(set) var compilationStatus = "正在检查…"
    @Published private(set) var isMuted = false
    @Published var latestOfficialRelease: OfficialAPKRelease?
    @Published var availableUpdateVersion: String?
    @Published var isCheckingUpdate: Bool = false
    @Published var macClientUpdateStatus: MacClientUpdateStatus = .idle
    @Published var availableMacClientRelease: MacClientRelease?
    @Published var toastMessage: String?
    @Published var logs: [String] = []

    let cli = AndroidCLIAdapter()
    let updater = APKUpdater()
    let macUpdater = MacClientUpdater()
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
    @Published private(set) var isInStandby = false
    private var suspendedPlayback = false
    private var enteredForLandscape = false
    private var transition = FullScreenTransition()
    private var transitionRecovery: Task<Void, Never>?
    private var windowObservers: [NSObjectProtocol] = []
    private var repeatedLauncher = false
    @Published private var isInstalling = false
    private var portraitFrame: NSRect?
    private var isCurrentlyOnRootHome = true
    private var mediaGeneration = 0
    private var isLaunching = false
    private var isTerminating = false
    private var shutdown: EmulatorShutdown?
    private var polling = false
    private var qualityTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var macUpdateTask: Task<Void, Never>?
    private var didSilentMacUpdateCheck = false
    private var sleeping = false
    private var isBackingUp = false
    private var standbyTask: Task<Void, Never>?
    private var lastDisconnect: Date?
    private var toastTask: Task<Void, Never>?

    private static let logFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        self.config = RuntimeConfig.load()
        self.envStatus = cli.inspectEnvironment()
        audioClient.setVolumeGain(isMuted ? 0 : config.volumeBoost)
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

        let center = NotificationCenter.default
        windowObservers.forEach { center.removeObserver($0) }
        windowObservers.removeAll()
        windowObservers.append(center.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.enteredForLandscape, !self.isLandscapeVideo else { return }
                self.enteredForLandscape = false
                self.setFullScreen(false)
            }
        })
        for (name, entering, complete) in [
            (NSWindow.willEnterFullScreenNotification, true, false),
            (NSWindow.willExitFullScreenNotification, false, false),
            (NSWindow.didEnterFullScreenNotification, true, true),
            (NSWindow.didExitFullScreenNotification, false, true)
        ] {
            windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if complete { self?.finishFullScreen(entering) }
                    else { self?.trackFullScreen(entering) }
                }
            })
        }
    }

    private func trackFullScreen(_ entering: Bool) {
        transition.started(entering)
        transitionRecovery?.cancel()
        transitionRecovery = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, let win = self.mainWindow else { return }
            self.finishFullScreen(win.styleMask.contains(.fullScreen))
        }
    }

    private func finishFullScreen(_ full: Bool) {
        transitionRecovery?.cancel()
        let next = transition.finished(full)
        guard !isTerminating else { return }
        isWindowFullScreen = full
        updateWindowAspectLock()
        if !full {
            fitWindowToOrientation()
            mainWindow?.level = config.alwaysOnTop ? .floating : .normal
            NSCursor.setHiddenUntilMouseMoves(false)
        }
        metalRenderer.requestRedraw()
        if let next {
            Task { @MainActor [weak self] in self?.setFullScreen(next) }
        }
    }

    private func setFullScreen(_ target: Bool) {
        guard let win = mainWindow, !isInStandby, !isTerminating, win.attachedSheet == nil,
              transition.request(target, current: win.styleMask.contains(.fullScreen)) else { return }
        if target && win.level == .floating { win.level = .normal }
        trackFullScreen(target)
        win.toggleFullScreen(nil)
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
        guard let win = mainWindow, transition.destination == nil, !isWindowFullScreen, !win.styleMask.contains(.fullScreen),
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
        defer {
            isLaunching = false
            if isInStandby && !isTerminating && !suspendedPlayback { pauseGuestForStandby() }
        }
        isInStandby = false
        stopMedia()
        metalRenderer.prepareFrames(width: config.resolution.width, height: config.resolution.height)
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
            guard !isTerminating else { return }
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
                    guard !isTerminating else { return }
                    state = .launching(attempt == 1 ? "正在启动播放环境…" : "检测到残留锁，正在自动清理并重试启动...")
                    await cli.ensureNoOrphanedEmulatorProcess()
                    guard !isTerminating else { return }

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
                                    self.state = .launching("正在准备播放器 · \(elapsed) 秒")
                                } else {
                                    self.state = .launching("正在启动播放环境 · \(elapsed) 秒")
                                }
                            }
                        }
                        bootedSerial = s
                        break
                    } catch {
                        guard !isTerminating else { return }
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
            guard !isTerminating else { return }
            activeSerial = serial

            // Preserve the installed APK and its user data across restarts.
            async let initialPackage = cli.installedGuestPackage(serial: serial)
            await cli.applyGuestPerformanceTweaks(serial: serial)
            var package = try await initialPackage
            guard !isTerminating else { return }
            if package == nil {
                var apkURL = RuntimeConfig.latestAPKFile
                let stage = !FileManager.default.fileExists(atPath: apkURL.path)
                if stage {
                    state = .downloadingAPK(0, "正在从官网拉取红果漫剧官方原版...")
                    let release = try await updater.checkLatestOfficialRelease()
                    latestOfficialRelease = release
                    apkURL = try await updater.stagedDownload(from: release) { [weak self] fraction, rec, tot in
                        Task { @MainActor in
                            self?.state = .downloadingAPK(fraction, String(format: "正在下载官网原版：%.1f / %.1f MB", Double(rec) / 1_048_576, Double(tot) / 1_048_576))
                        }
                    }
                }
                defer { if stage { try? FileManager.default.removeItem(at: apkURL) } }
                state = .launching("正在安装红果漫剧…")
                try await cli.installAPK(serial: serial, apkURL: apkURL)
                state = .launching("正在优化首次播放，可能需要几分钟…")
                await cli.optimizeHongguoAOT(serial: serial)
                package = try await cli.installedGuestPackage(serial: serial)
                if package != nil && stage { try? APKUpdater.promote(apkURL) }
            }
            guard let package else { throw POSIXError(.ENOENT) }
            installedVersion = package.version
            compilationStatus = package.summary
            appendLog("红果 v\(package.version) · \(package.summary)")
            guard !isInStandby, !isTerminating else { return }
            state = .launching("正在打开红果漫剧…")
            let id = mediaGeneration
            try await connectMedia(serial: serial, id: id, launchPlayer: true)
            guard isActive(id) else { return }
            scheduleSilentUpdateCheck()
        } catch is CancellationError {
            if !isInStandby, !isTerminating, !state.isStreaming, activeSerial != nil {
                await reconnectMedia()
            }
        } catch {
            if !isInStandby, !isTerminating { reportMediaError(error) }
        }
    }

    private func isActive(_ id: Int) -> Bool {
        mediaGeneration == id && !isInStandby && !isTerminating && !Task.isCancelled
    }

    private func stopMedia() {
        mediaGeneration += 1
        isTextInputActive = false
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

    private func connectMedia(serial: String, id: Int, launchPlayer: Bool = false) async throws {
        guard isActive(id) else { throw CancellationError() }
        async let ready = launchPlayer ? cli.launchHongguoApp(serial: serial) : true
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
        // Warm the actual drawable below the launch overlay. An early gRPC
        // reply may be Android's launcher, or a cleared, not yet presented surface.
        metalRenderer.setDisplayLinkPaused(false)
        guard await ready else {
            throw NSError(domain: "HongguoManju", code: 7010, userInfo: [
                NSLocalizedDescriptionKey: "红果漫剧没有成功打开，请重试。"
            ])
        }
        guard isActive(id) else { throw CancellationError() }
        // Avoid exposing Android's blank starting window. No fixed wait on
        // live frames or reconnects. A mostly white login page must remain usable.
        if launchPlayer {
            state = .launching("正在准备首个画面…")
            let deadline = ContinuousClock.now + .seconds(8)
            // The first valid Metal frame can still be the Android launcher.
            // Stop querying as soon as the real window gains focus.
            while ContinuousClock.now < deadline {
                let display = await cli.displayHandoff(serial: serial)
                guard isActive(id) else { throw CancellationError() }
                guard display?.starting == true else { break }
                try await Task.sleep(for: .milliseconds(320))
                guard isActive(id) else { throw CancellationError() }
            }
            let blankDeadline = min(deadline, ContinuousClock.now + .milliseconds(900))
            while ContinuousClock.now < blankDeadline && metalRenderer.isBlankLaunchSurface() {
                try await Task.sleep(for: .milliseconds(60))
                guard isActive(id) else { throw CancellationError() }
            }
        }
        let start = metalRenderer.stats().presented
        metalRenderer.requestRedraw()
        for _ in 0..<18 {
            if metalRenderer.stats().presented > start || mainWindow?.occlusionState.contains(.visible) != true { break }
            try await Task.sleep(for: .milliseconds(16))
            guard isActive(id) else { throw CancellationError() }
        }
        repeatedLauncher = false
        state = .streaming
        startSleepAssertion()
        startDisplayAndKioskWatchdog()
        updateNowPlayingInfo()
        appendLog("Metal 画面已连接")
    }

    // Negotiate audio independently. The video surface and input survive audio failures.
    private func startAudio(serial: String, preferDirect: Bool = true, delay: Int = 0) {
        stopAudio()
        let id = mediaGeneration
        audioClient.setVolumeGain(isMuted ? 0 : config.volumeBoost)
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
        guard !isInStandby, !isTerminating else { return }
        isInStandby = true
        suspendedPlayback = state.isStreaming
        // Hiding the entire app also leaves its native full-screen Space.
        // Ordering out just the window can strand the user in an empty Space.
        NSCursor.setHiddenUntilMouseMoves(false)
        NSApp.hide(nil)
        if suspendedPlayback { state = .launching("正在恢复播放…") }
        stopMedia()
        if suspendedPlayback || !isLaunching { pauseGuestForStandby() }
        appendLog("待机中，音视频与防休眠已停止")
    }

    private func pauseGuestForStandby() {
        guard let serial = activeSerial, let adb = cli.findADB() else { return }
        // Some episodes ignore media keys. Freeze only the dedicated guest.
        let previous = standbyTask
        standbyTask = Task { [weak self] in
            await previous?.value
            guard let self, self.isInStandby, !self.isTerminating,
                  await self.cli.activeEmulatorSerial() == serial,
                  self.isInStandby, !Task.isCancelled else { return }
            _ = try? await self.cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 3)
            guard self.isInStandby, !self.isTerminating,
                  await self.cli.activeEmulatorSerial() == serial,
                  !Task.isCancelled, self.isInStandby else { return }
            _ = try? await self.cli.run(executable: adb, arguments: ["-s", serial, "emu", "avd", "stop"], timeoutSeconds: 3)
        }
    }

    func wakeFromStandby() {
        guard !isTerminating else { return }
        resumeStandbyIfNeeded()
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate()
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    func resumeStandbyIfNeeded() {
        guard isInStandby, !isTerminating else { return }
        isInStandby = false
        // A boot still in progress will enter connectMedia itself.
        if suspendedPlayback {
            Task { await reconnectMedia() }
        } else if !isLaunching {
            // A hidden launch might have stopped before starting the player.
            Task { [weak self] in
                guard let self else { return }
                await self.standbyTask?.value
                if !self.isInStandby && !self.isTerminating { await self.launchTheater() }
            }
        }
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
        audioClient.setVolumeGain(isMuted ? 0 : config.volumeBoost)
        showToast(verified ? "已校准 Android 媒体音量" : "未能确认 Android 媒体音量，请稍后重试")
    }

    @discardableResult
    func beginShutdownForTermination() -> EmulatorShutdown? {
        guard !isTerminating else { return shutdown }
        isTerminating = true
        isInStandby = true
        standbyTask?.cancel()
        macUpdateTask?.cancel()
        toastTask?.cancel()
        NSCursor.setHiddenUntilMouseMoves(false)
        if !NSApp.isHidden { NSApp.hide(nil) }
        stopMedia()
        guard emulatorProcess != nil || activeSerial != nil else { return nil }
        let job = EmulatorShutdown(cli: cli, serial: activeSerial, process: emulatorProcess)
        shutdown = job
        return job
    }

    // MARK: - Back navigation and native full screen

    func handleSmartBack() {
        if (transition.pending ?? isWindowFullScreen) && !isLandscapeVideo {
            toggleNativeFullScreen()
            return
        }

        if isLandscapeVideo {
            metalRenderer.beginRotationTransition()
            videoClient.sendHardwareKey(evdevCode: 158)
            scheduleInteractionStateCheck()
            return
        }

        if isCurrentlyOnRootHome {
            showToast("已在首页 · 按 ⌘Q 退出")
            return
        }

        videoClient.sendHardwareKey(evdevCode: 158)
        scheduleInteractionStateCheck()
    }

    func toggleNativeFullScreen() {
        let target = !(transition.pending ?? isWindowFullScreen)
        if isLandscapeVideo { enteredForLandscape = false }
        setFullScreen(target)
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
        InteractiveMetalView.syntheticTouchQueue.async {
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
        InteractiveMetalView.syntheticTouchQueue.async {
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

    func toggleMute() {
        guard config.enableAudio else { return }
        isMuted.toggle()
        audioClient.setVolumeGain(isMuted ? 0 : config.volumeBoost)
        showToast(isMuted ? "已静音" : "已恢复声音")
    }

    func saveConfig() {
        if !config.enableAudio { isMuted = false }
        config.save()
        audioClient.setVolumeGain(isMuted ? 0 : config.volumeBoost)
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

    /// The two early probes only read rotation. Detailed window counts are
    /// needed for Back and dialogs, but can wait until the activity settles.
    func scheduleInteractionStateCheck() {
        qualityTask?.cancel()
        interactionCheckTask?.cancel()
        let initial = androidRotation
        interactionCheckTask = Task { [weak self] in
            for delay in [80, 160, 360, 650] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self, self.state.isStreaming else { return }
                if delay <= 160 {
                    guard !self.polling, !self.isInstalling, let serial = self.activeSerial else { continue }
                    let id = self.mediaGeneration
                    let display = await self.cli.displayHandoff(serial: serial)
                    guard self.isActive(id) else { return }
                    if let rotation = display?.rotation, rotation != self.androidRotation {
                        self.applyRotation(rotation)
                        try? await Task.sleep(for: .milliseconds(360))
                        guard self.isActive(id) else { return }
                        await self.pollDisplayAndKioskState()
                        return
                    }
                } else {
                    await self.pollDisplayAndKioskState()
                }
                if self.androidRotation != initial { return }
            }
        }
    }

    private func startDisplayAndKioskWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollDisplayAndKioskState()
                // User clicks/gestures already trigger immediate probes via scheduleInteractionStateCheck().
                // Reduce background WindowManagerService lock polls during steady playback.
                let seconds = self.repeatedLauncher ? 1 : (self.isTextInputActive ? 3 : 10)
                try? await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(300))
            }
        }
    }

    private func pollDisplayAndKioskState() async {
        guard !polling, !isInstalling, let serial = activeSerial, state.isStreaming, !isInStandby else { return }
        polling = true
        defer { polling = false }
        let id = mediaGeneration
        guard let info = await cli.queryDisplayAndFocusState(serial: serial), isActive(id) else { return }
        if isTextInputActive != info.isTextInputActive {
            isTextInputActive = info.isTextInputActive
        }
        if let rotation = info.rotation, rotation != androidRotation {
            applyRotation(rotation)
        }
        guard let focus = info.focus else { return }
        isCurrentlyOnRootHome = focus.isRootHomeFeed
        let launcher = !focus.isHongguoForeground && !isLaunching
        if launcher && repeatedLauncher {
            repeatedLauncher = false
            appendLog("正在返回红果漫剧")
            await cli.launchHongguoApp(serial: serial)
        } else {
            repeatedLauncher = launcher
        }
    }

    private func applyRotation(_ rotation: Int) {
        let wasLandscape = isLandscapeVideo
        let landscape = rotation == 1 || rotation == 3
        metalRenderer.beginRotationTransition()
        metalRenderer.androidRotation = rotation
        androidRotation = rotation
        isLandscapeVideo = landscape
        updateWindowAspectLock()
        guard wasLandscape != landscape else { return }

        if landscape {
            enteredForLandscape = config.autoFullScreenOnLandscape &&
                !(transition.pending ?? isWindowFullScreen) && mainWindow?.attachedSheet == nil
            if enteredForLandscape { setFullScreen(true) }
            else { fitWindowToOrientation() }
        } else {
            // AppKit can't exit full screen while a settings sheet is attached.
            if enteredForLandscape && mainWindow?.attachedSheet != nil { return }
            if enteredForLandscape { setFullScreen(false) }
            enteredForLandscape = false
            Task { @MainActor [weak self] in self?.fitWindowToOrientation() }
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
                self?.beginShutdownForTermination()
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

    var currentMacVersion: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var canUpdate: Bool {
        state.isStreaming && activeSerial != nil && !isCheckingUpdate && !isInstalling
            && !isLaunching && !isInStandby && !isTerminating && !sleeping
    }

    func checkMacClientUpdate(userInitiated: Bool = true) async {
        guard !isTerminating else { return }
        if macClientUpdateStatus == .checking {
            if userInitiated { showToast("正在检查 Mac 客户端更新…") }
            return
        }
        if userInitiated {
            macClientUpdateStatus = .checking
        }
        do {
            let release = try await macUpdater.checkLatestRelease()
            guard !isTerminating, !Task.isCancelled else { return }
            if let current = currentMacVersion,
               MacClientUpdater.isNewer(latest: release.version, current: current) {
                availableMacClientRelease = release
                macClientUpdateStatus = .updateAvailable(release)
                appendLog("检测到 Mac 客户端新版：v\(release.version)（当前 v\(current)）")
                if userInitiated {
                    presentMacClientUpdateAlert(
                        title: "发现红果漫剧 Mac 客户端新版 v\(release.version)",
                        message: "当前版本为 v\(current)，GitHub 最新版本为 v\(release.version)。\n\n点击「前往下载」打开 GitHub Releases 获取新版 DMG，退出旧版后拖入应用程序覆盖即可，账号与观看记录会完整保留。",
                        downloadURL: release.releaseURL
                    )
                }
            } else {
                availableMacClientRelease = nil
                macClientUpdateStatus = .upToDate(latestVersion: release.version)
                if userInitiated {
                    let msg = currentMacVersion.map { "Mac 客户端已是最新版（v\($0)）" } ?? "GitHub 最新版为 v\(release.version)"
                    if isInStandby {
                        presentMacClientUpdateAlert(title: msg, message: "无需更新。", downloadURL: nil)
                    } else {
                        showToast(msg)
                    }
                }
            }
        } catch {
            guard !isTerminating, !Task.isCancelled else { return }
            if userInitiated {
                macClientUpdateStatus = .failed("暂时无法连接 GitHub")
                if isInStandby {
                    presentMacClientUpdateAlert(
                        title: "暂时无法连接 GitHub",
                        message: "请检查网络后重试，或直接打开 GitHub 发布页查看最新版本。",
                        downloadURL: RuntimeConfig.githubReleasesURL,
                        primaryTitle: "打开 GitHub 发布页"
                    )
                } else {
                    showToast("暂时无法连接 GitHub，可点发布页手动查看")
                }
            }
        }
    }

    private func presentMacClientUpdateAlert(
        title: String,
        message: String,
        downloadURL: URL?,
        primaryTitle: String = "前往下载"
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        if let downloadURL {
            alert.addButton(withTitle: primaryTitle)
            alert.addButton(withTitle: "稍后")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(downloadURL)
            }
        } else {
            alert.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    func openMacClientDownloadPage() {
        let url = availableMacClientRelease?.releaseURL ?? RuntimeConfig.githubReleasesURL
        NSWorkspace.shared.open(url)
    }

    private func scheduleSilentUpdateCheck() {
        if !didSilentMacUpdateCheck {
            didSilentMacUpdateCheck = true
            macUpdateTask?.cancel()
            macUpdateTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(35))
                guard let self, !Task.isCancelled, !self.isTerminating, !self.isInStandby else { return }
                await self.checkMacClientUpdate(userInitiated: false)
            }
        }
        guard !isCheckingUpdate else { return }
        updateTask?.cancel()
        let id = mediaGeneration
        updateTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, self.isActive(id), self.canUpdate,
                  let release = try? await self.updater.checkLatestOfficialRelease(),
                  self.isActive(id), self.canUpdate, let latest = release.parsedVersion,
                  let cur = self.installedVersion,
                  latest.compare(cur, options: .numeric) == .orderedDescending else { return }
            self.latestOfficialRelease = release
            self.availableUpdateVersion = latest
            self.appendLog("检测到红果漫剧官网新版：v\(latest)（当前 v\(cur)）")
        }
    }

    func checkAndUpdateFromOfficialSite() async { await runAPKUpdate(local: nil) }
    func importAndInstallLocalAPK(_ url: URL) async { await runAPKUpdate(local: url) }

    /// Take the same main-actor gate for shortcuts, menu commands, file drops and imports.
    private func runAPKUpdate(local: URL?) async {
        guard canUpdate, let serial = activeSerial else {
            if !isInStandby && !isTerminating {
                showToast(isCheckingUpdate ? "正在处理另一个安装包" : "请等播放器就绪后再更新")
            }
            return
        }
        let id = mediaGeneration
        isCheckingUpdate = true
        updateTask?.cancel()
        let task = Task {
            await self.performAPKUpdate(local: local, serial: serial, id: id)
        }
        updateTask = task
        await task.value
        isCheckingUpdate = false
        updateTask = nil
    }

    private func performAPKUpdate(local: URL?, serial: String, id: Int) async {
        let previous = installedVersion
        var installed = false
        defer { isInstalling = false }
        do {
            let staged: URL
            var expected: String?
            if let local {
                showToast("正在检查安装包…")
                staged = try await updater.stagedImport(local)
            } else {
                showToast("正在检查红果漫剧官网版本…")
                let release = try await updater.checkLatestOfficialRelease()
                guard isActive(id), activeSerial == serial else { return }
                latestOfficialRelease = release
                expected = release.parsedVersion
                if let previous, let expected, expected.compare(previous, options: .numeric) != .orderedDescending {
                    availableUpdateVersion = nil
                    showToast("当前已是官网最新版（v\(previous)）")
                    return
                }
                showToast("正在下载红果漫剧…")
                staged = try await updater.stagedDownload(from: release) { [weak self] fraction, _, _ in
                    let percent = Int(fraction * 100)
                    guard [25, 50, 75].contains(percent) else { return }
                    Task { @MainActor in
                        guard let self, self.isActive(id), self.isCheckingUpdate, !self.isInstalling else { return }
                        self.showToast("正在下载红果漫剧 · \(percent)%")
                    }
                }
            }
            defer { try? FileManager.default.removeItem(at: staged) }
            guard isActive(id), activeSerial == serial else { return }
            guard await cli.activeEmulatorSerial() == serial else { throw POSIXError(.ENOTCONN) }
            guard isActive(id), activeSerial == serial else { return }
            isInstalling = true
            showToast("正在安装红果更新…")
            try await cli.installAPK(serial: serial, apkURL: staged)
            installed = true
            guard isActive(id), activeSerial == serial else { return }
            state = .launching("正在为新版本优化播放，可能需要几分钟…")
            compilationStatus = "正在预编译…"
            await cli.optimizeHongguoAOT(serial: serial)
            guard isActive(id), activeSerial == serial else { return }
            let package = try await cli.installedGuestPackage(serial: serial)
            guard isActive(id), activeSerial == serial else { return }
            let version = try APKUpdater.verifiedVersion(package?.version, previous: previous, expected: expected)
            installedVersion = version
            compilationStatus = package?.summary ?? "系统管理"
            if let latest = availableUpdateVersion, latest.compare(version, options: .numeric) != .orderedDescending {
                availableUpdateVersion = nil
            }
            do { try APKUpdater.promote(staged) }
            catch { appendLog("已安装 v\(version)，但未能更新本地安装包缓存。") }

            state = .launching("正在重新打开红果漫剧…")
            let launched = await cli.launchHongguoApp(serial: serial)
            guard isActive(id), activeSerial == serial else { return }
            guard launched else {
                reportMediaError(NSError(domain: "APKUpdater", code: 3004, userInfo: [
                    NSLocalizedDescriptionKey: "已安装 v\(version)，但红果漫剧未能打开。请重试。"
                ]))
                return
            }
            state = .streaming
            showToast(previous == version ? "已重新安装红果漫剧 v\(version)" : "已安装红果漫剧 v\(version)")
            if let adb = cli.findADB() {
                _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
            }
        } catch {
            guard isActive(id), activeSerial == serial else { return }
            if installed {
                compilationStatus = "待确认"
                reportMediaError(error)
            } else {
                showToast("更新失败：\(error.localizedDescription)")
            }
        }
    }

    func backupUserAccountData() async {
        guard !isBackingUp else {
            showToast("正在备份账户数据，请稍候…")
            return
        }
        let userdata = RuntimeConfig.avdDirectory.appendingPathComponent("userdata-qemu.img.qcow2")
        guard FileManager.default.fileExists(atPath: userdata.path) else {
            showToast("尚未生成账户数据文件")
            return
        }
        isBackingUp = true
        defer { isBackingUp = false }
        showToast("正在同步并备份账户数据…")

        let serial = activeSerial
        let adb = cli.findADB()
        var pausedForCopy = false
        if let serial, let adb, await cli.activeEmulatorSerial() == serial {
            _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "sync"], timeoutSeconds: 8)
            // Freeze the dedicated guest briefly so QEMU's qcow2 metadata stays consistent during copy.
            if let stop = try? await cli.run(executable: adb, arguments: ["-s", serial, "emu", "avd", "stop"], timeoutSeconds: 3),
               stop.isSuccess {
                pausedForCopy = true
            }
        }
        defer {
            if pausedForCopy, let serial, !isInStandby, !isTerminating {
                Task { [weak self] in await self?.cli.resumeIfPaused(serial: serial) }
            }
        }

        let backupDir = RuntimeConfig.backupDirectory
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let dest = backupDir.appendingPathComponent("hongguo-account-\(formatter.string(from: Date())).qcow2")
        let temp = backupDir.appendingPathComponent(".hongguo-backup-\(UUID().uuidString).qcow2")
        do {
            try await Task.detached(priority: .utility) {
                let fm = FileManager.default
                try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                do {
                    try fm.copyItem(at: userdata, to: temp)
                    try fm.moveItem(at: temp, to: dest)
                } catch {
                    try? fm.removeItem(at: temp)
                    throw error
                }
            }.value
            if pausedForCopy, let serial, !isInStandby, !isTerminating {
                pausedForCopy = false
                await cli.resumeIfPaused(serial: serial)
            }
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
                guard let self, self.videoClient.isCurrent(streamID),
                      !self.isInStandby, !self.isInstalling else { return }
                self.appendLog("画面已断开，正在自动重连")
                self.reconnectTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self, !Task.isCancelled, self.videoClient.isCurrent(streamID),
                          !self.isInstalling else { return }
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
        logs.append("[\(Self.logFormatter.string(from: Date()))] \(message)")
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
