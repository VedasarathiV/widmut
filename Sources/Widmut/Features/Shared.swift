import AppKit
import SwiftUI

/// macOS only delivers these patterns on a Force Touch trackpad. Reserve them for meaningful
/// choices and outcomes; ordinary navigation already has visual feedback.
enum Haptics {
    static func selection() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    static func confirmation() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    static func completion() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}

/// The last result of each scan, kept between launches in Widmut's own cache folder (the
/// app's uninstaller removes it). Pages show it at once; the visible page refreshes the result
/// when it is older than `staleAfter`.
enum ResultCache {
    /// Keep the on-screen snapshot responsive, then refresh it in the background soon enough
    /// that cleanup done elsewhere on the Mac does not leave a half-day-old estimate.
    static let staleAfter: TimeInterval = 5 * 60
    static let failedScanRetryAfter: TimeInterval = 45
    static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.widmut.mac")

    static func save(_ data: Data, as key: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent(key), options: .atomic)
    }

    /// The saved output and when it was saved.
    static func load(_ key: String) -> (data: Data, date: Date)? {
        let url = folder.appendingPathComponent(key)
        guard let data = try? Data(contentsOf: url),
              let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
        return (data, date)
    }

    /// The saved result no longer matches the disk (the app removed something itself): it stays
    /// as the last known result but counts as old, so the next launch checks it again.
    static func markStale(_ key: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-staleAfter - 60)],
                                                ofItemAtPath: folder.appendingPathComponent(key).path)
    }

    /// When a scan was last started, kept on disk to avoid repeatedly walking a folder that
    /// consistently times out during app launch.
    static func lastAttempt(_ key: String) -> Date? { load(key + ".attempt")?.date }
    static func noteAttempt(_ key: String) { save(Data(), as: key + ".attempt") }

    static func isStale(_ date: Date?) -> Bool {
        isStale(date, after: staleAfter)
    }

    static func isStale(_ date: Date?, after interval: TimeInterval) -> Bool {
        date.map { Date().timeIntervalSince($0) > interval } ?? true
    }
}

/// Runs a Mole dry run with pipes and keeps the parsed result. The run belongs to the app,
/// not to a page: leaving the page does not stop it, and the result is there on return.
enum LiveReportThrottle {
    static func interval(bufferBytes: Int) -> TimeInterval {
        switch max(0, bufferBytes) {
        case ..<(512 * 1_024): 0.35
        case ..<(2 * 1_024 * 1_024): 0.75
        default: 1.5
        }
    }
}

@MainActor
final class Scan<Report>: ObservableObject {
    @Published private(set) var report: Report?
    /// The output parsed so far, while a scan is running.
    @Published private(set) var live: Report?
    @Published private(set) var scanning = false
    @Published private(set) var error: String?
    /// The section Mole is in and the line it printed last, for live progress.
    @Published private(set) var section = ""
    @Published private(set) var status = ""
    @Published private(set) var startedAt = Date()
    @Published private(set) var finishedAt: Date?
    var onBusyChange: ((Bool) -> Void)?

    private let args: [String]
    private let cacheKey: String

    private let parse: (String) -> Report
    /// Whether a run that exited 1 still printed a whole result (purge: "Dry run incomplete").
    private let usableAfterFailure: ((Report) -> Bool)?
    private let progressFile: URL?
    private var task: Task<Void, Never>?
    /// Bumped by every start and stop: a run only clears the slot when it is still the newest
    /// one, so a finishing scan can never forget the scan that replaced it.
    private var run = 0
    private var buffer = ""
    private var bufferBytes = 0
    private var lastParse = Date.distantPast

    /// `progressFile` is a file Mole rewrites with the path it is scanning (read only).
    init(_ args: [String], progressFile: URL? = nil, usableAfterFailure: ((Report) -> Bool)? = nil,
         parse: @escaping (String) -> Report) {
        self.args = args
        self.progressFile = progressFile
        self.parse = parse
        self.usableAfterFailure = usableAfterFailure
        cacheKey = args.joined(separator: " ")
        // `-scanPreview 1`: every page looks mid-scan, for reviewing the scanning state; Mole never starts.
        scanning = AppModel.reviewMode && UserDefaults.standard.bool(forKey: "scanPreview")
        if let saved = ResultCache.load(cacheKey) {
            report = parse(String(decoding: saved.data, as: UTF8.self))
            finishedAt = saved.date
        }
    }

    /// The current run's result while scanning; a previous cached report never masquerades as
    /// progress from a scan that has not produced any live output yet.
    var current: Report? { scanning ? live : report }

    func startIfNeeded() { if report == nil, error == nil { start() } }

    func start() {
        guard task == nil else { return }
        ResultCache.noteAttempt(cacheKey)
        run += 1
        let current = run
        task = Task {
            await perform(runID: current)
            if run == current { task = nil }
        }
    }

    /// Scans again when there is no result yet or it is old; returns once the scan is done.
    func refreshIfStale() async {
        if let task {
            await task.value
            return
        }
        let lastAttempt = ResultCache.lastAttempt(cacheKey)
        let shouldRefresh = error == nil
            ? ResultCache.isStale(finishedAt) && ResultCache.isStale(lastAttempt)
            : ResultCache.isStale(lastAttempt, after: ResultCache.failedScanRetryAfter)
        guard shouldRefresh else { return }
        start()
        await task?.value
    }

    /// Stops a running scan and keeps the previous result.
    func cancel() {
        guard let activeTask = task else { return }
        run += 1
        task = nil
        activeTask.cancel()
        scanning = false
        live = nil
        section = ""
        status = ""
        onBusyChange?(false)
    }

    /// Adjusts the last result after the app changed something itself (for example trashed items).
    func update(_ change: (inout Report) -> Void) {
        guard var r = report else { return }
        change(&r)
        report = r
        // The adjusted report cannot be saved as Mole's output; the next launch scans again.
        ResultCache.markStale(cacheKey)
    }

    private func perform(runID: Int) async {
        guard runID == run else { return }
        scanning = true
        error = nil
        live = nil
        section = ""
        status = ""
        buffer = ""
        bufferBytes = 0
        lastParse = .distantPast
        startedAt = Date()
        onBusyChange?(true)
        let watcher = progressFile.map { watch($0, runID: runID) }
        defer {
            watcher?.cancel()
            if runID == run {
                scanning = false
                onBusyChange?(false)
            }
        }
        do {
            let data = try await Mole.capture(args) { [weak self] line in
                guard let self, self.run == runID else { return }
                self.ingest(line)
            }
            // Stopped after Mole finished but before this resumed: keep the previous result.
            guard !Task.isCancelled, runID == run else { return }
            report = parse(String(decoding: data, as: UTF8.self))
            finishedAt = Date()
            ResultCache.save(data, as: cacheKey)
        } catch let failure as MoleError where failure.code == 1 && !Task.isCancelled {
            guard runID == run else { return }
            // Mole finished but could not check everything: keep what it found, its warnings included.
            let partial = parse(String(decoding: failure.output, as: UTF8.self))
            if usableAfterFailure?(partial) == true {
                report = partial
                finishedAt = Date()
                ResultCache.save(failure.output, as: cacheKey)
            } else {
                self.error = failure.localizedDescription
            }
        } catch {
            // A stopped scan is not an error; the last good result stays.
            if !Task.isCancelled, runID == run { self.error = error.localizedDescription }
        }
    }

    private func ingest(_ line: String) {
        buffer.append(contentsOf: line)
        buffer.append("\n")
        bufferBytes += line.utf8.count + 1
        let text = TerminalText.visible(line)
        if text.hasPrefix("➤") {
            section = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if progressFile == nil, let first = text.first, "→✓⊙◎".contains(first) {
            // With a progress file, that file alone says where Mole is (no flicker between two sources).
            status = Self.describe(text)
        }
        // Keep small scans lively; parse a large growing report less often to protect UI responsiveness.
        if Date().timeIntervalSince(lastParse) > LiveReportThrottle.interval(bufferBytes: bufferBytes) {
            lastParse = Date()
            live = parse(buffer)
        }
    }

    private func watch(_ url: URL, runID: Int) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                let path = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !path.isEmpty, self?.run == runID {
                    self?.status = (path as NSString).abbreviatingWithTildeInPath
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// "→ User app cache · 38 items, 1.41GB dry" → "User app cache".
    nonisolated static func describe(_ line: String) -> String {
        let body = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "[DRY RUN] ", with: "")
        let name = body.components(separatedBy: " · ").first ?? body
        return name.components(separatedBy: ", ").first ?? name
    }
}

/// "Checked 5 minutes ago" that keeps itself current while the window sits idle.
struct CheckedAgo: View {
    let date: Date

    var body: some View {
        TimelineView(.everyMinute) { context in
            // Seconds would sit stale between minute ticks.
            Text(context.date.timeIntervalSince(date) < 60 ? "Checked just now"
                 : "Checked \(date.formatted(.relative(presentation: .named)))").caption()
        }
    }
}

/// A shared reading of scan state. A failed refresh with cached data explicitly says the old
/// result is still on screen; it never makes that result look newly measured.
struct ScanFreshness: View {
    var scanning = false
    var startedAt: Date?
    var checkedAt: Date?
    var error: String?
    var showUnchecked = false

    var body: some View {
        Group {
            if scanning {
                if let startedAt {
                    ScanningBadge(started: startedAt)
                } else {
                    Label("Checking…", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Glow.blue.color)
                }
            } else if let error {
                HStack(spacing: 6) {
                    Label(checkedAt == nil ? "Unavailable" : "Showing last result",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.danger)
                    if let checkedAt { CheckedAgo(date: checkedAt) }
                }
                .help(error)
            } else if let checkedAt {
                CheckedAgo(date: checkedAt)
            } else if showUnchecked {
                Text("Not checked yet").caption()
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

struct ScanIssueNotice: View {
    let message: String
    let hasPreviousResult: Bool
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.danger).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(hasPreviousResult ? "Refresh failed · showing the last result" : "This check didn’t finish")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.primaryText)
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("Try again", action: retry).buttonStyle(.pillSecondary).controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.danger.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.danger.opacity(0.18)))
        .accessibilityElement(children: .contain)
    }
}

/// The large hero card at the top of every tool page. While Mole scans it shows the total
/// found so far, the section Mole is in and how long it has been running.
struct HeroCard<Actions: View>: View {
    let glow: Glow
    let label: String
    let bytes: Int64?
    /// Shown instead of a byte figure for tools whose result is a count, not a size.
    var headline: String?
    /// The figure is a lower bound (Mole could not size everything): shown as "GB+".
    var atLeast = false
    let detail: String
    var scanning = false
    var progress = ""
    var started = Date()
    /// When the result on screen was found; it may come from an earlier launch.
    var checked: Date?
    var error: String?
    @ViewBuilder var actions: Actions

    var body: some View {
        GlowCard(glow: glow, style: .rim, padding: 26, busy: scanning) {
            VStack(alignment: .leading, spacing: 14) {
                // One fixed-height title row in every state, so the badge never pushes the value down.
                HStack {
                    Text(label).cardTitle()
                    Spacer()
                    ScanFreshness(scanning: scanning, startedAt: started, checkedAt: checked, error: error,
                                  showUnchecked: checked == nil && error == nil)
                        .transition(.blurFade)
                }
                .frame(height: 28)
                HStack(alignment: .bottom, spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        value.frame(minHeight: 84, alignment: .bottomLeading)
                        footnote
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 10) { actions }.fixedSize()
                }
            }
        }
        .frame(minHeight: 216)
        .fixedSize(horizontal: false, vertical: true)
        .animation(Motion.spring, value: scanning)
    }

    @ViewBuilder private var value: some View {
        if let bytes, !(scanning && bytes == 0) {
            MetricValue(value: bytes.metric.value, unit: bytes.metric.unit + (atLeast ? "+" : ""), dot: 7, live: scanning)
        } else if let headline, !scanning, error == nil {
            Text(headline).font(.system(size: 26, weight: .semibold)).foregroundStyle(Theme.primaryText)
        } else if scanning {
            Text("Looking…").font(.system(size: 26, weight: .medium)).shimmer()
        } else if let error {
            Label("Widmut could not finish", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 24, weight: .semibold))
                .symbolRenderingMode(.multicolor)
                .help(error)
        } else {
            Text("Not scanned yet").font(.system(size: 26, weight: .medium))
        }
    }

    @ViewBuilder private var footnote: some View {
        if scanning {
            Text(progress.isEmpty ? "Widmut is starting…" : progress)
                .caption().lineLimit(1).truncationMode(.middle)
                .contentTransition(.opacity)
                .animation(Motion.quick, value: progress)
        } else if let error {
            Text(checked == nil ? error : "Showing the last successful result. \(error)")
                .font(.system(size: 12)).foregroundStyle(Theme.danger).lineLimit(2)
        } else {
            Text(detail).caption().lineLimit(2)
        }
    }
}

/// "Scanning 0:42" with a small spinner.
struct ScanningBadge: View {
    let started: Date

    var body: some View {
        HStack(spacing: 8) {
            PulseDot()
            Text("Scanning")
            Elapsed(since: started)
        }
        .font(.system(size: 11.5, weight: .medium))
        .padding(.horizontal, 11)
        .frame(height: 26)
        .background(Capsule().fill(Theme.surfaceRaised))
        .overlay(Pill().strokeBorder(Theme.primaryText.opacity(0.12)))
        .accessibilityElement(children: .combine)
    }
}

/// Minutes and seconds since a moment, ticking once a second.
struct Elapsed: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { ctx in
            Text(Duration.seconds(max(0, ctx.date.timeIntervalSince(since))).formatted(.time(pattern: .minuteSecond)))
                .monospacedDigit()
        }
    }
}

/// Sections of a dry run as cards in two columns.
struct SectionGrid: View {
    let sections: [ReportSection]
    var glow: Glow = .graphite
    /// Lines Mole words as if already done ("DNS cache refreshed") get hollow bullets: not yet.
    var preview = false

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 18, alignment: .top), GridItem(.flexible(), spacing: 18, alignment: .top)],
                  alignment: .leading, spacing: 18) {
            ForEach(sections) { section in
                GlowCard(glow: glow, style: .plain, padding: 20) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(section.title).cardTitle()
                            Spacer()
                            if section.bytes > 0 {
                                Text(section.bytes.bytesText).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                            }
                        }
                        ForEach(section.items) { item in ReportRow(item: item, preview: preview) }
                    }
                }
                .transition(.blurFade)
            }
        }
        .animation(Motion.spring, value: sections.count)
    }
}

struct ReportRow: View {
    let item: ReportItem
    var preview = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if preview && item.kind == .action {
                    Circle().strokeBorder(dotColor, lineWidth: 1.3)
                } else {
                    Circle().fill(dotColor)
                }
            }
            .frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.system(size: 13)).foregroundStyle(item.kind == .ok ? Theme.secondaryText : Theme.primaryText)
                if !cleanDetail.isEmpty {
                    Text(cleanDetail).font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText).lineLimit(2)
                }
            }
            Spacer()
            switch item.kind {
            case .action:
                if let b = item.bytes, b > 0 { Text(b.bytesText).font(.system(size: 12.5)).monospacedDigit() }
            case .info: Tag(text: "Manual", color: Glow.blue.color).help("Widmut lists this but leaves it to you")
            case .skipped where needsDiskAccess:
                Button("Open Settings") { NSWorkspace.shared.open(Self.fullDiskAccess) }
                    .buttonStyle(.link).font(.system(size: 12, weight: .medium))
                    .help("Privacy & Security → Full Disk Access: turn on Widmut, then scan again")
            case .skipped: Tag(text: "Skipped", color: Theme.warning)
            case .ok: EmptyView()
            }
        }
        .accessibilityElement(children: .combine)
    }

    private static let fullDiskAccess = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    private var needsDiskAccess: Bool { item.detail.contains("Full Disk Access") }

    private var dotColor: Color {
        switch item.kind {
        case .action: Theme.accent
        case .info: Glow.blue.color
        case .skipped: Theme.warning
        case .ok: Theme.primaryText.opacity(0.25)
        }
    }

    /// The size is already shown on the right; keep the rest of Mole's detail.
    private var cleanDetail: String {
        // Mole speaks to terminal users; here the app is the one that needs the access.
        var detail = item.detail.replacingOccurrences(of: "to your terminal", with: "to Widmut")
        // "skipped, grant…": the tag on the right already says skipped.
        if item.kind == .skipped, detail.hasPrefix("skipped, ") {
            detail = String(detail.dropFirst("skipped, ".count))
            detail = detail.prefix(1).uppercased() + detail.dropFirst()
        }
        guard item.kind == .action, let b = item.bytes, b > 0 else { return detail }
        return detail.components(separatedBy: ", ").filter { ByteSize.first(in: $0) == nil }.joined(separator: ", ")
    }
}

struct Notes: View {
    let notes: [String]

    var body: some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").font(.system(size: 12.5)).foregroundStyle(Theme.secondaryText)
                }
            }
        }
    }
}

/// A calm placeholder for empty, loading and failed states, with an optional action.
struct EmptyState: View {
    let symbol: String
    let text: String
    var detail: String = ""
    var actionTitle: String?
    var action: (() -> Void)?
    var glow: Glow = .graphite

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(glow.color.opacity(0.13))
                Circle().strokeBorder(glow.color.opacity(0.26), lineWidth: 1).padding(3)
                Image(systemName: symbol).font(.system(size: 25, weight: .regular)).foregroundStyle(glow.color)
            }
            .frame(width: 54, height: 54)
            .shadow(color: glow.color.opacity(0.12), radius: 9)
            .accessibilityHidden(true)
            Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.primaryText.opacity(0.90))
            if !detail.isEmpty {
                Text(detail).font(.system(size: 12.5)).frame(maxWidth: 440).lineLimit(3)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.pillSecondary).padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(Theme.secondaryText)
        .frame(maxWidth: .infinity, minHeight: 156)
        .transition(.blurFade)
    }
}

/// A checkbox that matches the dark cards. The row that owns it carries the accessibility.
struct CheckDot: View {
    let on: Bool
    var tint: Color = Theme.accent

    var body: some View {
        ZStack {
            Circle().strokeBorder(Theme.primaryText.opacity(on ? 0 : 0.3), lineWidth: 1.5)
            Circle().fill(tint).scaleEffect(on ? 1 : 0.4).opacity(on ? 1 : 0)
            Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(.black)
                .scaleEffect(on ? 1 : 0.5).opacity(on ? 1 : 0)
        }
        .frame(width: 18, height: 18)
        .animation(Motion.quick, value: on)
        .accessibilityHidden(true)
    }
}

/// A selectable tile for grids of apps and files: icon and text on the left, a check on the right.
struct SelectTile<Content: View>: View {
    let selected: Bool
    var glow: Glow = .ember
    let toggle: () -> Void
    @ViewBuilder var content: Content
    @ViewState private var hover = false

    var body: some View {
        Button {
            Haptics.selection()
            toggle()
        } label: {
            HStack(spacing: 12) {
                // One flexible region, so a trailing column inside `content` lines up across tiles.
                HStack(spacing: 12) { content }.frame(maxWidth: .infinity, alignment: .leading)
                CheckDot(on: selected)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(selected ? glow.color.opacity(0.22) : Theme.primaryText.opacity(hover ? 0.08 : 0.045)))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(selected ? glow.color.opacity(0.75) : Theme.hairline))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverLift(1.02)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: selected)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - Floating selection bar

/// A bar that floats over the bottom of the window while something is selected.
struct BottomBar {
    let view: AnyView
}

struct BottomBarKey: PreferenceKey {
    static let defaultValue: BottomBar? = nil
    static func reduce(value: inout BottomBar?, nextValue: () -> BottomBar?) { value = nextValue() ?? value }
}

/// The content of the floating bar: what is selected, a way to clear it, and the actions.
struct SelectionBar<Actions: View>: View {
    let glow: Glow
    let title: String
    var subtitle: String = ""
    let clear: () -> Void
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 14) {
            Button(action: clear) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                    .frame(width: 28, height: 28).background(Circle().fill(Theme.primaryText.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Clear selection (Esc)")
            .accessibilityLabel("Clear selection")
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold)).monospacedDigit()
                    .contentTransition(.numericText())
                if !subtitle.isEmpty { Text(subtitle).caption().lineLimit(1) }
            }
            Spacer(minLength: 12)
            actions
        }
        .padding(.horizontal, 16)
        .frame(height: 68)
        .background {
            ZStack {
                Capsule().fill(Theme.surface)
                Capsule().fill(LinearGradient(colors: [glow.color.opacity(0.18), Color.clear],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .overlay(Pill().strokeBorder(Theme.hairline))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 8)
        .shadow(color: glow.color.opacity(0.12), radius: 20, y: 4)
        .animation(Motion.quick, value: title)
    }
}

extension View {
    /// Shows `bar` floating at the bottom of the window while `shown` is true.
    func bottomBar<Bar: View>(_ shown: Bool, @ViewBuilder bar: () -> Bar) -> some View {
        padding(.bottom, shown ? 84 : 0)
            .preference(key: BottomBarKey.self, value: shown ? BottomBar(view: AnyView(bar())) : nil)
    }
}

// MARK: - Confirmation

/// Asks before a destructive step, in the app's words.
struct ConfirmAction: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let button: String
    let action: () -> Void
}

extension View {
    func confirmation(_ item: Binding<ConfirmAction?>) -> some View {
        alert(item.wrappedValue?.title ?? "", isPresented: Binding(get: { item.wrappedValue != nil },
                                                                     set: { if !$0 { item.wrappedValue = nil } })) {
            Button(item.wrappedValue?.button ?? "OK", role: .destructive) {
                Haptics.confirmation()
                item.wrappedValue?.action()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(item.wrappedValue?.message ?? "")
        }
    }
}

/// Moves files to the Trash and returns the paths that could not be moved.
enum Trash {
    static func move(_ paths: [String]) -> [String] {
        paths.filter { path in
            (try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)) == nil
        }
    }
}
