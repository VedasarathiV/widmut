import AppKit
import Foundation
import SwiftUI

struct DockerUsageRow: Codable, Hashable, Identifiable, Sendable {
    let type: String
    let totalCount: Int
    let active: Int
    let sizeText: String
    let reclaimableText: String
    var id: String { type }
    var sizeBytes: Int64? { DockerSizeParser.bytes(in: sizeText) }
    var reclaimableBytes: Int64? { DockerSizeParser.bytes(in: reclaimableText) }
}

enum DockerSizeParser {
    static func bytes(in text: String) -> Int64? {
        // Docker uses kB while Widmut's shared formatter accepts KB.
        ByteSize.first(in: text.replacingOccurrences(of: "kB", with: "KB"))
    }
}

enum DockerUsageParser {
    static func parse(_ output: String) -> [DockerUsageRow] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let type = object["Type"], !type.isEmpty,
                  let totalText = object["TotalCount"], let total = Int(totalText),
                  let activeText = object["Active"], let active = Int(activeText),
                  let size = object["Size"], let reclaimable = object["Reclaimable"] else { return nil }
            return DockerUsageRow(type: type, totalCount: total, active: active,
                                  sizeText: size, reclaimableText: reclaimable)
        }
        .sorted { $0.type.localizedStandardCompare($1.type) == .orderedAscending }
    }
}

enum DockerStorageCommand {
    static func usageArguments() -> [String] { ["system", "df", "--format", "json"] }
    static func detailedUsageArguments() -> [String] { ["system", "df", "--verbose"] }
    static func colimaStartArguments(profile: String) -> [String]? {
        guard ColimaProfileParser.isSafeProfileName(profile) else { return nil }
        return profile == "default" ? ["start"] : ["start", profile]
    }
    /// Keeps the last 24 hours of cache and lets Docker retain its own active-cache protections.
    static func pruneBuildCacheArguments() -> [String] { ["builder", "prune", "--filter", "until=24h"] }

    static func localSocketPath(from endpoint: String?) -> String? {
        guard let endpoint else { return nil }
        let value = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("unix://") else { return nil }
        let path = String(value.dropFirst("unix://".count))
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static func versionAPIArguments(socketPath: String) -> [String]? {
        guard socketPath.hasPrefix("/"), !socketPath.contains("\0") else { return nil }
        return socketRequestArguments(socketPath: socketPath, url: "http://localhost/version", timeout: 8)
    }

    static func apiVersion(from output: String) -> String? {
        guard let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["ApiVersion"] as? String,
              version.range(of: #"^[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return version
    }

    static func detailedAPIArguments(socketPath: String, apiVersion: String) -> [String]? {
        guard socketPath.hasPrefix("/"), !socketPath.contains("\0"),
              apiVersion.range(of: #"^[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return socketRequestArguments(socketPath: socketPath,
                                      url: "http://localhost/v\(apiVersion)/system/df?verbose=1", timeout: 45)
    }

    static func imageRemovalArguments(socketPath: String, apiVersion: String, imageID: String) -> [String]? {
        guard socketPath.hasPrefix("/"), !socketPath.contains("\0"),
              apiVersion.range(of: #"^[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              isSafeImageID(imageID),
              let pathID = imageID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return socketRequestArguments(socketPath: socketPath,
                                      url: "http://localhost/v\(apiVersion)/images/\(pathID)?force=false&noprune=true",
                                      timeout: 45, method: "DELETE")
    }

    static func isSafeImageID(_ value: String) -> Bool {
        value.range(of: #"^sha256:[A-Fa-f0-9]{64}$"#, options: .regularExpression) != nil
    }

    private static func socketRequestArguments(socketPath: String, url: String,
                                               timeout: Int, method: String? = nil) -> [String] {
        var arguments = ["--silent", "--show-error", "--fail", "--noproxy", "*", "--max-time", String(timeout),
                         "--unix-socket", socketPath, "--header", "Accept: application/json"]
        if let method { arguments += ["--request", method] }
        arguments.append(url)
        return arguments
    }

    static func isLocalEndpoint(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("unix://")
    }
}

enum DockerStorageContext {
    static func colimaProfileName(for context: String?, endpoint: String? = nil) -> String? {
        if let context {
            if context == "colima" { return "default" }
            if context.hasPrefix("colima-") {
                let profile = String(context.dropFirst("colima-".count))
                if ColimaProfileParser.isSafeProfileName(profile) { return profile }
            }
        }

        guard let socket = DockerStorageCommand.localSocketPath(from: endpoint) else { return nil }
        let parts = URL(fileURLWithPath: socket).standardizedFileURL.pathComponents
        guard parts.last == "docker.sock", let root = parts.lastIndex(of: ".colima") else { return nil }
        let tail = Array(parts.dropFirst(root + 1))
        if tail.count == 2, tail[1] == "docker.sock", ColimaProfileParser.isSafeProfileName(tail[0]) {
            return tail[0]
        }
        if tail.count == 4, tail[0] == "_lima", tail[2] == "sock", tail[3] == "docker.sock" {
            if tail[1] == "colima" { return "default" }
            if tail[1].hasPrefix("colima-") {
                let profile = String(tail[1].dropFirst("colima-".count))
                if ColimaProfileParser.isSafeProfileName(profile) { return profile }
            }
        }
        return nil
    }
}

struct DockerImageRemovalHistoryRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let image: String
    let imageID: String
    let succeeded: Bool
    let message: String
    let freeBefore: Int64?
    let freeAfter: Int64?

    var freeSpaceDelta: Int64? {
        guard let freeBefore, let freeAfter else { return nil }
        return freeAfter - freeBefore
    }
}

enum DockerFreeSpaceCopy {
    static func summary(before: Int64?, after: Int64?) -> String? {
        guard let before, let after else { return nil }
        let delta = after - before
        if delta > 0 { return "Mac free space rose by about \(delta.bytesText)." }
        if delta < 0 { return "Mac free space currently reads \((-delta).bytesText) lower." }
        return "Mac free-space readings have not changed yet."
    }
}

struct ColimaStorageProfile: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let status: String
    let diskLimitBytes: Int64?
    let runtime: String?
    let allocatedBytes: Int64?
    let folderPath: String?
    var id: String { name }
}

enum ColimaProfileParser {
    private struct RawProfile: Decodable {
        let name: String
        let status: String
        let disk: Int64?
        let runtime: String?
    }

    static func parse(_ output: String) -> [ColimaStorageProfile] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let data = String(line).data(using: .utf8),
                  let raw = try? JSONDecoder().decode(RawProfile.self, from: data),
                  isSafeProfileName(raw.name) else { return nil }
            let folder = ColimaProfilePathResolver.resolve(name: raw.name)
            let allocated = folder.flatMap { ColimaProfilePathResolver.allocatedBytes(name: raw.name, folder: $0) }
            return ColimaStorageProfile(name: raw.name, status: raw.status,
                                        diskLimitBytes: raw.disk, runtime: raw.runtime,
                                        allocatedBytes: allocated, folderPath: folder?.path)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func isSafeProfileName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }
}

enum ColimaProfilePathResolver {
    static func profileRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        let root = directory(environment["COLIMA_HOME"], fallback: home.appendingPathComponent(".colima", isDirectory: true))
        return [root, root.appendingPathComponent("_lima", isDirectory: true)]
    }

    static func resolve(name: String, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard ColimaProfileParser.isSafeProfileName(name) else { return nil }
        let colimaRoot = profileRoots(home: home, environment: environment)[0]
        let limaRoot = directory(environment["LIMA_HOME"], fallback: home.appendingPathComponent(".lima", isDirectory: true))
        let instanceName = limaInstanceName(for: name)
        let candidates = [
            colimaRoot.appendingPathComponent("_lima", isDirectory: true).appendingPathComponent(instanceName, isDirectory: true),
            colimaRoot.appendingPathComponent("_lima", isDirectory: true).appendingPathComponent(name, isDirectory: true),
            colimaRoot.appendingPathComponent(name, isDirectory: true),
            limaRoot.appendingPathComponent(name, isDirectory: true),
        ]
        return candidates.first { fileManagerDirectoryExists($0) }
    }

    static func allocatedBytes(name: String, folder: URL) -> Int64? {
        guard let instanceBytes = FolderSize.measure(folder.path) else { return nil }
        let parent = folder.deletingLastPathComponent()
        guard parent.lastPathComponent == "_lima" else { return instanceBytes }
        let disk = parent.appendingPathComponent("_disks", isDirectory: true)
            .appendingPathComponent(limaInstanceName(for: name), isDirectory: true)
        guard fileManagerDirectoryExists(disk) else { return instanceBytes }
        guard let diskBytes = FolderSize.measure(disk.path) else { return nil }
        return instanceBytes + diskBytes
    }

    static func limaInstanceName(for profileName: String) -> String {
        profileName == "default" ? "colima" : "colima-\(profileName.replacingOccurrences(of: "^colima-", with: "", options: .regularExpression))"
    }

    private static func directory(_ configured: String?, fallback: URL) -> URL {
        guard let configured, configured.hasPrefix("/") else { return fallback.standardizedFileURL }
        return URL(fileURLWithPath: configured, isDirectory: true).standardizedFileURL
    }

    private static func fileManagerDirectoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

struct LimaStorageProfile: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let status: String
    let diskLimitBytes: Int64?
    let architecture: String?
    let vmType: String?
    let allocatedBytes: Int64?
    let folderPath: String?
    var id: String { folderPath ?? name }
}

enum LimaStorageCommand {
    static func listArguments() -> [String] { ["list", "--format", "json", "--tty=false"] }
}

enum LimaProfileParser {
    private struct RawProfile: Decodable {
        let name: String
        let status: String
        let dir: String?
        let arch: String?
        let disk: Int64?
        let vmType: String?
    }

    static func parse(_ output: String, excludingDirectories: [URL] = []) -> [LimaStorageProfile] {
        let rows = rawProfiles(in: output)
        let excludedPaths = excludingDirectories.map(standardizedPath)
        return rows.compactMap { raw in
            guard isSafeInstanceName(raw.name) else { return nil }
            let folder = raw.dir.flatMap(directoryURL)
            if let folder, isExcluded(folder, by: excludedPaths) { return nil }
            let allocated = folder.flatMap { FolderSize.measure($0.path) }
            return LimaStorageProfile(name: raw.name, status: raw.status,
                                      diskLimitBytes: raw.disk, architecture: raw.arch,
                                      vmType: raw.vmType, allocatedBytes: allocated,
                                      folderPath: folder?.path)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func isSafeInstanceName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    private static func rawProfiles(in output: String) -> [RawProfile] {
        if let data = output.data(using: .utf8),
           let array = try? JSONDecoder().decode([RawProfile].self, from: data) {
            return array
        }
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(RawProfile.self, from: data)
        }
    }

    private static func directoryURL(_ path: String) -> URL? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url
    }

    private static func isExcluded(_ folder: URL, by roots: [String]) -> Bool {
        let path = standardizedPath(folder)
        return roots.contains { root in path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") }
    }

    private static func standardizedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

@MainActor
final class DeveloperStorageStore: ObservableObject {
    private static let dockerImageHistoryKey = "developerStorage.dockerImageRemovalHistory"
    @Published private(set) var dockerRows: [DockerUsageRow] = []
    @Published private(set) var dockerLoading = false
    @Published private(set) var dockerError: String?
    @Published private(set) var dockerLocalContext: Bool?
    @Published private(set) var dockerSocketPath: String?
    @Published private(set) var dockerCheckedAt: Date?
    @Published private(set) var dockerDetails: [DockerStorageObject] = []
    @Published private(set) var dockerDetailsLoading = false
    @Published private(set) var dockerDetailsError: String?
    @Published private(set) var dockerDetailsLoaded = false
    @Published private(set) var dockerRemovingImageID: String?
    @Published private(set) var dockerImageRemovalMessage: String?
    @Published private(set) var dockerImageRemovalFailed = false
    @Published private(set) var dockerColimaProfileName: String?
    @Published private(set) var dockerStartingProfile: String?
    @Published private(set) var dockerStartMessage: String?
    @Published private(set) var dockerStartFailed = false
    @Published private(set) var dockerRemovalHistory: [DockerImageRemovalHistoryRecord]
    @Published private(set) var colimaProfiles: [ColimaStorageProfile] = []
    @Published private(set) var colimaLoading = false
    @Published private(set) var colimaAvailable = true
    @Published private(set) var colimaError: String?
    @Published private(set) var limaProfiles: [LimaStorageProfile] = []
    @Published private(set) var limaLoading = false
    @Published private(set) var limaAvailable = true
    @Published private(set) var limaError: String?
    private var dockerTask: Task<Void, Never>?
    private var dockerDetailsTask: Task<Void, Never>?
    private var dockerImageRemovalTask: Task<Void, Never>?
    private var dockerStartTask: Task<Void, Never>?
    private var colimaTask: Task<Void, Never>?
    private var limaTask: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.dockerImageHistoryKey),
           let records = try? JSONDecoder().decode([DockerImageRemovalHistoryRecord].self, from: data) {
            dockerRemovalHistory = records
        } else {
            dockerRemovalHistory = []
        }
    }

    func scanDocker() {
        guard dockerTask == nil else { return }
        dockerLoading = true
        dockerError = nil
        dockerTask = Task {
            let result = await Task.detached(priority: .utility) { Self.scanDocker() }.value
            if let profile = result.colimaProfileName,
               !colimaProfiles.contains(where: { $0.name == profile }), colimaTask == nil {
                refreshColima()
            }
            await colimaTask?.value
            dockerRows = result.rows
            dockerLocalContext = result.localContext
            dockerSocketPath = result.socketPath
            dockerColimaProfileName = result.colimaProfileName
            dockerDetails = []
            dockerDetailsError = nil
            dockerDetailsLoaded = false
            dockerError = result.error
            dockerCheckedAt = Date()
            dockerLoading = false
            dockerTask = nil
        }
    }

    var stoppedActiveColimaProfile: String? {
        guard let name = dockerColimaProfileName,
              let profile = colimaProfiles.first(where: { $0.name == name }),
              !profile.status.localizedCaseInsensitiveContains("running") else { return nil }
        return name
    }

    func startActiveColima() {
        guard dockerStartTask == nil, let profileName = stoppedActiveColimaProfile else { return }
        dockerStartingProfile = profileName
        dockerStartMessage = nil
        dockerStartFailed = false
        dockerStartTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.startColima(profileName: profileName)
            }.value
            dockerStartingProfile = nil
            dockerStartMessage = result.message
            dockerStartFailed = !result.success
            dockerStartTask = nil
            refreshVirtualMachines()
            if result.success { scanDocker() }
        }
    }

    func scanDockerDetails() {
        guard dockerDetailsTask == nil else { return }
        guard let socketPath = dockerSocketPath else {
            dockerDetailsError = "A local Docker socket wasn’t confirmed for this context. The detailed review stays read-only in Docker’s report."
            dockerDetailsLoaded = true
            return
        }
        dockerDetailsLoading = true
        dockerDetailsError = nil
        dockerDetailsTask = Task {
            let result = await Task.detached(priority: .utility) { Self.scanDockerDetails(socketPath: socketPath) }.value
            dockerDetails = result.objects
            dockerDetailsError = result.error
            dockerDetailsLoaded = result.error == nil
            dockerDetailsLoading = false
            dockerDetailsTask = nil
        }
    }

    func removeUnusedImage(_ item: DockerStorageObject) {
        guard dockerImageRemovalTask == nil, item.canRemoveAsUnusedImage,
              let socketPath = dockerSocketPath else { return }
        dockerRemovingImageID = item.identifier
        dockerImageRemovalMessage = nil
        dockerImageRemovalTask = Task {
            let result = await Task.detached(priority: .utility) {
                await Self.removeUnusedDockerImage(item, socketPath: socketPath)
            }.value
            dockerRemovingImageID = nil
            dockerImageRemovalMessage = result.message
            dockerImageRemovalFailed = !result.success
            appendDockerRemovalHistory(.init(id: UUID(), date: Date(), image: item.title,
                                             imageID: item.identifier, succeeded: result.success,
                                             message: result.message, freeBefore: result.freeBefore,
                                             freeAfter: result.freeAfter))
            dockerImageRemovalTask = nil
            if result.success {
                Haptics.completion()
                dockerDetailsLoaded = false
                scanDockerDetails()
            }
        }
    }

    func refreshColima() {
        guard colimaTask == nil else { return }
        colimaLoading = true
        colimaTask = Task {
            let result = await Task.detached(priority: .utility) { Self.scanColima() }.value
            colimaAvailable = result.available
            colimaProfiles = result.profiles
            colimaError = result.error
            colimaLoading = false
            colimaTask = nil
        }
    }

    func refreshVirtualMachines() {
        refreshColima()
        refreshLima()
    }

    func refreshLima() {
        guard limaTask == nil else { return }
        limaLoading = true
        limaError = nil
        limaTask = Task {
            let result = await Task.detached(priority: .utility) { Self.scanLima() }.value
            limaAvailable = result.available
            limaProfiles = result.profiles
            limaError = result.error
            limaLoading = false
            limaTask = nil
        }
    }

    nonisolated static func dockerExecutableURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        executableURL(named: "docker", environment: environment)
    }

    private struct DockerScan: Sendable {
        let rows: [DockerUsageRow]
        let localContext: Bool?
        let socketPath: String?
        let colimaProfileName: String?
        let error: String?
    }

    private struct DockerDetailScan: Sendable {
        let objects: [DockerStorageObject]
        let error: String?
    }

    struct DockerImageRemovalScan: Sendable {
        let success: Bool
        let message: String
        let freeBefore: Int64?
        let freeAfter: Int64?

        init(success: Bool, message: String, freeBefore: Int64? = nil, freeAfter: Int64? = nil) {
            self.success = success
            self.message = message
            self.freeBefore = freeBefore
            self.freeAfter = freeAfter
        }
    }

    private struct ColimaScan: Sendable {
        let profiles: [ColimaStorageProfile]
        let available: Bool
        let error: String?
    }

    private struct ColimaStartScan: Sendable {
        let success: Bool
        let message: String
    }

    private struct LimaScan: Sendable {
        let profiles: [LimaStorageProfile]
        let available: Bool
        let error: String?
    }

    nonisolated private static func scanDocker() -> DockerScan {
        guard let docker = dockerExecutableURL() else {
            return .init(rows: [], localContext: nil, socketPath: nil, colimaProfileName: nil,
                         error: "Docker CLI wasn’t found in the standard macOS command paths.")
        }
        let context = activeDockerContextName(docker)
        let endpoint = activeDockerEndpoint(docker, contextName: context)
        let colimaProfile = DockerStorageContext.colimaProfileName(for: context, endpoint: endpoint)
        do {
            let output = try BoundedProcessRunner.capture(docker, arguments: DockerStorageCommand.usageArguments(), timeout: 30)
            let rows = DockerUsageParser.parse(output)
            guard !rows.isEmpty else {
                return .init(rows: [], localContext: nil, socketPath: nil, colimaProfileName: colimaProfile,
                             error: "Docker returned an empty storage summary. Check that the active engine is ready, then refresh.")
            }
            return .init(rows: rows, localContext: endpoint.map { DockerStorageCommand.isLocalEndpoint($0) },
                         socketPath: DockerStorageCommand.localSocketPath(from: endpoint),
                         colimaProfileName: colimaProfile, error: nil)
        } catch {
            return .init(rows: [], localContext: nil, socketPath: nil, colimaProfileName: colimaProfile,
                         error: colimaStoppedMessage(contextName: context, endpoint: endpoint)
                            ?? "Docker engine couldn’t return its storage summary: \(error.localizedDescription). Start the active engine and try again.")
        }
    }

    nonisolated private static func startColima(profileName: String) -> ColimaStartScan {
        guard let arguments = DockerStorageCommand.colimaStartArguments(profile: profileName),
              let colima = executableURL(named: "colima") else {
            return .init(success: false, message: "Colima could not be found in the standard macOS command paths.")
        }
        do {
            _ = try BoundedProcessRunner.capture(colima, arguments: arguments, timeout: 180)
            return .init(success: true, message: "Colima’s \(profileName) profile started. Widmut is checking Docker storage.")
        } catch {
            return .init(success: false, message: "Couldn’t start Colima’s \(profileName) profile: \(error.localizedDescription)")
        }
    }

    nonisolated private static func activeDockerContextName(_ docker: URL) -> String? {
        guard let context = try? BoundedProcessRunner.capture(docker, arguments: ["context", "show"], timeout: 5)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              context.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else { return nil }
        return context
    }

    nonisolated private static func activeDockerEndpoint(_ docker: URL, contextName: String?) -> String? {
        let environment = ProcessInfo.processInfo.environment
        if let host = environment["DOCKER_HOST"], !host.isEmpty { return host }
        if let contextName {
            return try? BoundedProcessRunner.capture(
                docker, arguments: ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}", contextName], timeout: 5
            )
        }
        return nil
    }

    nonisolated private static func colimaStoppedMessage(contextName: String?, endpoint: String?) -> String? {
        guard let profileName = DockerStorageContext.colimaProfileName(for: contextName, endpoint: endpoint),
              let colima = executableURL(named: "colima"),
              let output = try? BoundedProcessRunner.capture(colima, arguments: ["list", "--json"], timeout: 8),
              let profile = ColimaProfileParser.parse(output).first(where: { $0.name == profileName }),
              !profile.status.localizedCaseInsensitiveContains("running") else { return nil }
        return "Colima’s \(profileName) profile is \(profile.status.lowercased()), so Docker can’t report storage. Start that profile, then try again."
    }

    nonisolated private static func scanDockerDetails(socketPath: String) -> DockerDetailScan {
        do {
            let report = try readDockerDetailReport(socketPath: socketPath)
            return .init(objects: report.objects, error: nil)
        } catch {
            return .init(objects: [], error: "Docker couldn’t return per-item storage details. Check that the active local engine is available and try again.")
        }
    }

    nonisolated static func removeUnusedDockerImage(_ item: DockerStorageObject,
                                                    socketPath: String) async -> DockerImageRemovalScan {
        guard item.canRemoveAsUnusedImage else {
            return .init(success: false, message: "This image no longer qualifies for safe removal. Refresh the report and try again.")
        }
        do {
            let report = try readDockerDetailReport(socketPath: socketPath)
            guard let current = report.objects.first(where: { $0.kind == .images && $0.identifier == item.identifier }) else {
                return .init(success: false, message: "Docker no longer lists this image. Refresh the report to see the current storage.")
            }
            guard DockerImageRemovalPolicy.stillMatches(reviewed: item, current: current) else {
                return .init(success: false, message: "The image’s references changed since review or a container now uses it. Widmut left it in place; refresh the report and review again.")
            }
            let curl = URL(fileURLWithPath: "/usr/bin/curl")
            guard let arguments = DockerStorageCommand.imageRemovalArguments(
                socketPath: socketPath, apiVersion: report.apiVersion, imageID: item.identifier
            ) else {
                return .init(success: false, message: "Widmut couldn’t build a safe request for this image.")
            }
            let freeBefore = DiskCapacity.available()
            _ = try BoundedProcessRunner.capture(curl, arguments: arguments, timeout: 48)
            // APFS and container VM accounting can lag the successful Engine response briefly.
            try? await Task.sleep(for: .seconds(2))
            let freeAfter = DiskCapacity.available()
            let observed = DockerFreeSpaceCopy.summary(before: freeBefore, after: freeAfter)
            let message = ["Removed \(item.title). Docker may keep shared layers, so its image size and Mac-wide change can differ.", observed]
                .compactMap { $0 }.joined(separator: " ")
            return .init(success: true,
                         message: message, freeBefore: freeBefore, freeAfter: freeAfter)
        } catch {
            return .init(success: false,
                         message: "Docker declined the removal. The image may be in use by a build or dependent image. Widmut did not force it; refresh the report and review again.")
        }
    }

    private func appendDockerRemovalHistory(_ record: DockerImageRemovalHistoryRecord) {
        dockerRemovalHistory.insert(record, at: 0)
        if dockerRemovalHistory.count > 100 { dockerRemovalHistory.removeLast(dockerRemovalHistory.count - 100) }
        if let data = try? JSONEncoder().encode(dockerRemovalHistory) {
            UserDefaults.standard.set(data, forKey: Self.dockerImageHistoryKey)
        }
    }

    nonisolated private static func readDockerDetailReport(socketPath: String) throws
        -> (apiVersion: String, objects: [DockerStorageObject]) {
        let curl = URL(fileURLWithPath: "/usr/bin/curl")
        guard FileManager.default.isExecutableFile(atPath: curl.path) else {
            throw DeveloperStorageError.commandFailed("curl isn’t available at /usr/bin/curl.")
        }
        guard let versionArguments = DockerStorageCommand.versionAPIArguments(socketPath: socketPath) else {
            throw DeveloperStorageError.invalidOutput
        }
        let versionOutput = try BoundedProcessRunner.capture(curl, arguments: versionArguments, timeout: 10)
        guard let version = DockerStorageCommand.apiVersion(from: versionOutput),
              let arguments = DockerStorageCommand.detailedAPIArguments(socketPath: socketPath, apiVersion: version) else {
            throw DeveloperStorageError.invalidOutput
        }
        let output = try BoundedProcessRunner.capture(curl, arguments: arguments, timeout: 48)
        guard let objects = DockerStorageDetailParser.parse(Data(output.utf8)) else {
            throw DeveloperStorageError.invalidOutput
        }
        return (version, objects)
    }

    nonisolated private static func scanColima() -> ColimaScan {
        guard let colima = executableURL(named: "colima") else {
            return .init(profiles: [], available: false, error: nil)
        }
        do {
            let output = try BoundedProcessRunner.capture(colima, arguments: ["list", "--json"], timeout: 8)
            return .init(profiles: ColimaProfileParser.parse(output), available: true, error: nil)
        } catch {
            return .init(profiles: [], available: true,
                         error: "Colima couldn’t list its profiles. Check the Colima installation and try again.")
        }
    }

    nonisolated private static func scanLima() -> LimaScan {
        guard let limactl = executableURL(named: "limactl") else {
            return .init(profiles: [], available: false, error: nil)
        }
        do {
            let output = try BoundedProcessRunner.capture(limactl, arguments: LimaStorageCommand.listArguments(), timeout: 8)
            let profiles = LimaProfileParser.parse(output, excludingDirectories: ColimaProfilePathResolver.profileRoots())
            return .init(profiles: profiles, available: true, error: nil)
        } catch {
            return .init(profiles: [], available: true,
                         error: "Lima couldn’t list VM profiles. Check the Lima installation and try again.")
        }
    }

    nonisolated private static func executableURL(named name: String,
                                                   environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return (paths + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]).lazy
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

enum BoundedProcessRunner {
    static func capture(_ executable: URL, arguments: [String], timeout: TimeInterval) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = Mole.environment(tty: false)
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let pid = process.processIdentifier
        Mole.track(pid: pid)
        nonisolated(unsafe) var output = Data()
        nonisolated(unsafe) var diagnostics = Data()
        let reader = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: reader) {
            output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global(qos: .utility).async(group: reader) {
            diagnostics = errorPipe.fileHandleForReading.readDataToEndOfFile()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            Mole.signalTree(pid, SIGTERM)
            if exited.wait(timeout: .now() + 2) == .timedOut {
                Mole.signalTree(pid, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            reader.wait()
            Mole.untrack(pid: pid)
            throw DeveloperStorageError.timedOut
        }
        reader.wait()
        Mole.untrack(pid: pid)
        guard process.terminationStatus == 0 else {
            let details = String(decoding: diagnostics.isEmpty ? output : diagnostics, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw DeveloperStorageError.commandFailed(details.isEmpty
                ? "Command exited with status \(process.terminationStatus)."
                : String(details.prefix(320)))
        }
        guard let text = String(data: output, encoding: .utf8) else { throw DeveloperStorageError.invalidOutput }
        return text
    }
}

private enum DeveloperStorageError: LocalizedError {
    case timedOut, commandFailed(String), invalidOutput

    var errorDescription: String? {
        switch self {
        case .timedOut: "The command took too long to respond."
        case .commandFailed(let details): details
        case .invalidOutput: "The command returned data Widmut couldn’t read."
        }
    }
}

struct ContainerStorageCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: DeveloperStorageStore
    @ViewState private var confirm: ConfirmAction?
    @State private var showsDockerReview = false

    private var buildCache: DockerUsageRow? { store.dockerRows.first { $0.type.localizedCaseInsensitiveContains("build cache") } }
    private var dockerStatusTitle: String {
        if store.dockerLoading { return "Checking" }
        if store.stoppedActiveColimaProfile != nil { return "Colima stopped" }
        if store.dockerError != nil { return "Unavailable" }
        return store.dockerRows.isEmpty ? "Ready" : "Connected"
    }
    private var dockerStatusColor: Color {
        if store.dockerLoading { return Glow.blue.color }
        if store.stoppedActiveColimaProfile != nil { return Theme.warning }
        if store.dockerError != nil { return Theme.danger }
        return Theme.accent
    }
    private var canPruneBuildCache: Bool {
        store.dockerLocalContext == true && (buildCache?.reclaimableBytes ?? 0) > 0
    }

    var body: some View {
        GlowCard(glow: .lime, style: .plain, padding: 18) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox.and.arrow.backward").foregroundStyle(Theme.success)
                    Text("Docker & VM storage").cardTitle()
                    Spacer()
                    Tag(text: dockerStatusTitle, color: dockerStatusColor)
                }
                HStack(alignment: .top, spacing: 22) {
                    dockerSection
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                    virtualMachineSection
                }
                Text("Docker’s usage check can take time on large engines. VM disk limits are virtual capacity; host allocation is measured separately. Widmut only inventories VM files.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .confirmation($confirm)
        .sheet(isPresented: $showsDockerReview) { DockerStorageReviewSheet(store: store) }
        .onAppear {
            store.refreshVirtualMachines()
            store.scanDocker()
        }
    }

    private var dockerSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Docker engine").font(.system(size: 12, weight: .semibold))
            if store.dockerLoading {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking Docker storage…").caption() }
            } else if let error = store.dockerError {
                Text(error).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                if let profile = store.stoppedActiveColimaProfile {
                    Button(store.dockerStartingProfile == profile ? "Starting Colima…" : "Start Colima") {
                        askToStartColima(profile)
                    }
                    .buttonStyle(.pillSecondary)
                    .disabled(store.dockerStartingProfile != nil)
                }
                if let checked = store.dockerCheckedAt { CheckedAgo(date: checked) }
                if let message = store.dockerStartMessage {
                    Text(message).font(.system(size: 10.5))
                        .foregroundStyle(store.dockerStartFailed ? Theme.danger : Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Try again") { store.scanDocker() }.buttonStyle(.pillSecondary)
            } else if store.dockerRows.isEmpty {
                Text("Check the active Docker engine for images, containers, volumes, and build cache.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
                Button("Check Docker usage") { store.scanDocker() }.buttonStyle(.pillSecondary)
            } else {
                ForEach(store.dockerRows) { row in dockerRow(row) }
                Button("Review per-item details") { showDockerDetails() }.buttonStyle(.pillSecondary)
                Text("Review individual images, containers, volumes and cache entries. This view is read-only.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if store.dockerLocalContext == false {
                    Text("This Docker context is remote. Widmut keeps it read-only.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                } else if store.dockerLocalContext == nil {
                    Text("Widmut couldn’t confirm this engine is local, so cleanup is disabled.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                } else if canPruneBuildCache, let cache = buildCache {
                    Button("Clear build cache") { askToPrune(cache) }.buttonStyle(.pillSecondary)
                }
                HStack {
                    if let checked = store.dockerCheckedAt { CheckedAgo(date: checked) }
                    Spacer()
                    Button("Refresh") { store.scanDocker() }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.primaryText)
                        .disabled(store.dockerLoading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dockerRow(_ row: DockerUsageRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(row.type).font(.system(size: 11.5, weight: .medium))
                Spacer()
                Text(row.sizeBytes?.bytesText ?? row.sizeText).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
            }
            HStack(spacing: 8) {
                Text("\(row.active) active of \(row.totalCount)").foregroundStyle(Theme.tertiaryText)
                Spacer()
                Text("\(row.reclaimableBytes?.bytesText ?? row.reclaimableText) reclaimable")
                    .foregroundStyle(Theme.secondaryText).monospacedDigit()
            }
            .font(.system(size: 10))
        }
        .padding(.vertical, 4)
    }

    private var virtualMachineSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("Virtual machines").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Refresh") { store.refreshVirtualMachines() }.buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.accent)
                    .disabled(store.colimaLoading || store.limaLoading)
            }
            if store.colimaLoading || store.limaLoading {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Finding VM profiles…").caption() }
            }
            Text("Colima").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.secondaryText)
            if !store.colimaAvailable {
                Text("Colima isn’t installed.").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            } else if let error = store.colimaError {
                Text(error).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            } else if store.colimaProfiles.isEmpty && !store.colimaLoading {
                Text("No Colima profiles found.").font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
            } else {
                ForEach(store.colimaProfiles) { profile in colimaRow(profile) }
            }
            Text("Other Lima profiles").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.secondaryText)
            if !store.limaAvailable {
                Text("Lima isn’t installed.").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            } else if let error = store.limaError {
                Text(error).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            } else if store.limaProfiles.isEmpty && !store.limaLoading {
                Text("No separate Lima VMs found.").font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
            } else {
                ForEach(store.limaProfiles) { profile in limaRow(profile) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func colimaRow(_ profile: ColimaStorageProfile) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(profile.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Spacer()
                Tag(text: profile.status, color: profile.status.caseInsensitiveCompare("Running") == .orderedSame ? Theme.accent : Theme.secondaryText)
            }
            HStack(spacing: 8) {
                Text(profile.allocatedBytes.map { "\($0.bytesText) allocated on Mac" } ?? "Host allocation unavailable")
                    .foregroundStyle(Theme.secondaryText)
                Spacer()
                if let limit = profile.diskLimitBytes { Text("Disk cap \(limit.bytesText)").foregroundStyle(Theme.tertiaryText) }
            }
            .font(.system(size: 10)).monospacedDigit()
            if let folder = profile.folderPath {
                Button("Reveal profile files") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                }
                .buttonStyle(.plain).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.vertical, 4)
    }

    private func limaRow(_ profile: LimaStorageProfile) -> some View {
        let details = [profile.vmType, profile.architecture].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(profile.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Spacer()
                Tag(text: profile.status, color: profile.status.caseInsensitiveCompare("Running") == .orderedSame ? Theme.accent : Theme.secondaryText)
            }
            HStack(spacing: 8) {
                Text(profile.allocatedBytes.map { "\($0.bytesText) allocated on Mac" } ?? "Host allocation unavailable")
                    .foregroundStyle(Theme.secondaryText)
                Spacer()
                if let limit = profile.diskLimitBytes { Text("Disk cap \(limit.bytesText)").foregroundStyle(Theme.tertiaryText) }
            }
            .font(.system(size: 10)).monospacedDigit()
            if !details.isEmpty {
                Text(details).font(.system(size: 10)).foregroundStyle(Theme.tertiaryText)
            }
            if let folder = profile.folderPath {
                Button("Reveal profile files") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                }
                .buttonStyle(.plain).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.vertical, 4)
    }

    private func askToPrune(_ cache: DockerUsageRow) {
        let estimated = cache.reclaimableBytes?.bytesText ?? cache.reclaimableText
        confirm = .init(
            title: "Clear unused Docker build cache?",
            message: "Docker reports \(estimated) reclaimable in build cache. Widmut asks Docker to clear cache unused for 24 hours; Docker may reclaim a different amount. Images, containers, and volumes are left alone. Later builds may need to rebuild.",
            button: "Clear build cache"
        ) {
            guard let docker = DeveloperStorageStore.dockerExecutableURL() else { return }
            model.runExternal("Clearing Docker build cache", executable: docker,
                              args: DockerStorageCommand.pruneBuildCacheArguments()) {
                model.storageDidChange()
                store.scanDocker()
            }
        }
    }

    private func askToStartColima(_ profile: String) {
        confirm = .init(
            title: "Start Colima?",
            message: "Widmut will start the existing ‘\(profile)’ VM using its saved CPU, memory, and disk settings. Startup can take a little while. No Docker data will be removed.",
            button: "Start Colima"
        ) {
            store.startActiveColima()
        }
    }

    private func showDockerDetails() {
        if store.dockerLocalContext == true, store.dockerSocketPath != nil {
            showsDockerReview = true
            return
        }
        guard let docker = DeveloperStorageStore.dockerExecutableURL() else { return }
        model.runExternal("Reviewing Docker storage details", executable: docker,
                          args: DockerStorageCommand.detailedUsageArguments())
    }
}
