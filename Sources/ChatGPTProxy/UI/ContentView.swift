import SwiftUI

enum SettingsPage: String, CaseIterable {
    case monitor = "运行监控"
    case proxy = "代理配置"
    case protection = "守护与保活"
    case settings = "设置"

    var icon: String {
        switch self {
        case .monitor: return "chart.bar.xaxis"
        case .proxy: return "network"
        case .protection: return "shield.lefthalf.filled"
        case .settings: return "gearshape"
        }
    }
}

@MainActor
func makeProxySettingsWindow(model: ProxyModel, notifications: GuardSystemNotifications) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.toolbarStyle = .unifiedCompact
    window.title = model.selectedPage.rawValue
    let content = ContentView(model: model, loginStartup: model.loginStartup, notifications: notifications)
        .frame(minWidth: 980, minHeight: 660)
    window.contentView = NSHostingView(rootView: content)
    window.center()
    window.setFrameAutosaveName("ChatGPTProxy.Settings")
    return window
}

@MainActor
struct ContentView: View {
    @ObservedObject var model: ProxyModel
    @StateObject var cliUpdater = CodexCLIUpdater()
    @ObservedObject var launchMonitor = LaunchGuard.shared
    @ObservedObject var lidWake = LidWake.shared
    @ObservedObject var powerWake = PowerWake.shared
    @ObservedObject var globalWake = GlobalWake.shared
    @ObservedObject var taskWake = TaskWakeController.shared

    @ObservedObject var loginStartup: LoginStartup
    @ObservedObject var notifications: GuardSystemNotifications
    @AppStorage("codexMenuMetric") var menuMetric = "icon"
    @AppStorage("codexAttentionAlerts") var attentionAlerts = false
    @AppStorage("codexInactivityAlerts") var inactivityAlerts = false
    @AppStorage("codexToolFailureAlerts") var toolFailureAlerts = false
    private var running: Bool { model.clientIsRunning }
    @Environment(\.colorScheme) private var appearance

    var body: some View {
        HStack(spacing: 0) {
            if model.showsSidebar {
                sidebar
                Divider()
            }
            VStack(spacing: 0) {
                if let error = model.settingsStorageError {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("配置已暂停写入：" + error).lineLimit(2).help(error)
                        Spacer()
                        Button("重新载入磁盘配置") { model.pendingAlert = .reloadConfiguration }
                    }
                    .padding(12).background(Color.orange.opacity(0.10))
                }
                pageContent
                    .frame(maxWidth: 1180, maxHeight: .infinity, alignment: .top)
                    .padding(16)
                    .frame(maxWidth: .infinity)
                    .background(Color.primary.opacity(appearance == .dark ? 0 : 0.028))
                Divider()
                actionBar
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(model.selectedPage.rawValue)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.showsSidebar.toggle() } label: {
                    Image(systemName: "sidebar.left")
                }
                .accessibilityLabel(model.showsSidebar ? "隐藏侧栏" : "显示侧栏")
                .help(model.showsSidebar ? "隐藏侧栏（⌃⌘S）" : "显示侧栏（⌃⌘S）")
            }
        }
        .modifier(SettingsDialogs(model: model))
        .onChange(of: model.selectedPage) { page in
            if page != .monitor && model.inspectedService != nil { model.inspectedService = nil }
            if page == .settings { model.refreshConfigurationBackup() }
        }
    }

    var wakeSources: WakeSources {
        WakeSources(session: globalWake.session, closed: lidWake.closed, lidOpen: lidWake.isHolding, power: powerWake.isHolding, task: taskWake.isHolding)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(SettingsPage.allCases.enumerated()), id: \.element) { index, page in
                let selected = model.selectedPage == page
                Button { model.selectedPage = page } label: {
                    HStack(spacing: 9) {
                        Image(systemName: page.icon).frame(width: 18)
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                        Text(page.rawValue).fontWeight(selected ? .semibold : .regular)
                    }
                }
                .buttonStyle(NavigationRowStyle(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("\(page.rawValue)  ⌘\(index + 1)")
            }
            Divider().padding(.horizontal, 10).padding(.vertical, 12)
            SidebarStatus(model: model, running: running, sources: wakeSources, guardDetail: launchMonitor.status)
            Spacer(minLength: 10)
            Divider().padding(.horizontal, 10).padding(.vertical, 7)
            Link(destination: URL(string: chatGPTWebsiteURL)!) {
                sidebarAction("打开网页版", symbol: "safari", external: true)
            }.buttonStyle(NavigationRowStyle()).accessibilityLabel("ChatGPT 网页版").help("通过默认浏览器打开 ChatGPT")
            Button(action: model.openCodexDirectory) {
                sidebarAction("Codex 目录", symbol: "folder", external: true)
            }.buttonStyle(NavigationRowStyle()).accessibilityLabel("打开 Codex 目录")
                .help("在 Finder 中打开 \(model.displayCodexHomePath)")
            Button { ProxyAppDelegate.shared?.hideSettings() } label: {
                sidebarAction("收起到菜单栏", symbol: "menubar.arrow.up.rectangle")
            }.buttonStyle(NavigationRowStyle())
        }
        .padding(.horizontal, 10).padding(.vertical, 16)
        .frame(width: 176)
        .background(Color.primary.opacity(0.045))
    }

    private func sidebarAction(_ title: String, symbol: String, external: Bool = false) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
            if external {
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch model.selectedPage {
        case .proxy:
            proxyPage
        case .monitor:
            if model.windowVisible {
                GeometryReader { area in
                    ScrollView {
                        CodexMonitorPage(model: model, notifications: notifications, availableHeight: area.size.height)
                    }
                }
            }
        case .protection, .settings:
            VStack(spacing: 12) {
                if model.selectedPage == .protection { protectionSummary }
                ScrollView {
                    if model.selectedPage == .protection { protectionPage }
                    else { settingsPage }
                }.id(model.selectedPage)
            }
        }
    }

    private var clientActions: some View {
        HStack(spacing: 10) {
            if running && !model.isLaunching {
                Button("显示 ChatGPT", action: model.openExistingWindow)
                    .help("只显示正在运行的 ChatGPT，不应用新配置")
                    .accessibilityLabel("显示 ChatGPT 窗口")
            }
            Button(action: model.requestLaunch) {
                Label(model.isLaunching ? (running ? "正在重启…" : "正在启动…") : running ? "应用并重启 ChatGPT…" : model.idleClientActionTitle,
                      systemImage: running ? "arrow.clockwise" : model.installation == nil ? "arrow.down.circle" : "play.fill")
                    .font(.body.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.isBusy || model.isWaitingForEnvironmentSync)
            .help(running ? "使用当前代理重启 ChatGPT，退出前会请你确认（⇧⌘R）" : model.installation == nil ? "打开 ChatGPT 下载窗口" : "使用当前代理启动 ChatGPT（⇧⌘R）")
        }
        .controlSize(.large)
        .fixedSize()
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            if model.isCheckingNetwork {
                ProgressView().controlSize(.small)
                Text(model.isProbingPorts ? "正在探测代理端口…" : model.isCheckingExitIP ? "正在检测服务和出口 IP…" : "正在检测服务…").font(.callout)
                Button("取消检测") { model.cancelNetworkOperation(reportStatus: true) }.controlSize(.small)
            } else if !model.statusMessage.isEmpty {
                Image(systemName: model.statusIsError ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(model.statusIsError ? Color.orange : Color.supportingText)
                Text(model.statusMessage).font(.callout).lineLimit(2).textSelection(.enabled)
                    .help(model.statusMessage).layoutPriority(-1)
            }
            Spacer(minLength: 0)
            proxyIndicator
            clientActions
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    private var proxyIndicator: some View {
        let endpoint = model.endpointConfiguration.map(proxyEndpoint(for:))
        return Button { model.selectedPage = .proxy } label: {
            HStack(spacing: 6) {
                Text(verbatim: endpoint ?? "检查代理配置")
                    .font(.callout.monospacedDigit()).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 176, alignment: .trailing).fixedSize()
                if let endpoint, running && !model.isLaunching {
                    let state = ProxyApplicationState(arguments: model.clientArguments, endpoint: endpoint, bypass: model.preferences.bypassEntries)
                    Label(state.rawValue, systemImage: state.symbol)
                        .foregroundStyle(state == .pending ? Color.orange : Color.supportingText)
                        .font(.callout).fixedSize()
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.borderless)
        .help("查看代理配置。应用状态仅对比当前 ChatGPT 的代理和跳过规则启动参数。")
    }
}

@MainActor
private struct SidebarStatus: View {
    @State private var activity = TaskActivityMonitor.shared.snapshot
    @ObservedObject var model: ProxyModel
    let running: Bool
    let sources: WakeSources
    let guardDetail: String

    var body: some View {
        let active = sources.active
        let guarding = model.preferences.guardSettings.enabled
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("运行状态").font(.callout.weight(.semibold)).foregroundStyle(Color.supportingText)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { TaskActivityMonitor.shared.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).accessibilityLabel("刷新 Codex 任务")
                .help("刷新 Codex 任务 · 上次进程检查：" + (activity.observedAt?.formatted(date: .omitted, time: .standard) ?? "尚未检查"))
            }
            .padding(.horizontal, 10).padding(.bottom, 3)

            Button { model.selectedPage = .settings } label: {
                row("ChatGPT", clientStatus, active: running)
            }.buttonStyle(NavigationRowStyle()).help(model.installationSummary + "\n查看客户端与命令行")
            Button { model.selectedPage = .monitor } label: {
                row("Codex", taskStatus(activity), active: activity.wakeState == .active)
            }.buttonStyle(NavigationRowStyle()).help(activity.summary + "\n" + activity.detail + "\n查看运行监控")
            Button { model.selectedPage = .protection } label: {
                row("系统保活", active == nil ? inactiveWakeStatus : "已生效", active: active != nil)
            }
            .buttonStyle(NavigationRowStyle())
            .help(active.map { "当前生效：" + $0 } ?? "查看保活设置")
            Button { model.selectedPage = .protection } label: {
                row("启动守护", guarding ? "已开启" : "已关闭", active: guarding)
            }
            .buttonStyle(NavigationRowStyle()).help(guardDetail)
        }
        .onReceive(TaskActivityMonitor.shared.$snapshot) { activity = $0 }
    }

    private func row(_ title: String, _ value: String, active: Bool) -> some View {
        HStack(spacing: 0) {
            Circle().fill(active ? Color.green : .secondary).frame(width: 6, height: 6)
                .padding(.trailing, 8).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 8)
            Text(value).font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
        }
        .lineLimit(1).frame(maxWidth: .infinity, minHeight: 34)
        .accessibilityElement(children: .combine)
    }

    private var clientStatus: String {
        if running { return "运行中" }
        guard let installation = model.installation else { return "未安装" }
        return installation.canLaunch ? "未启动" : "不可用"
    }

    private func taskStatus(_ activity: TaskActivitySnapshot) -> String {
        switch activity.wakeState {
        case .active: return "\(activity.activeCount) 项任务"
        case .finished: return "已结束"
        case .notRunning: return "未运行"
        case .unknown: return "未知"
        }
    }

    private var inactiveWakeStatus: String {
        if sources.paused { return "已暂停" }
        return model.preferences.keepAwakeDuringTasks || model.preferences.keepAwakeOnPower || model.preferences.keepAwakeOnLidOpen ? "待命中" : "已关闭"
    }
}
