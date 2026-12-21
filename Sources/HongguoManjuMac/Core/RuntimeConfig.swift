import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端.
/// Tuned specifically for Apple Silicon (M1/M2/M3/M4) maximum smoothness.
struct RuntimeConfig: Codable, Equatable {
    static let appDisplayName = "红果漫剧"
    static let appBundleID = "dev.hongguomanju.mac"
    static let androidPackageName = "com.kylin.read"
    static let defaultAVDName = "HongguoManju_ARM64"
    static let defaultSystemImage = "system-images;android-35;default;arm64-v8a"
    static let defaultDeviceProfile = "medium_phone"

    static let officialWebsiteURL = URL(string: "https://yuyuedushu.com/")!
    static let officialAPKRedirectURL = URL(string: "https://ugapk.com/d32D1")!

    enum DisplayMode: String, Codable, CaseIterable, Identifiable {
        case directEmulator = "emulator"  // Direct M-chip Metal GPU output (zero encode lag, recommended!)
        case pureWindow = "pure"          // Headless kernel + lightweight scrcpy Metal window (supports always-on-top/borderless)

        var id: String { rawValue }

        var title: String {
            switch self {
            case .directEmulator: return "M 芯片 Metal 零延迟直出（极速推荐）"
            case .pureWindow: return "极简置顶小窗模式（scrcpy 轻量桥接）"
            }
        }

        var subtitle: String {
            switch self {
            case .directEmulator: return "绕过一切视频软编码压缩，由 Apple Silicon GPU 直接合成画面，最高支持 120Hz ProMotion"
            case .pureWindow: return "支持无边框、摸鱼置顶小窗；已自动降分辨率至 1080 长边以大幅减轻编码开销"
            }
        }
    }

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
        var title: String { self == .hd ? "720×1600 极速丝滑（Retina 窗口推荐）" : "1080×2400 超清高像素" }
    }

    var displayMode: DisplayMode = .directEmulator
    var orientation: OrientationMode = .portrait
    var resolution: ResolutionPreset = .hd
    var refreshRateHz: Int = 60
    var alwaysOnTop: Bool = false
    var borderlessWindow: Bool = false
    var maxFPS: Int = 60
    var videoBitrateMbps: Int = 8
    var enableAudio: Bool = true
    var cpuCores: Int = 4
    var ramMB: Int = 6144
    var gpuMode: String = "host"
    var disableGMSBloat: Bool = false
    var showFloatingHUD: Bool = true
    var autoHideMainWindowWhenRunning: Bool = true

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
        appSupportDirectory.appendingPathComponent("config.json")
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
