import Foundation

/// Structured result of an external CLI invocation.
struct CommandResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var isSuccess: Bool { exitCode == 0 }
    var combinedOutput: String {
        [stdout, stderr].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
    }
}

/// Live health snapshot of all local runtime dependencies required by 红果漫剧 macOS 专版.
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
        adbPath != nil && emulatorPath != nil && hasARM64Image && hasAVD && scrcpyPath != nil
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
        if !hasARM64Image { missing.append("ARM64 Android 14 系统镜像") }
        if !hasAVD { missing.append("红果专用虚拟设备 (\(RuntimeConfig.defaultAVDName))") }
        if scrcpyPath == nil { missing.append("scrcpy 画面显示桥接") }
        return missing
    }
}

/// Single adapter isolating ALL external CLI commands (Android SDK, Emulator, ADB, scrcpy).
/// When upstream tools change flags in future macOS / Android SDK releases, ONLY this file needs updates.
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
        for path in candidates {
            if fm.isExecutableFile(atPath: "\(path)/bin/java") {
                return path
            }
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
        firstExecutable([
            sdkRoot.appendingPathComponent("emulator/emulator").path
        ])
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
        firstExecutable([
            "/opt/homebrew/bin/scrcpy",
            "/usr/local/bin/scrcpy"
        ])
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

        let imageDir = sdkRoot.appendingPathComponent("system-images/android-34/google_apis/arm64-v8a/system.img")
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
        if let javaHome {
            env["JAVA_HOME"] = javaHome
        }
        env["ANDROID_SDK_ROOT"] = sdkRoot.path
        env["ANDROID_HOME"] = sdkRoot.path
        if let adb = findADB() {
            env["ADB"] = adb
        }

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
        if let existing = env["PATH"], !existing.isEmpty {
            paths.append(existing)
        }
        env["PATH"] = paths.joined(separator: ":")
        return env
    }

    // MARK: - Command Execution

    private final class ProcessCaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var stdoutData = Data()
        private var stderrData = Data()

        func appendStdout(_ data: Data) {
            lock.lock()
            stdoutData.append(data)
            lock.unlock()
        }

        func appendStderr(_ data: Data) {
            lock.lock()
            stderrData.append(data)
            lock.unlock()
        }

        func isFinished() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        func markFinishedAndCollect(remainingOut: Data, remainingErr: Data) -> (shouldResume: Bool, stdout: String, stderr: String) {
            lock.lock()
            defer { lock.unlock() }
            stdoutData.append(remainingOut)
            stderrData.append(remainingErr)
            let shouldResume = !finished
            finished = true
            let outStr = String(data: stdoutData, encoding: .utf8) ?? ""
            let errStr = String(data: stderrData, encoding: .utf8) ?? ""
            return (shouldResume, outStr, errStr)
        }

        func markFinished() -> Bool {
            lock.lock()
            defer { lock.unlock() }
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
                if !data.isEmpty {
                    box.appendStdout(data)
                }
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty {
                    box.appendStderr(data)
                }
            }

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if !box.isFinished() && process.isRunning {
                    process.terminate()
                }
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
                if box.markFinished() {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func runShell(_ script: String, timeoutSeconds: TimeInterval = 300) async throws -> CommandResult {
        try await run(executable: "/bin/zsh", arguments: ["-lc", script], timeoutSeconds: timeoutSeconds)
    }

    // MARK: - Environment Bootstrap & AVD Provisioning

    func bootstrapMissingTools(onLog: @escaping @Sendable (String) -> Void) async throws {
        var status = inspectEnvironment()

        if status.brewPath == nil {
            throw NSError(domain: "HongguoManjuMac", code: 1001, userInfo: [
                NSLocalizedDescriptionKey: "未检测到 Homebrew，请先安装 Homebrew (https://brew.sh) 后再点击一键配置。"
            ])
        }

        if status.javaHome == nil || status.scrcpyPath == nil {
            onLog("正在通过 Homebrew 安装 OpenJDK 17 与 scrcpy...")
            let res = try await runShell("HOMEBREW_NO_AUTO_UPDATE=1 yes | brew install openjdk@17 scrcpy", timeoutSeconds: 600)
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1002, userInfo: [NSLocalizedDescriptionKey: "安装 openjdk@17 / scrcpy 失败：\n\(res.combinedOutput)"])
            }
        }

        status = inspectEnvironment()
        if status.sdkManagerPath == nil && status.androidCLIPath == nil {
            onLog("正在通过 Homebrew 安装 Android Command-line Tools...")
            let res = try await runShell("HOMEBREW_NO_AUTO_UPDATE=1 yes | brew install --cask android-commandlinetools", timeoutSeconds: 300)
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1003, userInfo: [NSLocalizedDescriptionKey: "安装 android-commandlinetools 失败：\n\(res.combinedOutput)"])
            }
        }

        // Ensure cmdline-tools exists inside ~/Library/Android/sdk so avdmanager resolves sdkRoot properly
        let localCmdTools = sdkRoot.appendingPathComponent("cmdline-tools/latest")
        let brewCmdTools = URL(fileURLWithPath: "/opt/homebrew/share/android-commandlinetools/cmdline-tools/latest")
        if !fm.fileExists(atPath: localCmdTools.path) && fm.fileExists(atPath: brewCmdTools.path) {
            try fm.createDirectory(at: sdkRoot.appendingPathComponent("cmdline-tools"), withIntermediateDirectories: true)
            try fm.copyItem(at: brewCmdTools, to: localCmdTools)
        }

        status = inspectEnvironment()
        if status.adbPath == nil || status.emulatorPath == nil || !status.hasARM64Image {
            onLog("正在从 Google 官方源下载 ARM64 安卓引擎与 Android 14 系统镜像（约 1.5GB）...")
            guard let sdkManager = findSDKManager() else {
                throw NSError(domain: "HongguoManjuMac", code: 1004, userInfo: [NSLocalizedDescriptionKey: "未找到 sdkmanager。"])
            }
            _ = try? await runShell("yes | \"\(sdkManager)\" --sdk_root=\"\(sdkRoot.path)\" --licenses >/dev/null 2>&1 || true", timeoutSeconds: 60)
            let res = try await run(
                executable: sdkManager,
                arguments: [
                    "--sdk_root=\(sdkRoot.path)",
                    "platform-tools",
                    "emulator",
                    RuntimeConfig.defaultSystemImage
                ],
                timeoutSeconds: 900
            )
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1005, userInfo: [NSLocalizedDescriptionKey: "下载 Android SDK 组件失败：\n\(res.combinedOutput)"])
            }
        }

        onLog("正在创建并优化红果专用 ARM64 虚拟设备...")
        try await createOrTuneAVD(config: RuntimeConfig.load())
        onLog("全部底层环境准备就绪！")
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

    func applyAVDConfig(config: RuntimeConfig) throws {
        let avdConfigURL = RuntimeConfig.avdDirectory.appendingPathComponent("config.ini")
        guard fm.fileExists(atPath: avdConfigURL.path) else { return }

        let existing = try String(contentsOf: avdConfigURL, encoding: .utf8)
        let overrides: [String: String] = [
            "hw.cpu.ncore": "\(config.cpuCores)",
            "hw.ramSize": "\(config.ramMB)",
            "vm.heapSize": "512",
            "hw.gpu.enabled": "yes",
            "hw.gpu.mode": config.gpuMode,
            "hw.lcd.width": "\(config.resolution.width)",
            "hw.lcd.height": "\(config.resolution.height)",
            "hw.lcd.density": "\(config.resolution.density)",
            "showDeviceFrame": "no",
            "hw.keyboard": "yes",
            "hw.audioInput": "no",
            "hw.audioOutput": "yes",
            "hw.camera.back": "none",
            "hw.camera.front": "none",
            "hw.sensors.orientation": "yes",
            "disk.dataPartition.size": "8192M",
            "fastboot.forceFastBoot": "yes",
            "PlayStore.enabled": "false"
        ]

        var seen = Set<String>()
        var outputLines: [String] = []
        for line in existing.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !trimmed.hasPrefix("#"), let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                if let val = overrides[key] {
                    outputLines.append("\(key)=\(val)")
                    seen.insert(key)
                    continue
                }
            }
            if !line.isEmpty {
                outputLines.append(line)
            }
        }
        for (key, val) in overrides.sorted(by: { $0.key < $1.key }) where !seen.contains(key) {
            outputLines.append("\(key)=\(val)")
        }
        try (outputLines.joined(separator: "\n") + "\n").write(to: avdConfigURL, atomically: true, encoding: .utf8)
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

    func spawnEmulator(config: RuntimeConfig, onOutput: @escaping @Sendable (String) -> Void) throws -> Process {
        guard let emulator = findEmulator() else {
            throw NSError(domain: "HongguoManjuMac", code: 2001, userInfo: [NSLocalizedDescriptionKey: "未找到 Android Emulator 二进制文件。"])
        }
        try applyAVDConfig(config: config)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: emulator)
        var args = [
            "-avd", RuntimeConfig.defaultAVDName,
            "-no-boot-anim",
            "-gpu", config.gpuMode,
            "-netdelay", "none",
            "-netspeed", "full"
        ]
        if config.displayMode == .pureWindow {
            args.append("-no-window")
        }
        proc.arguments = args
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

    func waitForEmulatorBoot(timeoutSeconds: Int = 90) async throws -> String {
        guard let adb = findADB() else {
            throw NSError(domain: "HongguoManjuMac", code: 2002, userInfo: [NSLocalizedDescriptionKey: "未找到 adb。"])
        }
        _ = try? await run(executable: adb, arguments: ["start-server"], timeoutSeconds: 10)

        for _ in 0..<timeoutSeconds {
            if let serial = await activeEmulatorSerial() {
                if let boot = try? await run(executable: adb, arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"], timeoutSeconds: 5),
                   boot.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                    return serial
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw NSError(domain: "HongguoManjuMac", code: 2003, userInfo: [NSLocalizedDescriptionKey: "等待 ARM64 安卓内核启动超时，请检查日志。"])
    }

    func spawnScrcpyWindow(serial: String, config: RuntimeConfig, onOutput: @escaping @Sendable (String) -> Void) throws -> Process {
        guard let scrcpy = findScrcpy() else {
            throw NSError(domain: "HongguoManjuMac", code: 2004, userInfo: [NSLocalizedDescriptionKey: "未找到 scrcpy，请先安装或切换到原生内核直显模式。"])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: scrcpy)
        var args = [
            "-s", serial,
            "--window-title", RuntimeConfig.appDisplayName,
            "--render-driver=metal",
            "--max-fps=\(config.maxFPS)",
            "--video-codec=h264",
            "--video-bit-rate=\(config.videoBitrateMbps)M",
            "--shortcut-mod=lsuper",
            "--stay-awake"
        ]
        if config.enableAudio {
            args.append(contentsOf: ["--audio-codec=opus", "--audio-buffer=35"])
        } else {
            args.append("--no-audio")
        }
        if config.alwaysOnTop {
            args.append("--always-on-top")
        }
        if config.borderlessWindow {
            args.append("--window-borderless")
        }

        proc.arguments = args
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

    // MARK: - Dedicated Hongguo Manju ADB Actions

    func installedHongguoVersion(serial: String) async -> String? {
        guard let adb = findADB() else { return nil }
        guard let res = try? await run(executable: adb, arguments: ["-s", serial, "shell", "dumpsys", "package", RuntimeConfig.androidPackageName], timeoutSeconds: 10),
              res.isSuccess else {
            return nil
        }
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

    /// AOT compiles com.kylin.read DEX to native ARM64 machine code for smoother scrolling & lower CPU.
    func optimizeHongguoAOT(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "cmd", "package", "compile", "-m", "speed-profile", "-f", RuntimeConfig.androidPackageName],
            timeoutSeconds: 120
        )
    }

    func launchHongguoApp(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "settings", "put", "secure", "immersive_mode_confirmations", "confirmed"],
            timeoutSeconds: 5
        )
        _ = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "monkey", "-p", RuntimeConfig.androidPackageName, "-c", "android.intent.category.LAUNCHER", "1"],
            timeoutSeconds: 15
        )
    }

    func setOrientation(serial: String, mode: RuntimeConfig.OrientationMode) async {
        guard let adb = findADB() else { return }
        switch mode {
        case .portrait:
            _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", "0"], timeoutSeconds: 5)
            _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "settings", "put", "system", "user_rotation", "0"], timeoutSeconds: 5)
        case .landscape:
            _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", "0"], timeoutSeconds: 5)
            _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "settings", "put", "system", "user_rotation", "1"], timeoutSeconds: 5)
        case .auto:
            _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", "1"], timeoutSeconds: 5)
        }
    }

    func swipeNextEpisode(serial: String, resolution: RuntimeConfig.ResolutionPreset) async {
        guard let adb = findADB() else { return }
        let x = resolution.width / 2
        let yStart = Int(Double(resolution.height) * 0.78)
        let yEnd = Int(Double(resolution.height) * 0.22)
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "input", "swipe", "\(x)", "\(yStart)", "\(x)", "\(yEnd)", "150"], timeoutSeconds: 5)
    }

    func swipePreviousEpisode(serial: String, resolution: RuntimeConfig.ResolutionPreset) async {
        guard let adb = findADB() else { return }
        let x = resolution.width / 2
        let yStart = Int(Double(resolution.height) * 0.25)
        let yEnd = Int(Double(resolution.height) * 0.78)
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "input", "swipe", "\(x)", "\(yStart)", "\(x)", "\(yEnd)", "150"], timeoutSeconds: 5)
    }

    func tapPlayPause(serial: String, resolution: RuntimeConfig.ResolutionPreset) async {
        guard let adb = findADB() else { return }
        let x = resolution.width / 2
        let y = resolution.height / 2
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "input", "tap", "\(x)", "\(y)"], timeoutSeconds: 5)
    }

    func sendBackKey(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", "input", "keyevent", "4"], timeoutSeconds: 5)
    }

    /// Gracefully stops the emulator so Quick Boot snapshot saves cleanly for fast next launch.
    func gracefulStopEmulator(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(executable: adb, arguments: ["-s", serial, "emu", "kill"], timeoutSeconds: 15)
    }

    func queryEmulatorResourceUsage() async -> (cpuPercent: Double, ramMB: Int)? {
        guard let res = try? await runShell("ps -o pcpu=,rss= -p $(pgrep -f 'qemu-system-aarch64' | head -n 1) 2>/dev/null || true", timeoutSeconds: 5) else {
            return nil
        }
        let parts = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0.isWhitespace })
        guard parts.count >= 2, let cpu = Double(parts[0]), let rssKB = Int(parts[1]) else {
            return nil
        }
        return (cpu, rssKB / 1024)
    }

    // MARK: - Helpers

    private func firstExecutable(_ candidates: [String]) -> String? {
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
