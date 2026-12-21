import SwiftUI

enum SettingsPage: String, CaseIterable {
    case connection = "代理与连通性"
    case bypass = "跳过代理"
    case protection = "守护与保活"
    case tools = "工具"

    var icon: String {
        switch self {
        case .connection: return "network"
        case .bypass: return "arrow.triangle.branch"
        case .protection: return "shield.lefthalf.filled"
        case .tools: return "wrench.and.screwdriver"
        }
    }
}

private struct NavigationRowStyle: ButtonStyle {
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
    static let supportingText = Color.primary.opacity(0.76)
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
    @State private var running = false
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
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { _ in
            running = !model.runningChatGPTApplications().isEmpty
        }
        .onChange(of: model.installation?.applicationURL) { _ in
            running = !model.runningChatGPTApplications().isEmpty
            ProxyAppDelegate.shared?.updateLaunchActions(running: running)
        }
        .onChange(of: running) { ProxyAppDelegate.shared?.updateLaunchActions(running: $0) }
        .onReceive(NotificationCenter.default.publisher(for: .proxyApplyChatGPT)) { _ in launch() }
        .onReceive(NotificationCenter.default.publisher(for: .proxyOpenChatGPT)) { _ in openExistingWindow() }
        .onReceive(model.configurationWatcher.$revision.dropFirst()) { _ in
            model.refreshConfigurationBackup()
            model.reloadSettingsFromDisk()
            model.refreshProviderAfterExternalChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .proxyToggleGuard)) { _ in
            guard model.settingsLoaded, model.settingsStorageError == nil else { return }
            model.guardSettings.enabled.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .proxyToggleTaskWake)) { _ in
            guard model.settingsLoaded, model.settingsStorageError == nil else { return }
            model.keepAwakeDuringTasks.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .proxyWindowHidden)) { _ in
            model.hideWindow()
        }
        .onReceive(NotificationCenter.default.publisher(for: .proxyWindowShown)) { _ in
            model.showWindow()
        }
        .alert(alertTitle, isPresented: alertIsPresented) {
            switch model.pendingAlert {
            case let .restartChatGPT(applications):
                Button("仅打开现有窗口", action: openExistingWindow)
                Button("应用并重启", role: .destructive) {
                    Task { await model.restartAndLaunch(applications) }
                }
                Button("取消", role: .cancel) { }
            case .proxyUnavailable:
                Button("取消", role: .cancel) { }
                Button("重新检测官网") {
                    model.pendingAlert = nil
                    model.connectivityCache.invalidate()
                    model.startNetworkOperation { await model.prepareToLaunch() }
                }
                Button("忽略检测并启动", role: .destructive) {
                    model.pendingAlert = nil
                    // Present a possible restart alert after SwiftUI dismisses this alert.
                    Task { @MainActor in await model.continueLaunchAfterProxyCheck() }
                }
            case .importConfiguration:
                Button("取消", role: .cancel) { model.pendingConfigurationImport = nil }
                Button("导入并应用") { model.importConfiguration() }
            case .restoreBackup:
                Button("取消", role: .cancel) { }
                Button("还原备份", role: .destructive) { model.restoreConfigurationBackup() }
            case .reloadConfiguration:
                Button("取消", role: .cancel) { }
                Button("载入磁盘配置", role: .destructive) { model.reloadSettingsFromDisk(discardingEdits: true) }
            case .enableVergeController:
                Button("取消", role: .cancel) { model.pendingVergeConfiguration = nil }
                Button("备份并启用本机控制接口") { model.enableVergeController() }
            case let .forceTerminateChatGPT(applications):
                Button("取消", role: .cancel) { }
                Button("强制退出并重启", role: .destructive) {
                    Task { await model.restartAndLaunch(applications, force: true) }
                }
            case nil:
                Button("好", role: .cancel) { }
            }
        } message: {
            Text(alertMessage)
        }
        .sheet(item: $model.pendingReset) { plan in
            ProxyResetSheet(model: model, plan: plan)
        }
        .sheet(isPresented: $model.showsInstaller) {
            ChatGPTInstallerView(proxyConfiguration: model.installerProxyConfiguration) {
                model.showsInstaller = false
                model.installation = discoverChatGPTInstallation()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.installation = discoverChatGPTInstallation()
            loginStartup.refresh()
            model.checkServicesAutomaticallyIfDue()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            model.cancelNetworkOperation()
            model.connectivityCache.invalidate()
            model.automaticServiceSchedule.requestNow()
            model.checkServicesAutomaticallyIfDue()
        }
        .onChange(of: model.selectedPage) { page in
            if page == .tools { model.refreshConfigurationBackup() }
        }
        .onChange(of: model.proxyHost) { _ in model.synchronizeProxyIdentity() }
        .onChange(of: model.proxyPort) { _ in model.synchronizeProxyIdentity() }
        .onChange(of: model.currentSettings) { _ in model.persistCurrentSettings() }
        .onChange(of: model.defersServiceChecks) { _ in model.scheduleNextServiceCheck() }
        .onChange(of: model.isCheckingNetwork) { checking in
            if !checking, model.pendingProviderRefresh { model.refreshProviderAfterExternalChange() }
        }
        .onChange(of: model.isLaunching) { launching in
            if !launching, model.pendingProviderRefresh { model.refreshProviderAfterExternalChange() }
        }
        .onDisappear { model.hideWindow() }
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
            SidebarStatus(model: model, running: running, sources: wakeSources, guardDetail: launchMonitor.status) {
                model.selectedPage = .protection
            }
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
        if model.selectedPage == .bypass {
            BypassRules(model: model)
        } else {
            VStack(spacing: 12) {
                if model.selectedPage == .connection {
                    connectionSummary
                } else if model.selectedPage == .protection {
                    protectionSummary
                }
                GeometryReader { area in
                    ScrollView {
                        Group {
                            switch model.selectedPage {
                            case .connection: connectionPage(size: area.size)
                            case .protection: protectionPage
                            case .tools: toolsPage
                            case .bypass: EmptyView()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }.id(model.selectedPage)
            }
        }
    }

    private var clientActions: some View {
        HStack(spacing: 10) {
            if running && !model.isLaunching {
                Button("显示窗口", action: openExistingWindow)
                    .help("只显示正在运行的 ChatGPT，不应用新配置")
                    .accessibilityLabel("显示 ChatGPT 窗口")
            }
            Button(action: launch) {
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
            if model.isCheckingNetwork && !model.isAutomaticServiceCheck {
                ProgressView().controlSize(.small)
                Text(model.isProbingPorts ? "正在探测代理端口…" : "正在检测服务…").font(.callout)
                Button("取消检测") { model.cancelNetworkOperation(reportStatus: true) }.controlSize(.small)
            } else if !model.statusMessage.isEmpty {
                Image(systemName: model.statusIsError ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(model.statusIsError ? Color.orange : Color.supportingText)
                Text(model.statusMessage).font(.callout).lineLimit(2).textSelection(.enabled)
                    .help(model.statusMessage).layoutPriority(-1)
            }
            Spacer(minLength: 0)
            if let proxy = model.installerProxyConfiguration {
                let endpoint = proxyEndpoint(for: proxy)
                Text(verbatim: endpoint)
                    .font(.callout.monospacedDigit()).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Color.supportingText)
                    .frame(maxWidth: 190).fixedSize()
                    .padding(.trailing, 6)
                    .help("当前配置的代理地址：" + endpoint)
                    .accessibilityLabel("当前配置的代理地址：" + endpoint)
            }
            clientActions
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    private func openExistingWindow() {
        model.runningChatGPTApplications().first?.activate(options: [.activateIgnoringOtherApps])
    }

    private func launch() {
        guard !model.isBusy, !model.isWaitingForEnvironmentSync, !model.hasPendingDialog else {
            ProxyAppDelegate.shared?.showSettings()
            return
        }
        if model.installation == nil {
            ProxyAppDelegate.shared?.showSettings()
            model.showsInstaller = true
            return
        }
        model.startNetworkOperation {
            await model.prepareToLaunch()
            if !model.windowVisible && (model.pendingAlert != nil || model.statusIsError) {
                ProxyAppDelegate.shared?.showSettings()
            }
        }
    }

    private var alertIsPresented: Binding<Bool> {
        Binding(
            get: { model.pendingAlert != nil },
            set: { isPresented in
                if !isPresented {
                    model.pendingAlert = nil
                }
            }
        )
    }

    private var alertTitle: String {
        switch model.pendingAlert {
        case .restartChatGPT: return "应用当前代理并重启 ChatGPT？"
        case .proxyUnavailable: return "官网连通性检查未通过"
        case .forceTerminateChatGPT: return "ChatGPT 无法正常退出"
        case .importConfiguration: return "导入代理配置？"
        case .restoreBackup: return "还原本机配置备份？"
        case .reloadConfiguration: return "重新载入磁盘配置？"
        case .enableVergeController: return "启用 Clash Verge 本机控制接口？"
        case nil: return "ChatGPT Proxy"
        }
    }

    private func restartScope(_ applications: [NSRunningApplication]) -> String {
        let remaining = applications.filter { !$0.isTerminated }
        guard remaining.count > 1 || remaining.first?.bundleURL?.standardizedFileURL != model.installation?.applicationURL.standardizedFileURL else { return "" }
        let paths = remaining.map { $0.bundleURL?.path ?? "PID \($0.processIdentifier)" }.joined(separator: "\n")
        return paths.isEmpty ? "" : "将退出以下 \(remaining.count) 个 ChatGPT 实例：\n\(paths)\n"
    }

    private var alertMessage: String {
        switch model.pendingAlert {
        case let .restartChatGPT(applications):
            let count = TaskActivityMonitor.shared.snapshot.desktopActiveCount
            let warning = count > 0 ? "检测到 \(count) 个桌面任务正在运行，重启可能中断任务。\n" : ""
            let endpoint = model.installerProxyConfiguration.map(proxyEndpoint(for:)) ?? "代理配置无效"
            return warning + restartScope(applications) + "代理：\(endpoint) · 跳过 \(model.bypassEntries.count) 条规则\n仅打开现有窗口不会应用新配置。"
        case let .proxyUnavailable(host, port):
            return "通过 \(host):\(port) 访问 ChatGPT 官网的检测未通过。请确认代理软件已启动且网络正常；可重测官网，或忽略检测继续启动。"
        case .importConfiguration:
            return model.configurationImportSummary + "\n将替换代理与跳过规则，保留本机 Secret 和各项自动行为开关。当前配置会先备份；已开启自动同步时也会更新 .env。"
        case .restoreBackup:
            return "将用备份替换完整的本机配置，包括代理、跳过规则、Secret、守护和保活设置。当前配置会先备份，可再次还原以撤销。若备份中开启了自动同步，代理配置变化时会更新 Codex .env。"
        case .reloadConfiguration:
            return "放弃当前尚未保存的修改，载入磁盘配置。有效配置会立即应用到启动守护和保活设置；已开启自动同步时也会更新 .env。"
        case .enableVergeController:
            return "请先从 Clash Verge 菜单完全退出。确认后备份 config.yaml 和 verge.yaml，仅启用回环控制接口；缺少 Secret 或仍使用默认密码时生成 256 位随机 Secret，已有有效密码保持不变。\n不会开启 TUN、修改代理线路或自动重启。完成后请重新打开 Clash Verge，再点击“检查 TUN”。"
        case let .forceTerminateChatGPT(applications):
            return restartScope(applications) + "ChatGPT 在 10 秒内未退出。强制退出后将用当前代理重启，未保存的内容可能丢失。"
        case nil:
            return ""
        }
    }

}

@MainActor
private struct SidebarStatus: View {
    @ObservedObject private var taskActivity = TaskActivityMonitor.shared
    @ObservedObject var model: ProxyModel
    let running: Bool
    let sources: WakeSources
    let guardDetail: String
    let showProtection: () -> Void

    var body: some View {
        let activity = taskActivity.snapshot
        let active = sources.active
        let guarding = model.guardSettings.enabled
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("运行状态").font(.callout.weight(.semibold)).foregroundStyle(Color.supportingText)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { taskActivity.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).accessibilityLabel("刷新 Codex 任务")
                .help("刷新 Codex 任务 · 上次检查：" + (activity.observedAt?.formatted(date: .omitted, time: .standard) ?? "尚未检查"))
            }
            .padding(.horizontal, 10).padding(.bottom, 3)

            row("ChatGPT", clientStatus, active: running)
                .padding(.horizontal, 10).help(model.installationSummary)
            row("Codex", taskStatus(activity), active: activity.wakeState == .active)
                .padding(.horizontal, 10).help(activity.summary + "\n" + activity.detail)
            Button(action: showProtection) {
                row("系统保活", active == nil ? inactiveWakeStatus : "已生效", active: active != nil)
            }
            .buttonStyle(NavigationRowStyle())
            .help(active.map { "当前生效：" + $0 } ?? "查看保活设置")
            Button(action: showProtection) {
                row("启动守护", guarding ? "已开启" : "已关闭", active: guarding)
            }
            .buttonStyle(NavigationRowStyle()).help(guardDetail)
        }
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
        return model.keepAwakeDuringTasks || model.keepAwakeOnPower || model.keepAwakeOnLidOpen ? "待命中" : "已关闭"
    }
}
