import AppKit
import Combine
import Foundation

enum AppUpdateState: Equatable {
    case idle
    case checking
    case upToDate
    case available(AppReleaseInfo)
    case downloading(AppReleaseInfo, progress: Double)
    case installing(AppReleaseInfo)
    case failed(String)

    var releaseInfo: AppReleaseInfo? {
        switch self {
        case .available(let info), .downloading(let info, _), .installing(let info): return info
        default: return nil
        }
    }

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }
}

/// 应用更新检查服务：自动检查静默失败，手动检查提供内联反馈。
@MainActor
final class AppUpdateService: ObservableObject {
    @Published private(set) var state: AppUpdateState = .idle
    @Published private(set) var ignoredVersion: String?

    let currentVersion: String
    private let client: GitHubReleaseClient
    private let defaults: UserDefaults
    private let logger: AppLogger
    private let now: () -> Date
    private let openURL: (URL) -> Void
    private let installer: any AppUpdateInstalling
    private var installTask: Task<Void, Never>?
    private var installID: UUID?

    /// 持久化的自动检查开关；未设置时默认开启。
    var autoCheckEnabled: Bool {
        get {
            defaults.object(forKey: AppPreferenceKey.updateAutoCheckEnabled) as? Bool ?? true
        }
        set {
            defaults.set(newValue, forKey: AppPreferenceKey.updateAutoCheckEnabled)
        }
    }

    nonisolated static var bundledVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    init(currentVersion: String = AppUpdateService.bundledVersion,
         client: GitHubReleaseClient? = nil,
         defaults: UserDefaults = .standard,
         logger: AppLogger = .shared,
         now: @escaping () -> Date = Date.init,
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         installer: any AppUpdateInstalling = AppUpdateInstaller()) {
        self.currentVersion = currentVersion
        self.client = client ?? GitHubReleaseClient(currentVersion: currentVersion, now: now)
        self.defaults = defaults
        self.logger = logger
        self.now = now
        self.openURL = openURL
        self.installer = installer
        self.ignoredVersion = defaults.string(forKey: AppPreferenceKey.updateIgnoredVersion)
        self.restoreCachedReleaseIfNeeded()
    }

    var hasUnignoredUpdate: Bool {
        guard case .available(let info) = state,
              let version = AppVersion(info.version) else {
            return false
        }
        return AppUpdatePolicy.shouldPresent(version: version,
                                             ignoredVersion: ignoredVersion,
                                             userInitiated: false)
    }

    func checkForUpdates(userInitiated: Bool) async {
        guard !state.isBusy else { return }
        let checkTime = now()
        if !userInitiated {
            let allowed = AppUpdatePolicy.allowsAutomaticCheck(
                now: checkTime,
                lastCheckedAt: storedDate(forKey: AppPreferenceKey.updateLastCheckedAt),
                rateLimitUntil: storedDate(forKey: AppPreferenceKey.updateRateLimitUntil),
                autoCheckEnabled: autoCheckEnabled)
            guard allowed else { return }
        }

        state = .checking
        do {
            let release = try await client.fetchLatestRelease()
            defaults.set(checkTime, forKey: AppPreferenceKey.updateLastCheckedAt)
            defaults.removeObject(forKey: AppPreferenceKey.updateRateLimitUntil)

            guard let release else {
                state = userInitiated ? .upToDate : .idle
                clearCachedRelease()
                return
            }
            guard let current = AppVersion(currentVersion),
                  let latest = AppVersion(release.version) else {
                logger.log(.warn, module: "Update",
                           "版本号解析失败：当前 \(currentVersion)，远端 \(release.version)")
                state = userInitiated ? .failed("更新版本号格式异常") : .idle
                return
            }

            if latest > current {
                if AppUpdatePolicy.shouldPresent(version: latest,
                                                 ignoredVersion: ignoredVersion,
                                                 userInitiated: userInitiated) {
                    state = .available(release)
                    storeCachedRelease(release)
                    logger.log(.info, module: "Update", "发现新版本 \(latest.displayString)")
                } else {
                    state = .idle
                    clearCachedReleaseIfMatches(latest.displayString)
                    logger.log(.info, module: "Update", "发现已忽略版本 \(latest.displayString)，不提示")
                }
            } else {
                state = userInitiated ? .upToDate : .idle
                clearCachedRelease()
            }
        } catch {
            if case AppUpdateError.rateLimited(let resetAt) = error {
                defaults.set(resetAt, forKey: AppPreferenceKey.updateRateLimitUntil)
                logger.log(.warn, module: "Update",
                           "更新服务触发限流，\(Self.logDate(resetAt)) 前暂停自动检查")
            } else {
                logger.log(.warn, module: "Update",
                           "检查更新失败：\(Self.logMessage(for: error))")
            }
            state = userInitiated ? .failed(Self.friendlyMessage(for: error)) : .idle
        }
    }

    func canInstallInPlace(_ info: AppReleaseInfo) -> Bool {
        installer.canInstallInPlace(for: info)
    }

    func installUpdate(_ info: AppReleaseInfo) {
        guard !state.isBusy, installTask == nil else { return }
        guard canInstallInPlace(info) else { openReleasePage(info); return }
        let id = UUID()
        installID = id
        state = .downloading(info, progress: 0)
        installTask = Task { [weak self, installer] in
            do {
                try await installer.install(info, progress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.installID == id,
                              case .downloading(_, let previous) = self.state,
                              progress.isFinite else { return }
                        self.state = .downloading(info, progress: max(previous, min(1, max(0, progress))))
                    }
                }, installing: { [weak self] in
                    guard let self, self.installID == id else { return }
                    self.state = .installing(info)
                })
            } catch {
                guard let self, self.installID == id else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    self.state = .available(info)
                } else {
                    let detail = (error as? AppUpdateInstallError)?.diagnosticDetail
                        .map { " \($0)" } ?? ""
                    self.logger.log(.warn, module: "Update",
                                    "安装更新失败：\(error.localizedDescription)\(detail)")
                    self.state = .failed((error as? AppUpdateInstallError)?.errorDescription
                                        ?? "更新下载或安装失败，请前往 GitHub 下载")
                }
            }
            guard let self, self.installID == id else { return }
            self.installTask = nil
            self.installID = nil
        }
    }

    func cancelInstall() {
        guard case .downloading = state else { return }
        installTask?.cancel()
    }

    func openReleasesPage() {
        openURL(URL(string: "https://github.com/silence1422/GProCopilot/releases")!)
    }

    func ignoreVersion(_ version: String) {
        guard !state.isBusy else { return }
        let normalized = AppVersion(version)?.displayString ?? version
        ignoredVersion = normalized
        defaults.set(normalized, forKey: AppPreferenceKey.updateIgnoredVersion)
        clearCachedReleaseIfMatches(version)
        logger.log(.info, module: "Update", "已忽略版本 \(normalized)")
        if case .available(let info) = state,
           AppVersion(info.version) == AppVersion(normalized) {
            state = .idle
        }
    }

    func openReleasePage(_ info: AppReleaseInfo) {
        logger.log(.info, module: "Update", "打开更新下载：\(info.downloadURL.absoluteString)")
        openURL(info.downloadURL)
    }

    private func restoreCachedReleaseIfNeeded() {
        let key = AppPreferenceKey.updateCachedRelease
        guard defaults.object(forKey: key) != nil else { return }
        guard let data = defaults.data(forKey: key),
              let cached = try? JSONDecoder().decode(AppReleaseInfo.self, from: data),
              let cachedVersion = AppVersion(cached.version),
              let current = AppVersion(currentVersion),
              cachedVersion > current,
              AppUpdatePolicy.shouldPresent(version: cachedVersion,
                                            ignoredVersion: ignoredVersion,
                                            userInitiated: false) else {
            clearCachedRelease()
            return
        }
        state = .available(cached)
    }

    private func storeCachedRelease(_ release: AppReleaseInfo) {
        guard let data = try? JSONEncoder().encode(release) else { return }
        defaults.set(data, forKey: AppPreferenceKey.updateCachedRelease)
    }

    private func clearCachedRelease() {
        defaults.removeObject(forKey: AppPreferenceKey.updateCachedRelease)
    }

    private func clearCachedReleaseIfMatches(_ version: String) {
        guard let data = defaults.data(forKey: AppPreferenceKey.updateCachedRelease),
              let cached = try? JSONDecoder().decode(AppReleaseInfo.self, from: data),
              AppVersion(cached.version) == AppVersion(version) else {
            return
        }
        clearCachedRelease()
    }

    private func storedDate(forKey key: String) -> Date? {
        if let date = defaults.object(forKey: key) as? Date {
            return date
        }
        if let interval = defaults.object(forKey: key) as? Double, interval > 0 {
            return Date(timeIntervalSince1970: interval)
        }
        return nil
    }

    private static func friendlyMessage(for error: Error) -> String {
        if let updateError = error as? AppUpdateError {
            switch updateError {
            case .rateLimited:
                return "请求过于频繁，请稍后再试"
            case .invalidVersion:
                return "更新版本号格式异常"
            case .decodingFailed, .invalidResponse:
                return "更新信息格式异常，请稍后重试"
            case .httpStatus(let code):
                return "检查更新失败（HTTP \(code)）"
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "检查更新超时，请稍后重试"
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
                 .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                return "无法连接网络，请稍后重试"
            default:
                return "检查更新失败，请稍后重试"
            }
        }
        return "检查更新失败，请稍后重试"
    }

    private static func logMessage(for error: Error) -> String {
        if let updateError = error as? AppUpdateError {
            switch updateError {
            case .rateLimited(let resetAt):
                return "限流至 \(logDate(resetAt))"
            case .httpStatus(let code):
                return "HTTP \(code)"
            case .invalidResponse:
                return "invalid response"
            case .decodingFailed:
                return "decoding failed"
            case .invalidVersion(let tag):
                return "invalid version \(tag)"
            }
        }
        if let urlError = error as? URLError {
            return "URLError \(urlError.code.rawValue)"
        }
        return error.localizedDescription
    }

    private static func logDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }
}
