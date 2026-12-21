import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端 v1.1.
/// Default canvas is exact 9:16 / 16:9 Full HD (1080×1920) with ZERO stream downscaling (24 Mbps)
/// so horizontal full-screen playback fills MacBook Pro edge-to-edge without double letterboxing!
struct RuntimeConfig: Codable, Equatable {
    static let appDisplayName = "红果漫剧"
    static let appBundleID = "dev.hongguomanju.mac"
    static let androidPackageName = "com.kylin.read"
    static let defaultAVDName = "HongguoManju_ARM64"
    static let defaultSystemImage = "system-images;android-34;default;arm64-v8a"
    static let defaultDeviceProfile = "medium_phone"

    static let officialWebsiteURL = URL(string: "https://yuyuedushu.com/")!
    static let officialAPKRedirectURL = URL(string: "https://ugapk.com/d32D1")!

    /// True 9:16 / 16:9 presets — eliminates double letterboxing on MacBook Pro full screen!
    enum ResolutionPreset: String, Codable, CaseIterable, Identifiable {
        case fhd169 = "1080x1920"
        case hd900 = "900x1600"

        var id: String { rawValue }
        var width: Int { self == .fhd169 ? 1080 : 900 }
        var height: Int { self == .fhd169 ? 1920 : 1600 }
        var density: Int { self == .fhd169 ? 420 : 350 }
        var title: String {
            self == .fhd169
                ? "真 1080P 原画（1080×1920 · 16:9 零双黑边推荐）"
                : "900P 高刷流畅（900×1600 · 16:9）"
        }
    }

    enum StreamQuality: Int, Codable, CaseIterable, Identifiable {
        case nativeOriginal = 0   // Zero downscaling: 1:1 native 1920x1080 Full HD!
        case high1600 = 1600

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .nativeOriginal: return "1:1 原画零压缩（最清晰推荐）"
            case .high1600: return "1600p 轻量高清"
            }
        }
    }

    var resolution: ResolutionPreset = .fhd169
    var streamQuality: StreamQuality = .nativeOriginal
    var maxFPS: Int = 60
    var videoBitrateMbps: Int = 24
    var enableAudio: Bool = true
    var cpuCores: Int = 6
    var ramMB: Int = 6144
    var gpuMode: String = "host"
    var alwaysOnTop: Bool = false
    var autoFullScreenOnLandscape: Bool = true
    /// When true in Full Screen, uses `.resizeAspectFill` to cover even the tiny 16:10 vs 16:9 strip.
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
        appSupportDirectory.appendingPathComponent("config_v11.json")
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
