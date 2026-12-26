import SwiftUI

/// A small, read-only starting point for people who know they need space but not which tool to
/// open. The two estimates stay separate because the storage overview can include the same cache
/// directories that appear in the cleanup report.
struct SpaceRecoveryPage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var monitor: StatusMonitor
    @ObservedObject var clean: Scan<SectionReport>
    @ObservedObject var map: DiskMap
    @ObservedObject var apps: AppCatalog
    @ViewState private var showDeveloperStorage = false
    @ViewState private var showLargeApps = false

    private var safeStorageItems: [AnalyzeResult.Entry] {
        SpaceRecoveryReview.cleanableInsights(in: map.result, home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    private var largestStorageItem: AnalyzeResult.Entry? { safeStorageItems.first }
    private var largestApps: [InstalledApp] { SpaceRecoveryReview.largestApps(apps.apps) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            storageSnapshot

            HStack(alignment: .top, spacing: 16) {
                cleanupOption
                storageOption
            }

            developerStorageSection
            accuracyNote
            largeAppsSection
            moreWaysToReview
        }
        .task {
            monitor.acquire("space-recovery")
            // Demo and snapshot modes must stay read-only and must not launch scans just because
            // this page was added to the tour.
            guard !AppModel.reviewMode else { return }
            // The Storage page may have been left inside a folder. Start this plan from the
            // whole-Mac overview so its summary always matches the detailed review destination.
            if map.current != nil { map.jump(to: nil) }
            if map.result == nil, !map.loading, map.error == nil { map.show() }
            async let cleanup: Void = clean.refreshIfStale()
            async let storage: Void = map.refreshIfStale()
            _ = await (cleanup, storage)
        }
        .onDisappear { monitor.release("space-recovery") }
    }

    private var storageSnapshot: some View {
        let disk = monitor.diskMetrics
        let used = disk.isAvailable
            ? min(max(Double(disk.usedBytes) / Double(max(disk.totalBytes, 1)), 0), 1) : 0

        return GlowCard(glow: .blue, style: .rim, padding: 22) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 22) {
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(Glow.blue.color)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(Glow.blue.color.opacity(0.12)))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 9) {
                            Text("A clear plan to make room").font(.system(size: 17, weight: .semibold))
                            Tag(text: "Read-only scan", color: Glow.blue.color)
                        }
                        Text("Widmut checks supported temporary files and safe-to-review storage items. Nothing is changed until you review an option and confirm it.")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("Mac free space").caption()
                        if disk.isAvailable {
                            MetricValue(value: disk.physicalFreeBytes.metric.value,
                                        unit: disk.physicalFreeBytes.metric.unit, dot: 4)
                            Text("of \(disk.totalBytes.bytesText)").caption()
                        } else {
                            Text("Storage reading unavailable")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.tertiaryText)
                        }
                    }
                    .frame(minWidth: 120, alignment: .trailing)
                }
                if disk.isAvailable {
                    DotMeter(value: used, count: 56,
                             color: Double(disk.physicalFreeBytes) / Double(max(disk.totalBytes, 1)) <= 0.10 ? Theme.danger : Glow.blue.color)
                    HStack {
                        Text("\(disk.usedBytes.bytesText) used").caption()
                        Spacer()
                        Text("\(disk.totalBytes.bytesText) total").caption()
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var cleanupOption: some View {
        let report = clean.report
        let bytes = report?.total ?? 0
        return RecoveryOptionCard(
            glow: .magenta,
            icon: "sparkles",
            title: "Temporary files",
            eyebrow: clean.scanning ? "Checking cleanup categories…" : clean.error != nil ? "This scan needs another try" : "Caches and logs",
            value: clean.scanning ? "Checking" : report == nil ? "Not checked yet" : bytes > 0
                ? "Estimated: \(bytes.bytesText)\(report?.potentialIsLowerBound == true ? "+" : "")" : "Nothing to clean",
            detail: clean.scanning
                ? clean.status.isEmpty ? "Widmut is checking its supported cleanup categories." : clean.status
                : clean.error.map { report == nil ? $0 : "Showing the last successful estimate. \($0)" }
                    ?? (report?.tally.map { "\($0) found in supported categories. Preview them first; actual free-space change can differ." }
                    ?? "Preview supported caches and logs before deciding what to remove."),
            status: clean.scanning ? "Scanning" : clean.error != nil ? (report == nil ? "Needs attention" : "Showing last result") : report == nil ? "Not checked" : "Preview available",
            statusColor: clean.scanning ? Theme.accent : clean.error != nil ? (report == nil ? Theme.danger : Theme.warning) : Theme.accent,
            actionTitle: "Review cleanup",
            action: { withAnimation(Motion.page) { model.page = .cleanup } }
        )
    }

    private var storageOption: some View {
        let checked = map.result != nil
        let largest = largestStorageItem
        let value: String
        if map.loading && !checked {
            value = "Checking"
        } else if map.error != nil && !checked {
            value = "Scan needs a retry"
        } else if !checked {
            value = "Not checked yet"
        } else if let largest {
            value = "Largest: \(largest.size.bytesText)"
        } else {
            value = "No safe items found"
        }
        let detail: String
        if map.loading && !checked {
            detail = "Widmut is measuring the whole-Mac overview. Large folders may take a little while."
        } else if let error = map.error, !checked {
            detail = error
        } else if let error = map.error {
            detail = "Showing the last successful map. \(error)"
        } else if !checked {
            detail = "Scan the whole Mac to find caches, simulators, and developer leftovers you can review."
        } else if let largest {
            detail = "\(safeStorageItems.count) safe-to-review item\(safeStorageItems.count == 1 ? "" : "s"). Start with \(largest.name); review each item before moving it to the Trash."
        } else {
            detail = "The overview did not find any known cache, simulator, or developer leftover folders that Widmut can safely offer for review."
        }

        return RecoveryOptionCard(
            glow: .blue,
            icon: "square.grid.3x3.square",
            title: "Large items",
            eyebrow: map.loading && !checked ? "Mapping your Mac…" : "Storage overview",
            value: value,
            detail: detail,
            status: map.loading ? "Scanning" : map.error != nil ? (checked ? "Showing last result" : "Needs attention") : checked ? "Review available" : "Not checked",
            statusColor: map.loading ? Theme.accent : map.error != nil ? (checked ? Theme.warning : Theme.danger) : Theme.accent,
            actionTitle: "Review storage",
            action: { withAnimation(Motion.page) { model.page = .storage } }
        )
    }

    private var accuracyNote: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "info.circle.fill").foregroundStyle(Glow.blue.color).padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text("Why the numbers can differ").font(.system(size: 12, weight: .semibold))
                Text("Cleanup estimates and storage items can overlap, so Widmut keeps them separate. Storage items go to the Trash and free space only after you empty it. macOS snapshots and other disk activity can also change the free-space reading.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.primaryText.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline))
    }

    private var developerStorageSection: some View {
        GlowCard(glow: .lime, style: .plain, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    Haptics.selection()
                    withAnimation(Motion.spring) { showDeveloperStorage.toggle() }
                    if showDeveloperStorage { model.developerStorage.refreshVirtualMachines() }
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: "hammer.fill").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accent).frame(width: 20)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Developer storage").cardTitle()
                            Text("Xcode and package caches are in Temporary files. Open this section to inspect Docker and VM storage.")
                                .caption().fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: showDeveloperStorage ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondaryText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showDeveloperStorage ? "Hide developer storage details" : "Show developer storage details")
                .accessibilityHint("Shows Docker usage and host allocated space for Colima and Lima profiles")

                if showDeveloperStorage {
                    ContainerStorageCard(store: model.developerStorage)
                        .transition(.blurFade)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var moreWaysToReview: some View {
        GlowCard(glow: .violet, style: .plain, padding: 18) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Local AI models").cardTitle()
                    Text("Review model storage separately. Removing a model can mean downloading it again, so Widmut asks you to choose each removal.")
                        .caption().fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("AI models") { withAnimation(Motion.page) { model.page = .models } }
                    .buttonStyle(.pillSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var largeAppsSection: some View {
        GlowCard(glow: .violet, style: .plain, padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Large apps").cardTitle()
                        Text("Check installed app sizes when you want another option. Widmut only reads the list here; removal still happens in Uninstaller after review.")
                            .caption().fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(showLargeApps ? "Hide app sizes" : "Check app sizes") {
                        Haptics.selection()
                        let opening = !showLargeApps
                        withAnimation(Motion.spring) { showLargeApps = opening }
                        if opening { Task { await apps.refreshIfStale() } }
                    }
                    .buttonStyle(.pillSecondary)
                }

                if showLargeApps {
                    if apps.loading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Checking installed app sizes…").caption()
                        }
                        .padding(.top, 2)
                        .transition(.blurFade)
                    } else if let error = apps.error {
                        EmptyState(symbol: "exclamationmark.triangle", text: "App sizes could not be checked",
                                   detail: error, actionTitle: "Try again") {
                            Task { await apps.load() }
                        }
                        .transition(.blurFade)
                    } else if largestApps.isEmpty {
                        EmptyState(symbol: "app.dashed", text: "No app sizes to compare yet",
                                   detail: "Open Uninstaller to review the installed app list.",
                                   actionTitle: "Open Uninstaller") {
                            withAnimation(Motion.page) { model.page = .uninstall }
                        }
                        .transition(.blurFade)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(largestApps) { app in
                                HStack(spacing: 12) {
                                    Image(systemName: "app.fill").font(.system(size: 12)).foregroundStyle(Glow.violet.color)
                                    Text(app.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                                    Spacer()
                                    Text(app.bytes?.bytesText ?? "Size unavailable")
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .monospacedDigit().foregroundStyle(Theme.secondaryText)
                                }
                                .padding(.vertical, 8)
                                if app.id != largestApps.last?.id { Divider().opacity(0.12) }
                            }
                        }
                        .transition(.blurFade)
                        HStack {
                            Text("App size is an estimate; app data may be listed separately.").caption()
                            Spacer()
                            Button("Review in Uninstaller") {
                                withAnimation(Motion.page) { model.page = .uninstall }
                            }
                            .buttonStyle(.pillSecondary)
                        }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RecoveryOptionCard: View {
    let glow: Glow
    let icon: String
    let title: String
    let eyebrow: String
    let value: String
    let detail: String
    let status: String
    let statusColor: Color
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        GlowCard(glow: glow, style: .core, padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(glow.color)
                    Text(title).cardTitle()
                    Spacer(minLength: 4)
                    Tag(text: status, color: statusColor)
                }
                Text(eyebrow).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.tertiaryText)
                Text(value).font(.system(size: 21, weight: .bold, design: .rounded)).foregroundStyle(Theme.primaryText)
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.75)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(actionTitle, action: action)
                    .buttonStyle(.pill)
                    .accessibilityHint("Opens the detailed review before any files are changed")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 228, alignment: .topLeading)
    }
}

enum SpaceRecoveryReview {
    /// Use the same eligibility rules as the Storage page; the planner never invents a broader
    /// list of removable items than the detailed page can safely review.
    static func cleanableInsights(in result: AnalyzeResult?, home: String,
                                  fileExists: ((String) -> Bool)? = nil) -> [AnalyzeResult.Entry] {
        guard let result, result.overview == true else { return [] }
        let exists = fileExists ?? { FileManager.default.fileExists(atPath: ($0 as NSString).expandingTildeInPath) }
        return (result.entries ?? []).filter { entry in
            entry.isInsight && entry.size > 0 && TrashPolicy.allowsInsight(entry.path, home: home)
                && exists(entry.path) && !entry.name.contains("Old Downloads")
        }.sorted { $0.size > $1.size }
    }

    static func largestApps(_ apps: [InstalledApp], limit: Int = 3) -> [InstalledApp] {
        guard limit > 0 else { return [] }
        return apps.filter { ($0.bytes ?? 0) > 0 }
            .sorted {
                if $0.bytes != $1.bytes { return ($0.bytes ?? 0) > ($1.bytes ?? 0) }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            .prefix(limit)
            .map { $0 }
    }
}
