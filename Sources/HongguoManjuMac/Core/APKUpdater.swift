import Darwin
import Foundation

struct OfficialAPKRelease: Equatable, Sendable {
    let downloadURL: URL
    let filename: String
    let parsedVersion: String?
}

private final class APKDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let report: @Sendable (Double, Int64, Int64) -> Void
    // URLSession delivers callbacks serially for this task.
    private var lastPercent = 0

    init(_ report: @escaping @Sendable (Double, Int64, Int64) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite total: Int64) {
        guard total > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(total)
        let percent = Int(fraction * 100)
        guard percent > lastPercent, percent < 100 else { return }
        lastPercent = percent
        report(fraction, totalBytesWritten, total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // download(for:delegate:) delivers the temporary file to its async caller.
    }
}

/// A downloaded or imported APK never replaces the last known-good copy until
/// the caller has confirmed installation with Android's package manager.
final class APKUpdater: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let mobileUA = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36"

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "APKUpdater", code: 3001, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func checkLatestOfficialRelease() async throws -> OfficialAPKRelease {
        var request = URLRequest(url: RuntimeConfig.officialAPKRedirectURL)
        request.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // Only inspect headers, even if the redirect endpoint serves the APK directly.
        let (_, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Self.failure("无法读取官网下载地址。")
        }
        let link: URL?
        if (300...399).contains(http.statusCode), let location = http.value(forHTTPHeaderField: "Location") {
            link = URL(string: location, relativeTo: http.url)?.absoluteURL
        } else {
            link = http.statusCode == 200 && http.url?.pathExtension.lowercased() == "apk" ? http.url : nil
        }
        guard let url = link, url.scheme?.lowercased() == "https", url.host != nil else {
            throw Self.failure("官网未返回有效的 HTTPS 下载地址（HTTP \(http.statusCode)）。")
        }
        let filename = url.lastPathComponent
        return OfficialAPKRelease(downloadURL: url, filename: filename, parsedVersion: Self.parseVersion(from: filename))
    }

    // Stop at the redirect so the lightweight version check doesn't download the APK.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// The caller owns the returned file and removes it if installation fails.
    func stagedDownload(
        from release: OfficialAPKRelease,
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) async throws -> URL {
        var request = URLRequest(url: release.downloadURL)
        request.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 300
        let (file, response) = try await URLSession.shared.download(for: request, delegate: APKDownloadProgress(onProgress))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme?.lowercased() == "https" else {
            throw Self.failure("下载红果 APK 失败，请稍后重试。")
        }
        let bytes = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        if http.expectedContentLength > 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil,
           bytes != http.expectedContentLength {
            throw Self.failure("下载的 APK 不完整，请重新下载。")
        }
        let staged = try Self.stage(file, moving: true)
        onProgress(1, bytes, bytes)
        return staged
    }

    func stagedImport(_ url: URL) async throws -> URL {
        guard url.isFileURL, url.pathExtension.lowercased() == "apk" else {
            throw Self.failure("请选择红果漫剧的官方 APK 文件。")
        }
        return try Self.stage(url, moving: false)
    }

    static func stage(_ source: URL, moving: Bool, directory: URL = RuntimeConfig.apkCacheDirectory) throws -> URL {
        let fm = FileManager.default
        let resolved = source.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw failure("无法读取 APK 文件。")
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".hongguo-\(UUID().uuidString).apk")
        do {
            if moving { try fm.moveItem(at: resolved, to: staged) }
            else { try fm.copyItem(at: resolved, to: staged) }
            try Task.checkCancellation()
            try verifyPackage(at: staged)
            return staged
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    /// Stage and cache are on the same volume. A failed rename leaves the old APK in place.
    static func promote(_ staged: URL, to destination: URL = RuntimeConfig.latestAPKFile) throws {
        guard staged.deletingLastPathComponent().standardizedFileURL == destination.deletingLastPathComponent().standardizedFileURL,
              staged.lastPathComponent.hasPrefix(".hongguo-"), staged.pathExtension == "apk" else {
            throw failure("APK 暂存路径无效。")
        }
        guard rename(staged.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func verifiedVersion(_ actual: String?, previous: String?, expected: String?) throws -> String {
        guard let actual, !actual.isEmpty else { throw failure("无法确认安装后的红果版本。") }
        if let expected, actual.compare(expected, options: .numeric) != .orderedSame {
            throw failure("官网标注 v\(expected)，设备实际版本为 v\(actual)。请检查安装包。")
        }
        if let previous, actual.compare(previous, options: .numeric) == .orderedAscending {
            throw failure("设备报告的版本低于原版本，请检查安装包。")
        }
        return actual
    }

    /// Ask macOS unzip for the binary manifest only. No files are extracted to disk.
    private static func verifyPackage(at url: URL) throws {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", url.path, "AndroidManifest.xml"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        var data = Data()
        let invalid = failure("无法确认这是红果漫剧 APK，请选择官网提供的完整安装包。")
        while let block = try pipe.fileHandleForReading.read(upToCount: 65_536), !block.isEmpty {
            try Task.checkCancellation()
            guard data.count + block.count <= 4 * 1024 * 1024 else { throw invalid }
            data.append(block)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, manifestPackage(data) == RuntimeConfig.androidPackageName else {
            throw invalid
        }
    }

    /// Read the root manifest's unqualified package attribute from Android binary XML.
    /// Restrict reads to declared chunk boundaries. Android verifies the APK on install.
    static func manifestPackage(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        guard bytes.count >= 8, u16(0) == 3, u16(2) == 8, u32(4) == bytes.count else { return nil }
        var offset = 8
        var strings: ((Int) -> String?)?
        while offset + 8 <= bytes.count {
            let header = u16(offset + 2), end = offset + u32(offset + 4)
            guard header >= 8, offset + header <= end, end <= bytes.count else { return nil }
            switch u16(offset) {
            case 1: // RES_STRING_POOL_TYPE
                guard header >= 28 else { return nil }
                let count = u32(offset + 8), utf8 = u32(offset + 16) & 0x100 != 0
                let indices = offset + header, base = offset + u32(offset + 20)
                guard indices + 4 * count <= base, base <= end else { return nil }
                strings = { index in
                    guard index < count else { return nil }
                    var p = base + u32(indices + 4 * index)
                    guard p + 2 <= end else { return nil }
                    // Both "package" and Android package IDs are short ASCII strings.
                    if utf8 {
                        let length = Int(bytes[p + 1])
                        guard bytes[p] < 128, length < 128, p + 2 + length <= end else { return nil }
                        p += 2
                        return String(bytes: bytes[p..<(p + length)], encoding: .utf8)
                    }
                    let length = u16(p) * 2
                    guard length <= 512, p + 2 + length <= end else { return nil }
                    p += 2
                    return String(bytes: bytes[p..<(p + length)], encoding: .utf16LittleEndian)
                }
            case 0x0102: // RES_XML_START_ELEMENT_TYPE
                let root = offset + header
                guard let strings, root + 20 <= end, strings(u32(root + 4)) == "manifest" else { return nil }
                let attributes = root + u16(root + 8), width = u16(root + 10), count = u16(root + 12)
                guard width >= 20, attributes >= root + 20, attributes + width * count <= end else { return nil }
                for i in 0..<count {
                    let p = attributes + width * i
                    if u32(p) == 0xffff_ffff, strings(u32(p + 4)) == "package", bytes[p + 15] == 3 {
                        return strings(u32(p + 16))
                    }
                }
                return nil
            default: break
            }
            offset = end
        }
        return nil
    }

    static func parseVersion(from filename: String) -> String? {
        guard let range = filename.range(of: #"_[0-9]{5}(?=_|\.apk$|$)"#, options: .regularExpression) else { return nil }
        let chars = Array(filename[range].dropFirst())
        return "\(chars[0]).\(chars[1]).\(chars[2]).\(chars[3])\(chars[4])"
    }
}
