import AppKit
import Combine
import Foundation
import SwiftUI

enum EnginePhase: Equatable {
    case idle
    case bootstrapping
    case bootingKernel
    case downloadingAPK(Double)
    case installingAPK
    case running
    case stopping
    case error(String)

    var label: String {
        switch self {
        case .idle: return "准备就绪"
        case .bootstrapping: return "正在自动配置 Apple Silicon 运行环境..."
        case .bootingKernel: return "正在启动 Pure AOSP 15 Metal 内核..."
        case .downloadingAPK(let p): return String(format: "正在从官网拉取红果漫剧（%.0f%%）...", p * 100)
        case .installingAPK: return "正在安装并预编译 ARM64 原生指令..."
        case .running: return "剧场放映中"
        case .stopping: return "正在保存快照并安全关闭..."
        case .error(let msg): return "运行异常：\(msg)"
        }
    }

    var isBusy: Bool {
        switch self {
        case .bootstrapping, .bootingKernel, .downloadingAPK, .installingAPK, .stopping:
            return true
        default:
            return false
        }
    }
}

@MainActor
final class HongguoController: ObservableObject {
    @Published var config: RuntimeConfig
    @Published var envStatus: EnvironmentStatus
    @Published var phase: EnginePhase = .idle
    @Published var activeSerial: String?
    @Published var installedVersion: String?
    @Published var latestOfficialRelease: OfficialAPKRelease?
    @Published var isCheckingUpdate: Bool = false
    @Published var statusNote: String = "Apple Silicon Metal 直出 · 零软编码延迟"
    @Published var cpuPercent: Double = 0
    @Published var ramMB: Int = 0
    @Published var logs: [String] = []
    @Published var isDisplayWindowActive: Bool = false

    let cli = AndroidCLIAdapter()
    let updater = APKUpdater()
    let floatingHUD = FloatingHUDController()

    private var emulatorProcess: Process?
    private var scrcpyProcess: Process?
    private var monitorTask: Task<Void, Never>?
    private var sleepActivity: NSObjectProtocol?

    init() {
        self.config = RuntimeConfig.load()
        self.envStatus = cli.inspectEnvironment()
        appendLog("红果漫剧 macOS 专版已启动（\(config.refreshRateHz)Hz / \(config.displayMode.rawValue)）")

        Task {
            await detectExistingSession()
        }
    }

    func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("[\(formatter.string(from: Date()))] \(message)")
        if logs.count > 250 {
            logs.removeFirst(logs.count - 250)
        }
    }

    func refreshEnvironment() {
        envStatus = cli.inspectEnvironment()
    }

    func saveConfig() {
        config.save()
        try? cli.applyAVDConfig(config: config)
        if phase == .running {
            if config.showFloatingHUD {
                showHUD()
            } else {
                floatingHUD.hide()
            }
        }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        for win in NSApp.windows where win.canBecomeMain && !(win is NSPanel) {
            win.makeKeyAndOrderFront(nil)
        }
    }

    func hideMainWindowIfConfigured() {
        guard config.autoHideMainWindowWhenRunning else { return }
        for win in NSApp.windows where win.canBecomeMain && !(win is NSPanel) {
            win.orderOut(nil)
        }
    }

    private func showHUD() {
        guard config.showFloatingHUD else { return }
        floatingHUD.show(controller: self) { [weak self] in
            self?.showMainWindow()
        }
    }

    private func detectExistingSession() async {
        refreshEnvironment()
        if let serial = await cli.activeEmulatorSerial() {
            activeSerial = serial
            installedVersion = await cli.installedHongguoVersion(serial: serial)
            phase = .running
            isDisplayWindowActive = (config.displayMode == .directEmulator)
            statusNote = "红果漫剧 v\(installedVersion ?? "-") 正在运行（\(config.refreshRateHz)Hz Metal）"
            appendLog("已接管运行中的内核：\(serial)")
            startSleepAssertion()
            startResourceMonitor()
            showHUD()
        }
    }

    // MARK: - Environment Bootstrap

    func bootstrapEnvironment() async {
        guard !phase.isBusy else { return }
        phase = .bootstrapping
        statusNote = "首次启动正在自动配置 M 芯片底层环境..."
        appendLog("开始一键环境配置")

        do {
            try await cli.bootstrapMissingTools { [weak self] line in
                Task { @MainActor in
                    self?.statusNote = line
                    self?.appendLog(line)
                }
            }
            refreshEnvironment()
            phase = .idle
            statusNote = "环境就绪，点击「进入红果剧场」即刻观看"
        } catch {
            phase = .error(error.localizedDescription)
            statusNote = error.localizedDescription
            appendLog("环境配置失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Launch & Lifecycle

    func startHongguo(coldBoot: Bool = false) async {
        guard !phase.isBusy else { return }
        refreshEnvironment()

        let envReady = config.displayMode == .pureWindow ? envStatus.isReadyForPureWindow : envStatus.isReadyForDirectEmulator
        if !envReady {
            await bootstrapEnvironment()
            refreshEnvironment()
            if case .error = phase { return }
        }

        do {
            let serial: String
            if let existing = await cli.activeEmulatorSerial() {
                serial = existing
                appendLog("复用正在运行的内核：\(serial)")
            } else {
                phase = .bootingKernel
                statusNote = "正在以 M 芯片 Metal + ASG 零拷贝通道拉起红果剧场..."
                appendLog("启动 AVD: \(RuntimeConfig.defaultAVDName) (\(config.cpuCores)核/\(config.ramMB)MB/\(config.refreshRateHz)Hz)")

                let proc = try cli.spawnEmulator(config: config, coldBoot: coldBoot) { [weak self] output in
                    let lines = output.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    guard let last = lines.last else { return }
                    if last.contains("ERROR") || last.contains("FATAL") || last.contains("Boot completed") {
                        Task { @MainActor in self?.appendLog("[Kernel] \(last)") }
                    }
                }
                emulatorProcess = proc
                proc.terminationHandler = { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        if self.phase == .running {
                            self.phase = .idle
                            self.activeSerial = nil
                            self.isDisplayWindowActive = false
                            self.floatingHUD.hide()
                            self.stopSleepAssertion()
                            self.statusNote = "红果剧场已关闭"
                            self.showMainWindow()
                        }
                    }
                }

                serial = try await cli.waitForEmulatorBoot(timeoutSeconds: 95)
                appendLog("内核启动完成：\(serial)")
            }

            activeSerial = serial
            await cli.applyGuestPerformanceTweaks(serial: serial, disableGMS: config.disableGMSBloat)

            var version = await cli.installedHongguoVersion(serial: serial)
            if version == nil {
                var apkURL = RuntimeConfig.latestAPKFile
                if !FileManager.default.fileExists(atPath: apkURL.path) {
                    phase = .downloadingAPK(0)
                    statusNote = "正在从官网自动下载红果漫剧官方原版 APK..."
                    let release = try await updater.checkLatestOfficialRelease()
                    latestOfficialRelease = release
                    apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, received, total in
                        Task { @MainActor in
                            self?.phase = .downloadingAPK(fraction)
                            self?.statusNote = String(format: "正在下载官网原版 APK：%.1f / %.1f MB", Double(received) / 1_048_576, Double(total) / 1_048_576)
                        }
                    }
                }
                phase = .installingAPK
                statusNote = "正在安装红果漫剧并执行 ARM64 原生指令优化..."
                try await cli.installAPK(serial: serial, apkURL: apkURL)
                await cli.optimizeHongguoAOT(serial: serial, fullSpeed: false)
                version = await cli.installedHongguoVersion(serial: serial)
            }

            installedVersion = version
            await cli.setOrientation(serial: serial, mode: config.orientation)
            await cli.launchHongguoApp(serial: serial)

            if config.displayMode == .pureWindow {
                openOrRestartDisplayWindow(serial: serial)
            } else {
                isDisplayWindowActive = true
                focusEmulatorWindow()
            }

            phase = .running
            statusNote = "红果漫剧 v\(installedVersion ?? "-") · \(config.refreshRateHz)Hz Metal"
            startSleepAssertion()
            startResourceMonitor()
            showHUD()
            hideMainWindowIfConfigured()
        } catch {
            phase = .error(error.localizedDescription)
            statusNote = error.localizedDescription
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    func restartWithCurrentPerformanceConfig() async {
        await stopAll()
        await startHongguo(coldBoot: true)
    }

    func openOrRestartDisplayWindow(serial: String? = nil) {
        guard let targetSerial = serial ?? activeSerial else { return }
        if config.displayMode == .directEmulator {
            focusEmulatorWindow()
            return
        }

        if let existing = scrcpyProcess, existing.isRunning {
            existing.terminate()
        }

        do {
            let proc = try cli.spawnScrcpyWindow(serial: targetSerial, config: config) { [weak self] out in
                let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.contains("ERROR") || trimmed.contains("WARN") {
                    Task { @MainActor in self?.appendLog("[Display] \(trimmed)") }
                }
            }
            scrcpyProcess = proc
            isDisplayWindowActive = true
            proc.terminationHandler = { [weak self] _ in
                Task { @MainActor in
                    self?.isDisplayWindowActive = false
                    self?.appendLog("悬浮观看窗口已关闭")
                }
            }
        } catch {
            appendLog("打开悬浮窗口失败：\(error.localizedDescription)")
            statusNote = "打开悬浮窗口失败：\(error.localizedDescription)"
        }
    }

    func focusEmulatorWindow() {
        for app in NSWorkspace.shared.runningApplications {
            let name = app.localizedName ?? ""
            let exe = app.executableURL?.lastPathComponent ?? ""
            if exe.contains("qemu-system") || name.contains("Emulator") || name.contains("qemu") {
                app.activate(options: [.activateAllWindows])
                break
            }
        }
    }

    func stopAll() async {
        phase = .stopping
        statusNote = "正在保存快速启动快照并安全关闭..."
        monitorTask?.cancel()
        monitorTask = nil
        floatingHUD.hide()
        stopSleepAssertion()

        if let scrcpy = scrcpyProcess, scrcpy.isRunning { scrcpy.terminate() }
        scrcpyProcess = nil
        isDisplayWindowActive = false

        let serial: String?
        if let current = activeSerial {
            serial = current
        } else {
            serial = await cli.activeEmulatorSerial()
        }
        if let serial {
            await cli.gracefulStopEmulator(serial: serial)
            for _ in 0..<25 {
                let running = await cli.queryEmulatorResourceUsage() != nil
                if !running { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        if let emu = emulatorProcess, emu.isRunning { emu.terminate() }
        emulatorProcess = nil
        activeSerial = nil
        cpuPercent = 0
        ramMB = 0
        phase = .idle
        statusNote = "已安全关闭，下次启动秒速恢复"
        showMainWindow()
    }

    func synchronousShutdownForTermination() {
        floatingHUD.hide()
        stopSleepAssertion()
        if let scrcpy = scrcpyProcess, scrcpy.isRunning { scrcpy.terminate() }
        if let adb = cli.findADB(), let serial = activeSerial {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["-s", serial, "emu", "kill"]
            p.environment = cli.buildEnvironment()
            try? p.run()
            p.waitUntilExit()
        } else if let emu = emulatorProcess, emu.isRunning {
            emu.terminate()
        }
    }

    // MARK: - Controls

    func toggleOrientation() async {
        let next: RuntimeConfig.OrientationMode = (config.orientation == .landscape) ? .portrait : .landscape
        config.orientation = next
        saveConfig()
        guard let serial = activeSerial else { return }
        await cli.setOrientation(serial: serial, mode: next)
    }

    func setOrientation(_ mode: RuntimeConfig.OrientationMode) async {
        config.orientation = mode
        saveConfig()
        guard let serial = activeSerial else { return }
        await cli.setOrientation(serial: serial, mode: mode)
    }

    func toggleAlwaysOnTop() {
        config.alwaysOnTop.toggle()
        saveConfig()
        if phase == .running && config.displayMode == .pureWindow && isDisplayWindowActive {
            openOrRestartDisplayWindow()
        }
    }

    func nextEpisode() async {
        guard let serial = activeSerial else { return }
        await cli.swipeNextEpisode(serial: serial, resolution: config.resolution)
    }

    func previousEpisode() async {
        guard let serial = activeSerial else { return }
        await cli.swipePreviousEpisode(serial: serial, resolution: config.resolution)
    }

    func togglePlayPause() async {
        guard let serial = activeSerial else { return }
        await cli.tapPlayPause(serial: serial, resolution: config.resolution)
    }

    func goBack() async {
        guard let serial = activeSerial else { return }
        await cli.sendBackKey(serial: serial)
    }

    func relaunchHongguoInsideKernel() async {
        guard let serial = activeSerial else { return }
        await cli.launchHongguoApp(serial: serial)
        if config.displayMode == .pureWindow {
            if !isDisplayWindowActive {
                openOrRestartDisplayWindow(serial: serial)
            }
        } else {
            focusEmulatorWindow()
        }
    }

    // MARK: - Official APK Check & Update

    func checkOfficialAPKUpdate() async {
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        do {
            let release = try await updater.checkLatestOfficialRelease()
            latestOfficialRelease = release
            let latest = release.parsedVersion ?? release.filename
            if let cur = installedVersion {
                statusNote = (cur == latest) ? "已是官网最新红果漫剧（v\(cur)）" : "发现官网新版 v\(latest)（当前 v\(cur)）"
            } else {
                statusNote = "官网最新版本：v\(latest)"
            }
            appendLog("官网版本检查：\(latest)")
        } catch {
            statusNote = "检查官网更新失败：\(error.localizedDescription)"
        }
    }

    func updateFromOfficialSite() async {
        guard !phase.isBusy else { return }
        let wasRunning = (phase == .running)
        do {
            let release: OfficialAPKRelease
            if let cached = latestOfficialRelease {
                release = cached
            } else {
                release = try await updater.checkLatestOfficialRelease()
                latestOfficialRelease = release
            }

            phase = .downloadingAPK(0)
            let apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, received, total in
                Task { @MainActor in
                    self?.phase = .downloadingAPK(fraction)
                    self?.statusNote = String(format: "正在下载官网新版：%.1f / %.1f MB", Double(received) / 1_048_576, Double(total) / 1_048_576)
                }
            }
            refreshEnvironment()

            let serial: String?
            if let current = activeSerial {
                serial = current
            } else {
                serial = await cli.activeEmulatorSerial()
            }
            if let serial {
                try await installLocalAPK(apkURL, serial: serial)
            } else {
                phase = .idle
                statusNote = "官网新版已就绪，点击「进入红果剧场」自动升级"
            }
        } catch {
            phase = wasRunning ? .running : .error(error.localizedDescription)
            statusNote = "更新失败：\(error.localizedDescription)"
        }
    }

    func importAndInstallLocalAPK(_ url: URL) async {
        guard url.pathExtension.lowercased() == "apk" else {
            statusNote = "请拖入有效的 .apk 安装包"
            return
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: RuntimeConfig.apkCacheDirectory, withIntermediateDirectories: true)
            let dest = RuntimeConfig.latestAPKFile
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: url, to: dest)
            refreshEnvironment()

            let serial: String?
            if let current = activeSerial {
                serial = current
            } else {
                serial = await cli.activeEmulatorSerial()
            }
            if let serial {
                try await installLocalAPK(dest, serial: serial)
            } else {
                statusNote = "已导入 \(url.lastPathComponent)，启动时自动安装"
            }
        } catch {
            statusNote = "导入失败：\(error.localizedDescription)"
        }
    }

    private func installLocalAPK(_ apkURL: URL, serial: String) async throws {
        phase = .installingAPK
        statusNote = "正在无损覆盖安装（保留账号与追剧进度）..."
        try await cli.installAPK(serial: serial, apkURL: apkURL)
        statusNote = "正在进行 ARM64 原生指令优化..."
        await cli.optimizeHongguoAOT(serial: serial, fullSpeed: false)
        installedVersion = await cli.installedHongguoVersion(serial: serial)
        await cli.launchHongguoApp(serial: serial)
        phase = .running
        statusNote = "已升级至红果漫剧 v\(installedVersion ?? "最新版")"
    }

    private func startSleepAssertion() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated],
            reason: "正在观看红果漫剧"
        )
    }

    private func stopSleepAssertion() {
        if let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    private func startResourceMonitor() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let usage = await self.cli.queryEmulatorResourceUsage() {
                    self.cpuPercent = usage.cpuPercent
                    self.ramMB = usage.ramMB
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}
