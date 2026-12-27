import CryptoKit
import Darwin
import Foundation
import SwiftUI

// MARK: - APFS & Duplicate Detection Engine

struct DuplicateCandidate: Identifiable, Hashable, Sendable {
    let url: URL
    let size: Int64
    let modifiedAt: Date
    let inode: UInt64
    let device: Int32
    let linkCount: UInt16
    let cloneID: UInt64
    let sharesAllBlocks: Bool

    var id: URL { url }
    var name: String { url.lastPathComponent }
    var folder: String { (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }
    var isHardlink: Bool { linkCount > 1 }
}

struct DuplicateGroup: Identifiable, Sendable {
    let id: String
    let hash: String
    let fileSize: Int64
    let files: [DuplicateCandidate]

    var reclaimableBytes: Int64 {
        guard files.count > 1 else { return 0 }
        // Hardlinks and clones that already share all blocks do not free additional disk blocks when deleted
        var seenInodes = Set<String>()
        var seenClones = Set<UInt64>()
        var totalUniqueBlocks = 0
        for f in files {
            let inodeKey = "\(f.device):\(f.inode)"
            if seenInodes.contains(inodeKey) { continue }
            seenInodes.insert(inodeKey)
            if f.cloneID != 0 && f.sharesAllBlocks {
                if seenClones.contains(f.cloneID) { continue }
                seenClones.insert(f.cloneID)
            }
            totalUniqueBlocks += 1
        }
        return Int64(max(0, totalUniqueBlocks - 1)) * fileSize
    }
}

private struct DuplicateScanResult: Sendable {
    let groups: [DuplicateGroup]
    let incompletePaths: Int
}

enum DuplicateSmartSelection {
    case keepOldest
    case keepNewest
    case clear
}

enum DuplicateAPFS {
    private struct AttrList {
        var bitmapCount: UInt16
        var reserved: UInt16
        var commonAttr: UInt32
        var volAttr: UInt32
        var dirAttr: UInt32
        var fileAttr: UInt32
        var forkAttr: UInt32
    }

    private static let attrCmnextCloneID: UInt32 = 0x0000_0100
    private static let attrCmnextExtFlags: UInt32 = 0x0000_0200
    private static let efSharesAllBlocks: UInt64 = 0x0000_0040
    private static let fsoptAttrCmnExtended: UInt32 = 0x0000_0020

    static func probe(_ url: URL) -> (inode: UInt64, device: Int32, linkCount: UInt16, cloneID: UInt64, sharesAll: Bool, modified: Date, size: Int64)? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let mod = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        let size = Int64(st.st_size)
        var cloneID: UInt64 = 0
        var sharesAll = false

        var list = AttrList(
            bitmapCount: UInt16(ATTR_BIT_MAP_COUNT),
            reserved: 0,
            commonAttr: 0,
            volAttr: 0,
            dirAttr: 0,
            fileAttr: 0,
            forkAttr: attrCmnextCloneID | attrCmnextExtFlags
        )
        var buf = [UInt8](repeating: 0, count: 20)
        let rc = buf.withUnsafeMutableBytes { raw in
            getattrlist(
                url.path,
                &list,
                raw.baseAddress,
                raw.count,
                UInt32(FSOPT_NOFOLLOW) | fsoptAttrCmnExtended
            )
        }
        if rc == 0 {
            let len = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
            if len >= 20 {
                cloneID = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
                let flags = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt64.self) }
                sharesAll = (flags & efSharesAllBlocks) != 0
            }
        }
        return (st.st_ino, st.st_dev, st.st_nlink, cloneID, sharesAll, mod, size)
    }

    /// Reclaims disk space by replacing duplicate files with APFS copy-on-write clones of the keeper,
    /// preserving every file path on disk without deleting any user copy.
    static func consolidateWithClone(keeper: URL, target: URL) throws {
        guard keeper != target else { return }
        let fm = FileManager.default
        let staging = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).widmut-cow-\(UUID().uuidString.prefix(6))")
        let rc = clonefile(keeper.path, staging.path, 0)
        guard rc == 0 else {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "APFS clone failed (errno \(err)): \(String(cString: strerror(err)))"])
        }
        do {
            _ = try fm.replaceItemAt(target, withItemAt: staging, backupItemName: nil, options: [])
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}

enum DuplicateScanScope: String, CaseIterable, Identifiable {
    case allUserFolders = "All User Folders"
    case downloads = "Downloads"
    case documents = "Documents"
    case custom = "Custom Folder"

    var id: String { rawValue }
}

@MainActor
final class DuplicateStore: ObservableObject {
    @Published var scope: DuplicateScanScope = .allUserFolders
    @Published var rootFolder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    @Published var minSizeKB: Int = 10
    @Published var groups: [DuplicateGroup] = []
    @Published var selectedToTrash = Set<URL>()
    @Published var scanning = false
    @Published var working = false
    @Published var statusText = "Choose a folder and scan for exact byte-for-byte duplicates."
    @Published var lastActionMessage: String?
    @Published var error: String?
    @Published var scanIncompletePaths = 0

    var onBusyChange: ((Bool) -> Void)?
    private var scanTask: Task<Void, Never>?

    var totalReclaimableBytes: Int64 {
        groups.reduce(0) { $0 + $1.reclaimableBytes }
    }

    var selectedBytes: Int64 {
        var sum: Int64 = 0
        for g in groups {
            for f in g.files where selectedToTrash.contains(f.url) {
                sum += f.size
            }
        }
        return sum
    }

    var scanRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch scope {
        case .allUserFolders:
            return ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music"]
                .map { home.appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
        case .downloads:
            return [home.appendingPathComponent("Downloads")]
        case .documents:
            return [home.appendingPathComponent("Documents")]
        case .custom:
            return [rootFolder]
        }
    }

    func scan(preservingActionStatus: Bool = false) {
        scanTask?.cancel()
        let roots = scanRoots
        guard !roots.isEmpty else {
            scanning = false
            onBusyChange?(false)
            groups = []
            selectedToTrash.removeAll()
            scanIncompletePaths = 0
            error = "None of the selected folders is available to scan. Choose another folder or check Finder access."
            statusText = "No scan locations are available."
            return
        }
        scanning = true
        onBusyChange?(true)
        if !preservingActionStatus { error = nil }
        if !preservingActionStatus { lastActionMessage = nil }
        scanIncompletePaths = 0
        groups = []
        selectedToTrash.removeAll()
        let displayRoot = ((roots.first?.path ?? rootFolder.path) as NSString).abbreviatingWithTildeInPath
        statusText = scope == .allUserFolders
            ? "Scanning Desktop, Documents, Downloads, Pictures, Movies & Music…"
            : "Walking \(displayRoot)…"
        let minBytes = Int64(max(1, minSizeKB)) * 1024

        let store = self
        scanTask = Task.detached(priority: .userInitiated) {
            let result = Self.performScan(roots: roots, minBytes: minBytes) { msg in
                Task { @MainActor in
                    store.statusText = msg
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                store.scanning = false
                store.onBusyChange?(false)
                store.groups = result.groups
                store.scanIncompletePaths = result.incompletePaths
                store.applySelection(.keepOldest)
                if result.groups.isEmpty {
                    store.statusText = "No duplicate files ≥ \(store.minSizeKB) KB found."
                } else {
                    store.statusText = "Found \(result.groups.count) duplicate groups (up to \(store.totalReclaimableBytes.bytesText) estimated reclaimable). Extra copies are selected for your review; nothing was changed."
                }
                if result.incompletePaths > 0 {
                    store.statusText += " Scan incomplete: \(result.incompletePaths) path(s) could not be fully checked."
                }
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        scanning = false
        onBusyChange?(false)
        statusText = "Scan cancelled."
    }

    func applySelection(_ mode: DuplicateSmartSelection) {
        selectedToTrash.removeAll()
        guard mode != .clear else { return }
        for g in groups where g.files.count > 1 {
            let sorted = g.files.sorted {
                mode == .keepOldest ? $0.modifiedAt < $1.modifiedAt : $0.modifiedAt > $1.modifiedAt
            }
            for extra in sorted.dropFirst() {
                selectedToTrash.insert(extra.url)
            }
        }
    }

    func toggle(_ url: URL, in group: DuplicateGroup) {
        if selectedToTrash.contains(url) {
            selectedToTrash.remove(url)
        } else {
            // Safety: always keep at least one copy unselected
            let remaining = group.files.filter { $0.url != url && !selectedToTrash.contains($0.url) }
            guard !remaining.isEmpty else { return }
            selectedToTrash.insert(url)
        }
    }

    func trashSelected() {
        guard !selectedToTrash.isEmpty, !working else { return }
        working = true
        error = nil
        let targets = selectedToTrash
        let currentGroups = groups

        Task.detached(priority: .userInitiated) { [weak self] in
            var trashedCount = 0
            var freed: Int64 = 0
            var failures = 0
            let fm = FileManager.default

            for group in currentGroups {
                let keepers = group.files.filter { !targets.contains($0.url) }
                guard !keepers.isEmpty else { continue }
                for item in group.files where targets.contains(item.url) {
                    // Re-verify identity & hash before touching disk
                    guard let live = DuplicateAPFS.probe(item.url),
                          live.size == item.size,
                          Self.fullHash(item.url) == group.hash else {
                        failures += 1
                        continue
                    }
                    do {
                        try fm.trashItem(at: item.url, resultingItemURL: nil)
                        trashedCount += 1
                        freed += item.size
                    } catch {
                        failures += 1
                    }
                }
            }

            let finalTrashed = trashedCount
            let finalFreed = freed
            let finalFailures = failures
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.working = false
                self.lastActionMessage = "Moved \(finalTrashed) duplicate file(s) to Trash (\(finalFreed.bytesText) selected size)." + (finalFailures > 0 ? " \(finalFailures) skipped after verification or could not be moved." : "")
                self.error = finalFailures > 0 ? "Some selected files changed or could not be moved. Review the operation summary." : nil
                self.scan(preservingActionStatus: true)
            }
        }
    }

    /// Replaces extra copies with APFS Copy-on-Write clones pointing to the keeper's blocks.
    func consolidateSelectedWithAPFS() {
        guard !selectedToTrash.isEmpty, !working else { return }
        working = true
        error = nil
        let targets = selectedToTrash
        let currentGroups = groups

        Task.detached(priority: .userInitiated) { [weak self] in
            var consolidated = 0
            var saved: Int64 = 0
            var failures = 0

            for group in currentGroups {
                guard let keeper = group.files.first(where: { !targets.contains($0.url) }) else { continue }
                for item in group.files where targets.contains(item.url) {
                    if item.cloneID != 0 && item.cloneID == keeper.cloneID && item.sharesAllBlocks {
                        continue
                    }
                    guard Self.fullHash(item.url) == group.hash,
                          Self.fullHash(keeper.url) == group.hash else {
                        failures += 1
                        continue
                    }
                    do {
                        try DuplicateAPFS.consolidateWithClone(keeper: keeper.url, target: item.url)
                        consolidated += 1
                        saved += item.size
                    } catch {
                        failures += 1
                    }
                }
            }

            let finalConsolidated = consolidated
            let finalSaved = saved
            let finalFailures = failures
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.working = false
                self.lastActionMessage = "APFS-consolidated \(finalConsolidated) file(s) into copy-on-write clones (about \(finalSaved.bytesText) of file data now shared; all paths remain)." + (finalFailures > 0 ? " \(finalFailures) skipped after verification or could not be converted." : "")
                self.error = finalFailures > 0 ? "Some selected files changed or could not be consolidated. Review the operation summary." : nil
                self.scan(preservingActionStatus: true)
            }
        }
    }

    // MARK: - 3-Stage Pipeline

    private nonisolated static func performScan(
        roots: [URL],
        minBytes: Int64,
        onProgress: @Sendable (String) -> Void
    ) -> DuplicateScanResult {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .isUbiquitousItemKey]

        var bySize: [Int64: [DuplicateCandidate]] = [:]
        var scanned = 0
        var incompletePaths = 0

        for root in roots {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in
                    incompletePaths += 1
                    return true
                }
            ) else { incompletePaths += 1; continue }

            for case let url as URL in enumerator {
                if Task.isCancelled { return DuplicateScanResult(groups: [], incompletePaths: incompletePaths) }
                let name = url.lastPathComponent
                if name == "node_modules" || name == ".git" || name == "DerivedData" || name == "Library" {
                    enumerator.skipDescendants()
                    continue
                }
                guard let vals = try? url.resourceValues(forKeys: Set(keys)) else {
                    incompletePaths += 1
                    continue
                }
                guard vals.isRegularFile == true,
                      vals.isSymbolicLink != true,
                      vals.isUbiquitousItem != true else { continue }
                guard let info = DuplicateAPFS.probe(url) else { incompletePaths += 1; continue }
                guard info.size >= minBytes else { continue }

                scanned += 1
                if scanned % 500 == 0 {
                    onProgress("Indexed \(scanned) candidate files…")
                }

                let candidate = DuplicateCandidate(
                    url: url,
                    size: info.size,
                    modifiedAt: info.modified,
                    inode: info.inode,
                    device: info.device,
                    linkCount: info.linkCount,
                    cloneID: info.cloneID,
                    sharesAllBlocks: info.sharesAll
                )
                bySize[info.size, default: []].append(candidate)
            }
        }

        let sizeCandidates = bySize.values.filter { $0.count > 1 }
        onProgress("Hashing \(sizeCandidates.count) size-matched groups…")

        var byPartial: [String: [DuplicateCandidate]] = [:]
        for group in sizeCandidates {
            if Task.isCancelled { return DuplicateScanResult(groups: [], incompletePaths: incompletePaths) }
            for item in group {
                if let pHash = partialHash(item.url) {
                    byPartial["\(item.size)-\(pHash)", default: []].append(item)
                } else { incompletePaths += 1 }
            }
        }

        var byFull: [String: [DuplicateCandidate]] = [:]
        for group in byPartial.values where group.count > 1 {
            if Task.isCancelled { return DuplicateScanResult(groups: [], incompletePaths: incompletePaths) }
            for item in group {
                if let fHash = fullHash(item.url) {
                    byFull[fHash, default: []].append(item)
                } else { incompletePaths += 1 }
            }
        }

        let groups: [DuplicateGroup] = byFull.compactMap { hash, items -> DuplicateGroup? in
            guard items.count > 1, let first = items.first else { return nil }
            // Filter out groups where every item is the exact same hardlink inode
            let uniqueInodes = Set(items.map { "\($0.device):\($0.inode)" })
            guard uniqueInodes.count > 1 || items.count > 1 else { return nil }
            return DuplicateGroup(
                id: hash,
                hash: hash,
                fileSize: first.size,
                files: items.sorted { $0.modifiedAt < $1.modifiedAt }
            )
        }
        .sorted { $0.reclaimableBytes > $1.reclaimableBytes }
        return DuplicateScanResult(groups: groups, incompletePaths: incompletePaths)
    }

    private nonisolated static func partialHash(_ url: URL, byteCount: Int = 4096) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: byteCount)
        guard !data.isEmpty else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func fullHash(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 65_536)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Duplicates UI

struct DuplicatesPage: View {
    @ObservedObject var store: DuplicateStore
    @ViewState private var confirmTrash: ConfirmAction?
    @ViewState private var confirmAPFS: ConfirmAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            GlowCard(glow: .violet, style: .rim, busy: store.scanning || store.working) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        Picker("Scope", selection: $store.scope) {
                            ForEach(DuplicateScanScope.allCases) { sc in
                                Text(sc.rawValue).tag(sc)
                            }
                        }
                        .frame(width: 170)

                        if store.scope == .custom {
                            Text((store.rootFolder.path as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                            Button("Choose Folder…") { pickFolder() }.buttonStyle(.pillSecondary)
                        }
                        Spacer()
                        Picker("Min Size", selection: $store.minSizeKB) {
                            Text("≥ 10 KB").tag(10)
                            Text("≥ 50 KB").tag(50)
                            Text("≥ 1 MB").tag(1024)
                            Text("≥ 10 MB").tag(10_240)
                        }
                        .frame(width: 150)
                        if store.scanning {
                            Button("Stop") { store.cancelScan() }.buttonStyle(.pillSecondary)
                        } else {
                            Button("Scan Duplicates") { store.scan() }.buttonStyle(.pill)
                        }
                    }

                    HStack(spacing: 10) {
                        if store.scanning {
                            ProgressView().controlSize(.small)
                        }
                        Text(store.statusText)
                            .font(.system(size: 13))
                            .foregroundStyle(store.scanIncompletePaths > 0 ? Theme.warning : Theme.secondaryText)
                        Spacer()
                        if !store.groups.isEmpty {
                            Button("Keep Oldest") { store.applySelection(.keepOldest) }.buttonStyle(.pillSecondary)
                            Button("Keep Newest") { store.applySelection(.keepNewest) }.buttonStyle(.pillSecondary)
                            Button("Clear") { store.applySelection(.clear) }.buttonStyle(.pillSecondary)
                        }
                    }

                    if let msg = store.lastActionMessage {
                        Tag(text: msg, color: store.error == nil ? Theme.success : Theme.danger)
                    }
                    if let err = store.error {
                        Tag(text: err, color: Theme.danger)
                    }
                }
            }

            if store.groups.isEmpty {
                GlowCard(glow: .violet, style: .plain, padding: 28) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(store.scanning ? "Checking the folders you chose" : "Find exact duplicates & reclaim APFS space", systemImage: store.scanning ? "magnifyingglass" : "doc.on.doc")
                            .font(.system(size: 16, weight: .semibold))
                        if store.scanning {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small).tint(Theme.accent)
                                Text(store.statusText).font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                            }
                            .padding(.top, 3)
                        } else {
                            Text(store.error ?? "Scans with size, partial hash, then full SHA-256. Review every copy before moving it to Trash, or consolidate compatible APFS copies while keeping their paths.")
                                .font(.system(size: 13)).foregroundStyle(store.error == nil ? Theme.secondaryText : Theme.danger)
                        }
                    }
                }
            } else {
                LazyVStack(spacing: 14) {
                    ForEach(store.groups) { group in
                        GlowCard(glow: .graphite, style: .plain, padding: 16) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("\(group.files.count) copies · \(group.fileSize.bytesText) each")
                                        .font(.system(size: 14, weight: .semibold))
                                    Spacer()
                                    if group.reclaimableBytes > 0 {
                                        Tag(text: "Reclaimable \(group.reclaimableBytes.bytesText)", color: Theme.accent)
                                    } else {
                                        Tag(text: "Already APFS-shared / Hardlinked", color: Theme.secondaryText)
                                    }
                                }
                                Divider().overlay(Theme.hairline)
                                ForEach(group.files) { file in
                                    let checked = store.selectedToTrash.contains(file.url)
                                    HStack(spacing: 10) {
                                        Button {
                                            store.toggle(file.url, in: group)
                                        } label: {
                                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(checked ? Theme.accent : Theme.secondaryText)
                                        }
                                        .buttonStyle(.plain)

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 8) {
                                                Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path))
                                                    .resizable().frame(width: 20, height: 20)
                                                Text(file.name).font(.system(size: 13, weight: .medium))
                                            }
                                            Text(file.folder).font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer()
                                        if file.isHardlink {
                                            Tag(text: "Hardlink", color: Theme.secondaryText)
                                        } else if file.cloneID != 0 && file.sharesAllBlocks {
                                            Tag(text: "APFS Clone", color: Glow.blue.color)
                                        }
                                        Text(file.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                                            .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([file.url])
                                        } label: {
                                            Image(systemName: "arrow.up.right.square")
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(Theme.secondaryText)
                                        .help("Reveal in Finder")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .bottomBar(!store.selectedToTrash.isEmpty) {
            HStack(spacing: 12) {
                        Text("\(store.selectedToTrash.count) selected · \(store.selectedBytes.bytesText) file size")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("APFS CoW Consolidate") {
                    confirmAPFS = ConfirmAction(
                        title: "Consolidate with APFS Clones?",
                        message: "Replaces the \(store.selectedToTrash.count) selected files with APFS copy-on-write clones of the kept copy. All \(store.selectedToTrash.count) file paths stay intact on disk while reclaiming \(store.selectedBytes.bytesText).",
                        button: "Consolidate Space"
                    ) {
                        store.consolidateSelectedWithAPFS()
                    }
                }
                .buttonStyle(.pillSecondary)
                Button("Move to Trash") {
                    confirmTrash = ConfirmAction(
                        title: "Move \(store.selectedToTrash.count) duplicates to Trash?",
                        message: "Moves the selected copies to Trash and keeps at least one verified copy in every group. The selected files total \(store.selectedBytes.bytesText); actual free-space change may be smaller for APFS clones, hard links, or filesystem accounting.",
                        button: "Move to Trash"
                    ) {
                        store.trashSelected()
                    }
                }
                .buttonStyle(.pill)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Capsule().fill(Theme.surface))
            .overlay(Capsule().strokeBorder(Theme.hairline))
            .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
        }
        .confirmation($confirmTrash)
        .confirmation($confirmAPFS)
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.rootFolder
        if panel.runModal() == .OK, let url = panel.url {
            store.rootFolder = url
        }
    }
}
