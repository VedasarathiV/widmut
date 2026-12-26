import Foundation
import SwiftUI

struct SecurityCheckItem: Identifiable, Sendable {
    let id: String
    let title: String
    let statusText: String
    let healthy: Bool
}

@MainActor
final class SecurityAuditStore: ObservableObject {
    @Published var checks: [SecurityCheckItem] = []
    @Published var checking = false

    func refresh() {
        checking = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let results = [
                Self.probeSIP(),
                Self.probeFileVault(),
                Self.probeGatekeeper(),
                Self.probeFirewall(),
            ]
            await MainActor.run { [weak self] in
                self?.checks = results
                self?.checking = false
            }
        }
    }

    private nonisolated static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile() + err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func probeSIP() -> SecurityCheckItem {
        let out = run("/usr/bin/csrutil", ["status"])
        let enabled = out.localizedCaseInsensitiveContains("enabled")
        return SecurityCheckItem(id: "sip", title: "System Integrity Protection", statusText: enabled ? "Enabled" : "Disabled / Custom", healthy: enabled)
    }

    private nonisolated static func probeFileVault() -> SecurityCheckItem {
        let out = run("/usr/bin/fdesetup", ["status"])
        let on = out.localizedCaseInsensitiveContains("On")
        return SecurityCheckItem(id: "fv", title: "FileVault Disk Encryption", statusText: on ? "On" : "Off", healthy: on)
    }

    private nonisolated static func probeGatekeeper() -> SecurityCheckItem {
        let out = run("/usr/sbin/spctl", ["--status"])
        let on = out.localizedCaseInsensitiveContains("enabled")
        return SecurityCheckItem(id: "gk", title: "Gatekeeper", statusText: on ? "Enabled" : "Disabled", healthy: on)
    }

    private nonisolated static func probeFirewall() -> SecurityCheckItem {
        let out = run("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])
        let on = out.localizedCaseInsensitiveContains("enabled")
        return SecurityCheckItem(id: "fw", title: "Application Firewall", statusText: on ? "Enabled" : "Off", healthy: on)
    }
}

struct SecurityAuditCard: View {
    @StateObject private var store = SecurityAuditStore()

    var body: some View {
        GlowCard(glow: .lime, style: .rim, busy: store.checking) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS Security Posture")
                            .font(.system(size: 16, weight: .semibold))
                        Text("Live read-only check of SIP, FileVault, Gatekeeper, and Firewall.")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    }
                    Spacer()
                    Button(store.checking ? "Checking…" : "Re-check") { store.refresh() }
                        .buttonStyle(.pillSecondary)
                        .disabled(store.checking)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(store.checks) { item in
                        HStack {
                            Image(systemName: item.healthy ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                                .foregroundStyle(item.healthy ? Theme.success : Theme.warning)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title).font(.system(size: 13, weight: .medium))
                                Text(item.statusText).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                            }
                            Spacer()
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.primaryText.opacity(0.04)))
                    }
                }
            }
        }
        .onAppear {
            if store.checks.isEmpty { store.refresh() }
        }
    }
}
