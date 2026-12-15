import Foundation

/// 解析后的稳定版发布信息；下载地址优先指向 `.dmg` 资产。
struct AppReleaseInfo: Equatable, Sendable {
    let version: String
    let tagName: String
    let title: String
    let body: String
    let htmlURL: URL
    let downloadURL: URL
    let publishedAt: Date?
    let sha256: String?

    init(version: String, tagName: String, title: String, body: String,
         htmlURL: URL, downloadURL: URL, publishedAt: Date?, sha256: String? = nil) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.body = body
        self.htmlURL = htmlURL
        self.downloadURL = downloadURL
        self.publishedAt = publishedAt
        self.sha256 = sha256
    }

    static func isValidSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}

enum AppUpdateError: LocalizedError, Equatable {
    case invalidResponse
    case httpStatus(Int)
    case rateLimited(resetAt: Date)
    case decodingFailed
    case invalidVersion(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "服务器响应异常"
        case .httpStatus(let code):
            return "服务器返回错误（HTTP \(code)）"
        case .rateLimited:
            return "请求过于频繁，请稍后再试"
        case .decodingFailed:
            return "更新信息格式异常"
        case .invalidVersion(let tag):
            return "无法识别版本号：\(tag)"
        }
    }
}

/// 轻量 GitHub Releases 客户端；零第三方依赖，网络调用可注入。
struct GitHubReleaseClient {
    typealias Fetcher = (URLRequest) async throws -> (Data, URLResponse)

    static let latestReleaseURL = URL(
        string: "https://github.com/silence1422/GProCopilot/releases/latest/download/latest.json")!
    static let apiReleaseURL = URL(
        string: "https://api.github.com/repos/silence1422/GProCopilot/releases/latest")!
    static let requestTimeout: TimeInterval = 10

    let currentVersion: String
    private let fetch: Fetcher
    private let now: () -> Date
    private let latestURL: URL

    init(currentVersion: String,
         latestURL: URL = Self.latestReleaseURL,
         session: URLSession = .shared,
         now: @escaping () -> Date = Date.init) {
        self.currentVersion = currentVersion
        self.latestURL = latestURL
        self.now = now
        self.fetch = { request in
            try await session.data(for: request)
        }
    }

    init(currentVersion: String,
         latestURL: URL = Self.latestReleaseURL,
         now: @escaping () -> Date = Date.init,
         fetch: @escaping Fetcher) {
        self.currentVersion = currentVersion
        self.latestURL = latestURL
        self.now = now
        self.fetch = fetch
    }

    func makeRequest() -> URLRequest { makeRequest(url: latestURL) }

    private func makeRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.setValue(url.host == "api.github.com" ? "application/vnd.github+json" : "application/json",
                         forHTTPHeaderField: "Accept")
        if url.host == "api.github.com" {
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        request.setValue("GProCopilot/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 静态清单仅在 404 时回退 API；网络异常、损坏数据与其他 HTTP 错误均直接失败。
    func fetchLatestRelease() async throws -> AppReleaseInfo? {
        let (data, response) = try await fetch(makeRequest())
        guard let http = response as? HTTPURLResponse else { throw AppUpdateError.invalidResponse }
        if latestURL == Self.apiReleaseURL {
            try validateStatus(http)
            return try decodeAPI(data)
        }
        if http.statusCode == 404 {
            let (fallbackData, fallbackResponse) = try await fetch(makeRequest(url: Self.apiReleaseURL))
            guard let fallbackHTTP = fallbackResponse as? HTTPURLResponse else {
                throw AppUpdateError.invalidResponse
            }
            try validateStatus(fallbackHTTP)
            return try decodeAPI(fallbackData)
        }
        try validateStatus(http)
        let payload: StaticReleasePayload
        do { payload = try JSONDecoder().decode(StaticReleasePayload.self, from: data) }
        catch { throw AppUpdateError.decodingFailed }
        guard payload.schema_version == 1,
              Self.isSafeReleaseURL(payload.html_url), Self.isSafeReleaseURL(payload.download_url),
              !payload.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              payload.sha256.map(AppReleaseInfo.isValidSHA256) ?? true else {
            throw AppUpdateError.decodingFailed
        }
        guard let version = AppVersion(payload.version),
              let tagVersion = AppVersion(payload.tag_name), version == tagVersion else {
            throw AppUpdateError.invalidVersion(payload.tag_name)
        }
        guard !version.isPrerelease else { return nil }
        return AppReleaseInfo(version: version.displayString, tagName: payload.tag_name,
                              title: payload.title, body: payload.body, htmlURL: payload.html_url,
                              downloadURL: payload.download_url, publishedAt: nil,
                              sha256: payload.sha256?.lowercased())
    }

    private func validateStatus(_ http: HTTPURLResponse) throws {
        guard http.statusCode == 200 else {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw makeRateLimitError(from: http)
            }
            throw AppUpdateError.httpStatus(http.statusCode)
        }
    }

    static func isSafeReleaseURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443)
            && url.path.hasPrefix("/silence1422/GProCopilot/releases/")
            && !url.pathComponents.contains("..")
    }

    private func decodeAPI(_ data: Data) throws -> AppReleaseInfo? {
        let payload: GitHubReleasePayload
        do {
            payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        } catch {
            throw AppUpdateError.decodingFailed
        }

        if payload.draft == true || payload.prerelease == true {
            return nil
        }
        guard let version = AppVersion(payload.tag_name) else {
            throw AppUpdateError.invalidVersion(payload.tag_name)
        }
        if version.isPrerelease {
            return nil
        }

        let dmgAsset = payload.assets?.first {
            $0.name.lowercased().hasSuffix(".dmg")
        }
        let downloadURL = dmgAsset?.browserDownloadURL ?? payload.html_url
        guard Self.isSafeReleaseURL(payload.html_url), Self.isSafeReleaseURL(downloadURL) else {
            throw AppUpdateError.decodingFailed
        }
        let publishedAt = payload.published_at.flatMap(Self.parseISO8601Date)
        let title = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppReleaseInfo(
            version: version.displayString,
            tagName: payload.tag_name,
            title: title.flatMap { $0.isEmpty ? nil : $0 } ?? payload.tag_name,
            body: payload.body ?? "",
            htmlURL: payload.html_url,
            downloadURL: downloadURL,
            publishedAt: publishedAt
        )
    }

    private func makeRateLimitError(from response: HTTPURLResponse) -> AppUpdateError {
        let current = now()
        var resetDates: [Date] = []

        if let resetHeader = Self.header("X-RateLimit-Reset", in: response),
           let epoch = TimeInterval(resetHeader.trimmingCharacters(in: .whitespaces)),
           epoch > 0 {
            resetDates.append(Date(timeIntervalSince1970: epoch))
        }
        if let retryHeader = Self.header("Retry-After", in: response) {
            let trimmed = retryHeader.trimmingCharacters(in: .whitespaces)
            if let seconds = TimeInterval(trimmed), seconds > 0 {
                resetDates.append(current.addingTimeInterval(seconds))
            } else if let date = Self.parseHTTPDate(trimmed) {
                resetDates.append(date)
            }
        }
        let resetAt = resetDates.max() ?? current.addingTimeInterval(60 * 60)
        return .rateLimited(resetAt: resetAt)
    }

    private static func header(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            guard let keyString = key as? String,
                  keyString.caseInsensitiveCompare(name) == .orderedSame else {
                continue
            }
            return String(describing: value)
        }
        return nil
    }

    private static func parseISO8601Date(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }
}

private struct StaticReleasePayload: Decodable {
    let schema_version: Int
    let tag_name: String
    let version: String
    let title: String
    let body: String
    let html_url: URL
    let download_url: URL
    let sha256: String?
}

private struct GitHubReleasePayload: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: URL

        private enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tag_name: String
    let name: String?
    let body: String?
    let html_url: URL
    let published_at: String?
    let prerelease: Bool?
    let draft: Bool?
    let assets: [Asset]?
}
