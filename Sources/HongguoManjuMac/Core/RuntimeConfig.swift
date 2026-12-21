import Foundation

/// Centralized configuration for 红果漫剧 macOS 专用客户端.
/// All app identifiers, official URLs, AVD defaults, and local storage paths live here
/// so future updates or AI-assisted maintenance only need to touch one place.
struct RuntimeConfig: Codable, Equatable {
    static let appDisplayName = "红果漫剧"
    static let appBundleID = "dev.hongguomanju.mac"
    static let androidPackageName = "com.kylin.read"
    static let defaultAVDName = "HongguoManju_ARM64"
    static let defaultSystemImage = "system-images;android-34;google_apis;arm64-v8a"
    static let defaultDeviceProfile = "pixel_7"

    /// Official Hongguo Manju portal & official Android download redirect from yuyuedushu.com.
    /// No proprietary APK is ever bundled in this open-source repository.
    static let officialWebsiteURL = URL(string: "https://yuyuedushu.com/")!
    static let officialAPKRedirectURL = URL(string: "https://ugapk.com/d32D1")!

    enum DisplayMode: String, Codable, CaseIterable, Identifiable {
        case pureWindow = "pure"          // Headless ARM64 kernel + Metal scrcpy window (recommended)
        case directEmulator = "emulator"  // Direct Google Emulator GPU window (fallback)

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pureWindow: return "纯净 Mac 窗口（推荐）"
            case .directEmulator: return "原生内核直显（备选）"
            }
        }

        var subtitle: String {
            switch self {
            case .pureWindow: return "后台运行 ARM64 内核，Metal 独立无杂项窗口，支持置顶与防息屏"
            case .directEmulator: return "直接展示 Google 模拟器原生窗口，零编解码中转"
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
        case fhd = "1080x2400"
        case hd = "720x1600"

        var id: String { rawValue }

        var width: Int { self == .fhd ? 1080 : 720 }
        var height: Int { self == .fhd ? 2400 : 1600 }
        var density: Int { self == .fhd ? 420 : 320 }
        var title: String { self == .fhd ? "1080P 高清 (1080×2400)" : "720P 省电 (720×1600)" }
    }

    var displayMode: DisplayMode = .pureWindow
    var orientation: OrientationMode = .portrait
    var resolution: ResolutionPreset = .fhd
    var alwaysOnTop: Bool = false
    var borderlessWindow: Bool = false
    var maxFPS: Int = 60
    var videoBitrateMbps: Int = 16
    var enableAudio: Bool = true
    var cpuCores: Int = 4
    var ramMB: Int = 4096
    var gpuMode: String = "host" // "host" or "auto"
    var autoLaunchAppOnOpen: Bool = true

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
