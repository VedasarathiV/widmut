import AppKit
import SwiftUI

/// Soft, distinct tints per feature. Each case is a different light colour so
/// sidebar and card icons never collapse to one gold accent.
enum Glow: CaseIterable {
    case magenta, violet, blue, ember, sage, lime, graphite

    var color: Color {
        switch self {
        case .magenta: Theme.tinted(light: 0xC2437A, dark: 0xF28BB4)
        case .violet: Theme.tinted(light: 0x6C4BD8, dark: 0xA78BFA)
        case .blue: Theme.tinted(light: 0x1F6FEB, dark: 0x7FB3FF)
        case .ember: Theme.tinted(light: 0xC2571B, dark: 0xFFB37F)
        case .sage: Theme.tinted(light: 0x2E7D52, dark: 0x7ED6A5)
        case .lime: Theme.tinted(light: 0x5F7A12, dark: 0xC3E88A)
        case .graphite: Theme.tinted(light: 0x5B6470, dark: 0xA8B0BA)
        }
    }
}

enum Theme {
    static let background = adaptive(light: 0xF4F5F7, dark: 0x111317)
    static let sidebar = adaptive(light: 0xFAFAFB, dark: 0x15171B)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x1B1E23)
    static let surfaceRaised = adaptive(light: 0xF2F3F5, dark: 0x24272D)
    static let navSelected = adaptive(light: 0xE9EBEF, dark: 0x2B2F36)
    static let hairline = adaptive(light: 0x000000, dark: 0xFFFFFF).opacity(0.09)
    static let primaryText = adaptive(light: 0x17191D, dark: 0xF4F5F7)
    static let secondaryText = adaptive(light: 0x555B64, dark: 0xB3B8C0)
    static let tertiaryText = adaptive(light: 0x666D77, dark: 0x858C96)
    static let onAccent = adaptive(light: 0xFFFFFF, dark: 0x1F1609)
    /// One calm blue accent for primary actions; feature icons use `Glow` tints.
    static let accent = adaptive(light: 0x0B5FFF, dark: 0x6EA8FF)
    static let danger = adaptive(light: 0xB32632, dark: 0xD83E4B)
    static let success = adaptive(light: 0x167A47, dark: 0x4FCC8B)
    static let warning = adaptive(light: 0x865000, dark: 0xE5A447)
    static let radius: CGFloat = 14

    static func tinted(light: UInt32, dark: UInt32) -> Color { adaptive(light: light, dark: dark) }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        func color(_ value: UInt32) -> NSColor {
            NSColor(
                calibratedRed: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        }
        let lightColor = color(light)
        let darkColor = color(dark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        })
    }
}

enum WidmutSpacing {
    static let xSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let regular: CGFloat = 12
    static let comfortable: CGFloat = 16
    static let section: CGFloat = 20
    static let page: CGFloat = 28
}

enum WidmutTypography {
    static let pageTitle = Font.system(size: 26, weight: .semibold)
    static let sectionTitle = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 12)
}

// MARK: - Modern Pro Card Surface (Replacing blurry glassmorphism)

enum GlowStyle { case rim, core, plain }

struct GlowCard<Content: View>: View {
    var glow: Glow = .graphite
    var style: GlowStyle = .core
    var padding: CGFloat = 16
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
        case .secondary: Theme.surfaceRaised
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
    @Environment(\.isFocused) private var focused
    @ViewState private var hover = false

    var body: some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .padding(.horizontal, compact ? 12 : 18)
            .frame(height: compact ? 26 : 34)
            .foregroundStyle(kind == .primary ? Theme.onAccent : Theme.primaryText)
            .background {
                Capsule(style: .continuous).fill(fill)
                if kind == .secondary {
                    Capsule(style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1)
                }
            }
            .overlay {
                if focused {
                    Capsule(style: .continuous)
                        .strokeBorder(Theme.accent, lineWidth: 2)
                        .padding(-2)
                }
            }
            .brightness(hover && enabled ? (kind == .primary ? 0.05 : 0.08) : 0)
            .opacity(!enabled ? 0.38 : configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
            .animation(Motion.quick, value: hover)
            .contentShape(Capsule(style: .continuous))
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
                .background(Circle().fill(Theme.surfaceRaised))
                .overlay(Circle().strokeBorder(Theme.hairline))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.primaryText)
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
                        .foregroundStyle(on ? Theme.onAccent : Theme.secondaryText)
                        .padding(.horizontal, 14).frame(height: 28)
                        .background { if on { Capsule().fill(Theme.accent).matchedGeometryEffect(id: "pill", in: pill) } }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Theme.surfaceRaised))
        .overlay(Pill().strokeBorder(Theme.hairline))
    }
}

struct Tag: View {
    let text: String
    var color: Color = Theme.secondaryText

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
        font(WidmutTypography.sectionTitle).foregroundStyle(Theme.primaryText)
    }

    func caption() -> some View {
        font(WidmutTypography.caption).foregroundStyle(Theme.secondaryText)
    }
}

extension Int64 {
    var bytesText: String { ByteSize.format(self) }
}

typealias ViewState<Value> = SwiftUI.State<Value>
