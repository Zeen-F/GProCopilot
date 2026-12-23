import AppKit

/// 只读查询当前图形会话是否处于锁屏状态，供媒体键接管启动初始化与激活对账使用。
enum ScreenLockProbe {
    static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let locked = session["CGSSessionScreenIsLocked"] as? NSNumber {
            return locked.boolValue
        }
        return false
    }
}
