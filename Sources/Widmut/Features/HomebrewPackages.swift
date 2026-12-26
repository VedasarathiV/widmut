import Foundation
import SwiftUI

struct HomebrewFormula: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let versions: String
    let sizeBytes: Int64?
    var id: String { name }
}

enum HomebrewFormulaCommand {
    static func listArguments() -> [String] { ["list", "--formula", "--versions"] }
    static func sizeArguments() -> [String] { ["info", "--sizes", "--installed", "--formula"] }

    static func autoremoveArguments(dryRun: Bool) -> [String] {
        ["autoremove"] + (dryRun ? ["--dry-run"] : [])
    }

    static func uninstallArguments(_ names: [String], dryRun: Bool) -> [String] {
        guard !names.isEmpty, names.allSatisfy(isSafeFormulaName) else { return [] }
        return ["uninstall"] + (dryRun ? ["--dry-run"] : []) + ["--formula"] + names
    }

    static func isSafeFormulaName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains("..") else { return false }
        return name.range(of: #"^[A-Za-z0-9@][A-Za-z0-9@._+-]*(?:/[A-Za-z0-9@][A-Za-z0-9@._+-]*)*$"#,
                          options: .regularExpression) != nil
    }
}

enum HomebrewFormulaListParser {
    static func parse(_ output: String, sizeOutput: String? = nil) -> [HomebrewFormula] {
        var formulas: [HomebrewFormula] = []
        let sizes = HomebrewFormulaSizeParser.parse(sizeOutput ?? "")
        var seen = Set<String>()
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let name = fields.first, HomebrewFormulaCommand.isSafeFormulaName(name), seen.insert(name).inserted else { continue }
            formulas.append(.init(name: name, versions: fields.dropFirst().joined(separator: " "), sizeBytes: sizes[name]))
        }
        return formulas.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

enum HomebrewFormulaSizeParser {
    /// Homebrew prints full tap names and decimal human sizes. Match by the last component only
    /// when it is unique, so a same-named tap cannot be assigned another tap's footprint.
    static func parse(_ output: String) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        var ambiguous = Set<String>()
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2 else { continue }
            let size: Int64
            let nameFields: ArraySlice<String>
            if let parsed = ByteSize.first(in: fields[fields.count - 1]) {
                size = parsed
                nameFields = fields.dropLast()
            } else if fields.count >= 3,
                      let parsed = ByteSize.first(in: fields.suffix(2).joined(separator: " ")) {
                size = parsed
                nameFields = fields.dropLast(2)
            } else {
                continue
            }
            let fullName = nameFields.joined(separator: " ")
            guard fullName != "Total", HomebrewFormulaCommand.isSafeFormulaName(fullName),
                  let shortName = fullName.split(separator: "/").last.map(String.init) else { continue }
            if sizes[shortName] != nil { ambiguous.insert(shortName) }
            else { sizes[shortName] = size }
        }
        for name in ambiguous { sizes.removeValue(forKey: name) }
        return sizes
    }
}

@MainActor
final class HomebrewFormulaCatalog: ObservableObject {
    @Published private(set) var formulas: [HomebrewFormula] = []
    @Published private(set) var loading = false
    @Published private(set) var loadingSizes = false
    @Published private(set) var error: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var startedAt = Date()
    private static let cacheKey = "homebrew.formula.list"
    private var loadTask: Task<Void, Never>?

    init() {
        if let saved = ResultCache.load(Self.cacheKey),
           let decoded = try? JSONDecoder().decode([HomebrewFormula].self, from: saved.data) {
            formulas = decoded
            checkedAt = saved.date
        }
    }

    static func executableURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        var candidates: [URL] = []
        if let configured = environment["HOMEBREW_BREW_FILE"], configured.hasPrefix("/") {
            candidates.append(URL(fileURLWithPath: configured))
        }
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in paths + ["/opt/homebrew/bin", "/usr/local/bin"] {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("brew")
            if !candidates.contains(candidate) { candidates.append(candidate) }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func load() async {
        if let loadTask { return await loadTask.value }
        let task = Task { await fetch() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func refreshIfStale(force: Bool = false) async {
        let lastAttempt = ResultCache.lastAttempt(Self.cacheKey)
        let shouldRefresh = error == nil
            ? ResultCache.isStale(checkedAt) && ResultCache.isStale(lastAttempt)
            : ResultCache.isStale(lastAttempt, after: ResultCache.failedScanRetryAfter)
        guard force || shouldRefresh else { return }
        await load()
    }

    private func fetch() async {
        loading = true
        startedAt = Date()
        loadingSizes = true
        error = nil
        ResultCache.noteAttempt(Self.cacheKey)
        defer { loading = false; loadingSizes = false }
        guard let brew = Self.executableURL() else {
            error = "Homebrew wasn’t found in the usual install folders or your PATH."
            return
        }
        do {
            let sizeTask = Task.detached(priority: .utility) {
                try? Self.installedSizes(using: brew)
            }
            let listed = try await Task.detached(priority: .utility) {
                try Self.listInstalled(using: brew)
            }.value
            formulas = listed
            checkedAt = Date()
            if let data = try? JSONEncoder().encode(listed) { ResultCache.save(data, as: Self.cacheKey) }
            if let sizes = await sizeTask.value {
                let measured = listed.map { formula in
                    HomebrewFormula(name: formula.name, versions: formula.versions, sizeBytes: sizes[formula.name])
                }
                formulas = measured
                if let data = try? JSONEncoder().encode(measured) { ResultCache.save(data, as: Self.cacheKey) }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated private static func listInstalled(using brew: URL) throws -> [HomebrewFormula] {
        HomebrewFormulaListParser.parse(try output(using: brew, arguments: HomebrewFormulaCommand.listArguments()))
    }

    nonisolated private static func installedSizes(using brew: URL) throws -> [String: Int64] {
        HomebrewFormulaSizeParser.parse(try output(using: brew, arguments: HomebrewFormulaCommand.sizeArguments()))
    }

    nonisolated private static func output(using brew: URL, arguments: [String]) throws -> String {
        do {
            return try BoundedProcessRunner.capture(brew, arguments: arguments, timeout: 45)
        } catch {
            throw HomebrewFormulaCatalogError.listFailed
        }
    }
}

private enum HomebrewFormulaCatalogError: LocalizedError {
    case listFailed
    var errorDescription: String? { "Homebrew couldn’t return its installed formula list." }
}

struct HomebrewPackagesView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var catalog: HomebrewFormulaCatalog
    @ViewState private var query = ""
    @ViewState private var selected = Set<String>()
    @FocusState private var searchFocused: Bool
    @ViewState private var confirm: ConfirmAction?

    private var visible: [HomebrewFormula] {
        catalog.formulas.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }
    private var chosen: [String] { catalog.formulas.filter { selected.contains($0.name) }.map(\.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                SearchField(text: $query, prompt: catalog.formulas.isEmpty ? "Search Homebrew packages" : "Search \(catalog.formulas.count) formulae",
                            focused: $searchFocused)
                ScanFreshness(scanning: catalog.loading, startedAt: catalog.startedAt,
                              checkedAt: catalog.checkedAt, error: catalog.error,
                              showUnchecked: catalog.formulas.isEmpty)
                CircleIconButton(symbol: "arrow.clockwise", help: "Reload Homebrew packages") {
                    Task { await catalog.refreshIfStale(force: true) }
                }
                .disabled(catalog.loading)
            }

            if HomebrewFormulaCatalog.executableURL() != nil {
                autoremoveCard
            }

            if let error = catalog.error, !catalog.formulas.isEmpty {
                ScanIssueNotice(message: error, hasPreviousResult: catalog.checkedAt != nil) {
                    Task { await catalog.refreshIfStale(force: true) }
                }
            }

            if catalog.formulas.isEmpty {
                if let error = catalog.error {
                    EmptyState(symbol: "shippingbox", text: "Homebrew packages aren’t available", detail: error,
                               actionTitle: "Try again") { Task { await catalog.refreshIfStale(force: true) } }
                } else if catalog.loading {
                    packageSkeleton
                } else {
                    EmptyState(symbol: "shippingbox", text: "No Homebrew formulae found",
                               detail: "Widmut lists command-line packages installed with Homebrew. Apps installed as casks stay in Apps.",
                               actionTitle: "Refresh package list") { Task { await catalog.refreshIfStale(force: true) } }
                }
            } else if visible.isEmpty {
                EmptyState(symbol: "magnifyingglass", text: "No package matches “\(query)”.", actionTitle: "Clear search") { query = "" }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 225), spacing: 14)], spacing: 12) {
                    ForEach(visible) { formula in formulaTile(formula) }
                }
                Text("Sizes come from Homebrew’s installed formula inventory. Removing a formula may also remove unused dependencies, so the Mac’s actual free-space change can differ.")
                    .caption().fixedSize(horizontal: false, vertical: true)
            }
        }
        .bottomBar(!selected.isEmpty) { actionBar }
        .confirmation($confirm)
        .onAppear { Task { await catalog.refreshIfStale() } }
    }

    private var packageSkeleton: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 225), spacing: 14)], spacing: 12) {
            ForEach(0..<12, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.primaryText.opacity(0.045))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline))
                    .frame(height: 72).shimmer()
            }
        }
        .accessibilityLabel("Finding Homebrew packages")
    }

    private var autoremoveCard: some View {
        GlowCard(glow: .sage, style: .plain, padding: 15) {
            HStack(spacing: 12) {
                Image(systemName: "shippingbox.and.arrow.backward.fill")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.accent)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Theme.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Unused dependencies").font(.system(size: 12.5, weight: .semibold))
                    Text("Ask Homebrew which dependency-only formulae are no longer needed.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Preview") { runAutoremove(dryRun: true) }
                    .buttonStyle(.pillSecondary)
                    .help("List Homebrew dependencies it could remove, without changing anything")
                Button("Remove") { askToAutoremove() }
                    .buttonStyle(.pill)
                    .help("Ask Homebrew to remove dependency-only formulae it no longer needs")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func runAutoremove(dryRun: Bool) {
        guard let brew = HomebrewFormulaCatalog.executableURL() else { return }
        model.runExternal(dryRun ? "Preview unused Homebrew dependencies" : "Removing unused Homebrew dependencies",
                          executable: brew, args: HomebrewFormulaCommand.autoremoveArguments(dryRun: dryRun)) {
            if !dryRun {
                model.storageDidChange()
                Task { await catalog.refreshIfStale(force: true) }
            }
        }
    }

    private func askToAutoremove() {
        confirm = .init(
            title: "Remove unused Homebrew dependencies?",
            message: "Homebrew will remove formulae it marked as dependencies and no longer needs for installed packages. Software built outside Homebrew may still rely on them. Preview the list first; you can reinstall a formula later with Homebrew.",
            button: "Remove unused dependencies"
        ) {
            runAutoremove(dryRun: false)
        }
    }

    private func formulaTile(_ formula: HomebrewFormula) -> some View {
        let isSelected = selected.contains(formula.name)
        return Button {
            Haptics.selection()
            if isSelected { selected.remove(formula.name) } else { selected.insert(formula.name) }
        } label: {
            GlowCard(glow: isSelected ? .ember : .graphite, style: isSelected ? .rim : .plain, padding: 14) {
                HStack(spacing: 10) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "shippingbox")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(isSelected ? Theme.accent : Theme.secondaryText)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(formula.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        HStack(spacing: 8) {
                            Text(formula.versions.isEmpty ? "Installed with Homebrew" : formula.versions)
                                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.tertiaryText).lineLimit(1)
                            Spacer(minLength: 2)
                            if let size = formula.sizeBytes {
                                Text(size.bytesText).font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Theme.accent).lineLimit(1)
                            } else if catalog.loadingSizes {
                                ProgressView().controlSize(.mini).tint(Theme.secondaryText)
                                    .accessibilityLabel("Measuring installed size")
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(formula.name), \(formula.versions.isEmpty ? "installed" : formula.versions)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var actionBar: some View {
        SelectionBar(glow: .ember, title: "\(chosen.count) package\(chosen.count == 1 ? "" : "s") selected",
                     subtitle: chosen.prefix(3).joined(separator: ", ") + (chosen.count > 3 ? "…" : ""),
                     clear: { selected.removeAll() }) {
            Button("Preview") {
                guard let brew = HomebrewFormulaCatalog.executableURL() else { return }
                let args = HomebrewFormulaCommand.uninstallArguments(chosen, dryRun: true)
                guard !args.isEmpty else { return }
                model.runExternal("Preview Homebrew removal", executable: brew, args: args)
            }
            .buttonStyle(.pillSecondary)
            .help("Ask Homebrew what it would remove without changing packages")
            .disabled(HomebrewFormulaCatalog.executableURL() == nil)
            Button("Uninstall") { askToUninstall() }.buttonStyle(.pill)
                .disabled(HomebrewFormulaCatalog.executableURL() == nil)
        }
    }

    private func askToUninstall() {
        guard !chosen.isEmpty, let brew = HomebrewFormulaCatalog.executableURL() else { return }
        let names = chosen.joined(separator: ", ")
        confirm = .init(
            title: "Uninstall \(chosen.count) Homebrew package\(chosen.count == 1 ? "" : "s")?",
            message: "Homebrew will remove \(names). Widmut won’t bypass Homebrew’s dependency checks or use force removal. Homebrew can refuse if installed packages still depend on your selection. Preview first to see what Homebrew plans to remove.",
            button: "Uninstall packages"
        ) {
            let args = HomebrewFormulaCommand.uninstallArguments(chosen, dryRun: false)
            guard !args.isEmpty else { return }
            model.runExternal("Uninstalling Homebrew packages", executable: brew, args: args) {
                selected.removeAll()
                model.storageDidChange()
                Task { await catalog.refreshIfStale(force: true) }
            }
        }
    }
}
