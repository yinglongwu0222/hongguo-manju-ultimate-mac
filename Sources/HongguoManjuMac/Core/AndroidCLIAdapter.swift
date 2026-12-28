import Darwin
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

    // One reader per descriptor. A termination handler racing a readability
    // callback could consume the last short reply (e.g. "adb forward tcp:0").
    // Both streams are drained concurrently, then joined with process exit.
    private final class CommandStream: @unchecked Sendable {
        let pipe = Pipe()
        private(set) var text = ""

        func drain(in group: DispatchGroup) {
            DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
                text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            }
        }
    }

    private final class ProcessGate: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func attach(_ process: Process) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                self.process = process
                return true
            }
        }

        func cancel() {
            let target = lock.withLock { () -> Process? in
                cancelled = true
                return process
            }
            if let target { Self.stop(target) }
        }

        static func stop(_ process: Process) {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning, pid > 1 { Darwin.kill(pid, SIGKILL) }
            }
        }
    }

    func run(
        executable: String,
        arguments: [String],
        stdinText: String? = nil,
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval = 120
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let gate = ProcessGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                var env = buildEnvironment()
                for (key, value) in extraEnvironment { env[key] = value }
                process.environment = env

                let output = CommandStream()
                let errors = CommandStream()
                let input = stdinText.map { _ in Pipe() }
                process.standardOutput = output.pipe
                process.standardError = errors.pipe
                if let input { process.standardInput = input }
                else { process.standardInput = FileHandle.nullDevice }

                guard gate.attach(process) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let group = DispatchGroup()
                let timer = DispatchSource.makeTimerSource(queue: .global())
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    ProcessGate.stop(process)
                }
                timer.resume()
                group.enter()
                process.terminationHandler = { _ in
                    timer.cancel()
                    group.leave()
                }
                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    group.leave()
                    continuation.resume(throwing: error)
                    return
                }
                output.drain(in: group)
                errors.drain(in: group)
                if let input, let stdinText {
                    DispatchQueue.global().async {
                        let handle = input.fileHandleForWriting
                        try? handle.write(contentsOf: Data(stdinText.utf8))
                        try? handle.close()
                    }
                }
                group.notify(queue: .global(qos: .userInitiated)) {
                    continuation.resume(returning: CommandResult(
                        exitCode: process.terminationStatus, stdout: output.text, stderr: errors.text
                    ))
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    func runShell(_ script: String, timeoutSeconds: TimeInterval = 300) async throws -> CommandResult {
        try await run(executable: "/bin/zsh", arguments: ["-lc", script], timeoutSeconds: timeoutSeconds)
    }

    // MARK: - Environment Bootstrap & High-Performance AVD Provisioning

    func bootstrapMissingTools(onLog: @escaping @Sendable (String) -> Void) async throws {
        var status = inspectEnvironment()

        guard let brewPath = status.brewPath else {
            throw NSError(domain: "HongguoManjuMac", code: 1001, userInfo: [
                NSLocalizedDescriptionKey: "未检测到 Homebrew，请先安装 Homebrew (https://brew.sh)。"
            ])
        }

        if status.javaHome == nil || status.scrcpyPath == nil {
            onLog("正在安装 OpenJDK 17 与 scrcpy...")
            let res = try await run(
                executable: brewPath,
                arguments: ["install", "openjdk@17", "scrcpy"],
                extraEnvironment: ["HOMEBREW_NO_AUTO_UPDATE": "1"],
                timeoutSeconds: 600
            )
            if !res.isSuccess {
                throw NSError(domain: "HongguoManjuMac", code: 1002, userInfo: [NSLocalizedDescriptionKey: "安装 openjdk@17 / scrcpy 失败：\n\(res.combinedOutput)"])
            }
        }

        status = inspectEnvironment()
        if status.sdkManagerPath == nil && status.androidCLIPath == nil {
            onLog("正在安装 Android Command-line Tools...")
            let res = try await run(
                executable: brewPath,
                arguments: ["install", "--cask", "android-commandlinetools"],
                extraEnvironment: ["HOMEBREW_NO_AUTO_UPDATE": "1"],
                timeoutSeconds: 300
            )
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

    static let disabledEmulatorFeatures: [String] = [
        "GLPipeChecksum",
        "BluetoothEmulation",
        "ModemSimulator",
        "MultiDisplay",
        "ScreenRecording",
        "VirtualScene",
        "GnssGrpcV1",
        "Uwb",
        "NetsimWebUi",
        "NetsimCliUi",
        "WiFiPacketStream",
        "QuickbootFileBacked",
        "FastSnapshotV1",
        "GenericSnapshotsUI",
        "DownloadableSnapshot",
        "Vulkan",
        "VulkanQueueSubmitWithCommands",
        "VulkanAstcLdrEmulation",
        "VulkanVirtualQueue",
        "VulkanUseDedicatedAhbMemoryType",
        "CarVHalTable",
        "CarVhalReplay",
        "CarRotary",
        "TvRemote",
        "XrModeUI",
        "XrDimming",
        "XrHandAndEyePointers",
        "XrStatusLed",
        "DeviceSkinOverlay",
        "SupportPixelFold",
        "QemuCameraSensorOrientation",
        "LocationUiV2",
        "MicrophoneToggleUI",
        "AllAppsForHomeTray",
        "VirtioTablet",
        "VirtioDualModeMouse",
        "DualModeMouseDisplayHostCursor"
    ]

    static let disabledGuestPackages: [String] = [
        "com.android.inputmethod.latin",
        "com.android.bluetooth",
        "com.android.bluetoothmidiservice",
        "com.android.camera2",
        "com.android.calendar",
        "com.android.contacts",
        "com.android.dialer",
        "com.android.messaging",
        "com.android.music",
        "com.android.quicksearchbox",
        "com.android.printspooler",
        "com.android.bips",
        "com.android.deskclock",
        "com.android.gallery3d",
        "com.android.traceur",
        "com.android.emulator.multidisplay",
        "com.android.cellbroadcastreceiver.module",
        "com.android.cellbroadcastservice",
        "com.android.rkpdapp",
        "com.android.devicelockcontroller",
        "com.android.dynsystem",
        "com.android.imsserviceentitlement",
        "com.android.managedprovisioning",
        "com.android.dreams.basic",
        "com.android.dreams.phototable",
        "com.android.wallpaper.livepicker",
        "com.android.wallpaperpicker",
        "com.android.stk",
        "com.android.simappdialog",
        "com.android.calllogbackup",
        "com.android.egg",
        "com.android.providers.calendar",
        "com.android.providers.contacts",
        "com.android.providers.blockednumber",
        "com.android.providers.userdictionary",
        "com.android.statementservice",
        "com.android.localtransport",
        "com.android.bookmarkprovider",
        "com.android.companiondevicemanager",
        "com.android.onetimeinitializer"
    ]

    static func avdConfigOverrides(config: RuntimeConfig) -> [String: String] {
        [
            "hw.cpu.ncore": "\(config.cpuCores)",
            "hw.ramSize": "\(config.ramMB)",
            "vm.heapSize": config.ramMB <= 3072 ? "512" : "768",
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
            "hw.keyboard.lid": "no",
            "hw.audioInput": "no",
            "hw.audioOutput": "yes",
            "hw.camera.back": "none",
            "hw.camera.front": "none",
            "hw.gps": "no",
            "hw.gsmModem": "no",
            "hw.sdCard": "no",
            "hw.accelerometer": "no",
            "hw.accelerometer_uncalibrated": "no",
            "hw.gyroscope": "no",
            "hw.sensors.gyroscope_uncalibrated": "no",
            "hw.sensors.humidity": "no",
            "hw.sensors.light": "no",
            "hw.sensors.magnetic_field": "no",
            "hw.sensors.magnetic_field_uncalibrated": "no",
            "hw.sensors.orientation": "yes",
            "hw.sensors.pressure": "no",
            "hw.sensors.proximity": "no",
            "hw.sensors.temperature": "no",
            "disk.dataPartition.size": "8192M",
            "fastboot.forceFastBoot": "no",
            "PlayStore.enabled": "false"
        ]
    }

    static func emulatorArguments(config: RuntimeConfig) -> [String] {
        let featureFlags = disabledEmulatorFeatures.map { "-\($0)" }.joined(separator: ",")
        return [
            "-avd", RuntimeConfig.defaultAVDName,
            "-no-window",
            "-no-audio", // Never mix host QEMU playback with the client.
            "-no-boot-anim",
            "-no-snapshot",
            "-no-metrics",
            "-crash-report-mode", "disabled",
            "-no-sim",
            "-no-passive-gps",
            "-no-location-ui",
            "-no-cache",
            "-feature", featureFlags,
            "-gpu", config.gpuMode,
            "-cores", "\(config.cpuCores)",
            "-memory", "\(config.ramMB)",
            "-grpc", "\(RuntimeConfig.grpcPort)",
            "-netdelay", "none",
            "-netspeed", "full"
        ]
    }

    /// Keep the dedicated AOSP device's hardware settings in sync with the selected preset.
    func applyAVDConfig(config: RuntimeConfig) throws {
        let avdConfigURL = RuntimeConfig.avdDirectory.appendingPathComponent("config.ini")
        guard fm.fileExists(atPath: avdConfigURL.path) else { return }

        let existing = try String(contentsOf: avdConfigURL, encoding: .utf8)
        let overrides = Self.avdConfigOverrides(config: config)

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
        // We launch with -no-snapshot, so even after a hardware change there is no
        // reason to delete the user's saved snapshots or any other AVD data.
        if newContent != existing {
            try newContent.write(to: avdConfigURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Emulator & Display Process Management

    /// A serial is assigned at boot and can be reused by an unrelated AVD.
    /// Verify the console's AVD name before sending any guest commands.
    func activeEmulatorSerial() async -> String? {
        guard let adb = findADB() else { return nil }
        guard let res = try? await run(executable: adb, arguments: ["devices"], timeoutSeconds: 8),
              res.isSuccess else { return nil }
        for line in res.stdout.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0].hasPrefix("emulator-"), parts[1] == "device" else { continue }
            let serial = String(parts[0])
            if await isDedicatedEmulator(serial: serial, adb: adb) { return serial }
        }
        return nil
    }

    private func isDedicatedEmulator(serial: String, adb: String) async -> Bool {
        guard let name = try? await run(
            executable: adb,
            arguments: ["-s", serial, "emu", "avd", "name"],
            timeoutSeconds: 3
        ), name.isSuccess else { return false }
        return Self.isDedicatedAVD(name.stdout)
    }

    static func isDedicatedAVD(_ consoleReply: String) -> Bool {
        let name = consoleReply.split(whereSeparator: \.isNewline).first
        return name?.trimmingCharacters(in: .whitespaces) == RuntimeConfig.defaultAVDName
    }

    /// HongguoController holds the macOS activity assertion only while viewing.
    func spawnHeadlessEmulator(config: RuntimeConfig, onOutput: @escaping @Sendable (String) -> Void) throws -> Process {
        guard let emulator = findEmulator() else {
            throw NSError(domain: "HongguoManjuMac", code: 2001, userInfo: [NSLocalizedDescriptionKey: "未找到 Android Emulator。"])
        }
        try applyAVDConfig(config: config)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: emulator)
        proc.arguments = Self.emulatorArguments(config: config)
        proc.environment = buildEnvironment()

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else if let text = String(data: data, encoding: .utf8) {
                onOutput(text)
            }
        }

        try proc.run()
        return proc
    }

    /// Exact regex pattern matching ONLY the live QEMU binary for this AVD (bracket `[q]` prevents pgrep/pkill ever matching itself).
    var qemuProcessPattern: String {
        let name = NSRegularExpression.escapedPattern(for: RuntimeConfig.defaultAVDName)
        return #"^([^[:space:]]*/)?[q]emu-system-aarch64-headless([[:space:]].*)?[[:space:]]+-avd[[:space:]]+\#(name)([[:space:]]|$)"#
    }

    func isAVDQemuRunning() async -> Bool {
        let res = try? await run(executable: "/usr/bin/pgrep", arguments: ["-u", "\(geteuid())", "-f", qemuProcessPattern], timeoutSeconds: 4)
        return res?.exitCode == 0
    }

    /// Cleans up any leftover/orphaned/shutting-down `qemu-system-aarch64` process for `HongguoManju_ARM64`
    /// and removes stale `.lock` files so launching NEVER silently crashes with "Running multiple emulators with the same AVD"!
    func ensureNoOrphanedEmulatorProcess() async {
        if await isAVDQemuRunning() {
            // Give any graceful shutdown up to 3.5s first
            for _ in 0..<7 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if !(await isAVDQemuRunning()) { break }
            }
        }

        // If still stuck/orphaned (e.g. user quit mid-boot or emulator hung offline), terminate cleanly
        if await isAVDQemuRunning(), let serial = await activeEmulatorSerial(), let adb = findADB() {
            _ = try? await run(executable: adb, arguments: ["-s", serial, "emu", "kill"], timeoutSeconds: 4)
            for _ in 0..<6 {
                if !(await isAVDQemuRunning()) { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        if await isAVDQemuRunning() {
            _ = try? await run(executable: "/usr/bin/pkill", arguments: ["-TERM", "-u", "\(geteuid())", "-f", qemuProcessPattern], timeoutSeconds: 4)
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !(await isAVDQemuRunning()) { break }
            }
            if await isAVDQemuRunning() {
                _ = try? await run(executable: "/usr/bin/pkill", arguments: ["-KILL", "-u", "\(geteuid())", "-f", qemuProcessPattern], timeoutSeconds: 4)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }

        // Remove stale AVD lock files ONLY when zero qemu processes for this AVD are running
        if !(await isAVDQemuRunning()) {
            let lockNames = ["hardware-qemu.ini.lock", "multiinstance.lock", "userdata-qemu.img.qcow2.lock", "cache.img.qcow2.lock"]
            for name in lockNames {
                try? fm.removeItem(at: RuntimeConfig.avdDirectory.appendingPathComponent(name))
            }
        }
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

        while true {
            let elapsed = Int(Date().timeIntervalSince(startTime))
            if elapsed >= timeoutSeconds {
                throw NSError(domain: "HongguoManjuMac", code: 2003, userInfo: [
                    NSLocalizedDescriptionKey: "等待 ARM64 内核启动超时（\(timeoutSeconds)s），正在自动清理重试。"
                ])
            }

            // FAIL FAST: if emulator died on launch (e.g. lock/port error), don't spin blindly!
            if elapsed >= 2, let proc = emulatorProcess, !proc.isRunning {
                let qemuAlive = await isAVDQemuRunning()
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
            }

            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: - Dedicated Hongguo Manju ADB Tuning & Controls

    /// Settings live in this AVD, so they survive a cold boot. Don't issue
    /// wm resets or rebuild system overlays while the first decoder starts.
    func applyGuestPerformanceTweaks(serial: String) async {
        guard let adb = findADB() else { return }
        let disableList = Self.disabledGuestPackages.joined(separator: " ")
        let script = """
        marker=/data/local/tmp/hongguo-display-v38
        [ -f "$marker" ] && exit 0
        if wm size | grep -q 'Override size:'; then wm size reset || exit 1; fi
        if wm density | grep -q 'Override density:'; then wm density reset || exit 1; fi
        settings put secure immersive_mode_confirmations confirmed || exit 1
        settings put secure show_ime_with_hard_keyboard 0 || exit 1
        for pkg in \(disableList); do
            pm disable-user --user 0 "$pkg" >/dev/null 2>&1 || true
            am force-stop "$pkg" >/dev/null 2>&1 || true
        done
        settings put global window_animation_scale 0 || exit 1
        settings put global transition_animation_scale 0 || exit 1
        settings put global animator_duration_scale 0.75 || exit 1
        if ! cmd overlay list | grep -Fq '[x] com.android.internal.systemui.navbar.gestural'; then
            cmd overlay enable com.android.internal.systemui.navbar.gestural >/dev/null 2>&1 || true
        fi
        touch "$marker"
        """
        _ = try? await run(executable: adb, arguments: ["-s", serial, "shell", script], timeoutSeconds: 20)
    }

    /// Some AOSP images accept the media_session command without changing the
    /// active speaker stream. Check the actual level before sending any keys.
    @discardableResult
    func ensureMaxGuestMediaVolume(serial: String) async -> Bool {
        guard let adb = findADB() else { return false }
        let target = 15
        func shell(_ command: String) async -> Int? {
            guard let res = try? await run(
                executable: adb,
                arguments: ["-s", serial, "shell", command],
                timeoutSeconds: 4
            ), res.isSuccess else { return nil }
            return Self.musicVolume(in: res.stdout)
        }

        let reported = await shell("cmd media_session volume --stream 3 --set \(target) --get")
        if reported == target { return true }

        let inspectMusic = "dumpsys audio | grep -A 8 '^- STREAM_MUSIC:'"
        guard let current = await shell(inspectMusic) ?? reported, (0...target).contains(current) else {
            return false
        }
        if current == target { return true }

        // Send only the missing volume-up events in one input process.
        let keys = Array(repeating: "24", count: target - current)
        guard let result = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "input", "keyevent"] + keys,
            timeoutSeconds: 5
        ), result.isSuccess else { return false }
        return await shell(inspectMusic) == target
    }

    static func musicVolume(in output: String) -> Int? {
        for line in output.lowercased().split(whereSeparator: \.isNewline) {
            for label in ["volume is ", "streamvolume:"] {
                guard let range = line.range(of: label) else { continue }
                let value = line[range.upperBound...].drop(while: \.isWhitespace).prefix(while: \.isNumber)
                if let level = Int(value) { return level }
            }
        }
        return nil
    }

    /// Take one WindowManager + InputMethod snapshot so focus, rotation, modal
    /// windows and active text editing describe the same moment.
    struct DisplaySnapshot {
        var rotation: Int?
        var focus: (isHongguoForeground: Bool, isRootHomeFeed: Bool)?
        var isPlayerForeground = false
        var isTextInputActive = false
    }

    // A display-only dump avoids enumerating every Android window, surface
    // and animator while the player is starting a new activity.
    func displayHandoff(serial: String) async -> (rotation: Int?, starting: Bool)? {
        guard let adb = findADB() else { return nil }
        let query = "dumpsys window displays | grep -E 'mCurrentRotation=|mCurrentFocus='"
        guard let result = try? await run(executable: adb, arguments: ["-s", serial, "shell", query],
                                          timeoutSeconds: 1), result.isSuccess else { return nil }
        return (Self.rotation(in: result.stdout), Self.isStartingWindow(result.stdout))
    }

    static func isStartingWindow(_ output: String) -> Bool {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.contains("mCurrentFocus=") }) else {
            return false // Unknown Android format. Don't block interaction.
        }
        return line.contains("mCurrentFocus=null") || line.contains("com.android.launcher") ||
               line.contains("FallbackHome") || line.contains("Splash Screen") ||
               (line.contains(RuntimeConfig.androidPackageName + "/") && line.contains(".SplashActivity"))
    }

    /// During activity handoff mCurrentFocus may be null for several frames.
    /// Rotation is still valid. Never use partial focus data to relaunch the app.
    func queryDisplayAndFocusState(serial: String) async -> DisplaySnapshot? {
        guard let adb = findADB() else { return nil }
        let cmd = """
        dumpsys window | grep -E 'mCurrentRotation=|mCurrentFocus=|WindowStateAnimator.*com[.]kylin[.]read/'
        echo '---HG-IME---'
        dumpsys input_method | grep -E 'mInputShown=|mCurFocusedWindow=|mServedInputConnection=|mServedInputConnectionWrapper=|mCurrentEditorInfo=|mCurAttribute=|inputType=' || true
        """
        guard let res = try? await run(executable: adb, arguments: ["-s", serial, "shell", cmd], timeoutSeconds: 2),
              res.isSuccess else { return nil }
        return Self.displaySnapshot(in: res.stdout)
    }

    static func displaySnapshot(in output: String) -> DisplaySnapshot {
        let parts = output.components(separatedBy: "---HG-IME---")
        let windowOutput = parts[0]
        let imeOutput = parts.count > 1 ? parts[1] : ""
        let textActive = !imeOutput.isEmpty && TextInputRouter.isEditorActive(in: imeOutput)
        if let info = displayAndFocusState(in: windowOutput) {
            let focus = windowOutput.split(whereSeparator: \.isNewline).first { $0.contains("mCurrentFocus=") }
            return DisplaySnapshot(rotation: info.rotation, focus: (info.isHongguoForeground, info.isRootHomeFeed),
                                   isPlayerForeground: focus?.contains(RuntimeConfig.androidPackageName + "/") == true,
                                   isTextInputActive: textActive)
        }
        return DisplaySnapshot(rotation: rotation(in: windowOutput), focus: nil, isTextInputActive: textActive)
    }

    static func rotation(in output: String) -> Int? {
        guard let marker = output.range(of: "mCurrentRotation=") else { return nil }
        switch output[marker.upperBound...].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }) {
        case "ROTATION_0", "0": return 0
        case "ROTATION_90", "1": return 1
        case "ROTATION_180", "2": return 2
        case "ROTATION_270", "3": return 3
        default: return nil
        }
    }

    static func displayAndFocusState(in output: String) -> (isHongguoForeground: Bool, isRootHomeFeed: Bool, rotation: Int)? {
        let rotation = rotation(in: output)
        var focus: String?
        var windowCount = 0
        for line in output.split(whereSeparator: \.isNewline) {
            if focus == nil, let marker = line.range(of: "mCurrentFocus=") {
                focus = line[marker.upperBound...].trimmingCharacters(in: .whitespaces)
            } else if line.drop(while: \.isWhitespace).hasPrefix("WindowStateAnimator{"),
                      line.contains(RuntimeConfig.androidPackageName + "/") {
                // Ignore the duplicate "Window #N: WindowStateAnimator{...}"
                // summary printed in the same Android 14 dump.
                windowCount += 1
            }
        }
        // Focus is transiently null during rotation. A partial dump must not
        // force the window into portrait mode or interrupt an Android dialog.
        guard let rotation, let focus, !focus.isEmpty, focus != "null" else { return nil }
        let isHongguo = focus.contains(RuntimeConfig.androidPackageName)
        let isHome = isHongguo && focus.contains("MainFragmentActivity") && windowCount <= 1
        let isLauncher = !isHongguo && (focus.contains("Launcher") || focus.contains("FallbackHome")
            || focus.contains("com.android.launcher"))
        return (!isLauncher, isHome, rotation)
    }

    struct GuestPackage {
        let version: String
        let compilation: String?

        var summary: String {
            switch compilation {
            case "speed": return "完整预编译"
            case "speed-profile": return "常用代码预编译"
            case "verify": return "按需编译"
            default: return "系统管理"
            }
        }
    }

    static func guestPackage(in output: String) -> GuestPackage? {
        var version: String?
        var compilation: String?
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("versionName=") { version = String(text.dropFirst("versionName=".count)) }
            if text.contains("known secondary dex files:") { break }
            if compilation == nil, text.hasPrefix("arm64:"), let start = text.range(of: "[status=") {
                compilation = String(text[start.upperBound...].prefix(while: { $0 != "]" }))
            }
        }
        guard let version, !version.isEmpty else { return nil }
        return GuestPackage(version: version, compilation: compilation)
    }

    func installedGuestPackage(serial: String) async throws -> GuestPackage? {
        guard let adb = findADB() else { throw POSIXError(.ENOENT) }
        let result = try await run(executable: adb, arguments: ["-s", serial, "shell", "dumpsys", "package", RuntimeConfig.androidPackageName], timeoutSeconds: 10)
        guard result.isSuccess, !result.stdout.isEmpty else { throw POSIXError(.EIO) }
        if let pkg = Self.guestPackage(in: result.stdout) { return pkg }
        guard result.stdout.contains("Unable to find package") || result.stdout.contains("Unknown package") else {
            // A partial boot response must never reinstall an existing APK.
            let check = try await run(executable: adb, arguments: ["-s", serial, "shell", "pm", "list", "packages", RuntimeConfig.androidPackageName], timeoutSeconds: 6)
            if check.isSuccess, !check.stdout.contains("package:" + RuntimeConfig.androidPackageName) { return nil }
            throw POSIXError(.EAGAIN)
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

    /// Ask ART only after an installation. The compiler may choose a weaker
    /// filter, so the caller always reads the resulting package state.
    func optimizeHongguoAOT(serial: String) async {
        guard let adb = findADB() else { return }
        _ = try? await run(
            executable: adb,
            arguments: ["-s", serial, "shell", "cmd", "package", "compile", "-m", "speed",
                        "--primary-dex", RuntimeConfig.androidPackageName],
            timeoutSeconds: 420
        )
    }

    @discardableResult
    func launchHongguoApp(serial: String) async -> Bool {
        guard let adb = findADB() else { return false }
        let args = ["-s", serial, "shell", "am", "start", "-W", "-a", "android.intent.action.MAIN",
                    "-c", "android.intent.category.LAUNCHER", "-p", RuntimeConfig.androidPackageName, "-f", "0x10200000"]
        let result = try? await run(executable: adb, arguments: args, timeoutSeconds: 18)
        if let result, result.isSuccess, !result.combinedOutput.contains("Error:") { return true }
        guard !Task.isCancelled, await isDedicatedEmulator(serial: serial, adb: adb) else { return false }
        // Only fall back when the launcher intent could not be resolved. A
        // slow app may already own the screen when the -W deadline expires.
        if let focus = await queryDisplayAndFocusState(serial: serial), focus.isPlayerForeground { return true }
        let fallback = try? await run(executable: adb,
            arguments: ["-s", serial, "shell", "monkey", "-p", RuntimeConfig.androidPackageName, "-c", "android.intent.category.LAUNCHER", "1"],
            timeoutSeconds: 8)
        return fallback?.isSuccess == true
    }

    func resumeIfPaused(serial: String) async {
        guard let adb = findADB(),
              let status = try? await run(executable: adb, arguments: ["-s", serial, "emu", "avd", "status"], timeoutSeconds: 2),
              status.stdout.contains("stopped"), await isDedicatedEmulator(serial: serial, adb: adb) else { return }
        _ = try? await run(executable: adb, arguments: ["-s", serial, "emu", "avd", "start"], timeoutSeconds: 3)
    }

    func gracefulStopEmulator(serial: String) async {
        guard let adb = findADB(), await isDedicatedEmulator(serial: serial, adb: adb) else { return }
        _ = try? await run(executable: adb, arguments: ["-s", serial, "emu", "kill"], timeoutSeconds: 15)
    }

    func queryEmulatorResourceUsage() async -> (cpuPercent: Double, ramMB: Int)? {
        guard let match = try? await run(executable: "/usr/bin/pgrep", arguments: ["-u", "\(geteuid())", "-f", qemuProcessPattern], timeoutSeconds: 3),
              let pid = match.stdout.split(whereSeparator: \.isWhitespace).first,
              let res = try? await run(executable: "/bin/ps", arguments: ["-o", "pcpu=,rss=", "-p", String(pid)], timeoutSeconds: 3),
              res.isSuccess else { return nil }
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
