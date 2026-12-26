import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ViewState private var weeklySetupConfirm: ConfirmAction?
    @ViewState private var startedWeeklySetup = false
    @ViewState private var showPalette = false

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(showPalette: $showPalette)
            // A ZStack, so the old and new page overlap while they cross-fade instead of
            // sharing the width side by side.
            ZStack {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: WidmutSpacing.section) {
                            PageHeader(page: model.page, monitor: model.status)
                            content
                        }
                        .padding(.horizontal, WidmutSpacing.page)
                        .padding(.top, 26)
                        .padding(.bottom, 32)
                        .frame(maxWidth: 1460, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.automatic)
                    .overlayPreferenceValue(BottomBarKey.self, alignment: .bottom) { bar in
                        ZStack {
                            if let bar {
                                bar.view
                                    .frame(maxWidth: 1100)
                                    .padding(.horizontal, 34)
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
        .background(Theme.background.ignoresSafeArea())
        .sheet(item: $model.session, onDismiss: model.sessionDismissed) { session in
            RunSheet(session: session)
        }
        .sheet(isPresented: $showPalette) {
            CommandPaletteSheet(isPresented: $showPalette)
                .environmentObject(model)
        }
        .background {
            Button("") { showPalette.toggle() }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
        }
        .confirmation($weeklySetupConfirm)
        .onAppear { [weak model] in
            guard let model else { return }
            model.status.acquire("main-window")
            model.openPage = { [weak model] page in
                guard let model else { return }
                model.page = page
                NSApp.activate(ignoringOtherApps: true)
                if let window = NSApp.widmutWindow { window.makeKeyAndOrderFront(nil) }
                else { openWindow(id: "main") }
            }
            prepareWeeklyScheduleSetup(for: model)
        }
        .onDisappear { model.status.release("main-window") }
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
        case .cleanup: CleanPage(scan: model.clean, monitor: model.status)
        case .uninstall: UninstallPage(catalog: model.apps, packages: model.packages, leftovers: model.leftovers)
        case .devtools: DevHubPage(store: model.devHub)
        case .optimize: OptimizePage(scan: model.optimize)
        case .storage: AnalyzePage(map: model.diskMap)
        case .duplicates: DuplicatesPage(store: model.duplicates)
        case .power: PowerBatteryPage(store: model.power)
        case .network: NetworkPage(store: model.network, monitor: model.status)
        case .models: AIModelsPage(localAI: model.localAI)
        case .privacy: PrivacyPage(store: model.privacy)
        case .activity: HistoryPage(autoCleanup: model.autoCleanup)
        case .settings: SettingsPage()
        }
    }
}

struct PageHeader: View {
    let page: Page
    @ObservedObject var monitor: StatusMonitor

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.accent.opacity(0.12))
                Image(systemName: page.symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            .frame(width: 42, height: 42)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(PageSection.section(for: page).rawValue.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(Theme.tertiaryText)
                Text(page.title)
                    .font(WidmutTypography.pageTitle)
                    .foregroundStyle(Theme.primaryText)
                    .contentTransition(.opacity)
                Text(page.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(2)
            }

            Spacer(minLength: 12)
            SystemReadout(monitor: monitor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.quick, value: page)
    }
}

private struct SystemReadout: View {
    @ObservedObject var monitor: StatusMonitor

    private var color: Color {
        if monitor.failed != nil { return Theme.danger }
        return monitor.isLive ? Theme.success : monitor.checkedAt == nil ? Theme.tertiaryText : Theme.warning
    }

    private var macIdentity: String {
        let hardware = monitor.status?.hardware
        let model = hardware?.model ?? "This Mac"
        guard let version = hardware?.os_version, !version.isEmpty else { return model }
        let versionLabel = version.lowercased().hasPrefix("macos ") ? version : "macOS \(version)"
        return "\(model) · \(versionLabel)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(monitor.failed != nil ? "Status needs a retry" : monitor.isLive ? "Live system status" : "System status")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(macIdentity).font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText).lineLimit(1)
                Text(monitor.checkedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ??
                     (monitor.failed != nil ? "Open Overview to retry" : "Read-only monitoring"))
                    .font(.system(size: 10)).foregroundStyle(Theme.tertiaryText)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
        .accessibilityElement(children: .combine)
    }
}

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel
    @Binding var showPalette: Bool
    @Namespace private var selection
    /// The bundle's version, so the sidebar never shows a number a release outgrew.
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                WidmutMark().frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Widmut").font(.system(size: 16, weight: .bold, design: .rounded))
                    Text("Care for your Mac").font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 24)
            .padding(.bottom, 16)

            Button {
                showPalette = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .semibold))
                    Text("Find a tool or action").font(.system(size: 12))
                    Spacer()
                    Text("⌘K").font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.tertiaryText)
                }
                .foregroundStyle(Theme.secondaryText)
                .padding(.horizontal, 12).frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.bottom, 18)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(PageSection.allCases) { section in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(section.rawValue.uppercased())
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.7)
                                .foregroundStyle(Theme.tertiaryText)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 4)
                            ForEach(section.pages.filter { Page.navigation.contains($0) }) { page in
                                SidebarItem(page: page, selected: model.page == page,
                                            busy: model.busy.contains(page), namespace: selection) {
                                    withAnimation(Motion.page) { model.page = page }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 14)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "lock.shield.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.success)
                    Text("Private on this Mac").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.secondaryText)
                    Spacer(minLength: 0)
                    if model.power.keepAwakeMode != .off { Tag(text: "Awake", color: Theme.accent) }
                }
                Text("Widmut v\(Self.version)")
                    .font(.system(size: 10)).foregroundStyle(Theme.tertiaryText)
            }
            .padding(.horizontal, 13).padding(.top, 12).padding(.bottom, 18)
        }
        .padding(.horizontal, 8)
        .frame(width: 250)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebar)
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
            HStack(spacing: 10) {
                Image(systemName: page.symbol).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .frame(width: 19)
                    .foregroundStyle(selected ? Theme.accent : Theme.secondaryText)
                Text(page.title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Theme.primaryText : Theme.secondaryText)
                Spacer(minLength: 2)
                if busy {
                    PulseDot(color: page.glow.color)
                        .transition(.scale.combined(with: .opacity))
                        .frame(width: 8)
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Theme.navSelected)
                        .matchedGeometryEffect(id: "selected-navigation", in: namespace)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Theme.accent).frame(width: 3, height: 18).padding(.leading, 1)
                        }
                } else if hover {
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surfaceRaised)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: selected)
        .animation(Motion.quick, value: busy)
        .help(page.title + "  ⌘" + String(page.shortcut.character))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint("Use its Command keyboard shortcut to open this section")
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
