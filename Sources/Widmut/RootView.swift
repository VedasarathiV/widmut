import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ViewState private var weeklySetupConfirm: ConfirmAction?
    @ViewState private var startedWeeklySetup = false

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
            // A ZStack, so the old and new page overlap while they cross-fade instead of
            // sharing the width side by side.
            ZStack {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            PageHeader(page: model.page)
                            content
                        }
                        .padding(.horizontal, 36)
                        .padding(.top, 40)
                        .padding(.bottom, 40)
                        .frame(maxWidth: 1400, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.automatic)
                    .overlayPreferenceValue(BottomBarKey.self, alignment: .bottom) { bar in
                        ZStack {
                            if let bar {
                                bar.view
                                    .frame(maxWidth: 1000)
                                    .padding(.horizontal, 36)
                                    .padding(.bottom, 20)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                        .animation(Motion.spring, value: bar != nil)
                    }
                    .id(model.page)
                    .transition(.blurFade)
                    .onChange(of: model.settingsScrollTarget) { _, target in
                        guard let target else { return }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            guard model.settingsScrollTarget == target else { return }
                            withAnimation(Motion.page) { proxy.scrollTo(target, anchor: .top) }
                            model.settingsScrollTarget = nil
                        }
                    }
                }
            }
            .animation(Motion.page, value: model.page)
        }
        .background(AmbientBackground(tint: model.page.glow))
        .sheet(item: $model.session, onDismiss: model.sessionDismissed) { session in
            RunSheet(session: session)
        }
        .confirmation($weeklySetupConfirm)
        .onAppear { [weak model] in
            guard let model else { return }
            model.openPage = { [weak model] page in
                guard let model else { return }
                model.page = page
                NSApp.activate(ignoringOtherApps: true)
                if let window = NSApp.widmutWindow { window.makeKeyAndOrderFront(nil) }
                else { openWindow(id: "main") }
            }
            prepareWeeklyScheduleSetup(for: model)
        }
    }

    private func prepareWeeklyScheduleSetup(for model: AppModel) {
        guard !startedWeeklySetup, !AppModel.reviewMode,
              model.autoCleanup.firstRunSetupPending else { return }
        startedWeeklySetup = true
        model.autoCleanup.markFirstRunSetupPresented()
        let selected = model.autoCleanup.selectedCaches
        guard !selected.isEmpty else { return }

        Task { @MainActor in
            let preview = await model.autoCleanup.preview(selected)
            let names = AutoCleanupCache.allCases.filter(selected.contains).map(\.title).joined(separator: ", ")
            let selectionCopy = selected == AutoCleanupCache.weeklyPreset
                ? "The weekly preset includes \(names)."
                : "The selected cache folders are \(names)."
            weeklySetupConfirm = ConfirmAction(
                title: "Set up weekly cache cleanup?",
                message: "\(selectionCopy) Widmut found about \(preview.totalBytes.bytesText) across \(preview.totalFiles.formatted()) files. If you enable it, Widmut will check these selected cache folders once a week, including files added later. It runs only while Widmut is open and skips folders that appear to be in use. Package downloads may need to be fetched again, and Xcode builds may take longer afterward. The first run is in seven days.",
                button: "Enable weekly cleanup"
            ) {
                Task {
                    let enabled = await model.autoCleanup.enable()
                    if !enabled {
                        UserDefaults.standard.set(
                            "Weekly cleanup stayed off because Widmut needs notification permission. You can enable it later in Settings.",
                            forKey: AutoCleanupScheduler.lastMessageKey
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.page {
        case .overview: OverviewPage(monitor: model.status)
        case .recovery: SpaceRecoveryPage(monitor: model.status, clean: model.clean, map: model.diskMap, apps: model.apps)
        case .cleanup: CleanPage(scan: model.clean)
        case .uninstall: UninstallPage(catalog: model.apps, packages: model.packages, leftovers: model.leftovers)
        case .optimize: OptimizePage(scan: model.optimize)
        case .storage: AnalyzePage(map: model.diskMap)
        case .models: AIModelsPage(localAI: model.localAI)
        case .privacy: PrivacyPage(store: model.privacy)
        case .activity: HistoryPage(autoCleanup: model.autoCleanup)
        case .settings: SettingsPage()
        }
    }
}

struct PageHeader: View {
    let page: Page

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(page.title).font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
            Text(page.subtitle).font(.system(size: 14)).foregroundStyle(Theme.secondaryText)
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel
    @Namespace private var selection
    /// The bundle's version, so the sidebar never shows a number a release outgrew.
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                WidmutMark().frame(width: 48, height: 48).padding(-6)
                Text("Widmut").font(.system(size: 17, weight: .semibold))
            }
            .padding(.leading, 10)
            .padding(.top, 44)
            .padding(.bottom, 22)

            ForEach(Page.allCases) { page in
                if page == .activity { Spacer(minLength: 18) }
                SidebarItem(page: page, selected: model.page == page, busy: model.busy.contains(page),
                            namespace: selection) {
                    model.page = page
                }
            }
            Spacer()
            Text("Widmut v\(Self.version) · Mac Cleaner")
                .font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
                .padding(.leading, 12).padding(.bottom, 18)
        }
        .padding(.horizontal, 12)
        .frame(width: 210)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.black.opacity(0.35))
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.hairline).frame(width: 1) }
    }
}

private struct SidebarItem: View {
    let page: Page
    let selected: Bool
    let busy: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @ViewState private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: page.symbol).font(.system(size: 14, weight: .medium)).frame(width: 20)
                    .symbolEffect(.bounce, value: selected)
                Text(page.title).font(.system(size: 14, weight: selected ? .semibold : .regular))
                Spacer()
                if busy {
                    PulseDot(color: selected ? page.glow.color : Theme.accent)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .foregroundStyle(selected ? Color.black : Color.white.opacity(hover ? 0.95 : 0.7))
            .background {
                if selected {
                    Capsule().fill(.white).matchedGeometryEffect(id: "pill", in: namespace)
                } else if hover {
                    Capsule().fill(.white.opacity(0.06))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(Motion.spring, value: selected)
        .animation(Motion.quick, value: busy)
        .help(page.title + "  ⌘" + String(page.shortcut.character))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(busy ? "Scanning" : "")
    }
}

/// The app mark in the sidebar.
struct WidmutMark: View {
    var body: some View {
        // The original app icon itself, so the window, the Dock and Finder show one mark.
        Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
    }
}
