import AppKit
import Foundation
import SwiftUI

struct NetworkSnapshot: Sendable {
    let activeService: String?
    let interfaceName: String?
    let localIP: String?
    let dnsServers: [String]?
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

enum NetworkNoticeState {
    case neutral, working, success, warning, failure

    var color: Color {
        switch self {
        case .neutral: Theme.secondaryText
        case .working: Theme.accent
        case .success: Theme.success
        case .warning: Theme.warning
        case .failure: Theme.danger
        }
    }
}

@MainActor
final class NetworkStore: ObservableObject {
    @Published var snapshot: NetworkSnapshot?
    @Published var publicIP: String?
    @Published var loading = false
    @Published var statusNote: String?
    @Published var statusState: NetworkNoticeState = .neutral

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
        statusState = .success
    }

    func fetchPublicIP() {
        statusNote = "Checking public IP…"
        statusState = .working
        Task.detached(priority: .utility) { [weak self] in
            guard let url = URL(string: "https://api.ipify.org") else { return }
            var req = URLRequest(url: url, timeoutInterval: 5)
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let ip = try? await URLSession.shared.data(for: req).0
            let str = ip.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run { [weak self] in
                self?.publicIP = str ?? "Unavailable"
                self?.statusNote = str != nil ? "Public IP updated." : "Could not reach api.ipify.org."
                self?.statusState = str != nil ? .success : .warning
            }
        }
    }

    func flushDNS() {
        statusNote = "Flushing local DNS cache…"
        statusState = .working
        Task.detached(priority: .userInitiated) { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/dscacheutil")
            p.arguments = ["-flushcache"]
            let success: Bool
            do {
                try p.run()
                p.waitUntilExit()
                success = p.terminationReason == .exit && p.terminationStatus == 0
            } catch {
                success = false
            }
            await MainActor.run { [weak self] in
                self?.statusNote = success
                    ? "Local DNS cache flush completed."
                    : "Local DNS cache flush failed. macOS did not confirm the operation."
                self?.statusState = success ? .success : .failure
            }
        }
    }

    func applyDNS(_ preset: DNSPreset) {
        guard let service = snapshot?.activeService, !service.isEmpty else {
            statusNote = "No active network service detected."
            statusState = .failure
            return
        }
        statusNote = "Applying \(preset.rawValue)…"
        statusState = .working
        Task.detached(priority: .userInitiated) { [weak self] in
            let okDirect = Self.runNetworkSetup(service: service, servers: preset.servers)
            let ok = okDirect || Self.runNetworkSetupAdmin(service: service, servers: preset.servers)
            await MainActor.run { [weak self] in
                if ok {
                    self?.statusNote = "macOS accepted the DNS change to \(preset.rawValue) on \(service)."
                    self?.statusState = .success
                    self?.refresh()
                } else {
                    self?.statusNote = "DNS change cancelled or not permitted."
                    self?.statusState = .warning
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
        let routeText = runCmd("/sbin/route", ["-n", "get", "default"])
        let ifName = routeText
            .split(separator: "\n")
            .first(where: { $0.contains("interface:") })?
            .split(separator: ":").last?
            .trimmingCharacters(in: .whitespaces)

        let ip = ifName.flatMap { name -> String? in
            let value = runCmd("/usr/sbin/ipconfig", ["getifaddr", name]).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let activeService = ifName.flatMap { serviceName(for: $0) }

        let dns: [String]? = activeService.map { service in
            let dnsRaw = runCmd("/usr/sbin/networksetup", ["-getdnsservers", service])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if dnsRaw.contains("aren't any DNS Servers") { return ["DHCP Default"] }
            let servers = dnsRaw.split(separator: "\n").map(String.init)
                .filter { !$0.isEmpty && !$0.localizedCaseInsensitiveContains("error") }
            return servers.isEmpty ? nil : servers
        } ?? nil

        return NetworkSnapshot(
            activeService: activeService,
            interfaceName: ifName,
            localIP: ip,
            dnsServers: dns
        )
    }

    private nonisolated static func serviceName(for interface: String) -> String? {
        let output = runCmd("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        var currentService: String?
        for line in output.split(separator: "\n").map(String.init) {
            // "(Hardware Port: Wi-Fi, Device: en0)" also starts with "(" — check
            // the device first or that line overwrites the service name with "".
            if line.contains("Device: \(interface)") {
                return currentService.flatMap { $0.isEmpty ? nil : $0 }
            }
            if line.hasPrefix("("), !line.contains("Hardware Port"),
               let close = line.firstIndex(of: ")") {
                let name = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
                currentService = name.hasPrefix("*") ? nil : name
            }
        }
        return nil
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
    @ViewState private var confirmDNSChange: ConfirmAction?

    var body: some View {
        let interfaces = monitor.status?.network ?? []

        VStack(alignment: .leading, spacing: 20) {
            // Visual Throughput + IP Tiles
            HStack(spacing: 16) {
                GlowCard(glow: .blue, style: .rim, padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Live Download", systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                            Spacer()
                            if let snap = store.snapshot, let service = snap.activeService, let interface = snap.interfaceName {
                                Tag(text: "\(service) · \(interface)", color: Theme.accent)
                            }
                        }
                        if !interfaces.isEmpty {
                            let rx = interfaces.compactMap(\.rx_rate_mbs).reduce(0, +)
                            MetricValue(value: String(format: "%.2f", rx), unit: "MB/s", dot: 5, live: true)
                            BarSpark(values: monitor.rxHistory, color: Theme.accent, maxBarWidth: 6)
                                .frame(height: 28)
                        } else {
                            Text("Network throughput is unavailable right now.")
                                .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                                .padding(.vertical, 8)
                        }
                    }
                }

                GlowCard(glow: .ember, style: .core, padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("IP Addresses", systemImage: "globe")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                            Spacer()
                            Button(store.loading ? "Updating…" : "Refresh") { store.refresh() }
                                .buttonStyle(.pillSecondary)
                                .disabled(store.loading)
                            Button("Public IP") { store.fetchPublicIP() }.buttonStyle(.pillSecondary)
                        }
                        if let snap = store.snapshot {
                            HStack {
                                Text("Local: \(snap.localIP ?? "No IPv4 address")").font(.system(size: 13, design: .monospaced))
                                Spacer()
                                Button { if let ip = snap.localIP { store.copy(ip, label: "Local IP") } } label: {
                                    Image(systemName: "doc.on.doc")
                                }.buttonStyle(.plain).foregroundStyle(Theme.secondaryText).disabled(snap.localIP == nil)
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
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.accent)
                        if let dns = store.snapshot?.dnsServers {
                            Tag(text: dns.joined(separator: ", "), color: Theme.accent)
                        } else {
                            Tag(text: "DNS details unavailable", color: Theme.secondaryText)
                        }
                        Spacer()
                        Button("Flush DNS Cache") { store.flushDNS() }.buttonStyle(.pill)
                    }

                    HStack(spacing: 10) {
                        ForEach(DNSPreset.allCases) { preset in
                            Button(preset.rawValue) {
                                let service = store.snapshot?.activeService ?? "the active network service"
                                let detail = preset == .dhcp
                                    ? "Restore automatic DNS provided by the network."
                                    : "Replace the current DNS servers with \(preset.servers.joined(separator: ", "))."
                                confirmDNSChange = ConfirmAction(
                                    title: "Change DNS settings?",
                                    message: "\(detail) This affects apps using \(service) and may briefly change how domain names resolve.",
                                    button: "Change DNS"
                                ) { store.applyDNS(preset) }
                            }
                            .buttonStyle(.pillSecondary)
                            .disabled(store.snapshot?.activeService == nil || store.loading)
                        }
                    }

                    if let note = store.statusNote {
                        Tag(text: note, color: store.statusState.color)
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
        .task {
            if store.snapshot == nil { store.refresh() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                store.refresh()
            }
        }
        .confirmation($confirmDNSChange)
    }
}
