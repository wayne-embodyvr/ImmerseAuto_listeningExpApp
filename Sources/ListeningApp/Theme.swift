import SwiftUI

// Palette and button styles taken from the Soundboard app, trimmed to what the listening test uses.

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

struct Palette {
    let night: Bool
    let bg: Color
    let pane: Color
    let card: Color
    let cardAlt: Color
    let line: Color
    let text: Color
    let muted: Color
    let faint: Color

    static let accent = Color(hex: 0x3E6AE1)
    static let green = Color(hex: 0x22C866)
    static let yellow = Color(hex: 0xF5B400)
    static let red = Color(hex: 0xE8323C)

    static let dark = Palette(
        night: true,
        bg: Color(hex: 0x050506), pane: Color(hex: 0x111214), card: Color(hex: 0x18191C),
        cardAlt: Color(hex: 0x202125), line: Color(hex: 0x2A2B30), text: Color(hex: 0xF2F3F5),
        muted: Color(hex: 0x8D9199), faint: Color(hex: 0x55585F))

    static let day = Palette(
        night: false,
        bg: Color(hex: 0xE4E6EA), pane: Color(hex: 0xF4F5F7), card: Color(hex: 0xFFFFFF),
        cardAlt: Color(hex: 0xF1F2F4), line: Color(hex: 0xDCDFE4), text: Color(hex: 0x16181B),
        muted: Color(hex: 0x6B717B), faint: Color(hex: 0xA3A8B0))
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = Palette.dark
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

struct CardBackground: ViewModifier {
    @Environment(\.palette) private var pal
    var highlight = false

    func body(content: Content) -> some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(pal.card))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(highlight ? Palette.accent : pal.line, lineWidth: highlight ? 2 : 1)
            )
    }
}

extension View {
    func card(highlight: Bool = false) -> some View { modifier(CardBackground(highlight: highlight)) }
}

struct BigButtonStyle: ButtonStyle {
    enum Kind { case primary, stop, secondary }
    @Environment(\.palette) private var pal
    @Environment(\.isEnabled) private var enabled
    var kind: Kind
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        let fg: Color, bg: Color
        switch kind {
        case .primary: fg = .white; bg = Palette.accent
        case .stop: fg = .white; bg = Palette.red
        case .secondary: fg = pal.text; bg = pal.cardAlt
        }
        return configuration.label
            .font(.system(size: compact ? 13 : 16, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 14)
            .frame(height: compact ? 38 : 52)
            .background(RoundedRectangle(cornerRadius: compact ? 11 : 14, style: .continuous).fill(bg))
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.72 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .contentShape(Rectangle())
    }
}

/// MUSHRA-style quality band for a 0–100 score.
func qualityWord(_ s: Int) -> String {
    switch s {
    case ..<20: return "Bad"
    case ..<40: return "Poor"
    case ..<60: return "Fair"
    case ..<80: return "Good"
    default: return "Excellent"
    }
}

// MARK: - Touch-screen controls (from the Soundboard's TopBar / MusicFlow)

struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// One top-bar control: icon, optional title, 52 points tall.
struct BarPill: View {
    let icon: String
    var title: String? = nil
    var tint: Color? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 19, weight: .medium)).foregroundStyle(tint ?? .primary)
            if let title { Text(title).font(.system(size: 16, weight: .medium)).lineLimit(1).fixedSize() }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, title == nil ? 0 : 16)
        .frame(minWidth: 52, minHeight: 52)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .contentShape(Capsule())
    }
}

/// Lets the empty parts of the bar drag the window, as a title bar would.
struct DragArea: View {
    var body: some View {
        if #available(macOS 15, *) {
            Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture())
        } else {
            Color.clear
        }
    }
}

/// Fires on touch-down rather than release (a touch screen's tap arrives as a mouse press), so switching
/// versions feels immediate. Shows a press state like a button.
struct TouchDown: ViewModifier {
    let action: () -> Void
    @State private var down = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(down ? 0.96 : 1)
            .animation(.easeOut(duration: 0.08), value: down)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !down { down = true; action() } }
                .onEnded { _ in down = false })
    }
}

extension View {
    func onTouchDown(_ action: @escaping () -> Void) -> some View { modifier(TouchDown(action: action)) }
}
