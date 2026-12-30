import SwiftUI

struct SectionHeading: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium)).foregroundStyle(Color.accentColor)
                .frame(width: 18).accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .semibold)).fixedSize().accessibilityAddTraits(.isHeader)
        }
    }
}

extension Color {
    static let supportingText = Color.primary.opacity(0.80)
}

struct InlineWarning: View {
    let message: String

    var body: some View {
        Label {
            Text(message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

private struct SettingsSurface: ViewModifier {
    @Environment(\.colorScheme) private var appearance
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(Color(nsColor: .controlBackgroundColor).overlay(Color.primary.opacity(appearance == .dark ? 0.055 : 0)).clipShape(shape))
            .overlay(shape.strokeBorder(contrast == .increased ? Color.supportingText : Color(nsColor: .separatorColor),
                                        lineWidth: contrast == .increased ? 1 : 0.6).allowsHitTesting(false))
    }
}

extension View {
    func settingsSurface() -> some View { modifier(SettingsSurface()) }
}

struct NavigationRowStyle: ButtonStyle {
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(hovered && enabled ? 0.065 : 0))
                    .overlay(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0)))
                if selected && contrast == .increased {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary, lineWidth: 1)
                }
            }
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
    }
}
