import Foundation
import Darwin
import Testing
@testable import Widmut

struct ProductFlowTests {
    @Test func spaceRecoveryOnlyOffersTheStorageItemsTheDetailedPageAllows() {
        let home = "/Users/recovery-test"
        func entry(_ name: String, _ path: String, size: Int64 = 1_000, insight: Bool? = true) -> AnalyzeResult.Entry {
            .init(name: name, path: path, size: size, is_dir: true, last_access: nil, insight: insight, cleanable: nil)
        }
        let result = AnalyzeResult(path: nil, overview: true, scan_status: nil, entries: [
            entry("Simulator cache", "\(home)/Library/Developer/CoreSimulator/Caches/Old"),
            entry("Private data", "\(home)/Library/Containers/App/Data"),
            entry("Personal downloads", "\(home)/Downloads/Archive"),
            entry("Old Downloads (90d+)", "\(home)/Downloads", size: 500),
            entry("Not a summary", "\(home)/Library/Developer/Simulators", insight: false),
            entry("Zero size", "\(home)/Library/Caches/Empty", size: 0),
            entry("Missing item", "\(home)/Library/Caches/Missing"),
        ], large_files: nil)

        let reviewed = SpaceRecoveryReview.cleanableInsights(in: result, home: home) { !$0.hasSuffix("/Missing") }

        #expect(reviewed.map(\.name) == ["Simulator cache"])
        #expect(SpaceRecoveryReview.cleanableInsights(in: nil, home: home).isEmpty)
        let nested = AnalyzeResult(path: nil, overview: false, scan_status: nil, entries: result.entries, large_files: nil)
        #expect(SpaceRecoveryReview.cleanableInsights(in: nested, home: home).isEmpty)
    }

    @Test func spaceRecoveryRanksOnlyAppsWithKnownPositiveSizes() {
        func app(_ name: String, size: String?) -> InstalledApp {
            .init(name: name, bundle_id: nil, source: nil, uninstall_name: name, path: "/Applications/\(name).app", size: size)
        }
        let ranked = SpaceRecoveryReview.largestApps([
            app("Tiny", size: "10MB"), app("Unknown", size: nil), app("Large", size: "2.4GB"),
            app("Medium", size: "740MB"), app("Zero", size: "0B"),
        ])

        #expect(ranked.map(\.name) == ["Large", "Medium", "Tiny"])
        #expect(SpaceRecoveryReview.largestApps([app("Large", size: "2.4GB")], limit: 0).isEmpty)
    }

    @Test func homebrewFormulaInventoryParsesVersionsAndRejectsUnsafeNames() {
        let formulas = HomebrewFormulaListParser.parse("""
        node 22.14.0
        tap/custom-tool 1.2.3
        --help 9.9
        bad;command 1
        node 20.1.0
        """)

        #expect(formulas.map(\.name) == ["node", "tap/custom-tool"])
        #expect(formulas.first(where: { $0.name == "node" })?.versions == "22.14.0")
        #expect(!HomebrewFormulaCommand.isSafeFormulaName("--help"))
        #expect(!HomebrewFormulaCommand.isSafeFormulaName("node;rm"))
        #expect(!HomebrewFormulaCommand.isSafeFormulaName("tap/../outside"))
    }

    @Test func homebrewFormulaSizesMatchUniqueNamesAndSkipAmbiguousTaps() throws {
        let sizeOutput = """
        ==> Formulae sizes:
        mongodb/brew/mongodb-community 288.6MB
        node 89.4MB
        mytap/lib 1.25 GB
        another/lib 20MB
        Total 4GB
        """
        let formulas = HomebrewFormulaListParser.parse("""
        node 26.7.0
        mongodb-community 8.3.7
        lib 1.2.0
        """, sizeOutput: sizeOutput)

        #expect(formulas.first(where: { $0.name == "node" })?.sizeBytes == 89_400_000)
        #expect(formulas.first(where: { $0.name == "mongodb-community" })?.sizeBytes == 288_600_000)
        #expect(formulas.first(where: { $0.name == "lib" })?.sizeBytes == nil)
        #expect(HomebrewFormulaCommand.sizeArguments() == ["info", "--sizes", "--installed", "--formula"])

        let oldCache = Data(#"{"name":"node","versions":"22.0.0"}"#.utf8)
        #expect(try JSONDecoder().decode(HomebrewFormula.self, from: oldCache).sizeBytes == nil)
    }

    @Test func dockerUsageJsonReportsCategorySizesWithoutGuessingReclaimedBytes() {
        let report = DockerUsageParser.parse("""
        {"Active":"2","Reclaimable":"2.498GB (94%)","Size":"2.631GB","TotalCount":"6","Type":"Images"}
        {"Active":"0","Reclaimable":"1.114kB (49%)","Size":"2.23kB","TotalCount":"7","Type":"Containers"}
        not-json
        """)

        #expect(report.count == 2)
        #expect(report.first(where: { $0.type == "Images" })?.sizeBytes == 2_631_000_000)
        #expect(report.first(where: { $0.type == "Images" })?.reclaimableBytes == 2_498_000_000)
        #expect(report.first(where: { $0.type == "Containers" })?.reclaimableBytes == 1_114)
    }

    @Test func dockerCacheCleanupStaysNarrowAndOnlyTargetsLocalEndpoints() {
        let args = DockerStorageCommand.pruneBuildCacheArguments()
        #expect(args == ["builder", "prune", "--filter", "until=24h"])
        #expect(DockerStorageCommand.detailedUsageArguments() == ["system", "df", "--verbose"])
        #expect(DockerStorageCommand.localSocketPath(from: "unix:///tmp/docker.sock") == "/tmp/docker.sock")
        #expect(DockerStorageCommand.localSocketPath(from: "ssh://builder.example") == nil)
        #expect(DockerStorageCommand.versionAPIArguments(socketPath: "/tmp/docker.sock")?.last == "http://localhost/version")
        #expect(DockerStorageCommand.apiVersion(from: #"{"ApiVersion":"1.57"}"#) == "1.57")
        #expect(DockerStorageCommand.apiVersion(from: #"{"ApiVersion":"1.57;rm"}"#) == nil)
        #expect(DockerStorageCommand.detailedAPIArguments(socketPath: "/tmp/docker.sock", apiVersion: "1.57")?.last ==
                "http://localhost/v1.57/system/df?verbose=1")
        #expect(DockerStorageCommand.detailedAPIArguments(socketPath: "/tmp/docker.sock", apiVersion: "1.57;rm") == nil)
        let imageID = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let removeArgs = DockerStorageCommand.imageRemovalArguments(socketPath: "/tmp/docker.sock", apiVersion: "1.57", imageID: imageID) ?? []
        #expect(removeArgs.contains("--request") && removeArgs.contains("DELETE"))
        #expect(removeArgs.last?.contains("?force=false&noprune=true") == true)
        #expect(!removeArgs.contains("force=true") && !removeArgs.contains("noprune=false"))
        #expect(DockerStorageCommand.imageRemovalArguments(socketPath: "/tmp/docker.sock", apiVersion: "1.57", imageID: "sha256:bad") == nil)
        #expect(!args.contains("--force") && !args.contains("--all") && !args.contains("--volumes"))
        #expect(DockerStorageCommand.isLocalEndpoint("unix:///Users/me/.colima/default/docker.sock"))
        #expect(!DockerStorageCommand.isLocalEndpoint("ssh://builder.example"))
        #expect(!DockerStorageCommand.isLocalEndpoint("tcp://10.0.0.1:2375"))
    }

    @Test func dockerPerObjectReviewReadsModernAndLegacyEngineAPIResponses() {
        let safeImageID = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let modern = DockerStorageDetailParser.parse(Data("""
        {
          "ImageUsage":{"Items":[{"Id":"\(safeImageID)","RepoTags":["api:latest"],"RepoDigests":["api@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"],"Size":2048,"SharedSize":512,"Containers":0}]},
          "ContainerUsage":{"Items":[{"Id":"container1234567890","Names":["/worker"],"Image":"api:latest","State":"exited","SizeRw":4096}]},
          "VolumeUsage":{"Items":[{"Name":"db-data","Driver":"local","UsageData":{"Size":8192,"RefCount":0}}]},
          "BuildCacheUsage":{"Items":[{"ID":"cache1234567890","Description":"linux/arm64 compile","InUse":false,"Shared":true,"Size":16384}]}
        }
        """.utf8)) ?? []

        #expect(modern.count == 4)
        #expect(modern.first(where: { $0.kind == .images })?.title == "api:latest")
        #expect(modern.first(where: { $0.kind == .images })?.sharedBytes == 512)
        #expect(modern.first(where: { $0.kind == .images })?.canRemoveAsUnusedImage == true)
        #expect(modern.first(where: { $0.kind == .containers })?.title == "worker")
        #expect(modern.first(where: { $0.kind == .containers })?.sizeBytes == 4096)
        #expect(modern.first(where: { $0.kind == .volumes })?.detail.contains("Not attached") == true)
        #expect(modern.first(where: { $0.kind == .buildCache })?.detail.contains("Unused cache record") == true)

        let reviewedImage = modern.first(where: { $0.kind == .images })!
        let stillUnused = DockerStorageDetailParser.parse(Data("""
        {"Images":[{"Id":"\(safeImageID)","RepoTags":["api:latest"],"RepoDigests":["api@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"],"Containers":0}]}
        """.utf8))?.first
        let nowInUse = DockerStorageDetailParser.parse(Data("""
        {"Images":[{"Id":"\(safeImageID)","RepoTags":["api:latest"],"RepoDigests":["api@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"],"Containers":1}]}
        """.utf8))?.first
        let retagged = DockerStorageDetailParser.parse(Data("""
        {"Images":[{"Id":"\(safeImageID)","RepoTags":["api:new"],"RepoDigests":["api@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"],"Containers":0}]}
        """.utf8))?.first
        #expect(stillUnused.map { DockerImageRemovalPolicy.stillMatches(reviewed: reviewedImage, current: $0) } == true)
        #expect(nowInUse.map { DockerImageRemovalPolicy.stillMatches(reviewed: reviewedImage, current: $0) } == false)
        #expect(retagged.map { DockerImageRemovalPolicy.stillMatches(reviewed: reviewedImage, current: $0) } == false)

        let multiTag = DockerStorageDetailParser.parse(Data("""
        {"Images":[{"Id":"\(safeImageID)","RepoTags":["api:latest","api:stable"],"Containers":0}]}
        """.utf8))?.first
        #expect(multiTag?.canRemoveAsUnusedImage == false)

        let mismatchedRepository = DockerStorageDetailParser.parse(Data("""
        {"Images":[{"Id":"\(safeImageID)","RepoTags":["api:latest"],"RepoDigests":["other-api@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"],"Containers":0}]}
        """.utf8))?.first
        #expect(mismatchedRepository?.canRemoveAsUnusedImage == false)
        #expect(modern.first(where: { $0.kind == .images })?.canRemoveAsUnusedImage == true)

        let legacy = DockerStorageDetailParser.parse(Data(#"{"Images":[{"Id":"sha256:older","RepoTags":["old:tag"],"Size":1024,"Containers":1}],"Containers":[],"Volumes":[],"BuildCache":[]}"#.utf8)) ?? []
        #expect(legacy.count == 1)
        #expect(legacy.first?.detail.contains("Referenced by 1 container") == true)
    }

    @Test func dockerRemovalHistoryUsesObservedMacFreeSpaceWithoutCallingItReclaimedBytes() throws {
        #expect(DockerFreeSpaceCopy.summary(before: nil, after: 100) == nil)
        #expect(DockerFreeSpaceCopy.summary(before: 100, after: 100)?.contains("have not changed") == true)
        #expect(DockerFreeSpaceCopy.summary(before: 100, after: 200)?.contains("rose by about") == true)
        #expect(DockerFreeSpaceCopy.summary(before: 200, after: 100)?.contains("reads") == true)

        let record = DockerImageRemovalHistoryRecord(
            id: UUID(), date: Date(timeIntervalSince1970: 1_800_000_000), image: "api:latest",
            imageID: "sha256:0123456789abcdef", succeeded: true,
            message: "Docker confirmed removal.", freeBefore: 10_000, freeAfter: 14_000
        )
        let restored = try JSONDecoder().decode(DockerImageRemovalHistoryRecord.self,
                                                from: JSONEncoder().encode(record))
        #expect(restored == record)
        #expect(restored.freeSpaceDelta == 4_000)
    }

    @Test func dockerRemovalConfirmationKeepsItsImageIdentityAcrossReviewRefresh() {
        let firstID = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let secondID = "sha256:abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let first = DockerStorageDetailParser.parse(Data(Self.dockerImageReport(
            imageID: firstID, tag: "api:first", containers: 0).utf8))?.first
        let second = DockerStorageDetailParser.parse(Data(Self.dockerImageReport(
            imageID: secondID, tag: "api:second", containers: 0).utf8))?.first
        guard let first, let second else {
            Issue.record("The Docker fixtures should parse into image rows.")
            return
        }

        let confirmation = DockerImageRemovalConfirmation(image: first)
        let refreshedReview = [second]
        var confirmedID: String?
        confirmation.confirm { confirmedID = $0.identifier }

        #expect(refreshedReview.first?.identifier == secondID)
        #expect(confirmedID == firstID)
        #expect(confirmation.message.contains("image ID …\(firstID.suffix(12))"))
        #expect(!confirmation.message.contains("image ID …\(secondID.suffix(12))"))
    }

    @Test func dockerImageRemovalCompletesAgainstMockUnixSocketEngine() async throws {
        let imageID = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let server = try MockDockerEngineServer(imageID: imageID, tag: "api:latest", containers: 0,
                                                expectedRequests: 3)
        defer { server.stop() }
        let reviewed = DockerStorageDetailParser.parse(Data(Self.dockerImageReport(
            imageID: imageID, tag: "api:latest", containers: 0).utf8))?.first
        guard let reviewed else {
            Issue.record("The Docker fixture should parse into an image row.")
            return
        }

        let result = await DeveloperStorageStore.removeUnusedDockerImage(reviewed, socketPath: server.socketPath)

        #expect(result.success)
        #expect(result.message.contains("Removed api:latest"))
        #expect(result.freeBefore != nil && result.freeAfter != nil)
        #expect(server.requests.count == 3)
        #expect(server.requests[0].hasPrefix("GET /version HTTP/1.1"))
        #expect(server.requests[1].hasPrefix("GET /v1.41/system/df?verbose=1 HTTP/1.1"))
        #expect(server.requests[2] == "DELETE /v1.41/images/sha256%3A\(imageID.dropFirst("sha256:".count))?force=false&noprune=true HTTP/1.1")
    }

    @Test func dockerImageRemovalRefusesChangedReferencesBeforeDelete() async throws {
        let imageID = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let server = try MockDockerEngineServer(imageID: imageID, tag: "api:new", containers: 0,
                                                expectedRequests: 2)
        defer { server.stop() }
        let reviewed = DockerStorageDetailParser.parse(Data(Self.dockerImageReport(
            imageID: imageID, tag: "api:reviewed", containers: 0).utf8))?.first
        guard let reviewed else {
            Issue.record("The Docker fixture should parse into an image row.")
            return
        }

        let result = await DeveloperStorageStore.removeUnusedDockerImage(reviewed, socketPath: server.socketPath)

        #expect(!result.success)
        #expect(result.message.contains("references changed"))
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { !$0.hasPrefix("DELETE ") })
    }

    fileprivate static func dockerImageReport(imageID: String, tag: String, containers: Int) -> String {
        let digest = imageID.replacingOccurrences(of: "sha256:", with: "")
        let repository = String(tag[..<(tag.lastIndex(of: ":") ?? tag.endIndex)])
        return """
        {"ImageUsage":{"Items":[{"Id":"\(imageID)","RepoTags":["\(tag)"],"RepoDigests":["\(repository)@sha256:\(digest)"],"Size":4096,"SharedSize":1024,"Containers":\(containers)}]},
         "ContainerUsage":{"Items":[]},"VolumeUsage":{"Items":[]},"BuildCacheUsage":{"Items":[]}}
        """
    }

    @Test func colimaProfilesAreParsedAndProfilePathsCannotEscapeTheirHome() throws {
        let parsed = ColimaProfileParser.parse("""
        {"name":"default","status":"Stopped","arch":"aarch64","cpus":4,"memory":6442450944,"disk":21474836480,"runtime":"docker"}
        {"name":"../outside","status":"Running","disk":999}
        """)
        #expect(parsed.count == 1)
        #expect(parsed.first?.name == "default")
        #expect(parsed.first?.diskLimitBytes == 21_474_836_480)

        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-colima-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let profile = home.appendingPathComponent(".colima/_lima/dev", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 4096).write(to: profile.appendingPathComponent("diffdisk"))

        #expect(ColimaProfilePathResolver.resolve(name: "dev", home: home)?.standardizedFileURL == profile.standardizedFileURL)
        #expect(ColimaProfilePathResolver.resolve(name: "../outside", home: home) == nil)
    }

    @Test func limaProfilesReportHostAllocationAndSkipColimaManagedVMs() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-lima-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let limaFolder = sandbox.appendingPathComponent(".lima/dev", isDirectory: true)
        let colimaFolder = sandbox.appendingPathComponent(".colima/_lima/default", isDirectory: true)
        try FileManager.default.createDirectory(at: limaFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: colimaFolder, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 8_192).write(to: limaFolder.appendingPathComponent("diffdisk"))

        let profiles = LimaProfileParser.parse("""
        {"name":"dev","status":"Stopped","dir":"\(limaFolder.path)","arch":"aarch64","disk":21474836480,"vmType":"vz"}
        {"name":"default","status":"Running","dir":"\(colimaFolder.path)","disk":10737418240}
        {"name":"../outside","status":"Running","dir":"\(sandbox.path)"}
        {"name":"relative","status":"Stopped","dir":"relative/path"}
        """, excludingDirectories: [sandbox.appendingPathComponent(".colima", isDirectory: true)])

        #expect(profiles.map(\.name) == ["dev", "relative"])
        #expect(profiles.first?.diskLimitBytes == 21_474_836_480)
        #expect(profiles.first?.architecture == "aarch64")
        #expect((profiles.first?.allocatedBytes ?? 0) > 0)
        #expect(profiles.last?.folderPath == nil)
        #expect(!LimaProfileParser.isSafeInstanceName("../outside"))
        #expect(LimaStorageCommand.listArguments() == ["list", "--format", "json", "--tty=false"])
    }

    @Test func homebrewUninstallPreviewAndExecutionKeepDependencyChecks() {
        let preview = HomebrewFormulaCommand.uninstallArguments(["node", "tap/custom-tool"], dryRun: true)
        let uninstall = HomebrewFormulaCommand.uninstallArguments(["node"], dryRun: false)

        #expect(preview == ["uninstall", "--dry-run", "--formula", "node", "tap/custom-tool"])
        #expect(uninstall == ["uninstall", "--formula", "node"])
        #expect((preview + uninstall).allSatisfy { $0 != "--force" && $0 != "--ignore-dependencies" })
        #expect(HomebrewFormulaCommand.uninstallArguments(["node;rm"], dryRun: false).isEmpty)
    }

    @Test func homebrewAutoremoveHasAReadOnlyPreviewAndNoOverrideFlags() {
        let preview = HomebrewFormulaCommand.autoremoveArguments(dryRun: true)
        let remove = HomebrewFormulaCommand.autoremoveArguments(dryRun: false)

        #expect(preview == ["autoremove", "--dry-run"])
        #expect(remove == ["autoremove"])
        #expect((preview + remove).allSatisfy { $0 != "--force" && $0 != "--ignore-dependencies" })
    }

    @Test func checkupFindsPressureWithoutChoosingADestructiveAction() throws {
        let json = #"{"disks":[{"mount":"/","used":234,"total":245}],"cpu":{"usage":92},"thermal":{"cpu_temp":93},"top_processes":[{"pid":42,"name":"Renderer","cpu":71,"memory_bytes":4000000000}]}"#
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        let findings = MacDiagnostics.findings(status: status, pressure: .critical, cpuHighFor: 31)

        #expect(findings.map(\.id).contains("storage-low"))
        #expect(findings.map(\.id).contains("memory-4"))
        #expect(findings.map(\.id).contains("cpu-sustained"))
        #expect(findings.map(\.id).contains("thermal-hot"))
        #expect(findings.first(where: { $0.id == "storage-low" })?.destination == .recovery)
        #expect(findings.allSatisfy { $0.destination == .recovery || $0.destination == nil })
        #expect(findings.first(where: { $0.id == "cpu-sustained" })?.detail.contains("Renderer") == true)
    }

    @Test func checkupUsesTheSamePhysicalFreeSpaceAsTheOverviewCard() throws {
        let json = #"{"disks":[{"mount":"/","used":220,"total":245,"purgeable":2}]}"#
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        let metrics = AccurateDiskMetrics(isAvailable: true, totalBytes: 250, physicalFreeBytes: 23,
                                          availableInclPurgeableBytes: 25, purgeableBytes: 2, usedBytes: 225)
        let finding = MacDiagnostics.findings(status: status, pressure: .normal, cpuHighFor: 0,
                                              diskMetrics: metrics).first

        #expect(finding?.detail.contains("Physical free space is 23 bytes") == true)
        #expect(finding?.detail.contains("2 bytes may be reclaimed by macOS") == true)
        #expect(finding?.id == "storage-low")
    }

    @Test func checkupDoesNotFallBackToMolesDiskTotalWhenSharedPhysicalReadingIsUnavailable() throws {
        let json = #"{"disks":[{"mount":"/","used":221,"total":245,"purgeable":2}],"cpu":{"usage":22}}"#
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        let unavailable = AccurateDiskMetrics(isAvailable: false, totalBytes: 0, physicalFreeBytes: 0,
                                              availableInclPurgeableBytes: 0, purgeableBytes: 0, usedBytes: 0)
        let findings = MacDiagnostics.findings(status: status, pressure: .normal, cpuHighFor: 0,
                                               diskMetrics: unavailable)

        #expect(!findings.contains(where: { $0.id.hasPrefix("storage-") }))
    }

    @Test func checkupDoesNotRaiseWarningsForNormalSnapshot() throws {
        let json = #"{"disks":[{"mount":"/","used":100,"total":1000}],"cpu":{"usage":22},"thermal":{"cpu_temp":56}}"#
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        #expect(MacDiagnostics.findings(status: status, pressure: .normal, cpuHighFor: 0).isEmpty)
    }

    @Test func cleanupResultSeparatesTrackedFileSizeFromMacFreeSpaceChange() {
        let increased = SpaceChangeSummary.text(cleanupTotal: 1_000_000_000,
                                                before: 10_000_000_000, after: 10_500_000_000)
        #expect(increased.contains("Tracked file size removed: 1 GB"))
        #expect(increased.contains("Mac free space rose by 500 MB"))

        let unchanged = SpaceChangeSummary.text(cleanupTotal: 750_000_000,
                                                before: 10_000_000_000, after: 10_000_000_000)
        #expect(unchanged.contains("Mac free space did not change in this reading"))

        let decreased = SpaceChangeSummary.text(cleanupTotal: 500_000_000,
                                                before: 10_000_000_000, after: 9_900_000_000)
        #expect(decreased.contains("Mac free space fell by 100 MB"))
        #expect(decreased.contains("other disk activity can affect this reading"))
    }

    @Test func lmStudioFolderResolutionStaysInsideTheChosenModelRoot() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-model-path-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("models", isDirectory: true)
        let model = root.appendingPathComponent("publisher/model", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)

        #expect(LMStudioModelPath.folder(root: root, publisher: "publisher", key: "publisher/model") == model.standardizedFileURL)
        #expect(LMStudioModelPath.folder(root: root, publisher: "publisher", key: "publisher/../outside") == nil)
    }

    @Test func lmStudioFolderResolutionRejectsSymbolicLinks() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-model-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("models", isDirectory: true)
        let outside = sandbox.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("publisher", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("publisher/model"), withDestinationURL: outside)

        #expect(LMStudioModelPath.folder(root: root, publisher: "publisher", key: "publisher/model") == nil)
    }

    @Test func automaticCleanupPathsAreFixedAndStayUnderTheChosenHome() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)

        #expect(AutoCleanupPathResolver.resolve(home: home, relativePath: ".npm/_cacache") == npm.standardizedFileURL)
        #expect(AutoCleanupPathResolver.resolve(home: home, relativePath: "../outside") == nil)
        #expect(AutoCleanupCache.allCases.flatMap(\.relativePaths).allSatisfy { !$0.hasPrefix("/") && !$0.contains("..") })
    }

    @Test func automaticCleanupRejectsSymlinkedCacheParents() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-cache-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let outside = sandbox.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("_cacache", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".npm", isDirectory: true), withDestinationURL: outside)

        #expect(AutoCleanupPathResolver.resolve(home: home, relativePath: ".npm/_cacache") == nil)
    }

    @Test func automaticCleanupPreviewMeasuresOnlyTheSelectedCache() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: 8192).write(to: npm.appendingPathComponent("entry.data"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cache/pip", isDirectory: true), withIntermediateDirectories: true)

        let preview = AutoCleanupPreviewScanner.scan([.npm], home: home)
        #expect(preview.selected == [.npm])
        #expect(preview.rows.count == 1)
        #expect(preview.rows.first?.folderCount == 1)
        #expect(preview.rows.first?.fileCount == 1)
        #expect((preview.rows.first?.bytes ?? 0) > 0)
    }

    @Test func automaticCleanupDeletesOnlyTheChosenCacheInATemporaryHome() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-execute-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        let pip = home.appendingPathComponent("Library/Caches/pip", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pip, withIntermediateDirectories: true)
        try Data("npm cache".utf8).write(to: npm.appendingPathComponent("entry"))
        try Data("pip cache".utf8).write(to: pip.appendingPathComponent("entry"))

        let result = AutoCleanupExecutor.run(selected: [.npm], home: home, activeCommands: [],
                                             openHandleProbe: { _ in .idle })
        #expect(result.removed == [AutoCleanupCache.npm.title])
        #expect(!FileManager.default.fileExists(atPath: npm.path))
        #expect(FileManager.default.fileExists(atPath: pip.path))
    }

    @Test func automaticCleanupSkipsAnActivePackageManagerAndUnknownProcessState() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-skip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: npm.appendingPathComponent("entry"))

        let active = AutoCleanupExecutor.run(selected: [.npm], home: home,
                                             activeCommands: ["/opt/homebrew/bin/npm --prefix /tmp/project install"])
        #expect(active.removed.isEmpty)
        #expect(!active.skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: npm.path))

        let unknown = AutoCleanupExecutor.run(selected: [.npm], home: home, activeCommands: nil)
        #expect(unknown.removed.isEmpty)
        #expect(!unknown.skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: npm.path))
    }

    @Test func automaticCleanupSkipsCachesWithOpenOrUnknownFileHandles() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-open-handle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: npm.appendingPathComponent("entry"))

        for state in [AutoCleanupOpenHandleState.open, .unknown("fixture could not inspect")] {
            let result = AutoCleanupExecutor.run(selected: [.npm], home: home, activeCommands: [],
                                                 openHandleProbe: { _ in state })
            #expect(result.removed.isEmpty)
            #expect(!result.skipped.isEmpty)
            #expect(FileManager.default.fileExists(atPath: npm.path))
        }
    }

    @Test func automaticCleanupOpenHandleProbeDetectsAnOpenCacheFile() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-probe-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        let entry = npm.appendingPathComponent("entry")
        try Data("cache".utf8).write(to: entry)
        #expect(AutoCleanupOpenHandleProbe.state(at: npm, timeout: 15) == .idle)

        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sh")
        holder.arguments = ["-c", "exec 9< \"$1\"; exec /bin/sleep 10", "widmut-probe", entry.path]
        holder.standardOutput = FileHandle.nullDevice
        holder.standardError = FileHandle.nullDevice
        try holder.run()
        defer {
            if holder.isRunning {
                holder.terminate()
                holder.waitUntilExit()
            }
        }
        usleep(50_000)

        #expect(AutoCleanupOpenHandleProbe.state(at: npm, timeout: 15) == .open)
    }

    @Test func automaticCleanupRechecksCacheIdentityAfterOpenHandleProbe() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-auto-cache-replaced-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let npm = home.appendingPathComponent(".npm/_cacache", isDirectory: true)
        let replacement = home.appendingPathComponent(".npm/replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: npm, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: npm.appendingPathComponent("entry"))

        let result = AutoCleanupExecutor.run(selected: [.npm], home: home, activeCommands: [],
                                             openHandleProbe: { path in
            try? FileManager.default.moveItem(at: path, to: replacement)
            try? FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try? Data("replacement".utf8).write(to: path.appendingPathComponent("entry"))
            return .idle
        })
        #expect(result.removed.isEmpty)
        #expect(!result.skipped.isEmpty)
        #expect(String(data: try Data(contentsOf: npm.appendingPathComponent("entry")), encoding: .utf8) == "replacement")
    }

    @Test func automaticCleanupHistoryPersistsTheObservedFreeSpaceChange() throws {
        let record = AutoCleanupHistoryRecord(id: UUID(), date: Date(timeIntervalSince1970: 1_000),
                                              trigger: "Manual run", selected: ["npm downloads"],
                                              removed: ["npm downloads"], skipped: [], failed: [],
                                              freeBefore: 100, freeAfter: 240, message: "Removed selected cache files.")
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(AutoCleanupHistoryRecord.self, from: data)

        #expect(decoded.trigger == "Manual run")
        #expect(decoded.selected == ["npm downloads"])
        #expect(decoded.removed == ["npm downloads"])
        #expect(decoded.freeSpaceDelta == 140)
    }

    @Test func automaticCleanupScheduleHonorsWeeklyAndStorageCooldowns() {
        let week: TimeInterval = 7 * 24 * 60 * 60
        let day: TimeInterval = 24 * 60 * 60
        let now: TimeInterval = 1_000_000

        #expect(!AutoCleanupSchedulePolicy.isDue(trigger: .weekly, lastRun: now, now: now + week - 1,
                                                  freeBytes: 1, thresholdGB: 20))
        #expect(AutoCleanupSchedulePolicy.isDue(trigger: .weekly, lastRun: now, now: now + week,
                                                freeBytes: 1, thresholdGB: 20))
        #expect(!AutoCleanupSchedulePolicy.isDue(trigger: .lowStorage, lastRun: now, now: now + day - 1,
                                                  freeBytes: 1, thresholdGB: 20))
        #expect(AutoCleanupSchedulePolicy.isDue(trigger: .lowStorage, lastRun: now, now: now + day,
                                                freeBytes: 1, thresholdGB: 20))
        #expect(!AutoCleanupSchedulePolicy.isDue(trigger: .lowStorage, lastRun: 0, now: now,
                                                  freeBytes: 30_000_000_000, thresholdGB: 20))
        #expect(AutoCleanupSchedulePolicy.retryAfterSkippedRun(at: now, skipped: true) == now + 1800)
        #expect(AutoCleanupSchedulePolicy.retryAfterSkippedRun(at: now, skipped: false) == 0)
    }

    @Test func homebrewCleanupTargetsOnlyTheReportedDownloadsDirectory() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-homebrew-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let cacheRoot = sandbox.appendingPathComponent("custom-brew-cache", isDirectory: true)
        let downloads = cacheRoot.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("archive".utf8).write(to: downloads.appendingPathComponent("archive.tar.gz"))
        try Data("keep".utf8).write(to: cacheRoot.appendingPathComponent("api-cache.json"))

        #expect(AutoCleanupPathResolver.resolveHomebrewDownloads(cacheRoot: cacheRoot) == downloads.standardizedFileURL)
        let preview = AutoCleanupPreviewScanner.scan([.homebrew], home: home, homebrewCacheRoot: cacheRoot)
        #expect(preview.rows.first?.fileCount == 1)
        #expect((preview.rows.first?.bytes ?? 0) > 0)
        let result = AutoCleanupExecutor.run(selected: [.homebrew], home: home, activeCommands: [],
                                             homebrewCacheRoot: cacheRoot, openHandleProbe: { _ in .idle })
        #expect(result.removed == [AutoCleanupCache.homebrew.title])
        #expect(!FileManager.default.fileExists(atPath: downloads.path))
        #expect(FileManager.default.fileExists(atPath: cacheRoot.appendingPathComponent("api-cache.json").path))
    }

    @Test func homebrewCleanupSkipsWhileBrewIsUsingDownloads() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-homebrew-active-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let cacheRoot = sandbox.appendingPathComponent("cache", isDirectory: true)
        let downloads = cacheRoot.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: downloads.appendingPathComponent("archive"))

        let result = AutoCleanupExecutor.run(selected: [.homebrew], home: home,
                                             activeCommands: ["/opt/homebrew/bin/brew install wget"],
                                             homebrewCacheRoot: cacheRoot)
        #expect(result.removed.isEmpty)
        #expect(!result.skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: downloads.path))
    }

    @Test func homebrewCleanupRejectsASymlinkedDownloadsFolder() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-homebrew-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let cacheRoot = sandbox.appendingPathComponent("cache", isDirectory: true)
        let outside = sandbox.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("archive"))
        try FileManager.default.createSymbolicLink(at: cacheRoot.appendingPathComponent("downloads", isDirectory: true),
                                                   withDestinationURL: outside)

        #expect(AutoCleanupPathResolver.resolveHomebrewDownloads(cacheRoot: cacheRoot) == nil)
        let result = AutoCleanupExecutor.run(selected: [.homebrew], home: home, activeCommands: [],
                                             homebrewCacheRoot: cacheRoot)
        #expect(result.removed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("archive").path))
    }

    @Test func xcodeCleanupRemovesOnlyDerivedDataAndSkipsActiveBuilds() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-xcode-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let derived = home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        let sources = home.appendingPathComponent("Projects/MyApp/Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try Data("build output".utf8).write(to: derived.appendingPathComponent("artifact"))
        try Data("source".utf8).write(to: sources.appendingPathComponent("main.swift"))

        let active = AutoCleanupExecutor.run(selected: [.xcode], home: home,
                                             activeCommands: ["/Applications/Xcode.app/Contents/MacOS/Xcode"])
        #expect(active.removed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: derived.path))

        let idle = AutoCleanupExecutor.run(selected: [.xcode], home: home, activeCommands: [],
                                           openHandleProbe: { _ in .idle })
        #expect(idle.removed == [AutoCleanupCache.xcode.title])
        #expect(!FileManager.default.fileExists(atPath: derived.path))
        #expect(FileManager.default.fileExists(atPath: sources.path))
    }

    @Test func browserCleanupSkipsOpenBrowsersAndLeavesProfilesAlone() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-browser-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default/Cookies")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("profile".utf8).write(to: profile)
        let cache = home.appendingPathComponent("Library/Caches/Google/Chrome", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: cache.appendingPathComponent("entry"))

        let active = AutoCleanupExecutor.run(selected: [.browsers], home: home,
                                             activeCommands: ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome --type=renderer"])
        #expect(active.removed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: cache.path))

        let idle = AutoCleanupExecutor.run(selected: [.browsers], home: home, activeCommands: [],
                                           openHandleProbe: { _ in .idle })
        #expect(idle.removed == [AutoCleanupCache.browsers.title])
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(FileManager.default.fileExists(atPath: profile.path))
    }
}

private final class MockDockerEngineServer: @unchecked Sendable {
    let socketPath: String
    private let descriptor: Int32
    private let expectedRequests: Int
    private let detailsBody: String
    private let queue = DispatchQueue(label: "WidmutTests.MockDockerEngine")
    private let lock = NSLock()
    private var capturedRequests: [String] = []

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequests
    }

    init(imageID: String, tag: String, containers: Int, expectedRequests: Int) throws {
        socketPath = "/tmp/widmut-\(UUID().uuidString.prefix(8)).sock"
        self.expectedRequests = expectedRequests
        detailsBody = ProductFlowTests.dockerImageReport(imageID: imageID, tag: tag, containers: containers)

        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw NSError(domain: "MockDockerEngineServer", code: Int(errno)) }
        descriptor = listener

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        _ = withUnsafeMutablePointer(to: &address.sun_path) { pathPointer in
            pathPointer.withMemoryRebound(to: CChar.self, capacity: pathCapacity) { characters in
                socketPath.withCString { source in strlcpy(characters, source, pathCapacity) }
            }
        }
        let bindResult = withUnsafePointer(to: &address) { addressPointer in
            addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(listener, 4) == 0 else {
            Darwin.close(listener)
            throw NSError(domain: "MockDockerEngineServer", code: Int(errno))
        }
        queue.async { [self] in serve() }
    }

    func stop() { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }

    deinit {
        Darwin.close(descriptor)
        _ = socketPath.withCString { Darwin.unlink($0) }
    }

    private func serve() {
        for _ in 0..<expectedRequests {
            let client = Darwin.accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            let request = readRequest(client)
            let firstLine = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
            lock.lock()
            capturedRequests.append(firstLine)
            lock.unlock()

            let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let body: String
            if target == "/version" {
                body = #"{"ApiVersion":"1.41"}"#
            } else if target == "/v1.41/system/df?verbose=1" {
                body = detailsBody
            } else if target.hasPrefix("/v1.41/images/"), firstLine.hasPrefix("DELETE ") {
                body = "[]"
            } else {
                send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", to: client)
                Darwin.close(client)
                continue
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            send(response, to: client)
            Darwin.close(client)
        }
    }

    private func readRequest(_ client: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = Darwin.read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private func send(_ response: String, to client: Int32) {
        let bytes = Array(response.utf8)
        bytes.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.write(client, baseAddress.advanced(by: sent), buffer.count - sent)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
