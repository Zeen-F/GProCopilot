import XCTest
@testable import GProCopilot

private struct ServiceTestInstaller: AppUpdateInstalling {
    let allowed: Bool
    let operation: @Sendable (@escaping @Sendable (Double) -> Void, @escaping @MainActor @Sendable () -> Void) async throws -> Void
    func canInstallInPlace(for info: AppReleaseInfo) -> Bool { allowed }
    func install(_ info: AppReleaseInfo, progress: @escaping @Sendable (Double) -> Void,
                 installing: @escaping @MainActor @Sendable () -> Void) async throws {
        try await operation(progress, installing)
    }
}

@MainActor
final class AppUpdateInstallationServiceTests: XCTestCase {
    private let info = AppReleaseInfo(version: "1.0.6", tagName: "v1.0.6", title: "Update", body: "Notes",
        htmlURL: URL(string: "https://github.com/silence1422/GProCopilot/releases/tag/v1.0.6")!,
        downloadURL: URL(string: "https://github.com/silence1422/GProCopilot/releases/download/v1.0.6/app.dmg")!,
        publishedAt: nil, sha256: String(repeating: "a", count: 64))

    private func service(installer: any AppUpdateInstalling, open: @escaping (URL) -> Void = { _ in }) -> AppUpdateService {
        let suite = "InstallationServiceTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            XCTFail("安装期间不应检查网络")
            throw URLError(.badURL)
        })
        return AppUpdateService(currentVersion: "1.0.5", client: client, defaults: defaults,
                                openURL: open, installer: installer)
    }

    private func waitUntil(_ predicate: () -> Bool) async {
        let deadline = Date().addingTimeInterval(2)
        while !predicate() && Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate())
    }

    func testUnavailableInstallerFallsBackToBrowser() {
        var opened: [URL] = []
        let installer = ServiceTestInstaller(allowed: false) { _, _ in XCTFail("不应安装") }
        let service = service(installer: installer, open: { opened.append($0) })
        service.installUpdate(info)
        XCTAssertEqual(opened, [info.downloadURL])
        XCTAssertEqual(service.state, .idle)
        service.openReleasesPage()
        XCTAssertEqual(opened.last?.absoluteString, "https://github.com/silence1422/GProCopilot/releases")
    }

    func testCancellationRestoresAvailableAndBlocksChecksDuringDownload() async {
        let installer = ServiceTestInstaller(allowed: true) { progress, _ in
            progress(0.4)
            try await Task.sleep(for: .seconds(30))
        }
        let service = service(installer: installer)
        service.installUpdate(info)
        await waitUntil { service.state == .downloading(self.info, progress: 0.4) }
        await service.checkForUpdates(userInitiated: true)
        service.installUpdate(info)
        service.cancelInstall()
        await waitUntil { service.state == .available(self.info) }
    }

    func testInstallFailurePublishesFriendlyMessage() async {
        let installer = ServiceTestInstaller(allowed: true) { _, _ in
            throw AppUpdateInstallError.checksumMismatch
        }
        let service = service(installer: installer)
        service.installUpdate(info)
        await waitUntil { service.state == .failed("下载文件校验失败，请重新下载") }
    }

    func testInstallingBlocksChecksCancellationAndSheetDismissal() async {
        let installer = ServiceTestInstaller(allowed: true) { _, installing in
            await installing()
        }
        let service = service(installer: installer)
        let suite = "InstallationSheetTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(session: RecordingMonitorSession(), defaults: defaults, updateService: service)
        state.isReleaseNotesPresented = true
        service.installUpdate(info)
        await waitUntil { service.state == .installing(self.info) }
        await service.checkForUpdates(userInitiated: true)
        service.cancelInstall()
        state.dismissReleaseNotes()
        state.ignoreAvailableUpdate()
        XCTAssertTrue(state.isReleaseNotesPresented)
        XCTAssertEqual(service.state, .installing(info))
    }
}
