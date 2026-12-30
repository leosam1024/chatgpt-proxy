import SwiftUI

struct CopyAddressButton: View {
    let value: String
    let label: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(value, forType: .string)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help(copied ? "已复制" : label).accessibilityLabel(copied ? "已复制" : label)
    }
}
