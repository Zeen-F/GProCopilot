import CryptoKit
import XCTest
@testable import GProCopilot

final class AppUpdateInstallerTests: XCTestCase {
    private let fm = FileManager.default
    private let image = Data("controlled image".utf8)

    private func directory() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("InstallerTests-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func release(hash: String? = nil) -> AppReleaseInfo {
        AppReleaseInfo(version: "1.0.6", tagName: "v1.0.6", title: "Update", body: "Notes",
                       htmlURL: URL(string: "https://github.com/silence1422/GProCopilot/releases/tag/v1.0.6")!,
                       downloadURL: URL(string: "https://github.com/silence1422/GProCopilot/releases/download/v1.0.6/app.dmg")!,
                       publishedAt: nil, sha256: hash)
    }

    private var imageHash: String { SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined() }

    func testPreflightRejectsMountedTranslocatedReadonlyAndHashlessBundles() throws {
        let root = try directory()
        for path in ["/Volumes/Image/App.app", "/private/var/AppTranslocation/ID/d/App.app", "/tmp/not-a-bundle"] {
            let installer = AppUpdateInstaller(bundleURL: URL(fileURLWithPath: path), isWritable: { _ in true })
            XCTAssertFalse(installer.canInstallInPlace(for: release(hash: imageHash)))
        }
        let app = root.appendingPathComponent("App.app")
        let writable = AppUpdateInstaller(bundleURL: app, isWritable: { _ in true })
        XCTAssertTrue(writable.canInstallInPlace(for: release(hash: imageHash)))
        XCTAssertFalse(writable.canInstallInPlace(for: release()))
        XCTAssertFalse(writable.canInstallInPlace(for: release(hash: "bad")))
        XCTAssertFalse(AppUpdateInstaller(bundleURL: app, isWritable: { $0 == app })
            .canInstallInPlace(for: release(hash: imageHash)), "父目录只读也必须拒绝")
        let readonly = root.appendingPathComponent("Readonly.app")
        try fm.createDirectory(at: readonly, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readonly.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readonly.path) }
        XCTAssertFalse(AppUpdateInstaller(bundleURL: readonly).canInstallInPlace(for: release(hash: imageHash)))
    }

    func testHashMismatchAbortsBeforeMountAndCleansWorkDirectory() async throws {
        let root = try directory()
        let installer = AppUpdateInstaller(bundleURL: root.appendingPathComponent("App.app"),
            temporaryRoot: root, isWritable: { _ in true },
            download: { _, target, progress in
                try Data("wrong image".utf8).write(to: target)
                progress(1)
            }, run: { _, _ in XCTFail("哈希失败不得挂载") },
            launch: { _ in XCTFail("不得启动替换") }, terminate: { XCTFail("不得退出") })
        do { try await installer.install(release(hash: imageHash), progress: { _ in }, installing: {})
            XCTFail("应拒绝哈希不匹配")
        } catch { XCTAssertEqual(error as? AppUpdateInstallError, .checksumMismatch) }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testBundleIdentityAndVersionMismatchAbortAndDetach() async throws {
        for (identifier, version) in [("wrong.id", "1.0.6"), ("test.app", "1.0.7")] {
            let root = try directory()
            let events = InstallerEventRecorder()
            let image = image
            let installer = AppUpdateInstaller(bundleURL: root.appendingPathComponent("App.app"),
                bundleIdentifier: "test.app", temporaryRoot: root, isWritable: { _ in true },
                download: { _, target, _ in try image.write(to: target) },
                run: { executable, args in
                    events.record(args.first ?? "")
                    if args.first == "attach" {
                        try FileManager.default.createDirectory(
                            atPath: args[args.firstIndex(of: "-mountpoint")! + 1] + "/App.app",
                            withIntermediateDirectories: true)
                    } else if executable == "/usr/bin/ditto" {
                        let contents = URL(fileURLWithPath: args[1]).appendingPathComponent("Contents")
                        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                        let plist = try PropertyListSerialization.data(fromPropertyList: [
                            "CFBundleIdentifier": identifier, "CFBundleShortVersionString": version
                        ], format: .xml, options: 0)
                        try plist.write(to: contents.appendingPathComponent("Info.plist"))
                    }
                }, launch: { _ in XCTFail("非法包不得替换") }, terminate: { XCTFail("不得退出") })
            do { try await installer.install(release(hash: imageHash), progress: { _ in }, installing: {})
                XCTFail("应拒绝包体")
            } catch { XCTAssertEqual(error as? AppUpdateInstallError, .bundleMismatch) }
            XCTAssertTrue(events.values.contains("detach"))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    func testDownloadCancellationCleansTemporaryDirectory() async throws {
        let root = try directory()
        let started = InstallerSignal()
        let installer = AppUpdateInstaller(bundleURL: root.appendingPathComponent("App.app"),
            temporaryRoot: root, isWritable: { _ in true }, download: { _, target, progress in
                try Data("partial".utf8).write(to: target)
                progress(0.2)
                started.fire()
                try await Task.sleep(for: .seconds(30))
            }, launch: { _ in XCTFail("取消后不得替换") }, terminate: {})
        let info = release(hash: imageHash)
        let task = Task { try await installer.install(info, progress: { _ in }, installing: {}) }
        let deadline = Date().addingTimeInterval(1)
        while !started.isFired && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(started.isFired, "下载应已进入等待并被取消")
        task.cancel()
        do { try await task.value; XCTFail("应取消") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testValidBundleHandsOffOnlyAfterValidationAndProtectsWorkDirectory() async throws {
        let root = try directory()
        let app = root.appendingPathComponent("App.app")
        let events = InstallerEventRecorder()
        let image = image
        let installer = AppUpdateInstaller(bundleURL: app, bundleIdentifier: "test.app",
            temporaryRoot: root, isWritable: { _ in true },
            download: { _, target, progress in
                let work = target.deletingLastPathComponent().deletingLastPathComponent()
                let mode = try FileManager.default.attributesOfItem(atPath: work.path)[.posixPermissions] as? Int
                XCTAssertEqual(mode, 0o700)
                try image.write(to: target)
                progress(1)
            }, run: { executable, args in
                if args.first == "attach" {
                    let source = URL(fileURLWithPath: args[args.firstIndex(of: "-mountpoint")! + 1])
                        .appendingPathComponent("App.app/Contents")
                    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
                    let plist = try PropertyListSerialization.data(fromPropertyList: [
                        "CFBundleIdentifier": "test.app", "CFBundleShortVersionString": "1.0.6"
                    ], format: .xml, options: 0)
                    try plist.write(to: source.appendingPathComponent("Info.plist"))
                } else if executable == "/usr/bin/ditto" {
                    try AppUpdateInstaller.runCommand(executable, args)
                } else if args.first == "detach" { events.record("detached") }
            }, launch: { args in
                XCTAssertEqual(args.count, 5)
                XCTAssertEqual(args[1], app.path)
                XCTAssertTrue(FileManager.default.fileExists(atPath: args[2] + "/Contents/Info.plist"))
                XCTAssertEqual(URL(fileURLWithPath: args[3]).deletingLastPathComponent().path, root.path)
                XCTAssertTrue(events.values.contains("detached"))
                events.record("launched")
            }, terminate: { events.record("terminated") })
        try await installer.install(release(hash: imageHash), progress: { _ in }, installing: { events.record("installing") })
        XCTAssertEqual(events.values, ["detached", "installing", "launched", "terminated"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).count, 1, "助手接管清理前保留工作目录")
    }

    func testPreflightRejectsMissingTemporaryVolume() throws {
        let root = try directory()
        let installer = AppUpdateInstaller(bundleURL: root.appendingPathComponent("App.app"),
            temporaryRoot: root.appendingPathComponent("missing-volume"), isWritable: { _ in true })
        XCTAssertFalse(installer.canInstallInPlace(for: release(hash: imageHash)))
    }

    func testRunCommandFailureCarriesRedactedStderrDetail() throws {
        let token = String(repeating: "ab", count: 32)
        let script = "printf 'token=\(token) /Users/alice/secret\\n' >&2; exit 7"
        do {
            try AppUpdateInstaller.runCommand("/bin/sh", ["-c", script])
            XCTFail("非零退出应失败")
        } catch let error as AppUpdateInstallError {
            guard case .commandFailed(let detail) = error else {
                XCTFail("应携带命令失败详情：\(error)")
                return
            }
            XCTAssertEqual(detail.executableName, "sh")
            XCTAssertEqual(detail.exitCode, 7)
            XCTAssertTrue(detail.stderrTail.contains("<redacted>"), detail.stderrTail)
            XCTAssertFalse(detail.stderrTail.contains(token), detail.stderrTail)
            XCTAssertFalse(detail.stderrTail.contains("/Users/alice"), detail.stderrTail)
            XCTAssertTrue(error.diagnosticDetail?.contains("executable=sh") == true)
            XCTAssertTrue(error.diagnosticDetail?.contains("exitCode=7") == true)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
    }

    func testRealReplacementScriptReplacesAndCleansUp() throws {
        try runReplacement(omitStaged: false)
    }

    func testRealReplacementScriptRollsBackMissingStagedBundle() throws {
        try runReplacement(omitStaged: true)
    }

    private func runReplacement(omitStaged: Bool) throws {
        let root = try directory()
        let target = root.appendingPathComponent("App ' with spaces.app")
        let work = root.appendingPathComponent("update work")
        let staged = work.appendingPathComponent("staged.app")
        let backup = root.appendingPathComponent(".backup.app")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("old bundle".utf8).write(to: target.appendingPathComponent("content"))
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        if !omitStaged {
            try fm.createDirectory(at: staged, withIntermediateDirectories: true)
            try Data("new bundle".utf8).write(to: staged.appendingPathComponent("content"))
        }
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["0.1"]
        try old.run()
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/sh")
        script.arguments = ["-c", AppUpdateInstaller.replacementScript, "gpro-update",
                            String(old.processIdentifier), target.path, staged.path, backup.path, work.path]
        script.environment = ProcessInfo.processInfo.environment.merging(["GPRO_UPDATE_SKIP_RELAUNCH": "1"]) { _, b in b }
        script.standardOutput = FileHandle.nullDevice
        script.standardError = FileHandle.nullDevice
        try script.run()
        old.waitUntilExit()
        script.waitUntilExit()
        XCTAssertEqual(script.terminationStatus, omitStaged ? 1 : 0)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("content"), encoding: .utf8),
                       omitStaged ? "old bundle" : "new bundle")
        XCTAssertFalse(fm.fileExists(atPath: backup.path))
        XCTAssertFalse(fm.fileExists(atPath: work.path))
    }
}

private final class InstallerSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() { lock.lock(); fired = true; lock.unlock() }
    var isFired: Bool { lock.lock(); defer { lock.unlock() }; return fired }
}

private final class InstallerEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func record(_ value: String) { lock.lock(); defer { lock.unlock() }; events.append(value) }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return events }
}
