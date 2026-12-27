import SwiftUI

/// Installed apps as Mole sees them. Sizes come from Mole's own list (it caches them),
/// so nothing is measured twice and the grid is ready as soon as the list is.
@MainActor
final class AppCatalog: ObservableObject {
    @Published var apps: [InstalledApp] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var startedAt = Date()
    private static let cacheKey = "uninstall --list"

    init() {
        if let saved = ResultCache.load(Self.cacheKey), let list = try? Mole.decode([InstalledApp].self, from: saved.data) {
            apps = Self.deduplicated(list)
            checkedAt = saved.date
        }
    }

    private var loadTask: Task<Void, Never>?

    /// A second caller waits for the list already loading instead of starting another.
    func load() async {
        if let loadTask { return await loadTask.value }
        let task = Task { await fetch() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func fetch() async {
        loading = true
        startedAt = Date()
        error = nil
        ResultCache.noteAttempt(Self.cacheKey)
        defer { loading = false }
        do {
            let data = try await Mole.capture(["uninstall", "--list"])
            apps = Self.deduplicated(try Mole.decode([InstalledApp].self, from: data))
            checkedAt = Date()
            ResultCache.save(data, as: Self.cacheKey)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Mole can return the same installed bundle more than once when a path is reached via
    /// multiple inventory roots. Collapse only the same normalized path; separate app copies
    /// in different locations remain visible and independently removable.
    static func deduplicated(_ apps: [InstalledApp]) -> [InstalledApp] {
        var result: [InstalledApp] = []
        var indexByPath: [String: Int] = [:]
        for app in apps {
            let path = URL(fileURLWithPath: app.path).standardizedFileURL.path
            if let index = indexByPath[path] {
                if (result[index].bytes ?? -1) < (app.bytes ?? -1) { result[index] = app }
            } else {
                indexByPath[path] = result.count
                result.append(app)
            }
        }
        return result
    }

    func refreshIfStale() async {
        let lastAttempt = ResultCache.lastAttempt(Self.cacheKey)
        let shouldRefresh = error == nil
            ? ResultCache.isStale(checkedAt) && ResultCache.isStale(lastAttempt)
            : ResultCache.isStale(lastAttempt, after: ResultCache.failedScanRetryAfter)
        if shouldRefresh { await load() }
    }
}

enum FolderSize {
    /// Allocated size of a file or folder, without following symlinks. `nil` means the
    /// complete size could not be read; it must not be presented as a real zero.
    nonisolated static func measure(_ path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let root = try? url.resourceValues(forKeys: keys), root.isSymbolicLink != true else { return nil }
        if root.isRegularFile == true {
            return root.totalFileAllocatedSize.map(Int64.init)
        }
        guard root.isDirectory == true else { return nil }
        var complete = true
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in
            complete = false
            return false
        }) else { return nil }
        var total: Int64 = 0
        for case let f as URL in e {
            guard let values = try? f.resourceValues(forKeys: keys) else { complete = false; break }
            if values.isSymbolicLink == true || values.isDirectory == true { continue }
            guard values.isRegularFile == true, let bytes = values.totalFileAllocatedSize else { complete = false; break }
            total += Int64(bytes)
        }
        return complete ? total : nil
    }
}

private enum UninstallSection: Hashable {
    case apps, packages, leftovers
}

struct UninstallPage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var catalog: AppCatalog
    @ObservedObject var packages: HomebrewFormulaCatalog
    let leftovers: LeftoverStore
    @AppStorage("uninstall.showLeftovers") private var showLeftovers = false
    @ViewState private var showPackages = false
    @ViewState private var query = ""
    @ViewState private var selected = Set<String>()
    @AppStorage("uninstall.sortBySize") private var sortBySize = true
    @AppStorage("uninstall.withData") private var withData = false
    @AppStorage("uninstall.permanent") private var permanent = false
    @ViewState private var confirm: ConfirmAction?
    @FocusState private var searchFocused: Bool

    private var visible: [InstalledApp] {
        let list = catalog.apps.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        return sortBySize ? list.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
                          : list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var chosen: [InstalledApp] { catalog.apps.filter { selected.contains($0.path) } }
    private var chosenBytes: Int64 { chosen.compactMap(\.bytes).reduce(0, +) }

    private var sectionSelection: Binding<UninstallSection> {
        Binding(
            get: { showLeftovers ? .leftovers : (showPackages ? .packages : .apps) },
            set: { section in
                withAnimation(Motion.quick) {
                    showLeftovers = section == .leftovers
                    showPackages = section == .packages
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PillPicker(selection: sectionSelection, options: [("Apps", .apps), ("Homebrew", .packages), ("Leftovers", .leftovers)])
            if showLeftovers {
                LeftoversView(store: leftovers) { showLeftovers = false }.transition(.opacity)
            } else if showPackages {
                HomebrewPackagesView(catalog: packages).transition(.opacity)
            } else {
                installed.transition(.opacity)
            }
        }
    }

    private var installed: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                SearchField(text: $query, prompt: catalog.apps.isEmpty ? "Search apps" : "Search \(catalog.apps.count) apps",
                            focused: $searchFocused)
                PillPicker(selection: $sortBySize, options: [("Largest", true), ("A–Z", false)])
                ScanFreshness(scanning: catalog.loading, startedAt: catalog.startedAt,
                              checkedAt: catalog.checkedAt, error: catalog.error,
                              showUnchecked: catalog.apps.isEmpty)
                CircleIconButton(symbol: "arrow.clockwise", help: "Reload the app list") { Task { await catalog.load() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(catalog.loading)
                Button("Search") { searchFocused = true }.keyboardShortcut("f", modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }

            if let error = catalog.error, !catalog.apps.isEmpty {
                ScanIssueNotice(message: error, hasPreviousResult: catalog.checkedAt != nil) {
                    Task { await catalog.load() }
                }
            }

            if catalog.apps.isEmpty {
                if let error = catalog.error {
                    EmptyState(symbol: "exclamationmark.triangle", text: "Widmut could not list your apps", detail: error,
                               actionTitle: "Try again") { Task { await catalog.load() } }
                } else if catalog.loading {
                    skeleton
                } else {
                    EmptyState(symbol: "app.dashed", text: "No apps showed up yet",
                               detail: "Refresh the list to check your Applications folders again.",
                               actionTitle: "Refresh app list") { Task { await catalog.load() } }
                }
            } else if visible.isEmpty {
                EmptyState(symbol: "magnifyingglass", text: "No app matches “\(query)”.", actionTitle: "Clear search") { query = "" }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], spacing: 14) {
                    ForEach(visible) { app in
                        AppTile(app: app, selected: selected.contains(app.path)) {
                            if selected.contains(app.path) { selected.remove(app.path) } else { selected.insert(app.path) }
                        }
                    }
                }
                .animation(Motion.spring, value: sortBySize)
                .animation(Motion.quick, value: query)
                Text("Sizes are the app bundles as Widmut measured them. Leftovers are listed in the preview.").caption()
            }
        }
        .bottomBar(!selected.isEmpty) { actionBar }
        .confirmation($confirm)
        // Not `.task`: leaving the page must not cancel Widmut half way through the list.
        .onAppear {
            Task {
                await leftovers.refreshIfAppsChanged()
                await catalog.refreshIfStale()
            }
        }
    }

    /// Placeholder tiles while Widmut lists the apps (it takes a few seconds the first time).
    private var skeleton: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], spacing: 14) {
            ForEach(0..<12, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.primaryText.opacity(0.045))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline))
                    .frame(height: 64)
                    .shimmer()
            }
        }
        .accessibilityLabel("Finding your apps")
    }

    private var actionBar: some View {
        SelectionBar(glow: .ember, title: "\(chosen.count) selected · \(chosenBytes.bytesText)",
                     subtitle: chosen.prefix(3).map(\.name).joined(separator: ", ") + (chosen.count > 3 ? "…" : ""),
                     clear: { selected.removeAll() }) {
            Toggle("Personal data too", isOn: $withData).toggleStyle(.switch).controlSize(.small)
                .help("Also remove the app's documents and settings Widmut finds")
            Toggle("Skip Trash", isOn: $permanent).toggleStyle(.switch).controlSize(.small)
                .help("Delete for good instead of moving to the Trash")
            Button("Preview") {
                model.run("Preview uninstall", ["uninstall", "--dry-run"] + flags + names, plan: chosenBytes)
            }
            .buttonStyle(.pillSecondary)
            .help("See every file Widmut would remove, without removing anything")
            Button("Uninstall") { askToUninstall() }.buttonStyle(.pill)
        }
    }

    private var names: [String] { chosen.map(\.uninstall_name) }
    private var flags: [String] { (withData ? ["--with-data"] : []) + (permanent ? ["--permanent"] : []) }

    private func askToUninstall() {
        confirm = .init(title: "Uninstall \(chosen.count) app\(chosen.count == 1 ? "" : "s")?",
                        message: permanent ? "Apps and their leftovers are deleted for good. Widmut shows the full list and asks once more." :
                            "Apps and their leftovers go to the Trash, so you can still restore them. Widmut shows the full list and asks once more.",
                        button: "Uninstall") {
            model.run("Uninstalling", ["uninstall"] + flags + names, plan: chosenBytes) {
                selected.removeAll()
                model.storageDidChange()
                Task {
                    await catalog.load()
                    await leftovers.load()
                }
            }
        }
    }
}

private struct AppTile: View {
    let app: InstalledApp
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        SelectTile(selected: selected, glow: .ember, toggle: toggle) {
            AppIcon(path: app.path, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                Text(app.bytes.map(\.bytesText) ?? "Size unknown").caption().monospacedDigit()
            }
        }
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.selectFile(app.path, inFileViewerRootedAtPath: "") }
            if let id = app.bundle_id { Text(id) }
        }
    }
}

struct SearchField: View {
    @Binding var text: String
    let prompt: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused(focused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Capsule().fill(Theme.primaryText.opacity(0.07)))
        .overlay(Pill().strokeBorder(focused.wrappedValue ? Theme.primaryText.opacity(0.3) : Theme.hairline))
        .help("Search (⌘F)")
    }
}
