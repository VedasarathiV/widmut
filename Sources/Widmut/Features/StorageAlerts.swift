import AppKit
import Foundation
import UserNotifications

enum DiskCapacity {
    /// The one free-space source for the whole app: the Data volume's physical
    /// free bytes from `AccurateDiskMetrics`. Never the home-folder attribute,
    /// which can disagree with Finder, and never free + purgeable.
    static func available() -> Int64? {
        let metrics = AccurateDiskMetrics.current()
        return metrics.isAvailable ? metrics.physicalFreeBytes : nil
    }
}

@MainActor
final class StorageAlertMonitor {
    static let enabledKey = "storageAlert.enabled"
    static let thresholdKey = "storageAlert.thresholdGB"
    private static let reportedKey = "storageAlert.reportedBelowThreshold"
    private let center = UNUserNotificationCenter.current()
    private var timer: Timer?
    private var activeObserver: NSObjectProtocol?

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    var thresholdBytes: Int64 {
        let value = UserDefaults.standard.double(forKey: Self.thresholdKey)
        let gib = value > 0 ? value : 20
        return Int64(gib * 1_073_741_824)
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.checkNow() }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.checkNow() }
        }
        Task { await checkNow() }
    }

    func enable() async -> Bool {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            guard granted else { return false }
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            UserDefaults.standard.set(false, forKey: Self.reportedKey)
            await checkNow()
            return true
        } catch {
            return false
        }
    }

    func disable() {
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        center.removePendingNotificationRequests(withIdentifiers: ["widmut.low-storage"])
    }

    func thresholdChanged() {
        UserDefaults.standard.set(false, forKey: Self.reportedKey)
        Task { await checkNow() }
    }

    func checkNow() async {
        guard let free = DiskCapacity.available() else { return }
        guard enabled else { return }
        if free >= thresholdBytes {
            UserDefaults.standard.set(false, forKey: Self.reportedKey)
            return
        }
        guard !UserDefaults.standard.bool(forKey: Self.reportedKey) else { return }

        let content = UNMutableNotificationContent()
        content.title = "Mac storage is getting low"
        content.body = "About \(free.bytesText) is available. Open Widmut to review what’s using space."
        content.sound = .default
        let request = UNNotificationRequest(identifier: "widmut.low-storage", content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false))
        do {
            try await center.add(request)
            UserDefaults.standard.set(true, forKey: Self.reportedKey)
        } catch {
            // The app stays useful when Notification Center is disabled; no file action is taken.
        }
    }

    deinit {
        timer?.invalidate()
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }
}
