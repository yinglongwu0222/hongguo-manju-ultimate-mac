import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端 v1.0 (Single-Window Native Mac Edition).
struct RuntimeConfig: Codable, Equatable {
    static let appDisplayName = "红果漫剧"
    static let appBundleID = "dev.hongguomanju.mac"
    static let androidPackageName = "com.kylin.read"
    static let defaultAVDName = "HongguoManju_ARM64"
    static let defaultSystemImage = "system-images;android-34;default;arm64-v8a"
    static let defaultDeviceProfile = "medium_phone"

    static let officialWebsiteURL = URL(string: "https://yuyuedushu.com/")!
    static let officialAPKRedirectURL = URL(string: "https://ugapk.com/d32D1")!

    enum OrientationMode: String, Codable, CaseIterable, Identifiable {
        case portrait = "portrait"
        case landscape = "landscape"
        case auto = "auto"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .portrait: return "竖屏"
            case .landscape: return "横屏"
            case .auto: return "自动"
            }
        }
    }

    enum ResolutionPreset: String, Codable, CaseIterable, Identifiable {
        case hd = "720x1600"
        case fhd = "1080x2400"

        var id: String { rawValue }
        var width: Int { self == .fhd ? 1080 : 720 }
        var height: Int { self == .fhd ? 2400 : 1600 }
        var density: Int { self == .fhd ? 420 : 320 }
        var title: String { self == .hd ? "720×1600（极速丝滑推荐）" : "1080×2400（超高像素）" }
    }

    enum StreamQuality: Int, Codable, CaseIterable, Identifiable {
        case balanced = 1280
        case crisp = 1600

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .balanced: return "高清丝滑（1280 长边，推荐）"
            case .crisp: return "原生锐利（1600 长边）"
            }
        }
    }

    var resolution: ResolutionPreset = .hd
    var streamQuality: StreamQuality = .balanced
    var maxFPS: Int = 60
    var videoBitrateMbps: Int = 10
    var enableAudio: Bool = true
    var cpuCores: Int = 6
    var ramMB: Int = 6144
    var gpuMode: String = "host"
    var alwaysOnTop: Bool = false
    var autoFullScreenOnLandscape: Bool = true

    static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("HongguoManjuMac", isDirectory: true)
    }

    static var apkCacheDirectory: URL {
        appSupportDirectory.appendingPathComponent("apks", isDirectory: true)
    }

    static var latestAPKFile: URL {
        apkCacheDirectory.appendingPathComponent("kylin_read_latest.apk")
    }

    static var configFileURL: URL {
        appSupportDirectory.appendingPathComponent("config_v1.json")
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
