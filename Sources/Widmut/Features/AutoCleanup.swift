import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications

enum AutoCleanupTrigger: String, CaseIterable, Identifiable {
    case weekly
    case lowStorage

    var id: String { rawValue }
    var title: String { self == .weekly ? "Once a week" : "When free space is low" }
}

enum AutoCleanupSchedulePolicy {
    static let weeklyInterval: TimeInterval = 7 * 24 * 60 * 60

    static func isDue(trigger: AutoCleanupTrigger, lastRun: TimeInterval, now: TimeInterval,
                      freeBytes: Int64?, thresholdGB: Double, force: Bool = false) -> Bool {
        if force { return true }
        switch trigger {
        case .weekly:
            return lastRun > 0 && now - lastRun >= weeklyInterval
        case .lowStorage:
            guard let freeBytes else { return false }
            let gigabytes = thresholdGB > 0 ? thresholdGB : 20
            return Double(freeBytes) < gigabytes * 1_073_741_824 &&
                (lastRun == 0 || now - lastRun >= 24 * 60 * 60)
        }
    }

    static func retryAfterSkippedRun(at now: TimeInterval, skipped: Bool) -> TimeInterval {
        skipped ? now + 30 * 60 : 0
    }
}

enum AutoCleanupCache: String, CaseIterable, Identifiable, Sendable {
    case npm
    case pip
    case yarn
    case homebrew
    case xcode
    case browsers

    /// The first-run schedule is limited to regenerable developer/package caches. Browser
    /// caches remain opt-in because clearing them can make sites load more slowly at first.
    static let weeklyPreset: Set<AutoCleanupCache> = [.npm, .pip, .yarn, .homebrew, .xcode]

    static let developerCaches: [AutoCleanupCache] = [.npm, .pip, .yarn, .homebrew, .xcode]

    var id: String { rawValue }
    var title: String {
        switch self {
        case .npm: "npm downloads"
        case .pip: "Python pip downloads"
        case .yarn: "Yarn packages"
        case .homebrew: "Homebrew downloads"
        case .xcode: "Xcode build data"
        case .browsers: "Browser caches"
        }
    }

    var detail: String {
        switch self {
        case .npm: "~/.npm/_cacache"
        case .pip: "~/Library/Caches/pip and ~/.cache/pip"
        case .yarn: "~/.yarn/cache and ~/Library/Caches/Yarn"
        case .homebrew: "brew --cache/downloads"
        case .xcode: "~/Library/Developer/Xcode/DerivedData"
        case .browsers: "Safari · Chrome · Firefox · Brave caches"
        }
    }

    var relativePaths: [String] {
        switch self {
        case .npm: [".npm/_cacache"]
        case .pip: ["Library/Caches/pip", ".cache/pip"]
        case .yarn: [".yarn/cache", "Library/Caches/Yarn"]
        case .homebrew: []
        case .xcode: ["Library/Developer/Xcode/DerivedData"]
        case .browsers: ["Library/Caches/com.apple.Safari", "Library/Caches/Google/Chrome",
                         "Library/Caches/Firefox", "Library/Caches/BraveSoftware/Brave-Browser"]
        }
    }

}

struct AutoCleanupCachePreview: Identifiable, Sendable {
    let cache: AutoCleanupCache
    let folderCount: Int
    let fileCount: Int
    let bytes: Int64
    let complete: Bool
    var id: String { cache.id }
}

struct AutoCleanupPreviewSnapshot: Sendable {
    let selected: Set<AutoCleanupCache>
    let rows: [AutoCleanupCachePreview]
    let checkedAt: Date
    var totalBytes: Int64 { rows.reduce(0) { $0 + $1.bytes } }
    var totalFiles: Int { rows.reduce(0) { $0 + $1.fileCount } }
}

enum AutoCleanupPreviewScanner {
    static func scan(_ selected: Set<AutoCleanupCache>, home: URL, homebrewCacheRoot: URL? = nil) -> AutoCleanupPreviewSnapshot {
        let fm = FileManager.default
        var rows: [AutoCleanupCachePreview] = []
        for cache in AutoCleanupCache.allCases where selected.contains(cache) {
            var folders = 0
            var files = 0
            var bytes: Int64 = 0
            var complete = true
            let roots: [URL]
            if cache == .homebrew {
                roots = homebrewCacheRoot.flatMap { AutoCleanupPathResolver.resolveHomebrewDownloads(cacheRoot: $0) }.map { [$0] } ?? []
            } else {
                roots = cache.relativePaths.compactMap { AutoCleanupPathResolver.resolve(home: home, relativePath: $0) }
            }
            for root in roots {
                folders += 1
                let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
                guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
                    errorHandler: { _, _ in complete = false; return true }) else {
                    complete = false
                    continue
                }
                for case let url as URL in enumerator {
                    guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                        complete = false
                        continue
                    }
                    if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                    guard values.isRegularFile == true else { continue }
                    files += 1
                    bytes += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                }
            }
            rows.append(.init(cache: cache, folderCount: folders, fileCount: files, bytes: bytes, complete: complete))
        }
        return .init(selected: selected, rows: rows, checkedAt: Date())
    }
}

struct AutoCleanupExecutionResult: Sendable {
    var removed: [String] = []
    var missing: [String] = []
    var skipped: [String] = []
    var failed: [String] = []
}

enum AutoCleanupOpenHandleState: Equatable, Sendable {
    case idle
    case open
    case unknown(String)
}

struct AutoCleanupHistoryRecord: Codable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let trigger: String
    let selected: [String]
    let removed: [String]
    let skipped: [String]
    let failed: [String]
    let freeBefore: Int64?
    let freeAfter: Int64?
    let message: String

    var freeSpaceDelta: Int64? {
        guard let freeBefore, let freeAfter else { return nil }
        return freeAfter - freeBefore
    }
}

enum AutoCleanupPathResolver {
    static func resolveHomebrewDownloads(cacheRoot: URL) -> URL? {
        let root = cacheRoot.standardizedFileURL
        guard root.path != "/", root.resolvingSymlinksInPath().standardizedFileURL.path == root.path,
              isRealDirectory(root) else { return nil }
        let downloads = root.appendingPathComponent("downloads", isDirectory: true).standardizedFileURL
        guard downloads.deletingLastPathComponent().path == root.path,
              downloads.resolvingSymlinksInPath().standardizedFileURL.path == downloads.path,
              isRealDirectory(downloads) else { return nil }
        return downloads
    }

    static func resolve(home: URL, relativePath: String) -> URL? {
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":" ) }) else { return nil }
        let base = home.standardizedFileURL
        guard isRealDirectory(base) else { return nil }
        var current = base
        for component in components {
            current.appendPathComponent(component, isDirectory: true)
            guard isRealDirectory(current) else { return nil }
        }
        let homePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard current.path.hasPrefix(homePrefix), current.path != base.path else { return nil }
        return current
    }

    static func identityChain(for url: URL) -> [AutoCleanupPathIdentity]? {
        let standardized = url.standardizedFileURL
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        var identities: [AutoCleanupPathIdentity] = []
        let components = standardized.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component, isDirectory: true)
            var metadata = stat()
            guard lstat(current.path, &metadata) == 0 else { return nil }
            let kind = metadata.st_mode & S_IFMT
            let isTarget = index == components.count - 1
            guard isTarget ? kind == S_IFDIR : (kind == S_IFDIR || kind == S_IFLNK) else { return nil }
            identities.append(.init(path: current.path, device: UInt64(metadata.st_dev), inode: UInt64(metadata.st_ino)))
        }
        return identities.isEmpty ? nil : identities
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { return false }
        return (metadata.st_mode & S_IFMT) == S_IFDIR
    }
}

struct AutoCleanupPathIdentity: Equatable, Sendable {
    let path: String
    let device: UInt64
    let inode: UInt64
}

private final class AutoCleanupProbeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var hasBytes = false

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !hasBytes
    }

    func drain(_ handle: FileHandle) {
        while let chunk = try? handle.read(upToCount: 8192), !chunk.isEmpty {
            lock.lock()
            hasBytes = true
            lock.unlock()
        }
    }
}

enum AutoCleanupOpenHandleProbe {
    static func state(at directory: URL, timeout: TimeInterval = 4) -> AutoCleanupOpenHandleState {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/lsof"),
              AutoCleanupPathResolver.identityChain(for: directory) != nil else { return .unknown("lsof unavailable or unsafe directory") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-F", "n", "+D", directory.path]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in terminated.signal() }
        do {
            try process.run()
        } catch {
            return .unknown("could not start lsof")
        }
        let pid = process.processIdentifier
        Mole.track(pid: pid)
        output.fileHandleForWriting.closeFile()
        errors.fileHandleForWriting.closeFile()

        let outputCapture = AutoCleanupProbeCapture()
        let errorCapture = AutoCleanupProbeCapture()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            outputCapture.drain(output.fileHandleForReading)
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            errorCapture.drain(errors.fileHandleForReading)
            readers.leave()
        }

        var timedOut = terminated.wait(timeout: .now() + timeout) == .timedOut
        var exited = !timedOut
        if timedOut {
            Mole.signalTree(pid, SIGTERM)
            exited = terminated.wait(timeout: .now() + 1) == .success
            if !exited {
                Mole.signalTree(pid, SIGKILL)
                exited = terminated.wait(timeout: .now() + 1) == .success
            }
        }
        if exited { process.waitUntilExit() }
        if readers.wait(timeout: .now() + 1) == .timedOut { timedOut = true }
        Mole.untrack(pid: pid)
        guard !timedOut else { return .unknown("lsof timed out") }
        guard exited else { return .unknown("lsof did not exit") }
        guard errorCapture.isEmpty else { return .unknown("lsof returned a diagnostic") }

        if !outputCapture.isEmpty { return .open }
        return process.terminationStatus == 1 ? .idle : .unknown("lsof exit status \(process.terminationStatus)")
    }
}

enum AutoCleanupExecutor {
    static func run(selected: Set<AutoCleanupCache>, home: URL, activeCommands: [String]?,
                    homebrewCacheRoot: URL? = nil,
                    openHandleProbe: ((URL) -> AutoCleanupOpenHandleState)? = nil) -> AutoCleanupExecutionResult {
        var result = AutoCleanupExecutionResult()
        for category in AutoCleanupCache.allCases where selected.contains(category) {
            guard let activeCommands else {
                result.skipped.append("Could not check whether package managers are running")
                continue
            }
            if activeCommands.contains(where: { command in isUsingCache(command, category: category) }) {
                result.skipped.append("\(category.title) (package manager is running)")
                continue
            }
            let paths: [URL]
            if category == .homebrew {
                paths = homebrewCacheRoot.flatMap { AutoCleanupPathResolver.resolveHomebrewDownloads(cacheRoot: $0) }.map { [$0] } ?? []
            } else {
                paths = category.relativePaths.compactMap { AutoCleanupPathResolver.resolve(home: home, relativePath: $0) }
            }
            if paths.isEmpty { result.missing.append("\(category.title) (not found or unsafe path)") }
            for url in paths {
                guard let identity = AutoCleanupPathResolver.identityChain(for: url) else {
                    result.skipped.append("\(category.title) (cache path changed or could not be verified)")
                    continue
                }
                let handleState = openHandleProbe?(url) ?? AutoCleanupOpenHandleProbe.state(at: url)
                switch handleState {
                case .open:
                    result.skipped.append("\(category.title) (files are open)")
                    continue
                case .unknown:
                    result.skipped.append("\(category.title) (open files could not be checked)")
                    continue
                case .idle:
                    break
                }
                guard AutoCleanupPathResolver.identityChain(for: url) == identity else {
                    result.skipped.append("\(category.title) (cache path changed during safety check)")
                    continue
                }
                do {
                    try FileManager.default.removeItem(at: url)
                    result.removed.append(category.title)
                } catch {
                    result.failed.append("\(category.title): \(error.localizedDescription)")
                }
            }
        }
        return result
    }

    private static func isUsingCache(_ command: String, category: AutoCleanupCache) -> Bool {
        let tokens = command.lowercased().split(whereSeparator: \.isWhitespace).map { token in
            URL(fileURLWithPath: String(token)).lastPathComponent
        }
        let hasTool = { (names: [String]) in tokens.contains { token in names.contains { name in token == name || token.hasPrefix(name + "-") } } }
        let hasSubcommand = { (verbs: Set<String>) in tokens.contains { verbs.contains($0) } }
        switch category {
        case .npm:
            return hasTool(["npx"]) || (hasTool(["npm", "pnpm"]) && hasSubcommand(["install", "ci", "add", "update", "cache", "fetch"]))
        case .pip:
            return (hasTool(["pip", "pip3", "uv"]) && hasSubcommand(["install", "download", "wheel", "cache", "sync"])) ||
                (tokens.contains("-m") && tokens.contains("pip"))
        case .yarn:
            return hasTool(["yarn"]) && hasSubcommand(["install", "add", "cache", "up", "upgrade"])
        case .homebrew:
            return hasTool(["brew", "brew.rb"]) && hasSubcommand(["install", "upgrade", "reinstall", "fetch", "update", "cleanup", "bundle", "cask"])
        case .xcode:
            return hasTool(["xcodebuild"]) || (hasTool(["swift"]) && hasSubcommand(["build", "test"])) ||
                tokens.contains("xcode") || command.lowercased().contains("xcode.app/contents/macos/xcode")
        case .browsers:
            let value = command.lowercased()
            return ["safari", "google chrome", "chrome helper", "firefox", "brave browser"].contains { value.contains($0) }
        }
    }
}

enum AutoCleanupProcessProbe {
    static func homebrewCacheRoot() -> URL? {
        var candidates: [URL] = []
        if let configured = ProcessInfo.processInfo.environment["HOMEBREW_BREW_FILE"], configured.hasPrefix("/") {
            candidates.append(URL(fileURLWithPath: configured))
        }
        candidates += [URL(fileURLWithPath: "/opt/homebrew/bin/brew"), URL(fileURLWithPath: "/usr/local/bin/brew")]
        guard let brew = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { return nil }
        guard let text = try? BoundedProcessRunner.capture(brew, arguments: ["--cache"], timeout: 5) else { return nil }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    static func activeCommands() -> [String]? {
        guard let text = try? BoundedProcessRunner.capture(URL(fileURLWithPath: "/bin/ps"),
                                                          arguments: ["-axo", "command="], timeout: 5) else { return nil }
        return text.split(separator: "\n").map(String.init)
    }
}

@MainActor
final class AutoCleanupScheduler: ObservableObject {
    static let enabledKey = "safeAutoCleanup.enabled"
    static let triggerKey = "safeAutoCleanup.trigger"
    static let thresholdKey = "safeAutoCleanup.thresholdGB"
    static let categoriesKey = "safeAutoCleanup.categories"
    static let lastRunKey = "safeAutoCleanup.lastRun"
    static let lastMessageKey = "safeAutoCleanup.lastMessage"
    static let lastMessageTriggerKey = "safeAutoCleanup.lastMessageTrigger"
    static let historyKey = "safeAutoCleanup.history"
    static let setupPromptedKey = "safeAutoCleanup.weeklySetupPrompted"

    private let defaults = UserDefaults.standard
    private let center = UNUserNotificationCenter.current()
    private var timer: Timer?
    private var activeObserver: NSObjectProtocol?
    private var running = false
    @Published private(set) var enabled: Bool
    @Published private(set) var configuredCacheCount: Int
    @Published private(set) var history: [AutoCleanupHistoryRecord]
    @Published private(set) var firstRunSetupPending: Bool
    var onStorageChanged: (() -> Void)?

    init() {
        let defaults = UserDefaults.standard
        let hasSavedSelection = defaults.object(forKey: Self.categoriesKey) != nil
        if !hasSavedSelection {
            defaults.set(AutoCleanupCache.weeklyPreset.map(\.rawValue).sorted().joined(separator: ","), forKey: Self.categoriesKey)
        }
        if !defaults.bool(forKey: Self.setupPromptedKey) && !defaults.bool(forKey: Self.enabledKey) {
            defaults.set(AutoCleanupTrigger.weekly.rawValue, forKey: Self.triggerKey)
        }
        enabled = defaults.bool(forKey: Self.enabledKey)
        configuredCacheCount = (defaults.string(forKey: Self.categoriesKey) ?? "")
            .split(separator: ",").compactMap { AutoCleanupCache(rawValue: String($0)) }.count
        firstRunSetupPending = !defaults.bool(forKey: Self.enabledKey) && !defaults.bool(forKey: Self.setupPromptedKey)
        if let data = UserDefaults.standard.data(forKey: Self.historyKey),
           let records = try? JSONDecoder().decode([AutoCleanupHistoryRecord].self, from: data) {
            history = records
        } else {
            history = []
        }
    }

    func markFirstRunSetupPresented() {
        guard firstRunSetupPending else { return }
        defaults.set(true, forKey: Self.setupPromptedKey)
        firstRunSetupPending = false
    }

    var selectedCaches: Set<AutoCleanupCache> {
        let values = (defaults.string(forKey: Self.categoriesKey) ?? "")
            .split(separator: ",").compactMap { AutoCleanupCache(rawValue: String($0)) }
        return Set(values)
    }

    func setSelectedCaches(_ selected: Set<AutoCleanupCache>) {
        defaults.set(selected.map(\.rawValue).sorted().joined(separator: ","), forKey: Self.categoriesKey)
        configuredCacheCount = selected.count
    }

    func preview(_ selected: Set<AutoCleanupCache>) async -> AutoCleanupPreviewSnapshot {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        return await Task.detached(priority: .utility) {
            let brewRoot = selected.contains(.homebrew) ? AutoCleanupProcessProbe.homebrewCacheRoot() : nil
            return AutoCleanupPreviewScanner.scan(selected, home: home, homebrewCacheRoot: brewRoot)
        }.value
    }

    func start() {
        guard timer == nil, !AppModel.reviewMode else { return }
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
        guard !selectedCaches.isEmpty else { return false }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            guard granted else { return false }
            let trigger = AutoCleanupTrigger(rawValue: defaults.string(forKey: Self.triggerKey) ?? "weekly") ?? .weekly
            // Weekly runs begin a week after opt-in. A low-space rule can run at the next check.
            defaults.set(trigger == .weekly ? Date().timeIntervalSince1970 : 0, forKey: Self.lastRunKey)
            defaults.set(true, forKey: Self.enabledKey)
            defaults.set("", forKey: Self.lastMessageKey)
            defaults.set("", forKey: Self.lastMessageTriggerKey)
            enabled = true
            await checkNow()
            return true
        } catch {
            return false
        }
    }

    func disable() {
        defaults.set(false, forKey: Self.enabledKey)
        enabled = false
        center.removePendingNotificationRequests(withIdentifiers: ["widmut.auto-cleanup"])
    }

    func checkNow(force: Bool = false) async {
        guard defaults.bool(forKey: Self.enabledKey), !running else { return }
        let selected = selectedCaches
        guard !selected.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let retryAfter = defaults.double(forKey: "safeAutoCleanup.retryAfter")
        guard force || now >= retryAfter else { return }

        let trigger = AutoCleanupTrigger(rawValue: defaults.string(forKey: Self.triggerKey) ?? "weekly") ?? .weekly
        let lastRun = defaults.double(forKey: Self.lastRunKey)
        let threshold = defaults.double(forKey: Self.thresholdKey)
        let due = AutoCleanupSchedulePolicy.isDue(trigger: trigger, lastRun: lastRun, now: now,
                                                  freeBytes: DiskCapacity.available(), thresholdGB: threshold,
                                                  force: force)
        guard due else { return }

        // The schedule is opt-in and should not run silently if macOS later
        // revokes notification access. Pause it and make the reason visible in
        // Settings instead of removing files with no completion notice.
        let notificationSettings = await center.notificationSettings()
        let canNotify = [.authorized, .provisional].contains(notificationSettings.authorizationStatus)
        guard canNotify else {
            let message = "Scheduled cleanup paused because Widmut can no longer send notifications. Re-enable Widmut notifications, review the selected caches, then turn the schedule on again."
            defaults.set(false, forKey: Self.enabledKey)
            defaults.set(message, forKey: Self.lastMessageKey)
            defaults.set(trigger.title, forKey: Self.lastMessageTriggerKey)
            enabled = false
            return
        }

        running = true
        defer { running = false }
        let before = DiskCapacity.available()
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let result = await Task.detached(priority: .utility) {
            let commands = AutoCleanupProcessProbe.activeCommands()
            let brewRoot = selected.contains(.homebrew) ? AutoCleanupProcessProbe.homebrewCacheRoot() : nil
            return AutoCleanupExecutor.run(selected: selected, home: home, activeCommands: commands,
                                           homebrewCacheRoot: brewRoot)
        }.value
        let after = DiskCapacity.available()
        if !result.removed.isEmpty { onStorageChanged?() }
        let delta = before.flatMap { old in after.map { $0 - old } }
        let message = Self.message(for: result, freeSpaceChange: delta)
        let record = AutoCleanupHistoryRecord(
            id: UUID(), date: Date(), trigger: force ? "Manual run" : trigger.title,
            selected: AutoCleanupCache.allCases.filter(selected.contains).map(\.title),
            removed: result.removed, skipped: result.skipped, failed: result.failed,
            freeBefore: before, freeAfter: after, message: message
        )
        append(record)
        if result.skipped.isEmpty { defaults.set(now, forKey: Self.lastRunKey) }
        defaults.set(AutoCleanupSchedulePolicy.retryAfterSkippedRun(at: now, skipped: !result.skipped.isEmpty),
                     forKey: "safeAutoCleanup.retryAfter")
        defaults.set(message, forKey: Self.lastMessageKey)
        defaults.set(force ? "Manual run" : trigger.title, forKey: Self.lastMessageTriggerKey)
        if !result.removed.isEmpty || !result.failed.isEmpty || !result.skipped.isEmpty {
            if !(await notify(message)) {
                defaults.set(message + " Widmut couldn’t show a notification; open Widmut to see this run.",
                             forKey: Self.lastMessageKey)
            }
        }
    }

    /// Performs a user-requested one-time cleanup without enabling the background schedule.
    /// The same active-process, open-file, and path-identity checks used by scheduled cleanup apply.
    func runSelectedOnce(_ selected: Set<AutoCleanupCache>) async -> AutoCleanupHistoryRecord? {
        guard !selected.isEmpty, !running else { return nil }
        running = true
        defer { running = false }

        let before = DiskCapacity.available()
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let result = await Task.detached(priority: .utility) {
            let commands = AutoCleanupProcessProbe.activeCommands()
            let brewRoot = selected.contains(.homebrew) ? AutoCleanupProcessProbe.homebrewCacheRoot() : nil
            return AutoCleanupExecutor.run(selected: selected, home: home, activeCommands: commands,
                                           homebrewCacheRoot: brewRoot)
        }.value
        let after = DiskCapacity.available()
        if !result.removed.isEmpty { onStorageChanged?() }
        let delta = before.flatMap { old in after.map { $0 - old } }
        let message = Self.message(for: result, freeSpaceChange: delta)
        let record = AutoCleanupHistoryRecord(
            id: UUID(), date: Date(), trigger: "Manual cleanup",
            selected: AutoCleanupCache.allCases.filter(selected.contains).map(\.title),
            removed: result.removed, skipped: result.skipped, failed: result.failed,
            freeBefore: before, freeAfter: after, message: message
        )
        append(record)
        defaults.set(message, forKey: Self.lastMessageKey)
        defaults.set("Manual cleanup", forKey: Self.lastMessageTriggerKey)
        return record
    }

    private func append(_ record: AutoCleanupHistoryRecord) {
        history.insert(record, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: Self.historyKey) }
    }

    nonisolated private static func message(for result: AutoCleanupExecutionResult, freeSpaceChange: Int64?) -> String {
        var pieces: [String] = []
        if !result.removed.isEmpty {
            let categories = Array(Set(result.removed)).sorted().joined(separator: ", ")
            pieces.append("Removed selected cache files from \(categories).")
            if let freeSpaceChange, freeSpaceChange > 0 {
                pieces.append("Mac free space rose by about \(freeSpaceChange.bytesText).")
            } else {
                pieces.append("Free-space reporting may take a moment to update.")
            }
        } else if !result.skipped.isEmpty {
            if result.skipped.contains(where: { $0.hasPrefix("Could not check") }) {
                pieces.append("Nothing was removed because Widmut couldn’t confirm that package managers were idle.")
            } else if result.skipped.contains(where: {
                $0.contains("files are open") || $0.contains("open files") || $0.contains("path changed") ||
                    $0.contains("could not be verified")
            }) {
                pieces.append("Nothing was removed because selected cache files were open or couldn’t be checked safely.")
            } else {
                pieces.append("Nothing was removed because a package manager may be using the selected cache.")
            }
        } else {
            pieces.append("No selected cache folders were found.")
        }
        if !result.removed.isEmpty && !result.skipped.isEmpty {
            pieces.append("Skipped some selected caches because an app was active or a safety check could not confirm the folder.")
        }
        if !result.failed.isEmpty { pieces.append("Some cache folders could not be removed: \(result.failed.joined(separator: "; ")).") }
        return pieces.joined(separator: " ")
    }

    private func notify(_ message: String) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = "Widmut finished scheduled cleanup"
        content.body = String(message.prefix(220))
        content.sound = .default
        let request = UNNotificationRequest(identifier: "widmut.auto-cleanup", content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false))
        do {
            try await center.add(request)
            return true
        } catch {
            return false
        }
    }

    deinit {
        timer?.invalidate()
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }
}
