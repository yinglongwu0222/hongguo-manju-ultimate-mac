import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端 v3.0 (True Zero-Copy Metal + Direct gRPC Audio).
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

    /// All 3 presets maintain 18:9 aspect ratio so Hongguo ALWAYS shows the native「全屏观看」button below portrait videos,
    /// while our Apple Metal fragment shader crops landscape frames to exact 16:9 edge-to-edge with zero black boxes!
    enum ResolutionPreset: String, Codable, CaseIterable, Identifiable {
        case fhd189 = "1080x2160"
        case hdPlus189 = "900x1800"
        case fast189 = "720x1440"

        var id: String { rawValue }
        var width: Int {
            switch self {
            case .fhd189: return 1080
            case .hdPlus189: return 900
            case .fast189: return 720
            }
        }
        var height: Int {
            switch self {
            case .fhd189: return 2160
            case .hdPlus189: return 1800
            case .fast189: return 1440
            }
        }
        var density: Int {
            switch self {
            case .fhd189: return 420
            case .hdPlus189: return 350
            case .fast189: return 280
            }
        }
        var title: String {
            switch self {
            case .fhd189: return "无损原画 1080P（1080×2160 · 极致清晰）"
            case .hdPlus189: return "高帧丝滑 900P（900×1800 · 清晰与帧率均衡推荐）"
            case .fast189: return "满帧 60FPS 极速（720×1440 · 极致丝滑）"
            }
        }
    }

    static var recommendedCores: Int {
        let total = ProcessInfo.processInfo.activeProcessorCount
        return max(4, min(8, total - 2))
    }

    /// 900×1800 @ 350dpi delivers razor-sharp uncompressed Retina visuals with 31% less GPU pixel bandwidth (~50+ FPS),
    /// while preserving the native「全屏观看」button; users can switch to 1080P or 720P anytime in Settings.
    var resolution: ResolutionPreset = .hdPlus189
    var enableAudio: Bool = true
    var volumeBoost: Double = 1.0 // 1.0 = YouTube -14 LUFS standard loudness
    var enableCasSharpening: Bool = true
    var casStrength: Double = 0.45
    var cpuCores: Int = RuntimeConfig.recommendedCores
    var ramMB: Int = 6144
    var gpuMode: String = "host"
    var alwaysOnTop: Bool = false
    var autoFullScreenOnLandscape: Bool = true
    var autoCropLandscapeTo169: Bool = true
    var fillEntireScreenInFullScreen: Bool = false
    var keepAliveInDockOnClose: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decodeIfPresent(ResolutionPreset.self, forKey: .resolution) ?? .hdPlus189
        enableAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? true
        volumeBoost = try c.decodeIfPresent(Double.self, forKey: .volumeBoost) ?? 1.0
        enableCasSharpening = try c.decodeIfPresent(Bool.self, forKey: .enableCasSharpening) ?? true
        casStrength = try c.decodeIfPresent(Double.self, forKey: .casStrength) ?? 0.45
        cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? RuntimeConfig.recommendedCores
        ramMB = try c.decodeIfPresent(Int.self, forKey: .ramMB) ?? 6144
        gpuMode = try c.decodeIfPresent(String.self, forKey: .gpuMode) ?? "host"
        alwaysOnTop = try c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? false
        autoFullScreenOnLandscape = try c.decodeIfPresent(Bool.self, forKey: .autoFullScreenOnLandscape) ?? true
        autoCropLandscapeTo169 = try c.decodeIfPresent(Bool.self, forKey: .autoCropLandscapeTo169) ?? true
        fillEntireScreenInFullScreen = try c.decodeIfPresent(Bool.self, forKey: .fillEntireScreenInFullScreen) ?? false
        keepAliveInDockOnClose = try c.decodeIfPresent(Bool.self, forKey: .keepAliveInDockOnClose) ?? true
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
        guard let data = try? Data(contentsOf: configFileURL),
              let decoded = try? JSONDecoder().decode(RuntimeConfig.self, from: data) else {
            return RuntimeConfig()
        }
        return decoded
    }

    func save() {
        try? FileManager.default.createDirectory(at: Self.appSupportDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: Self.configFileURL, options: .atomic)
        }
    }
}
