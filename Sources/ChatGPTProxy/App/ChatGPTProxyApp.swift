import SwiftUI

@main
enum ProxyEntry {
    @MainActor static func main() {
        LidTimer.runIfRequested()
        ChatGPTProxyApp.main()
    }
}

struct ChatGPTProxyApp: App {
    @NSApplicationDelegateAdaptor(ProxyAppDelegate.self) private var appDelegate
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .newItem) { }
                CommandGroup(replacing: .appSettings) {
                    Button("设置…") { appDelegate.showPage(.settings) }.keyboardShortcut(",", modifiers: .command)
                }
                CommandGroup(after: .sidebar) {
                    Button("切换侧栏") { appDelegate.model.showsSidebar.toggle() }
                        .keyboardShortcut("s", modifiers: [.control, .command])
                    Divider()
                    ForEach(Array(SettingsPage.allCases.enumerated()), id: \.element) { index, page in
                        Button(page.rawValue) { appDelegate.showPage(page) }
                            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    }
                }
            }
    }
}
