import SwiftUI

struct SettingsSection<Content: View>: View {
    let title: String
    let symbol: String
    var status: String? = nil
    var spacing: CGFloat = 10
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: 8) {
                SectionHeading(title: title, symbol: symbol)
                if let status {
                    Spacer()
                    Text(status).font(.callout).foregroundStyle(Color.supportingText)
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .settingsSurface()
    }
}

struct PreferenceRow: View {
    let title: String
    let detail: String
    var active = false
    @Binding var enabled: Bool
    @Environment(\.isEnabled) private var interactive
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                enabled.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fontWeight(.medium)
                    if !detail.isEmpty {
                        HStack(spacing: 5) {
                            if active {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                            }
                            Text(detail).note()
                        }
                    }
                }
                .padding(4).padding(.trailing, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityHidden(true)
            Toggle(title, isOn: $enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel(title).accessibilityHint(detail)
        }
        .background(RoundedRectangle(cornerRadius: 7).fill(hovered && interactive ? Color.accentColor.opacity(0.09) : .clear))
        .onHover { hovered = $0 }
        .padding(.leading, -4).padding(.vertical, -4)
    }
}

extension Text {
    func note() -> some View {
        font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
    }
}
