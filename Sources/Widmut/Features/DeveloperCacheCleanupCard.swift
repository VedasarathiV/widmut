import SwiftUI

/// A discoverable, one-time cleanup flow for developer download and build caches.
/// It shares the guarded executor with scheduled cleanup, but never enables a schedule.
struct DeveloperCacheCleanupCard: View {
    @ObservedObject var scheduler: AutoCleanupScheduler
    @ViewState private var selected = Set<AutoCleanupCache>()
    @ViewState private var preview: AutoCleanupPreviewSnapshot?
    @ViewState private var previewing = false
    @ViewState private var cleaning = false
    @ViewState private var message: String?
    @ViewState private var messageIsWarning = false
    @ViewState private var confirm: ConfirmAction?

    private let caches = AutoCleanupCache.developerCaches

    private var hasCurrentPreview: Bool {
        preview?.selected == selected && !selected.isEmpty
    }

    private var canClean: Bool {
        hasCurrentPreview && (preview?.totalBytes ?? 0) > 0 && preview?.rows.allSatisfy(\.complete) == true && !cleaning
    }

    var body: some View {
        GlowCard(glow: .lime, style: .plain, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "hammer.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Glow.lime.color)
                        .frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Developer caches").cardTitle()
                        Text("Preview and clean generated Xcode and package-manager cache files. Project folders and source files stay untouched.")
                            .caption().fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], alignment: .leading, spacing: 9) {
                    ForEach(caches) { cache in
                        Toggle(isOn: Binding(
                            get: { selected.contains(cache) },
                            set: { setSelected(cache, enabled: $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(cache.title).font(.system(size: 12.5, weight: .medium))
                                Text(cache.detail).font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Theme.tertiaryText).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(previewing || cleaning)
                    }
                }

                HStack(spacing: 10) {
                    Button(action: previewSelected) {
                        Label(previewing ? "Checking cache sizes…" : "Preview selected",
                              systemImage: previewing ? "hourglass" : "magnifyingglass")
                    }
                    .buttonStyle(.pillSecondary)
                    .disabled(selected.isEmpty || previewing || cleaning)

                    Button(action: askToClean) {
                        if cleaning {
                            Label("Cleaning…", systemImage: "hourglass")
                        } else {
                            Label("Clean selected", systemImage: "trash")
                        }
                    }
                    .buttonStyle(.pill)
                    .disabled(!canClean)

                    Spacer(minLength: 0)
                    if hasCurrentPreview, let preview {
                        Text("\(preview.totalBytes.bytesText) · \(preview.totalFiles.formatted()) files")
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.secondaryText)
                            .monospacedDigit().contentTransition(.numericText())
                    }
                }

                if hasCurrentPreview, let preview {
                    VStack(spacing: 0) {
                        ForEach(preview.rows) { row in
                            HStack(spacing: 9) {
                                Image(systemName: "shippingbox")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Theme.tertiaryText).frame(width: 18)
                                Text(row.cache.title).font(.system(size: 11.5, weight: .medium))
                                Spacer()
                                Text(row.folderCount == 0
                                     ? "No cache folder found"
                                     : "\(row.fileCount.formatted()) files · \(row.bytes.bytesText)")
                                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.secondaryText)
                                if !row.complete { Tag(text: "Partial estimate", color: .orange) }
                            }
                            .padding(.vertical, 7)
                            .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        }
                    }
                    .padding(.horizontal, 8)
                    .accessibilityElement(children: .contain)

                    if preview.rows.contains(where: { !$0.complete }) {
                        Label("Some files could not be counted, so cleanup is paused until a complete preview is available.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if preview.totalBytes == 0 {
                        Text("No selected developer cache files were found. Choose another cache or check again later.")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("Choose a cache and preview it first. This one-time action doesn’t turn on scheduled cleanup.")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let message {
                    Label(message, systemImage: messageIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(messageIsWarning ? Theme.secondaryText : Glow.lime.color)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
        .confirmation($confirm)
        .task {
            selected = scheduler.selectedCaches.intersection(Set(caches))
        }
        .animation(Motion.quick, value: previewing)
        .animation(Motion.quick, value: cleaning)
    }

    private func setSelected(_ cache: AutoCleanupCache, enabled: Bool) {
        let scheduleWasEnabled = scheduler.enabled
        if enabled { selected.insert(cache) } else { selected.remove(cache) }
        preview = nil
        message = nil

        var combined = scheduler.selectedCaches.subtracting(Set(caches))
        combined.formUnion(selected)
        scheduler.setSelectedCaches(combined)
        if scheduleWasEnabled {
            scheduler.disable()
            message = "Scheduled cleanup is off because your cache selection changed. Review and enable the schedule again in Settings."
            messageIsWarning = true
        }
    }

    private func previewSelected() {
        guard !selected.isEmpty, !previewing, !cleaning else { return }
        let selection = selected
        previewing = true
        message = nil
        Task {
            let next = await scheduler.preview(selection)
            if selection == selected { preview = next }
            previewing = false
        }
    }

    private func askToClean() {
        guard canClean, let currentPreview = preview else { return }
        let names = caches.filter(selected.contains).map(\.title).joined(separator: ", ")
        confirm = .init(
            title: "Clean selected developer caches?",
            message: "The preview found about \(currentPreview.totalBytes.bytesText) across \(currentPreview.totalFiles.formatted()) files. Widmut will permanently clear the selected cache folders (\(names)), including files added after this preview. Related tools must be idle and the cache files must not be open. Package downloads may need to be fetched again, and Xcode build data will be regenerated. Project folders and source files are not selected.",
            button: "Clean caches"
        ) {
            let selection = selected
            cleaning = true
            Task {
                if let record = await scheduler.runSelectedOnce(selection) {
                    message = record.message
                    messageIsWarning = !record.skipped.isEmpty || !record.failed.isEmpty || record.removed.isEmpty
                } else {
                    message = "Another cache cleanup is already running. Try again when it finishes."
                    messageIsWarning = true
                }
                cleaning = false
                preview = nil
            }
        }
    }
}
