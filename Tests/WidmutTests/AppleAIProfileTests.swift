import Foundation
import Testing
@testable import Widmut

@Suite("Apple AI profile (RemoveMacAI flow)")
struct AppleAIProfileTests {
    @Test func keepingNothingRemovesEveryModelSet() {
        let sets = AppleAICatalog.setsToRemove(keeping: [])
        #expect(sets.contains(AppleAICatalog.foundation))
        #expect(sets.contains(AppleAICatalog.visual))
        #expect(sets.contains(AppleAICatalog.codeLM))
        #expect(sets.contains(AppleAICatalog.magicCleanup))
        #expect(sets.contains(AppleAICatalog.overrides))
    }

    @Test func keepingSiriKeepsFoundationModels() {
        let sets = AppleAICatalog.setsToRemove(keeping: ["siri"])
        #expect(!sets.contains(AppleAICatalog.foundation))
        #expect(!sets.contains(AppleAICatalog.overrides))
        // Genmoji/Image Playground are still off, so Visual can go.
        #expect(sets.contains(AppleAICatalog.visual))
    }

    @Test func profileBlocksDownloadsAndTurnsFeaturesOff() throws {
        let data = try AppleAIProfile.data(keeping: [])
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(plist?["PayloadIdentifier"] as? String == AppleAIProfile.identifier)
        let payloads = plist?["PayloadContent"] as? [[String: Any]] ?? []
        let restrictions = payloads.first { $0["PayloadType"] as? String == "com.apple.applicationaccess" }
        #expect(restrictions?["allowAssistant"] as? Bool == false)
        #expect(restrictions?["allowWritingTools"] as? Bool == false)
        #expect(restrictions?["allowGenmoji"] as? Bool == false)
        let forcedText = String(decoding: data, as: UTF8.self)
        #expect(forcedText.contains("DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.FM.GenerativeModels"))
        #expect(forcedText.contains(AppleAIProfile.blockedURL))
        #expect(!forcedText.contains("127.0.0.1:9"))
    }

    @Test func profileKeepsKeptFeaturesUnrestricted() throws {
        let data = try AppleAIProfile.data(keeping: ["siri", "writing-tools"])
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let payloads = plist?["PayloadContent"] as? [[String: Any]] ?? []
        let restrictions = payloads.first { $0["PayloadType"] as? String == "com.apple.applicationaccess" }
        #expect(restrictions?["allowAssistant"] == nil)
        #expect(restrictions?["allowWritingTools"] == nil)
        // Foundation is kept for Siri, so its download is not blocked.
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.FM.GenerativeModels"))
    }

    @Test func profileUUIDsAreStable() {
        #expect(AppleAIProfile.uuid("io.widmut.mac.appleai") == AppleAIProfile.uuid("io.widmut.mac.appleai"))
        #expect(AppleAIProfile.uuid("a") != AppleAIProfile.uuid("b"))
        #expect(UUID(uuidString: AppleAIProfile.uuid("x")) != nil)
    }

    @Test func diskMetricsAreInternallyConsistent() {
        let m = AccurateDiskMetrics.current()
        #expect(m.isAvailable)
        #expect(m.totalBytes > 0)
        #expect(m.physicalFreeBytes <= m.availableInclPurgeableBytes)
        #expect(m.purgeableBytes == max(0, m.availableInclPurgeableBytes - m.physicalFreeBytes))
        #expect(m.usedBytes == max(0, m.totalBytes - m.availableInclPurgeableBytes))
        // Live disk: two reads moments apart can differ by kilobytes.
        #expect(abs((DiskCapacity.available() ?? 0) - m.physicalFreeBytes) < 50_000_000)
    }

    @Test @MainActor func stopAllOnlyTargetsVerifiedNonSystemPorts() {
        let store = DevHubStore()
        let system = ListeningPort(pid: 80, processName: "launchd", port: 53, address: "*",
                                 commandPath: "", processIdentity: nil)
        let unverified = ListeningPort(pid: 42_001, processName: "node", port: 3000, address: "127.0.0.1",
                                       commandPath: "", processIdentity: nil)
        store.ports = [system, unverified]
        #expect(system.isSystemOwned)
        #expect(store.stoppablePorts.isEmpty)
    }
}
