import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum AIProvider: String, CaseIterable, Identifiable, Sendable {
    case ollama
    case lmStudio

    var id: String { rawValue }
    var title: String { self == .ollama ? "Ollama" : "LM Studio" }
    var icon: String { self == .ollama ? "shippingbox" : "square.stack.3d.up" }
    var baseURL: URL { URL(string: self == .ollama ? "http://127.0.0.1:11434" : "http://127.0.0.1:1234")! }
}

struct ManagedAIModel: Identifiable, Equatable, Sendable {
    let provider: AIProvider
    let key: String
    let name: String
    let publisher: String
    let size: Int64?
    let loadedInstances: [String]
    let loadedStateKnown: Bool
    let variants: [String]
    var canMoveToTrash: Bool

    var id: String { "\(provider.rawValue):\(key)" }
    var isLoaded: Bool { !loadedInstances.isEmpty }
    var canRemove: Bool { loadedStateKnown && (provider == .ollama || canMoveToTrash) }
}

enum LMStudioModelPath {
    /// LM Studio documents models as `models/<publisher>/<model>/...`. Widmut only offers a
    /// move-to-Trash action when that exact, non-symlink directory can be resolved under the
    /// selected models folder. It never guesses from a display name.
    static func folder(root: URL, publisher: String, key: String) -> URL? {
        guard !publisher.isEmpty, !key.isEmpty else { return nil }
        let relative = key.hasPrefix(publisher + "/") ? key : publisher + "/" + key
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":" ) }) else { return nil }

        let base = root.standardizedFileURL
        let target = components.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }.standardizedFileURL
        guard let rootValues = try? base.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              rootValues.isDirectory == true, rootValues.isSymbolicLink != true,
              target.path.hasPrefix(base.path.hasSuffix("/") ? base.path : base.path + "/"),
              FileManager.default.fileExists(atPath: target.path) else { return nil }

        var current = base
        for component in components {
            current.appendPathComponent(component, isDirectory: true)
            guard let values = try? current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
        }
        return target
    }
}

private struct OllamaInventory: Decodable {
    struct Model: Decodable {
        let name: String
        let model: String?
        let size: Int64?
    }
    let models: [Model]
}

private struct OllamaRunning: Decodable {
    struct Model: Decodable {
        let name: String?
        let model: String?
    }
    let models: [Model]
}

private struct LMStudioInventory: Decodable {
    struct Model: Decodable {
        struct Instance: Decodable { let id: String }
        let key: String
        let display_name: String?
        let publisher: String?
        let size_bytes: Int64?
        let loaded_instances: [Instance]?
        let variants: [String]?
    }
    let models: [Model]
}

@MainActor
final class LocalAIStore: ObservableObject {
    @Published private(set) var models: [ManagedAIModel] = []
    @Published private(set) var ollamaOnline = false
    @Published private(set) var lmStudioOnline = false
    @Published private(set) var ollamaNote = "Not checked yet"
    @Published private(set) var lmStudioNote = "Not checked yet"
    @Published private(set) var scanning = false
    @Published private(set) var busyIDs = Set<String>()
    @Published var message: String?
    @Published private(set) var lastChecked: Date?

    private static let timeout: TimeInterval = 2.5
    private let defaults = UserDefaults.standard
    private let modelsFolderKey = "ai.lmstudio.modelsFolder"

    var lmStudioModelsFolder: URL {
        if let saved = defaults.string(forKey: modelsFolderKey), !saved.isEmpty {
            return URL(fileURLWithPath: saved, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/models", isDirectory: true)
    }

    func refreshIfStale(force: Bool = false) async {
        // Actions that depend on loaded state must wait for the in-flight inventory rather than
        // silently continuing with the previous snapshot.
        while scanning {
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return }
        }
        if !force, let lastChecked, Date().timeIntervalSince(lastChecked) < 60 { return }
        scanning = true
        message = nil
        defer { scanning = false }

        async let ollamaResult = Self.readOllama()
        async let lmResult = Self.readLMStudio()
        let (ollama, lmStudio) = await (ollamaResult, lmResult)

        ollamaOnline = ollama.online
        ollamaNote = ollama.note
        lmStudioOnline = lmStudio.online
        lmStudioNote = lmStudio.note
        models = ollama.models + lmStudio.models.map { model in
            var copy = model
            copy.canMoveToTrash = LMStudioModelPath.folder(root: lmStudioModelsFolder,
                                                            publisher: model.publisher,
                                                            key: model.key) != nil
            return copy
        }
        lastChecked = Date()
    }

    func setLMStudioModelsFolder(_ url: URL) {
        defaults.set(url.path, forKey: modelsFolderKey)
        Task { await refreshIfStale(force: true) }
    }

    func unload(_ model: ManagedAIModel) async {
        guard model.isLoaded, !busyIDs.contains(model.id) else { return }
        busyIDs.insert(model.id)
        defer { busyIDs.remove(model.id) }
        message = nil
        do {
            switch model.provider {
            case .ollama:
                try await Self.request(model.provider.baseURL.appending(path: "/api/generate"), method: "POST",
                                       body: ["model": model.key, "prompt": "", "keep_alive": 0, "stream": false])
            case .lmStudio:
                for instance in model.loadedInstances {
                    try await Self.request(model.provider.baseURL.appending(path: "/api/v1/models/unload"), method: "POST",
                                           body: ["instance_id": instance])
                }
            }
            message = "Unloaded \(model.name) from memory. Its files are still on disk."
            await refreshIfStale(force: true)
        } catch {
            message = "Couldn’t unload \(model.name): \(error.localizedDescription)"
        }
    }

    func remove(_ model: ManagedAIModel) async -> Bool {
        guard !busyIDs.contains(model.id) else { return false }
        busyIDs.insert(model.id)
        defer { busyIDs.remove(model.id) }
        message = nil
        await refreshIfStale(force: true)
        guard let model = models.first(where: { $0.id == model.id }), model.canRemove else {
            message = "The provider or model folder changed since the list was shown. Refresh and review it again; nothing was removed."
            return false
        }
        do {
            if model.isLoaded {
                switch model.provider {
                case .ollama:
                    try await Self.request(model.provider.baseURL.appending(path: "/api/generate"), method: "POST",
                                           body: ["model": model.key, "prompt": "", "keep_alive": 0, "stream": false])
                case .lmStudio:
                    for instance in model.loadedInstances {
                        try await Self.request(model.provider.baseURL.appending(path: "/api/v1/models/unload"), method: "POST",
                                               body: ["instance_id": instance])
                    }
                }
            }

            switch model.provider {
            case .ollama:
                try await Self.request(model.provider.baseURL.appending(path: "/api/delete"), method: "DELETE",
                                       body: ["model": model.key])
                message = "Removed \(model.name) from Ollama. Ollama removed its unshared model data."
            case .lmStudio:
                guard let folder = LMStudioModelPath.folder(root: lmStudioModelsFolder,
                                                             publisher: model.publisher, key: model.key) else {
                    throw LocalAIError.modelFolderNotFound
                }
                let failed = Trash.move([folder.path])
                guard failed.isEmpty else { throw LocalAIError.trashFailed }
                message = "Moved \(model.name) to the Trash. Empty it to reclaim the disk space."
            }
            await refreshIfStale(force: true)
            return true
        } catch {
            message = "Couldn’t remove \(model.name): \(error.localizedDescription)"
            await refreshIfStale(force: true)
            return false
        }
    }

    private static func readOllama() async -> (online: Bool, note: String, models: [ManagedAIModel]) {
        do {
            let inventory: OllamaInventory = try await get(AIProvider.ollama.baseURL.appending(path: "/api/tags"))
            let running: OllamaRunning? = try? await get(AIProvider.ollama.baseURL.appending(path: "/api/ps"))
            let active = Set((running?.models ?? []).compactMap { $0.name ?? $0.model })
            let models = inventory.models.map { item in
                let key = item.name
                return ManagedAIModel(provider: .ollama, key: key, name: key, publisher: "",
                                      size: item.size, loadedInstances: active.contains(key) ? [key] : [],
                                      loadedStateKnown: running != nil, variants: [], canMoveToTrash: false)
            }
            let note = running == nil ? "Connected · running state unavailable" : "Connected · \(models.count) model\(models.count == 1 ? "" : "s")"
            return (true, note, models)
        } catch {
            return (false, connectionNote(for: .ollama, error: error), [])
        }
    }

    private static func readLMStudio() async -> (online: Bool, note: String, models: [ManagedAIModel]) {
        do {
            let inventory: LMStudioInventory = try await get(AIProvider.lmStudio.baseURL.appending(path: "/api/v1/models"))
            let models = inventory.models.map { item in
                ManagedAIModel(provider: .lmStudio, key: item.key,
                               name: item.display_name ?? item.key,
                               publisher: item.publisher ?? "",
                               size: item.size_bytes,
                               loadedInstances: (item.loaded_instances ?? []).map(\.id),
                               loadedStateKnown: item.loaded_instances != nil,
                               variants: item.variants ?? [], canMoveToTrash: false)
            }
            return (true, "Connected · \(models.count) model\(models.count == 1 ? "" : "s")", models)
        } catch let error as LocalAIError where error == .unauthorized {
            return (false, "LM Studio requires an API token. Check its local server settings.", [])
        } catch {
            return (false, connectionNote(for: .lmStudio, error: error), [])
        }
    }

    private static func connectionNote(for provider: AIProvider, error: Error) -> String {
        let title = provider.title
        if let error = error as? LocalAIError {
            switch error {
            case .unauthorized:
                return "\(title) rejected the local request. Check its API authentication settings."
            case .http(let code):
                return "\(title)’s local server returned HTTP \(code). Check the server, then refresh."
            case .badResponse:
                return "\(title)’s local server returned a response Widmut couldn’t read."
            case .modelFolderNotFound, .trashFailed:
                return "\(title)’s model inventory couldn’t be checked: \(error.localizedDescription)"
            }
        }
        if let urlError = error as? URLError,
           [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost].contains(urlError.code) {
            return "\(title)’s local server isn’t reachable. Start it, then refresh."
        }
        return "Widmut couldn’t read \(title)’s local model inventory: \(error.localizedDescription)"
    }

    private static func get<T: Decodable>(_ url: URL) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LocalAIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 { throw LocalAIError.unauthorized }
            throw LocalAIError.http(http.statusCode)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func request(_ url: URL, method: String, body: [String: Any]) async throws {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LocalAIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 { throw LocalAIError.unauthorized }
            throw LocalAIError.http(http.statusCode)
        }
    }
}

private enum LocalAIError: LocalizedError, Equatable {
    case badResponse
    case unauthorized
    case http(Int)
    case modelFolderNotFound
    case trashFailed

    var errorDescription: String? {
        switch self {
        case .badResponse: "The local AI app returned an unreadable response."
        case .unauthorized: "The local AI server rejected the request. Check its API authentication settings."
        case .http(let code): "The local AI app returned HTTP \(code)."
        case .modelFolderNotFound: "Widmut couldn’t match this model to a folder in the selected LM Studio models directory. Nothing was removed."
        case .trashFailed: "macOS couldn’t move this model folder to the Trash. Nothing was permanently deleted."
        }
    }
}

struct AIModelsPage: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var localAI: LocalAIStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            summary
            AppleModelsCard(onStorageChanged: appModel.storageDidChange)
            AppleAIBlockCard()
            provider(.ollama)
            provider(.lmStudio)
            if let message = localAI.message {
                Label(message, systemImage: message.hasPrefix("Couldn’t") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(message.hasPrefix("Couldn’t") ? Theme.danger : Theme.accent)
                    .textSelection(.enabled)
            }
        }
        .confirmation($confirmation)
        .task { if !AppModel.reviewMode { await localAI.refreshIfStale() } }
    }

    private var summary: some View {
        let knownSizes = localAI.models.compactMap(\.size)
        let total = knownSizes.reduce(Int64(0), +)
        let hasUnknownSizes = knownSizes.count < localAI.models.count
        let loaded = localAI.models.filter(\.isLoaded).count
        let memoryUnavailable = localAI.models.contains { !$0.loadedStateKnown }
            || (localAI.ollamaOnline && localAI.ollamaNote.contains("running state unavailable"))
        return GlowCard(glow: .violet, style: .rim, padding: 16) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Your AI models").cardTitle()
                        Text("See which models are stored, which are using memory, and what each action changes.").caption()
                    }
                    Spacer()
                    Button(localAI.scanning ? "Checking…" : "Refresh") {
                        Task { await localAI.refreshIfStale(force: true) }
                    }
                    .buttonStyle(.pillSecondary).disabled(localAI.scanning)
                }
                HStack(spacing: 18) {
                    if localAI.scanning && localAI.lastChecked == nil {
                        Text("Checking local model storage…")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.secondaryText).shimmer()
                    } else if !localAI.ollamaOnline && !localAI.lmStudioOnline {
                        Text("Local model inventory unavailable")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.secondaryText)
                    } else if !localAI.models.isEmpty && knownSizes.isEmpty {
                        Text("Model size unavailable")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.secondaryText)
                    } else {
                        MetricValue(value: total.metric.value,
                                    unit: "known local\(hasUnknownSizes ? "+" : "")", dot: 5)
                        Text(memoryUnavailable ? "Memory status unavailable" : "\(loaded) loaded in memory")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondaryText)
                    }
                    Spacer()
                    ScanFreshness(scanning: localAI.scanning, checkedAt: localAI.lastChecked,
                                  showUnchecked: localAI.lastChecked == nil)
                }
                Text("Widmut only contacts the local Ollama and LM Studio servers on this Mac. It doesn’t send model names or paths anywhere.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText)
                if hasUnknownSizes && !knownSizes.isEmpty {
                    Text("The storage total includes only models whose provider reported a size.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryText)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func provider(_ provider: AIProvider) -> some View {
        let online = provider == .ollama ? localAI.ollamaOnline : localAI.lmStudioOnline
        let note = provider == .ollama ? localAI.ollamaNote : localAI.lmStudioNote
        let models = localAI.models.filter { $0.provider == provider }
        let checkingFirstTime = localAI.scanning && localAI.lastChecked == nil
        GlowCard(glow: provider == .ollama ? .sage : .blue, style: .plain, padding: 16) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 9) {
                    Image(systemName: provider.icon).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    Text(provider.title).cardTitle()
                    let statusTitle = checkingFirstTime ? "Checking"
                        : online ? "Connected"
                        : note.contains("API token") ? "Needs token" : "Unavailable"
                    Tag(text: statusTitle,
                        color: checkingFirstTime ? Theme.accent : online ? Theme.success : note.contains("API token") ? Theme.warning : Theme.tertiaryText)
                    Spacer()
                    if provider == .lmStudio {
                        Button("Choose model folder") { chooseLMStudioFolder() }
                            .buttonStyle(.pillSecondary)
                            .help("Current: \(localAI.lmStudioModelsFolder.path)")
                    }
                    Button("Refresh") { Task { await localAI.refreshIfStale(force: true) } }
                        .buttonStyle(.pillSecondary).disabled(localAI.scanning)
                }
                Text(note).caption().textSelection(.enabled)
                if checkingFirstTime {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Checking the local server and model inventory…").caption()
                    }
                    .frame(maxWidth: .infinity, minHeight: 92, alignment: .center)
                } else if online && models.isEmpty {
                    EmptyState(symbol: "shippingbox", text: "No models found", detail: "Download a model in \(provider.title), then refresh Widmut to see its disk and memory use.",
                               actionTitle: "Open \(provider.title)") { openProvider(provider) }
                        .frame(minHeight: 92)
                } else if !models.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(models) { model in modelRow(model) }
                    }
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle").foregroundStyle(Theme.secondaryText)
                        Text(provider == .ollama
                             ? "Ollama must be running for Widmut to list or manage its models."
                             : "Start LM Studio’s local server on 127.0.0.1:1234, then refresh. Widmut won’t start a network server for you.")
                            .caption()
                        Spacer()
                        Button("Open \(provider.title)") { openProvider(provider) }.buttonStyle(.pillSecondary)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.primaryText.opacity(0.035)))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func modelRow(_ model: ManagedAIModel) -> some View {
        HStack(spacing: 12) {
            Image(systemName: model.provider.icon).font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.secondaryText).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(model.publisher.isEmpty ? model.provider.title : "\(model.publisher) · \(model.provider.title)")
                    .font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
            }
            if model.isLoaded { Tag(text: "In memory", color: Glow.blue.color) }
            else if !model.loadedStateKnown { Tag(text: "Memory state unknown", color: Theme.warning) }
            Spacer(minLength: 8)
            Text(model.size?.bytesText ?? "Size unavailable")
                .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(Theme.secondaryText)
            if model.isLoaded {
                Button(localAI.busyIDs.contains(model.id) ? "Stopping…" : "Unload") {
                    Task { await localAI.unload(model) }
                }
                .buttonStyle(.pillSecondary).disabled(localAI.scanning || localAI.busyIDs.contains(model.id))
                .help("Free memory. The model files stay on disk.")
            }
            Button(localAI.busyIDs.contains(model.id) ? "Removing…" : "Remove") {
                askToRemove(model)
            }
            .buttonStyle(.pillDanger).disabled(localAI.scanning || localAI.busyIDs.contains(model.id) || !model.canRemove)
            .help(model.provider == .ollama ? "Permanently remove this model through Ollama" :
                    (model.canMoveToTrash ? "Unload if needed, then move the model folder to the Trash" : "Select the exact LM Studio models folder in Widmut first"))
        }
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    @ViewState private var confirmation: ConfirmAction?

    private func askToRemove(_ model: ManagedAIModel) {
        let action = model.provider == .ollama ? "permanently remove this model through Ollama" : "move this model folder to the Trash"
        let loaded = model.isLoaded ? " Widmut will first unload it from memory." : ""
        let variants = model.variants.count > 1 ? " The model folder contains \(model.variants.count) variants; all files in that folder will move together." : ""
        let restore = model.provider == .lmStudio ? " You can restore it from the Trash before emptying it." : " Ollama may retain data shared with other models."
        let sizeNote = model.size.map { "This affects about \($0.bytesText) shown in the list." }
            ?? "Widmut couldn’t get a size from the provider."
        confirmation = .init(title: "Remove \(model.name)?",
                             message: "Widmut will \(action). \(sizeNote)\(loaded)\(variants)\(restore)",
                             button: model.provider == .ollama ? "Remove permanently" : "Move to Trash") {
            Task {
                if await localAI.remove(model) { appModel.storageDidChange() }
            }
        }
    }

    private func chooseLMStudioFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose LM Studio’s models folder"
        panel.message = "Choose the folder that contains publisher folders, such as ~/.lmstudio/models."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { localAI.setLMStudioModelsFolder(url) }
    }

    private func openProvider(_ provider: AIProvider) {
        let id = provider == .ollama ? "com.electron.ollama" : "com.lmstudio.LMStudio"
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            let url = URL(string: provider == .ollama ? "https://ollama.com/download/mac" : "https://lmstudio.ai/")!
            NSWorkspace.shared.open(url)
        }
    }
}

private struct AppleModelsCard: View {
    let onStorageChanged: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @ViewState private var storage: AppleIntelligence.StorageSnapshot?
    @ViewState private var isCheckingModels = true
    @ViewState private var confirm: ConfirmAction?
    @ViewState private var actionMessage: String?
    @ViewState private var actionIsError = false
    @ViewState private var actionIsWarning = false
    @ViewState private var isPurging = false
    @ViewState private var disableProfileInstalled = false

    var body: some View {
        GlowCard(glow: .ember, style: .rim, padding: 16) {
            VStack(alignment: .leading, spacing: 9) {
                header
                Rectangle().fill(Theme.hairline).frame(height: 1)
                HStack(spacing: 7) {
                    Button(isPurging ? "Sending…" : "Purge models") { askToPurgeModels() }
                        .buttonStyle(.pillDanger).disabled(!canPurge)
                    if disableProfileInstalled {
                        Button("Remove profile…") { askToRemoveDisableProfile() }
                            .buttonStyle(.pillSecondary).disabled(AppModel.reviewMode || isPurging)
                    } else if AppleIntelligence.supportsLocalDisableProfile {
                        Button("Create disable profile…") { askToPrepareDisableProfile() }
                            .buttonStyle(.pillSecondary).disabled(AppModel.reviewMode || isPurging)
                    } else {
                        Tag(text: "Local profile unavailable", color: Theme.tertiaryText)
                            .help("macOS 26.4 and later no longer honor these local legacy restrictions. Use Apple Intelligence Settings, or a supervised MDM device for managed controls.")
                    }
                    if !AppModel.reviewMode && !isCheckingModels && storage?.bytes == nil {
                        Button("Check again") { Task { await refreshSize() } }
                            .buttonStyle(.pillSecondary)
                    }
                    Spacer(minLength: 0)
                }
                actionFeedback
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .confirmation($confirm)
        .task {
            disableProfileInstalled = AppleIntelligence.disableProfileIsInstalled
            if AppModel.reviewMode {
                isCheckingModels = false
            } else {
                await refreshSize()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            disableProfileInstalled = AppleIntelligence.disableProfileIsInstalled
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "brain.head.profile").font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent).frame(width: 22).padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("Apple Intelligence").cardTitle()
                    storageTag
                    if disableProfileInstalled {
                        Tag(text: AppleIntelligence.supportsLocalDisableProfile ? "Profile installed" : "Legacy profile present",
                            color: Theme.warning)
                    }
                }
                Text(appleDescription).caption().fixedSize(horizontal: false, vertical: true)
                if !AppleIntelligence.supportsLocalDisableProfile && !disableProfileInstalled {
                    Label("On this macOS, Apple requires device supervision for managed AI restrictions. Use Settings to control Apple Intelligence on this Mac.",
                          systemImage: "info.circle")
                        .font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button("Settings") { NSWorkspace.shared.open(AppleIntelligence.settingsURL) }
                .buttonStyle(.pillSecondary)
        }
    }

    private var storageTag: some View {
        Tag(text: storageStatusTitle, color: storage?.bytes == nil ? Theme.tertiaryText : Theme.accent)
    }

    @ViewBuilder private var actionFeedback: some View {
        if let actionMessage {
            let tint = actionIsError ? Theme.danger : actionIsWarning ? Theme.warning : Theme.accent
            HStack(spacing: 8) {
                Label(actionMessage, systemImage: actionIsError || actionIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(tint)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                if actionIsError || actionIsWarning {
                    Button("Check again") {
                        self.actionMessage = nil
                        actionIsError = false
                        actionIsWarning = false
                        Task { await refreshSize() }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                }
            }
            .padding(.leading, 34)
        }
    }

    private var canPurge: Bool {
        guard !isPurging, !isCheckingModels, let storage else { return false }
        return storage.canRequestPurge
    }

    private var storageStatusTitle: String {
        if isCheckingModels { return "Checking…" }
        guard let storage, let bytes = storage.bytes else { return "Size unavailable" }
        if bytes == 0 { return "No supported assets" }
        let amount = bytes.bytesText + (storage.isEstimate ? " estimated" : "")
        return "\(amount) on disk"
    }

    private var appleDescription: String {
        if isCheckingModels { return "Checking the Apple model inventory and on-disk size." }
        guard let storage else {
            return "Widmut couldn’t read Apple’s model inventory. Purging is paused until it can identify supported model sets safely."
        }
        guard let bytes = storage.bytes else {
            return storage.inventoryAvailable
                ? "Apple identified supported model sets but didn’t report their size. Widmut can still ask Apple to remove those sets and will check what remains afterward."
                : "Apple didn’t provide a readable model inventory. Widmut won’t send a broad purge request; you can manage Apple Intelligence in Settings."
        }
        if bytes == 0 {
            return "Widmut couldn’t find downloaded assets for the supported model sets. macOS may download them again when a feature needs them."
        }
        guard storage.purgeableSetCount > 0 else {
            return "Widmut measured model storage, but Apple’s current inventory didn’t identify supported sets to purge. No purge action is available."
        }
        return "Apple manages these SIP-protected models. Purge asks macOS to reset \(storage.purgeableSetCount) supported model set\(storage.purgeableSetCount == 1 ? "" : "s"); it doesn’t bypass active-use locks or guarantee an immediate disk-space change."
    }

    private func askToPrepareDisableProfile() {
        confirm = .init(
            title: "Prepare an Apple Intelligence profile?",
            message: "Widmut will save a reviewable configuration profile; it won’t install it. The profile requests that macOS disable Siri and common Apple Intelligence features. It doesn’t delete model files. Apple deprecated these legacy restriction keys in macOS 26.4, and its newer managed controls require supervision, so verify the result in System Settings after approval.",
            button: "Choose where to save") {
                let panel = NSSavePanel()
                panel.title = "Save the Widmut disable profile"
                panel.message = "Review this profile and install it manually in System Settings."
                panel.nameFieldStringValue = "Widmut-Apple-Intelligence-Off.mobileconfig"
                panel.allowedContentTypes = [UTType(filenameExtension: "mobileconfig") ?? .data]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                do {
                    try AppleIntelligence.disableProfileData().write(to: url, options: .atomic)
                    actionIsError = false
                    actionIsWarning = true
                    actionMessage = "Profile saved for review. Install it in System Settings > General > Device Management; then check Apple Intelligence before purging again."
                    NSWorkspace.shared.open(url)
                } catch {
                    actionIsError = true
                    actionIsWarning = false
                    actionMessage = "Widmut couldn’t save the profile: \(error.localizedDescription)"
                }
            }
    }

    private func askToRemoveDisableProfile() {
        confirm = .init(
            title: "Remove the Widmut profile?",
            message: "System Settings will open to Device Management. Select the Widmut Apple Intelligence profile and remove it there. Removing the profile can turn its restrictions off and let macOS download model assets again.",
            button: "Open profile settings") {
                NSWorkspace.shared.open(AppleIntelligence.profileSettingsURL)
            }
    }

    private func refreshSize() async {
        isCheckingModels = true
        let result = await AppleIntelligence.storageSnapshot(timeout: 12)
        storage = result
        isCheckingModels = false
    }

    private func askToPurgeModels() {
        guard let currentStorage = storage, currentStorage.canRequestPurge else { return }
        let size = currentStorage.bytes.map { "about \($0.bytesText)" } ?? "an amount Apple couldn’t measure"
        confirm = .init(title: "Purge Apple Intelligence models?",
                        message: "Widmut will ask Apple’s asset service to remove \(currentStorage.purgeableSetCount) supported model set\(currentStorage.purgeableSetCount == 1 ? "" : "s") (\(size)). Apple may keep a set that is currently in use, and macOS may download removed assets again. This does not change your Apple Intelligence settings.",
                        button: "Purge models") {
            isPurging = true
            AppleIntelligence.purgeModels { result in
                isPurging = false
                var report: AppleIntelligence.PurgeReport?
                var requestError: Error?
                switch result {
                case .success(let purgeReport):
                    report = purgeReport
                    actionIsError = false
                    actionIsWarning = true
                    actionMessage = "Apple replied. Checking which model sets remain…"
                case .failure(let error):
                    requestError = error
                    actionIsError = false
                    actionIsWarning = true
                    actionMessage = "Apple replied with an error. Checking the model inventory…"
                }
                onStorageChanged()
                isCheckingModels = true
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    let snapshot = await AppleIntelligence.storageSnapshot(timeout: 12)
                    storage = snapshot
                    isCheckingModels = false
                    guard let snapshot else {
                        actionIsError = true
                        actionIsWarning = false
                        actionMessage = "Apple’s reply arrived, but Widmut couldn’t verify the model inventory yet. Check again before retrying."
                        return
                    }
                    if let requestError {
                        actionIsError = true
                        actionIsWarning = false
                        actionMessage = "Apple rejected the purge request. Widmut can’t confirm that any model set was removed. \(requestError.localizedDescription)"
                        return
                    }
                    guard let report else {
                        actionIsError = true
                        actionIsWarning = false
                        actionMessage = "Widmut received no purge report and can’t confirm a model removal. Check again before retrying."
                        return
                    }
                    if snapshot.bytes == 0 {
                        actionIsError = false
                        actionIsWarning = false
                        actionMessage = "Apple now reports no supported model storage. macOS may take time to update its Storage total."
                    } else if report.acceptedCount == 0 && report.lockedCount == report.attemptedCount && report.attemptedCount > 0 {
                        actionIsError = false
                        actionIsWarning = true
                        actionMessage = "Apple kept all \(report.attemptedCount) model sets because they’re in use. No removal was confirmed. Turn Apple Intelligence off in Settings or use the disable profile, close apps that use it, then try again."
                    } else if report.acceptedCount == 0 {
                        actionIsError = true
                        actionIsWarning = false
                        let reason = report.failures.first?.reason ?? "Apple rejected the request."
                        actionMessage = "Apple rejected every model reset request. No removal was confirmed. \(reason)"
                    } else if !report.failures.isEmpty {
                        actionIsError = false
                        actionIsWarning = true
                        let locked = report.lockedCount > 0 ? " \(report.lockedCount) are still in use." : ""
                        let remaining = snapshot.bytes.map { " Apple still reports \($0.bytesText) on disk." } ?? " Apple still doesn’t report a size."
                        actionMessage = "Apple accepted \(report.acceptedCount) reset request\(report.acceptedCount == 1 ? "" : "s"); \(report.failures.count) failed.\(locked)\(remaining)"
                    } else if let bytes = snapshot.bytes, bytes > 0 {
                        actionIsError = false
                        actionIsWarning = true
                        actionMessage = "Apple accepted the reset request, but its inventory still reports \(bytes.bytesText). macOS may release the files later; Widmut didn’t delete them directly."
                    } else {
                        actionIsError = false
                        actionIsWarning = true
                        actionMessage = "Apple accepted the reset request, but the model size is still unknown. Removal is unverified; check again later."
                    }
                }
            }
        }
    }

}
/// Step 1 of removing Mac AI for good: the profile that turns features off
/// and blocks the model downloads. Step 2 is Purge in the card above.
private struct AppleAIBlockCard: View {
    @ViewState private var kept = Set(UserDefaults.standard.stringArray(forKey: "ai.keptFeatures") ?? [])
    @ViewState private var installed = AppleAIProfile.installed()
    @ViewState private var message: String?
    @ViewState private var confirmInstall: ConfirmAction?

    var body: some View {
        GlowCard(glow: .violet, style: .rim, padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Glow.violet.color)
                    Text("Keep Apple Intelligence off").cardTitle()
                    Tag(text: installed.on ? "Profile installed" : "No profile yet",
                        color: installed.on ? Theme.success : Theme.warning)
                    Spacer()
                    Button("Refresh") { installed = AppleAIProfile.installed() }.buttonStyle(.pillSecondary)
                }
                Text("Purge alone is temporary: macOS downloads the models again. Install this profile first, approve it in System Settings, then purge above. The profile turns off every feature below that you don't keep, and blocks downloads for the removed models. Remove the profile in System Settings → General → Device Management to undo everything.")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if installed.retries {
                    Label("The installed profile uses the old download block that can stall macOS updates. Reinstall it here, at least 3 hours before updating macOS.", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.warning)
                }
                Text("Keep these features on:").font(.system(size: 12, weight: .semibold))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 8)], alignment: .leading, spacing: 6) {
                    ForEach(AppleAICatalog.availableFeatures) { feature in
                        Toggle(isOn: Binding(get: { kept.contains(feature.id) },
                                             set: { on in
                                                 if on { kept.insert(feature.id) } else { kept.remove(feature.id) }
                                                 UserDefaults.standard.set(Array(kept), forKey: "ai.keptFeatures")
                                             })) {
                            Text(feature.title).font(.system(size: 12))
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                let removing = AppleAICatalog.setsToRemove(keeping: kept)
                Text(removing.isEmpty
                     ? "Every model set is still needed by a kept feature, so purge will have nothing extra to remove."
                     : "Turning the rest off lets Widmut purge and block \(removing.count) model set\(removing.count == 1 ? "" : "s").")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText)
                HStack(spacing: 8) {
                    Button(installed.on && installed.kept == kept ? "Profile is up to date" : "Install / update profile") {
                        confirmInstall = ConfirmAction(
                            title: "Install the Apple Intelligence profile?",
                            message: "Widmut writes Widmut-AppleAI.mobileconfig to Downloads and opens it. Approve it under System Settings → General → Device Management → Widmut — Apple Intelligence Off. Nothing changes until you approve it there.",
                            button: "Write & Open Profile"
                        ) {
                            do {
                                try AppleAIProfile.present(keeping: kept)
                                message = "Profile opened. Approve it in System Settings, press Refresh here, then use Purge models above."
                            } catch {
                                message = "Couldn't write the profile: \(error.localizedDescription)"
                            }
                        }
                    }
                    .buttonStyle(.pill)
                    .disabled(installed.on && installed.kept == kept && !installed.retries)
                    Button("Open Profile Settings") { NSWorkspace.shared.open(AppleAIProfile.profilesSettingsURL) }
                        .buttonStyle(.pillSecondary)
                    Spacer()
                }
                if let message {
                    Label(message, systemImage: "info.circle")
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.secondaryText)
                        .textSelection(.enabled)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .confirmation($confirmInstall)
        .onAppear { installed = AppleAIProfile.installed() }
    }
}
