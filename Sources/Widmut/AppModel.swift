import SwiftUI

enum PageSection: String, CaseIterable, Identifiable {
    case home = "Your Mac"
    case storage = "Storage & Files"
    case apps = "Applications & Development"
    case system = "System"
    case intelligence = "Intelligence"
    case settings = "Preferences"

    var id: String { rawValue }

    var pages: [Page] {
        switch self {
        case .home: [.overview]
        case .storage: [.storage, .duplicates, .cleanup, .recovery]
        case .apps: [.uninstall, .devtools]
        case .system: [.optimize, .power, .network]
        case .intelligence: [.models, .privacy, .activity]
        case .settings: [.settings]
        }
    }

    static func section(for page: Page) -> PageSection {
        allCases.first { $0.pages.contains(page) } ?? .home
    }
}

enum Page: String, CaseIterable, Identifiable {
    case overview, recovery, cleanup, uninstall, devtools, optimize, storage, duplicates, power, network, models, privacy, activity, settings

    var id: String { rawValue }

    /// Recovery is a guided workflow opened from Overview and Storage, not a second
    /// top-level destination beside those pages.
    static var navigation: [Page] { allCases.filter { $0 != .recovery } }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .recovery: "Free Up Space"
        case .cleanup: "Cleanup"
        case .uninstall: "Uninstaller"
        case .devtools: "Dev Hub"
        case .optimize: "Speed Up"
        case .storage: "Storage"
        case .duplicates: "Duplicates"
        case .power: "Power & Battery"
        case .network: "Network & DNS"
        case .models: "AI Models"
        case .privacy: "Privacy & Security"
        case .activity: "Activity"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "circle.hexagongrid"
        case .recovery: "externaldrive.badge.plus"
        case .cleanup: "sparkles"
        case .uninstall: "trash"
        case .devtools: "terminal"
        case .optimize: "bolt"
        case .storage: "square.grid.3x3.square"
        case .duplicates: "doc.on.doc"
        case .power: "battery.100.bolt"
        case .network: "network"
        case .models: "brain.head.profile"
        case .privacy: "hand.raised"
        case .activity: "clock.arrow.circlepath"
        case .settings: "slider.horizontal.3"
        }
    }

    /// Each page owns one soft tint so icons stay distinguishable at a glance.
    var glow: Glow {
        switch self {
        case .overview: .blue
        case .recovery: .sage
        case .cleanup: .magenta
        case .uninstall: .ember
        case .devtools: .violet
        case .optimize: .lime
        case .storage: .blue
        case .duplicates: .violet
        case .power: .lime
        case .network: .blue
        case .models: .violet
        case .privacy: .sage
        case .activity: .graphite
        case .settings: .graphite
        }
    }

    var subtitle: String {
        switch self {
        case .overview: "Live health of this Mac"
        case .recovery: "A measured plan for making room"
        case .cleanup: "Caches, logs and leftovers of removed apps"
        case .uninstall: "Uninstall apps and Homebrew packages; review leftover files"
        case .devtools: "Listening ports and verified project build junk"
        case .optimize: "Refresh system caches and services"
        case .storage: "See what takes the space and clean it up"
        case .duplicates: "Find exact duplicates & consolidate with APFS copy-on-write clones"
        case .power: "Battery health, Keep Awake (Caffeine), and sleep-drain assertions"
        case .network: "Live throughput, IP inspector, and 1-click DNS switcher"
        case .models: "Apple Intelligence, Ollama, and LM Studio storage and memory"
        case .privacy: "Security posture audit, system privacy switches, and undo journal"
        case .activity: "Everything Widmut changed, newest first"
        case .settings: "Protection rules, Touch ID, deleted apps"
        }
    }

    var shortcut: KeyEquivalent {
        let keys: [Page: Character] = [.overview: "1", .cleanup: "2", .uninstall: "3", .optimize: "4",
                                       .storage: "5", .models: "6", .privacy: "7", .activity: "8",
                                       .recovery: "9", .devtools: "d", .duplicates: "u",
                                       .power: "b", .network: "n", .settings: ","]
        return KeyEquivalent(keys[self] ?? "1")
    }
}

/// Shared state: navigation, the running Mole session and the last scan of each tool.
@MainActor
final class AppModel: ObservableObject {
    /// Set by the menu bar card: the Clean page asks to clean once it is on screen. A time, so a
    /// request the page never saw expires instead of asking hours later.
    @Published var askCleanAt: Date?
    /// `-startPage clean` on the command line opens a page directly (handy for screenshots).
    @Published var page = Page(rawValue: UserDefaults.standard.string(forKey: "startPage") ?? "") ?? .overview
    /// A quick action can open a specific Settings card without making the user hunt for it.
    @Published var settingsScrollTarget: String?
    @Published var session: MoleSession?
    /// Pages with work in progress, marked in the sidebar.
    @Published private(set) var busy = Set<Page>()

    let clean = Scan(["clean", "--dry-run"], parse: SectionReport.parse)
    let optimize = Scan(["optimize", "--dry-run"], parse: SectionReport.parse)
    let apps = AppCatalog()
    let packages = HomebrewFormulaCatalog()
    let diskMap = DiskMap()
    let developerStorage = DeveloperStorageStore()
    let localAI = LocalAIStore()
    let storageAlerts = StorageAlertMonitor()
    let autoCleanup = AutoCleanupScheduler()
    let leftovers = LeftoverStore()
    let duplicates = DuplicateStore()
    let devHub = DevHubStore()
    let power = PowerBatteryStore()
    let network = NetworkStore()
    let proactive = ProactiveMonitor()
    let nativeClean = NativeCleanupStore()
    /// The privacy switches and their undo history, kept while the app runs.
    let privacy = PrivacyStore()
    /// Offers the leftovers of an app the moment it is deleted.
    private(set) lazy var removals = RemovalWatcher(store: leftovers)
    /// Lives here, not on the page, so the last numbers are on screen at once on every visit.
    let status = StatusMonitor()

    init() {
        clean.onBusyChange = { [weak self] in self?.mark(.cleanup, $0) }
        optimize.onBusyChange = { [weak self] in self?.mark(.optimize, $0) }
        leftovers.onBusyChange = { [weak self] in self?.mark(.uninstall, $0) }
        diskMap.onBusyChange = { [weak self] in self?.mark(.storage, $0) }
        duplicates.onBusyChange = { [weak self] in self?.mark(.duplicates, $0) }
        devHub.onBusyChange = { [weak self] in self?.mark(.devtools, $0) }
        nativeClean.onBusyChange = { [weak self] in self?.mark(.cleanup, $0) }
        autoCleanup.onStorageChanged = { [weak self] in self?.storageDidChange() }
        Task { await refreshStale() }
        storageAlerts.start()
        if !Self.reviewMode {
            removals.start()
            autoCleanup.start()
            proactive.start(appModel: self)
        }
        // A window left open for days still gets fresh results when the user comes back to it.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            _ = MainActor.assumeIsolated { Task { await self?.refreshStale() } }
        }
    }

    private var refreshing = false

    /// Review snapshots, the demo tour and replayed runs show what is cached; they never start Mole.
    nonisolated static var reviewMode: Bool {
        #if DEBUG
        ["snapshot", "snapshotAbout", "tour", "replayRun", "scanPreview"]
            .contains { UserDefaults.standard.string(forKey: $0) != nil }
        #else
        false
        #endif
    }

    /// Last results come from the cache at once. Only the page the user is looking at refreshes
    /// a missing or stale result, so opening Widmut never starts a tour of the whole disk.
    func refreshStale() async {
        guard !refreshing, !Self.reviewMode else { return }
        refreshing = true
        defer { refreshing = false }
        switch page {
        case .cleanup:
            await clean.refreshIfStale()
        case .overview, .recovery:
            // Populate the Overview’s cleanup and storage cards on first launch. Both scans are
            // read-only and run concurrently; cached results remain visible while either refreshes.
            async let cleanup: Void = clean.refreshIfStale()
            async let storage: Void = diskMap.refreshIfStale()
            _ = await (cleanup, storage)
        case .uninstall:
            await leftovers.refreshIfAppsChanged()
            await apps.refreshIfStale()
        case .optimize:
            await optimize.refreshIfStale()
        case .storage:
            await diskMap.refreshIfStale()
        case .models:
            await localAI.refreshIfStale()
        case .devtools:
            devHub.refreshPorts()
        case .power:
            power.refresh()
        case .network:
            network.refresh()
        case .duplicates, .privacy, .activity, .settings:
            break
        }
    }

    private func mark(_ page: Page, _ on: Bool) {
        if on { busy.insert(page) } else { busy.remove(page) }
    }

    /// A successful filesystem action invalidates prior storage sizes immediately. Refresh only
    /// when that view is visible; elsewhere the next visit starts from a fresh scan.
    func storageDidChange() {
        diskMap.invalidate()
        if page == .storage { diskMap.show() }
        else if page == .recovery { diskMap.jump(to: nil) }
    }

    /// Starts a Mole command in the run sheet. `onFinish` runs after the user closes the sheet.
    func run(_ title: String, _ args: [String], plan: Int64? = nil, responders: [MoleSession.Responder] = [],
             onFinish: (() -> Void)? = nil) {
        guard session == nil else { return }
        let s = MoleSession(title: title, args: args, plan: plan, responders: responders,
                            availableBefore: DiskCapacity.available())
        finishHandler = onFinish
        session = s
        s.start()
    }

    /// Starts a native tool in the same cancellable run sheet used for Mole commands.
    /// Callers supply a resolved executable URL and argv tokens; no shell is involved.
    func runExternal(_ title: String, executable: URL, args: [String], onFinish: (() -> Void)? = nil) {
        guard session == nil, executable.isFileURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return }
        let s = MoleSession(title: title, args: args, availableBefore: DiskCapacity.available(),
                            executableURL: executable)
        finishHandler = onFinish
        session = s
        s.start()
    }

    /// `-replayRun <transcript>`: the run sheet plays a recorded Mole run; Mole never starts.
    func replay(_ title: String, transcript: String, plan: Int64?, pace: Double = 0.45) {
        guard session == nil else { return }
        let s = MoleSession(title: title, args: [], plan: plan)
        session = s
        s.replay(transcript, pace: pace)
    }

    private var finishHandler: (() -> Void)?

    /// Supplied by RootView so Notification Center can open the correct page even after the last
    /// window was closed while the menu bar helper kept Widmut running.
    var openPage: ((Page) -> Void)?

    /// Closes the run sheet; `sessionDismissed` follows once it is gone.
    func closeSession() { session = nil }

    /// Runs once the sheet is gone, however it was closed.
    func sessionDismissed() {
        let handler = finishHandler
        finishHandler = nil
        handler?()
    }
}
