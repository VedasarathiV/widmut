import Foundation
import Darwin
import Testing
@testable import Widmut

@Suite("Command Center Modules")
struct NewModulesTests {
    @Test func allPagesBelongToExactlyOneSection() {
        let grouped = PageSection.allCases.flatMap(\.pages)
        #expect(Set(grouped) == Set(Page.allCases))
        #expect(grouped.count == Page.allCases.count)
        #expect(Page.allCases.allSatisfy { PageSection.section(for: $0).pages.contains($0) })
        #expect(Page.navigation == Page.allCases.filter { $0 != .recovery })
    }

    @Test @MainActor func cleanupSelectionIsExplicitAndCategoryScoped() {
        let store = NativeCleanupStore()
        let appSupport = CleanableFileEntry(
            url: URL(fileURLWithPath: "/tmp/widmut-app-support"), name: "App data",
            sizeBytes: 2_000, modifiedAt: Date(), isDirectory: true
        )
        let cache = CleanableFileEntry(
            url: URL(fileURLWithPath: "/tmp/widmut-cache"), name: "Cache",
            sizeBytes: 1_000, modifiedAt: Date(), isDirectory: true
        )
        store.categories = [
            NativeCleanupCategory(kind: .appSupport, items: [appSupport]),
            NativeCleanupCategory(kind: .userCaches, items: [cache]),
        ]

        #expect(store.selectedURLs.isEmpty)
        #expect(store.selectedCount(in: .appSupport) == 0)
        store.selectCategory(.appSupport, select: true)
        #expect(store.selectedURLs == [appSupport.url])
        #expect(store.selectedCount(in: .appSupport) == 1)
        #expect(store.selectedCategoryCount == 1)

        store.toggle(cache.url)
        #expect(store.selectedCategoryCount == 2)
        #expect(store.selectedBytes == 3_000)

        store.cleaning = true
        store.toggle(cache.url)
        store.selectCategory(.appSupport, select: false)
        store.clearSelection()
        #expect(store.selectedURLs == [appSupport.url, cache.url])
        store.cleaning = false

        store.selectCategory(.appSupport, select: false)
        #expect(store.selectedURLs == [cache.url])
        store.clearSelection()
        #expect(store.selectedURLs.isEmpty)
    }

    @Test @MainActor func cleanupKeepsPartialMeasurementsExplicitAndSelectable() {
        let partial = CleanableFileEntry(
            url: URL(fileURLWithPath: "/tmp/widmut-partial-folder"), name: "Partly readable",
            sizeBytes: 2_000, modifiedAt: Date(), isDirectory: true, isPartialMeasurement: true
        )
        let store = NativeCleanupStore()
        store.categories = [NativeCleanupCategory(kind: .developer, items: [partial])]

        #expect(store.hasPartialMeasurements)
        #expect(store.totalFoundBytes == 2_000)
        store.toggle(partial.url)
        #expect(store.selectedHasPartialMeasurements)
        #expect(store.selectedBytes == 2_000)
    }

    @Test @MainActor func appInventoryDeduplicatesSamePathButKeepsDistinctCopies() {
        func app(_ path: String, _ size: String?) -> InstalledApp {
            .init(name: "Editor", bundle_id: "example.app", source: nil,
                  uninstall_name: "Editor", path: path, size: size)
        }
        let result = AppCatalog.deduplicated([
            app("/Applications/Editor.app", "1GB"),
            app("/Applications/Editor.app/", "1.1GB"),
            app("/Users/test/Applications/Editor.app", "900MB"),
        ])

        #expect(result.count == 2)
        #expect(result.first(where: { $0.path.hasPrefix("/Applications/") })?.bytes == 1_100_000_000)
    }

    @Test func featureAccentsAreDistinctLightTints() {
        // The owner asked for distinguishable light colours, not one gold accent.
        #expect(Glow.blue.color != Glow.magenta.color)
        #expect(Glow.sage.color != Glow.violet.color)
        #expect(Page.cleanup.glow == .magenta)
        #expect(Page.models.glow == .violet)
        #expect(Page.overview.glow == .blue)
        #expect(Set(Page.allCases.map(\.glow)).count >= 5)
    }

    @Test func processIdentityFingerprintRevalidatesTheCurrentPID() {
        let identity = ProcessIdentity.capture(pid: getpid())
        #expect(identity != nil)
        #expect(identity?.isCurrent == true)
        #expect(ProcessIdentity.capture(pid: getpid(), expectedName: "not-this-process") == nil)
    }

    @Test func processIdentityProtectsAppleSystemBinaryLocations() {
        #expect(ProcessIdentity.isAppleSystemExecutable(at: "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter"))
        #expect(ProcessIdentity.isAppleSystemExecutable(at: "/usr/libexec/rapportd"))
        #expect(ProcessIdentity.isAppleSystemExecutable(at: "/sbin/launchd"))
        #expect(!ProcessIdentity.isAppleSystemExecutable(at: "/Applications/DeveloperTool.app/Contents/MacOS/DeveloperTool"))
        #expect(!ProcessIdentity.isAppleSystemExecutable(at: nil))
    }

    @Test func developerHubRecognizesSystemOwnedListeners() {
        let controlCenter = ListeningPort(
            pid: 552, processName: "ControlCenter", port: 5000, address: "*:5000",
            commandPath: "", processIdentity: nil
        )
        let rapportd = ListeningPort(
            pid: 492, processName: "rapportd", port: 64049, address: "*:64049",
            commandPath: "", processIdentity: nil
        )
        let userService = ListeningPort(
            pid: 999, processName: "node", port: 3000, address: "127.0.0.1:3000",
            commandPath: "", processIdentity: nil
        )

        #expect(controlCenter.isSystemOwned)
        #expect(rapportd.isSystemOwned)
        #expect(!userService.isSystemOwned)
    }

    @Test func developerHubCoalescesIPv4AndIPv6SocketsIntoOneProcessAction() {
        let sockets = [
            ListeningPort(pid: 47_740, processName: "postgres", port: 5432, address: "127.0.0.1",
                          commandPath: "/opt/homebrew/bin/postgres", processIdentity: nil),
            ListeningPort(pid: 47_740, processName: "postgres", port: 5432, address: "[::1]",
                          commandPath: "/opt/homebrew/bin/postgres", processIdentity: nil),
            ListeningPort(pid: 47_756, processName: "redis-server", port: 6379, address: "127.0.0.1",
                          commandPath: "/opt/homebrew/bin/redis-server", processIdentity: nil),
        ]

        let grouped = ListeningPortInventory.coalescingSockets(sockets)
        #expect(grouped.count == 2)
        #expect(grouped.first(where: { $0.port == 5432 })?.addresses == ["127.0.0.1", "[::1]"])
        #expect(grouped.first(where: { $0.port == 5432 })?.id == "47740:5432")
    }

    @Test func duplicateAPFSProbeReadsInodeAndSize() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-dup-\(UUID().uuidString).txt")
        let data = Data("hello widmut apfs".utf8)
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let probe = DuplicateAPFS.probe(tmp)
        #expect(probe != nil)
        #expect(probe?.size == Int64(data.count))
        #expect((probe?.inode ?? 0) > 0)
    }

    @Test func duplicateAPFSConsolidatePreservesBothFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-cow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        let payload = Data(repeating: 0xAB, count: 8192)
        try payload.write(to: a)
        try payload.write(to: b)

        try DuplicateAPFS.consolidateWithClone(keeper: a, target: b)
        let readB = try Data(contentsOf: b)
        #expect(readB == payload)
    }

    @Test func dnsPresetsHaveExpectedServers() {
        #expect(DNSPreset.cloudflare.servers == ["1.1.1.1", "1.0.0.1"])
        #expect(DNSPreset.dhcp.servers == ["empty"])
    }
}
