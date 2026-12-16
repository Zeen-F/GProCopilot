import XCTest
@testable import GProCopilot

@MainActor
final class StaticReleaseManifestTests: XCTestCase {
    private func manifest(_ overrides: [String: Any] = [:]) throws -> Data {
        var payload: [String: Any] = [
            "schema_version": 1, "tag_name": "v1.0.6", "version": "1.0.6",
            "title": "GPro Copilot 1.0.6", "body": "## 更新\n原文",
            "html_url": "https://github.com/silence1422/GProCopilot/releases/tag/v1.0.6",
            "download_url": "https://github.com/silence1422/GProCopilot/releases/download/v1.0.6/app.dmg",
            "sha256": String(repeating: "AB", count: 32)
        ]
        payload.merge(overrides) { _, new in new }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func response(_ url: URL, _ code: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
    }

    func testStaticManifestParsesHashFromSingleRequest() async throws {
        var urls: [URL] = []
        let data = try manifest()
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { request in
            urls.append(request.url!)
            return (data, self.response(request.url!, 200))
        })
        let release = try await client.fetchLatestRelease()
        XCTAssertEqual(release?.version, "1.0.6")
        XCTAssertEqual(release?.body, "## 更新\n原文")
        XCTAssertEqual(release?.sha256, String(repeating: "ab", count: 32))
        XCTAssertEqual(release?.downloadURL.lastPathComponent, "app.dmg")
        XCTAssertEqual(urls, [GitHubReleaseClient.latestReleaseURL])
        XCTAssertEqual(client.makeRequest().cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testStaticManifestWithoutHashParsesWithNilHash() async throws {
        let data = try manifest(["sha256": NSNull()])
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { request in
            (data, self.response(request.url!, 200))
        })
        let release = try await client.fetchLatestRelease()
        XCTAssertEqual(release?.version, "1.0.6")
        XCTAssertNil(release?.sha256)
    }

    func test404ThrowsWithoutFallbackRequest() async throws {
        var urls: [URL] = []
        let client = GitHubReleaseClient(currentVersion: "1", fetch: { request in
            urls.append(request.url!)
            return (Data(), self.response(request.url!, 404))
        })
        do {
            _ = try await client.fetchLatestRelease()
            XCTFail("404 应直接抛错")
        } catch let error as AppUpdateError {
            XCTAssertEqual(error, .httpStatus(404))
        }
        XCTAssertEqual(urls, [GitHubReleaseClient.latestReleaseURL])
        XCTAssertEqual(urls.count, 1)
    }

    func testInvalidResponsesFailWithoutRetry() async throws {
        for (code, data) in [(500, try manifest()), (200, Data("broken".utf8)),
                             (200, try manifest(["sha256": "invalid"])),
                             (200, try manifest(["schema_version": 2])),
                             (200, try manifest(["version": "1.0.7"])),
                             (200, try manifest(["download_url": "http://github.com/app.dmg"])),
                             (200, try manifest(["html_url": "https://evil.example/release"]))] {
            var requests = 0
            let client = GitHubReleaseClient(currentVersion: "1", fetch: { request in
                requests += 1
                return (data, self.response(request.url!, code))
            })
            do {
                _ = try await client.fetchLatestRelease()
                XCTFail("必须拒绝非法响应")
            } catch { XCTAssertEqual(requests, 1) }
        }
    }

    func testNetworkFailureFailsWithoutRetry() async {
        var requests = 0
        let client = GitHubReleaseClient(currentVersion: "1", fetch: { _ in
            requests += 1
            throw URLError(.timedOut)
        })
        do { _ = try await client.fetchLatestRelease(); XCTFail("应失败") }
        catch { XCTAssertEqual(requests, 1) }
    }

    func testManualStaticCheckClearsFutureRateLimitCooldown() async throws {
        let suite = "StaticManifest.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Date().addingTimeInterval(3600), forKey: AppPreferenceKey.updateRateLimitUntil)
        let data = try manifest()
        let client = GitHubReleaseClient(currentVersion: "1", fetch: { request in
            XCTAssertEqual(request.url?.host, "github.com")
            return (data, self.response(request.url!, 200))
        })
        let service = AppUpdateService(currentVersion: "1", client: client, defaults: defaults)
        await service.checkForUpdates(userInitiated: true)
        guard case .available = service.state else { return XCTFail("应成功发现更新") }
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.updateRateLimitUntil))
    }
}
