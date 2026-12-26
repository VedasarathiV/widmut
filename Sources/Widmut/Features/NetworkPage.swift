import AppKit
import Foundation
import SwiftUI

struct NetworkSnapshot: Sendable {
    let activeService: String
    let interfaceName: String
    let localIP: String
    let dnsServers: [String]
}

enum DNSPreset: String, CaseIterable, Identifiable {
    case dhcp = "Automatic (DHCP)"
    case cloudflare = "Cloudflare (1.1.1.1)"
    case google = "Google (8.8.8.8)"
    case quad9 = "Quad9 (9.9.9.9)"

    var id: String { rawValue }

    var servers: [String] {
        switch self {
        case .dhcp: ["empty"]
        case .cloudflare: ["1.1.1.1", "1.0.0.1"]
        case .google: ["8.8.8.8", "8.8.4.4"]
        case .quad9: ["9.9.9.9", "149.112.112.112"]
        }
    }
}

@MainActor
final class NetworkStore: ObservableObject {
    @Published var snapshot: NetworkSnapshot?
    @Published var publicIP: String?
    @Published var loading = false
    @Published var statusNote: String?

    func refresh() {
        loading = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let snap = Self.readNetworkSnapshot()
            await MainActor.run { [weak self] in
                self?.snapshot = snap
                self?.loading = false
            }
        }
    }

    func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusNote = "Copied \(label): \(text)"
    }

    func fetchPublicIP() {
        statusNote = "Checking public IP…"
        Task.detached(priority: .utility) { [weak self] in
            guard let url = URL(string: "https://api.ipify.org") else { return }
            var req = URLRequest(url: url, timeoutInterval: 5)
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let ip = try? await URLSession.shared.data(for: req).0
            let str = ip.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run { [weak self] in
                self?.publicIP = str ?? "Unavailable"
                self?.statusNote = str != nil ? "Public IP updated." : "Could not reach api.ipify.org."
            }
        }
    }

    func flushDNS() {
        Task.detached(priority: .userInitiated) { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/dscacheutil")
            p.arguments = ["-flushcache"]
            try? p.run()
            p.waitUntilExit()
            await MainActor.run { [weak self] in
                self?.statusNote = "Flushed local DNS cache."
            }
        }
    }

    func applyDNS(_ preset: DNSPreset) {
        guard let service = snapshot?.activeService, !service.isEmpty else {
            statusNote = "No active network service detected."
            return
        }
        statusNote = "Applying \(preset.rawValue)…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let okDirect = Self.runNetworkSetup(service: service, servers: preset.servers)
            let ok = okDirect || Self.runNetworkSetupAdmin(service: service, servers: preset.servers)
            if ok {
                let flush = Process()
                flush.executableURL = URL(fileURLWithPath: "/usr/bin/dscacheutil")
                flush.arguments = ["-flushcache"]
                try? flush.run()
                flush.waitUntilExit()
            }
            await MainActor.run { [weak self] in
                if ok {
                    self?.statusNote = "DNS updated to \(preset.rawValue) on \(service)."
                    self?.refresh()
                } else {
                    self?.statusNote = "DNS change cancelled or not permitted."
                }
            }
        }
    }

    private nonisolated static func runNetworkSetup(service: String, servers: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-setdnsservers", service] + servers
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private nonisolated static func runNetworkSetupAdmin(service: String, servers: [String]) -> Bool {
        func quote(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let cmd = (["/usr/sbin/networksetup", "-setdnsservers", service] + servers)
            .map(quote)
            .joined(separator: " ")
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private nonisolated static func readNetworkSnapshot() -> NetworkSnapshot {
        let ifName = runCmd("/sbin/route", ["-n", "get", "default"])
            .split(separator: "\n")
            .first(where: { $0.contains("interface:") })?
            .split(separator: ":").last?
            .trimmingCharacters(in: .whitespaces) ?? "en0"

        let ip = runCmd("/usr/sbin/ipconfig", ["getifaddr", ifName]).trimmingCharacters(in: .whitespacesAndNewlines)
        let servicesRaw = runCmd("/usr/sbin/networksetup", ["-listallnetworkservices"])
        let services = servicesRaw.split(separator: "\n").dropFirst().map(String.init)
        let activeService = services.first(where: { $0.contains("Wi-Fi") }) ?? services.first ?? "Wi-Fi"

        let dnsRaw = runCmd("/usr/sbin/networksetup", ["-getdnsservers", activeService])
        let dns = dnsRaw.split(separator: "\n").map(String.init)
            .filter { !$0.contains("aren't any DNS Servers") }

        return NetworkSnapshot(
            activeService: activeService,
            interfaceName: ifName,
            localIP: ip.isEmpty ? "Not connected" : ip,
            dnsServers: dns.isEmpty ? ["DHCP Default"] : dns
        )
    }

    private nonisolated static func runCmd(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

struct NetworkPage: View {
    @ObservedObject var store: NetworkStore
    @ObservedObject var monitor: StatusMonitor

    var body: some View {
        let interfaces = monitor.status?.network ?? []

        VStack(alignment: .leading, spacing: 20) {
            // Visual Throughput + IP Tiles
            HStack(spacing: 16) {
                GlowCard(glow: .blue, style: .rim, padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Live Download", systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Glow.lime.color)
                            Spacer()
                            if let snap = store.snapshot {
                                Tag(text: "\(snap.activeService) · \(snap.interfaceName)", color: Glow.blue.color)
                            }
                        }
                        let rx = interfaces.compactMap(\.rx_rate_mbs).reduce(0, +)
                        MetricValue(value: String(format: "%.2f", rx), unit: "MB/s", dot: 5, live: true)
                        BarSpark(values: monitor.rxHistory, color: Glow.lime.color, maxBarWidth: 6)
                            .frame(height: 28)
                    }
                }

                GlowCard(glow: .ember, style: .core, padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("IP Addresses", systemImage: "globe")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                            Spacer()
                            Button("Public IP") { store.fetchPublicIP() }.buttonStyle(.pillSecondary)
                        }
                        if let snap = store.snapshot {
                            HStack {
                                Text("Local: \(snap.localIP)").font(.system(size: 13, design: .monospaced))
                                Spacer()
                                Button { store.copy(snap.localIP, label: "Local IP") } label: {
                                    Image(systemName: "doc.on.doc")
                                }.buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                            }
                        }
                        if let pub = store.publicIP {
                            HStack {
                                Text("Public: \(pub)").font(.system(size: 13, design: .monospaced))
                                Spacer()
                                Button { store.copy(pub, label: "Public IP") } label: {
                                    Image(systemName: "doc.on.doc")
                                }.buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                            }
                        }
                    }
                }
            }

            // 1-Click DNS Switcher & Cache Flush
            GlowCard(glow: .sage, style: .core) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("DNS Switcher", systemImage: "server.rack")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Glow.sage.color)
                        if let dns = store.snapshot?.dnsServers {
                            Tag(text: dns.joined(separator: ", "), color: Glow.sage.color)
                        }
                        Spacer()
                        Button("Flush DNS Cache") { store.flushDNS() }.buttonStyle(.pill)
                    }

                    HStack(spacing: 10) {
                        ForEach(DNSPreset.allCases) { preset in
                            Button(preset.rawValue) { store.applyDNS(preset) }.buttonStyle(.pillSecondary)
                        }
                    }

                    if let note = store.statusNote {
                        Tag(text: note, color: Glow.sage.color)
                    }
                }
            }
        }
        .onAppear {
            monitor.acquire("network")
            if store.snapshot == nil { store.refresh() }
        }
        .onDisappear {
            monitor.release("network")
        }
    }
}
