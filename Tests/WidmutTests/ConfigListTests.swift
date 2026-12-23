import Foundation
import Testing
@testable import Widmut

@MainActor
struct ConfigListTests {
    @Test func protectedPathsRoundTripAndPreserveComments() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(".config/mole/whitelist")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# Keep this note\n~/Library/Developer\n".write(to: url, atomically: true, encoding: .utf8)

        let list = ConfigList(url: url)
        #expect(try list.read() == ["~/Library/Developer"])
        try list.write(["~/Library/Developer", "~/Projects"])

        #expect(try String(contentsOf: url, encoding: .utf8) == "# Keep this note\n\n~/Library/Developer\n~/Projects\n")
        #expect(try list.read() == ["~/Library/Developer", "~/Projects"])
    }

    @Test func missingProtectedPathFileReadsAsEmpty() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("widmut-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try ConfigList(url: folder.appendingPathComponent("whitelist")).read().isEmpty)
    }
}
