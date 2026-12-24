import Foundation
import os

enum LogLevel: String {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
}

/// 日志统计快照。
struct AppLoggerStats: Equatable, Sendable {
    var runId: String = ""
    var directory: String = ""
    var fileBytes: Int = 0
    var fileCount: Int = 0
    var rotationCount: Int = 0
    var memoryLineCount: Int = 0
    var droppedWrites: Int = 0
    var lastWriteError: String?

    static let empty = AppLoggerStats()
}

enum AppRuntimeEnvironment {
    static var isRunningTests: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }
}

/// 独立于 UI 的后台日志：
/// 调用线程只做格式化、脱敏与内存环形缓冲写入，随后投递到独立串行队列立即落盘。
final class AppLogger: @unchecked Sendable {
    static let shared: AppLogger = {
#if DEBUG
        if AppRuntimeEnvironment.isRunningTests {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "GProCopilot-XCTestLogs-\(ProcessInfo.processInfo.processIdentifier)",
                    isDirectory: true)
            return AppLogger(directory: directory, mirrorToOSLog: false)
        }
#endif
        return AppLogger(mirrorToOSLog: true)
    }()

    private static let maxBytes = 2 * 1024 * 1024
    private static let maxMemoryLines = 1000
    private static let maxArchives = 1
    private static let osLogSubsystem = "com.silencelee.gprocopilot"

    let directory: URL
    let runId: String

    private let mirrorToOSLog: Bool
    private let lock = NSLock()
    private let formatter: DateFormatter
    private let writerQueue: DispatchQueue
    private let writerKey = DispatchSpecificKey<Bool>()

    private var lines: [String] = []
    private var osLoggers: [String: os.Logger] = [:]
    private var handle: FileHandle?
    private var fileSize = 0
    private var rotationCount = 0
    private var droppedWrites = 0
    private var lastWriteError: String?

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/GProCopilot", isDirectory: true),
         mirrorToOSLog: Bool = false) {
        self.directory = directory
        self.mirrorToOSLog = mirrorToOSLog
        self.runId = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.formatter = dateFormatter
        let queue = DispatchQueue(label: "com.silencelee.gprocopilot.logger.writer",
                                  qos: .utility)
        self.writerQueue = queue
        queue.setSpecific(key: writerKey, value: true)
    }

    deinit {
        try? handle?.close()
    }

    func log(_ level: LogLevel, module: String, _ message: String,
             metadata: [String: String] = [:]) {
        let safeModule = LogRedactor.singleLine(module)
        let safeMessage = LogRedactor.redact(LogRedactor.singleLine(message))
        let suffix = Self.metadataSuffix(metadata)
        let payload = safeMessage + suffix

        lock.lock()
        let line = "[\(formatter.string(from: Date()))] [\(level.rawValue)] [\(safeModule)] \(payload)"
        lines.append(line)
        if lines.count > Self.maxMemoryLines {
            lines.removeFirst(lines.count - Self.maxMemoryLines)
        }
        let osLogger = mirrorToOSLog ? cachedOSLogger(for: safeModule) : nil
        lock.unlock()

        if let osLogger {
            let text = "\(payload)"
            switch level {
            case .info: osLogger.log(level: .info, "\(text)")
            case .warn: osLogger.log(level: .default, "\(text)")
            case .error: osLogger.log(level: .error, "\(text)")
            }
        }

        writerQueue.async { [self] in
            writeLine(line)
        }
    }

    /// 同步屏障，确保调用前的所有异步写入都已落盘。
    func flush() {
        guard DispatchQueue.getSpecific(key: writerKey) == nil else { return }
        writerQueue.sync {}
    }

    func stats() -> AppLoggerStats {
        var bytes = 0
        var fileCount = 0
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: []) {
            for url in urls where url.lastPathComponent.hasPrefix("runtime")
                && url.pathExtension == "log" {
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes += size
                    fileCount += 1
                }
            }
        }
        lock.lock()
        let result = AppLoggerStats(
            runId: runId,
            directory: directory.path,
            fileBytes: bytes,
            fileCount: fileCount,
            rotationCount: rotationCount,
            memoryLineCount: lines.count,
            droppedWrites: droppedWrites,
            lastWriteError: lastWriteError)
        lock.unlock()
        return result
    }

    /// 先 flush，再按时间正序合并 `runtime.1.log → runtime.log`；
    /// 磁盘不可用或为空时回退内存缓冲。返回未脱敏原文，供导出链路统一在最终出口脱敏。
    func readMergedLog() -> String {
        flush()
        let merged: String? = performOnWriterQueue { readMergedDiskLog() }
        if let merged, !merged.isEmpty {
            return merged
        }
        lock.lock()
        let memory = lines
        lock.unlock()
        let joined = memory.joined(separator: "\n")
        return joined.isEmpty ? "" : joined + "\n"
    }

    /// 兼容外部调用：合并后立即脱敏。
    func readMergedRedactedLog() -> String {
        LogRedactor.redact(readMergedLog())
    }

    func exportLog(to url: URL) throws {
        let text = readMergedRedactedLog()
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Writer queue

    private func writeLine(_ line: String) {
        let data = Self.lineData(line)
        do {
            try ensureOpen()
            if let summary = recoverySummaryLine() {
                let summaryData = Self.lineData(summary)
                try writeData(summaryData)
                lock.lock()
                droppedWrites = 0
                lastWriteError = nil
                lock.unlock()
            }
            try writeData(data)
        } catch {
            handleWriteFailure(error)
        }
    }

    private func writeData(_ data: Data) throws {
        lock.lock()
        let currentSize = fileSize
        lock.unlock()
        if currentSize + data.count > Self.maxBytes {
            try rotate()
        }
        try handle?.write(contentsOf: data)
        lock.lock()
        fileSize += data.count
        lock.unlock()
    }

    private func handleWriteFailure(_ error: Error) {
        try? handle?.close()
        handle = nil
        lock.lock()
        droppedWrites += 1
        lastWriteError = error.localizedDescription
        fileSize = 0
        lock.unlock()
    }

    private func recoverySummaryLine() -> String? {
        lock.lock()
        let dropped = droppedWrites
        let error = lastWriteError
        lock.unlock()
        guard dropped > 0 else { return nil }
        let message = "日志写入恢复：此前丢弃 \(dropped) 行，最后错误：\(error ?? "unknown")"
        let safe = LogRedactor.redact(LogRedactor.singleLine(message))
        lock.lock()
        let line = "[\(formatter.string(from: Date()))] [\(LogLevel.warn.rawValue)] [Logger] \(safe)"
        lines.append(line)
        if lines.count > Self.maxMemoryLines {
            lines.removeFirst(lines.count - Self.maxMemoryLines)
        }
        lock.unlock()
        return line
    }

    private var file: URL { directory.appendingPathComponent("runtime.log") }

    private func archiveURL(_ index: Int) -> URL {
        directory.appendingPathComponent("runtime.\(index).log")
    }

    private func ensureOpen() throws {
        guard handle == nil else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let names = ["runtime.log", "runtime.1.log"]
        for name in names {
            let url = directory.appendingPathComponent(name)
            try trimLegacyFileIfNeeded(url)
            if fm.fileExists(atPath: url.path) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        // 收口为 2 个文件后，清理旧版可能遗留的第 2/3 归档。
        for index in 2...3 {
            let legacyArchive = archiveURL(index)
            if fm.fileExists(atPath: legacyArchive.path) {
                try? fm.removeItem(at: legacyArchive)
            }
        }

        if !fm.fileExists(atPath: file.path) {
            guard fm.createFile(atPath: file.path, contents: nil,
                                attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let prefix = try reader.read(upToCount: 11) ?? Data()
        if String(decoding: prefix, as: UTF8.self).range(
            of: #"^\[\d{2}:\d{2}:\d{2}\] "#, options: .regularExpression) != nil {
            // 旧格式缺少年份与级别，保留在归档中，当前文件从统一格式重新开始。
            try rotate()
            return
        }
        let writer = try FileHandle(forWritingTo: file)
        let end = try writer.seekToEnd()
        handle = writer
        lock.lock()
        fileSize = Int(end)
        lock.unlock()
    }

    /// 升级前的日志没有体积限制，只保留尾部完整行，避免把超大文件原样归档。
    private func trimLegacyFileIfNeeded(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size > UInt64(Self.maxBytes) else { return }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        try reader.seek(toOffset: size - UInt64(Self.maxBytes))
        let tail = try reader.readToEnd() ?? Data()
        let completeLines = tail.firstIndex(of: 10)
            .map { Data(tail.suffix(from: tail.index(after: $0))) } ?? Data()
        try completeLines.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func rotate() throws {
        try handle?.close()
        handle = nil
        let fm = FileManager.default
        let archive = archiveURL(1)
        if fm.fileExists(atPath: archive.path) {
            try fm.removeItem(at: archive)
        }
        if fm.fileExists(atPath: file.path) {
            try fm.moveItem(at: file, to: archive)
        }
        lock.lock()
        rotationCount += 1
        lock.unlock()
        // 新文件走统一打开流程；此时旧 current 已被移走，不会再次触发归档。
        try ensureOpen()
    }

    private func readMergedDiskLog() -> String? {
        let names = (1...Self.maxArchives).reversed().map { "runtime.\($0).log" } + ["runtime.log"]
        var chunks: [String] = []
        var readable = false
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { continue }
            readable = true
            guard !data.isEmpty else { continue }
            let text = String(decoding: data, as: UTF8.self)
            chunks.append(text)
        }
        guard readable else { return nil }
        let joined = chunks.joined()
        return joined.isEmpty ? nil : joined
    }

    private func performOnWriterQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: writerKey) != nil {
            return body()
        }
        return writerQueue.sync(execute: body)
    }

    private func cachedOSLogger(for module: String) -> os.Logger {
        if let existing = osLoggers[module] { return existing }
        let logger = os.Logger(subsystem: Self.osLogSubsystem, category: module)
        osLoggers[module] = logger
        return logger
    }

    private static func metadataSuffix(_ metadata: [String: String]) -> String {
        guard !metadata.isEmpty else { return "" }
        let parts = metadata
            .map { key, value -> (String, String) in
                (LogRedactor.singleLine(key), LogRedactor.redact(LogRedactor.singleLine(value)))
            }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
        return parts.isEmpty ? "" : " | " + parts.joined(separator: " ")
    }

    private static func lineData(_ line: String) -> Data {
        let limit = maxBytes - 1
        let text: String
        if line.utf8.count > limit {
            text = LogRedactor.truncateUTF8(line, maxBytes: limit)
        } else {
            text = line
        }
        return Data((text + "\n").utf8)
    }
}
