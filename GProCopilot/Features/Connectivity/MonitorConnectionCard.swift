import SwiftUI

/// 显示器发现、配对与连接恢复入口。
struct MonitorConnectionCard: View {
    @EnvironmentObject private var state: AppState
    @State private var confirmation: ConfirmationAction?
    var showsDeviceInformation: Bool = false

    private enum ConfirmationAction: String, Identifiable {
        case forget
        case uninstallAgent

        var id: String { rawValue }

        var title: String {
            switch self {
            case .forget: return "忘记已保存的显示器？"
            case .uninstallAgent: return "卸载显示器端 Agent？"
            }
        }

        var message: String {
            switch self {
            case .forget:
                return "这会删除本机保存的连接记录与配对凭据，之后可重新配置或切换其他显示器"
            case .uninstallAgent:
                return "需要通过无线 ADB 连接到显示器。卸载会清除显示器端的 Agent 应用与配对文件，并删除本机保存的配对凭据；之后需重新配对才能恢复控制。"
            }
        }
    }

    var body: some View {
        SettingsSurface {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: showsDeviceInformation ? "显示器与连接" : "显示器连接", systemImage: "display") {
                    StatusPill(text: statusText, level: statusLevel)
                }

                if let error = state.monitorSetupError {
                    StatusBanner(title: "连接提示", message: error, level: .warning,
                                 secondaryActionTitle: "导出日志",
                                 secondaryAction: { state.exportLogReport() })
                }

                upgradeStatus

                if let monitor = state.localCable {
                    cableInformation(monitor)
                } else {
                    content
                    if showsDeviceInformation {
                        CardDivider()
                        deviceInformation
                        uninstallStatus
                    }
                }
            }
        }
        .confirmationDialog(
            confirmation?.title ?? "",
            isPresented: Binding(get: { confirmation != nil },
                                 set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible,
            presenting: confirmation
        ) { action in
            switch action {
            case .forget:
                Button("忘记并允许配置其他显示器", role: .destructive) {
                    state.forgetSavedMonitor()
                }
            case .uninstallAgent:
                Button("卸载并清理", role: .destructive) {
                    state.uninstallAgent()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
    }

    @ViewBuilder
    private var upgradeStatus: some View {
        switch state.agentUpgradeState {
        case .upgrading:
            HStack(spacing: AppSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("正在自动更新显示器端服务…")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
            }
        case .failed(let message):
            StatusBanner(
                title: "显示器端服务自动更新失败",
                message: message,
                level: .warning,
                actionTitle: "重试升级",
                action: { state.retryAgentUpgrade() }
            )
        case .idle, .succeeded:
            EmptyView()
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .upgrading = state.agentUpgradeState {
            if state.isConnected {
                connectedState
            } else {
                idleState
            }
        } else if state.isMonitorSetupInProgress {
            HStack(spacing: AppSpacing.sm) {
                ProgressView().controlSize(.small)
                Text(state.monitorSetupMessage ?? "正在配置显示器…")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
            }
        } else if state.isDiscoveringMonitor {
            HStack(spacing: AppSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("正在搜索局域网中的显示器…")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
            }
        } else if !state.monitorCandidates.isEmpty {
            candidateList
        } else if state.isConnected {
            connectedState
        } else {
            idleState
        }
    }

    private var candidateList: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            Text("发现以下显示器，请选择要配置的设备：")
                .font(AppTypography.helper)
                .foregroundStyle(AppColors.secondaryText)

            ForEach(state.monitorCandidates) { candidate in
                SettingsRow(title: candidate.displayName,
                            subtitle: candidate.serial.flatMap { $0.isEmpty ? nil : "序列号 \($0)" },
                            systemImage: "display") {
                    Button("使用此显示器") {
                        state.setupMonitor(candidate)
                    }
                    .appButton(prominent: true)
                    .fixedSize()
                }
            }

            HStack(spacing: AppSpacing.xs) {
                if showsDeviceInformation, state.savedMonitor != nil {
                    Button("重新连接") { state.restoreSavedMonitor() }
                        .appButton()
                        .disabled(isAgentUpgradeInProgress)
                }
                Button("重新搜索") { state.discoverMonitors() }
                    .appButton()
                    .disabled(isAgentUpgradeInProgress)
                if state.savedMonitor != nil {
                    Button("忘记已保存的显示器") { confirmation = .forget }
                        .appButton()
                        .disabled(isAgentUpgradeInProgress)
                }
            }
        }
    }

    private var connectedState: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            if let saved = state.savedMonitor {
                Text("已连接：\(state.displayName) · \(saved.host)")
                    .font(AppTypography.controlValue)
                    .foregroundStyle(AppColors.secondaryText)
                HStack(spacing: AppSpacing.xs) {
                    if showsDeviceInformation {
                        Button("重新连接") { state.restoreSavedMonitor() }
                            .appButton()
                            .disabled(isAgentUpgradeInProgress)
                        Button("重新搜索") { state.discoverMonitors() }
                            .appButton()
                            .disabled(isAgentUpgradeInProgress)
                    }
                    Button("忘记此显示器") { confirmation = .forget }
                        .appButton()
                        .disabled(isAgentUpgradeInProgress)
                }
            } else {
                Text("已连接（当前连接未保存为默认显示器）")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
            }
        }
    }

    private var idleState: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            if let saved = state.savedMonitor {
                Text("上次的显示器：\(saved.host)")
                    .font(AppTypography.controlValue)
                    .foregroundStyle(AppColors.secondaryText)
                HStack(spacing: AppSpacing.xs) {
                    Button("重新连接") { state.restoreSavedMonitor() }
                        .appButton(prominent: true)
                        .disabled(isAgentUpgradeInProgress)
                    Button("重新搜索") { state.discoverMonitors() }
                        .appButton()
                        .disabled(isAgentUpgradeInProgress)
                    Button("忘记此显示器") { confirmation = .forget }
                        .appButton()
                        .disabled(isAgentUpgradeInProgress)
                }
            } else {
                Text("尚未配置显示器。GPro Copilot 会在局域网中搜索兼容的显示器。")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
                Button("搜索显示器") { state.discoverMonitors() }
                    .appButton(prominent: true)
            }
        }
    }

    private var cableSummary: String {
        let hdr = state.connection.cableHDR.isSupported
        guard let values = state.connection.cableValues, values.hasReadings else {
            return hdr ? "可切换系统 HDR。尚未获取 DDC/CI 读数，请检查显示器设置后刷新。"
                       : "尚未获取可用的 DDC/CI 读数，请检查显示器设置后刷新。"
        }
        var items = values.quick.map(\.title)
        if values.colorChoices.count > 1 { items.append("色温") }
        if !values.gains.isEmpty { items.append("RGB 增益") }
        if values.inputChoices.count > 1 { items.append("输入源") }
        if hdr { items.append("系统 HDR") }
        var text = items.isEmpty ? "当前仅可查看显示器状态。" : "可调节" + items.joined(separator: "、") + "。"
        if values.pictureMode != nil { text += "画面模式仅供查看。" }
        return text + "若多台同型号显示器无法区分，应用会暂停控制这些设备。"
    }

    private func cableInformation(_ monitor: CableMonitor) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsRow(title: "显示器", systemImage: "display") { value(monitor.name) }
            SettingsRow(title: "EDID 标识", systemImage: "number") { value(monitor.identifier) }
            SettingsRow(title: "当前信号", systemImage: "waveform.path.ecg") {
                value(monitor.mode.isEmpty ? "—" : monitor.mode)
            }
            SettingsRow(title: "输入源", systemImage: "cable.connector") {
                value(state.connection.cableValues?.source ?? "—")
            }
            CardDivider()
            DisclosureGroup("有线控制范围") {
                Text(cableSummary)
                    .font(AppTypography.cardSubtitle)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            DisclosureGroup("配对其他无线显示器") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("仅用于支持无线 ADB 的兼容机型。当前有线显示器无需配对。")
                        .font(AppTypography.cardSubtitle).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if state.isDiscoveringMonitor || !state.monitorCandidates.isEmpty {
                        content
                    } else {
                        Button("搜索局域网显示器") { state.discoverMonitors() }.appButton()
                    }
                }
                .padding(.top, 6)
            }
        }
        .font(AppTypography.controlLabel)
        .onAppear { state.connection.readCableValues() }
    }

    // MARK: - 设置页设备信息

    private var deviceInformation: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            Text("设备信息")
                .font(AppTypography.sectionLabel)
                .foregroundStyle(AppColors.secondaryText)
            SettingsRow(title: "设备型号", systemImage: "display") { value(state.displayName) }
            SettingsRow(title: "EDID 标识", systemImage: "checkmark.seal") {
                value(state.monitorEDIDIdentifier ?? "—")
            }
            SettingsRow(title: "本机挂载", systemImage: "cable.connector") {
                StatusPill(text: state.isMonitorAttachedToMac ? "已挂载" : "未挂载",
                           level: state.isMonitorAttachedToMac ? .success : .neutral)
            }
            SettingsRow(title: "Agent TCP 端口", systemImage: "network") {
                DeviceStatusIndicator(level: state.isConnected ? .success : .neutral,
                                      text: "\(state.agentPort)")
            }
            SettingsRow(title: "显示器端 Agent", systemImage: "trash") {
                if state.agentUninstallState == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Button("卸载并清理", role: .destructive) {
                        confirmation = .uninstallAgent
                    }
                    .appButton()
                    .disabled(state.savedMonitor == nil || state.isMonitorSetupInProgress)
                    .help("需要通过无线 ADB 连接显示器")
                }
            }
        }
    }

    @ViewBuilder
    private var uninstallStatus: some View {
        switch state.agentUninstallState {
        case .running:
            HStack(spacing: AppSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("正在卸载显示器端 Agent…")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
            }
        case .succeeded:
            if let warning = state.agentUninstallWarning {
                StatusBanner(
                    title: "显示器端 Agent 已卸载",
                    message: warning,
                    level: .warning
                )
            } else {
                StatusBanner(
                    title: "显示器端 Agent 已卸载",
                    message: "设备端 Agent 与本机配对凭据已清理，重新配置显示器即可恢复控制。",
                    level: .info
                )
            }
        case .failed(let message):
            StatusBanner(title: "卸载失败", message: message, level: .warning)
        case .idle:
            EmptyView()
        }
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .font(AppTypography.controlValue)
            .foregroundStyle(AppColors.secondaryText)
            .textSelection(.enabled)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var statusText: String {
        if state.isMonitorSetupInProgress { return "配置中" }
        if state.isDiscoveringMonitor { return "搜索中" }
        if state.isConnected { return "已连接" }
        return state.localCable == nil ? "未连接" : "有线 · DDC/CI"
    }

    private var statusLevel: AppStatusLevel {
        if state.isMonitorSetupInProgress || state.isDiscoveringMonitor { return .warning }
        return state.isConnected || state.localCable != nil ? .success : .neutral
    }

    private var isAgentUpgradeInProgress: Bool {
        if case .upgrading = state.agentUpgradeState { return true }
        return false
    }
}
