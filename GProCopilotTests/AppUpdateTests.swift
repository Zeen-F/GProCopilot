import XCTest
@testable import GProCopilot

private final class UpdateTestRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }

    var firstName: String? {
        lock.lock()
        defer { lock.unlock() }
        return requests.first?.value(forHTTPHeaderField: "User-Agent")
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }
}

private final class UpdateTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class UpdateTestURLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func record(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    var first: URL? {
        lock.lock()
        defer { lock.unlock() }
        return urls.first
    }
}

private func updateTestResponse(statusCode: Int = 200,
                                headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: GitHubReleaseClient.latestReleaseURL,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers)!
}

private func updateTestManifestData(
    tag: String = "v1.0.6",
    version: String = "1.0.6",
    title: String = "GPro Copilot 1.0.6",
    body: String = "修复若干问题\n提升连接稳定性",
    htmlURL: String = "https://github.com/silence1422/GProCopilot/releases/tag/v1.0.6",
    downloadURL: String = "https://github.com/silence1422/GProCopilot/releases/download/v1.0.6/GProCopilot-1.0.6.dmg",
    sha256: String? = String(repeating: "a", count: 64),
    schemaVersion: Int = 1
) -> Data {
    var object: [String: Any] = [
        "schema_version": schemaVersion,
        "tag_name": tag,
        "version": version,
        "title": title,
        "body": body,
        "html_url": htmlURL,
        "download_url": downloadURL
    ]
    if let sha256 {
        object["sha256"] = sha256
    }
    return try! JSONSerialization.data(withJSONObject: object)
}

private final class StubUpdateURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static let lock = NSLock()

    static func setHandler(_ handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    private static func currentHandler() -> ((URLRequest) throws -> (HTTPURLResponse, Data))? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.currentHandler() else {
                throw URLError(.badServerResponse)
            }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class AppUpdateTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "AppUpdateTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeLogger() throws -> AppLogger {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppLogger(directory: directory)
    }

    private func makeService(currentVersion: String = "1.0.5",
                             defaults: UserDefaults,
                             logger: AppLogger,
                             now: @escaping () -> Date = Date.init,
                             openURL: @escaping (URL) -> Void = { _ in },
                             fetch: @escaping GitHubReleaseClient.Fetcher) -> AppUpdateService {
        let client = GitHubReleaseClient(currentVersion: currentVersion, now: now, fetch: fetch)
        return AppUpdateService(currentVersion: currentVersion,
                                client: client,
                                defaults: defaults,
                                logger: logger,
                                now: now,
                                openURL: openURL)
    }

    private func assertRateLimitError(_ client: GitHubReleaseClient,
                                      resetAt: Date,
                                      file: StaticString = #filePath,
                                      line: UInt = #line) async {
        do {
            _ = try await client.fetchLatestRelease()
            XCTFail("应抛出限流错误", file: file, line: line)
        } catch let error as AppUpdateError {
            XCTAssertEqual(error, .rateLimited(resetAt: resetAt), file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    // MARK: - AppVersion

    func testVersionComparisonHandlesPrefixAndNumericSegments() throws {
        let v103 = try XCTUnwrap(AppVersion("1.0.3"))
        let v104 = try XCTUnwrap(AppVersion("v1.0.4"))
        XCTAssertLessThan(v103, v104)
        XCTAssertGreaterThan(v104, v103)

        let v109 = try XCTUnwrap(AppVersion("1.0.9"))
        let v110 = try XCTUnwrap(AppVersion("1.0.10"))
        XCTAssertLessThan(v109, v110)

        XCTAssertEqual(AppVersion("v1.0.5"), AppVersion("1.0.5"))
        XCTAssertGreaterThan(try XCTUnwrap(AppVersion("1.0.5")),
                             try XCTUnwrap(AppVersion("1.0.5-beta.1")))
    }

    func testPrereleaseRecognitionAndInvalidTagRejection() throws {
        XCTAssertTrue(try XCTUnwrap(AppVersion("1.0.6-beta.1")).isPrerelease)
        XCTAssertTrue(try XCTUnwrap(AppVersion("v1.0.6-rc.1")).isPrerelease)
        XCTAssertFalse(try XCTUnwrap(AppVersion("v1.0.6")).isPrerelease)

        for raw in ["", "v", "V", "not-a-version", "1.0.x", "1..0", "1.0.5-", "1.0.5 beta", "v1.0.5+meta"] {
            XCTAssertNil(AppVersion(raw), "应拒绝非法版本号 \(raw)")
        }
    }

    // MARK: - AppUpdatePolicy

    func testUpdatePolicyCooldownRateLimitAndIgnoredVersion() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(AppUpdatePolicy.allowsAutomaticCheck(now: now, lastCheckedAt: nil, rateLimitUntil: nil))
        XCTAssertFalse(AppUpdatePolicy.allowsAutomaticCheck(
            now: now,
            lastCheckedAt: now.addingTimeInterval(-23 * 3600),
            rateLimitUntil: nil))
        XCTAssertTrue(AppUpdatePolicy.allowsAutomaticCheck(
            now: now.addingTimeInterval(25 * 3600),
            lastCheckedAt: now,
            rateLimitUntil: nil))
        XCTAssertFalse(AppUpdatePolicy.allowsAutomaticCheck(
            now: now,
            lastCheckedAt: nil,
            rateLimitUntil: now.addingTimeInterval(60)))
        XCTAssertTrue(AppUpdatePolicy.allowsAutomaticCheck(
            now: now,
            lastCheckedAt: nil,
            rateLimitUntil: now.addingTimeInterval(-1)))

        let version = try XCTUnwrap(AppVersion("1.0.6"))
        XCTAssertTrue(AppUpdatePolicy.shouldPresent(version: version, ignoredVersion: nil, userInitiated: false))
        XCTAssertFalse(AppUpdatePolicy.shouldPresent(version: version, ignoredVersion: "v1.0.6", userInitiated: false))
        XCTAssertTrue(AppUpdatePolicy.shouldPresent(version: version, ignoredVersion: "1.0.6", userInitiated: true))
    }

    // MARK: - GitHubReleaseClient

    func testClientParsesStaticManifestAndSendsContractHeaders() async throws {
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })

        let fetched = try await client.fetchLatestRelease()
        let info = try XCTUnwrap(fetched)
        XCTAssertEqual(info.version, "1.0.6")
        XCTAssertEqual(info.tagName, "v1.0.6")
        XCTAssertEqual(info.title, "GPro Copilot 1.0.6")
        XCTAssertEqual(info.body, "修复若干问题\n提升连接稳定性")
        XCTAssertEqual(info.htmlURL.absoluteString,
                       "https://github.com/silence1422/GProCopilot/releases/tag/v1.0.6")
        XCTAssertEqual(info.downloadURL.absoluteString,
                       "https://github.com/silence1422/GProCopilot/releases/download/v1.0.6/GProCopilot-1.0.6.dmg")
        XCTAssertEqual(info.sha256, String(repeating: "a", count: 64))
        XCTAssertNil(info.publishedAt)
        XCTAssertEqual(recorder.count, 1)
        XCTAssertEqual(recorder.firstName, "GProCopilot/1.0.5")

        let request = client.makeRequest()
        XCTAssertEqual(request.url, GitHubReleaseClient.latestReleaseURL)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.timeoutInterval, 10, accuracy: 0.01)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-GitHub-Api-Version"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "GProCopilot/1.0.5")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testClientAcceptsManifestWithoutHashAndNormalizesHash() async throws {
        let noHash = updateTestManifestData(sha256: nil)
        let noHashClient = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            (noHash, updateTestResponse())
        })
        let withoutHash = try await noHashClient.fetchLatestRelease()
        XCTAssertEqual(withoutHash?.version, "1.0.6")
        XCTAssertNil(withoutHash?.sha256)

        let upperHash = updateTestManifestData(sha256: String(repeating: "AB", count: 32))
        let upperClient = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            (upperHash, updateTestResponse())
        })
        let normalized = try await upperClient.fetchLatestRelease()
        XCTAssertEqual(normalized?.sha256, String(repeating: "ab", count: 32))
    }

    func testClientRejectsInvalidManifestResponsesWithoutRetry() async throws {
        let cases: [(Int, Data)] = [
            (500, updateTestManifestData()),
            (200, Data("broken".utf8)),
            (200, updateTestManifestData(sha256: "invalid")),
            (200, updateTestManifestData(schemaVersion: 2)),
            (200, updateTestManifestData(version: "1.0.7")),
            (200, updateTestManifestData(downloadURL: "http://github.com/app.dmg")),
            (200, updateTestManifestData(htmlURL: "https://evil.example/release")),
        ]
        for (code, data) in cases {
            var requests = 0
            let client = GitHubReleaseClient(currentVersion: "1", fetch: { request in
                requests += 1
                return (data, updateTestResponse(statusCode: code))
            })
            do {
                _ = try await client.fetchLatestRelease()
                XCTFail("必须拒绝非法响应（status=\(code)）")
            } catch {
                XCTAssertEqual(requests, 1)
            }
        }

        var urls: [URL] = []
        let notFound = GitHubReleaseClient(currentVersion: "1", fetch: { request in
            urls.append(request.url!)
            return (Data(), updateTestResponse(statusCode: 404))
        })
        do {
            _ = try await notFound.fetchLatestRelease()
            XCTFail("404 应直接抛错")
        } catch let error as AppUpdateError {
            XCTAssertEqual(error, .httpStatus(404))
        }
        XCTAssertEqual(urls, [GitHubReleaseClient.latestReleaseURL])
        XCTAssertEqual(urls.count, 1)

        var requests = 0
        let networkFailure = GitHubReleaseClient(currentVersion: "1", fetch: { _ in
            requests += 1
            throw URLError(.timedOut)
        })
        do {
            _ = try await networkFailure.fetchLatestRelease()
            XCTFail("网络失败应抛错")
        } catch {
            XCTAssertEqual(requests, 1)
        }
    }

    func testClientSkipsPrereleaseManifests() async throws {
        for (tag, version) in [("v1.1.0-beta.1", "1.1.0-beta.1"),
                               ("v1.1.0-rc.1", "1.1.0-rc.1")] {
            let data = updateTestManifestData(tag: tag, version: version)
            let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
                (data, updateTestResponse())
            })
            let info = try await client.fetchLatestRelease()
            XCTAssertNil(info)
        }
    }

    func testClientRejectsInvalidTag() async throws {
        let data = updateTestManifestData(tag: "not-a-version")
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            (data, updateTestResponse())
        })
        do {
            _ = try await client.fetchLatestRelease()
            XCTFail("非法 tag 应抛错")
        } catch let error as AppUpdateError {
            XCTAssertEqual(error, .invalidVersion("not-a-version"))
        }
    }

    func testClientParsesRateLimitRetryAfterAndResetHeaders() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let data = updateTestManifestData()

        let retryClient = GitHubReleaseClient(currentVersion: "1.0.5", now: { now }, fetch: { _ in
            (data, updateTestResponse(statusCode: 403, headers: ["Retry-After": "120"]))
        })
        await assertRateLimitError(retryClient, resetAt: now.addingTimeInterval(120))

        let resetEpoch: TimeInterval = 1_700_003_600
        let resetClient = GitHubReleaseClient(currentVersion: "1.0.5", now: { now }, fetch: { _ in
            (data, updateTestResponse(statusCode: 429, headers: ["X-RateLimit-Reset": "\(Int(resetEpoch))"]))
        })
        await assertRateLimitError(resetClient, resetAt: Date(timeIntervalSince1970: resetEpoch))
    }

    func testClientUsesInjectedURLSessionWithStubProtocol() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubUpdateURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let recorder = UpdateTestRequestRecorder()
        let response = updateTestResponse()
        let data = updateTestManifestData()
        StubUpdateURLProtocol.setHandler { request in
            recorder.record(request)
            return (response, data)
        }
        addTeardownBlock { StubUpdateURLProtocol.setHandler(nil) }
        defer { StubUpdateURLProtocol.setHandler(nil) }

        let client = GitHubReleaseClient(currentVersion: "1.0.5", session: session)
        let info = try await client.fetchLatestRelease()
        XCTAssertEqual(info?.version, "1.0.6")
        XCTAssertEqual(recorder.firstName, "GProCopilot/1.0.5")
    }

    // MARK: - AppUpdateService

    func testAutoCheckPreferenceDefaultsToEnabled() throws {
        let defaults = makeDefaults()
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateAutoCheckEnabled))
        let logger = try makeLogger()
        let service = makeService(defaults: defaults, logger: logger, fetch: { _ in
            throw URLError(.badURL)
        })
        let now = Date(timeIntervalSince1970: 2_000_000)

        XCTAssertTrue(service.autoCheckEnabled, "未设置时自动检查默认开启")
        XCTAssertTrue(AppUpdatePolicy.allowsAutomaticCheck(
            now: now, lastCheckedAt: nil, rateLimitUntil: nil))
        XCTAssertFalse(AppUpdatePolicy.allowsAutomaticCheck(
            now: now, lastCheckedAt: nil, rateLimitUntil: nil, autoCheckEnabled: false))

        service.autoCheckEnabled = false
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.updateAutoCheckEnabled) as? Bool, false)
        XCTAssertFalse(service.autoCheckEnabled)
    }

    func testServiceDisabledAutoCheckSkipsNetworkRequest() async throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.updateAutoCheckEnabled)
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })

        XCTAssertFalse(service.autoCheckEnabled)
        await service.checkForUpdates(userInitiated: false)

        XCTAssertEqual(recorder.count, 0, "关闭自动检查后不得发起网络请求")
        XCTAssertEqual(service.state, .idle)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateLastCheckedAt))
    }

    func testServiceManualCheckStillWorksWhenAutoCheckDisabled() async throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKey.updateAutoCheckEnabled)
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: true)

        XCTAssertEqual(recorder.count, 1, "手动检查不受自动检查开关限制")
        guard case .available(let info) = service.state else {
            XCTFail("手动检查应发现可用更新")
            return
        }
        XCTAssertEqual(info.version, "1.0.6")
        XCTAssertFalse(service.autoCheckEnabled)

        defaults.removeObject(forKey: AppPreferenceKey.updateLastCheckedAt)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 1, "手动检查后自动检查仍保持关闭")
    }

    func testServiceAutoCheckPublishesAvailableUpdate() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, now: { now }, fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: false)
        guard case .available(let info) = service.state else {
            XCTFail("应发现可用更新")
            return
        }
        XCTAssertEqual(info.version, "1.0.6")
        XCTAssertTrue(service.hasUnignoredUpdate)
        XCTAssertEqual(recorder.count, 1)
        XCTAssertNotNil(defaults.object(forKey: AppPreferenceKey.updateLastCheckedAt) as? Date)
    }

    func testServiceAutomaticCheckRespects24HourCooldown() async throws {
        var currentDate = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, now: { currentDate }, fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 1)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 1, "24h 冷却期内自动检查应跳过")

        currentDate.addTimeInterval(25 * 3600)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 2, "冷却结束后应再次检查")
    }

    func testServiceManualCheckBypassesCooldownAndReportsUpToDate() async throws {
        let currentDate = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let sameVersion = updateTestManifestData(tag: "v1.0.5", version: "1.0.5")
        let service = makeService(defaults: defaults, logger: logger, now: { currentDate }, fetch: { request in
            recorder.record(request)
            return (sameVersion, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(service.state, .idle)
        XCTAssertEqual(recorder.count, 1)

        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(service.state, .upToDate)
        XCTAssertEqual(recorder.count, 2, "手动检查应绕过 24h 冷却")
    }

    func testServiceManualCheckFailureShowsFriendlyMessage() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let service = makeService(defaults: defaults, logger: logger, fetch: { _ in
            throw URLError(.timedOut)
        })

        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(service.state, .failed("检查更新超时，请稍后重试"))
    }

    func testServiceAutomaticFailuresStayIdle() async throws {
        for code in [URLError.Code.notConnectedToInternet, URLError.Code.timedOut] {
            let defaults = makeDefaults()
            let logger = try makeLogger()
            let service = makeService(defaults: defaults, logger: logger, fetch: { _ in
                throw URLError(code)
            })
            await service.checkForUpdates(userInitiated: false)
            XCTAssertEqual(service.state, .idle)
        }
    }

    func testServiceRateLimitBackoffIsSilentAndBlocksAutomaticRetry() async throws {
        var currentDate = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, now: { currentDate }, fetch: { request in
            recorder.record(request)
            if recorder.count == 1 {
                return (data, updateTestResponse(statusCode: 403, headers: ["Retry-After": "120"]))
            }
            return (data, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(service.state, .idle, "自动检查遇限流应静默保持 idle")
        XCTAssertEqual(recorder.count, 1)
        let stored = try XCTUnwrap(defaults.object(forKey: AppPreferenceKey.updateRateLimitUntil) as? Date)
        XCTAssertEqual(stored.timeIntervalSince1970,
                       currentDate.addingTimeInterval(120).timeIntervalSince1970,
                       accuracy: 0.1)

        currentDate.addTimeInterval(60)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 1, "限流退避期内自动检查应跳过")

        currentDate.addTimeInterval(61)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 2)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateRateLimitUntil))
    }

    func testManualCheckClearsFutureRateLimitCooldown() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        defaults.set(now.addingTimeInterval(3600), forKey: AppPreferenceKey.updateRateLimitUntil)
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(currentVersion: "1", defaults: defaults, logger: logger,
                                  now: { now }, fetch: { request in
            XCTAssertEqual(request.url?.host, "github.com")
            return (data, updateTestResponse())
        })
        await service.checkForUpdates(userInitiated: true)
        guard case .available = service.state else {
            return XCTFail("应成功发现更新")
        }
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateRateLimitUntil))
    }

    func testServiceManualRateLimitShowsFriendlyFailure() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, now: { now }, fetch: { _ in
            (data, updateTestResponse(statusCode: 403, headers: ["Retry-After": "120"]))
        })

        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(service.state, .failed("请求过于频繁，请稍后再试"))
        XCTAssertNotNil(defaults.object(forKey: AppPreferenceKey.updateRateLimitUntil) as? Date)
    }

    func testServiceRateLimitLogUsesServiceNeutralWording() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, now: { now }, fetch: { _ in
            (data, updateTestResponse(statusCode: 429, headers: ["Retry-After": "120"]))
        })
        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("UpdateLog-\(UUID()).log")
        addTeardownBlock { try? FileManager.default.removeItem(at: exportURL) }

        await service.checkForUpdates(userInitiated: false)
        try logger.exportLog(to: exportURL)
        let log = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(log.contains("更新服务触发限流"))
        XCTAssertTrue(log.contains("前暂停自动检查"))
        XCTAssertFalse(log.contains("GitHub API"))
    }

    func testServicePrereleaseManifestReportsUpToDate() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData(tag: "v1.1.0-beta.1", version: "1.1.0-beta.1")
        let service = makeService(defaults: defaults, logger: logger, fetch: { _ in
            (data, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(service.state, .idle)
        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(service.state, .upToDate)
    }

    func testServiceIgnoredVersionSuppressesAutoButManualStillShowsAvailable() async throws {
        var currentDate = Date(timeIntervalSince1970: 2_000_000)
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(defaults: defaults, logger: logger, now: { currentDate }, fetch: { _ in
            (data, updateTestResponse())
        })

        await service.checkForUpdates(userInitiated: false)
        guard case .available = service.state else {
            XCTFail("应发现新版")
            return
        }
        XCTAssertTrue(service.hasUnignoredUpdate)
        service.ignoreVersion("1.0.6")
        XCTAssertEqual(defaults.string(forKey: AppPreferenceKey.updateIgnoredVersion), "1.0.6")
        XCTAssertEqual(service.state, .idle)
        XCTAssertFalse(service.hasUnignoredUpdate)

        currentDate.addTimeInterval(25 * 3600)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(service.state, .idle, "忽略版本不应触发自动提示")
        XCTAssertFalse(service.hasUnignoredUpdate)

        await service.checkForUpdates(userInitiated: true)
        guard case .available(let info) = service.state else {
            XCTFail("手动检查仍应展示最新可用版本")
            return
        }
        XCTAssertEqual(info.version, "1.0.6")
        XCTAssertFalse(service.hasUnignoredUpdate)
    }

    func testServicePersistsAndRestoresCachedReleaseOnColdStart() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                  fetch: { _ in (data, updateTestResponse()) })

        await service.checkForUpdates(userInitiated: false)
        guard case .available(let info) = service.state else {
            XCTFail("应发现可用更新")
            return
        }
        XCTAssertNotNil(defaults.data(forKey: AppPreferenceKey.updateCachedRelease))

        let recorder = UpdateTestRequestRecorder()
        let restored = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                   fetch: { request in
            recorder.record(request)
            throw URLError(.notConnectedToInternet)
        })
        guard case .available(let restoredInfo) = restored.state else {
            XCTFail("冷启动应恢复缓存的可用更新")
            return
        }
        XCTAssertEqual(restoredInfo, info)
        XCTAssertTrue(restored.hasUnignoredUpdate)
        XCTAssertEqual(recorder.count, 0, "恢复缓存不应触发网络请求")
    }

    func testServiceDropsCachedReleaseWhenCurrentVersionCatchesUp() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                  fetch: { _ in (data, updateTestResponse()) })
        await service.checkForUpdates(userInitiated: false)
        XCTAssertNotNil(defaults.data(forKey: AppPreferenceKey.updateCachedRelease))

        let upgraded = makeService(currentVersion: "1.0.6", defaults: defaults, logger: logger,
                                   fetch: { _ in
            XCTFail("不应发起网络请求")
            throw URLError(.badURL)
        })
        XCTAssertEqual(upgraded.state, .idle)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateCachedRelease))
    }

    func testServiceDropsCachedReleaseWhenVersionIgnoredOnColdStart() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                  fetch: { _ in (data, updateTestResponse()) })
        await service.checkForUpdates(userInitiated: false)
        XCTAssertNotNil(defaults.data(forKey: AppPreferenceKey.updateCachedRelease))
        defaults.set("1.0.6", forKey: AppPreferenceKey.updateIgnoredVersion)

        let restarted = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                    fetch: { _ in
            XCTFail("忽略版本后冷启动不应恢复缓存")
            throw URLError(.badURL)
        })
        XCTAssertEqual(restarted.state, .idle)
        XCTAssertFalse(restarted.hasUnignoredUpdate)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateCachedRelease))
    }

    func testServiceClearsCachedReleaseWhenUpToDateOrNoRelease() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let availableData = updateTestManifestData()
        let sameVersionData = updateTestManifestData(tag: "v1.0.5", version: "1.0.5")
        let prereleaseData = updateTestManifestData(tag: "v1.1.0-beta.1", version: "1.1.0-beta.1")
        var fetchData = availableData
        let service = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                  fetch: { _ in (fetchData, updateTestResponse()) })
        await service.checkForUpdates(userInitiated: true)
        XCTAssertNotNil(defaults.data(forKey: AppPreferenceKey.updateCachedRelease))

        fetchData = sameVersionData
        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(service.state, .upToDate)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateCachedRelease))

        fetchData = availableData
        await service.checkForUpdates(userInitiated: true)
        XCTAssertNotNil(defaults.data(forKey: AppPreferenceKey.updateCachedRelease))
        fetchData = prereleaseData
        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(service.state, .upToDate)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateCachedRelease))
    }

    func testIgnoreClearsUnignoredUpdateAndCachedRelease() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let service = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                  fetch: { _ in (data, updateTestResponse()) })
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             updateService: service)
        await service.checkForUpdates(userInitiated: true)
        XCTAssertTrue(state.hasUnignoredUpdate)

        state.presentReleaseNotes()
        state.ignoreAvailableUpdate()
        XCTAssertFalse(state.isReleaseNotesPresented)
        XCTAssertFalse(state.hasUnignoredUpdate)
        XCTAssertEqual(state.updateState, .idle)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateCachedRelease))

        let restarted = makeService(currentVersion: "1.0.5", defaults: defaults, logger: logger,
                                    fetch: { _ in
            XCTFail("忽略版本后冷启动不应恢复缓存")
            throw URLError(.badURL)
        })
        XCTAssertEqual(restarted.state, .idle)
        XCTAssertFalse(restarted.hasUnignoredUpdate)
    }

    func testServiceDeduplicatesConcurrentChecks() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let counter = UpdateTestCounter()
        let data = updateTestManifestData()
        let response = updateTestResponse()
        let service = makeService(defaults: defaults, logger: logger, fetch: { _ in
            counter.increment()
            try await Task.sleep(for: .milliseconds(120))
            return (data, response)
        })

        let first = Task { await service.checkForUpdates(userInitiated: false) }
        let deadline = Date().addingTimeInterval(1)
        while (service.state != .checking || counter.count == 0) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(service.state, .checking)
        XCTAssertEqual(counter.count, 1)
        await service.checkForUpdates(userInitiated: true)
        XCTAssertEqual(counter.count, 1, "检查中重复调用应直接忽略")
        await first.value
        XCTAssertEqual(counter.count, 1)
    }

    // MARK: - ReleaseNotesMarkdownParser

    func testMarkdownParserHeadingsStripPrefix() {
        let markdown = """
        # 一级标题

        ## 二级标题

        ### 三级标题

        #### 四级标题
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .heading(level: 1, text: "一级标题"),
            .heading(level: 2, text: "二级标题"),
            .heading(level: 3, text: "三级标题"),
            .heading(level: 4, text: "四级标题")
        ])
    }

    func testMarkdownParserUnorderedListsAndIndentLevels() {
        let markdown = """
        * 项目一
        - 项目二
          - 子项目
            + 孙项目
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .unorderedListItem(indentLevel: 0, text: "项目一"),
            .unorderedListItem(indentLevel: 0, text: "项目二"),
            .unorderedListItem(indentLevel: 1, text: "子项目"),
            .unorderedListItem(indentLevel: 2, text: "孙项目")
        ])
    }

    func testMarkdownParserOrderedListsExtractMarkers() {
        let markdown = """
        1. 第一步
        2. 第二步
          1. 子步骤
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .orderedListItem(indentLevel: 0, marker: "1.", text: "第一步"),
            .orderedListItem(indentLevel: 0, marker: "2.", text: "第二步"),
            .orderedListItem(indentLevel: 1, marker: "1.", text: "子步骤")
        ])
    }

    func testMarkdownParserCodeBlocksAndParagraphs() {
        let markdown = """
        说明段落第一行
        说明段落第二行

        ```swift
        let value = 42
        print(value)
        ```

        结束段落
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .paragraph(text: "说明段落第一行\n说明段落第二行"),
            .codeBlock(code: "let value = 42\nprint(value)"),
            .paragraph(text: "结束段落")
        ])
    }

    func testMarkdownParserDividersAndEmptyInput() {
        XCTAssertEqual(ReleaseNotesMarkdownParser.parse("---\n\n***\n完成"), [
            .divider,
            .divider,
            .paragraph(text: "完成")
        ])
        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(""), [])
        XCTAssertEqual(ReleaseNotesMarkdownParser.parse("   \n\n\t\n"), [])
    }

    func testMarkdownParserGitHubAlertNotePreservesInlineMarkdown() {
        let markdown = """
        > [!NOTE]
        >
        > 小米显示器原生 macOS 控制工具，目前仅在 **Redmi G Pro 27U 2026** 上完成实机测试，其他型号未经过测试。
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .blockquote(
                callout: .note,
                text: "小米显示器原生 macOS 控制工具，目前仅在 **Redmi G Pro 27U 2026** 上完成实机测试，其他型号未经过测试。"
            )
        ])
    }

    func testMarkdownParserGitHubAlertKindsAndCaseInsensitiveMarker() {
        let markdown = """
        > [!TIP]
        > 提示正文

        > [!IMPORTANT]
        > 重要正文

        > [!WARNING]
        > 注意正文

        > [!CAUTION]
        > 警告正文

        > [!note]
        > 小写标记正文
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .blockquote(callout: .tip, text: "提示正文"),
            .blockquote(callout: .important, text: "重要正文"),
            .blockquote(callout: .warning, text: "注意正文"),
            .blockquote(callout: .caution, text: "警告正文"),
            .blockquote(callout: .note, text: "小写标记正文")
        ])
    }

    func testMarkdownParserBlockquotesHandlePlainMultilineAndEmptyAlert() {
        let multiline = """
        >
        > 第一行
        > 第二行
        >
        > 第三行
        >
        """
        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(multiline), [
            .blockquote(callout: nil, text: "第一行\n第二行\n\n第三行")
        ])

        let markerOnly = """
        > [!NOTE]
        >
        """
        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markerOnly), [
            .blockquote(callout: nil, text: "[!NOTE]")
        ])
    }

    func testMarkdownParserBlockquoteIsolatesAdjacentBlocks() {
        let markdown = """
        # 标题
        > 引用一
        > 引用二
        - 列表项
        普通段落
        > 引用三
        ## 标题二
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .heading(level: 1, text: "标题"),
            .blockquote(callout: nil, text: "引用一\n引用二"),
            .unorderedListItem(indentLevel: 0, text: "列表项"),
            .paragraph(text: "普通段落"),
            .blockquote(callout: nil, text: "引用三"),
            .heading(level: 2, text: "标题二")
        ])
    }

    func testMarkdownParserFencedCodeKeepsAlertSyntaxVerbatim() {
        let markdown = """
        ```markdown
        > [!NOTE]
        > 代码内引用
        ```
        """

        XCTAssertEqual(ReleaseNotesMarkdownParser.parse(markdown), [
            .codeBlock(code: "> [!NOTE]\n> 代码内引用")
        ])
    }

    func testMarkdownParserPreservesInlineTextAndParsesRichAttributes() throws {
        let inline = "支持 **粗体**、`代码` 与 [链接](https://example.com)"
        let blocks = ReleaseNotesMarkdownParser.parse("- \(inline)")
        XCTAssertEqual(blocks, [.unorderedListItem(indentLevel: 0, text: inline)])

        let attributed = ReleaseNotesMarkdownParser.inlineAttributedString(inline)
        XCTAssertEqual(String(attributed.characters), "支持 粗体、代码 与 链接")
        XCTAssertTrue(attributed.runs.contains {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        })
        XCTAssertTrue(attributed.runs.contains {
            $0.inlinePresentationIntent?.contains(.code) == true
        })
        XCTAssertTrue(attributed.runs.contains {
            $0.link == URL(string: "https://example.com")
        })
    }

    // MARK: - AppState integration

    func testManualCheckPresentsReleaseNotesWhenUpdateAvailable() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            (data, updateTestResponse())
        })
        let service = AppUpdateService(currentVersion: "1.0.5",
                                       client: client,
                                       defaults: defaults,
                                       logger: logger)
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             updateService: service)
        XCTAssertFalse(state.isReleaseNotesPresented)

        state.checkForUpdates(userInitiated: true)

        let deadline = Date().addingTimeInterval(2)
        while !state.isReleaseNotesPresented && Date() < deadline {
            await Task.yield()
        }
        guard case .available(let info) = state.updateState else {
            XCTFail("手动检查应发现可用更新")
            return
        }
        XCTAssertEqual(info.version, "1.0.6")
        XCTAssertTrue(state.isReleaseNotesPresented, "手动检查命中新版本应自动弹出 Release Notes")

        state.dismissReleaseNotes()
        XCTAssertFalse(state.isReleaseNotesPresented)
    }

    func testAutomaticCheckDoesNotPresentReleaseNotes() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let data = updateTestManifestData()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            (data, updateTestResponse())
        })
        let service = AppUpdateService(currentVersion: "1.0.5",
                                       client: client,
                                       defaults: defaults,
                                       logger: logger)
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             updateService: service)

        state.checkForUpdates(userInitiated: false)

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if case .available = state.updateState { break }
            await Task.yield()
        }
        for _ in 0..<10 { await Task.yield() }
        guard case .available = state.updateState else {
            XCTFail("自动检查应发布可用更新")
            return
        }
        XCTAssertFalse(state.isReleaseNotesPresented, "自动静默检查不得主动弹窗打扰")
    }

    func testIgnoreAndDownloadResetReleaseNotesPresentation() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let urlRecorder = UpdateTestURLRecorder()
        let data = updateTestManifestData()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            (data, updateTestResponse())
        })
        let service = AppUpdateService(currentVersion: "1.0.5",
                                       client: client,
                                       defaults: defaults,
                                       logger: logger,
                                       openURL: { urlRecorder.record($0) })
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             updateService: service)
        await service.checkForUpdates(userInitiated: true)
        guard case .available(let info) = state.updateState else {
            XCTFail("前置条件：应发现可用更新")
            return
        }

        state.presentReleaseNotes()
        XCTAssertTrue(state.isReleaseNotesPresented)
        state.openUpdateDownload()
        XCTAssertFalse(state.isReleaseNotesPresented, "前往下载后应关闭 Release Notes")
        XCTAssertEqual(urlRecorder.first?.absoluteString, info.downloadURL.absoluteString)

        state.presentReleaseNotes()
        XCTAssertTrue(state.isReleaseNotesPresented)
        state.ignoreAvailableUpdate()
        XCTAssertFalse(state.isReleaseNotesPresented, "忽略版本后应关闭 Release Notes")
        XCTAssertEqual(state.updateState, .idle)
        XCTAssertEqual(defaults.string(forKey: AppPreferenceKey.updateIgnoredVersion), "1.0.6")
    }

    func testAppStateAutoCheckBindingPersistsAndSyncsService() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let data = updateTestManifestData()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })
        let service = AppUpdateService(currentVersion: "1.0.5",
                                       client: client,
                                       defaults: defaults,
                                       logger: logger)
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             updateService: service)

        XCTAssertTrue(state.autoCheckForUpdates, "未设置时默认开启自动检查")
        XCTAssertTrue(state.autoCheckForUpdatesBinding.wrappedValue)

        state.autoCheckForUpdatesBinding.wrappedValue = false
        XCTAssertFalse(state.autoCheckForUpdates)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.updateAutoCheckEnabled) as? Bool, false)
        XCTAssertFalse(service.autoCheckEnabled)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 0)

        state.autoCheckForUpdatesBinding.wrappedValue = true
        XCTAssertTrue(state.autoCheckForUpdates)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.updateAutoCheckEnabled) as? Bool, true)
        XCTAssertTrue(service.autoCheckEnabled)
        await service.checkForUpdates(userInitiated: false)
        XCTAssertEqual(recorder.count, 1)
    }

    func testAppStateExposesUpdateStateIgnoreAndDownload() async throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let recorder = UpdateTestRequestRecorder()
        let urlRecorder = UpdateTestURLRecorder()
        let data = updateTestManifestData()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { request in
            recorder.record(request)
            return (data, updateTestResponse())
        })
        let service = AppUpdateService(currentVersion: "1.0.5",
                                       client: client,
                                       defaults: defaults,
                                       logger: logger,
                                       openURL: { urlRecorder.record($0) })
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             updateService: service)

        XCTAssertEqual(state.currentAppVersion, "1.0.5")
        XCTAssertEqual(state.updateState, .idle)
        XCTAssertFalse(state.hasUnignoredUpdate)

        state.checkForUpdates(userInitiated: false)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if case .available = state.updateState { break }
            await Task.yield()
        }
        guard case .available(let info) = state.updateState else {
            XCTFail("AppState 应发布可用更新")
            return
        }
        XCTAssertEqual(info.version, "1.0.6")
        XCTAssertTrue(state.hasUnignoredUpdate)

        state.openUpdateDownload()
        XCTAssertEqual(urlRecorder.first?.absoluteString, info.downloadURL.absoluteString)

        state.ignoreAvailableUpdate()
        XCTAssertFalse(state.hasUnignoredUpdate)
        XCTAssertEqual(state.updateState, .idle)
        XCTAssertEqual(defaults.string(forKey: AppPreferenceKey.updateIgnoredVersion), "1.0.6")
        XCTAssertEqual(recorder.count, 1)
    }
}
