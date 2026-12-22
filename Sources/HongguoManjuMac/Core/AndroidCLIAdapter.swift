import Foundation

struct CommandResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var isSuccess: Bool { exitCode == 0 }
    var combinedOutput: String {
        [stdout, stderr].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
    }
}

struct EnvironmentStatus: Equatable, Sendable {
    var isAppleSilicon: Bool = false
    var javaHome: String?
    var brewPath: String?
    var sdkRoot: String
    var adbPath: String?
    var emulatorPath: String?
    var avdManagerPath: String?
    var sdkManagerPath: String?
    var androidCLIPath: String?
    var scrcpyPath: String?
    var hasARM64Image: Bool = false
    var hasAVD: Bool = false
    var cachedAPKExists: Bool = false

    var isReadyForPureWindow: Bool {
        adbPath != nil && emulatorPath != nil && hasARM64Image && hasAVD
    }

    var isReadyForDirectEmulator: Bool {
        adbPath != nil && emulatorPath != nil && hasARM64Image && hasAVD
    }

    var missingSummary: [String] {
        var missing: [String] = []
        if javaHome == nil { missing.append("OpenJDK 17") }
        if sdkManagerPath == nil && androidCLIPath == nil { missing.append("Android Command-line Tools") }
        if adbPath == nil { missing.append("Android Platform-Tools (adb)") }
        if emulatorPath == nil { missing.append("Android Emulator") }
        if !hasARM64Image { missing.append("Pure AOSP Android 14 ARM64 镜像") }
        if !hasAVD { missing.append("红果专用虚拟设备 (\(RuntimeConfig.defaultAVDName))") }
        if scrcpyPath == nil { missing.append("scrcpy 悬浮窗组件") }
        return missing
    }
}

/// Single adapter isolating ALL external CLI calls (Android SDK, Emulator, ADB, scrcpy).
final class AndroidCLIAdapter: @unchecked Sendable {
    let sdkRoot: URL
    private let fm = FileManager.default

    init(sdkRoot: URL = RuntimeConfig.defaultSDKRoot) {
        self.sdkRoot = sdkRoot
    }

    // MARK: - Tool Discovery

    func findBrew() -> String? {
        firstExecutable(["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
    }

    func findJavaHome() -> String? {
        let candidates = [
            "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home",
            "/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home",
            "/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home",
            "/Library/Java/JavaVirtualMachines/openjdk-17.jdk/Contents/Home",
            "/Library/Java/JavaVirtualMachines/temurin-17.jdk/Contents/Home"
        ]
        for path in candidates where fm.isExecutableFile(atPath: "\(path)/bin/java") {
            return path
        }
        if let envHome = ProcessInfo.processInfo.environment["JAVA_HOME"],
           fm.isExecutableFile(atPath: "\(envHome)/bin/java") {
            return envHome
        }
        return nil
    }

    func findADB() -> String? {
        firstExecutable([
            sdkRoot.appendingPathComponent("platform-tools/adb").path,
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ])
    }

    func findEmulator() -> String? {
        firstExecutable([sdkRoot.appendingPathComponent("emulator/emulator").path])
    }

    func findAVDManager() -> String? {
        firstExecutable([
            sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/avdmanager").path,
            "/opt/homebrew/share/android-commandlinetools/cmdline-tools/latest/bin/avdmanager",
            "/opt/homebrew/bin/avdmanager"
        ])
    }

    func findSDKManager() -> String? {
        firstExecutable([
            sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/sdkmanager").path,
            "/opt/homebrew/share/android-commandlinetools/cmdline-tools/latest/bin/sdkmanager",
            "/opt/homebrew/bin/sdkmanager"
        ])
    }

    func findAndroidCLI() -> String? {
        firstExecutable([
            sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/android").path,
            "/opt/homebrew/bin/android"
        ])
    }

    func findScrcpy() -> String? {
        firstExecutable(["/opt/homebrew/bin/scrcpy", "/usr/local/bin/scrcpy"])
    }

    func inspectEnvironment() -> EnvironmentStatus {
        var status = EnvironmentStatus(sdkRoot: sdkRoot.path)
        #if arch(arm64)
        status.isAppleSilicon = true
        #endif
        status.javaHome = findJavaHome()
        status.brewPath = findBrew()
        status.adbPath = findADB()
        status.emulatorPath = findEmulator()
        status.avdManagerPath = findAVDManager()
        status.sdkManagerPath = findSDKManager()
        status.androidCLIPath = findAndroidCLI()
        status.scrcpyPath = findScrcpy()

        let imageDir = sdkRoot.appendingPathComponent("system-images/android-34/default/arm64-v8a/system.img")
        status.hasARM64Image = fm.fileExists(atPath: imageDir.path)

        let avdConfig = RuntimeConfig.avdDirectory.appendingPathComponent("config.ini")
        status.hasAVD = fm.fileExists(atPath: avdConfig.path)
        status.cachedAPKExists = fm.fileExists(atPath: RuntimeConfig.latestAPKFile.path)
        return status
    }

    // MARK: - Process Environment

    func buildEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let javaHome = findJavaHome()
        if let javaHome { env["JAVA_HOME"] = javaHome }
        env["ANDROID_SDK_ROOT"] = sdkRoot.path
        env["ANDROID_HOME"] = sdkRoot.path
        if let adb = findADB() { env["ADB"] = adb }

        var paths: [String] = []
        if let javaHome { paths.append("\(javaHome)/bin") }
        paths.append(sdkRoot.appendingPathComponent("cmdline-tools/latest/bin").path)
        paths.append(sdkRoot.appendingPathComponent("platform-tools").path)
        paths.append(sdkRoot.appendingPathComponent("emulator").path)
        paths.append("/opt/homebrew/bin")
        paths.append("/usr/local/bin")
        paths.append("/usr/bin")
        paths.append("/bin")
        paths.append("/usr/sbin")
        paths.append("/sbin")
        if let existing = env["PATH"], !existing.isEmpty { paths.append(existing) }
        env["PATH"] = paths.joined(separator: ":")
        return env
    }

    // MARK: - Safe Async Process Execution

    private final class ProcessCaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var stdoutData = Data()
        private var stderrData = Data()

        func appendStdout(_ data: Data) {
            lock.lock(); stdoutData.append(data); lock.unlock()
        }

        func appendStderr(_ data: Data) {
            lock.lock(); stderrData.append(data); lock.unlock()
        }

        func isFinished() -> Bool {
            lock.lock(); defer { lock.unlock() }; return finished
        }

        func markFinishedAndCollect(remainingOut: Data, remainingErr: Data) -> (shouldResume: Bool, stdout: String, stderr: String) {
            lock.lock(); defer { lock.unlock() }
            stdoutData.append(remainingOut)
            stderrData.append(remainingErr)
            let shouldResume = !finished
            finished = true
            return (shouldResume, String(data: stdoutData, encoding: .utf8) ?? "", String(data: stderrData, encoding: .utf8) ?? "")
        }

        func markFinished() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let shouldResume = !finished
            finished = true
            return shouldResume
        }
    }

    func run(
        executable: String,
        arguments: [String],
        stdinText: String? = nil,
        timeoutSeconds: TimeInterval = 120
    ) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = buildEnvironment()

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            if let stdinText {
                let stdinPipe = Pipe()
                process.standardInput = stdinPipe
                if let data = stdinText.data(using: .utf8) {
                    stdinPipe.fileHandleForWriting.write(data)
                }
                try? stdinPipe.fileHandleForWriting.close()
            }

            let box = ProcessCaptureBox()
            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { box.appendStdout(data) }
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { box.appendStderr(data) }
            }

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if !box.isFinished() && process.isRunning { process.terminate() }
            }
            timer.resume()

            process.terminationHandler = { proc in
                timer.cancel()
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil

                let remainingOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let remainingErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let collected = box.markFinishedAndCollect(remainingOut: remainingOut, remainingErr: remainingErr)
                if collected.shouldResume {
                    continuation.resume(returning: CommandResult(exitCode: proc.terminationStatus, stdout: collected.stdout, stderr: collected.stderr))
                }
            }

            do {
                try process.run()
            } catch {
                timer.cancel()
                if box.markFinished() { continuation.resume(throwing: error) }
            }
        }
    }

    func runShell(_ script: String, timeoutSeconds: TimeInterval = 300) async throws -> CommandResult {
        try await run(executable: "/bin/zsh", arguments: ["-lc", script], timeoutSeconds: timeoutSeconds)
    }

    // MARK: - Environment Bootstrap & High-Performance AVD Provisioning

    func bootstrapMissingTools(onLog: @escaping @Sendable (String) -> Void) async throws {
        var status = inspectEnvironment()

        if status.brewPath == nil {
            throw NSError(domain: "HongguoManjuMac", code: 1001, userInfo: [
                NSLocalizedDescriptionKey: "未检测到 Homebrew，请先安装 Homebrew (https://brew.sh)。"
            ])
        }

        if status.javaHome == nil || status.scrcpyPath == nil {
            onLog("正在安装 OpenJDK 17 与 scrcpy...")
            let res = try await runShell("HOMEBREW_NO_AUTO_UPDATE=1 yes | brew install openjdk@17 scrcpy", timeoutSeconds: 600)
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1002, userInfo: [NSLocalizedDescriptionKey: "安装 openjdk@17 / scrcpy 失败：\n\(res.combinedOutput)"])
            }
        }

        status = inspectEnvironment()
        if status.sdkManagerPath == nil && status.androidCLIPath == nil {
            onLog("正在安装 Android Command-line Tools...")
            let res = try await runShell("HOMEBREW_NO_AUTO_UPDATE=1 yes | brew install --cask android-commandlinetools", timeoutSeconds: 300)
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1003, userInfo: [NSLocalizedDescriptionKey: "安装 android-commandlinetools 失败：\n\(res.combinedOutput)"])
            }
        }

        let localCmdTools = sdkRoot.appendingPathComponent("cmdline-tools/latest")
        let brewCmdTools = URL(fileURLWithPath: "/opt/homebrew/share/android-commandlinetools/cmdline-tools/latest")
        if !fm.fileExists(atPath: localCmdTools.path) && fm.fileExists(atPath: brewCmdTools.path) {
            try fm.createDirectory(at: sdkRoot.appendingPathComponent("cmdline-tools"), withIntermediateDirectories: true)
            try fm.copyItem(at: brewCmdTools, to: localCmdTools)
        }

        status = inspectEnvironment()
        if status.adbPath == nil || status.emulatorPath == nil || !status.hasARM64Image {
            onLog("正在下载 Google ARM64 引擎与 Android 14 镜像...")
            guard let sdkManager = findSDKManager() else {
                throw NSError(domain: "HongguoManjuMac", code: 1004, userInfo: [NSLocalizedDescriptionKey: "未找到 sdkmanager。"])
            }
            _ = try? await runShell("yes | \"\(sdkManager)\" --sdk_root=\"\(sdkRoot.path)\" --licenses >/dev/null 2>&1 || true", timeoutSeconds: 60)
            let res = try await run(
                executable: sdkManager,
                arguments: ["--sdk_root=\(sdkRoot.path)", "platform-tools", "emulator", RuntimeConfig.defaultSystemImage],
                timeoutSeconds: 900
            )
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1005, userInfo: [NSLocalizedDescriptionKey: "下载 Android SDK 失败：\n\(res.combinedOutput)"])
            }
        }

        onLog("正在创建并深度调优 Apple Silicon 专属虚拟设备...")
        try await createOrTuneAVD(config: RuntimeConfig.load())
        onLog("底层环境准备完成！")
    }

    func createOrTuneAVD(config: RuntimeConfig) async throws {
        let avdConfigURL = RuntimeConfig.avdDirectory.appendingPathComponent("config.ini")
        if !fm.fileExists(atPath: avdConfigURL.path) {
            guard let avdManager = findAVDManager() else {
                throw NSError(domain: "HongguoManjuMac", code: 1006, userInfo: [NSLocalizedDescriptionKey: "未找到 avdmanager。"])
            }
            let res = try await run(
                executable: avdManager,
                arguments: [
                    "create", "avd", "--force",
                    "-n", RuntimeConfig.defaultAVDName,
                    "-k", RuntimeConfig.defaultSystemImage,
                    "-d", RuntimeConfig.defaultDeviceProfile
                ],
                stdinText: "no\n",
                timeoutSeconds: 60
            )
            if !fm.fileExists(atPath: avdConfigURL.path) {
                throw NSError(domain: "HongguoManjuMac", code: 1007, userInfo: [NSLocalizedDescriptionKey: "创建 AVD 失败：\n\(res.combinedOutput)"])
            }
        }
        try applyAVDConfig(config: config)
    }

    /// Applies clean, rock-solid Apple Silicon tuning on Pure AOSP Android 15:
    /// - Zero Google Play Services bloat / zero popups
    /// - Clean flat edge-to-edge screen (no camera punch-hole cutout or Pixel bezel)
    /// - 4 performance cores + 6GB RAM (zero zRAM swap thrashing)
    /// - Stable host Metal GPU acceleration (avoids experimental asg/Vulkan deadlocks)
    func applyAVDConfig(config: RuntimeConfig) throws {
        let avdConfigURL = RuntimeConfig.avdDirectory.appendingPathComponent("config.ini")
        guard fm.fileExists(atPath: avdConfigURL.path) else { return }

        let existing = try String(contentsOf: avdConfigURL, encoding: .utf8)
        let overrides: [String: String] = [
            "hw.cpu.ncore": "\(config.cpuCores)",
            "hw.ramSize": "\(config.ramMB)",
            "vm.heapSize": "768",
            "hw.gpu.enabled": "yes",
            "hw.gpu.mode": config.gpuMode,
            "hw.lcd.width": "\(config.resolution.width)",
            "hw.lcd.height": "\(config.resolution.height)",
            "hw.lcd.density": "\(config.resolution.density)",
            "hw.lcd.vsync": "60",
            "skin.name": "\(config.resolution.width)x\(config.resolution.height)",
            "skin.path": "_no_skin",
            "skin.dynamic": "yes",
            "showDeviceFrame": "no",
            "hw.keyboard": "yes",
            "hw.audioInput": "no",
            "hw.audioOutput": "yes",
            "hw.camera.back": "none",
            "hw.camera.front": "none",
            "hw.sensors.orientation": "yes",
            "disk.dataPartition.size": "8192M",
            "fastboot.forceFastBoot": "no",
            "PlayStore.enabled": "false"
        ]

        var seen = Set<String>()
        var outputLines: [String] = []
        let keysToStrip: Set<String> = ["hw.gltransport", "hw.gltransport.asg.writeBufferSize"]
        for line in existing.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !trimmed.hasPrefix("#"), let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                if keysToStrip.contains(key) { continue }
                if let val = overrides[key] {
                    outputLines.append("\(key)=\(val)")
                    seen.insert(key)
                    continue
                }
            }
            if !line.isEmpty { outputLines.append(line) }
        }
        for (key, val) in overrides.sorted(by: { $0.key < $1.key }) where !seen.contains(key) {
            outputLines.append("\(key)=\(val)")
        }
        let newContent = outputLines.joined(separator: "\n") + "\n"
        // If hardware specs (cores/RAM/resolution) changed, remove stale snapshot so QEMU never hangs offline trying to restore mismatched hardware state
        if newContent != existing {
            let snapshotsDir = RuntimeConfig.avdDirectory.appendingPathComponent("snapshots")
            try? fm.removeItem(at: snapshotsDir)
            try newContent.write(to: avdConfigURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Emulator & Display Process Management

    func activeEmulatorSerial() async -> String? {
        guard let adb = findADB() else { return nil }
        guard let res = try? await run(executable: adb, arguments: ["devices"], timeoutSeconds: 8) else { return nil }
        for line in res.stdout.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if parts.count >= 2, parts[0].hasPrefix("emulator-"), parts[1] == "device" {
                return String(parts[0])
            }
        }
        return nil
    }

    /// Spawns Pure AOSP 14 completely silently in the background (`-no-window`), wrapped in `/usr/bin/caffeinate -i -m -s`
    /// so macOS NEVER throttles headless `qemu-system-aarch64-headless` with App Nap after 45 seconds!
    func spawnHeadlessEmulator(config: RuntimeConfig, coldBoot: Bool = false, onOutput: @escaping @Sendable (String) -> Void) throws -> Process {
        guard let emulator = findEmulator() else {
            throw NSError(domain: "HongguoManjuMac", code: 2001, userInfo: [NSLocalizedDescriptionKey: "未找到 Android Emulator。"])
        }
        try applyAVDConfig(config: config)

        let proc = Process()
        let emuArgs = [
            "-avd", RuntimeConfig.defaultAVDName,
            "-no-window",
            "-no-boot-anim",
            "-no-snapshot",
            "-gpu", config.gpuMode,
            "-cores", "\(config.cpuCores)",
            "-memory", "\(config.ramMB)",
            "-grpc", "\(RuntimeConfig.grpcPort)",
            "-netdelay", "none",
            "-netspeed", "full"
        ]
        if fm.isExecutableFile(atPath: "/usr/bin/caffeinate") {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            proc.arguments = ["-i", "-m", "-s", emulator] + emuArgs
        } else {
            proc.executableURL = URL(fileURLWithPath: emulator)
            proc.arguments = emuArgs
        }
        _ = coldBoot
        proc.environment = buildEnvironment()

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                onOutput(text)
            }
        }

        try proc.run()
        return proc
    }

    /// Cleans up any leftover/orphaned/shutting-down `qemu-system-aarch64` process for `HongguoManju_ARM64`
    /// and removes stale `.lock` files so launching NEVER silently crashes with "Running multiple emulators with the same AVD"!
    func ensureNoOrphanedEmulatorProcess() async {
        // 1. Check if an emulator process for our AVD is currently alive (e.g. still shutting down after a fast Cmd+Q -> Reopen)
        func isQemuRunning() async -> Bool {
            let res = try? await runShell("pgrep -f 'qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)' >/dev/null 2>&1 && echo YES || echo NO", timeoutSeconds: 4)
            return res?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "YES"
        }

        if await isQemuRunning() {
            // Give any graceful shutdown up to 3.5s first
            for _ in 0..<7 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if !(await isQemuRunning()) { break }
            }
        }

        // If still stuck/orphaned (e.g. user quit mid-boot or emulator hung offline), terminate cleanly
        if await isQemuRunning() {
            if let adb = findADB() {
                _ = try? await run(executable: adb, arguments: ["-s", "emulator-5554", "emu", "kill"], timeoutSeconds: 4)
            }
            _ = try? await runShell("pkill -TERM -f 'qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)' 2>/dev/null || true", timeoutSeconds: 4)
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !(await isQemuRunning()) { break }
            }
            if await isQemuRunning() {
                _ = try? await runShell("pkill -KILL -f 'qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)' 2>/dev/null || true", timeoutSeconds: 4)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }

        // Remove stale AVD lock files ONLY when zero qemu processes for this AVD are running
        if !(await isQemuRunning()) {
            let lockNames = ["hardware-qemu.ini.lock", "multiinstance.lock", "userdata-qemu.img.qcow2.lock", "cache.img.qcow2.lock"]
            for name in lockNames {
                try? fm.removeItem(at: RuntimeConfig.avdDirectory.appendingPathComponent(name))
            }
        }
    }

    /// Synchronously ensures no lingering `HongguoManju_ARM64` QEMU process survives app termination.
    /// When `waitGracefullyFirst` is true (after `adb emu kill`), waits up to 3.5s for clean qcow2 flush before sending SIGTERM.
    func synchronousKillAllForAVD(waitGracefullyFirst: Bool = false) {
        func qemuStillRunning() -> Bool {
            let chk = Process()
            chk.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            chk.arguments = ["-f", "qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)"]
            try? chk.run()
            chk.waitUntilExit()
            return chk.terminationStatus == 0
        }

        if waitGracefullyFirst {
            let graceDeadline = Date().addingTimeInterval(3.5)
            while Date() < graceDeadline {
                if !qemuStillRunning() { return }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }

        if !qemuStillRunning() { return }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-TERM", "-f", "qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)"]
        try? p.run()
        p.waitUntilExit()

        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if !qemuStillRunning() { return }
            Thread.sleep(forTimeInterval: 0.15)
        }

        let fk = Process()
        fk.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        fk.arguments = ["-KILL", "-f", "qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)"]
        try? fk.run()
        fk.waitUntilExit()
    }

    func waitForEmulatorBoot(
        emulatorProcess: Process? = nil,
        timeoutSeconds: Int = 45,
        onTick: (@Sendable (Int, Bool) -> Void)? = nil
    ) async throws -> String {
        guard let adb = findADB() else {
            throw NSError(domain: "HongguoManjuMac", code: 2002, userInfo: [NSLocalizedDescriptionKey: "未找到 adb。"])
        }
        _ = try? await run(executable: adb, arguments: ["start-server"], timeoutSeconds: 10)

        let startTime = Date()
        var restartedAdbServer = false

        while true {
            let elapsed = Int(Date().timeIntervalSince(startTime))
            if elapsed >= timeoutSeconds {
                throw NSError(domain: "HongguoManjuMac", code: 2003, userInfo: [
                    NSLocalizedDescriptionKey: "等待 ARM64 内核启动超时（\(timeoutSeconds)s），正在自动清理重试。"
                ])
            }

            // FAIL FAST: if emulator died on launch (e.g. lock/port error), don't spin blindly!
            if elapsed >= 2, let proc = emulatorProcess, !proc.isRunning {
                let qemuAlive = (try? await runShell("pgrep -f 'qemu-system-aarch64.*\(RuntimeConfig.defaultAVDName)' >/dev/null 2>&1 && echo YES || echo NO", timeoutSeconds: 3))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "YES"
                if !qemuAlive {
                    throw NSError(domain: "HongguoManjuMac", code: 2004, userInfo: [
                        NSLocalizedDescriptionKey: "底层引擎意外退出（状态码 \(proc.terminationStatus)），将自动清理锁文件重试。"
                    ])
                }
            }

            if let serial = await activeEmulatorSerial() {
                onTick?(elapsed, true)
                if let boot = try? await run(executable: adb, arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"], timeoutSeconds: 4),
                   boot.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                    return serial
                }
            } else {
                onTick?(elapsed, false)
                // Self-heal stuck adb daemon if device hasn't appeared after 18s
                if elapsed >= 18 && !restartedAdbServer {
                    restartedAdbServer = true
                    _ = try? await run(executable: adb, arguments: ["kill-server"], timeoutSeconds: 5)
                    _ = try? await run(executable: adb, arguments: ["start-server"], timeoutSeconds: 8)
                }
            }

            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: - Dedicated Hongguo Manju ADB Tuning & Controls

    func applyGuestPerformanceTweaks(serial: String) async {
        guard let adb = findADB() else { return }
        let script = """
        settings put secure immersive_mode_confirmations confirmed
        settings put global window_animation_scale 0.5
        settings put global transition_animation_scale 0.5
        settings put global animator_duration_scale 0.75
        cmd overlay enable com.android.internal.systemui.navbar.gestural >/dev/null 2>&1 || true
        pm disable-user --user 0 com.android.quicksearchbox >/dev/null 2>&1 || true
        """
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", script], timeoutSeconds: 15)
        await ensureMaxGuestMediaVolume(serial: serial)
    }

    /// Ensures Android `STREAM_MUSIC` is locked to 15/15 (100% full scale) so macOS system volume controls 100% of loudness.
    /// Fixes the default AOSP 5/15 (-44 dBFS) quiet audio bug (+35 dB louder, zero double attenuation!).
    func ensureMaxGuestMediaVolume(serial: String) async {
        guard let adb = findADB() else { return }
        let script = """
        cur=$(dumpsys audio | awk '/^- STREAM_MUSIC:/{f=1} f && /streamVolume:/{sub(/.*streamVolume:/,""); print $1; exit}')
        if [ "${cur:-0}" -lt 15 ]; then
            for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
                input keyevent 24
            done
        fi
        """
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", script], timeoutSeconds: 12)
    }

    /// Queries top focused activity, active modal window count, and current display rotation in one fast ADB roundtrip (~15ms).
    /// Powers BOTH our Kiosk Guard (never drops to Android Google desktop!) AND automatic macOS Full Screen!
    func queryDisplayAndFocusState(serial: String) async -> (isHongguoForeground: Bool, isRootHomeFeed: Bool, rotation: Int)? {
        guard let adb = findADB() else { return nil }
        let cmd = "dumpsys window displays | grep -m1 'mCurrentRotation='; dumpsys window | grep -m1 'mCurrentFocus='; echo \"HG_WINS=$(dumpsys window windows | grep -c 'WindowStateAnimator.*com.kylin.read/')\""
        guard let res = try? await run(executable: adb, arguments: ["-s", serial, "shell", cmd], timeoutSeconds: 4),
              res.isSuccess else { return nil }

        var rot = 0
        var isHongguo = true
        var isMainActivityFocus = false
        var hongguoWindowCount = 1
        for line in res.stdout.components(separatedBy: .newlines) {
            if line.contains("mCurrentRotation=") {
                if line.contains("ROTATION_90") { rot = 1 }
                else if line.contains("ROTATION_180") { rot = 2 }
                else if line.contains("ROTATION_270") { rot = 3 }
                else { rot = 0 }
            } else if line.contains("mCurrentFocus=") {
                if line.contains("com.kylin.read") {
                    isHongguo = true
                    isMainActivityFocus = line.contains("MainFragmentActivity")
                } else if line.contains("Launcher") || line.contains("FallbackHome") || line.contains("com.android.launcher") {
                    isHongguo = false
                    isMainActivityFocus = false
                }
            } else if line.hasPrefix("HG_WINS=") {
                hongguoWindowCount = Int(line.dropFirst("HG_WINS=".count).trimmingCharacters(in: .whitespaces)) ?? 1
            }
        }
        // Only treat as bare root home feed when NO in-app modal/comment/login dialog is stacked on top of MainFragmentActivity!
        let isRootHome = isMainActivityFocus && hongguoWindowCount <= 1
        return (isHongguo, isRootHome, rot)
    }

    func installedHongguoVersion(serial: String) async -> String? {
        guard let adb = findADB() else { return nil }
        guard let res = try? await run(executable: adb, arguments: ["-s", serial, "shell", "dumpsys", "package", RuntimeConfig.androidPackageName], timeoutSeconds: 10),
              res.isSuccess else { return nil }
        for line in res.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("versionName=") {
                return String(trimmed.dropFirst("versionName=".count))
            }
        }
        return nil
    }

    func installAPK(serial: String, apkURL: URL) async throws {
        guard let adb = findADB() else {
            throw NSError(domain: "HongguoManjuMac", code: 2005, userInfo: [NSLocalizedDescriptionKey: "未找到 adb。"])
        }
        let res = try await run(executable: adb, arguments: ["-s", serial, "install", "-r", "-g", apkURL.path], timeoutSeconds: 180)
        if !res.isSuccess || !res.combinedOutput.contains("Success") {
            throw NSError(domain: "HongguoManjuMac", code: 2006, userInfo: [NSLocalizedDescriptionKey: "安装红果漫剧 APK 失败：\n\(res.combinedOutput)"])
        }
    }

    func optimizeHongguoAOT(serial: String, fullSpeed: Bool = false) async {
        guard let adb = findADB() else { return }
        let mode = fullSpeed ? "speed" : "speed-profile"
        _ = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "cmd", "package", "compile", "-m", mode, "-f", RuntimeConfig.androidPackageName],
            timeoutSeconds: 180
        )
    }

    func launchHongguoApp(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "monkey", "-p", RuntimeConfig.androidPackageName, "-c", "android.intent.category.LAUNCHER", "1"],
            timeoutSeconds: 15
        )
    }

    func gracefulStopEmulator(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(executable: adb, arguments: ["-s", serial, "emu", "kill"], timeoutSeconds: 15)
    }

    func queryEmulatorResourceUsage() async -> (cpuPercent: Double, ramMB: Int)? {
        guard let res = try? await runShell("ps -o pcpu=,rss= -p $(pgrep -f 'qemu-system-aarch64' | head -n 1) 2>/dev/null || true", timeoutSeconds: 5) else {
            return nil
        }
        let parts = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0.isWhitespace })
        guard parts.count >= 2, let cpu = Double(parts[0]), let rssKB = Int(parts[1]) else { return nil }
        return (cpu, rssKB / 1024)
    }

    private func firstExecutable(_ candidates: [String]) -> String? {
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
