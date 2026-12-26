import Foundation
import Testing
@testable import Widmut

@Suite("Command Center Modules")
struct NewModulesTests {
    @Test func allPagesBelongToExactlyOneSection() {
        let grouped = PageSection.allCases.flatMap(\.pages)
        #expect(Set(grouped) == Set(Page.allCases))
        #expect(grouped.count == Page.allCases.count)
        #expect(Page.allCases.allSatisfy { PageSection.section(for: $0).pages.contains($0) })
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

    @Test func featureAccentsShareOneBrandColor() {
        #expect(Glow.allCases.allSatisfy { $0.color == Theme.accent })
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
