import AppKit
import Combine
import SwiftUI

@MainActor
final class ProxyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSPopoverDelegate {
    static weak var shared: ProxyAppDelegate?
    let guardNoticePresenter = GuardNoticePresenter()
    let guardNotifications = GuardSystemNotifications()
    private var noticeSubscription: AnyCancellable?
    private var statusSubscription: AnyCancellable?
    private var metricSubscription: AnyCancellable?
    private var monitoringBindings = Set<AnyCancellable>()
    private var completionSubscription: AnyCancellable?
    private var wakeSubscription: AnyCancellable?
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var completionNotice = TaskCompletionNotice()
    private var attentionNotice = TaskAttentionNotice()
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
    private let quotaMenuItem = NSMenuItem(title: "", action: #selector(showMonitor), keyEquivalent: "")
    private let wakeToggleItem = NSMenuItem(title: "Codex 任务期间保活", action: #selector(toggleTaskWake), keyEquivalent: "")
    private let wakeStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lidItem = NSMenuItem(title: "开盖时保活", action: #selector(toggleLidWake), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "合盖时忽略手动保活", action: #selector(toggleLidPolicy), keyEquivalent: "")
    private let powerItem = NSMenuItem(title: "接电时保活", action: #selector(togglePowerWake), keyEquivalent: "")
    private let globalItem = NSMenuItem(title: "手动保活", action: nil, keyEquivalent: "")
    private let globalStop = NSMenuItem(title: "结束手动保活", action: #selector(stopGlobalWake), keyEquivalent: "")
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
        let show = NSMenuItem(title: "打开 Proxy 主窗口", action: #selector(showSettings), keyEquivalent: "")
        show.target = self
        applyItem.target = self
        openItem.target = self
        openItem.isHidden = true
        menu.addItem(applyItem)
        menu.addItem(openItem)
        menu.addItem(show)
        proxyMenuItem.action = #selector(showProxy)
        proxyMenuItem.target = self
        menu.addItem(proxyMenuItem)
        taskStatusMenuItem.action = #selector(showMonitor)
        taskStatusMenuItem.target = self
        menu.addItem(taskStatusMenuItem)
        quotaMenuItem.isHidden = true
        quotaMenuItem.target = self
        menu.addItem(quotaMenuItem)
        wakeToggleItem.target = self
        menu.addItem(wakeToggleItem)
        wakeStatusItem.target = self
        wakeStatusItem.action = #selector(showProtection)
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
        statusMenuItem.target = self
        statusMenuItem.action = #selector(showProtection)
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
            if self.statusItem?.button?.image?.name() != symbol {
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: holding ? "正在保活" : activity.summary)
                image?.setName(symbol)
                self.statusItem?.button?.image = image
            }
            let tip = "ChatGPT Proxy\nCodex · \(activity.summary)\n\(reason ?? (sources.paused ? "合盖已暂停手动保活" : "未保活"))\n\(status)"
            if self.statusItem?.button?.toolTip != tip { self.statusItem?.button?.toolTip = tip }
            if self.taskStatusMenuItem.toolTip != activity.detail { self.taskStatusMenuItem.toolTip = activity.detail }
            let wakeTitle = reason ?? (sources.paused ? "手动保活已暂停" : "系统可自动休眠")
            if self.wakeStatusItem.title != wakeTitle { self.wakeStatusItem.title = wakeTitle }
        }
        struct MenuPreferences: Equatable {
            let mode = UserDefaults.standard.string(forKey: "codexMenuMetric") ?? "icon"
            let alerts = UserDefaults.standard.bool(forKey: "codexLowQuotaAlerts")
            let attention = UserDefaults.standard.bool(forKey: "codexAttentionAlerts")
            let failures = UserDefaults.standard.bool(forKey: "codexToolFailureAlerts")
            let lightweight = UserDefaults.standard.object(forKey: "codexLightMonitoring") as? Bool ?? true
        }
        let preferences = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in MenuPreferences() }.prepend(MenuPreferences()).removeDuplicates().receive(on: DispatchQueue.main)
        preferences.combineLatest(model.$windowVisible, model.$selectedPage)
            .sink { preferences, visible, page in
                TaskActivityMonitor.shared.configure(lightweight: preferences.lightweight, displaysSpeed: preferences.mode == "speed" || (visible && page == .monitor))
            }.store(in: &monitoringBindings)
        let options = preferences.combineLatest(CodexLoginQuota.shared.$reading, guardNotifications.$authorized.removeDuplicates())
        metricSubscription = TaskActivityMonitor.shared.$metrics.combineLatest(TaskActivityMonitor.shared.$snapshot, model.$provider, options)
            .sink { [weak self] metrics, activity, provider, options in
                let (preferences, login, authorized) = options
                guard let self else { return }
                if authorized, let summary = self.attentionNotice.receive(tasks: metrics.tasks, activity: activity, prompts: preferences.attention, failures: preferences.failures) {
                    self.guardNotifications.sendTaskAttention(summary)
                }
                let providerWindows = metrics.currentQuotas(provider: provider)
                let missing = providerWindows.isEmpty
                if missing && (preferences.alerts || preferences.mode == "quota" || self.panel?.isShown == true || (self.model.windowVisible && self.model.selectedPage == .monitor)) {
                    CodexLoginQuota.shared.refresh()
                }
                var title = metrics.menuTitle(mode: preferences.mode, activity: activity, provider: provider)
                let account = login.windows.activeWindows(at: Date())
                if missing && preferences.mode == "quota" && activity.wakeState == .active, let used = account.map(\.usedPercent).max() {
                    title = String(format: login.failed ? " 上次 %.0f%%" : " 账号 %.0f%%", max(0, 100 - used))
                }
                if self.statusItem?.button?.title != title { self.statusItem?.button?.title = title }
                let speed = metrics.menuTitle(mode: "speed", activity: activity, provider: provider)
                let taskTitle = "Codex · " + activity.summary + (speed.isEmpty ? "" : " ·" + speed)
                if self.taskStatusMenuItem.title != taskTitle { self.taskStatusMenuItem.title = taskTitle }
                let quota = metrics.quotaSummary(provider: provider, login: login) ?? ""
                if self.quotaMenuItem.title != quota {
                    self.quotaMenuItem.title = quota
                    self.quotaMenuItem.isHidden = quota.isEmpty
                }
                if preferences.alerts && !(missing && login.failed) {
                    self.guardNotifications.checkQuota(missing ? account : providerWindows)
                }
            }
        completionSubscription = TaskActivityMonitor.shared.$snapshot.combineLatest(model.$preferences.map(\.notifyWhenTasksFinish).removeDuplicates()).sink { [weak self] activity, enabled in
            guard let self else { return }
            if self.completionNotice.receive(activity.wakeState, enabled: enabled, activeServers: activity.activeServerIDs, liveServers: activity.liveServerIDs) {
                self.guardNotifications.sendTaskCompletion()
            }
        }
        TaskActivityMonitor.shared.start()
        wakeSubscription = TaskWakeController.shared.$status.removeDuplicates().sink { [weak self] status in
            self?.wakeStatusItem.toolTip = status
        }
        model.loadSettings()
        model.startNetworkMonitoring()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.model.suspendNetworkChecksForSleep() }.store(in: &monitoringBindings)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.model.resumeNetworkChecksAfterWake() }.store(in: &monitoringBindings)
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { _ in TaskActivityMonitor.shared.refresh(forceProcesses: false) }.store(in: &monitoringBindings)
        styleSubscription = model.$preferences.map(\.trayStyle).removeDuplicates().sink { [weak self] style in
            guard let self else { return }
            self.panel?.close()
            self.statusItem?.menu = style == .menu ? self.menu : nil
        }
        NSWorkspace.shared.publisher(for: \.runningApplications)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.model.refreshClients() }.store(in: &monitoringBindings)

        if model.settingsLoaded && !model.windowVisible {
            NSApp.setActivationPolicy(.accessory)
        } else {
            model.windowVisible = true
            mainWindow().makeKeyAndOrderFront(nil)
        }
    }

    private func mainWindow() -> NSWindow {
        if let settingsWindow { return settingsWindow }
        let window = makeProxySettingsWindow(model: model, notifications: guardNotifications)
        window.delegate = self
        window.isReleasedWhenClosed = false
        settingsWindow = window
        return window
    }

    @objc private func togglePanel() {
        guard let button = statusItem?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            panel?.close()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
            return
        }
        if panel?.isShown == true { panel?.close(); return }
        TaskActivityMonitor.shared.refresh()
        let popover = NSPopover()
        popover.delegate = self
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: TrayPanel(model: model) { [weak self] action in
            self?.panel?.close()
            switch action {
            case .apply: self?.applyChatGPT()
            case .open: self?.openChatGPT()
            case .mainWindow: self?.showSettings()
            case .quit: self?.quitApplication()
            }
        })
        panel = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        TaskActivityMonitor.shared.panelVisible = popover.isShown
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === panel {
            panel = nil
            TaskActivityMonitor.shared.panelVisible = false
        }
    }

    func presentGuardNotice(_ notice: GuardNotice) {
        guardNotifications.send(notice) { [weak self] sent in
            if !sent { self?.guardNoticePresenter.show(notice) }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guardNotifications.refresh()
        guard model.windowVisible else { return }
        model.installation = discoverChatGPTInstallation()
        model.loginStartup.refresh()
        model.checkServicesAutomaticallyIfDue()
    }

    func menuWillOpen(_ menu: NSMenu) {
        applyItem.title = model.clientIsRunning ? "应用并重启 ChatGPT…" : model.idleClientActionTitle
        openItem.isHidden = !model.clientIsRunning
        TaskActivityMonitor.shared.refresh()
        if TaskActivityMonitor.shared.metrics.currentQuotas(provider: model.provider).isEmpty { CodexLoginQuota.shared.refresh() }
        let wake = GlobalWake.shared
        let lid = LidWake.shared
        globalItem.title = wake.session.map { "手动保活 · " + $0.menuTitle(closed: lid.closed) } ?? "手动保活"
        lidItem.state = model.preferences.keepAwakeOnLidOpen ? .on : .off
        lidItem.title = model.preferences.keepAwakeOnLidOpen || lid.isHolding ? "开盖时保活 · " + lid.status : "开盖时保活"
        pauseItem.state = model.preferences.pauseManualWakeOnLidClose ? .on : .off
        globalStop.isHidden = wake.session == nil
        powerItem.state = model.preferences.keepAwakeOnPower ? .on : .off
        powerItem.title = model.preferences.keepAwakeOnPower || PowerWake.shared.isHolding ? "接电时保活 · " + PowerWake.shared.status : "接电时保活"
        for choice in globalItem.submenu?.items ?? [] {
            choice.state = !choice.isSeparatorItem && choice.tag == wake.session?.presetSeconds ? .on : .off
        }
        proxyMenuItem.title = "代理 · " + (model.installerProxyConfiguration.map(proxyEndpoint(for:)) ?? "代理地址或端口无效")
        toggleItem.state = model.preferences.guardSettings.enabled ? .on : .off
        wakeToggleItem.state = model.preferences.keepAwakeDuringTasks ? .on : .off
        statusMenuItem.title = LaunchGuard.shared.status + (LaunchGuard.shared.controllerSummary.map { " · 上次检查：" + $0 } ?? "")
    }

    @objc private func toggleLidWake() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.preferences.keepAwakeOnLidOpen.toggle()
    }

    @objc private func toggleLidPolicy() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.preferences.pauseManualWakeOnLidClose.toggle()
    }

    @objc private func togglePowerWake() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.preferences.keepAwakeOnPower.toggle()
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

    @objc private func applyChatGPT() { model.requestLaunch() }

    @objc private func openChatGPT() { model.openExistingWindow() }

    @objc private func toggleGuard() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.preferences.guardSettings.enabled.toggle()
    }

    @objc private func toggleTaskWake() {
        guard model.settingsLoaded, model.settingsStorageError == nil else { showSettings(); return }
        model.preferences.keepAwakeDuringTasks.toggle()
    }

    func applicationWillTerminate(_ notification: Notification) {
        LidWake.shared.stop()
        PowerWake.shared.configure(enabled: false)
        TaskWakeController.shared.stop()
    }

    @objc private func showMonitor() { showPage(.monitor) }
    @objc private func showProxy() { showPage(.proxy) }
    @objc private func showProtection() { showPage(.protection) }

    func showPage(_ page: SettingsPage) {
        model.selectedPage = page
        panel?.close()
        if settingsWindow?.isKeyWindow != true { showSettings() }
    }

    @objc func showSettings() {
        TaskActivityMonitor.shared.refresh()
        panel?.close()
        NSApp.setActivationPolicy(.regular)
        model.showWindow()
        let window = mainWindow()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideSettings() {
        settingsWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        model.hideWindow()
    }

    func windowDidMiniaturize(_ notification: Notification) { model.hideWindow() }
    func windowDidDeminiaturize(_ notification: Notification) { model.showWindow() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.preferences.closeToMenuBar { hideSettings() }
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
