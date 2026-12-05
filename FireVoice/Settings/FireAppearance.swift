import SwiftUI

enum FireAppearance {
    static let flameSymbol = "flame.circle.fill"
    static let flameColor = NSColor(srgbRed: 1, green: 0.57, blue: 0.29, alpha: 1)
    static let sidebar = color(light: 0xF2F0ED, dark: 0x211E1C)
    static let page = color(light: 0xFBFAF8, dark: 0x282523)
    static let card = color(light: 0xFFFFFF, dark: 0x302C29)
    static let rule = color(light: 0xDED9D3, dark: 0x514A45)
    static let selection = color(light: 0xF2DBCA, dark: 0x50372A)
    static let accent = color(light: 0xA74519, dark: 0xFFAA77)
    static let onAccent = color(light: 0xFFFFFF, dark: 0x342117)

    private static func color(light: Int, dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let rgb =
                    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat(rgb >> 16) / 255,
                    green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1
                )
            })
    }
}

struct EmberMark: View {
    var body: some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        Color(red: 1, green: 0.84, blue: 0.55),
                        Color(red: 0.97, green: 0.51, blue: 0.27),
                        Color(red: 0.73, green: 0.26, blue: 0.12)
                    ], center: .topLeading, startRadius: 1, endRadius: 27)
            )
            .overlay(Circle().strokeBorder(.white.opacity(0.23)))
            .shadow(color: FireAppearance.accent.opacity(0.15), radius: 3, y: 1)
            .frame(width: 23, height: 23)
            .accessibilityHidden(true)
    }
}

extension View {
    func fireSurface(_ color: Color = FireAppearance.card, radius: CGFloat = 14) -> some View {
        background(color, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(FireAppearance.rule, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }
}

struct FireActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 15).padding(.vertical, 7)
            .foregroundStyle(FireAppearance.onAccent)
            .background(FireAppearance.accent, in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
    }
}
