import AppKit
import SwiftUI

@MainActor
final class GuardNoticePresenter {
    private var window: NSPanel?

    func show(_ notice: GuardNotice) {
        window?.orderOut(nil)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "ChatGPT Proxy · 启动守护"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: GuardNoticeView(notice: notice) { [weak panel] in panel?.orderOut(nil) })
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - 16))
        }
        window = panel
        panel.orderFrontRegardless()
        if notice.kind == .restarted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak panel] in panel?.orderOut(nil) }
        }
    }
}

private struct GuardNoticeView: View {
    let notice: GuardNotice
    let dismiss: () -> Void

    @ViewBuilder private var icon: some View {
        switch notice.kind {
        case .restarted: Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
        case .attention: Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
        case .preview: Image(systemName: "bell.fill").foregroundStyle(Color.accentColor)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon.font(.title2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(notice.title).font(.headline)
                Text(notice.message).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("查看启动守护") {
                        dismiss()
                        ProxyAppDelegate.shared?.showPage(.protection)
                    }
                    Spacer()
                    Button("知道了", action: dismiss).keyboardShortcut(.defaultAction)
                }.padding(.top, 4)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}
