import Foundation

struct OfficialAPKRelease: Equatable, Sendable {
    let downloadURL: URL
    let filename: String
    let parsedVersion: String?
}

/// Checks and downloads the unmodified official 红果漫剧 APK directly from yuyuedushu.com's official channel.
final class APKUpdater: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let mobileUA = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36"

    /// Resolves the 302 redirect on https://ugapk.com/d32D1 without downloading the full 150MB payload.
    func checkLatestOfficialRelease() async throws -> OfficialAPKRelease {
        var req = URLRequest(url: RuntimeConfig.officialAPKRedirectURL)
        req.httpMethod = "GET"
        req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "APKUpdater", code: 3001, userInfo: [NSLocalizedDescriptionKey: "无法读取官网下载跳转响应。"])
        }

        let finalURL: URL
        if (300...399).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"),
           let resolved = URL(string: location) {
            finalURL = resolved
        } else if let url = http.url, url.pathExtension.lowercased() == "apk" {
            finalURL = url
        } else {
            throw NSError(domain: "APKUpdater", code: 3002, userInfo: [NSLocalizedDescriptionKey: "官网链接未返回有效 APK 地址（HTTP \(http.statusCode)）。"])
        }

        let filename = finalURL.lastPathComponent
        let parsedVersion = Self.parseVersion(from: filename)
        return OfficialAPKRelease(downloadURL: finalURL, filename: filename, parsedVersion: parsedVersion)
    }

    /// Downloads the official APK to local Application Support cache with streaming progress updates.
    func downloadAPK(
        from release: OfficialAPKRelease,
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: RuntimeConfig.apkCacheDirectory, withIntermediateDirectories: true)

        var req = URLRequest(url: release.downloadURL)
        req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 300

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "APKUpdater", code: 3003, userInfo: [NSLocalizedDescriptionKey: "下载官方 APK 失败。"])
        }

        let totalBytes = max(response.expectedContentLength, 1)
        let tempURL = RuntimeConfig.apkCacheDirectory.appendingPathComponent("kylin_read_downloading.apk")
        if fm.fileExists(atPath: tempURL.path) {
            try? fm.removeItem(at: tempURL)
        }
        fm.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(262_144)
        var received: Int64 = 0
        var lastReport = Date.distantPast

        for try await byte in asyncBytes {
            buffer.append(byte)
            received += 1
            if buffer.count >= 262_144 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                let now = Date()
                if now.timeIntervalSince(lastReport) >= 0.15 {
                    lastReport = now
                    let fraction = min(Double(received) / Double(totalBytes), 1.0)
                    onProgress(fraction, received, totalBytes)
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        try handle.close()

        let dest = RuntimeConfig.latestAPKFile
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }
        try fm.moveItem(at: tempURL, to: dest)
        onProgress(1.0, received, received)
        return dest
    }

    // Intercept HTTP 302 so we inspect the Location header without downloading 150MB during version check.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    /// Parses version hints like `v23523_74932` -> `7.4.9.32` from ByteDance official APK filenames.
    static func parseVersion(from filename: String) -> String? {
        guard let range = filename.range(of: #"_(\d{5})_"#, options: .regularExpression) else {
            return nil
        }
        let code = filename[range].trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        guard code.count == 5 else { return code }
        let chars = Array(code)
        return "\(chars[0]).\(chars[1]).\(chars[2]).\(chars[3])\(chars[4])"
    }
}
