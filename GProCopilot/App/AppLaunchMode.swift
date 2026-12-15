import AppKit
import Carbon

/// 应用本次启动的来源：登录项自启应静默驻留菜单栏，手动启动才展示主窗口。
enum AppLaunchMode: Equatable {
    case loginItem
    case manual
}

struct AppLaunchEvent: Equatable {
    let eventClass: AEEventClass?
    let eventID: AEEventID?
    let launchedAsLoginItem: Bool
}

/// 登录自启检测：优先读取 LaunchServices / LoginWindow 发来的 AppleEvent，
/// 同时接受命令行兜底标记，便于测试和排障。
enum AppLaunchModeResolver {
    static let loginItemArgument = "--gpro-launched-as-login-item"

    static func resolve(event: AppLaunchEvent?,
                        arguments: [String] = CommandLine.arguments) -> AppLaunchMode {
        if arguments.contains(loginItemArgument) {
            return .loginItem
        }
        guard let event,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEOpenApplication),
              event.launchedAsLoginItem else {
            return .manual
        }
        return .loginItem
    }

    static func current(arguments: [String] = CommandLine.arguments) -> AppLaunchMode {
        let currentEvent = NSAppleEventManager.shared().currentAppleEvent
        let propData = currentEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?
            .enumCodeValue
        let event = currentEvent.map {
            AppLaunchEvent(eventClass: $0.eventClass,
                           eventID: $0.eventID,
                           launchedAsLoginItem: propData == keyAELaunchedAsLogInItem)
        }
        return resolve(event: event, arguments: arguments)
    }
}
