import SwiftUI

/// One restrained brand color for navigation and feature accents.
enum Glow: CaseIterable {
    case magenta, violet, blue, ember, sage, lime, graphite

    var color: Color { Theme.accent }
}

enum Theme {
    static let background = Color(red: 0.055, green: 0.063, blue: 0.075)
    static let sidebar = Color(red: 0.070, green: 0.078, blue: 0.091)
    static let surface = Color(red: 0.105, green: 0.118, blue: 0.137)
    static let surfaceRaised = Color(red: 0.135, green: 0.149, blue: 0.169)
    static let navSelected = Color(red: 0.165, green: 0.174, blue: 0.193)
    static let hairline = Color.white.opacity(0.075)
    static let primaryText = Color(red: 0.96, green: 0.97, blue: 0.98)
    static let secondaryText = Color(red: 0.70, green: 0.73, blue: 0.77)
    static let tertiaryText = Color(red: 0.47, green: 0.51, blue: 0.56)
    /// Widmut's primary brand accent (matching original alien logo #FA9322)
    static let accent = Color(red: 0.98, green: 0.58, blue: 0.13)
    static let danger = Color(red: 0.95, green: 0.30, blue: 0.35)
    static let radius: CGFloat = 18
}

// MARK: - Modern Pro Card Surface (Replacing blurry glassmorphism)

enum GlowStyle { case rim, core, plain }

struct GlowCard<Content: View>: View {
    var glow: Glow = .graphite
    var style: GlowStyle = .core
    var padding: CGFloat = 20
    var minHeight: CGFloat? = nil
    var fillsHeight = false
    var busy = false
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, minHeight: minHeight,
                   maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background { GlowSurface(busy: busy) }
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.18), radius: 12, y: 5)
            .accessibilityElement(children: .contain)
            .reveal()
    }

}

struct GlowSurface: View {
    var busy = false

    var body: some View {
        Theme.surface
            .overlay {
                if busy {
                    RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                        .stroke(Theme.accent.opacity(0.24), lineWidth: 1)
                }
            }
    }
}

// MARK: - Clean Background

struct AmbientBackground: View {
    var body: some View {
        Theme.background
        .ignoresSafeArea()
    }
}

// MARK: - Buttons

struct Pill: InsettableShape {
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: inset, dy: inset)
        return RoundedRectangle(cornerRadius: min(r.width, r.height) / 2, style: .circular).path(in: r)
    }

    func inset(by amount: CGFloat) -> some InsettableShape {
        var copy = self
        copy.inset += amount
        return copy
    }
}

struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger }
    var kind: Kind = .primary
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        PillBody(kind: kind, fill: fill, compact: compact, configuration: configuration)
    }

    private var fill: Color {
        switch kind {
        case .primary: Theme.accent
        case .secondary: Color.white.opacity(0.07)
        case .danger: Theme.danger.opacity(0.9)
        }
    }
}

private struct PillBody: View {
    let kind: PillButtonStyle.Kind
    let fill: Color
    let compact: Bool
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hover = false

    var body: some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .padding(.horizontal, compact ? 12 : 18)
            .frame(height: compact ? 26 : 34)
            .foregroundStyle(kind == .primary ? Color(red: 0.08, green: 0.05, blue: 0.02) : Color.white)
            .background {
                Capsule().fill(fill)
                if kind == .secondary { Pill().strokeBorder(Color.white.opacity(0.12), lineWidth: 1) }
            }
            .brightness(hover && enabled ? (kind == .primary ? 0.05 : 0.08) : 0)
            .opacity(!enabled ? 0.38 : configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
            .animation(Motion.quick, value: hover)
            .contentShape(Capsule())
            .onHover { hover = $0 }
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { .init() }
    static var pillSecondary: PillButtonStyle { .init(kind: .secondary) }
    static var pillDanger: PillButtonStyle { .init(kind: .danger) }
}

struct CircleIconButton: View {
    let symbol: String
    var help: String = ""
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.white.opacity(hover && enabled ? 0.12 : 0.06)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.10)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct PillPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(String, Value)]
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.1) { title, value in
                let on = selection == value
                Button {
                    if selection != value {
                        Haptics.selection()
                        withAnimation(Motion.quick) { selection = value }
                    }
                } label: {
                    Text(title).font(.system(size: 12.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color(red: 0.08, green: 0.05, blue: 0.02) : Color.white.opacity(0.70))
                        .padding(.horizontal, 14).frame(height: 28)
                        .background { if on { Capsule().fill(Theme.accent).matchedGeometryEffect(id: "pill", in: pill) } }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.white.opacity(0.06)))
        .overlay(Pill().strokeBorder(Theme.hairline))
    }
}

struct Tag: View {
    let text: String
    var color: Color = .white

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 9)
            .frame(height: 20)
            .foregroundStyle(color.opacity(0.95))
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

// MARK: - Typography helpers

extension View {
    func cardTitle() -> some View {
        font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.primaryText)
    }

    func caption() -> some View {
        font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
    }
}

extension Int64 {
    var bytesText: String { ByteSize.format(self) }
}

typealias ViewState<Value> = SwiftUI.State<Value>
