import AppKit
import CryptoKit
import Foundation

// Ported from RemoveMacAI (MIT, github.com/omlahore/RemoveMacAI), built on
// pared (MIT, github.com/4evy/pared). Widmut previously only purged models;
// macOS then downloaded them again. The missing half is the configuration
// profile below: it turns the features off and points each removed model
// set's downloads at a refused Apple CDN path, so a download fails at once
// instead of refilling the disk. Removing the profile undoes all of it.

/// One Apple Intelligence feature a person can keep or turn off.
struct AIFeature: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let restrictions: [String]
    let preferences: [(domain: String, key: String, off: Bool)]
    let modelSets: [String]
    let since: (major: Int, minor: Int)

    static func == (a: AIFeature, b: AIFeature) -> Bool { a.id == b.id }

    var supported: Bool {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return (os.majorVersion, os.minorVersion) >= (since.major, since.minor)
    }
}

enum AppleAICatalog {
    static let foundation = "com.apple.modelcatalog"
    static let visual = "com.apple.MobileAsset.UAF.FM.Visual"
    static let codeLM = "com.apple.MobileAsset.UAF.FM.CodeLM"
    static let overrides = "com.apple.MobileAsset.UAF.FM.Overrides"
    static let magicCleanup = "com.apple.MobileAsset.UAF.Photos.MagicCleanup"
    static let spatial = "com.apple.MobileAsset.UAF.Photos.SpatialPhotosRelive"

    /// Model set name -> asset type used by the download-block key.
    static let assetTypes: [String: String] = [
        foundation: "com.apple.MobileAsset.UAF.FM.GenerativeModels",
        visual: visual,
        codeLM: codeLM,
        overrides: overrides,
        magicCleanup: magicCleanup,
        spatial: spatial,
    ]

    static let features: [AIFeature] = [
        .init(id: "siri", title: "Siri and Siri AI", restrictions: ["allowAssistant"],
              preferences: [("com.apple.assistant.support", "Assistant Enabled", false),
                            ("com.apple.Siri", "StatusMenuVisible", false),
                            ("com.apple.Siri", "VoiceTriggerUserEnabled", false)],
              modelSets: [foundation], since: (15, 1)),
        .init(id: "chatgpt", title: "ChatGPT and other AI extensions",
              restrictions: ["allowExternalIntelligenceIntegrations", "allowExternalIntelligenceIntegrationsSignIn"],
              preferences: [], modelSets: [], since: (15, 2)),
        .init(id: "writing-tools", title: "Writing Tools", restrictions: ["allowWritingTools"],
              preferences: [], modelSets: [foundation], since: (15, 1)),
        .init(id: "genmoji", title: "Genmoji", restrictions: ["allowGenmoji"],
              preferences: [], modelSets: [foundation, visual], since: (15, 1)),
        .init(id: "image-playground", title: "Image Playground", restrictions: ["allowImagePlayground"],
              preferences: [], modelSets: [foundation, visual], since: (15, 1)),
        .init(id: "mail", title: "Mail summaries and smart replies",
              restrictions: ["allowMailSummary", "allowMailSmartReplies"],
              preferences: [("group.com.apple.mail", "DisableAutomaticMessageSummarization", true),
                            ("group.com.apple.mail", "PersonalizedSmartReplies", false)],
              modelSets: [foundation], since: (15, 1)),
        .init(id: "notification-summaries", title: "Notification summaries", restrictions: [],
              preferences: [("group.com.apple.usernoted", "summarize_previews", false)],
              modelSets: [foundation], since: (15, 1)),
        .init(id: "messages-summaries", title: "Messages summaries", restrictions: [],
              preferences: [("com.apple.MobileSMS", "messageSummarizationEnabled", false)],
              modelSets: [foundation], since: (15, 1)),
        .init(id: "safari-summaries", title: "Safari summaries", restrictions: ["allowSafariSummary"],
              preferences: [], modelSets: [foundation], since: (15, 4)),
        .init(id: "notes-summaries", title: "Notes transcription summaries",
              restrictions: ["allowNotesTranscriptionSummary"],
              preferences: [], modelSets: [foundation], since: (15, 3)),
        .init(id: "inline-predictions", title: "Inline text predictions", restrictions: [],
              preferences: [(".GlobalPreferences", "NSAutomaticInlinePredictionEnabled", false)],
              modelSets: [], since: (15, 1)),
        .init(id: "spatial-photos", title: "Spatial Photos", restrictions: [],
              preferences: [("com.apple.spatialphotosrelive", "LocallyDisabled", true)],
              modelSets: [spatial], since: (26, 0)),
        .init(id: "photos-clean-up", title: "Photos Clean Up", restrictions: [],
              preferences: [], modelSets: [magicCleanup], since: (15, 1)),
        .init(id: "xcode-completion", title: "Xcode predictive code completion", restrictions: [],
              preferences: [], modelSets: [codeLM], since: (15, 1)),
    ]

    static var availableFeatures: [AIFeature] { features.filter(\.supported) }

    /// Sets to purge/block: every set whose features are all turned off.
    /// A set a kept feature still needs stays untouched. The Overrides set
    /// rides with the foundation models, so it goes when they go.
    static func setsToRemove(keeping kept: Set<String>) -> [String] {
        let used = Set(availableFeatures.flatMap(\.modelSets))
        var sets = used.filter { set in
            let users = availableFeatures.filter { $0.modelSets.contains(set) }
            return !users.isEmpty && users.allSatisfy { !kept.contains($0.id) }
        }
        if sets.contains(foundation) { sets.insert(overrides) }
        return sets.sorted()
    }
}

/// The Widmut configuration profile: features off + model-download block.
enum AppleAIProfile {
    static let identifier = "io.widmut.mac.appleai"
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads/Widmut-AppleAI.mobileconfig")
    static let profilesSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Profiles-Settings.extension")!

    // On Apple's own CDN so the server refuses at once; a closed local port
    // makes Software Update retry for hours (RemoveMacAI issue #109).
    static let blockedURL = "https://updates.cdn-apple.com/widmut-blocked/"
    private static let retriedPrefix = "https://127.0.0.1:9/"
    private static let downloadDomain = "com.apple.MobileAsset"

    static func downloadKey(forSet set: String) -> String? {
        AppleAICatalog.assetTypes[set].map { "DownloadServerBaseURLOverride-" + $0 }
    }

    struct Installed: Equatable {
        var on = false
        var kept: Set<String> = []
        /// Made with the old closed-port block that Software Update retries.
        var retries = false
    }

    static func installed() -> Installed {
        let domain = identifier as CFString
        CFPreferencesAppSynchronize(domain)
        guard CFPreferencesAppValueIsForced("installed" as CFString, domain) else { return Installed() }
        let keptRaw = CFPreferencesCopyAppValue("kept" as CFString, domain) as? String ?? ""
        let kept = Set(keptRaw.split(separator: ",").map(String.init))
        CFPreferencesAppSynchronize(downloadDomain as CFString)
        let retries = AppleIntelligence.modelSets.contains { set in
            guard let key = downloadKey(forSet: set) else { return false }
            let value = CFPreferencesCopyAppValue(key as CFString, downloadDomain as CFString) as? String
            return value?.hasPrefix(retriedPrefix) == true
        }
        return Installed(on: true, kept: kept, retries: retries)
    }

    static func data(keeping kept: Set<String>) throws -> Data {
        var restrictions = payload(type: "com.apple.applicationaccess", suffix: "restrictions", name: "Restrictions")
        var forced: [String: [String: Any]] = [:]
        for feature in AppleAICatalog.availableFeatures where !kept.contains(feature.id) {
            for key in feature.restrictions { restrictions[key] = false }
            for pref in feature.preferences { forced[pref.domain, default: [:]][pref.key] = pref.off }
        }
        for set in AppleAICatalog.setsToRemove(keeping: kept) {
            guard let key = downloadKey(forSet: set) else { continue }
            forced[downloadDomain, default: [:]][key] = blockedURL
        }
        forced[identifier] = [
            "installed": true,
            "kept": kept.sorted().joined(separator: ","),
            "features": AppleAICatalog.availableFeatures.map(\.id).sorted().joined(separator: ","),
        ]
        let preferences = forced.keys.sorted().map { domain -> [String: Any] in
            var p = payload(type: "com.apple.ManagedClient.preferences",
                            suffix: "preferences." + domain, name: "Forced settings: \(domain)")
            p["PayloadContent"] = [domain: ["Forced": [["mcx_preference_settings": forced[domain]!]]]]
            return p
        }
        var profile: [String: Any] = [
            "PayloadType": "Configuration",
            "PayloadVersion": 1,
            "PayloadIdentifier": identifier,
            "PayloadUUID": uuid(identifier),
            "PayloadDisplayName": "Widmut — Apple Intelligence Off",
            "PayloadDescription": "Turns off Apple Intelligence (except features you kept) and stops removed models downloading again. Remove this profile in System Settings to undo.",
            "PayloadOrganization": "Widmut",
            "PayloadScope": "System",
            "PayloadRemovalDisallowed": false,
        ]
        let hasRestrictions = restrictions.keys.contains { $0.hasPrefix("allow") }
        profile["PayloadContent"] = (hasRestrictions ? [restrictions] : []) + preferences
        return try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
    }

    /// Writes the profile and opens it so System Settings asks for approval.
    static func present(keeping kept: Set<String>) throws {
        try data(keeping: kept).write(to: file, options: .atomic)
        NSWorkspace.shared.open(file)
    }

    private static func payload(type: String, suffix: String, name: String) -> [String: Any] {
        let id = identifier + "." + suffix
        return ["PayloadType": type, "PayloadVersion": 1, "PayloadIdentifier": id,
                "PayloadUUID": uuid(id), "PayloadDisplayName": name]
    }

    /// Stable UUIDv5-style per payload so reinstalling replaces the old one.
    static func uuid(_ name: String) -> String {
        var bytes = Array(Insecure.SHA1.hash(data: Data(name.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString
    }
}
