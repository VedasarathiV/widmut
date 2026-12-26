import SwiftUI

struct CommandPaletteItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let badge: String?
    let action: () -> Void
}

struct CommandPaletteSheet: View {
    @EnvironmentObject private var model: AppModel
    @Binding var isPresented: Bool
    @ViewState private var query = ""
    @FocusState private var focused: Bool

    private var items: [CommandPaletteItem] {
        var list: [CommandPaletteItem] = Page.allCases.map { page in
            CommandPaletteItem(
                id: "page:\(page.rawValue)",
                title: page.title,
                subtitle: page.subtitle,
                symbol: page.symbol,
                badge: "Page",
                action: { model.page = page; isPresented = false }
            )
        }
        list += [
            CommandPaletteItem(
                id: "act:keepawake",
                title: model.power.keepAwakeMode == .off ? "Turn On Keep Awake (1 Hour)" : "Turn Off Keep Awake",
                subtitle: "Prevent Mac sleep using native macOS power assertion",
                symbol: "cup.and.saucer.fill",
                badge: "Action",
                action: {
                    model.power.setKeepAwake(model.power.keepAwakeMode == .off ? .oneHour : .off)
                    isPresented = false
                }
            ),
            CommandPaletteItem(
                id: "act:flushdns",
                title: "Flush DNS Cache",
                subtitle: "Clear local macOS DNS resolver cache immediately",
                symbol: "network",
                badge: "Action",
                action: {
                    model.network.flushDNS()
                    model.page = .network
                    isPresented = false
                }
            ),
            CommandPaletteItem(
                id: "act:ports",
                title: "Refresh Listening Ports",
                subtitle: "Inspect active localhost servers (3000, 5173, 8080…)",
                symbol: "terminal",
                badge: "Dev",
                action: {
                    model.devHub.refreshPorts()
                    model.page = .devtools
                    isPresented = false
                }
            ),
            CommandPaletteItem(
                id: "act:dups",
                title: "Scan Duplicate Files",
                subtitle: "Find exact duplicates & consolidate with APFS clones",
                symbol: "doc.on.doc",
                badge: "Files",
                action: {
                    model.page = .duplicates
                    model.duplicates.scan()
                    isPresented = false
                }
            ),
        ]
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter {
            $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.accent)
                TextField("Jump to tool or run quick action…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($focused)
                    .onSubmit {
                        items.first?.action()
                    }
                Button("Esc") { isPresented = false }
                    .buttonStyle(.pillSecondary)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(16)

            Divider().overlay(Theme.hairline)

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(items) { item in
                        Button(action: item.action) {
                            HStack(spacing: 12) {
                                Image(systemName: item.symbol)
                                    .frame(width: 22)
                                    .foregroundStyle(Theme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.system(size: 14, weight: .medium))
                                    Text(item.subtitle).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if let badge = item.badge {
                                    Tag(text: badge, color: Theme.secondaryText)
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 340)
        }
        .frame(width: 540)
        .background(Theme.surface)
        .preferredColorScheme(.dark)
        .onAppear { focused = true }
    }
}
