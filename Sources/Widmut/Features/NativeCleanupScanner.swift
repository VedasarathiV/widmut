import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - Consistent Disk Metrics (Single Source of Truth)

struct AccurateDiskMetrics: Sendable {
    let isAvailable: Bool
    let totalBytes: Int64
    let physicalFreeBytes: Int64
    let availableInclPurgeableBytes: Int64
    let purgeableBytes: Int64
    let usedBytes: Int64

    static func current() -> AccurateDiskMetrics {
        // The Data volume carries the user's files; "/" is its sealed snapshot
        // sibling in the same APFS container. Query Data so the number matches
        // Finder and `diskutil` exactly.
        let dataVolume = URL(fileURLWithPath: "/System/Volumes/Data")
        let root = FileManager.default.fileExists(atPath: dataVolume.path) ? dataVolume : URL(fileURLWithPath: "/")
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        let vals = try? root.resourceValues(forKeys: keys)
        let total = Int64(vals?.volumeTotalCapacity ?? 0)
        let free = Int64(vals?.volumeAvailableCapacity ?? 0)
        let available = vals?.volumeAvailableCapacityForImportantUsage.map { Int64($0) } ?? free
        let isAvailable = vals?.volumeTotalCapacity != nil && vals?.volumeAvailableCapacity != nil && total > 0
        let purgeable = max(0, available - free)
        let used = max(0, total - available)
        return AccurateDiskMetrics(
            isAvailable: isAvailable,
            totalBytes: total,
            physicalFreeBytes: free,
            availableInclPurgeableBytes: available,
            purgeableBytes: purgeable,
            usedBytes: used
        )
    }
}

// MARK: - Interactive Cleanup Item & Category Models

struct CleanableFileEntry: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let sizeBytes: Int64
    let modifiedAt: Date
    let isDirectory: Bool
    /// Directory walks can continue after macOS denies a child. Keep that result usable,
    /// but label the size as a lower bound instead of presenting it as a complete total.
    var isPartialMeasurement: Bool = false

    var id: URL { url }
    var displayPath: String { (url.path as NSString).abbreviatingWithTildeInPath }
}

enum NativeCleanupCategoryKind: String, CaseIterable, Identifiable, Sendable {
    case userCaches = "User App Caches"
    case appSupport = "Application Support Hogs"
    case containers = "App Containers & Sandboxes"
    case developer = "Xcode & Developer Caches"
    case logs = "System & App Logs"
    case mailAndMessages = "Mail & Messages Attachments"
    case installers = "Old Installers (.dmg / .pkg)"
    case trash = "Trash Bin"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .userCaches: "internaldrive"
        case .appSupport: "shippingbox"
        case .containers: "cube.box"
        case .developer: "hammer"
        case .logs: "doc.text.magnifyingglass"
        case .mailAndMessages: "paperclip"
        case .installers: "opticaldiscdrive"
        case .trash: "trash"
        }
    }

    var safeByDefault: Bool {
        switch self {
        case .userCaches, .logs, .installers, .trash: true
        case .appSupport, .containers, .developer, .mailAndMessages: false
        }
    }

    var explanation: String {
        switch self {
        case .userCaches: "Regenerable app caches in ~/Library/Caches"
        case .appSupport: "Large folders in ~/Library/Application Support (review before trashing)"
        case .containers: "Sandboxed app data in ~/Library/Containers"
        case .developer: "Xcode DerivedData, Archives, CoreSimulator & package caches"
        case .logs: "Diagnostic & crash logs"
        case .mailAndMessages: "Downloaded email & iMessage attachments"
        case .installers: "Disk images and installers in ~/Downloads"
        case .trash: "Items currently sitting in ~/.Trash"
        }
    }
}

struct NativeCleanupCategory: Identifiable, Sendable {
    let kind: NativeCleanupCategoryKind
    var items: [CleanableFileEntry]

    var id: NativeCleanupCategoryKind { kind }
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.sizeBytes } }
    var hasPartialMeasurements: Bool { items.contains(where: \.isPartialMeasurement) }
}

private struct NativeCleanupScanResult: Sendable {
    let categories: [NativeCleanupCategory]
    let unreadableLocations: Int
}

private struct SnapshotInventory: Sendable {
    let names: [String]
    let failed: Bool
}

private struct FolderInventory: Sendable {
    let items: [CleanableFileEntry]
    let unreadableLocations: Int
}

// MARK: - Native Cleanup & System Data Scanner

@MainActor
final class NativeCleanupStore: ObservableObject {
    @Published var categories: [NativeCleanupCategory] = []
    @Published var snapshots: [String] = []
    @Published var selectedURLs = Set<URL>()
    @Published var activeCategory: NativeCleanupCategoryKind? = .userCaches
    @Published var scanning = false
    @Published var cleaning = false
    @Published var thinningSnapshots = false
    @Published var progressText = ""
    @Published var lastActionSummary: String?
    @Published var lastActionIsError = false
    @Published var scanWarningMessage: String?

    var onBusyChange: ((Bool) -> Void)?

    var totalFoundBytes: Int64 {
        categories.reduce(0) { $0 + $1.totalBytes }
    }

    var hasPartialMeasurements: Bool { categories.contains(where: \.hasPartialMeasurements) }

    var selectedBytes: Int64 {
        var sum: Int64 = 0
        for cat in categories {
            for item in cat.items where selectedURLs.contains(item.url) {
                sum += item.sizeBytes
            }
        }
        return sum
    }

    var selectedHasPartialMeasurements: Bool {
        categories.lazy.flatMap(\.items).contains { selectedURLs.contains($0.url) && $0.isPartialMeasurement }
    }

    func selectedCount(in kind: NativeCleanupCategoryKind) -> Int {
        categories.first(where: { $0.kind == kind })?.items.reduce(0) { count, item in
            count + (selectedURLs.contains(item.url) ? 1 : 0)
        } ?? 0
    }

    var selectedCategoryCount: Int {
        categories.reduce(0) { count, category in
            count + (category.items.contains { selectedURLs.contains($0.url) } ? 1 : 0)
        }
    }

    func scanAll(preservingActionStatus: Bool = false) {
        guard !scanning else { return }
        scanning = true
        onBusyChange?(true)
        if !preservingActionStatus {
            lastActionSummary = nil
            lastActionIsError = false
        }
        progressText = "Scanning System Data, caches, containers & installers…"
        let selectedBeforeScan = selectedURLs

        Task.detached(priority: .userInitiated) { [weak self, selectedBeforeScan] in
            let result = Self.performFullScan()
            let snapshotInventory = Self.listTimeMachineSnapshots()
            let cats = result.categories
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.categories = cats
                self.snapshots = snapshotInventory.names
                var warnings: [String] = []
                if result.unreadableLocations > 0 {
                    warnings.append("Skipped \(result.unreadableLocations.formatted()) protected or unreadable path(s). Their size isn’t included; folders with partial access are marked as lower-bound estimates.")
                }
                if snapshotInventory.failed {
                    warnings.append("macOS did not return Time Machine snapshot status.")
                }
                self.scanWarningMessage = warnings.isEmpty ? nil : warnings.joined(separator: " ")
                let availableURLs = Set(cats.flatMap(\.items).map(\.url))
                self.selectedURLs = selectedBeforeScan.intersection(availableURLs)
                if !cats.contains(where: { $0.kind == self.activeCategory }),
                   let firstNonEmpty = cats.first(where: { !$0.items.isEmpty }) {
                    self.activeCategory = firstNonEmpty.kind
                }
                self.scanning = false
                self.onBusyChange?(false)
                self.progressText = "Found \(self.totalFoundBytes.bytesText) across \(cats.flatMap(\.items).count) items."
            }
        }
    }

    func toggle(_ url: URL) {
        guard !scanning, !cleaning else { return }
        if selectedURLs.contains(url) { selectedURLs.remove(url) }
        else { selectedURLs.insert(url) }
    }

    func clearSelection() {
        guard !scanning, !cleaning else { return }
        selectedURLs.removeAll()
    }

    func selectCategory(_ kind: NativeCleanupCategoryKind, select: Bool) {
        guard !scanning, !cleaning else { return }
        guard let cat = categories.first(where: { $0.kind == kind }) else { return }
        for item in cat.items {
            if select { selectedURLs.insert(item.url) }
            else { selectedURLs.remove(item.url) }
        }
    }

    func moveSelectedToTrash() {
        guard !selectedURLs.isEmpty, !scanning, !cleaning else { return }
        cleaning = true
        lastActionSummary = nil
        lastActionIsError = false
        let targets = selectedURLs
        let allItems = categories.flatMap(\.items).filter { targets.contains($0.url) }

        Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            var trashed = 0
            var freed: Int64 = 0
            var failed = 0
            var trashedURLs = Set<URL>()

            for item in allItems {
                do {
                    try fm.trashItem(at: item.url, resultingItemURL: nil)
                    trashed += 1
                    freed += item.sizeBytes
                    trashedURLs.insert(item.url)
                } catch {
                    failed += 1
                }
            }

            let finalTrashed = trashed
            let finalFreed = freed
            let finalFailed = failed
            let finalTrashedURLs = trashedURLs
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cleaning = false
                self.selectedURLs.subtract(finalTrashedURLs)
                self.lastActionSummary = "Moved \(finalTrashed) item(s) to Trash (\(finalFreed.bytesText))." +
                    (finalFailed > 0 ? " Couldn’t move \(finalFailed) item(s); they remain selected for review." : "")
                self.lastActionIsError = finalFailed > 0
                self.scanAll(preservingActionStatus: true)
            }
        }
    }

    func thinLocalSnapshots() {
        guard !cleaning, !scanning, !snapshots.isEmpty else { return }
        cleaning = true
        thinningSnapshots = true
        lastActionSummary = nil
        lastActionIsError = false
        Task.detached(priority: .userInitiated) { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
            p.arguments = ["thinlocalsnapshots", "/", "21474836480", "4"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            var status: Int32 = -1
            var launchError: String?
            do {
                try p.run()
                p.waitUntilExit()
                status = p.terminationStatus
            } catch {
                launchError = error.localizedDescription
            }
            let snapshotInventory = Self.listTimeMachineSnapshots()
            let remaining = snapshotInventory.names
            let finalStatus = status
            let finalLaunchError = launchError
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.snapshots = remaining
                self.cleaning = false
                self.thinningSnapshots = false
                self.lastActionIsError = finalStatus != 0 || snapshotInventory.failed
                self.lastActionSummary = finalStatus == 0 && !snapshotInventory.failed
                    ? "macOS completed the snapshot thinning request. Remaining snapshots: \(remaining.count)."
                    : "macOS couldn’t confirm snapshot thinning (exit \(finalStatus))." + (finalLaunchError.map { " \($0)" } ?? "")
            }
        }
    }

    // MARK: - Parallel Directory Walkers

    private nonisolated static func performFullScan() -> NativeCleanupScanResult {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lib = home.appendingPathComponent("Library")

        let specs: [(NativeCleanupCategoryKind, [URL], Int64)] = [
            (.userCaches, [lib.appendingPathComponent("Caches")], 1_000_000),
            (.appSupport, [lib.appendingPathComponent("Application Support")], 50_000_000),
            (.containers, [lib.appendingPathComponent("Containers"), lib.appendingPathComponent("Group Containers")], 50_000_000),
            (.developer, [
                lib.appendingPathComponent("Developer/Xcode/DerivedData"),
                lib.appendingPathComponent("Developer/Xcode/Archives"),
                lib.appendingPathComponent("Developer/CoreSimulator/Devices"),
                home.appendingPathComponent(".npm"),
                home.appendingPathComponent(".cargo/registry"),
            ], 5_000_000),
            (.logs, [lib.appendingPathComponent("Logs")], 500_000),
            (.mailAndMessages, [
                lib.appendingPathComponent("Mail Downloads"),
                lib.appendingPathComponent("Messages/Attachments"),
            ], 1_000_000),
            (.trash, [home.appendingPathComponent(".Trash")], 1),
        ]

        var results: [NativeCleanupCategory] = []
        var unreadableLocations = 0
        for (kind, roots, minBytes) in specs {
            var entries: [CleanableFileEntry] = []
            for root in roots {
                let inventory = immediateChildrenSizes(in: root, minBytes: minBytes)
                entries.append(contentsOf: inventory.items)
                unreadableLocations += inventory.unreadableLocations
            }
            entries.sort { $0.sizeBytes > $1.sizeBytes }
            results.append(NativeCleanupCategory(kind: kind, items: entries))
        }

        // Installers in ~/Downloads
        let installers = findInstallers(in: home.appendingPathComponent("Downloads"))
        results.append(NativeCleanupCategory(kind: .installers, items: installers.items))
        unreadableLocations += installers.unreadableLocations

        return NativeCleanupScanResult(
            categories: results.sorted { $0.totalBytes > $1.totalBytes },
            unreadableLocations: unreadableLocations
        )
    }

    private nonisolated static func immediateChildrenSizes(in dir: URL, minBytes: Int64) -> FolderInventory {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return FolderInventory(items: [], unreadableLocations: 0) }
        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return FolderInventory(items: [], unreadableLocations: 1)
        }

        var items: [CleanableFileEntry] = []
        var unreadable = 0
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix("com.apple.") && (dir.lastPathComponent == "Application Support" || dir.lastPathComponent == "Containers") {
                continue
            }
            let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            if vals == nil { unreadable += 1; continue }
            if vals?.isSymbolicLink == true { continue }
            let isDir = vals?.isDirectory ?? false
            let measured = isDir ? allocatedDirSize(child) : (Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? 0), 0)
            let size = measured.0
            unreadable += measured.1
            if !isDir, vals?.totalFileAllocatedSize == nil && vals?.fileAllocatedSize == nil {
                unreadable += 1
                continue
            }
            guard size >= minBytes else { continue }
            items.append(CleanableFileEntry(
                url: child,
                name: name,
                sizeBytes: size,
                modifiedAt: vals?.contentModificationDate ?? Date(),
                isDirectory: isDir,
                isPartialMeasurement: measured.1 > 0
            ))
        }
        return FolderInventory(items: items, unreadableLocations: unreadable)
    }

    private nonisolated static func findInstallers(in downloads: URL) -> FolderInventory {
        let fm = FileManager.default
        let exts: Set<String> = ["dmg", "pkg", "iso", "xip"]
        guard fm.fileExists(atPath: downloads.path) else { return FolderInventory(items: [], unreadableLocations: 0) }
        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(
                at: downloads,
                includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return FolderInventory(items: [], unreadableLocations: 1)
        }

        var list: [CleanableFileEntry] = []
        var unreadable = 0
        for child in children where exts.contains(child.pathExtension.lowercased()) {
            let vals = try? child.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey])
            if vals == nil { unreadable += 1; continue }
            let size = Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? 0)
            if vals?.totalFileAllocatedSize == nil && vals?.fileAllocatedSize == nil { unreadable += 1; continue }
            guard size > 0 else { continue }
            list.append(CleanableFileEntry(
                url: child,
                name: child.lastPathComponent,
                sizeBytes: size,
                modifiedAt: vals?.contentModificationDate ?? Date(),
                isDirectory: false
            ))
        }
        return FolderInventory(items: list.sorted { $0.sizeBytes > $1.sizeBytes }, unreadableLocations: unreadable)
    }

    private nonisolated static func allocatedDirSize(_ url: URL) -> (Int64, Int) {
        let fm = FileManager.default
        var unreadable = 0
        guard let enumr = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey, .isUbiquitousItemKey],
            options: [],
            errorHandler: { _, _ in
                unreadable += 1
                return true
            }
        ) else { return (0, 1) }
        var total: Int64 = 0
        for case let fileURL as URL in enumr {
            guard let vals = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey, .isUbiquitousItemKey]) else {
                unreadable += 1
                continue
            }
            guard vals.isRegularFile == true, vals.isUbiquitousItem != true else { continue }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileAllocatedSize ?? 0)
        }
        return (total, unreadable)
    }

    private nonisolated static func listTimeMachineSnapshots() -> SnapshotInventory {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        p.arguments = ["listlocalsnapshots", "/"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return SnapshotInventory(names: [], failed: true) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
            return SnapshotInventory(names: [], failed: true)
        }
        let names = text.split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("com.apple.TimeMachine.") }
        return SnapshotInventory(names: names, failed: false)
    }
}
