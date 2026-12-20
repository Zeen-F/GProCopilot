import AppKit
import CryptoKit
import Foundation

protocol AppUpdateInstalling: Sendable {
    func canInstallInPlace(for info: AppReleaseInfo) -> Bool
    func install(_ info: AppReleaseInfo, progress: @escaping @Sendable (Double) -> Void,
                 installing: @escaping @MainActor @Sendable () -> Void) async throws
}

struct AppUpdateCommandFailure: Equatable, Sendable {
    let executableName: String
    let exitCode: Int32
    let stderrTail: String

    var summary: String {
        "executable=\(executableName) exitCode=\(exitCode) stderr=\(stderrTail)"
    }
}

enum AppUpdateInstallError: LocalizedError, Equatable {
    case unavailable, checksumMismatch, bundleMismatch
    case commandFailed(AppUpdateCommandFailure)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "当前应用位置不支持原地更新，请前往 GitHub 下载"
        case .checksumMismatch: return "下载文件校验失败，请重新下载"
        case .bundleMismatch: return "更新包的应用标识或版本不匹配，已中止安装"
        case .commandFailed:
            return "无法准备更新包，请前往 GitHub 下载"
        }
    }

    var diagnosticDetail: String? {
        guard case .commandFailed(let detail) = self else { return nil }
        return detail.summary
    }
}

private final class CommandStderrCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// 只负责下载、验证和交接；替换进程不继承应用的标准 IO，也不等待主进程退出。
struct AppUpdateInstaller: AppUpdateInstalling {
    typealias Download = @Sendable (URL, URL, @escaping @Sendable (Double) -> Void) async throws -> Void
    private let bundleURL: URL
    private let bundleIdentifier: String?
    private let temporaryRoot: URL
    private let isWritable: @Sendable (URL) -> Bool
    private let download: Download
    private let run: @Sendable (String, [String]) throws -> Void
    private let launch: @Sendable ([String]) throws -> Void
    private let terminate: @MainActor @Sendable () -> Void

    init(bundleURL: URL = Bundle.main.bundleURL,
         bundleIdentifier: String? = Bundle.main.bundleIdentifier,
         temporaryRoot: URL = FileManager.default.temporaryDirectory,
         isWritable: @escaping @Sendable (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) },
         download: @escaping Download = { try await AppUpdateDownload.download($0, $1, $2) },
         run: (@Sendable (String, [String]) throws -> Void)? = nil,
         launch: @escaping @Sendable ([String]) throws -> Void = { try AppUpdateInstaller.launchReplacement($0) },
         terminate: @escaping @MainActor @Sendable () -> Void = { NSApp.terminate(nil) }) {
        self.bundleURL = bundleURL
        self.bundleIdentifier = bundleIdentifier
        self.temporaryRoot = temporaryRoot
        self.isWritable = isWritable
        self.download = download
        self.run = run ?? { try AppUpdateInstaller.runCommand($0, $1) }
        self.launch = launch
        self.terminate = terminate
    }

    func canInstallInPlace(for info: AppReleaseInfo) -> Bool {
        let path = bundleURL.resolvingSymlinksInPath().path
        // 跨卷 mv 会退化为复制；只在同卷时允许原子移入，否则交给浏览器下载。
        let fm = FileManager.default
        guard let workVolume = try? fm.attributesOfItem(atPath: temporaryRoot.resolvingSymlinksInPath().path)[.systemNumber] as? NSNumber,
              let targetVolume = try? fm.attributesOfItem(atPath: bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().path)[.systemNumber] as? NSNumber,
              workVolume == targetVolume else { return false }
        return info.sha256.map(AppReleaseInfo.isValidSHA256) == true
            && bundleURL.pathExtension.lowercased() == "app"
            && !path.contains("/Volumes/") && !path.contains("/AppTranslocation/")
            && !bundleURL.path.contains("/Volumes/") && !bundleURL.path.contains("/AppTranslocation/")
            && isWritable(bundleURL) && isWritable(bundleURL.deletingLastPathComponent())
    }

    func install(_ info: AppReleaseInfo, progress: @escaping @Sendable (Double) -> Void,
                 installing: @escaping @MainActor @Sendable () -> Void) async throws {
        guard canInstallInPlace(for: info), GitHubReleaseClient.isSafeReleaseURL(info.downloadURL) else {
            throw AppUpdateInstallError.unavailable
        }
        let fm = FileManager.default
        let work = temporaryRoot.appendingPathComponent("gpro-update-\(UUID())")
        let downloads = work.appendingPathComponent("download")
        try fm.createDirectory(at: work, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        var handedOff = false
        defer { if !handedOff { try? fm.removeItem(at: work) } }
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        let dmg = downloads.appendingPathComponent("update.dmg")
        try Task.checkCancellation()
        try await download(info.downloadURL, dmg, progress)
        try Task.checkCancellation()
        let preparation = Task.detached(priority: .userInitiated) {
            try prepare(dmg: dmg, work: work, info: info)
        }
        let staged = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: { preparation.cancel() }
        try Task.checkCancellation()
        // 从这一点起禁止取消/关闭；成功启动助手前仍由本进程负责清理。
        await installing()
        try Task.checkCancellation()
        guard canInstallInPlace(for: info) else { throw AppUpdateInstallError.unavailable }
        let backup = bundleURL.deletingLastPathComponent().appendingPathComponent(".gpro-backup-\(UUID()).app")
        try launch([String(ProcessInfo.processInfo.processIdentifier), bundleURL.path,
                    staged.path, backup.path, work.path])
        handedOff = true
        await terminate()
    }

    private func prepare(dmg: URL, work: URL, info: AppReleaseInfo) throws -> URL {
        let handle = try FileHandle(forReadingFrom: dmg)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == info.sha256?.lowercased() else { throw AppUpdateInstallError.checksumMismatch }
        try Task.checkCancellation()
        let fm = FileManager.default
        let mount = work.appendingPathComponent("mount")
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        defer { try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
        try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noverify", "-mountpoint", mount.path, dmg.path])
        try Task.checkCancellation()
        let apps = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            .filter { $0.pathExtension.lowercased() == "app" }
        guard apps.count == 1, let source = apps.first,
              try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw AppUpdateInstallError.bundleMismatch
        }
        let staged = work.appendingPathComponent("staged.app")
        try run("/usr/bin/ditto", [source.path, staged.path])
        try Task.checkCancellation()
        let plistURL = staged.appendingPathComponent("Contents/Info.plist")
        guard plistURL.resolvingSymlinksInPath().path.hasPrefix(staged.path + "/"),
              let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any],
              let identifier = bundleIdentifier, !identifier.isEmpty,
              plist["CFBundleIdentifier"] as? String == identifier,
              let rawVersion = plist["CFBundleShortVersionString"] as? String,
              let version = AppVersion(rawVersion), let expected = AppVersion(info.version), version == expected else {
            throw AppUpdateInstallError.bundleMismatch
        }
        return staged
    }

    static func runCommand(_ executable: String, _ arguments: [String]) throws {
        let executableName = URL(fileURLWithPath: executable).lastPathComponent
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            let tail = LogRedactor.tail(error.localizedDescription, maxLength: 200)
            let detail = AppUpdateCommandFailure(executableName: executableName,
                                                 exitCode: -1, stderrTail: tail)
            throw AppUpdateInstallError.commandFailed(detail)
        }
        try? stderrPipe.fileHandleForWriting.close()
        let capture = CommandStderrCapture()
        let readGroup = DispatchGroup()
        let stderrHandle = stderrPipe.fileHandleForReading
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            capture.append(stderrHandle.readDataToEndOfFile())
            readGroup.leave()
        }
        process.waitUntilExit()
        if readGroup.wait(timeout: .now() + .seconds(1)) == .timedOut {
            try? stderrHandle.close()
            _ = readGroup.wait(timeout: .now() + .milliseconds(200))
        } else {
            try? stderrHandle.close()
        }
        let status = process.terminationStatus
        guard status == 0 else {
            let tail = LogRedactor.tail(capture.text, maxLength: 200)
                .trimmingCharacters(in: .whitespaces)
            let detail = AppUpdateCommandFailure(executableName: executableName,
                                                 exitCode: status, stderrTail: tail)
            throw AppUpdateInstallError.commandFailed(detail)
        }
    }

    static func launchReplacement(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", replacementScript, "gpro-update"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    // 固定模板：所有外部路径仅通过位置参数传入，绝不插值到命令文本。
    static let replacementScript = #"""
    trap '' HUP
    count=0
    while kill -0 "$1" 2>/dev/null; do
        if [ "$count" -ge 75 ]; then
            /bin/rm -rf "$5"
            exit 1
        fi
        /bin/sleep 0.2
        count=$((count + 1))
    done
    if ! /bin/mv "$2" "$4"; then
        /bin/rm -rf "$5"
        exit 1
    fi
    if ! /bin/mv "$3" "$2"; then
        /bin/mv "$4" "$2"
        /bin/rm -rf "$5"
        exit 1
    fi
    /bin/rm -rf "$4" "$5"
    if [ "${GPRO_UPDATE_SKIP_RELAUNCH:-0}" != 1 ]; then
        /usr/bin/open "$2"
    fi
    """#
}
