import AppKit
import SwiftUI

/// 快捷键录制按钮：使用本地 `keyDown` 监听捕获组合键或单键 F1–F12，
/// 支持 `Esc` 取消，并在视图离开或应用失焦时自动清理监听器。
struct ShortcutCaptureButton: View {
    let modifier: String
    let key: String
    let onCapture: (String, String) -> String?

    @State private var isCapturing = false
    @State private var keyMonitor: Any?
    @State private var resignObserver: NSObjectProtocol?
    @State private var validationHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xxs) {
            Button {
                isCapturing ? stopCapturing() : startCapturing()
            } label: {
                Text(buttonTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .appButton()
            .help(buttonTitle)

            if let validationHint {
                Text(validationHint)
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.warning)
            }
        }
        .onChange(of: modifier) { _, _ in validationHint = nil }
        .onChange(of: key) { _, _ in validationHint = nil }
        .onDisappear { stopCapturing() }
    }

    private var buttonTitle: String {
        isCapturing ? "请按键…（Esc 取消）" : formattedShortcut
    }

    private var formattedShortcut: String {
        guard KeyCodeCatalog.isValid(modifier: modifier, key: key) else {
            return "录制快捷键…"
        }
        return modifier == "无" ? key : "\(modifier) + \(key)"
    }

    private func startCapturing() {
        stopCapturing()
        isCapturing = true
        ShortcutRecordingTracker.shared.begin()

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            stopCapturing()
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape
                stopCapturing()
                return nil
            }
            guard let keyName = KeyCodeCatalog.keyName(for: event.keyCode) else {
                validationHint = "不支持的按键"
                return nil
            }
            let modifierName = KeyCodeCatalog.modifierName(for: event.modifierFlags)
            guard KeyCodeCatalog.isValid(modifier: modifierName, key: keyName) else {
                validationHint = "普通按键需要配合修饰键"
                return nil
            }
            if let errorMessage = onCapture(modifierName, keyName) {
                validationHint = errorMessage
                return nil
            }
            stopCapturing()
            return nil
        }
    }

    private func stopCapturing() {
        if isCapturing {
            ShortcutRecordingTracker.shared.end()
        }
        isCapturing = false
        validationHint = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }
}
