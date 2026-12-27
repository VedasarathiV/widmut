import AppKit
import SwiftUI

struct LaunchAgentEntry: Identifiable, Sendable {
    let url: URL
    let label: String
    let scope: String

    var id: URL { url }
}

struct OptimizePage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var scan: Scan<SectionReport>
    @ViewState private var confirm: ConfirmAction?
    @ViewState private var agents: [LaunchAgentEntry] = []

    var body: some View {
        let report = scan.current
        VStack(alignment: .leading, spacing: 20) {
            HeroCard(
                glow: .sage,
                label: scan.scanning ? "Checking services…" : "System Speed Up",
                bytes: nil,
                headline: report.map { r in
                    let count = r.sections.flatMap(\.items).count
                    return count == 0 ? "All clean" : "\(count) items ready"
                },
                atLeast: false,
                detail: detail,
                scanning: scan.scanning,
                progress: "",
                started: scan.startedAt,
                checked: scan.finishedAt,
                error: scan.error
            ) {
                Button(scan.scanning ? "Stop" : "Scan") {
                    if scan.scanning { scan.cancel() } else { scan.start() }
                }
                .buttonStyle(.pillSecondary)
                Button("Run Optimization") {
                    confirm = ConfirmAction(
                        title: "Run macOS optimization?",
                        message: "Refreshes DNS, Spotlight/LaunchServices caches, and system maintenance tasks.",
                        button: "Run Now"
                    ) {
                        model.run("Speed Up Mac", ["optimize"]) {
                            scan.start()
                        }
                    }
                }
                .buttonStyle(.pill)
                .disabled(scan.scanning || (report?.sections.isEmpty ?? true))
            }

            if let report, !report.sections.isEmpty {
                SectionGrid(sections: report.sections, glow: .sage)
            }

            GlowCard(glow: .sage, style: .core, padding: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Startup & Background LaunchAgents", systemImage: "bolt.badge.clock")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.accent)
                        Tag(text: "\(agents.count)", color: Theme.accent)
                        Spacer()
                        Button("Refresh") { loadAgents() }.buttonStyle(.pillSecondary)
                    }

                    if agents.isEmpty {
                        Text("No third-party LaunchAgents found.")
                            .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                    } else {
                        LazyVStack(spacing: 6) {
                            ForEach(agents) { item in
                                HStack(spacing: 10) {
                                    Image(systemName: "gearshape.2.fill").foregroundStyle(Theme.accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.label).font(.system(size: 13, weight: .medium))
                                        Text(item.scope).font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
                                    }
                                    Spacer()
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                    } label: {
                                        Image(systemName: "arrow.up.right.square")
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Theme.secondaryText)
                                    .help("Reveal plist in Finder")
                                }
                                .padding(.vertical, 3)
                                Divider().overlay(Theme.hairline)
                            }
                        }
                    }
                }
            }
        }
        .confirmation($confirm)
        .onAppear {
            Task { await scan.refreshIfStale() }
            if agents.isEmpty { loadAgents() }
        }
    }

    private var detail: String {
        if scan.scanning { return "Checking LaunchServices, DNS, Spotlight, and system caches…" }
        if let report = scan.current {
            let count = report.sections.flatMap(\.items).count
            return count == 0 ? "All maintenance checks look clean." : "\(count) optimization items ready to review."
        }
        return "Scan to preview safe macOS maintenance routines."
    }

    private func loadAgents() {
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let dirs: [(String, URL)] = [
                ("User LaunchAgents", fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")),
                ("System LaunchAgents", URL(fileURLWithPath: "/Library/LaunchAgents")),
            ]
            var list: [LaunchAgentEntry] = []
            for (scope, dir) in dirs {
                guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
                for file in files where file.pathExtension == "plist" {
                    list.append(LaunchAgentEntry(
                        url: file,
                        label: file.deletingPathExtension().lastPathComponent,
                        scope: scope
                    ))
                }
            }
            let sorted = list.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
            await MainActor.run {
                agents = sorted
            }
        }
    }
}
