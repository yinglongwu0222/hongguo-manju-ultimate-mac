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
        case .idle: return "已就绪"
        case .bootstrapping: return "正在自动配置 M 芯片运行环境..."
        case .bootingKernel: return "正在启动 ARM64 安卓内核..."
        case .downloadingAPK(let p): return String(format: "正在下载官网红果漫剧 APK（%.0f%%）...", p * 100)
        case .installingAPK: return "正在安装并 ARM64 预编译红果漫剧..."
        case .running: return "红果漫剧运行中"
        case .stopping: return "正在保存快照并安全关闭..."
        case .error(let msg): return "异常：\(msg)"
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
    @Published var statusNote: String = "点击下方按钮，一键在 M 芯片 Mac 上启动红果漫剧"
    @Published var cpuPercent: Double = 0
    @Published var ramMB: Int = 0
    @Published var logs: [String] = []
    @Published var isDisplayWindowActive: Bool = false

    let cli = AndroidCLIAdapter()
    let updater = APKUpdater()

    private var emulatorProcess: Process?
    private var scrcpyProcess: Process?
    private var monitorTask: Task<Void, Never>?
    private var sleepActivity: NSObjectProtocol?

    init() {
        self.config = RuntimeConfig.load()
        self.envStatus = cli.inspectEnvironment()
        appendLog("红果漫剧 macOS 专版初始化完成（SDK: \(envStatus.sdkRoot)）")

        Task {
            await detectExistingSession()
        }
    }

    // MARK: - Logging & Diagnostics

    func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamped = "[\(formatter.string(from: Date()))] \(message)"
        logs.append(stamped)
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
    }

    private func detectExistingSession() async {
        refreshEnvironment()
        if let serial = await cli.activeEmulatorSerial() {
            activeSerial = serial
            installedVersion = await cli.installedHongguoVersion(serial: serial)
            phase = .running
            statusNote = "检测到后台 ARM64 内核已在运行（\(serial)），可直接打开画面"
            appendLog("接管已运行的 ARM64 内核：\(serial)")
            startResourceMonitor()
        }
    }

    // MARK: - One-Click Bootstrap

    func bootstrapEnvironment() async {
        guard !phase.isBusy else { return }
        phase = .bootstrapping
        statusNote = "正在自动安装 OpenJDK 17、Android ARM64 引擎与 scrcpy..."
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
            statusNote = "环境已全部就绪！现在可以直接启动红果漫剧"
        } catch {
            phase = .error(error.localizedDescription)
            statusNote = error.localizedDescription
            appendLog("环境配置失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Launch / Reopen Display

    func startHongguo() async {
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
                appendLog("复用正在运行的 ARM64 内核：\(serial)")
            } else {
                phase = .bootingKernel
                statusNote = "正在以 M 芯片硬件加速启动 ARM64 安卓内核（首次约 15 秒，后续快照约 4 秒）..."
                appendLog("启动 AVD: \(RuntimeConfig.defaultAVDName) (GPU=\(config.gpuMode), 模式=\(config.displayMode.rawValue))")

                let proc = try cli.spawnEmulator(config: config) { [weak self] output in
                    let lines = output.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    guard let last = lines.last else { return }
                    if last.contains("ERROR") || last.contains("FATAL") || last.contains("Boot completed") {
                        Task { @MainActor in
                            self?.appendLog("[Kernel] \(last)")
                        }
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
                            self.stopSleepAssertion()
                            self.statusNote = "ARM64 内核已退出"
                            self.appendLog("ARM64 内核进程已退出")
                        }
                    }
                }

                serial = try await cli.waitForEmulatorBoot(timeoutSeconds: 95)
                appendLog("ARM64 内核启动完成：\(serial)")
            }

            activeSerial = serial

            // Ensure Hongguo Manju APK is installed
            var version = await cli.installedHongguoVersion(serial: serial)
            if version == nil {
                var apkURL = RuntimeConfig.latestAPKFile
                if !FileManager.default.fileExists(atPath: apkURL.path) {
                    phase = .downloadingAPK(0)
                    statusNote = "未检测到已安装红果漫剧，正在从官网自动下载官方原版 APK..."
                    let release = try await updater.checkLatestOfficialRelease()
                    latestOfficialRelease = release
                    appendLog("发现官网最新版本：\(release.parsedVersion ?? release.filename)")
                    apkURL = try await updater.downloadAPK(from: release) { [weak self] fraction, received, total in
                        Task { @MainActor in
                            self?.phase = .downloadingAPK(fraction)
                            let mbRec = Double(received) / 1_048_576.0
                            let mbTot = Double(total) / 1_048_576.0
                            self?.statusNote = String(format: "正在下载官网红果漫剧 APK：%.1f / %.1f MB", mbRec, mbTot)
                        }
                    }
                }

                phase = .installingAPK
                statusNote = "正在安装红果漫剧 APK 并进行 ARM64 原生指令优化..."
                appendLog("安装 APK：\(apkURL.lastPathComponent)")
                try await cli.installAPK(serial: serial, apkURL: apkURL)
                await cli.optimizeHongguoAOT(serial: serial)
                version = await cli.installedHongguoVersion(serial: serial)
                appendLog("红果漫剧安装并优化完成：v\(version ?? "未知")")
            }

            installedVersion = version
            await cli.setOrientation(serial: serial, mode: config.orientation)
            await cli.launchHongguoApp(serial: serial)

            if config.displayMode == .pureWindow {
                openOrRestartDisplayWindow(serial: serial)
            } else {
                isDisplayWindowActive = true
            }

            phase = .running
            statusNote = "红果漫剧 v\(installedVersion ?? "-") 已就绪，祝追剧愉快"
            startSleepAssertion()
            startResourceMonitor()
        } catch {
            phase = .error(error.localizedDescription)
            statusNote = error.localizedDescription
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    func openOrRestartDisplayWindow(serial: String? = nil) {
        guard let targetSerial = serial ?? activeSerial else { return }
        guard config.displayMode == .pureWindow else { return }

        if let existing = scrcpyProcess, existing.isRunning {
            existing.terminate()
        }

        do {
            let proc = try cli.spawnScrcpyWindow(serial: targetSerial, config: config) { [weak self] out in
                let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.contains("ERROR") || trimmed.contains("WARN") {
                    Task { @MainActor in
                        self?.appendLog("[Display] \(trimmed)")
                    }
                }
            }
            scrcpyProcess = proc
            isDisplayWindowActive = true
            appendLog("纯净 Metal 观看窗口已打开（\(config.maxFPS)fps / \(config.videoBitrateMbps)Mbps）")

            proc.terminationHandler = { [weak self] _ in
                Task { @MainActor in
                    self?.isDisplayWindowActive = false
                    self?.appendLog("观看窗口已关闭（后台内核仍保持运行，可随时秒开）")
                }
            }
        } catch {
            appendLog("打开纯净窗口失败：\(error.localizedDescription)")
            statusNote = "纯净窗口打开失败：\(error.localizedDescription)"
        }
    }

    func stopAll() async {
        phase = .stopping
        statusNote = "正在保存快速启动快照并安全关闭内核..."
        monitorTask?.cancel()
        monitorTask = nil
        stopSleepAssertion()

        if let scrcpy = scrcpyProcess, scrcpy.isRunning {
            scrcpy.terminate()
        }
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
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if let emu = emulatorProcess, emu.isRunning {
            emu.terminate()
        }
        emulatorProcess = nil
        activeSerial = nil
        cpuPercent = 0
        ramMB = 0
        phase = .idle
        statusNote = "已安全关闭，下次打开可快速恢复"
        appendLog("已安全关闭红果漫剧运行环境")
    }

    func synchronousShutdownForTermination() {
        stopSleepAssertion()
        if let scrcpy = scrcpyProcess, scrcpy.isRunning {
            scrcpy.terminate()
        }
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

    // MARK: - Playback & Window Controls

    func toggleOrientation() async {
        let next: RuntimeConfig.OrientationMode = (config.orientation == .landscape) ? .portrait : .landscape
        config.orientation = next
        saveConfig()
        guard let serial = activeSerial else { return }
        await cli.setOrientation(serial: serial, mode: next)
        appendLog("已切换方向：\(next.title)")
    }

    func setOrientation(_ mode: RuntimeConfig.OrientationMode) async {
        config.orientation = mode
        saveConfig()
        guard let serial = activeSerial else { return }
        await cli.setOrientation(serial: serial, mode: mode)
        appendLog("方向模式：\(mode.title)")
    }

    func toggleAlwaysOnTop() {
        config.alwaysOnTop.toggle()
        saveConfig()
        if phase == .running && config.displayMode == .pureWindow && isDisplayWindowActive {
            openOrRestartDisplayWindow()
        }
        appendLog("窗口置顶：\(config.alwaysOnTop ? "已开启" : "已关闭")")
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
        if config.displayMode == .pureWindow && !isDisplayWindowActive {
            openOrRestartDisplayWindow(serial: serial)
        }
        appendLog("已切回红果漫剧前台")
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
                if cur == latest {
                    statusNote = "当前已是官网最新红果漫剧（v\(cur)）"
                } else {
                    statusNote = "发现官网新版红果漫剧：v\(latest)（当前 v\(cur)），可一键覆盖升级"
                }
            } else {
                statusNote = "官网最新红果漫剧：v\(latest)"
            }
            appendLog("官网最新版本检测结果：\(latest)")
        } catch {
            statusNote = "检查官网更新失败：\(error.localizedDescription)"
            appendLog("检查官网更新失败：\(error.localizedDescription)")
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
                    let mbRec = Double(received) / 1_048_576.0
                    let mbTot = Double(total) / 1_048_576.0
                    self?.statusNote = String(format: "正在下载官网新版 APK：%.1f / %.1f MB", mbRec, mbTot)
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
                statusNote = "已下载官网最新 APK，下次启动将自动覆盖安装"
            }
        } catch {
            phase = wasRunning ? .running : .error(error.localizedDescription)
            statusNote = "官网更新失败：\(error.localizedDescription)"
            appendLog("官网更新失败：\(error.localizedDescription)")
        }
    }

    func importAndInstallLocalAPK(_ url: URL) async {
        guard url.pathExtension.lowercased() == "apk" else {
            statusNote = "请选择有效的 .apk 安装包文件"
            return
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: RuntimeConfig.apkCacheDirectory, withIntermediateDirectories: true)
            let dest = RuntimeConfig.latestAPKFile
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: url, to: dest)
            refreshEnvironment()
            appendLog("已导入本地 APK：\(url.lastPathComponent)")

            let serial: String?
            if let current = activeSerial {
                serial = current
            } else {
                serial = await cli.activeEmulatorSerial()
            }
            if let serial {
                try await installLocalAPK(dest, serial: serial)
            } else {
                statusNote = "已导入 \(url.lastPathComponent)，启动红果漫剧时将自动安装"
            }
        } catch {
            statusNote = "导入安装失败：\(error.localizedDescription)"
            appendLog("导入安装失败：\(error.localizedDescription)")
        }
    }

    private func installLocalAPK(_ apkURL: URL, serial: String) async throws {
        phase = .installingAPK
        statusNote = "正在覆盖安装红果漫剧（保留账号与观剧记录）..."
        try await cli.installAPK(serial: serial, apkURL: apkURL)
        statusNote = "正在为新版红果执行 ARM64 原生预编译优化..."
        await cli.optimizeHongguoAOT(serial: serial)
        installedVersion = await cli.installedHongguoVersion(serial: serial)
        await cli.launchHongguoApp(serial: serial)
        phase = .running
        statusNote = "红果漫剧已平滑升级至 v\(installedVersion ?? "最新版")"
        appendLog("升级完成：v\(installedVersion ?? "最新版")")
    }

    // MARK: - Keep-Awake & Resource Monitor

    private func startSleepAssertion() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated],
            reason: "正在使用红果漫剧 macOS 专用客户端观剧"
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
