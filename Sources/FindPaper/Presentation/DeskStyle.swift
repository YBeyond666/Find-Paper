import AppKit
import SwiftUI

struct DeskColors {
    var dark: Bool? = nil

    private static func rgb(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    private func tone(_ light: UInt32, _ night: UInt32) -> Color {
        if let dark { return Color(nsColor: Self.rgb(dark ? night : light)) }
        return Color(nsColor: NSColor(name: nil) { appearance in
            Self.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : light)
        })
    }

    var canvas: Color { tone(0xF5F2EB, 0x191917) }
    var surface: Color { tone(0xFFFDFA, 0x242320) }
    var recess: Color { tone(0xF0EDE5, 0x302E29) }
    var border: Color { tone(0xDED9CD, 0x434038) }
    var ink: Color { tone(0x282824, 0xF0EBE2) }
    var muted: Color { tone(0x625E55, 0xB7AEA0) }
    var accent: Color { tone(0xA13D2C, 0xEE9A7C) }
    var accentSoft: Color { tone(0xF7E8DF, 0x422D26) }
    var onAccent: Color { tone(0xFFFFFF, 0x2E160F) }
    var good: Color { tone(0x2E674F, 0x9AD1AC) }
    var warning: Color { tone(0x8E4C1D, 0xE8B285) }
    var bad: Color { tone(0xA23330, 0xFDA29A) }
}

struct DeskButton: ButtonStyle {
    enum Kind { case primary, secondary, quiet }

    @Environment(\.isEnabled) private var enabled
    var kind: Kind = .secondary

    func makeBody(configuration: Configuration) -> some View {
        let colors = DeskColors()
        let primary = kind == .primary
        let shape = RoundedRectangle(cornerRadius: 8)
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, kind == .quiet ? 8 : 12)
            .padding(.vertical, 8)
            .foregroundStyle(!enabled ? colors.muted : primary ? colors.onAccent : colors.ink)
            .background {
                if kind != .quiet {
                    shape.fill(!enabled ? colors.recess : primary ? colors.accent : colors.surface)
                }
            }
            .overlay {
                if kind == .secondary { shape.strokeBorder(colors.border) }
            }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

struct PaperSurface: ViewModifier {

    func body(content: Content) -> some View {
        let colors = DeskColors()
        let shape = RoundedRectangle(cornerRadius: 14)
        content
            .background(colors.surface, in: shape)
            .overlay { shape.strokeBorder(colors.border) }
    }
}

struct DeskEmptyState: View {
    let title: String
    let icon: String
    var detail: String? = nil
    var retry: (() -> Void)? = nil

    var body: some View {
        let colors = DeskColors()
        VStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .foregroundStyle(colors.accent)
                .background(colors.accentSoft, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(colors.muted)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail).font(.caption)
                    .foregroundStyle(colors.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
            }
            if let retry {
                Button("重试", action: retry).buttonStyle(DeskButton(kind: .secondary))
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 12)
    }
}

func outputPicker(_ mode: Binding<String>) -> some View {
    Picker("保存内容", selection: mode) {
        ForEach(PaperOutput.allCases, id: \.self) { option in
            Text(option.label).tag(option.rawValue)
        }
    }
}
