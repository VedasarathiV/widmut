import AppKit
#if canImport(FoundationModels)
import FoundationModels
#endif
import SwiftUI

struct MacFinding: Identifiable, Equatable {
    enum Severity: Equatable { case urgent, attention, info }
    let id: String
    let severity: Severity
    let icon: String
    let title: String
    let detail: String
    let action: String
    let destination: Page?

    var tint: Color {
        switch severity {
        case .urgent: Theme.danger
        case .attention: .orange
        case .info: Glow.blue.color
        }
    }
}

enum MacDiagnostics {
    static func findings(status: SystemStatus?, pressure: MemoryPressure?, cpuHighFor: TimeInterval) -> [MacFinding] {
        guard let status else { return [] }
        var findings: [MacFinding] = []

        if let disk = status.rootDisk, disk.total > 0 {
            let free = max(0, disk.total - disk.used)
            let freePercent = Double(free) / Double(disk.total)
            if freePercent <= 0.10 {
                findings.append(.init(id: "storage-low", severity: .urgent, icon: "externaldrive.badge.exclamationmark",
                                      title: "Storage is nearly full",
                                      detail: "About \(free.bytesText) is available. Review the largest folders and cleanup preview before removing anything.",
                                      action: "See space options", destination: .recovery))
            } else if freePercent <= 0.20 {
                findings.append(.init(id: "storage-tight", severity: .attention, icon: "externaldrive",
                                      title: "Storage is getting tight",
                                      detail: "About \(free.bytesText) is available. A folder scan can show where that space is going.",
                                      action: "Make a space plan", destination: .recovery))
            }
        }

        if let pressure, pressure != .normal {
            let top = status.top_processes?.max { ($0.memory_bytes ?? 0) < ($1.memory_bytes ?? 0) }
            let process = top.map { " The largest listed process is \($0.name)." } ?? ""
            findings.append(.init(id: "memory-\(pressure.rawValue)", severity: pressure == .critical ? .urgent : .attention,
                                  icon: "memorychip",
                                  title: pressure == .critical ? "Memory pressure is critical" : "Memory pressure is high",
                                  detail: "macOS reports \(pressure.label.lowercased()) memory pressure.\(process) Widmut won’t force-quit apps or clear memory.",
                                  action: "Review in Activity Monitor", destination: nil))
        }

        if cpuHighFor >= 30, let cpu = status.cpu {
            let top = status.top_processes?.max { $0.cpu < $1.cpu }
            let process = top.map { " Top listed process: \($0.name) (\(Int($0.cpu.rounded()))%)." } ?? ""
            findings.append(.init(id: "cpu-sustained", severity: .attention, icon: "cpu",
                                  title: "CPU use has stayed high",
                                  detail: "The Mac has stayed at 85% CPU or higher for at least 30 seconds (now \(Int(cpu.usage.rounded()))%).\(process) This identifies load; it doesn’t prove an app is stuck.",
                                  action: "Review in Activity Monitor", destination: nil))
        }

        if let temperature = status.thermal?.cpu_temp, temperature >= 90 {
            findings.append(.init(id: "thermal-hot", severity: .attention, icon: "thermometer.high",
                                  title: "The reported CPU temperature is high",
                                  detail: "Widmut reads \(Int(temperature.rounded()))°C. Keep vents clear and check which app is using the CPU. Temperature sensors and normal ranges vary by Mac.",
                                  action: "Review in Activity Monitor", destination: nil))
        }

        return findings
    }
}

struct MacCheckupCard: View {
    @ObservedObject var monitor: StatusMonitor
    @EnvironmentObject private var model: AppModel
    @ViewState private var explanation: String?
    @ViewState private var explaining = false
    @ViewState private var explanationUnavailable = false

    private var findings: [MacFinding] {
        MacDiagnostics.findings(status: monitor.status, pressure: monitor.pressure, cpuHighFor: monitor.cpuHighFor)
    }

    private var issueKey: String { findings.map(\.id).joined(separator: ",") }

    var body: some View {
        GlowCard(glow: findings.contains(where: { $0.severity == .urgent }) ? .ember : .violet, style: .plain, padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    Image(systemName: "stethoscope").font(.system(size: 14, weight: .semibold)).foregroundStyle(Glow.violet.color)
                    Text("Mac checkup").cardTitle()
                    Spacer()
                    if monitor.status == nil {
                        Tag(text: "Checking", color: Theme.tertiaryText)
                    } else if findings.isEmpty {
                        Tag(text: "No active warnings", color: Theme.accent)
                    } else {
                        Tag(text: "\(findings.count) item\(findings.count == 1 ? "" : "s") to review",
                            color: findings.contains(where: { $0.severity == .urgent }) ? Theme.danger : .orange)
                    }
                }

                if monitor.status == nil {
                    Text("Widmut is reading disk space, CPU, memory pressure, and temperature. This quick check doesn’t scan or change files.")
                        .caption().fixedSize(horizontal: false, vertical: true)
                } else if findings.isEmpty {
                    Text("No ongoing storage, CPU, memory, or temperature warning is visible right now. Widmut keeps checking while this window or the menu bar monitor is open.")
                        .caption().fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(spacing: 9) {
                        ForEach(findings) { finding in findingRow(finding) }
                    }
                    if explaining {
                        HStack(spacing: 7) {
                            PulseDot(color: Glow.violet.color)
                            Text("Writing a short on-device explanation…").caption()
                        }
                    } else if let explanation {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Widmut’s explanation", systemImage: "sparkles")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Glow.violet.color)
                            Text(explanation).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                        .padding(.top, 3)
                    } else if explanationUnavailable {
                        Text("The on-device Apple model isn’t available. The measured findings and actions above are still ready to use.")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText)
                    }
                    Text("Widmut measures first. The on-device model only explains these findings; it can’t run cleanup actions.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task(id: issueKey) { await explainFindings() }
    }

    @ViewBuilder private func findingRow(_ finding: MacFinding) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: finding.icon).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(finding.tint).frame(width: 20).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(finding.title).font(.system(size: 12.5, weight: .semibold))
                Text(finding.detail).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(finding.action) {
                if let destination = finding.destination { model.page = destination }
                else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            }
            .buttonStyle(.pillSecondary)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.035)))
        .accessibilityElement(children: .contain)
    }

    private func explainFindings() async {
        guard !AppModel.reviewMode else { return }
        guard !findings.isEmpty else {
            explanation = nil
            explanationUnavailable = false
            return
        }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            await explainWithAppleModel()
            return
        }
        #endif
        explanation = nil
        explanationUnavailable = true
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func explainWithAppleModel() async {
        guard SystemLanguageModel.default.isAvailable else {
            explanation = nil
            explanationUnavailable = true
            return
        }
        explaining = true
        explanationUnavailable = false
        defer { explaining = false }
        let facts = findings.map { "- \($0.title): \($0.detail) Next step: \($0.action)." }.joined(separator: "\n")
        let session = LanguageModelSession(instructions: """
        You explain measured Mac health findings in plain, calm English. Use only the supplied findings.
        In at most two short sentences, explain what the person should understand. Do not invent causes,
        promise speed or storage gains, or tell the person to delete, quit, or change anything beyond the
        listed next steps. If a cause is unknown, say it is unknown.
        """)
        do {
            let response = try await session.respond(to: "Explain these measured findings briefly:\n\(facts)")
            explanation = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            explanation = "The on-device explanation couldn’t finish. The measured findings above are still available."
        }
    }
    #endif
}
