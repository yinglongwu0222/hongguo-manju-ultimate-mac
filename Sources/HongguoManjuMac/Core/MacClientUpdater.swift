import Foundation

struct MacClientRelease: Equatable, Sendable {
    let version: String
    let releaseURL: URL
}

enum MacClientUpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(latestVersion: String)
    case updateAvailable(MacClientRelease)
    case failed(String)
}

/// Lightweight, zero-dependency GitHub Release version checker for the Mac client.
/// Uses an HTTP `HEAD` redirect check against `/releases/latest` so it never hits
/// GitHub API unauthenticated rate limits and downloads zero response body.
final class MacClientUpdater: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let expectedHost = "github.com"
    private static let expectedTagPrefix = "/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/"

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "MacClientUpdater", code: 4001, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func checkLatestRelease() async throws -> MacClientRelease {
        let head = try await performReleaseRequest(method: "HEAD")
        if let release = Self.extractRelease(from: head) {
            return release
        }
        // Some proxies reject HTTP HEAD with 405/403; retry once with non-redirected GET (zero body on 302).
        if head.statusCode == 405 || head.statusCode == 403 {
            let get = try await performReleaseRequest(method: "GET")
            if let release = Self.extractRelease(from: get) {
                return release
            }
            throw Self.failure("未检测到有效的 Mac 客户端发布版本（HTTP \(get.statusCode)）。")
        }
        throw Self.failure("未检测到有效的 Mac 客户端发布版本（HTTP \(head.statusCode)）。")
    }

    private func performReleaseRequest(method: String) async throws -> HTTPURLResponse {
        var request = URLRequest(url: RuntimeConfig.githubLatestReleaseURL)
        request.httpMethod = method
        request.setValue("HongguoManjuMac", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Self.failure("无法读取 GitHub 发布页响应。")
        }
        return http
    }

    // Stop at the first redirect so we read the canonical `/releases/tag/vX.Y.Z`
    // Location header without fetching the full HTML page.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func extractRelease(from response: HTTPURLResponse) -> MacClientRelease? {
        let candidate: URL?
        if (300...399).contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location") {
            candidate = URL(string: location, relativeTo: response.url)?.absoluteURL
        } else if response.statusCode == 200 {
            candidate = response.url
        } else {
            candidate = nil
        }
        guard let candidate else { return nil }
        return parseRelease(from: candidate)
    }

    static func parseRelease(from url: URL) -> MacClientRelease? {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == expectedHost,
              url.path.hasPrefix(expectedTagPrefix) else {
            return nil
        }
        let rawTag = String(url.path.dropFirst(expectedTagPrefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rawTag.isEmpty, !rawTag.contains("/") else { return nil }
        let normalized = rawTag.hasPrefix("v") || rawTag.hasPrefix("V")
            ? String(rawTag.dropFirst())
            : rawTag
        guard parseVersionComponents(normalized) != nil else { return nil }
        guard let canonicalURL = URL(string: "https://\(expectedHost)\(expectedTagPrefix)\(rawTag)") else {
            return nil
        }
        return MacClientRelease(version: normalized, releaseURL: canonicalURL)
    }

    static func parseVersionComponents(_ version: String) -> [Int]? {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let val = Int(part) else {
                return nil
            }
            nums.append(val)
        }
        return nums
    }

    static func isNewer(latest: String, current: String) -> Bool {
        guard let latestParts = parseVersionComponents(latest),
              let currentParts = parseVersionComponents(current) else {
            return false
        }
        let count = max(latestParts.count, currentParts.count)
        for i in 0..<count {
            let l = i < latestParts.count ? latestParts[i] : 0
            let c = i < currentParts.count ? currentParts[i] : 0
            if l != c { return l > c }
        }
        return false
    }
}
