import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    static let proxyToggleGuard = Notification.Name("ChatGPTProxy.toggleGuard")
    static let proxyApplyChatGPT = Notification.Name("ChatGPTProxy.applyChatGPT")
    static let proxyOpenChatGPT = Notification.Name("ChatGPTProxy.openChatGPT")
    static let proxyToggleTaskWake = Notification.Name("ChatGPTProxy.toggleTaskWake")
    static let proxyWindowHidden = Notification.Name("ChatGPTProxy.windowHidden")
    static let proxyWindowShown = Notification.Name("ChatGPTProxy.windowShown")
}

@MainActor
final class ProxyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSPopoverDelegate {
    static weak var shared: ProxyAppDelegate?
    let guardNoticePresenter = GuardNoticePresenter()
    let guardNotifications = GuardSystemNotifications()
    private var noticeSubscription: AnyCancellable?
    private var statusSubscription: AnyCancellable?
    private var completionSubscription: AnyCancellable?
    private var wakeSubscription: AnyCancellable?
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var completionNotice = TaskCompletionNotice()
    let model = ProxyModel()
    private let menu = NSMenu()
    private var styleSubscription: AnyCancellable?
    private var panel: NSPopover?
    private let applyItem = NSMenuItem(title: "启动 ChatGPT", action: #selector(applyChatGPT), keyEquivalent: "")
    private let openItem = NSMenuItem(title: "显示 ChatGPT 窗口", action: #selector(openChatGPT), keyEquivalent: "")
    private let proxyMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleItem = NSMenuItem(title: "启用启动守护", action: #selector(toggleGuard), keyEquivalent: "")
    private let statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let taskStatusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let wakeToggleItem = NSMenuItem(title: "Codex 任务期间保活", action: #selector(toggleTaskWake), keyEquivalent: "")
    private let wakeStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lidItem = NSMenuItem(title: "开盖时保活", action: #selector(toggleLidWake), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "合盖时忽略手动保活", action: #selector(toggleLidPolicy), keyEquivalent: "")
    private let powerItem = NSMenuItem(title: "接电时保活", action: #selector(togglePowerWake), keyEquivalent: "")
    private let globalItem = NSMenuItem(title: "手动保活", action: nil, keyEquivalent: "")
    private let globalStop = NSMenuItem(title: "结束手动保活", action: #selector(stopGlobalWake), keyEquivalent: "")
    var guardEnabled = false
    var taskWakeEnabled = false
    @Published var notifyWhenTasksFinish = false
    var proxyDescription = "" { didSet { proxyMenuItem.title = "代理 · " + proxyDescription } }

    override init() {
        super.init()
        Self.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guardNotifications.refresh()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "network", accessibilityDescription: "ChatGPT Proxy")
        item.button?.toolTip = "ChatGPT Proxy"
        menu.delegate = self
        let show = NSMenuItem(title: "打开设置…", action: #selector(showSettings), keyEquivalent: "")
        show.target = self
        applyItem.target = self
        openItem.target = self
        openItem.isHidden = true
        menu.addItem(applyItem)
        menu.addItem(openItem)
        menu.addItem(show)
        menu.addItem(proxyMenuItem)
        menu.addItem(taskStatusMenuItem)
        wakeToggleItem.target = self
        menu.addItem(wakeToggleItem)
        menu.addItem(wakeStatusItem)
        let durations = NSMenu()
        for duration in WakeDuration.allCases {
            if duration == .today || duration == .untilRestart { durations.addItem(.separator()) }
            let choice = NSMenuItem(title: duration.title, action: #selector(startGlobalWake(_:)), keyEquivalent: "")
            choice.tag = duration.rawValue
            choice.target = self
            durations.addItem(choice)
        }
        globalItem.submenu = durations
        globalStop.target = self
        lidItem.target = self
        pauseItem.target = self
        menu.addItem(lidItem)
        powerItem.target = self
        menu.addItem(powerItem)
        menu.addItem(globalItem)
        menu.addItem(pauseItem)
        menu.addItem(globalStop)
        menu.addItem(.separator())
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 ChatGPT Proxy", action: #selector(quitApplication), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        noticeSubscription = LaunchGuard.shared.exitNotices.sink { [weak self] notice in
            self?.presentGuardNotice(notice)
        }
        let holds = TaskWakeController.shared.$isHolding.combineLatest(PowerWake.shared.$isHolding, LidWake.shared.$isHolding)
        let manual = GlobalWake.shared.$session.combineLatest(LidWake.shared.$closed)
        statusSubscription = LaunchGuard.shared.$status.combineLatest(TaskActivityMonitor.shared.$snapshot, holds, manual).sink { [weak self] status, activity, holds, manual in
            guard let self else { return }
            let sources = WakeSources(session: manual.0, closed: manual.1, lidOpen: holds.2, power: holds.1, task: holds.0)
            let reason = sources.active.map { $0 + "保活中" }
            let holding = reason != nil
            let symbol = holding ? "bolt.shield.fill" : activity.wakeState == .unknown ? "questionmark.circle" : activity.wakeState == .active ? "play.circle.fill" : "network"
            let title = activity.wakeState == .active ? " \(activity.activeCount)" : activity.wakeState == .unknown ? " ?" : ""
            if self.statusItem?.button?.title != title { self.statusItem?.button?.title = title }
            if self.statusItem?.button?.image?.name() != symbol {
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: holding ? "正在保活" : activity.summary)
                image?.setName(symbol)
                self.statusItem?.button?.image = image
            }
            let tip = "ChatGPT Proxy\nCodex · \(activity.summary)\n\(reason ?? (sources.paused ? "合盖已暂停手动保活" : "未保活"))\n\(status)"
            if self.statusItem?.button?.toolTip != tip { self.statusItem?.button?.toolTip = tip }
            let taskTitle = "Codex · " + activity.summary
            if self.taskStatusMenuItem.title != taskTitle { self.taskStatusMenuItem.title = taskTitle }
            if self.taskStatusMenuItem.toolTip != activity.detail { self.taskStatusMenuItem.toolTip = activity.detail }
        }
        completionSubscription = TaskActivityMonitor.shared.$snapshot.combineLatest($notifyWhenTasksFinish.removeDuplicates()).sink { [weak self] activity, enabled in
            guard let self else { return }
            if self.completionNotice.receive(activity.wakeState, enabled: enabled, activeServers: activity.activeServerIDs, liveServers: activity.liveServerIDs) {
                self.guardNotifications.sendTaskCompletion()
            }
        }
        TaskActivityMonitor.shared.start()
        wakeSubscription = TaskWakeController.shared.$status.removeDuplicates().sink { [weak self] status in
            self?.wakeStatusItem.title = status
        }
        model.loadSettings()
        styleSubscription = model.$trayStyle.removeDuplicates().sink { [weak self] style in
            guard let self else { return }
            self.panel?.close()
            self.statusItem?.menu = style == .menu ? self.menu : nil
        }
        let window = makeProxySettingsWindow(model: model, notifications: guardNotifications)
        settingsWindow = window
        window.delegate = self
        window.isReleasedWhenClosed = false
        updateLaunchActions(running: !model.runningChatGPTApplications().isEmpty)
        if model.settingsLoaded && !model.windowVisible {
            NSApp.setActivationPolicy(.accessory)
            // Mount the same observers as a visible launch without showing or focusing the window.
            window.contentView?.layoutSubtreeIfNeeded()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func togglePanel() {
        guard let button = statusItem?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            panel?.close()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
            return
        }
        if panel?.isShown == true { panel?.close(); return }
        let popover = NSPopover()
        popover.delegate = self
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: TrayPanel(model: model) { [weak self] action in
            self?.panel?.close()
            switch action {
            case .apply: self?.applyChatGPT()
            case .open: self?.openChatGPT()
            case .settings: self?.showSettings()
            case .quit: self?.quitApplication()
            }
        })
        panel = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === panel { panel = nil }
    }

    func presentGuardNotice(_ notice: GuardNotice) {
        guardNotifications.send(notice) { [weak self] sent in
            if !sent { self?.guardNoticePresenter.show(notice) }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) { guardNotifications.refresh() }

    func menuWillOpen(_ menu: NSMenu) {
        let wake = GlobalWake.shared
        let lid = LidWake.shared
        globalItem.title = wake.session.map { "手动保活 · " + $0.menuTitle(closed: lid.closed) } ?? "手动保活"
        lidItem.state = model.keepAwakeOnLidOpen ? .on : .off
        lidItem.title = model.keepAwakeOnLidOpen || lid.isHolding ? "开盖时保活 · " + lid.status : "开盖时保活"
        pauseItem.state = model.pauseManualWakeOnLidClose ? .on : .off
        globalStop.isHidden = wake.session == nil
        powerItem.state = model.keepAwakeOnPower ? .on : .off
        powerItem.title = model.keepAwakeOnPower || PowerWake.shared.isHolding ? "接电时保活 · " + PowerWake.shared.status : "接电时保活"
        for choice in globalItem.submenu?.items ?? [] {
            choice.state = !choice.isSeparatorItem && choice.tag == wake.session?.presetSeconds ? .on : .off
        }
        toggleItem.state = guardEnabled ? .on : .off
        wakeToggleItem.state = taskWakeEnabled ? .on : .off
        statusMenuItem.title = LaunchGuard.shared.status + (LaunchGuard.shared.controllerSummary.map { " · 上次检查：" + $0 } ?? "")
    }

    func updateLaunchActions(running: Bool) {
        applyItem.title = running ? "应用并重启 ChatGPT…" : model.idleClientActionTitle
        openItem.isHidden = !running
    }

    @objc private func toggleLidWake() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.keepAwakeOnLidOpen.toggle()
    }

    @objc private func toggleLidPolicy() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.pauseManualWakeOnLidClose.toggle()
    }

    @objc private func togglePowerWake() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.keepAwakeOnPower.toggle()
    }

    @objc private func startGlobalWake(_ sender: NSMenuItem) {
        guard let duration = WakeDuration(rawValue: sender.tag) else { return }
        GlobalWake.shared.select(duration)
        if GlobalWake.shared.error != nil { showSettings() }
    }

    @objc private func stopGlobalWake() {
        GlobalWake.shared.stop()
        if GlobalWake.shared.error != nil { showSettings() }
    }

    @objc private func applyChatGPT() {
        NotificationCenter.default.post(name: .proxyApplyChatGPT, object: nil)
    }

    @objc private func openChatGPT() {
        NotificationCenter.default.post(name: .proxyOpenChatGPT, object: nil)
    }

    @objc func toggleGuard() {
        NotificationCenter.default.post(name: .proxyToggleGuard, object: nil)
    }

    @objc func toggleTaskWake() {
        NotificationCenter.default.post(name: .proxyToggleTaskWake, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        LidWake.shared.stop()
        PowerWake.shared.configure(enabled: false)
        TaskWakeController.shared.stop()
    }

    func showPage(_ page: SettingsPage) {
        model.selectedPage = page
        if settingsWindow?.isKeyWindow != true { showSettings() }
    }

    @objc func showSettings() {
        panel?.close()
        NSApp.setActivationPolicy(.regular)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .proxyWindowShown, object: nil)
    }

    func hideSettings() {
        settingsWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        NotificationCenter.default.post(name: .proxyWindowHidden, object: nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.closeToMenuBar { hideSettings() }
        else { quitApplication() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    @objc private func quitApplication() { NSApp.terminate(nil) }
}

@MainActor
struct TrayPanel: View {
    enum Action { case apply, open, settings, quit }
    @ObservedObject var model: ProxyModel
    @ObservedObject private var activity = TaskActivityMonitor.shared
    @ObservedObject private var power = PowerWake.shared
    @ObservedObject private var lid = LidWake.shared
    @ObservedObject private var wake = TaskWakeController.shared
    @State private var running = false
    let perform: (Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("ChatGPT Proxy").font(.headline)
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(running ? Color.green : .secondary).frame(width: 7, height: 7)
                    Text(running ? "ChatGPT 运行中" : model.idleClientStatus).font(.callout)
                }.fixedSize().accessibilityElement(children: .combine)
            }
            Text(model.installerProxyConfiguration.map(proxyEndpoint(for:)) ?? "代理地址或端口无效")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(Color.supportingText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { perform(.apply) } label: {
                    Label(running ? "应用并重启 ChatGPT…" : model.idleClientActionTitle, systemImage: running ? "arrow.clockwise" : model.installation == nil ? "arrow.down.circle" : "play.fill")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(model.isBusy || model.isWaitingForEnvironmentSync)
                if running { Button("显示窗口") { perform(.open) } }
            }
            trayToggle("启动守护", $model.guardSettings.enabled)
            Divider()
            Text("保活").font(.callout.weight(.semibold)).foregroundStyle(Color.supportingText)
            GlobalWakeMenu()
            trayToggle("合盖时忽略手动保活", $model.pauseManualWakeOnLidClose)
            trayToggle("开盖时保活", $model.keepAwakeOnLidOpen, status: model.keepAwakeOnLidOpen || lid.isHolding ? lid.status : nil)
            trayToggle("接电时保活", $model.keepAwakeOnPower, status: model.keepAwakeOnPower || power.isHolding ? power.status : nil)
            VStack(alignment: .leading, spacing: 4) {
                trayToggle("Codex 任务期间保活", $model.keepAwakeDuringTasks)
                Label(activity.snapshot.summary, systemImage: wake.isHolding ? "bolt.fill" : "terminal")
                    .font(.callout).foregroundStyle(Color.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button { perform(.settings) } label: { Label("打开设置…", systemImage: "gearshape") }
                Spacer()
                Button("退出") { perform(.quit) }
            }
        }
        .padding(16).frame(width: 360)
        // A status-item popover is interactive even when the foreground app owns the key window.
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.appearsActive, true)
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { _ in
            running = !model.runningChatGPTApplications().isEmpty
        }
        .onChange(of: model.installation?.applicationURL) { _ in
            running = !model.runningChatGPTApplications().isEmpty
        }
    }

    private func trayToggle(_ title: String, _ enabled: Binding<Bool>, status: String? = nil) -> some View {
        let editable = model.settingsLoaded && model.settingsStorageError == nil
        let track = enabled.wrappedValue ? Color.accentColor : Color.primary.opacity(0.12)
        return HStack(spacing: 10) {
            Button { enabled.wrappedValue.toggle() } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let status {
                        Text(status).font(.callout).foregroundStyle(Color.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
            Toggle(title, isOn: enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .background(Capsule().fill(editable ? track : .clear))
                .accessibilityLabel(Text(title)).accessibilityHint(Text(status ?? ""))
        }
        .disabled(!editable)
    }
}
