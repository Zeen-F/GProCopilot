import SwiftUI

struct AppRootView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var windowLayoutClass: WindowLayoutClass = .regular

    private var selection: Binding<NativePage?> {
        Binding(
            get: { state.activeNativePage },
            set: { newValue in
                guard let page = newValue else { return }
                state.selectPage(page)
            }
        )
    }

    var body: some View {
        ZStack {
            mainContent
            if state.isReleaseNotesPresented, let info = availableRelease {
                releaseNotesOverlay(info)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    .zIndex(10)
            }
        }
        .animation(.easeOut(duration: 0.18), value: state.isReleaseNotesPresented)
        .environment(\.windowLayoutClass, windowLayoutClass)
        .onGeometryChange(for: WindowLayoutClass.self) { proxy in
            WindowLayoutClass(width: proxy.size.width)
        } action: { newClass in
            windowLayoutClass = newClass
        }
        .modifier(AppWindowChrome())
        .onAppear { state.onNativePageAppear(state.activeNativePage) }
        .onChange(of: state.canOpenPage(state.activeNativePage)) {
            guard !state.canOpenPage(state.activeNativePage) else { return }
            state.selectPage(.overview)
        }
        .alert("预设与自动任务", isPresented: Binding(
            get: { state.presetError != nil },
            set: { if !$0 { state.presetError = nil } }
        )) {
            Button("好", role: .cancel) { state.presetError = nil }
        } message: {
            Text(state.presetError ?? "")
        }
    }

    private var availableRelease: AppReleaseInfo? {
        state.updateState.releaseInfo
    }

    private var mainContent: some View {
        NavigationSplitView {
            AppSidebar(selection: selection)
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppBackgroundView())
        }
        .navigationSplitViewStyle(.balanced)
        .overlay {
            if state.isPresetBusy {
                presetBusyOverlay
            }
        }
    }

    private func releaseNotesOverlay(_ info: AppReleaseInfo) -> some View {
        ZStack {
            AppColors.overlayScrim(colorScheme)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { state.dismissReleaseNotes() }

            ReleaseNotesSheet(info: info)
                .padding(AppSpacing.lg)
                .environmentObject(state)
                .onExitCommand { state.dismissReleaseNotes() }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        detailView(for: state.activeNativePage)
            .id(state.activeNativePage)
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.18), value: state.activeNativePage)
    }

    @ViewBuilder
    private func detailView(for page: NativePage) -> some View {
        switch page {
        case .overview: OverviewView()
        case .picture:
            if let monitor = state.localCable { CableDisplayPage(monitor: monitor) }
            else if state.isConnected { DisplayView() }
        case .audio:
            if let monitor = state.localCable { CableAudioPage(monitor: monitor) }
            else if state.isConnected { AudioView() }
        case .game: GamingView()
        case .light: AmbientLightView()
        case .automation: AutomationView()
        case .settings: SettingsView()
        }
    }

    private var presetBusyOverlay: some View {
        ZStack {
            Color.black.opacity(0.10)
                .ignoresSafeArea()
            VStack(spacing: AppSpacing.sm) {
                ProgressView()
                Text(state.presetOperationText)
                    .font(AppTypography.controlLabel)
                    .foregroundStyle(AppColors.primaryText)
                    .multilineTextAlignment(.center)
            }
            .padding(AppSpacing.xl)
            .background(AppMaterials.floating, in: RoundedRectangle(cornerRadius: AppSpacing.innerCardCorner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AppSpacing.innerCardCorner, style: .continuous)
                    .strokeBorder(AppColors.cardStroke, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.12), radius: 18, y: 8)
        }
    }
}

struct AppWindowChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}
