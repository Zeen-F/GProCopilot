import AppKit

/// 标准 macOS 主菜单的纯构建器；不访问 NSApp，便于单测。
enum AppMainMenu {
    static let appName = "GPro Copilot"

    /// 主菜单中的页面导航顺序与快捷键编号一一对应（设置页由 ⌘, 承担）。
    static let navigablePages: [NativePage] = NativePage.allCases.filter { $0 != .settings }

    static func make(settingsTarget: AnyObject?, settingsAction: Selector,
                     pageTarget: AnyObject?, pageAction: Selector) -> NSMenu {
        let mainMenu = NSMenu(title: "Main")
        mainMenu.addItem(topLevelItem(title: appName,
                                      submenu: makeAppMenu(settingsTarget: settingsTarget,
                                                           settingsAction: settingsAction)))
        mainMenu.addItem(topLevelItem(title: "编辑", submenu: makeEditMenu()))
        mainMenu.addItem(topLevelItem(title: "前往",
                                      submenu: makeNavigateMenu(pageTarget: pageTarget,
                                                                pageAction: pageAction)))
        mainMenu.addItem(topLevelItem(title: "窗口", submenu: makeWindowMenu()))
        return mainMenu
    }

    private static func topLevelItem(title: String, submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private static func makeAppMenu(settingsTarget: AnyObject?,
                                    settingsAction: Selector) -> NSMenu {
        let menu = NSMenu(title: appName)
        menu.addItem(NSMenuItem(title: "关于 GPro Copilot",
                                action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                                keyEquivalent: ""))
        menu.addItem(.separator())

        let settings = NSMenuItem(title: "设置…", action: settingsAction, keyEquivalent: ",")
        settings.keyEquivalentModifierMask = [.command]
        settings.target = settingsTarget
        menu.addItem(settings)
        menu.addItem(.separator())

        let hide = NSMenuItem(title: "隐藏 GPro Copilot",
                              action: #selector(NSApplication.hide(_:)),
                              keyEquivalent: "h")
        hide.keyEquivalentModifierMask = [.command]
        menu.addItem(hide)

        let hideOthers = NSMenuItem(title: "隐藏其他",
                                    action: #selector(NSApplication.hideOtherApplications(_:)),
                                    keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(hideOthers)

        menu.addItem(NSMenuItem(title: "全部显示",
                                action: #selector(NSApplication.unhideAllApplications(_:)),
                                keyEquivalent: ""))
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 GPro Copilot",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        quit.keyEquivalentModifierMask = [.command]
        menu.addItem(quit)
        return menu
    }

    private static func makeEditMenu() -> NSMenu {
        let menu = NSMenu(title: "编辑")

        let undo = NSMenuItem(title: "撤销", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        undo.keyEquivalentModifierMask = [.command]
        menu.addItem(undo)

        let redo = NSMenuItem(title: "重做", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redo)

        menu.addItem(.separator())

        let cut = NSMenuItem(title: "剪切", action: NSSelectorFromString("cut:"), keyEquivalent: "x")
        cut.keyEquivalentModifierMask = [.command]
        menu.addItem(cut)

        let copy = NSMenuItem(title: "拷贝", action: NSSelectorFromString("copy:"), keyEquivalent: "c")
        copy.keyEquivalentModifierMask = [.command]
        menu.addItem(copy)

        let paste = NSMenuItem(title: "粘贴", action: NSSelectorFromString("paste:"), keyEquivalent: "v")
        paste.keyEquivalentModifierMask = [.command]
        menu.addItem(paste)

        let selectAll = NSMenuItem(title: "全选", action: NSSelectorFromString("selectAll:"), keyEquivalent: "a")
        selectAll.keyEquivalentModifierMask = [.command]
        menu.addItem(selectAll)

        return menu
    }

    private static func makeNavigateMenu(pageTarget: AnyObject?, pageAction: Selector) -> NSMenu {
        let menu = NSMenu(title: "前往")
        for (index, page) in navigablePages.enumerated() {
            let item = NSMenuItem(title: page.title, action: pageAction, keyEquivalent: "\(index + 1)")
            item.keyEquivalentModifierMask = [.command]
            item.target = pageTarget
            item.representedObject = page.rawValue
            menu.addItem(item)
        }
        return menu
    }

    private static func makeWindowMenu() -> NSMenu {
        let menu = NSMenu(title: "窗口")

        let close = NSMenuItem(title: "关闭",
                               action: NSSelectorFromString("performClose:"),
                               keyEquivalent: "w")
        close.keyEquivalentModifierMask = [.command]
        menu.addItem(close)

        let minimize = NSMenuItem(title: "最小化",
                                  action: NSSelectorFromString("performMiniaturize:"),
                                  keyEquivalent: "m")
        minimize.keyEquivalentModifierMask = [.command]
        menu.addItem(minimize)

        return menu
    }
}
