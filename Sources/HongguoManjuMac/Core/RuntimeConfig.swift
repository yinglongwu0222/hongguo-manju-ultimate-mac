import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端 v2.0 (Zero-Copy Direct Metal MMAP Edition).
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

    /// 1080×2160 (18:9 @ 420dpi) guarantees Hongguo ALWAYS shows the native「全屏观看」button below portrait video,
    /// while our Apple Metal fragment shader crops landscape frames to exact 16:9 (1920×1080) with zero black boxes!
    enum ResolutionPreset: String, Codable, CaseIterable, Identifiable {
        case fhd189 = "1080x2160"
        case hd189 = "900x1800"

        var id: String { rawValue }
        var width: Int { self == .fhd189 ? 1080 : 900 }
        var height: Int { self == .fhd189 ? 2160 : 1800 }
        var density: Int { self == .fhd189 ? 420 : 350 }
        var title: String {
            self == .fhd189
                ? "无损原画 1080P（1080×2160 · 带全屏观看键推荐）"
                : "极速高刷 900P（900×1800 · 极致流畅）"
        }
    }

    var resolution: ResolutionPreset = .fhd189
    var enableAudio: Bool = true
    var cpuCores: Int = 6
    var ramMB: Int = 6144
    var gpuMode: String = "host"
    var alwaysOnTop: Bool = false
    var autoFullScreenOnLandscape: Bool = true
    var autoCropLandscapeTo169: Bool = true
    var fillEntireScreenInFullScreen: Bool = false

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
        appSupportDirectory.appendingPathComponent("config_v20.json")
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
