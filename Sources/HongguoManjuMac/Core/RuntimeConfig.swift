import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端.
struct RuntimeConfig: Codable, Equatable {
    static let appDisplayName = "红果漫剧"
    static let appBundleID = "dev.hongguomanju.mac"
    static let androidPackageName = "com.kylin.read"
    static let defaultAVDName = "HongguoManju_ARM64"
    static let defaultSystemImage = "system-images;android-34;default;arm64-v8a"
    static let defaultDeviceProfile = "medium_phone"
    static let grpcPort: UInt16 = 8554

    static let officialWebsiteURL = URL(string: "https://yuyuedushu.com/")!
    static let officialAPKRedirectURL = URL(string: "https://ugapk.com/d32D1")!
    static let githubReleasesURL = URL(string: "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases")!
    static let githubLatestReleaseURL = URL(string: "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/latest")!

    /// All four presets maintain 18:9 aspect ratio so Hongguo ALWAYS shows the native「全屏观看」button below portrait videos.
    enum ResolutionPreset: String, Codable, CaseIterable, Identifiable {
        case uhd189 = "1260x2520"
        case fhd189 = "1080x2160"
        case hdPlus189 = "900x1800"
        case fast189 = "720x1440"

        var id: String { rawValue }
        var width: Int {
            switch self {
            case .uhd189: return 1260
            case .fhd189: return 1080
            case .hdPlus189: return 900
            case .fast189: return 720
            }
        }
        var height: Int {
            switch self {
            case .uhd189: return 2520
            case .fhd189: return 2160
            case .hdPlus189: return 1800
            case .fast189: return 1440
            }
        }
        var density: Int {
            switch self {
            case .uhd189: return 490
            case .fhd189: return 420
            case .hdPlus189: return 350
            case .fast189: return 280
            }
        }
        var title: String {
            switch self {
            case .uhd189: return "1260 × 2520 · 大屏精细"
            case .fhd189: return "1080 × 2160 · 推荐"
            case .hdPlus189: return "900 × 1800 · 均衡"
            case .fast189: return "720 × 1440 · 低负载"
            }
        }
    }

    /// Landscape Full Screen framing mode (cycle anytime with `⌘E`):
    /// - `fillScreen` (default): Zero-black-bar true fullscreen on 16:9 and 16:10 displays; automatically expands to 18:9 when the right-edge 选集 drawer opens.
    /// - `crop169`: Crops the left/right 5.5% margins for a larger 16:9 cinema picture while watching, with automatic 18:9 reveal when a right-edge drawer opens.
    /// - `fitFull`: Always shows 100% of the 18:9 landscape canvas.
    enum LandscapeDisplayMode: String, Codable, CaseIterable, Identifiable {
        case fitFull = "fitFull"
        case crop169 = "crop169"
        case fillScreen = "fillScreen"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .fitFull: return "完整显示"
            case .crop169: return "16:9 影院"
            case .fillScreen: return "铺满屏幕"
            }
        }
        var shortToast: String {
            switch self {
            case .fitFull: return "完整显示"
            case .crop169: return "16:9 影院"
            case .fillScreen: return "铺满屏幕"
            }
        }
        var next: LandscapeDisplayMode {
            switch self {
            case .fitFull: return .crop169
            case .crop169: return .fillScreen
            case .fillScreen: return .fitFull
            }
        }
    }

    static var recommendedCores: Int {
        let total = ProcessInfo.processInfo.activeProcessorCount
        return max(4, min(8, total - 2))
    }

    // The guest canvas is independent of the episode's streaming quality.
    var resolution: ResolutionPreset = .fhd189
    var enableAudio: Bool = true
    var volumeBoost: Double = 1.0
    var enableCasSharpening: Bool = true
    var casStrength: Double = 0.65
    var cpuCores: Int = RuntimeConfig.recommendedCores
    var ramMB: Int = 3072
    var gpuMode: String = "host"
    var alwaysOnTop: Bool = false
    var autoFullScreenOnLandscape: Bool = true
    var landscapeDisplayMode: LandscapeDisplayMode = .fillScreen
    var keepAliveInDockOnClose: Bool = false
    // Earlier versions stored "true" unconditionally, even when the user
    // never chose standby. Require a deliberate opt-in under the new behavior.
    var closeBehaviorVersion: Int = 1

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let size = try c.decodeIfPresent(String.self, forKey: .resolution) ?? ""
        switch size {
        case "720x1600": resolution = .fast189
        case "1080x1920": resolution = .fhd189
        default: resolution = ResolutionPreset(rawValue: size) ?? .fhd189
        }
        enableAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? true
        volumeBoost = try c.decodeIfPresent(Double.self, forKey: .volumeBoost) ?? 1.0
        enableCasSharpening = try c.decodeIfPresent(Bool.self, forKey: .enableCasSharpening) ?? true
        casStrength = try c.decodeIfPresent(Double.self, forKey: .casStrength) ?? 0.65
        cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? RuntimeConfig.recommendedCores
        ramMB = try c.decodeIfPresent(Int.self, forKey: .ramMB) ?? 3072
        gpuMode = try c.decodeIfPresent(String.self, forKey: .gpuMode) ?? "host"
        alwaysOnTop = try c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? false
        autoFullScreenOnLandscape = try c.decodeIfPresent(Bool.self, forKey: .autoFullScreenOnLandscape) ?? true
        landscapeDisplayMode = try c.decodeIfPresent(LandscapeDisplayMode.self, forKey: .landscapeDisplayMode) ?? .fillScreen
        if (try c.decodeIfPresent(Int.self, forKey: .closeBehaviorVersion) ?? 0) >= 1 {
            keepAliveInDockOnClose = try c.decodeIfPresent(Bool.self, forKey: .keepAliveInDockOnClose) ?? false
        }
    }

    static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("HongguoManjuMac", isDirectory: true)
    }

    static var apkCacheDirectory: URL {
        appSupportDirectory.appendingPathComponent("apks", isDirectory: true)
    }

    static var backupDirectory: URL {
        appSupportDirectory.appendingPathComponent("backups", isDirectory: true)
    }

    static var latestAPKFile: URL {
        apkCacheDirectory.appendingPathComponent("kylin_read_latest.apk")
    }

    static var officialIconFile: URL {
        appSupportDirectory.appendingPathComponent("official_icon.png")
    }

    static var configFileURL: URL {
        appSupportDirectory.appendingPathComponent("config_v30.json")
    }

    static var defaultSDKRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Android/sdk", isDirectory: true)
    }

    static var avdDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".android/avd/\(defaultAVDName).avd", isDirectory: true)
    }

    static func load() -> RuntimeConfig {
        let versions = [configFileURL] + ["config_v20.json", "config_v11.json", "config_v1.json"].map {
            appSupportDirectory.appendingPathComponent($0)
        }
        for path in versions {
            if let data = try? Data(contentsOf: path),
               let decoded = try? JSONDecoder().decode(RuntimeConfig.self, from: data) {
                return decoded
            }
        }
        return RuntimeConfig()
    }

    func save() {
        try? FileManager.default.createDirectory(at: Self.appSupportDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: Self.configFileURL, options: .atomic)
        }
    }
}
