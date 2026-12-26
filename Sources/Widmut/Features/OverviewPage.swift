import SwiftUI

/// Streams system vitals while a Widmut window or menu-bar surface is visible.
@MainActor
final class StatusMonitor: ObservableObject {
    static let historyLength = 32

    @Published var status: SystemStatus?
    @Published var pressure: MemoryPressure?
    /// One physical disk snapshot shared by every storage surface; never combine it with
    /// Mole's independently rounded or cached `used` total in the same card.
    @Published private(set) var diskMetrics = AccurateDiskMetrics.current()
    @Published var failed: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var cpuHighFor: TimeInterval = 0
    /// Fixed-length histories (oldest first), so the sparks keep the same bar width from the start.
    @Published var rxHistory = Array(repeating: 0.0, count: historyLength)
    private var task: Task<Void, Never>?
    private var diskRefreshTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var startedAt = Date()
    private var cpuHighSince: Date?

    /// True only after the current stream has produced data. A cached reading is never labelled live.
    var isLive: Bool { task != nil && failed == nil && (checkedAt.map { $0 >= startedAt } ?? false) }

    /// The bundled status collector needs one follow-up sample before its process list is populated.
    var isCollectingProcessReadings: Bool {
        guard isLive, status?.top_processes?.isEmpty != false else { return false }
        return Date().timeIntervalSince(startedAt) < 8
    }

    func start() {
        startDiskRefresh()
        guard task == nil else { return }
        startedAt = Date()
        failed = nil
        task = Task { [weak self] in
            do {
                _ = try await Mole.capture(["status", "--watch", "--interval", "2s"]) { line in self?.ingest(line) }
                if !Task.isCancelled { self?.failed = "The live status stream ended unexpectedly." }
            } catch {
                if !Task.isCancelled { self?.failed = error.localizedDescription }
            }
            // A stopped stream was already replaced or cleared by stop(); only a stream that
            // ended on its own clears the slot, so a quick restart is never forgotten.
            if !Task.isCancelled {
                self?.watchdogTask?.cancel()
                self?.watchdogTask = nil
                self?.task = nil
            }
        }
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                let lastUpdate = self.checkedAt.flatMap { $0 >= self.startedAt ? $0 : nil } ?? self.startedAt
                guard Date().timeIntervalSince(lastUpdate) > 12 else { continue }
                self.failed = self.checkedAt == nil
                    ? "The live system status hasn’t produced a readable update yet."
                    : "Live system status stopped updating. The readings on screen may be out of date."
                self.stopStatusStream()
                return
            }
        }
    }

    func stop() {
        stopStatusStream()
        diskRefreshTask?.cancel()
        diskRefreshTask = nil
    }

    private func stopStatusStream() {
        task?.cancel()
        task = nil
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    /// Disk capacity comes from one lightweight filesystem query, independently of Mole's
    /// status stream. Refresh while any Widmut surface is visible, even if status stalls.
    private func startDiskRefresh() {
        guard diskRefreshTask == nil else { return }
        diskMetrics = AccurateDiskMetrics.current()
        diskRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard let self else { return }
                self.diskMetrics = AccurateDiskMetrics.current()
            }
        }
    }

    /// The overview and the menu bar card share one stream: it runs while either is on screen.
    /// A set, so an unpaired appear never keeps it running.
    private var owners = Set<String>()
    func acquire(_ owner: String) {
        owners.insert(owner)
        start()
    }

    func release(_ owner: String) {
        owners.remove(owner)
        if owners.isEmpty { stop() }
    }

    private func ingest(_ line: String) {
        guard let data = line.data(using: .utf8),
              let s = try? JSONDecoder().decode(SystemStatus.self, from: data) else { return }
        status = s
        checkedAt = Date()
        failed = nil
        pressure = MemoryPressure.now
        if (s.cpu?.usage ?? 0) >= 85 {
            if cpuHighSince == nil { cpuHighSince = Date() }
            cpuHighFor = Date().timeIntervalSince(cpuHighSince ?? Date())
        } else {
            cpuHighSince = nil
            cpuHighFor = 0
        }
        let rates = (s.network ?? []).compactMap(\.rx_rate_mbs)
        if !rates.isEmpty {
            let rx = rates.reduce(0, +)
            rxHistory = Array((rxHistory + [rx]).suffix(Self.historyLength))
        }
    }
}

/// What macOS itself says about memory: the number that matters, not how full RAM looks.
enum MemoryPressure: Int32 {
    case normal = 1, warning = 2, critical = 4

    static var now: MemoryPressure? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return nil }
        return MemoryPressure(rawValue: level)
    }

    var label: String {
        switch self {
        case .normal: "Normal"
        case .warning: "High"
        case .critical: "Critical"
        }
    }

    var color: Color {
        switch self {
        case .normal: Theme.accent
        case .warning: Theme.warning
        case .critical: Theme.danger
        }
    }
}

struct OverviewPage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var monitor: StatusMonitor
    @AppStorage("welcome.dismissed") private var welcomeDismissed = false

    var body: some View {
        let s = monitor.status
        VStack(alignment: .leading, spacing: 18) {
            if !welcomeDismissed && !AppModel.reviewMode { welcomeCard.unredacted() }

            HStack(alignment: .top, spacing: 14) {
                diskCard(s)
                    .frame(maxWidth: .infinity)
                conditionCard(s)
                    .frame(width: 270)
            }

            if !model.proactive.alerts.isEmpty {
                VStack(spacing: 8) {
                    ForEach(model.proactive.alerts) { alert in
                        GlowCard(glow: alert.isWarning ? .ember : .sage, style: .rim, padding: 14) {
                            HStack(spacing: 12) {
                                Image(systemName: alert.symbol)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(alert.isWarning ? Theme.warning : Theme.success)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(alert.title).font(.system(size: 13.5, weight: .semibold))
                                    Text(alert.detail).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                                }
                                Spacer()
                                Button("Review") { model.page = alert.targetPage }.buttonStyle(.pill)
                                CircleIconButton(symbol: "xmark", help: "Dismiss alert") {
                                    model.proactive.dismiss(alert.id)
                                }
                            }
                        }
                    }
                }
            }

            MacCheckupCard(monitor: monitor)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], alignment: .leading, spacing: 14) {
                cpuCard(s)
                memoryCard(s)
                batteryCard(s)
                networkCard
            }

            HStack(alignment: .top, spacing: 14) {
                processesCard(s).frame(maxWidth: .infinity)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ScanQuickAction(title: "Caches and logs", scan: model.clean, glow: .magenta, bytes: \.total, liveBytes: \.bytes) {
                        model.page = .cleanup
                    }
                    LeftoversQuickAction(store: model.leftovers) { model.page = .uninstall }
                    AIQuickAction(store: model.localAI) { model.page = .models }
                    AutoCleanupQuickAction(scheduler: model.autoCleanup) {
                        model.page = .settings
                        model.settingsScrollTarget = "settings.scheduledCleanup"
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .redacted(reason: s == nil && monitor.failed == nil ? .placeholder : [])
        .overlay {
            if let failed = monitor.failed {
                EmptyState(symbol: "waveform.path.ecg", text: "Live status stopped", detail: failed,
                           actionTitle: "Restart") { monitor.start() }
                    .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.background.opacity(0.97)))
            }
        }
        .onAppear { monitor.acquire("overview") }
        .onDisappear { monitor.release("overview") }
    }

    private func diskCard(_ s: SystemStatus?) -> some View {
        let metrics = monitor.diskMetrics
        let total = max(metrics.totalBytes, 1)
        let free = metrics.physicalFreeBytes
        let used = min(max(Double(metrics.usedBytes) / Double(total), 0), 1)
        let freePercent = metrics.isAvailable ? Int((100 * Double(free) / Double(total)).rounded()) : nil
        let low = freePercent.map { $0 <= 10 } ?? false
        let tight = freePercent.map { $0 <= 20 } ?? false
        let stateColor = low ? Theme.danger : tight ? Theme.warning : Glow.blue.color
        let stateTitle = !metrics.isAvailable ? "Unavailable" : low ? "Almost full" : tight ? "Getting tight" : "Room to work"
        let stateDetail = !metrics.isAvailable
            ? "macOS did not return complete disk-capacity readings."
            : metrics.purgeableBytes > 10_000_000
            ? "\(freePercent ?? 0)% physical free • +\(metrics.purgeableBytes.bytesText) macOS purgeable"
            : "\(freePercent ?? 0)% physical free of \(metrics.totalBytes.bytesText)"

        return Button {
            withAnimation(Motion.page) { model.page = .recovery }
        } label: {
            GlowCard(glow: low ? .ember : .blue, style: .rim, minHeight: 218) {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Storage").cardTitle()
                        Spacer()
                        Tag(text: stateTitle, color: stateColor)
                        if metrics.purgeableBytes > 0 {
                            Tag(text: "\(metrics.purgeableBytes.bytesText) purgeable")
                                .help("macOS can reclaim this space when needed. Purgeable space may overlap with available storage.")
                        }
                    }
                    Spacer()
                    if metrics.isAvailable {
                        MetricValue(value: free.metric.value, unit: free.metric.unit + " free", dot: 7, live: true)
                    } else {
                        MetricValue(value: "—", unit: "Unavailable", dot: 7, live: true)
                    }
                    Text(stateDetail).caption().lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if metrics.isAvailable {
                        DotMeter(value: used, count: 48, color: stateColor)
                        HStack {
                            Text("\(metrics.usedBytes.bytesText) used").caption()
                            Spacer()
                            Text("\(metrics.totalBytes.bytesText) total").caption()
                        }
                    }
                    HStack {
                        Spacer()
                        Label("Make a space plan", systemImage: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .hoverLift()
        .accessibilityLabel("Storage: \(free.bytesText) free of \(metrics.totalBytes.bytesText)")
        .accessibilityHint("Opens the storage map and cleanup suggestions")
    }

    private var welcomeCard: some View {
        GlowCard(glow: .ember, style: .rim, padding: 16) {
            HStack(spacing: 12) {
                Image(systemName: "sparkle")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.accent)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Theme.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 3) {
                    Text("A clearer view of your Mac").font(.system(size: 13, weight: .semibold))
                    Text("Start with a read-only space plan. You stay in control of every change.")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                }
                Spacer()
                Button { openFirstRunPage(.recovery) } label: { Label("Make a space plan", systemImage: "arrow.right") }
                    .buttonStyle(.pill)
                CircleIconButton(symbol: "xmark", help: "Dismiss welcome") {
                    withAnimation(Motion.quick) { welcomeDismissed = true }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func openFirstRunPage(_ page: Page) {
        welcomeDismissed = true
        withAnimation(Motion.page) { model.page = page }
    }

    private func conditionCard(_ s: SystemStatus?) -> some View {
        let findings = MacDiagnostics.findings(status: s, pressure: monitor.pressure, cpuHighFor: monitor.cpuHighFor,
                                               diskMetrics: monitor.diskMetrics)
        let available: [String] = [
            monitor.diskMetrics.isAvailable ? "storage" : nil,
            s?.cpu == nil ? nil : "CPU",
            monitor.pressure == nil ? nil : "memory pressure"
        ].compactMap { $0 }
        let missing: [String] = [
            monitor.diskMetrics.isAvailable ? nil : "storage",
            s?.cpu == nil ? "CPU" : nil,
            monitor.pressure == nil ? "memory pressure" : nil
        ].compactMap { $0 }

        return GlowCard(glow: .graphite, style: .plain, minHeight: 218) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("System condition").cardTitle()
                    Spacer()
                    if s == nil {
                        Tag(text: "Waiting", color: Theme.tertiaryText)
                    } else if findings.contains(where: { $0.severity == .urgent }) {
                        Tag(text: "Needs attention", color: Theme.danger)
                    } else if !findings.isEmpty {
                        Tag(text: "Review", color: Theme.warning)
                    } else if available.isEmpty {
                        Tag(text: "Unavailable", color: Theme.tertiaryText)
                    } else {
                        Tag(text: "No active warnings", color: Theme.success)
                    }
                }

                if s == nil {
                    Text("Waiting for the first live reading from macOS.")
                        .caption().fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                } else if let finding = findings.first {
                    Label(finding.title, systemImage: finding.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(finding.tint)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(finding.detail).caption().lineLimit(5).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                } else if available.isEmpty {
                    Text("Widmut has not received enough system readings to assess this Mac yet.")
                        .caption().fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                } else {
                    Text("No active warnings in the readings available now.")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.primaryText)
                    Text("Monitoring \(available.joined(separator: ", ")).")
                        .caption().fixedSize(horizontal: false, vertical: true)
                    if !missing.isEmpty {
                        Text("Not reported: \(missing.joined(separator: ", ")).")
                            .font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
                    }
                    Spacer(minLength: 0)
                }
                Label(monitor.isLive ? "Live monitoring" : "Last available reading", systemImage: monitor.isLive ? "waveform" : "clock")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(monitor.isLive ? Theme.success : Theme.tertiaryText)
            }
        }
    }

    private func cpuCard(_ s: SystemStatus?) -> some View {
        GlowCard(glow: .violet, style: .core, padding: 16, minHeight: 158) {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text("CPU").cardTitle(); Spacer(); Text(s?.hardware?.cpu_model ?? "").caption().lineLimit(1) }
                if let cpu = s?.cpu {
                    MetricValue(value: String(format: "%.0f", cpu.usage), unit: "%", dot: 4.5, live: true)
                    if let cores = cpu.per_core, !cores.isEmpty {
                        BarSpark(values: cores, color: Theme.accent, maxValue: 100)
                            .frame(height: 28)
                    }
                    let details = [
                        cpu.load1.map { String(format: "Load %.2f", $0) },
                        s?.procs.map { "\($0) processes" }
                    ].compactMap { $0 }.joined(separator: " · ")
                    Text(details.isEmpty ? "Additional CPU readings unavailable" : details).caption()
                } else {
                    Text("—").font(.system(size: 24, weight: .medium)).foregroundStyle(Theme.tertiaryText)
                    Text("CPU readings unavailable").caption()
                }
            }
        }
    }

    private func memoryCard(_ s: SystemStatus?) -> some View {
        let m = s?.memory
        return GlowCard(glow: .magenta, style: .rim, padding: 16, minHeight: 158) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Memory").cardTitle()
                    Spacer()
                    if let p = monitor.pressure, p != .normal { Tag(text: "Pressure \(p.label.lowercased())", color: p.color) }
                }
                if let m {
                    MetricValue(value: String(format: "%.0f", m.used_percent), unit: "%", dot: 4.5, live: true)
                    DotMeter(value: min(1, max(0, m.used_percent / 100)), count: 22)
                    Text("\(m.used.bytesText) of \(m.total.bytesText)").caption()
                } else {
                    Text("—").font(.system(size: 24, weight: .medium)).foregroundStyle(Theme.tertiaryText)
                    Text("Memory readings unavailable").caption()
                }
            }
        }
    }

    private func batteryCard(_ s: SystemStatus?) -> some View {
        let b = s?.batteries?.first
        return GlowCard(glow: .ember, style: .core, padding: 16, minHeight: 158) {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text("Battery").cardTitle(); Spacer(); if let st = b?.status { Tag(text: st) } }
                if let b {
                    MetricValue(value: b.percent.map { String(format: "%.0f", $0) } ?? "—", unit: b.percent == nil ? "Unavailable" : "%", dot: 4.5, live: true)
                    Text([b.health, b.cycle_count.map { "\($0) cycles" }].compactMap { $0 }.joined(separator: " · ")).caption()
                        .lineLimit(1)
                } else {
                    Image(systemName: "powerplug").font(.system(size: 30, weight: .light))
                    Text(s == nil ? "–" : "No battery, on power").caption()
                }
                if let w = s?.thermal?.system_power, w > 0 { Text(String(format: "Drawing %.1f W", w)).caption() }
            }
        }
    }

    private var networkCard: some View {
        let s = monitor.status
        let rxRates = (s?.network ?? []).compactMap(\.rx_rate_mbs)
        let txRates = (s?.network ?? []).compactMap(\.tx_rate_mbs)
        let rx = rxRates.isEmpty ? nil : rxRates.reduce(0, +)
        let tx = txRates.isEmpty ? nil : txRates.reduce(0, +)
        return GlowCard(glow: .graphite, style: .core, padding: 16, minHeight: 158) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Network").cardTitle()
                if let rx {
                    MetricValue(value: String(format: "%.1f", rx), unit: "MB/s in", dot: 4.5, live: true)
                    if !monitor.rxHistory.isEmpty {
                        BarSpark(values: monitor.rxHistory, color: Theme.accent, maxValue: max(monitor.rxHistory.max() ?? 0, 1))
                            .frame(height: 28)
                    }
                    Text(tx.map { String(format: "%.2f MB/s out", $0) } ?? "Outbound rate unavailable").caption()
                } else {
                    Text("—").font(.system(size: 24, weight: .medium)).foregroundStyle(Theme.tertiaryText)
                    Text("Network readings unavailable").caption()
                }
            }
        }
    }

    private func processesCard(_ s: SystemStatus?) -> some View {
        GlowCard(glow: .graphite, style: .plain) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Busiest processes").cardTitle()
                    Spacer()
                    Text(s?.uptime.map { "Up \($0)" } ?? "").caption()
                }
                if monitor.isCollectingProcessReadings {
                    Text("Collecting process readings…").caption().shimmer()
                } else if let processes = s?.top_processes {
                    if processes.isEmpty {
                        Text("No process readings were returned.").caption()
                    } else {
                        ForEach(processes) { p in
                            HStack {
                                Text(p.name).font(.system(size: 13)).lineLimit(1)
                                Spacer()
                                DotMeter(value: min(p.cpu / 100, 1), count: 16, color: p.cpu > 80 ? Theme.warning : Theme.accent)
                                Text(String(format: "%.0f%%", p.cpu)).font(.system(size: 12)).monospacedDigit()
                                    .foregroundStyle(Theme.secondaryText).frame(width: 46, alignment: .trailing)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                } else {
                    Text("Process readings unavailable.").caption()
                }
            }
        }
    }
}

/// A shortcut card to a tool page that shows the tool's latest number.
struct QuickAction: View {
    let title: String
    let value: String
    var detail = ""
    var busy = false
    let glow: Glow
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            GlowCard(glow: glow, style: .core, padding: 16) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).caption()
                        HStack(spacing: 8) {
                            Text(value).font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.primaryText)
                                .monospacedDigit().contentTransition(.numericText())
                            if busy { PulseDot() }
                        }
                        if !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(Theme.tertiaryText).lineLimit(1) }
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.onAccent)
                        .frame(width: 32, height: 32).background(Circle().fill(Theme.accent))
                }
                .frame(maxHeight: .infinity)
            }
        }
        .buttonStyle(.plain)
        .hoverLift()
        .animation(Motion.quick, value: value)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// A quick action backed by a Mole dry run: the last result, live progress, or an invitation.
struct ScanQuickAction<Report>: View {
    let title: String
    @ObservedObject var scan: Scan<Report>
    let glow: Glow
    /// The finished figure, and the running one while Mole scans (they differ for Clean).
    let bytes: KeyPath<Report, Int64>
    var liveBytes: KeyPath<Report, Int64>?
    let action: () -> Void

    var body: some View {
        QuickAction(title: title, value: value, detail: detail, busy: scan.scanning, glow: glow, action: action)
    }

    private var value: String {
        if scan.scanning, let live = scan.live { return live[keyPath: liveBytes ?? bytes].bytesText }
        if scan.scanning, let previous = scan.report { return previous[keyPath: bytes].bytesText }
        if scan.scanning { return "Scanning…" }
        if let r = scan.report { return r[keyPath: bytes].bytesText }
        return scan.error == nil ? "Check now" : "Try again"
    }

    private var detail: String {
        if scan.scanning, scan.live != nil { return "Found so far in this scan" }
        if scan.scanning, scan.report != nil { return "Refreshing · showing the last result" }
        if scan.scanning { return "Checking cleanup categories" }
        if scan.error != nil, scan.report != nil { return "Refresh failed · showing the last result" }
        if scan.error != nil { return "Check failed · tap to retry" }
        if let at = scan.finishedAt { return "Checked \(at.formatted(.relative(presentation: .named)))" }
        return "Scan to see what Widmut can free"
    }
}

struct LeftoversQuickAction: View {
    @ObservedObject var store: LeftoverStore
    let action: () -> Void

    var body: some View {
        let all = store.leftovers ?? []
        let value: String
        let detail: String
        if store.leftovers == nil {
            value = store.scanning ? "Checking…" : store.error == nil ? "Open to check" : "Unavailable"
            detail = store.error == nil ? "Find safe files from removed apps" : "Scan couldn’t verify this safely"
        } else if store.error != nil {
            value = "Needs retry"
            detail = "Refresh failed · last result shown"
        } else {
            value = all.isEmpty ? "None" : all.map(\.bytes).reduce(0, +).bytesText
            detail = "\(all.count) bundle\(all.count == 1 ? "" : "s") left behind"
        }
        return QuickAction(title: "Leftovers of removed apps",
                           value: value, detail: detail,
                           busy: store.scanning, glow: .ember, action: action)
    }
}

struct AIQuickAction: View {
    @ObservedObject var store: LocalAIStore
    let action: () -> Void
    @ViewState private var appleStorage: AppleIntelligence.StorageSnapshot?
    @ViewState private var checkedAppleStorage = false

    var body: some View {
        let knownLocalSizes = store.models.compactMap(\.size)
        let localBytes = knownLocalSizes.reduce(Int64(0), +)
        let localSizeIncomplete = knownLocalSizes.count < store.models.count
        let localInventoryIncomplete = store.lastChecked == nil || !store.ollamaOnline || !store.lmStudioOnline
        let appleBytes = appleStorage?.bytes
        let checking = !checkedAppleStorage || store.scanning
        let partial = localSizeIncomplete || localInventoryIncomplete || appleBytes == nil
        let value: String
        if checking {
            value = "Checking…"
        } else if let appleBytes {
            let total = appleBytes + localBytes
            value = total == 0 && !partial ? "None found" : total == 0 ? "Partial inventory" : total.bytesText + (partial ? "+" : "")
        } else if localBytes > 0 {
            value = localBytes.bytesText + "+"
        } else {
            value = "Size unavailable"
        }
        let detail: String
        if checking {
            detail = "Checking Apple and local models"
        } else if appleBytes == nil {
            detail = localBytes > 0 ? "Local model storage only · Apple size unavailable" : "Apple or local model size unavailable"
        } else if partial {
            detail = "Partial total · some model data wasn’t reported"
        } else {
            detail = value == "None found" ? "No downloaded Apple or local models found" : "Apple and local model storage · review"
        }
        return QuickAction(title: "AI models",
                           value: value,
                           detail: detail,
                           busy: checking,
                           glow: .ember, action: action)
            .task {
                guard !AppModel.reviewMode else {
                    checkedAppleStorage = true
                    return
                }
                await store.refreshIfStale()
                if !checkedAppleStorage {
                    appleStorage = await AppleIntelligence.storageSnapshot(timeout: 12)
                    checkedAppleStorage = true
                }
            }
    }
}

struct AutoCleanupQuickAction: View {
    @ObservedObject var scheduler: AutoCleanupScheduler
    let action: () -> Void

    var body: some View {
        QuickAction(title: "Scheduled cleanup", value: scheduler.enabled ? "On" : "Off",
                    detail: detail, glow: scheduler.enabled ? .magenta : .sage, action: action)
            .help(scheduler.enabled ? "Manage scheduled safe cleanup" : "Set up scheduled safe cleanup")
    }

    private var detail: String {
        if scheduler.enabled {
            return "\(scheduler.configuredCacheCount) cache group\(scheduler.configuredCacheCount == 1 ? "" : "s") · manage"
        }
        return scheduler.configuredCacheCount == 0
            ? "Choose caches and set a schedule"
            : "\(scheduler.configuredCacheCount) cache group\(scheduler.configuredCacheCount == 1 ? "" : "s") selected · finish setup"
    }
}
