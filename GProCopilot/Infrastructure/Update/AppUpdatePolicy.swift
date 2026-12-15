import Foundation

/// 检查更新策略的纯函数集合；时间由调用方注入，便于测试。
enum AppUpdatePolicy {
    static let autoCheckInterval: TimeInterval = 24 * 60 * 60

    /// 自动检查同时受开关、24h 冷却与 403 限流退避约束；手动检查不受此函数限制。
    static func allowsAutomaticCheck(now: Date,
                                     lastCheckedAt: Date?,
                                     rateLimitUntil: Date?,
                                     autoCheckEnabled: Bool = true) -> Bool {
        guard autoCheckEnabled else { return false }
        if let rateLimitUntil, now < rateLimitUntil {
            return false
        }
        if let lastCheckedAt, now < lastCheckedAt.addingTimeInterval(autoCheckInterval) {
            return false
        }
        return true
    }

    /// 被忽略的版本在自动检查时不触发更新提示；用户手动检查仍展示最新版本。
    static func shouldPresent(version: AppVersion,
                              ignoredVersion: String?,
                              userInitiated: Bool) -> Bool {
        if userInitiated { return true }
        return !isIgnored(version: version, ignoredVersion: ignoredVersion)
    }

    static func isIgnored(version: AppVersion, ignoredVersion: String?) -> Bool {
        guard let ignoredVersion,
              let ignored = AppVersion(ignoredVersion) else {
            return false
        }
        return version == ignored
    }
}
