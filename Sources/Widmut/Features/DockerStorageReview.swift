import SwiftUI

enum DockerStorageObjectKind: String, CaseIterable, Identifiable, Sendable {
    case images, containers, volumes, buildCache

    var id: String { rawValue }
    var title: String {
        switch self {
        case .images: "Images"
        case .containers: "Containers"
        case .volumes: "Volumes"
        case .buildCache: "Build cache"
        }
    }
    var symbol: String {
        switch self {
        case .images: "shippingbox"
        case .containers: "cube.transparent"
        case .volumes: "externaldrive"
        case .buildCache: "hammer"
        }
    }
}

struct DockerStorageObject: Hashable, Identifiable, Sendable {
    let kind: DockerStorageObjectKind
    let identifier: String
    let title: String
    let detail: String
    let sizeBytes: Int64?
    let sharedBytes: Int64?
    let dependencyCount: Int64?
    let references: [String]
    var id: String { "\(kind.rawValue):\(identifier)" }
    var canRemoveAsUnusedImage: Bool {
        DockerImageRemovalPolicy.isEligible(identifier: identifier, kind: kind,
                                             dependencyCount: dependencyCount, references: references)
    }
}

struct DockerImageRemovalConfirmation: Identifiable {
    let id = UUID()
    let image: DockerStorageObject

    var message: String {
        let references = image.references.isEmpty ? "no image tags or digests" : image.references.joined(separator: ", ")
        let estimated = image.sizeBytes?.bytesText ?? "an unknown amount"
        return "Docker reports no container references for \(image.title) (image ID …\(image.identifier.suffix(12)); \(references)). Widmut will check again immediately and ask Docker to remove only this image, with force and parent pruning disabled. Docker may keep shared layers, so the \(estimated) size isn’t a promise of space freed. You may need to pull or build this image again."
    }

    func confirm(using action: (DockerStorageObject) -> Void) { action(image) }
}

enum DockerImageRemovalPolicy {
    static func isEligible(identifier: String, kind: DockerStorageObjectKind,
                           dependencyCount: Int64?, references: [String]) -> Bool {
        kind == .images && dependencyCount == 0 && isSafeReferenceSet(references)
            && DockerStorageCommand.isSafeImageID(identifier)
    }

    static func isSafeReferenceSet(_ references: [String]) -> Bool {
        let tags = references.filter { !$0.contains("@") }
        let digests = references.filter { $0.contains("@") }
        guard tags.count <= 1, digests.count <= 1 else { return false }
        if let digest = digests.first,
           digest.range(of: #"^.+@sha256:[A-Fa-f0-9]{64}$"#, options: .regularExpression) == nil { return false }
        if let tag = tags.first, let digest = digests.first {
            return repository(forTag: tag) == repository(forDigest: digest)
        }
        return true
    }

    private static func repository(forTag tag: String) -> String? {
        guard let separator = tag.lastIndex(of: ":"), !tag.contains("@") else { return nil }
        return String(tag[..<separator])
    }

    private static func repository(forDigest digest: String) -> String? {
        guard let separator = digest.firstIndex(of: "@") else { return nil }
        return String(digest[..<separator])
    }

    static func stillMatches(reviewed: DockerStorageObject, current: DockerStorageObject) -> Bool {
        reviewed.canRemoveAsUnusedImage && current.canRemoveAsUnusedImage
            && reviewed.identifier == current.identifier
            && reviewed.references.sorted() == current.references.sorted()
    }
}

enum DockerStorageDetailParser {
    static func parse(_ data: Data) -> [DockerStorageObject]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let hasKnownCategory = ["ImageUsage", "ContainerUsage", "VolumeUsage", "BuildCacheUsage",
                                "Images", "Containers", "Volumes", "BuildCache"].contains { root[$0] != nil }
        guard hasKnownCategory else { return nil }

        let rows = [
            images(items(in: root, usageKey: "ImageUsage", legacyKey: "Images")),
            containers(items(in: root, usageKey: "ContainerUsage", legacyKey: "Containers")),
            volumes(items(in: root, usageKey: "VolumeUsage", legacyKey: "Volumes")),
            buildCache(items(in: root, usageKey: "BuildCacheUsage", legacyKey: "BuildCache")),
        ]
        return rows.flatMap { $0 }.sorted { ($0.sizeBytes ?? -1) > ($1.sizeBytes ?? -1) }
    }

    private static func items(in root: [String: Any], usageKey: String, legacyKey: String) -> [[String: Any]] {
        if let usage = root[usageKey] as? [String: Any] { return usage["Items"] as? [[String: Any]] ?? [] }
        return root[legacyKey] as? [[String: Any]] ?? []
    }

    private static func images(_ rows: [[String: Any]]) -> [DockerStorageObject] {
        rows.compactMap { row in
            let tags = strings(row["RepoTags"]).filter { $0 != "<none>:<none>" }
            let digests = strings(row["RepoDigests"])
            let references = Array(Set(tags + digests)).sorted()
            let rawID = string(row["ID"] ?? row["Id"] ?? row["id"])
            guard !references.isEmpty || rawID != nil else { return nil }
            let identifier = rawID ?? references[0]
            let title = tags.first ?? digests.first ?? shortID(identifier)
            let attached = integer(row["Containers"])
            let dependencyDetail = attached.map { count in
                count == 0 ? "No container references · may still be needed later · \(shortID(identifier))" : "Referenced by \(count) container\(count == 1 ? "" : "s") · \(shortID(identifier))"
            } ?? "Container references unavailable · \(shortID(identifier))"
            let aliasNote = DockerImageRemovalPolicy.isSafeReferenceSet(references)
                ? nil : "Multiple or mismatched tags/digests · review only"
            let detail = [dependencyDetail, aliasNote].compactMap { $0 }.joined(separator: " · ")
            return DockerStorageObject(kind: .images, identifier: identifier, title: title, detail: detail,
                                       sizeBytes: integer(row["UniqueSize"]) ?? integer(row["Size"]),
                                       sharedBytes: integer(row["SharedSize"]), dependencyCount: attached,
                                       references: references)
        }
    }

    private static func containers(_ rows: [[String: Any]]) -> [DockerStorageObject] {
        rows.compactMap { row in
            guard let identifier = string(row["Id"] ?? row["ID"] ?? row["id"]) else { return nil }
            let name = strings(row["Names"]).first?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let title = name.flatMap { $0.isEmpty ? nil : $0 } ?? shortID(identifier)
            let state = string(row["State"] ?? row["Status"]) ?? "State unavailable"
            let image = string(row["Image"])
            let normalizedState = state.lowercased()
            let retention = normalizedState.contains("running") ? nil : "Writable container data is retained"
            let detail = [state, image, retention].compactMap { $0 }.joined(separator: " · ")
            return DockerStorageObject(kind: .containers, identifier: identifier, title: title, detail: detail,
                                       sizeBytes: integer(row["SizeRw"]) ?? integer(row["SizeRootFs"]), sharedBytes: nil,
                                       dependencyCount: nil, references: [])
        }
    }

    private static func volumes(_ rows: [[String: Any]]) -> [DockerStorageObject] {
        rows.compactMap { row in
            guard let identifier = string(row["Name"] ?? row["name"]) else { return nil }
            let usage = row["UsageData"] as? [String: Any] ?? [:]
            let referenceCount = integer(usage["RefCount"] ?? row["RefCount"])
            let driver = string(row["Driver"])
            let attachment = referenceCount.map { count in
                count == 0 ? "Not attached now · may still contain data" : "Attached to \(count) container\(count == 1 ? "" : "s")"
            } ?? "Attachment status unavailable"
            let detail = [attachment, driver].compactMap { $0 }.joined(separator: " · ")
            return DockerStorageObject(kind: .volumes, identifier: identifier, title: identifier, detail: detail,
                                       sizeBytes: integer(usage["Size"]), sharedBytes: nil,
                                       dependencyCount: referenceCount, references: [])
        }
    }

    private static func buildCache(_ rows: [[String: Any]]) -> [DockerStorageObject] {
        rows.compactMap { row in
            guard let identifier = string(row["ID"] ?? row["Id"] ?? row["id"]) else { return nil }
            let description = string(row["Description"]) ?? string(row["Type"]) ?? "Build cache record"
            let inUse = boolean(row["InUse"])
            let shared = boolean(row["Shared"])
            var details: [String] = []
            if let inUse { details.append(inUse ? "In use" : "Unused cache record") }
            if shared == true { details.append("Shared cache") }
            if let lastUsed = string(row["LastUsedAt"]), !lastUsed.isEmpty { details.append("Last used \(lastUsed)") }
            return DockerStorageObject(kind: .buildCache, identifier: identifier, title: description,
                                       detail: details.isEmpty ? shortID(identifier) : details.joined(separator: " · "),
                                       sizeBytes: integer(row["Size"]), sharedBytes: nil,
                                       dependencyCount: nil, references: [])
        }
    }

    private static func string(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) }
        return nil
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return ["true", "1"].contains(text.lowercased()) }
        return nil
    }

    private static func shortID(_ value: String) -> String {
        String(value.suffix(12))
    }
}

struct DockerStorageReviewSheet: View {
    @ObservedObject var store: DeveloperStorageStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var confirm: DockerImageRemovalConfirmation?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox.and.arrow.backward").foregroundStyle(Glow.lime.color)
                    .font(.system(size: 18, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Docker storage review").font(.system(size: 17, weight: .semibold))
                    Text("Individual objects from the active local engine").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                }
                Spacer()
                Button("Refresh") { store.scanDockerDetails() }.buttonStyle(.pillSecondary)
                    .disabled(store.dockerDetailsLoading || store.dockerRemovingImageID != nil)
                Button("Done") { dismiss() }.buttonStyle(.pillSecondary)
            }
            Text("Read-only review. Shared image layers can make the space freed differ from the listed size. Volumes may contain data, so Widmut leaves them untouched.")
                .font(.system(size: 11)).foregroundStyle(Theme.tertiaryText).fixedSize(horizontal: false, vertical: true)
            if let message = store.dockerImageRemovalMessage {
                Label(message, systemImage: store.dockerImageRemovalFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11)).foregroundStyle(store.dockerImageRemovalFailed ? Theme.danger : Glow.lime.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if store.dockerDetailsLoading {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Asking Docker for per-item storage…").font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = store.dockerDetailsError {
                    VStack(spacing: 10) {
                        Image(systemName: "shippingbox").font(.system(size: 24)).foregroundStyle(Theme.tertiaryText)
                        Text("Couldn’t load Docker details").font(.system(size: 14, weight: .semibold))
                        Text(error).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                            .multilineTextAlignment(.center).frame(maxWidth: 420)
                        Button("Try again") { store.scanDockerDetails() }.buttonStyle(.pillSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.dockerDetails.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.circle").font(.system(size: 24)).foregroundStyle(Glow.lime.color)
                        Text("No Docker objects to review").font(.system(size: 14, weight: .semibold))
                        Text("This engine returned an empty storage report.").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(DockerStorageObjectKind.allCases) { kind in
                                let items = store.dockerDetails.filter { $0.kind == kind }
                                if !items.isEmpty { section(kind, items: items) }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(22)
        .frame(width: 700, height: 560)
        .background(Theme.background)
        // Capture the presented confirmation value. The generic confirmation modifier reads
        // through its binding when the button is pressed, so a refreshed list must not retarget
        // a destructive action to a different image while an alert is visible.
        .alert(item: $confirm) { presented in
            Alert(title: Text("Remove this unused image?"), message: Text(presented.message),
                  primaryButton: .destructive(Text("Remove image")) {
                      Haptics.confirmation()
                      presented.confirm { store.removeUnusedImage($0) }
                  },
                  secondaryButton: .cancel(Text("Cancel")))
        }
        .onAppear {
            if !store.dockerDetailsLoaded { store.scanDockerDetails() }
        }
    }

    private func section(_ kind: DockerStorageObjectKind, items: [DockerStorageObject]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: kind.symbol).foregroundStyle(Glow.lime.color)
                Text(kind.title).font(.system(size: 12, weight: .semibold))
                Text("\(items.count)").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.tertiaryText)
            }
            .padding(.bottom, 2)
            ForEach(items) { item in row(item) }
        }
    }

    private func row(_ item: DockerStorageObject) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.hairline).frame(width: 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.system(size: 11.5, weight: .medium)).lineLimit(2)
                    Text(item.detail).font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText).lineLimit(2)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(item.sizeBytes.map(\.bytesText) ?? "Size unavailable")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced)).monospacedDigit()
                    if let shared = item.sharedBytes, shared > 0 {
                        Text("\(shared.bytesText) shared").font(.system(size: 9.5)).foregroundStyle(Theme.tertiaryText).monospacedDigit()
                    }
                }
            }
            if item.canRemoveAsUnusedImage {
                HStack {
                    Spacer()
                    if store.dockerRemovingImageID == item.identifier {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Rechecking before removal…").font(.system(size: 10.5)).foregroundStyle(Theme.secondaryText)
                        }
                    } else {
                        Button("Remove unused image") { askToRemove(item) }.buttonStyle(.pillSecondary)
                            .font(.system(size: 10.5, weight: .medium))
                            .disabled(store.dockerRemovingImageID != nil)
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func askToRemove(_ item: DockerStorageObject) {
        confirm = DockerImageRemovalConfirmation(image: item)
    }
}
