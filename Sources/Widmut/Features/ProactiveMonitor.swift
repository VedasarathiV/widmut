import AppKit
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
    @AppStorage("proactive.watchStorage") var watchStorage = true
    @AppStorage("proactive.watchCPU") var watchCPU = true
    @AppStorage("proactive.watchPorts") var watchPorts = true
    @AppStorage("proactive.sleepGuard") var sleepGuard = true

    private var timerTask: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    private var knownLaunchAgents = Set<String>()
    private var lastNotified: [String: Date] = [:]
    private var lastPortsCheck: Date?
    private let cooldown: TimeInterval = 7200 // 2 hours per alert key

    func start(appModel: AppModel) {
        guard timerTask == nil else { return }
        knownLaunchAgents = Self.scanLaunchAgentFiles()
        if sleepObserver == nil {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self, weak appModel] _ in
                MainActor.assumeIsolated {
                    guard let self, let appModel, self.sleepGuard else { return }
                    self.sleepWarning(appModel: appModel)
                }
            }
        }
        timerTask = Task { [weak self, weak appModel] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, let appModel else { return }
                await self.evaluate(appModel: appModel)
            }
        }
    }

    /// Fires as macOS begins to sleep. Widmut cannot delay sleep (no public
    /// API allows that), so this warns at the last useful moment with what is
    /// still running; the same list stays on Overview afterwards.
    private func sleepWarning(appModel: AppModel) {
        var parts: [String] = []
        let ports = appModel.devHub.ports.filter { !$0.isSystemOwned }
        if !ports.isEmpty {
            parts.append("\(ports.count) dev port\(ports.count == 1 ? "" : "s") (\(ports.prefix(3).map { ":\($0.port)" }.joined(separator: ", ")))")
        }
        let blockers = appModel.power.assertions
        if !blockers.isEmpty {
            parts.append("\(blockers.count) app\(blockers.count == 1 ? "" : "s") blocking sleep")
        }
        if appModel.power.keepAwakeMode != .off { parts.append("Keep Awake is on") }
        guard !parts.isEmpty else { return }
        let alert = ProactiveAlert(
            id: "sleep:warning",
            title: "Mac is sleeping with work still running",
            detail: parts.joined(separator: " · ") + ". They pause during sleep; check Dev Hub / Power when you return.",
            symbol: "moon.zzz.fill",
            targetPage: .power,
            createdAt: Date(),
            isWarning: true
        )
        upsert(&alerts, alert)
        // Sleep notifications bypass the 2-hour cooldown: each sleep matters.
        lastNotified[alert.id] = nil
        notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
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

        // 4. Cache Bloat Check (>= 3 GB) from the native scan, falling back to Mole.
        let cacheTotal = appModel.nativeClean.totalFoundBytes > 0
            ? appModel.nativeClean.totalFoundBytes
            : (appModel.clean.report?.total ?? 0)
        if cacheTotal >= 3_000_000_000 {
            let alert = ProactiveAlert(
                id: "cache:bloat",
                title: "\(cacheTotal.bytesText) of Cleanable Caches",
                detail: "System & developer caches grew large. Open Cleanup to review and reclaim space.",
                symbol: "sparkles",
                targetPage: .cleanup,
                createdAt: Date(),
                isWarning: false
            )
            upsert(&nextAlerts, alert)
            notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
        }

        // 5. Low physical storage (true Data-volume free, never free+purgeable)
        if watchStorage {
            let metrics = AccurateDiskMetrics.current()
            if metrics.isAvailable {
                let freePercent = Double(metrics.physicalFreeBytes) / Double(max(metrics.totalBytes, 1)) * 100
                if metrics.physicalFreeBytes < 20_000_000_000 || freePercent < 10 {
                    let alert = ProactiveAlert(
                        id: "storage:low",
                        title: "Storage is low: \(metrics.physicalFreeBytes.bytesText) free",
                        detail: "That's \(String(format: "%.0f", freePercent))% of \(metrics.totalBytes.bytesText). Open Free Up Space for a measured plan.",
                        symbol: "externaldrive.badge.exclamationmark",
                        targetPage: .recovery,
                        createdAt: Date(),
                        isWarning: true
                    )
                    upsert(&nextAlerts, alert)
                    // StorageAlertMonitor already notifies when enabled; avoid two pings.
                    if !UserDefaults.standard.bool(forKey: StorageAlertMonitor.enabledKey) {
                        notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
                    }
                }
            }
        }

        // 6. Sustained high CPU (>= 85% for 2+ minutes, tracked by StatusMonitor)
        if watchCPU, appModel.status.cpuHighFor >= 120 {
            let top = appModel.status.status?.top_processes?.first
            let alert = ProactiveAlert(
                id: "cpu:sustained",
                title: "CPU has been high for \(Int(appModel.status.cpuHighFor / 60)) min",
                detail: top.map { "\($0.name) is busiest at \(String(format: "%.0f", $0.cpu))%. Check Overview before quitting anything important." }
                    ?? "A process is keeping the CPU busy. Check Overview before quitting anything important.",
                symbol: "cpu",
                targetPage: .overview,
                createdAt: Date(),
                isWarning: true
            )
            upsert(&nextAlerts, alert)
            notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
        }

        // 7. Dev ports still listening (checked at most every 5 minutes)
        if watchPorts {
            if lastPortsCheck == nil || Date().timeIntervalSince(lastPortsCheck!) > 300 {
                lastPortsCheck = Date()
                appModel.devHub.refreshPorts()
            }
            let active = appModel.devHub.ports.filter { !$0.isSystemOwned }
            if !active.isEmpty {
                let alert = ProactiveAlert(
                    id: "ports:active",
                    title: "\(active.count) dev server\(active.count == 1 ? "" : "s") still running",
                    detail: active.prefix(4).map { "\($0.processName) :\($0.port)" }.joined(separator: ", ")
                        + ". Use Stop All in Dev Hub when you're done.",
                    symbol: "network",
                    targetPage: .devtools,
                    createdAt: Date(),
                    isWarning: false
                )
                upsert(&nextAlerts, alert)
                notifyIfAllowed(key: alert.id, title: alert.title, body: alert.detail)
            }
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
