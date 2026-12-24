import XCTest
@testable import GProCopilot

final class AppLoggerTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testSharedLoggerUsesIsolatedDirectoryUnderXCTest() {
        XCTAssertNotNil(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"])
        let directory = AppLogger.shared.directory.standardizedFileURL
        let production = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/GProCopilot", isDirectory: true)
            .standardizedFileURL
        XCTAssertNotEqual(directory, production)
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.path
        XCTAssertTrue(directory.path.hasPrefix(temporary), directory.path)
        XCTAssertTrue(directory.lastPathComponent.hasPrefix("GProCopilot-XCTestLogs-"))
    }

    func testExplicitDirectoryIsHonored() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        XCTAssertEqual(logger.directory.standardizedFileURL, dir.standardizedFileURL)
    }

    func testDefaultFileFormatMetadataAndRunId() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        XCTAssertNotNil(logger.runId.range(of: "^[0-9a-f]{8}$", options: .regularExpression))

        logger.log(.info, module: "Test", "entry 0", metadata: ["z": "last", "a": "first"])
        logger.log(.error, module: "Control", "write failed")
        logger.flush()

        let text = try String(contentsOf: dir.appendingPathComponent("runtime.log"), encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertNotNil(lines[0].range(
            of: #"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[INFO\] \[Test\] entry 0 \| a=first z=last$"#,
            options: .regularExpression))
        XCTAssertNotNil(lines[1].range(
            of: #"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[ERROR\] \[Control\] write failed$"#,
            options: .regularExpression))

        let stats = logger.stats()
        XCTAssertEqual(stats.runId, logger.runId)
        XCTAssertEqual(stats.memoryLineCount, 2)
        XCTAssertEqual(stats.fileCount, 1)
        XCTAssertGreaterThan(stats.fileBytes, 0)
    }

    func testRedactsOnWriteIncludingMetadata() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        let token = String(repeating: "a5", count: 32)
        logger.log(.warn, module: "Auth", "token=\(token) path=/Users/alice/Library",
                   metadata: ["secret": "\(token)", "host": "192.168.1.3"])
        logger.flush()
        let text = try String(contentsOf: dir.appendingPathComponent("runtime.log"), encoding: .utf8)
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("/Users/alice"))
        XCTAssertTrue(text.contains("token=<redacted>"))
        XCTAssertTrue(text.contains("/Users/<redacted>/Library"))
        XCTAssertTrue(text.contains("secret=<redacted>"))
        XCTAssertTrue(text.contains("host=192.168.1.3"))
    }

    func testMemoryRingIsBoundedAndDiskExportPreservesAllEntries() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        for i in 0..<1200 { logger.log(.info, module: "Test", "entry \(i)") }
        logger.flush()

        XCTAssertEqual(logger.stats().memoryLineCount, 1000)
        let export = dir.appendingPathComponent("export.txt")
        try logger.exportLog(to: export)
        let lines = try String(contentsOf: export, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1200)
        XCTAssertTrue(lines.first!.hasSuffix("entry 0"))
        XCTAssertTrue(lines.last!.hasSuffix("entry 1199"))
    }

    func testAsyncWriteReachesDiskWithoutBatchingDelayAndFlushWaits() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        logger.log(.info, module: "Async", "immediate")
        let file = dir.appendingPathComponent("runtime.log")
        let deadline = Date().addingTimeInterval(1)
        while !(FileManager.default.fileExists(atPath: file.path)
                && (try? String(contentsOf: file, encoding: .utf8))?.contains("immediate") == true),
              Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("immediate"),
                      "异步直写应立即落盘，不依赖 flush/攒批")
        logger.log(.info, module: "Async", "after-flush")
        logger.flush()
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("after-flush"))
    }

    func testRotationKeepsTwoFilesAndReplacesArchive() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("runtime.log")
        try Data(repeating: 65, count: 2 * 1024 * 1024 - 10).write(to: file)
        try Data("archive-one\n".utf8).write(to: dir.appendingPathComponent("runtime.1.log"))
        try Data("obsolete-two\n".utf8).write(to: dir.appendingPathComponent("runtime.2.log"))
        try Data("obsolete-three\n".utf8).write(to: dir.appendingPathComponent("runtime.3.log"))
        let logger = AppLogger(directory: dir)
        logger.log(.warn, module: "Session", "late response discarded")
        logger.flush()

        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("runtime.1.log")).count,
                       2 * 1024 * 1024 - 10)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8)
            .contains("[WARN] [Session] late response discarded"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("runtime.2.log").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("runtime.3.log").path))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("runtime") }
        XCTAssertEqual(remaining.count, 2)
    }

    func testAdoptingOversizedLegacyFilesCapsTwoFilesAndDropsExtraArchives() throws {
        let dir = try directory()
        let legacy = Data((String(repeating: "legacy-entry\n", count: 220_000) + "recent-entry\n").utf8)
        for name in ["runtime.log", "runtime.1.log", "runtime.2.log", "runtime.3.log"] {
            try legacy.write(to: dir.appendingPathComponent(name))
        }
        let logger = AppLogger(directory: dir)
        logger.log(.info, module: "App", "upgrade")
        logger.flush()
        for name in ["runtime.log", "runtime.1.log"] {
            let data = try Data(contentsOf: dir.appendingPathComponent(name))
            XCTAssertLessThanOrEqual(data.count, 2 * 1024 * 1024)
            XCTAssertNotNil(String(data: data, encoding: .utf8))
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("runtime.2.log").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("runtime.3.log").path))
        let all = try ["runtime.log", "runtime.1.log"].map {
            try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)
        }.joined()
        XCTAssertTrue(all.contains("recent-entry"))
        XCTAssertTrue(all.contains("[INFO] [App] upgrade"))
    }

    func testOldTimeOnlyLogIsArchivedBeforeNewFormatWrites() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("runtime.log")
        let legacy = "[17:52:34] 已重新连接显示器\n"
        try Data(legacy.utf8).write(to: file)
        let logger = AppLogger(directory: dir)

        logger.log(.info, module: "App", "upgraded")
        logger.flush()

        let current = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(current.contains(legacy))
        XCTAssertNotNil(current.range(of: #"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[INFO\] \[App\] upgraded\n$"#, options: .regularExpression))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("runtime.1.log"), encoding: .utf8), legacy)
    }

    func testMergedLogRawReadPreservesInputForSingleRedactionBoundary() throws {
        let dir = try directory()
        let token = String(repeating: "ef", count: 32)
        try Data("legacy token=\(token) /Users/alice/x\n".utf8)
            .write(to: dir.appendingPathComponent("runtime.log"))
        let logger = AppLogger(directory: dir)

        let raw = logger.readMergedLog()
        XCTAssertTrue(raw.contains(token), "导出原始读取不应提前脱敏")
        XCTAssertTrue(raw.contains("/Users/alice"))

        let redacted = logger.readMergedRedactedLog()
        XCTAssertFalse(redacted.contains(token))
        XCTAssertFalse(redacted.contains("/Users/alice"))
        XCTAssertTrue(redacted.contains("token=<redacted>"))
    }

    func testExportMergesDiskChronologicallyAndRedactsLegacyFiles() throws {
        let dir = try directory()
        let token = String(repeating: "ef", count: 32)
        try Data("older token=\(token) /Users/alice/x\n".utf8)
            .write(to: dir.appendingPathComponent("runtime.1.log"))
        try Data("current\n".utf8).write(to: dir.appendingPathComponent("runtime.log"))
        let logger = AppLogger(directory: dir)
        logger.log(.info, module: "App", "newest")
        logger.flush()

        let merged = logger.readMergedRedactedLog()
        let export = dir.appendingPathComponent("export.txt")
        try logger.exportLog(to: export)
        let text = try String(contentsOf: export, encoding: .utf8)
        XCTAssertEqual(merged, text)
        let ordered = ["older", "current", "newest"]
        var cursor = text.startIndex
        for marker in ordered {
            guard let range = text.range(of: marker, range: cursor..<text.endIndex) else {
                XCTFail("导出缺少或顺序错误：\(marker)\n\(text)")
                return
            }
            cursor = range.upperBound
        }
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("/Users/alice"))
        XCTAssertTrue(text.contains("token=<redacted>"))
        XCTAssertTrue(text.contains("/Users/<redacted>/x"))
    }

    func testExportFallsBackToMemoryWhenDiskFilesAreEmpty() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        logger.log(.info, module: "Memory", "only-in-memory")
        // 删除尚未刷盘的当前文件后，导出应回退到内存缓冲而不是生成空文件。
        let file = dir.appendingPathComponent("runtime.log")
        let deadline = Date().addingTimeInterval(1)
        while !FileManager.default.fileExists(atPath: file.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        logger.flush()
        try FileManager.default.removeItem(at: file)
        let export = dir.appendingPathComponent("export.txt")
        try logger.exportLog(to: export)
        XCTAssertTrue(try String(contentsOf: export, encoding: .utf8).contains("only-in-memory"))
    }

    func testUTF8LongLineTruncationKeepsValidEncodingAndFileCap() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        let longLine = "START" + String(repeating: "界", count: 800_000) + "😀END"
        logger.log(.error, module: "Long", longLine)
        logger.flush()
        let data = try Data(contentsOf: dir.appendingPathComponent("runtime.log"))
        XCTAssertLessThanOrEqual(data.count, 2 * 1024 * 1024)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.hasPrefix("["))
        XCTAssertFalse(text.contains("\u{FFFD}"))
    }

    func testDroppedWritesAreCountedAndRecoverySummaryIsEmitted() throws {
        let root = try directory()
        let blocked = root.appendingPathComponent("blocked")
        try Data("not-a-directory".utf8).write(to: blocked)
        let logger = AppLogger(directory: blocked)
        logger.log(.error, module: "Disk", "will fail")
        logger.flush()
        let failed = logger.stats()
        XCTAssertEqual(failed.droppedWrites, 1)
        XCTAssertNotNil(failed.lastWriteError)

        try FileManager.default.removeItem(at: blocked)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        logger.log(.info, module: "Disk", "recovered")
        logger.flush()
        let recovered = logger.stats()
        XCTAssertEqual(recovered.droppedWrites, 0)
        XCTAssertNil(recovered.lastWriteError)
        let text = try String(contentsOf: blocked.appendingPathComponent("runtime.log"), encoding: .utf8)
        XCTAssertTrue(text.contains("日志写入恢复"))
        XCTAssertTrue(text.contains("will fail") == false, "失败的原始行不应凭空出现")
        XCTAssertTrue(text.contains("recovered"))
    }

    func testCreatesPrivateDirectoryAndFilePermissions() throws {
        let root = try directory()
        let dir = root.appendingPathComponent("logs")
        let logger = AppLogger(directory: dir)
        logger.log(.info, module: "Perm", "hello")
        logger.flush()
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
        let fileMode = try FileManager.default.attributesOfItem(
            atPath: dir.appendingPathComponent("runtime.log").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(dirMode?.intValue, 0o700)
        XCTAssertEqual(fileMode?.intValue, 0o600)
    }

    func testConcurrentWritesPreserveWholeLines() throws {
        let dir = try directory()
        let logger = AppLogger(directory: dir)
        DispatchQueue.concurrentPerform(iterations: 100) { logger.log(.info, module: "Concurrent", "entry \($0)") }
        logger.flush()
        let lines = try String(contentsOf: dir.appendingPathComponent("runtime.log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 100)
        XCTAssertEqual(Set(lines.map { String($0.split(separator: " ").last!) }).count, 100)
    }
}
