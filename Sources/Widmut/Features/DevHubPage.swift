import AppKit
import Darwin
import Foundation
import SwiftUI

struct ListeningPort: Identifiable, Hashable, Sendable {
    let pid: Int32
    let processName: String
    let port: Int
    let addresses: [String]
    let commandPath: String
    let processIdentity: ProcessIdentity?

    init(pid: Int32, processName: String, port: Int, address: String,
         commandPath: String, processIdentity: ProcessIdentity?) {
        self.init(pid: pid, processName: processName, port: port, addresses: [address],
                  commandPath: commandPath, processIdentity: processIdentity)
    }

    init(pid: Int32, processName: String, port: Int, addresses: [String],
         commandPath: String, processIdentity: ProcessIdentity?) {
        self.pid = pid
        self.processName = processName
        self.port = port
        self.addresses = Array(Set(addresses)).sorted()
        self.commandPath = commandPath
        self.processIdentity = processIdentity
    }

    var id: String { "\(pid):\(port)" }
    var address: String { addresses.joined(separator: ", ") }
    var isSystemOwned: Bool {
        pid < 500 || processName == "launchd" || processName == "ControlCenter" || processName == "rapportd"
            || processIdentity?.isAppleSystemExecutable == true
    }
    var isWebPort: Bool { [80, 443, 3000, 3001, 4200, 5000, 5173, 5174, 8000, 8080, 8888].contains(port) }
}

struct ProjectJunkItem: Identifiable, Hashable, Sendable {
    let url: URL
    let kind: String
    let projectName: String
    let sizeBytes: Int64

    var id: URL { url }
}

@MainActor
final class DevHubStore: ObservableObject {
    @Published var ports: [ListeningPort] = []
    @Published var loadingPorts = false
    @Published var portFilter = ""
    @Published var portsError: String?

    @Published var workspaceRoot: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dev = home.appendingPathComponent("Developer")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : home.appendingPathComponent("Downloads")
    }()
    @Published var junkItems: [ProjectJunkItem] = []
    @Published var selectedJunk = Set<URL>()
    @Published var scanningJunk = false
    @Published var statusMessage: String?
    @Published var statusIsWarning = false
    @Published var error: String?

    var onBusyChange: ((Bool) -> Void)?

    var filteredPorts: [ListeningPort] {
        let q = portFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return ports }
        return ports.filter {
            String($0.port).contains(q) || $0.processName.lowercased().contains(q) || $0.address.lowercased().contains(q)
        }
    }

    var selectedJunkBytes: Int64 {
        junkItems.filter { selectedJunk.contains($0.url) }.reduce(0) { $0 + $1.sizeBytes }
    }

    func refreshPorts(clearError: Bool = true) {
        loadingPorts = true
        if clearError { portsError = nil }
        Task.detached(priority: .userInitiated) { [weak self] in
            let inventory = Self.queryListeningPorts()
            await MainActor.run { [weak self] in
                self?.ports = inventory.ports
                self?.portsError = inventory.error
                self?.loadingPorts = false
            }
        }
    }

    func killPort(_ entry: ListeningPort) {
        error = nil
        let pid = entry.pid
        guard pid > 1 else { return }
        guard let identity = entry.processIdentity, identity.isCurrent else {
            portsError = "The process on :\(entry.port) changed since the scan. Refreshing the list; review it again before stopping anything."
            refreshPorts(clearError: false)
            return
        }
        if Darwin.kill(pid, SIGTERM) != 0 {
            let err = errno
            error = "Could not stop \(entry.processName) (PID \(pid)): \(String(cString: strerror(err)))"
            return
        }

        statusIsWarning = false
        statusMessage = "Asked \(entry.processName) to stop. Checking whether :\(entry.port) is actually clear…"
        loadingPorts = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let deadline = Date().addingTimeInterval(2.5)
            while identity.isCurrent && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            let inventory = Self.queryListeningPorts()
            let oldProcessStillRuns = identity.isCurrent
            let sameProcessStillListens = inventory.ports.contains {
                $0.port == entry.port && $0.processIdentity == identity
            }
            let remainingOwners = inventory.ports.filter { $0.port == entry.port }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.ports = inventory.ports
                self.portsError = inventory.error
                self.loadingPorts = false
                if sameProcessStillListens {
                    self.statusMessage = "\(entry.processName) (PID \(pid)) is still running; its :\(entry.port) listener remains. It may be handling work or ignoring the normal stop request."
                    self.statusIsWarning = true
                } else if !remainingOwners.isEmpty {
                    let owners = Set(remainingOwners.map { "\($0.processName) (PID \($0.pid))" }).sorted().joined(separator: ", ")
                    self.statusMessage = "\(entry.processName) stopped, but :\(entry.port) is still listening through \(owners). A supervisor may have restarted the service."
                    self.statusIsWarning = true
                } else if inventory.error != nil {
                    self.statusMessage = "The stop request was sent, but Widmut couldn’t verify whether :\(entry.port) is clear. Refresh the port list."
                    self.statusIsWarning = true
                } else if oldProcessStillRuns {
                    self.statusMessage = "Port :\(entry.port) is clear. \(entry.processName) is still running but no longer listens there."
                    self.statusIsWarning = false
                } else {
                    self.statusMessage = "\(entry.processName) stopped and :\(entry.port) is now clear."
                    self.statusIsWarning = false
                }
            }
        }
    }

    var stoppablePorts: [ListeningPort] {
        ports.filter { !$0.isSystemOwned && $0.processIdentity?.isCurrent == true }
    }

    /// One click for the common case: every dev server at once. System-owned
    /// listeners are never touched, and each identity is re-verified so a PID
    /// reused since the scan is skipped, not killed blind.
    func killAllPorts() {
        let targets = stoppablePorts
        guard !targets.isEmpty else {
            statusIsWarning = true
            statusMessage = "No stoppable processes. Refresh the list, then review anything new."
            return
        }
        error = nil
        var sent = 0
        var failedNames: [String] = []
        for entry in targets {
            guard let identity = entry.processIdentity, identity.isCurrent else { continue }
            if Darwin.kill(entry.pid, SIGTERM) == 0 { sent += 1 } else { failedNames.append(entry.processName) }
        }
        statusIsWarning = !failedNames.isEmpty
        statusMessage = "Sent stop to \(sent) process\(sent == 1 ? "" : "es")." +
            (failedNames.isEmpty ? " Checking what actually exited…" : " Couldn't signal: \(failedNames.joined(separator: ", ")).")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            refreshPorts(clearError: false)
            // Wait for the fresh lsof scan instead of judging the stale list.
            for _ in 0..<20 where loadingPorts { try? await Task.sleep(for: .milliseconds(100)) }
            let still = stoppablePorts.count
            statusMessage = still == 0
                ? "All dev servers stopped. New ports can appear only if a watcher or parent process restarts them."
                : "\(still) process\(still == 1 ? " is" : "es are") still running after the stop signal. They may be finishing work or be restarted by a parent (for example a dev watcher); stop the parent from its own terminal if they return."
            statusIsWarning = still != 0
        }
    }

    func selectAllJunk() {
        selectedJunk = Set(junkItems.map(\.url))
    }

    func clearJunkSelection() {
        selectedJunk.removeAll()
    }

    func scanProjectJunk(preservingActionStatus: Bool = false) {
        scanningJunk = true
        onBusyChange?(true)
        error = nil
        if !preservingActionStatus { statusMessage = nil }
        junkItems = []
        selectedJunk.removeAll()
        let root = workspaceRoot

        Task.detached(priority: .userInitiated) { [weak self] in
            let items = Self.findProjectJunk(in: root)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.junkItems = items
                self.scanningJunk = false
                self.onBusyChange?(false)
                if !preservingActionStatus, items.isEmpty {
                    self.statusMessage = "No build artifacts found under \((root.path as NSString).abbreviatingWithTildeInPath)."
                } else if !preservingActionStatus {
                    let total = items.reduce(0) { $0 + $1.sizeBytes }
                    self.statusMessage = "Found \(items.count) build folders (\(total.bytesText))."
                }
            }
        }
    }

    func trashSelectedJunk() {
        guard !selectedJunk.isEmpty else { return }
        let targets = junkItems.filter { selectedJunk.contains($0.url) }
        Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            var removed = 0
            var freed: Int64 = 0
            var failed = 0
            for item in targets {
                do {
                    try fm.trashItem(at: item.url, resultingItemURL: nil)
                    removed += 1
                    freed += item.sizeBytes
                } catch { failed += 1 }
            }
            let finalRemoved = removed
            let finalFreed = freed
            let finalFailed = failed
            await MainActor.run { [weak self] in
                self?.statusMessage = "Moved \(finalRemoved) build folder(s) to Trash (\(finalFreed.bytesText) selected size)." + (finalFailed > 0 ? " \(finalFailed) could not be moved and remain for review." : "")
                self?.statusIsWarning = finalFailed > 0
                self?.scanProjectJunk(preservingActionStatus: true)
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func queryListeningPorts() -> ListeningPortInventory {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-iTCP", "-sTCP:LISTEN", "-n", "-P", "-F", "pcn"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch {
            return ListeningPortInventory(ports: [], error: "Could not start the listening-port scan: \(error.localizedDescription)")
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errorData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else {
            return ListeningPortInventory(ports: [], error: "The listening-port scan returned data Widmut could not read.")
        }
        let diagnostic = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var socketEntries: [ListeningPort] = []
        var currentPID: Int32 = 0
        var currentCmd = ""

        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard let prefix = line.first else { continue }
            let val = String(line.dropFirst())
            switch prefix {
            case "p":
                currentPID = Int32(val) ?? 0
                currentCmd = ""
            case "c":
                currentCmd = val
            case "n":
                guard currentPID > 0, let colon = val.lastIndex(of: ":"),
                      let port = Int(val[val.index(after: colon)...]) else { continue }
                let host = String(val[..<colon])
                let identity = ProcessIdentity.capture(pid: currentPID, expectedName: currentCmd)
                socketEntries.append(ListeningPort(
                    pid: currentPID,
                    processName: currentCmd.isEmpty ? "PID \(currentPID)" : currentCmd,
                    port: port,
                    address: host,
                    commandPath: identity?.executablePath ?? "",
                    processIdentity: identity
                ))
            default:
                break
            }
        }
        let scanError: String?
        if p.terminationStatus == 0 || (p.terminationStatus == 1 && diagnostic.isEmpty) {
            scanError = nil
        } else {
            let detail = diagnostic.isEmpty ? "lsof exited with status \(p.terminationStatus)." : diagnostic
            scanError = "Listening-port scan may be incomplete: \(detail)"
        }
        return ListeningPortInventory(
            ports: ListeningPortInventory.coalescingSockets(socketEntries),
            error: scanError
        )
    }

    private nonisolated static func findProjectJunk(in root: URL) -> [ProjectJunkItem] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        let rules: [String: (kind: String, markers: [String], requiresGitignore: Bool)] = [
            "node_modules": ("Node Modules", ["package.json"], false),
            ".next": ("Next.js Cache", ["package.json", "next.config.js", "next.config.mjs", "next.config.ts"], false),
            "target": ("Rust / Maven Target", ["Cargo.toml", "pom.xml"], false),
            ".venv": ("Python Virtualenv", ["pyproject.toml", "requirements.txt", "setup.py"], false),
            "Pods": ("CocoaPods", ["Podfile"], true),
            "dist": ("Build Output", ["package.json", "pyproject.toml"], true),
            "build": ("Gradle / CMake Build", ["build.gradle", "build.gradle.kts", "CMakeLists.txt"], true),
        ]

        var found: [ProjectJunkItem] = []

        for case let url as URL in enumerator {
            if Task.isCancelled { break }
            let name = url.lastPathComponent
            if name == ".git" || name == ".Trash" {
                enumerator.skipDescendants()
                continue
            }
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  vals.isDirectory == true, vals.isSymbolicLink != true else { continue }

            if let rule = rules[name] {
                enumerator.skipDescendants()
                let parent = url.deletingLastPathComponent()
                let hasMarker = rule.markers.contains { fm.fileExists(atPath: parent.appendingPathComponent($0).path) }
                guard hasMarker else { continue }
                if rule.requiresGitignore {
                    let giPath = parent.appendingPathComponent(".gitignore").path
                    guard let gi = try? String(contentsOfFile: giPath, encoding: .utf8),
                          gi.contains(name) else { continue }
                }
                let size = directoryAllocatedSize(url)
                if size > 0 {
                    found.append(ProjectJunkItem(
                        url: url,
                        kind: rule.kind,
                        projectName: parent.lastPathComponent,
                        sizeBytes: size
                    ))
                }
            }
        }
        return found.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    private nonisolated static func directoryAllocatedSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumr = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumr {
            guard let vals = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileAllocatedSize ?? 0)
        }
        return total
    }
}

struct DevHubPage: View {
    @ObservedObject var store: DevHubStore
    @ViewState private var confirmJunkTrash: ConfirmAction?
    @ViewState private var confirmStopPort: ConfirmAction?
    @ViewState private var confirmStopAll: ConfirmAction?

    var body: some View {
        let maxJunkSize = max(1, store.junkItems.first?.sizeBytes ?? 1)

        VStack(alignment: .leading, spacing: 20) {
            // Section 1: Listening Ports
            GlowCard(glow: .ember, style: .rim, busy: store.loadingPorts) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("Listening TCP Ports", systemImage: "network")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.accent)
                        Tag(text: "\(store.filteredPorts.count)", color: Theme.accent)
                        Spacer()
                        TextField("Filter port or app…", text: $store.portFilter)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 190)
                        Button(store.loadingPorts ? "Refreshing…" : "Refresh") {
                            store.refreshPorts()
                        }
                        .buttonStyle(.pill)
                        .disabled(store.loadingPorts)
                        Button("Stop All (\(store.stoppablePorts.count))") {
                            let names = store.stoppablePorts.map { "\($0.processName) :\($0.port)" }.joined(separator: ", ")
                            confirmStopAll = ConfirmAction(
                                title: "Stop all \(store.stoppablePorts.count) dev processes?",
                                message: "Sends a normal quit signal to each non-system listener: \(names). System services are never touched. Work handled by these processes may be interrupted; a watcher or parent can start them again.",
                                button: "Stop All"
                            ) { store.killAllPorts() }
                        }
                        .buttonStyle(.pillDanger)
                        .disabled(store.loadingPorts || store.stoppablePorts.isEmpty)
                    }

                    if let msg = store.statusMessage {
                        Tag(text: msg, color: store.statusIsWarning ? Theme.warning : Theme.success)
                    }
                    if let err = store.portsError {
                        Tag(text: err, color: Theme.danger)
                    }

                    if store.filteredPorts.isEmpty {
                        let emptyTitle = store.loadingPorts ? "Scanning active TCP listeners…" : (store.portsError == nil ? "No matching listening ports." : "Could not verify listening ports.")
                        Label(emptyTitle, systemImage: store.loadingPorts ? "arrow.triangle.2.circlepath" : (store.portsError == nil ? "checkmark.circle" : "exclamationmark.triangle"))
                            .font(.system(size: 13)).foregroundStyle(Theme.secondaryText)
                            .padding(.vertical, 6)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(store.filteredPorts) { entry in
                                HStack(spacing: 12) {
                                    if let icon = NSRunningApplication(processIdentifier: entry.pid)?.icon {
                                        Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                                    } else {
                                        Image(systemName: "terminal.fill").frame(width: 22, height: 22).foregroundStyle(Theme.secondaryText)
                                    }
                                    Tag(text: ":\(entry.port)", color: Theme.accent)
                                    Text(entry.processName)
                                        .font(.system(size: 13, weight: .semibold))
                                    Text("PID \(entry.pid)")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(Theme.secondaryText)
                                    Text(entry.address)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Theme.tertiaryText)
                                        .lineLimit(1)
                                        .help("Listening address: \(entry.address) · TCP port \(entry.port)")
                                    Spacer()
                                    if entry.isWebPort, !entry.isSystemOwned,
                                       let url = URL(string: "\(entry.port == 443 ? "https" : "http")://localhost:\(entry.port)") {
                                        Button {
                                            NSWorkspace.shared.open(url)
                                        } label: {
                                            Image(systemName: "safari")
                                        }
                                        .buttonStyle(.pillSecondary)
                                        .help("Open \(entry.port == 443 ? "https" : "http")://localhost:\(entry.port)")
                                    }
                                    if entry.isSystemOwned {
                                        Text("System service")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(Theme.tertiaryText)
                                    } else if entry.processIdentity != nil {
                                        Button("Stop") {
                                            confirmStopPort = ConfirmAction(
                                                title: "Stop \(entry.processName)?",
                                                message: "This sends one normal stop signal to PID \(entry.pid), which owns \(entry.address) on port :\(entry.port). All of its listening addresses for that port are shown together. Work handled by this process may be interrupted; Widmut will check whether the port actually closes or is restarted.",
                                                button: "Stop Process"
                                            ) { store.killPort(entry) }
                                        }
                                        .buttonStyle(.pillDanger)
                                    } else {
                                        Text("Process changed")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(Theme.secondaryText)
                                    }
                                }
                                .padding(.vertical, 4)
                                Divider().overlay(Theme.hairline)
                            }
                        }
                    }
                }
            }

            // Section 2: Project Build Junk
            GlowCard(glow: .blue, style: .core, busy: store.scanningJunk) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("Project Build Artifacts", systemImage: "folder.badge.gearshape")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Glow.blue.color)
                        Spacer()
                        Text((store.workspaceRoot.path as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.secondaryText)
                        Button("Folder…") { pickWorkspace() }.buttonStyle(.pillSecondary)
                        Button(store.scanningJunk ? "Scanning…" : "Scan Projects") {
                            store.scanProjectJunk()
                        }
                        .buttonStyle(.pill)
                        .disabled(store.scanningJunk)
                    }

                    if !store.junkItems.isEmpty {
                        HStack(spacing: 8) {
                            Button("Select All") { store.selectAllJunk() }.buttonStyle(.pillSecondary)
                            Button("Clear") { store.clearJunkSelection() }.buttonStyle(.pillSecondary)
                            Spacer()
                        }

                        VStack(spacing: 8) {
                            ForEach(store.junkItems) { item in
                                let checked = store.selectedJunk.contains(item.url)
                                let ratio = min(1.0, max(0.05, Double(item.sizeBytes) / Double(maxJunkSize)))
                                HStack(spacing: 10) {
                                    Button {
                                        if checked { store.selectedJunk.remove(item.url) }
                                        else { store.selectedJunk.insert(item.url) }
                                    } label: {
                                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                                            .foregroundStyle(checked ? Theme.accent : Theme.secondaryText)
                                    }
                                    .buttonStyle(.plain)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(item.projectName) / \(item.url.lastPathComponent)")
                                            .font(.system(size: 13, weight: .semibold))
                                        DotMeter(value: ratio, count: 16, color: Glow.blue.color)
                                    }
                                    Spacer()
                                    Tag(text: item.kind, color: Glow.blue.color)
                                    Text(item.sizeBytes.bytesText)
                                        .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                    } label: {
                                        Image(systemName: "arrow.up.right.square")
                                    }
                                    .buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                                }
                                .padding(.vertical, 4)
                                Divider().overlay(Theme.hairline)
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            if store.ports.isEmpty { store.refreshPorts() }
        }
        .bottomBar(!store.selectedJunk.isEmpty) {
            HStack(spacing: 12) {
                Text("\(store.selectedJunk.count) build folders · \(store.selectedJunkBytes.bytesText)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Move to Trash") {
                    confirmJunkTrash = ConfirmAction(
                        title: "Move \(store.selectedJunk.count) build folders to Trash?",
                        message: "Moves these folders to Trash. Their combined size is about \(store.selectedJunkBytes.bytesText); actual free space may differ until Trash is emptied. You can restore them from Trash or regenerate them with their build tools.",
                        button: "Move to Trash"
                    ) {
                        store.trashSelectedJunk()
                    }
                }
                .buttonStyle(.pill)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Capsule().fill(Theme.surface))
            .overlay(Capsule().strokeBorder(Theme.hairline))
            .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
        }
        .confirmation($confirmJunkTrash)
        .confirmation($confirmStopPort)
        .confirmation($confirmStopAll)
    }

    private func pickWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.workspaceRoot
        if panel.runModal() == .OK, let url = panel.url {
            store.workspaceRoot = url
        }
    }
}
