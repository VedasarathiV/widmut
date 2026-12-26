import Foundation
import SwiftUI
import UserNotifications

struct ProactiveAlert: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let targetPage: Page
    let createdAt: Date
    let isWarning: Bool
}

/// Runs in the background (even when the main window is closed, as long as Widmut is in the menu bar)
/// to watch for new LaunchAgents, battery 80%/15% thresholds, critical memory pressure, and cache bloat.
@MainActor
final class ProactiveMonitor: ObservableObject {
    @Published private(set) var alerts: [ProactiveAlert] = []
    @AppStorage("proactive.notificationsEnabled") var notificationsEnabled = true
    @AppStorage("proactive.watchLaunchAgents") var watchLaunchAgents = true
    @AppStorage("proactive.battery80Alert") var battery80Alert = true

    private var timerTask: Task<Void, Never>?
    private var knownLaunchAgents = Set<String>()
    private var lastNotified: [String: Date] = [:]
    private let cooldown: TimeInterval = 7200 // 2 hours per alert key

    func start(appModel: AppModel) {
        guard timerTask == nil else { return }
        knownLaunchAgents = Self.scanLaunchAgentFiles()
        timerTask = Task { [weak self, weak appModel] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, let appModel else { return }
                await self.evaluate(appModel: appModel)
            }
        }
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
    }

    func dismiss(_ id: String) {
        alerts.removeAll { $0.id == id }
    }

    func evaluateNow(appModel: AppModel) async {
        await evaluate(appModel: appModel)
    }

    private func evaluate(appModel: AppModel) async {
        var nextAlerts: [ProactiveAlert] = alerts.filter {
            Date().timeIntervalSince($0.createdAt) < 3600
        }

        // 1. New LaunchAgent / Persistence Watcher
        if watchLaunchAgents {
            let current = Self.scanLaunchAgentFiles()
            let added = current.subtracting(knownLaunchAgents)
            knownLaunchAgents = current
            for plist in added.sorted() {
                let name = URL(fileURLWithPath: plist).deletingPathExtension().lastPathComponent
                let alert = ProactiveAlert(
                    id: "launchagent:\(name)",
                    title: "New Background Service: \(name)",
                    detail: "Added to LaunchAgents. Review in System & Power → Speed Up if unexpected.",
                    symbol: "bolt.badge.clock",
                    targetPage: .optimize,
                    createdAt: Date(),
                    isWarning: true
                )
                upsert(&nextAlerts, alert)
                notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
            }
        }

        // 2. Memory Pressure Check
        if let pressure = MemoryPressure.now, pressure == .critical {
            let alert = ProactiveAlert(
                id: "memory:critical",
                title: "Critical Memory Pressure",
                detail: "macOS is compressing/swapping memory heavily. Close unused apps or check Dev Hub ports.",
                symbol: "memorychip",
                targetPage: .overview,
                createdAt: Date(),
                isWarning: true
            )
            upsert(&nextAlerts, alert)
            notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
        }

        // 3. Battery 80% / 15% Threshold Check
        if battery80Alert {
            let bat = await Task.detached(priority: .utility) { Self.quickBatteryCheck() }.value
            if bat.present {
                if bat.isCharging && bat.percent >= 80 && bat.percent < 99 {
                    let alert = ProactiveAlert(
                        id: "battery:80",
                        title: "Battery at \(bat.percent)% (Optimal Charge)",
                        detail: "Unplugging around 80% helps preserve long-term MacBook battery health.",
                        symbol: "battery.75",
                        targetPage: .power,
                        createdAt: Date(),
                        isWarning: false
                    )
                    upsert(&nextAlerts, alert)
                    notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
                } else if !bat.externalConnected && bat.percent > 0 && bat.percent <= 15 {
                    let alert = ProactiveAlert(
                        id: "battery:low",
                        title: "Low Battery (\(bat.percent)%)",
                        detail: "Connect your MacBook charger soon to avoid unexpected sleep.",
                        symbol: "battery.25",
                        targetPage: .power,
                        createdAt: Date(),
                        isWarning: true
                    )
                    upsert(&nextAlerts, alert)
                    notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
                }
            }
        }

        // 4. Cache Bloat Check (>= 3 GB)
        if let total = appModel.clean.report?.total, total >= 3_000_000_000 {
            let alert = ProactiveAlert(
                id: "cache:bloat",
                title: "\(total.bytesText) of Cleanable Caches",
                detail: "System & developer caches grew large. Open Cleanup & Apps to review and reclaim space.",
                symbol: "sparkles",
                targetPage: .cleanup,
                createdAt: Date(),
                isWarning: false
            )
            upsert(&nextAlerts, alert)
            notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
        }

        alerts = nextAlerts
    }

    private func upsert(_ list: inout [ProactiveAlert], _ alert: ProactiveAlert) {
        list.removeAll { $0.id == alert.id }
        list.insert(alert, at: 0)
    }

    private func notifyIfAllowed(key: String, title: String, body: String) {
        guard notificationsEnabled, !AppModel.reviewMode else { return }
        if let prev = lastNotified[key], Date().timeIntervalSince(prev) < cooldown { return }
        lastNotified[key] = Date()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: "widmut.\(key)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private nonisolated static func scanLaunchAgentFiles() -> Set<String> {
        let fm = FileManager.default
        let dirs = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents").path,
            "/Library/LaunchAgents",
        ]
        var paths = Set<String>()
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".plist") {
                paths.insert((dir as NSString).appendingPathComponent(item))
            }
        }
        return paths
    }

    private nonisolated static func quickBatteryCheck() -> (present: Bool, percent: Int, isCharging: Bool, externalConnected: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        p.arguments = ["-rn", "AppleSmartBattery"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (false, 0, false, true) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (false, 0, false, true)
        }
        func intVal(_ k: String) -> Int {
            guard let r = try? NSRegularExpression(pattern: "\"\(k)\"\\s*=\\s*(\\d+)"),
                  let m = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let rng = Range(m.range(at: 1), in: text) else { return 0 }
            return Int(text[rng]) ?? 0
        }
        func boolVal(_ k: String) -> Bool {
            guard let r = try? NSRegularExpression(pattern: "\"\(k)\"\\s*=\\s*(Yes|No|true|false)"),
                  let m = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let rng = Range(m.range(at: 1), in: text) else { return false }
            let s = text[rng].lowercased()
            return s == "yes" || s == "true"
        }
        return (true, intVal("CurrentCapacity"), boolVal("IsCharging"), boolVal("ExternalConnected"))
    }
}
