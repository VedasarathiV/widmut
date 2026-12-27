import ServiceManagement
import SwiftUI

/// A line-based Mole config file (`whitelist`): comments are kept as they are.
struct ConfigList {
    let url: URL

    static let whitelist = ConfigList(url: home(".config/mole/whitelist"))

    /// "~", "~/", "$HOME", "/Users/me/" and the like all name the home folder.
    static func isHome(_ entry: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let expanded = (entry.replacingOccurrences(of: "${HOME}", with: home).replacingOccurrences(of: "$HOME", with: home)
                        as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path == home
    }

    static func home(_ path: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path)
    }

    func read() throws -> [String] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    func write(_ entries: [String]) throws {
        let text = FileManager.default.fileExists(atPath: url.path)
            ? try String(contentsOf: url, encoding: .utf8) : ""
        let comments = text.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.hasPrefix("#") }
        let body = (comments.map(String.init) + (comments.isEmpty ? [] : [""]) + entries).joined(separator: "\n") + "\n"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: url, atomically: true, encoding: .utf8)
    }
}

struct SettingsPage: View {
    @EnvironmentObject private var model: AppModel
    @ViewState private var whitelist: [String] = []
    /// The last known state, so a return visit does not show a spinner while it is checked again.
    private static var knownTouchID: Bool?
    /// nil while checking.
    @ViewState private var touchID: Bool? = SettingsPage.knownTouchID
    @AppStorage(RemovalWatcher.enabledKey) private var offerLeftovers = true
    @AppStorage("showInMenuBar") private var showInMenuBar = true
    @AppStorage(StorageAlertMonitor.enabledKey) private var lowStorageAlerts = false
    @AppStorage(StorageAlertMonitor.thresholdKey) private var lowStorageThreshold = 20.0
    @AppStorage("proactive.notificationsEnabled") private var proactiveNotifications = true
    @AppStorage("proactive.watchStorage") private var proactiveStorage = true
    @AppStorage("proactive.watchCPU") private var proactiveCPU = true
    @AppStorage("proactive.watchPorts") private var proactivePorts = true
    @AppStorage("proactive.sleepGuard") private var proactiveSleep = true
    @AppStorage("proactive.battery80Alert") private var proactiveBattery = true
    @AppStorage("proactive.watchLaunchAgents") private var proactiveAgents = true
    @AppStorage(AutoCleanupScheduler.enabledKey) private var scheduledCleanup = false
    @AppStorage(AutoCleanupScheduler.triggerKey) private var scheduledCleanupTrigger = AutoCleanupTrigger.weekly.rawValue
    @AppStorage(AutoCleanupScheduler.thresholdKey) private var scheduledCleanupThreshold = 20.0
    @AppStorage(AutoCleanupScheduler.lastRunKey) private var scheduledCleanupLastRun = 0.0
    @AppStorage(AutoCleanupScheduler.lastMessageKey) private var scheduledCleanupLastMessage = ""
    @AppStorage(AutoCleanupScheduler.lastMessageTriggerKey) private var scheduledCleanupLastMessageTrigger = ""
    @ViewState private var openAtLogin = SMAppService.mainApp.status == .enabled
    @ViewState private var loginMessage: String?
    @ViewState private var whitelistMessage: String?
    @ViewState private var storageAlertMessage: String?
    @ViewState private var autoCleanupMessage: String?
    @ViewState private var selectedAutoCaches = Set<AutoCleanupCache>()
    @ViewState private var autoCleanupConfirm: ConfirmAction?
    @ViewState private var autoCleanupPreview: AutoCleanupPreviewSnapshot?
    @ViewState private var previewingAutoCleanup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PathListCard(title: "Protected paths",
                         caption: "Cleanup and Speed Up never touch these. Wildcards like * work.",
                         glow: .sage, entries: $whitelist, saveError: $whitelistMessage) { paths in
                do {
                    try ConfigList.whitelist.write(paths)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 18) {
                GlowCard(glow: .violet, style: .core) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("Touch ID for admin steps", systemImage: "touchid").cardTitle()
                            Spacer()
                            switch touchID {
                            case true?: Tag(text: "On", color: Theme.accent)
                            case false?: Tag(text: "Off")
                            case nil: PulseDot(color: Theme.primaryText)
                            }
                        }
                        Text("Approve Widmut's administrator steps with your fingerprint instead of typing the password. Changing it asks for your password once.").caption()
                        Spacer(minLength: 0)
                        if let on = touchID {
                            Button(on ? "Turn off" : "Turn on") {
                                model.run("Touch ID for sudo", ["touchid", on ? "disable" : "enable"]) {
                                    touchID = nil
                                    Task { await checkTouchID() }
                                }
                            }
                            .buttonStyle(on ? .pillSecondary : .pill)
                        }
                    }
                }

                GlowCard(glow: .graphite, style: .plain) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("About Widmut").cardTitle()
                        Text("Widmut is an open-source, high-performance native macOS system cleaner and privacy manager. Clean system caches, remove leftover app remnants, optimize performance, map disk usage, and manage Apple Intelligence models safely.").caption()
                        Text("Licensed under GPL-3.0. 100% Free and Private.").caption()
                        Spacer(minLength: 0)
                        HStack(spacing: 16) {
                            Button("View Logs") {
                                NSWorkspace.shared.open(ConfigList.home("Library/Logs/mole"))
                            }
                            .buttonStyle(.pillSecondary)
                            Link("Developed by DigiMartrix", destination: URL(string: "https://digimartrix.com/")!)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .tint(Theme.accent)
                                .help("digimartrix.com")
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            GlowCard(glow: .ember, style: .rim, padding: 22) {
                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("When you delete an app").cardTitle()
                        Text("Widmut spots the files a deleted app leaves behind and offers to move them to the Trash. To notice in time, it keeps running after you close its window.").caption()
                            .frame(maxWidth: 520, alignment: .leading)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 5) {
                        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 10) {
                            GridRow {
                                Text("Offer to clean up").font(.system(size: 13))
                                Toggle("Offer to clean up", isOn: $offerLeftovers).labelsHidden()
                            }
                            GridRow {
                                Text("Show in menu bar").font(.system(size: 13))
                                Toggle("Show in menu bar", isOn: $showInMenuBar).labelsHidden()
                            }
                            GridRow {
                                Text("Start Widmut at login").font(.system(size: 13))
                                Toggle("Start Widmut at login", isOn: Binding(get: { openAtLogin }, set: setOpenAtLogin)).labelsHidden()
                            }
                        }
                        if let loginMessage {
                            Text(loginMessage).font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 240, alignment: .trailing)
                        }
                    }
                    .toggleStyle(.switch).controlSize(.small)
                    .fixedSize()
                }
            }

            GlowCard(glow: .blue, style: .plain, padding: 22) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 7) {
                        Label("Low storage alerts", systemImage: "externaldrive.badge.exclamationmark")
                            .cardTitle()
                        Text("Widmut checks available disk space every five minutes while it’s running. When it crosses your limit, you’ll get one notification with a shortcut to review Storage.")
                            .caption().frame(maxWidth: 600, alignment: .leading)
                        if let storageAlertMessage {
                            Text(storageAlertMessage).font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Theme.secondaryText).textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 12) {
                        Toggle("Enable low storage alerts", isOn: Binding(
                            get: { lowStorageAlerts },
                            set: { turnOn in
                                if turnOn {
                                    Task {
                                        let granted = await model.storageAlerts.enable()
                                        lowStorageAlerts = granted
                                        storageAlertMessage = granted
                                            ? "Alerts are on. You can change notification permission in System Settings → Notifications → Widmut."
                                            : "Notification permission wasn’t granted. Check System Settings → Notifications → Widmut."
                                    }
                                } else {
                                    model.storageAlerts.disable()
                                    lowStorageAlerts = false
                                    storageAlertMessage = "Alerts are off."
                                }
                            }
                        ))
                        .toggleStyle(.switch).controlSize(.small).fixedSize()
                        Stepper("Notify below \(Int(lowStorageThreshold)) GB free", value: $lowStorageThreshold,
                                in: 5...100, step: 5)
                            .font(.system(size: 12)).disabled(!lowStorageAlerts)
                    }
                }
            }
            .onChange(of: lowStorageThreshold) { model.storageAlerts.thresholdChanged() }

            GlowCard(glow: .blue, style: .plain, padding: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Proactive alerts", systemImage: "bell.badge").cardTitle()
                    Text("Widmut checks every minute while it runs (menu bar counts) and warns before small problems grow: low storage, a CPU stuck high, dev servers left running, battery thresholds, new background services, and — at the moment macOS starts sleeping — anything still running. It can warn at sleep time but cannot delay sleep; no macOS app can. The same alerts appear on Overview. Each kind repeats at most every 2 hours, except the sleep warning.")
                        .caption().frame(maxWidth: 700, alignment: .leading)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14)], alignment: .leading, spacing: 10) {
                        Toggle("Notifications on/off (all kinds)", isOn: $proactiveNotifications).toggleStyle(.checkbox)
                        Toggle("Low storage", isOn: $proactiveStorage).toggleStyle(.checkbox)
                        Toggle("Sustained high CPU (2 min+)", isOn: $proactiveCPU).toggleStyle(.checkbox)
                        Toggle("Dev servers still running", isOn: $proactivePorts).toggleStyle(.checkbox)
                        Toggle("Warn as Mac starts sleeping", isOn: $proactiveSleep).toggleStyle(.checkbox)
                        Toggle("Battery 80% / 15%", isOn: $proactiveBattery).toggleStyle(.checkbox)
                        Toggle("New background services", isOn: $proactiveAgents).toggleStyle(.checkbox)
                    }
                }
            }

            autoCleanupCard
        }
        .confirmation($autoCleanupConfirm)
        .task {
            do {
                whitelist = try ConfigList.whitelist.read()
                whitelistMessage = nil
            } catch {
                whitelistMessage = "Couldn’t read the saved protected paths: \(error.localizedDescription)"
            }
            selectedAutoCaches = model.autoCleanup.selectedCaches
            await checkTouchID()
        }
    }

    private var autoCleanupCard: some View {
        GlowCard(glow: .magenta, style: .rim, padding: 22) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Scheduled safe cleanup", systemImage: "calendar.badge.clock").cardTitle()
                        Text("Widmut suggests a weekly preset for regenerable developer caches on first launch. Review the selected folders before enabling a weekly or low-storage schedule; browser caches are not in the preset. You can also run a one-time preview and cleanup from the Cleanup page. Package downloads may need to be fetched again, and Xcode builds may take longer afterward.")
                            .caption().frame(maxWidth: 700, alignment: .leading)
                    }
                    Spacer(minLength: 8)
                    Toggle("Enable scheduled cleanup", isOn: Binding(
                        get: { scheduledCleanup },
                        set: { turnOn in
                            if turnOn { askToEnableScheduledCleanup() }
                            else {
                                model.autoCleanup.disable()
                                scheduledCleanup = false
                                autoCleanupMessage = "Scheduled cleanup is off."
                            }
                        }
                    ))
                    .toggleStyle(.switch).controlSize(.small).fixedSize()
                    .disabled(!scheduledCleanup && (selectedAutoCaches.isEmpty || !hasCurrentAutoCleanupPreview))
                    .help(hasCurrentAutoCleanupPreview ? "Review the selected cache size before enabling automation" : "Preview the selected caches first")
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 16)], alignment: .leading, spacing: 10) {
                    ForEach(AutoCleanupCache.allCases) { cache in
                        Toggle(isOn: Binding(
                            get: { selectedAutoCaches.contains(cache) },
                            set: { selected in updateAutoCleanupSelection(cache, selected: selected) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(cache.title).font(.system(size: 12.5, weight: .medium))
                                Text(cache.detail).font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Theme.tertiaryText).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(previewingAutoCleanup)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        previewSelectedAutoCaches()
                    } label: {
                        Label(previewingAutoCleanup ? "Checking cache sizes…" : "Preview selected caches",
                              systemImage: previewingAutoCleanup ? "hourglass" : "magnifyingglass")
                    }
                    .buttonStyle(.pillSecondary).disabled(selectedAutoCaches.isEmpty || previewingAutoCleanup)
                    if let preview = autoCleanupPreview, preview.selected == selectedAutoCaches {
                        Text("\(preview.totalBytes.bytesText) · \(preview.totalFiles.formatted()) files · checked \(preview.checkedAt.formatted(.relative(presentation: .named)))")
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.secondaryText)
                            .monospacedDigit().contentTransition(.numericText())
                    }
                    Spacer(minLength: 0)
                }
                if let preview = autoCleanupPreview, preview.selected == selectedAutoCaches {
                    VStack(spacing: 0) {
                        ForEach(preview.rows) { row in
                            HStack(spacing: 10) {
                                Image(systemName: "shippingbox").font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Theme.tertiaryText).frame(width: 18)
                                Text(row.cache.title).font(.system(size: 11.5, weight: .medium))
                                Spacer()
                                Text(row.folderCount == 0 ? "No cache folder found" : "\(row.fileCount.formatted()) files · \(row.bytes.bytesText)")
                                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.secondaryText)
                                if !row.complete { Tag(text: "Partial estimate", color: Theme.warning) }
                            }
                            .padding(.vertical, 7)
                            .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        }
                    }
                    .padding(.horizontal, 8)
                    .accessibilityElement(children: .contain)
                }

                HStack(spacing: 14) {
                    Picker("Run", selection: $scheduledCleanupTrigger) {
                        ForEach(AutoCleanupTrigger.allCases) { trigger in
                            Text(trigger.title).tag(trigger.rawValue)
                        }
                    }
                    .frame(width: 230)

                    if scheduledCleanupTrigger == AutoCleanupTrigger.lowStorage.rawValue {
                        Stepper("Below \(Int(scheduledCleanupThreshold)) GB free", value: $scheduledCleanupThreshold,
                                in: 5...100, step: 5)
                            .font(.system(size: 12)).fixedSize()
                    }

                    Spacer()
                    Button("Run selected cleanup now") { askToRunSelectedCleanupNow() }
                        .buttonStyle(.pillSecondary).disabled(selectedAutoCaches.isEmpty || !hasCurrentAutoCleanupPreview)
                }

                Text("Only the selected paths above are touched. Widmut checks for active related apps and open cache files, and skips a folder if it can’t verify it safely. Browser profiles, AI models, Trash, and project source folders are not included. Xcode build outputs will be regenerated when needed. Widmut must be running; enable Start Widmut at login to keep the schedule active.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText)

                if !scheduledCleanupLastMessage.isEmpty &&
                    (!scheduledCleanup || scheduledCleanupLastMessageTrigger == scheduledCleanupTriggerTitle) {
                    Label(scheduledCleanupLastMessage,
                          systemImage: scheduledCleanupLastMessage.localizedCaseInsensitiveContains("paused") ||
                            scheduledCleanupLastMessage.localizedCaseInsensitiveContains("couldn’t")
                            ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(scheduledCleanupLastMessage.localizedCaseInsensitiveContains("paused") ||
                                         scheduledCleanupLastMessage.localizedCaseInsensitiveContains("couldn’t")
                                         ? Theme.danger : Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if scheduledCleanup {
                    if scheduledCleanupTrigger == AutoCleanupTrigger.weekly.rawValue, scheduledCleanupLastRun > 0 {
                        let nextRun = Date(timeIntervalSince1970: scheduledCleanupLastRun + AutoCleanupSchedulePolicy.weeklyInterval)
                        Text("Next weekly cleanup \(nextRun.formatted(.relative(presentation: .named)))")
                            .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                    } else if scheduledCleanupTrigger == AutoCleanupTrigger.lowStorage.rawValue {
                        Text("Checks every five minutes; cleanup can run below \(Int(scheduledCleanupThreshold)) GB free.")
                            .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                    }
                }
                if let autoCleanupMessage {
                    Text(autoCleanupMessage).font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryText).textSelection(.enabled)
                }
            }
        }
        .id("settings.scheduledCleanup")
    }

    private var hasCurrentAutoCleanupPreview: Bool {
        autoCleanupPreview?.selected == selectedAutoCaches && !selectedAutoCaches.isEmpty
    }

    private var scheduledCleanupTriggerTitle: String {
        (AutoCleanupTrigger(rawValue: scheduledCleanupTrigger) ?? .weekly).title
    }

    private func updateAutoCleanupSelection(_ cache: AutoCleanupCache, selected: Bool) {
        if selected { selectedAutoCaches.insert(cache) }
        else { selectedAutoCaches.remove(cache) }
        autoCleanupPreview = nil
        model.autoCleanup.setSelectedCaches(selectedAutoCaches)
        if scheduledCleanup {
            model.autoCleanup.disable()
            scheduledCleanup = false
            autoCleanupMessage = "Cache selection changed. Preview the new selection and enable the schedule again."
        }
    }

    private func previewSelectedAutoCaches() {
        guard !selectedAutoCaches.isEmpty, !previewingAutoCleanup else { return }
        let selected = selectedAutoCaches
        previewingAutoCleanup = true
        Task {
            let preview = await model.autoCleanup.preview(selected)
            if selected == selectedAutoCaches { autoCleanupPreview = preview }
            previewingAutoCleanup = false
        }
    }

    private func askToEnableScheduledCleanup() {
        guard hasCurrentAutoCleanupPreview, let preview = autoCleanupPreview else {
            autoCleanupMessage = "Preview the selected caches before enabling or running cleanup."
            return
        }
        let names = AutoCleanupCache.allCases.filter(selectedAutoCaches.contains).map(\.title).joined(separator: ", ")
        let trigger = AutoCleanupTrigger(rawValue: scheduledCleanupTrigger) ?? .weekly
        let timing = trigger == .weekly ? "once a week" : "when free space drops below \(Int(scheduledCleanupThreshold)) GB"
        autoCleanupConfirm = .init(
            title: "Enable scheduled cleanup?",
            message: "The current preview found about \(preview.totalBytes.bytesText) across \(preview.totalFiles.formatted()) files. Widmut will permanently remove the selected cache folders (\(names)) \(timing), including files added after this preview. Package downloads may need to be fetched again and Xcode build outputs will be regenerated. Widmut checks related apps and open cache files, then skips a folder if it can’t verify it safely. Notifications are required so Widmut can report each run.",
            button: "Enable cleanup"
        ) {
            Task {
                let enabled = await model.autoCleanup.enable()
                scheduledCleanup = enabled
                if enabled {
                    autoCleanupMessage = scheduledCleanupTrigger == AutoCleanupTrigger.weekly.rawValue
                        ? "Scheduled cleanup is on. The first weekly run is in seven days."
                        : "Scheduled cleanup is on. If free space is already below your limit, it can run at the next check."
                } else {
                    autoCleanupMessage = "Widmut needs notification permission to enable scheduled cleanup."
                }
            }
        }
    }

    private func askToRunSelectedCleanupNow() {
        guard hasCurrentAutoCleanupPreview, let preview = autoCleanupPreview else {
            autoCleanupMessage = "Preview the selected caches before running cleanup."
            return
        }
        let names = AutoCleanupCache.allCases.filter(selectedAutoCaches.contains).map(\.title).joined(separator: ", ")
        autoCleanupConfirm = .init(
            title: "Clean selected cache folders now?",
            message: "The preview found about \(preview.totalBytes.bytesText) across \(preview.totalFiles.formatted()) files. Widmut will permanently remove the selected cache folders (\(names)). Package downloads may need to be fetched again and Xcode build outputs will be regenerated. Widmut checks related apps and open cache files, then skips a folder if it can’t verify it safely.",
            button: "Clean caches"
        ) {
            Task {
                if let record = await model.autoCleanup.runSelectedOnce(selectedAutoCaches) {
                    autoCleanupMessage = record.message
                    autoCleanupPreview = nil
                } else {
                    autoCleanupMessage = "Another cache cleanup is already running. Try again when it finishes."
                }
            }
        }
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            let actual = SMAppService.mainApp.status == .enabled
            openAtLogin = actual
            loginMessage = actual == on ? nil : "macOS didn’t update the login setting. Check System Settings → General → Login Items."
        } catch {
            openAtLogin = SMAppService.mainApp.status == .enabled
            loginMessage = "Couldn’t update the login setting: \(error.localizedDescription)"
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func checkTouchID() async {
        let out = String(decoding: (try? await Mole.capture(["touchid", "status"])) ?? Data(), as: UTF8.self)
        touchID = out.contains("is enabled")
        Self.knownTouchID = touchID
    }
}

private struct PathListCard: View {
    let title: String
    let caption: String
    var warning = ""
    let glow: Glow
    @Binding var entries: [String]
    @Binding var saveError: String?
    let save: ([String]) -> String?
    @ViewState private var draft = ""

    var body: some View {
        GlowCard(glow: glow, style: .plain) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).cardTitle()
                Text(caption).caption()
                if !warning.isEmpty {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.warning)
                }
                if let saveError {
                    Label("Couldn’t update protected paths: \(saveError)", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                HStack {
                    TextField("Add a path", text: $draft)
                        .textFieldStyle(.plain).padding(.horizontal, 12).frame(height: 32)
                        .background(Capsule().fill(Theme.primaryText.opacity(0.07)))
                        .onSubmit(add)
                    CircleIconButton(symbol: "folder.badge.plus", help: "Choose a folder") { choose() }
                }
                VStack(spacing: 6) {
                    if entries.isEmpty {
                        Text("None yet").font(.system(size: 12)).foregroundStyle(Theme.tertiaryText)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 12).frame(height: 30)
                    }
                    ForEach(entries, id: \.self) { entry in
                        HStack {
                            Text((entry as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button {
                                var next = entries
                                next.removeAll { $0 == entry }
                                update(next)
                            } label: {
                                Image(systemName: "minus.circle.fill").frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                            .help("Remove")
                            .accessibilityLabel("Remove \(entry)")
                        }
                        .padding(.leading, 12).padding(.trailing, 4).frame(height: 30)
                        .background(Capsule().fill(Theme.primaryText.opacity(0.05)))
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func add() {
        let path = draft.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !entries.contains(path) else { return }
        var next = entries
        next.append(path)
        if update(next) { draft = "" }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls {
                draft = url.path
                add()
            }
        }
    }

    @discardableResult
    private func update(_ next: [String]) -> Bool {
        if let error = save(next) {
            saveError = error
            return false
        }
        withAnimation(Motion.quick) { entries = next }
        saveError = nil
        return true
    }
}
