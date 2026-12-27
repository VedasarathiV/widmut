import AppKit
import SwiftUI

struct CleanPage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var scan: Scan<SectionReport>
    @ObservedObject var monitor: StatusMonitor
    @ViewState private var confirmTrash: ConfirmAction?
    @ViewState private var confirmThinSnapshots: ConfirmAction?

    private var store: NativeCleanupStore { model.nativeClean }

    var body: some View {
        let activeCat = store.categories.first { $0.kind == store.activeCategory }
        let maxItemBytes = max(1, activeCat?.items.map(\.sizeBytes).max() ?? 1)

        VStack(alignment: .leading, spacing: 18) {
            // 1. Consistent Disk Reality + Scan Header
            GlowCard(glow: .magenta, style: .rim, busy: store.scanning || store.cleaning) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.scanning ? "Scanning System Data & Caches…" : "System Data & Cleanup Explorer")
                                .font(.system(size: 16, weight: .semibold))
                            HStack(spacing: 14) {
                                if monitor.diskMetrics.isAvailable {
                                    Label("Physical free: \(monitor.diskMetrics.physicalFreeBytes.bytesText)", systemImage: "internaldrive")
                                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondaryText)
                                    if monitor.diskMetrics.purgeableBytes > 0 {
                                        Text("•  Purgeable: \(monitor.diskMetrics.purgeableBytes.bytesText)")
                                            .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                                    }
                                } else {
                                    Label("Storage reading unavailable", systemImage: "exclamationmark.circle")
                                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.warning)
                                }
                                Text("•  Found: \(store.hasPartialMeasurements ? "at least " : "")\(store.totalFoundBytes.bytesText)")
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                            }
                        }
                        Spacer()
                        Button(store.scanning ? "Scanning…" : "Scan Now") {
                            store.scanAll()
                        }
                        .buttonStyle(.pill)
                        .disabled(store.scanning || store.cleaning)
                    }

                    if !store.snapshots.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.2.circlepath").foregroundStyle(Theme.accent)
                            Text("\(store.snapshots.count) Time Machine local snapshot(s) are holding System Data space.")
                                .font(.system(size: 12.5)).foregroundStyle(Theme.secondaryText)
                            Spacer()
                            Button(store.thinningSnapshots ? "Thinning snapshots…" : "Thin Snapshots") {
                                confirmThinSnapshots = ConfirmAction(
                                    title: "Ask macOS to thin local snapshots?",
                                    message: "Widmut will ask macOS to reclaim up to 20 GB from local Time Machine snapshots. macOS decides what can be removed; snapshot history may change and the space recovered is not guaranteed.",
                                    button: "Ask macOS to Thin"
                                ) { store.thinLocalSnapshots() }
                            }
                                .buttonStyle(.pillSecondary)
                                .disabled(store.scanning || store.cleaning)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.primaryText.opacity(0.04)))
                    }

                    if store.scanning {
                        HStack(spacing: 9) {
                            ProgressView().controlSize(.small).tint(Theme.accent)
                            Text(store.progressText).font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Theme.secondaryText)
                        }
                        .accessibilityElement(children: .combine)
                    } else if let summary = store.lastActionSummary {
                        Label(summary, systemImage: store.lastActionIsError ? "exclamationmark.triangle" : "checkmark.circle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(store.lastActionIsError ? Theme.danger : Theme.secondaryText)
                    }
                    if !store.scanning, let warning = store.scanWarningMessage {
                        HStack(alignment: .top, spacing: 10) {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Theme.warning)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Open Full Disk Access") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                            }
                            .buttonStyle(.pillSecondary)
                            .help("Most scan gaps are macOS privacy protection: System Settings → Privacy & Security → Full Disk Access → enable Widmut, then Scan Now again. Nothing is cleaned differently without it; Widmut just can't measure protected folders.")
                        }
                    }
                }
            }

            // 2. Interactive Master-Detail Explorer (Click any category -> inspect & clean real files!)
            if store.categories.isEmpty && store.scanning {
                GlowCard(style: .plain, padding: 24, minHeight: 170) {
                    HStack(spacing: 14) {
                        ProgressView().controlSize(.regular).tint(Theme.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Checking supported folders").font(.system(size: 14, weight: .semibold))
                            Text(store.progressText.isEmpty ? "Widmut is measuring files on this Mac. This read-only scan does not change anything." : store.progressText)
                                .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                        }
                        Spacer()
                    }
                }
            } else if store.categories.isEmpty {
                GlowCard(glow: .magenta, style: .plain, padding: 28) {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Click 'Scan Now' to inspect all System Data & Caches", systemImage: "magnifyingglass.circle")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Every category expands into real files & folders so you can inspect sizes, reveal in Finder, and choose exactly what goes to Trash.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.secondaryText)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 16) {
                    // Left Master List: Categories
                    LazyVStack(spacing: 6) {
                            ForEach(store.categories) { cat in
                                let selected = store.activeCategory == cat.kind
                                let selectedCount = store.selectedCount(in: cat.kind)
                                Button {
                                    Haptics.selection()
                                    withAnimation(Motion.quick) { store.activeCategory = cat.kind }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: cat.kind.symbol)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(Theme.accent)
                                            .frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(cat.kind.rawValue)
                                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                                .lineLimit(1)
                                            Text(selectedCount == 0
                                                 ? "\(cat.items.count) items"
                                                 : "\(selectedCount) of \(cat.items.count) selected")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(Theme.tertiaryText)
                                        }
                                        Spacer()
                                        Text("\(cat.hasPartialMeasurements ? "≥" : "")\(cat.totalBytes.bytesText)")
                                            .font(.system(size: 12, weight: .semibold))
                                            .monospacedDigit()
                                            .foregroundStyle(selected ? Theme.primaryText : Theme.secondaryText)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(Theme.primaryText)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(selected ? Theme.navSelected : Theme.surface)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(selected ? Theme.accent.opacity(0.35) : Theme.hairline)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(store.scanning || store.cleaning)
                                .accessibilityLabel("\(cat.kind.rawValue), \(cat.items.count) items, \(selectedCount) selected, \(cat.hasPartialMeasurements ? "at least " : "")\(cat.totalBytes.bytesText)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                    }
                    .padding(2)
                    .frame(width: 280)

                    // Right Detail Pane: Real Files & Folders inside selected category
                    GlowCard(glow: .graphite, style: .core, padding: 18) {
                        if let cat = activeCat {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cat.kind.rawValue).font(.system(size: 15, weight: .semibold))
                                        Text(cat.kind.explanation).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                                        Text("\(store.selectedCount(in: cat.kind)) of \(cat.items.count) selected")
                                            .font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.tertiaryText)
                                    }
                                    Spacer()
                                    if !cat.items.isEmpty {
                                        Button("Select All") { store.selectCategory(cat.kind, select: true) }
                                            .buttonStyle(.pillSecondary)
                                            .disabled(store.scanning || store.cleaning)
                                        Button("Clear") { store.selectCategory(cat.kind, select: false) }
                                            .buttonStyle(.pillSecondary)
                                            .disabled(store.scanning || store.cleaning || store.selectedCount(in: cat.kind) == 0)
                                    }
                                }

                                Divider().overlay(Theme.hairline)

                                if cat.items.isEmpty {
                                    Label("No large items found in \(cat.kind.rawValue).", systemImage: "checkmark.circle.fill")
                                        .font(.system(size: 13)).foregroundStyle(Theme.success)
                                        .padding(.vertical, 16)
                                } else {
                                    LazyVStack(spacing: 8) {
                                        ForEach(cat.items) { item in
                                            let checked = store.selectedURLs.contains(item.url)
                                            let ratio = min(1.0, max(0.05, Double(item.sizeBytes) / Double(maxItemBytes)))
                                            HStack(spacing: 10) {
                                                Button {
                                                    Haptics.selection()
                                                    store.toggle(item.url)
                                                } label: {
                                                    HStack(spacing: 10) {
                                                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                                                            .font(.system(size: 17, weight: .medium))
                                                            .foregroundStyle(checked ? Theme.accent : Theme.tertiaryText)
                                                            .frame(width: 30, height: 34)
                                                        Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                                                            .resizable().frame(width: 22, height: 22)
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            Text(item.name).font(.system(size: 12.5, weight: .medium))
                                                                .foregroundStyle(Theme.primaryText).lineLimit(1)
                                                            Text(item.displayPath + (item.isPartialMeasurement ? " · partial size" : ""))
                                                                .font(.system(size: 10.5))
                                                                .foregroundStyle(Theme.tertiaryText).lineLimit(1)
                                                            DotMeter(value: ratio, count: 16, color: Theme.accent)
                                                                .padding(.top, 1)
                                                        }
                                                        Spacer(minLength: 8)
                                                        Text("\(item.isPartialMeasurement ? "≥ " : "")\(item.sizeBytes.bytesText)")
                                                            .font(.system(size: 12, weight: .semibold))
                                                            .foregroundStyle(item.isPartialMeasurement ? Theme.warning : Theme.secondaryText)
                                                            .monospacedDigit()
                                                    }
                                                }
                                                .buttonStyle(.plain)
                                                .disabled(store.scanning || store.cleaning)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .contentShape(Rectangle())
                                                .accessibilityLabel("\(checked ? "Deselect" : "Select") \(item.name)")
                                                .accessibilityValue("\(item.isPartialMeasurement ? "At least " : "")\(item.sizeBytes.bytesText), \(item.displayPath)")
                                                .accessibilityAddTraits(checked ? .isSelected : [])

                                                Button {
                                                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                                } label: {
                                                    Image(systemName: "arrow.up.right.square")
                                                }
                                                .buttonStyle(.plain)
                                                .foregroundStyle(Theme.secondaryText)
                                                .help("Reveal in Finder")
                                                .accessibilityLabel("Reveal \(item.name) in Finder")
                                            }
                                            .padding(.vertical, 5)
                                            Divider().overlay(Theme.hairline)
                                        }
                                    }
                                }
                            }
                        } else {
                            Text("Select a category on the left to inspect its files.")
                                .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .onAppear {
            if store.categories.isEmpty && !store.scanning {
                store.scanAll()
            }
        }
        .bottomBar(!store.selectedURLs.isEmpty) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(store.selectedURLs.count) items selected · \(store.selectedHasPartialMeasurements ? "at least " : "")\(store.selectedBytes.bytesText)")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Across \(store.selectedCategoryCount) categories · review each item before moving it")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                }
                Spacer()
                Button(store.cleaning ? "Moving to Trash…" : "Move Selected to Trash") {
                    confirmTrash = ConfirmAction(
                        title: "Move \(store.selectedURLs.count) items to Trash?",
                        message: "Moves the selected items to Trash. Their measured allocated size is \(store.selectedHasPartialMeasurements ? "at least " : "about ")\(store.selectedBytes.bytesText), but macOS may reclaim less because of shared blocks, snapshots, or filesystem accounting. You can restore items from Trash.",
                        button: "Move to Trash"
                    ) {
                        store.moveSelectedToTrash()
                    }
                }
                .buttonStyle(.pill)
                .disabled(store.scanning || store.cleaning)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Capsule().fill(Theme.surfaceRaised))
            .overlay(Capsule().strokeBorder(Theme.hairline))
            .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        .confirmation($confirmTrash)
        .confirmation($confirmThinSnapshots)
    }
}
