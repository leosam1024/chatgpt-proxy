import AppKit
import Combine
import SwiftUI

@MainActor
final class ProxyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSPopoverDelegate {
    static weak var shared: ProxyAppDelegate?
    let guardNoticePresenter = GuardNoticePresenter()
    let guardNotifications = GuardSystemNotifications()
    let model = ProxyModel()
    private var bindings = Set<AnyCancellable>()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var completionNotice = TaskCompletionNotice()
    private var attentionNotice = TaskAttentionNotice()
    private let menu = NSMenu()
    private var panel: NSPopover?

    private let applyItem = NSMenuItem(title: "启动 ChatGPT", action: #selector(applyChatGPT), keyEquivalent: "")
    private let openItem = NSMenuItem(title: "显示 ChatGPT 窗口", action: #selector(openChatGPT), keyEquivalent: "")
    private let proxyMenuItem = NSMenuItem(title: "", action: #selector(showProxy), keyEquivalent: "")
    private let toggleItem = NSMenuItem(title: "启用启动守护", action: #selector(toggleGuard), keyEquivalent: "")
    private let statusMenuItem = NSMenuItem(title: "", action: #selector(showProtection), keyEquivalent: "")
    private let taskStatusMenuItem = NSMenuItem(title: "", action: #selector(showMonitor), keyEquivalent: "")
    private let quotaMenuItem = NSMenuItem(title: "", action: #selector(showMonitor), keyEquivalent: "")
    private let wakeToggleItem = NSMenuItem(title: "Codex 任务期间保活", action: #selector(toggleTaskWake), keyEquivalent: "")
    private let wakeStatusItem = NSMenuItem(title: "", action: #selector(showProtection), keyEquivalent: "")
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
        configureStatusMenu()
        bindGuardAndWakeStatus()
        bindCodexMonitoring()
        TaskActivityMonitor.shared.start()
        model.loadSettings()
        model.startNetworkMonitoring()
        observeSystemEvents()
        bindTrayStyle()

        // 静默登录不创建 SwiftUI 窗口，第一次由菜单栏打开时再构建。
        if model.settingsLoaded && !model.windowVisible {
            NSApp.setActivationPolicy(.accessory)
        } else {
            model.windowVisible = true
            mainWindow().makeKeyAndOrderFront(nil)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guardNotifications.refresh()
        guard model.windowVisible else { return }
        model.installation = discoverChatGPTInstallation()
        model.loginStartup.refresh()
        model.checkServicesAutomaticallyIfDue()
    }

    func applicationWillTerminate(_ notification: Notification) {
        LidWake.shared.stop()
        PowerWake.shared.configure(enabled: false)
        TaskWakeController.shared.stop()
    }

    private func observeSystemEvents() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.model.suspendNetworkChecksForSleep() }.store(in: &bindings)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                self?.model.resumeNetworkChecksAfterWake()
                self?.model.refreshClients()
                TaskActivityMonitor.shared.refresh()
            }.store(in: &bindings)
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { _ in TaskActivityMonitor.shared.refresh(forceProcesses: false) }.store(in: &bindings)
        workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            .compactMap { ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier }
            .filter { chatGPTBundleIdentifiers.contains($0) }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.model.refreshClients()
                TaskActivityMonitor.shared.refresh()
            }.store(in: &bindings)
    }

    // MARK: - 菜单栏与订阅

    private func configureStatusMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "network", accessibilityDescription: "ChatGPT Proxy")
        item.button?.toolTip = "ChatGPT Proxy"
        menu.delegate = self
        let show = NSMenuItem(title: "打开 Proxy 主窗口", action: #selector(showSettings), keyEquivalent: "")
        openItem.isHidden = true
        quotaMenuItem.isHidden = true

        let durations = NSMenu()
        for duration in WakeDuration.allCases {
            if duration == .today || duration == .untilRestart { durations.addItem(.separator()) }
            let choice = NSMenuItem(title: duration.title, action: #selector(startGlobalWake(_:)), keyEquivalent: "")
            choice.tag = duration.rawValue
            choice.target = self
            durations.addItem(choice)
        }
        globalItem.submenu = durations
        let quit = NSMenuItem(title: "退出 ChatGPT Proxy", action: #selector(quitApplication), keyEquivalent: "q")

        let items: [NSMenuItem] = [
            applyItem, openItem, show, proxyMenuItem, taskStatusMenuItem, quotaMenuItem,
            wakeToggleItem, wakeStatusItem, lidItem, powerItem, globalItem, pauseItem, globalStop,
            .separator(), toggleItem, statusMenuItem, .separator(), quit
        ]
        for entry in items {
            if entry.action != nil { entry.target = self }
            menu.addItem(entry)
        }
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func bindGuardAndWakeStatus() {
        LaunchGuard.shared.exitNotices.sink { [weak self] notice in
            self?.presentGuardNotice(notice)
        }.store(in: &bindings)
        let holds = TaskWakeController.shared.$isHolding.combineLatest(PowerWake.shared.$isHolding, LidWake.shared.$isHolding)
        let manual = GlobalWake.shared.$session.combineLatest(LidWake.shared.$closed)
        LaunchGuard.shared.$status.combineLatest(TaskActivityMonitor.shared.$snapshot, holds, manual).sink { [weak self] status, activity, holds, manual in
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
        }.store(in: &bindings)
        TaskWakeController.shared.$status.removeDuplicates().sink { [weak self] status in
            self?.wakeStatusItem.toolTip = status
        }.store(in: &bindings)
    }

    private func bindCodexMonitoring() {
        struct MenuPreferences: Equatable {
            let mode = UserDefaults.standard.string(forKey: "codexMenuMetric") ?? "icon"
            let alerts = UserDefaults.standard.bool(forKey: "codexLowQuotaAlerts")
            let attention = UserDefaults.standard.bool(forKey: "codexAttentionAlerts")
            let failures = UserDefaults.standard.bool(forKey: "codexToolFailureAlerts")
            let inactivity = UserDefaults.standard.bool(forKey: "codexInactivityAlerts")
            let lightweight = UserDefaults.standard.object(forKey: "codexLightMonitoring") as? Bool ?? true
        }
        let preferences = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in MenuPreferences() }.prepend(MenuPreferences()).removeDuplicates().receive(on: DispatchQueue.main)
        preferences.combineLatest(model.$windowVisible, model.$windowExposed, model.$selectedPage)
            .sink { preferences, visible, exposed, page in
                TaskActivityMonitor.shared.configure(lightweight: preferences.lightweight, displaysSpeed: preferences.mode == "speed", monitorVisible: visible && exposed && page == .monitor)
            }.store(in: &bindings)
        let options = preferences.combineLatest(CodexLoginQuota.shared.$reading, guardNotifications.$authorized.removeDuplicates())
        TaskActivityMonitor.shared.$metrics.combineLatest(TaskActivityMonitor.shared.$snapshot, model.$provider, options)
            .sink { [weak self] metrics, activity, provider, options in
                let (preferences, login, authorized) = options
                guard let self else { return }
                if authorized, let summary = self.attentionNotice.receive(tasks: metrics.tasks, activity: activity, prompts: preferences.attention, failures: preferences.failures, inactivity: preferences.inactivity) {
                    self.guardNotifications.sendTaskAttention(summary)
                }
                let providerWindows = metrics.currentQuotas(provider: provider)
                let missing = providerWindows.isEmpty
                if missing && (preferences.alerts || preferences.mode == "quota" || self.panel?.isShown == true || (self.model.windowVisible && self.model.windowExposed && self.model.selectedPage == .monitor)) {
                    CodexLoginQuota.shared.refresh()
                }
                var title = metrics.menuTitle(mode: preferences.mode, activity: activity, provider: provider)
                let account = login.windows.activeWindows(at: Date())
                if missing && preferences.mode == "quota" && activity.wakeState == .active, let used = account.map(\.usedPercent).max() {
                    title = String(format: login.failed ? " 上次 %.0f%%" : " 账号 %.0f%%", max(0, 100 - used))
                }
                if self.statusItem?.button?.title != title { self.statusItem?.button?.title = title }
                let speed = metrics.menuTitle(mode: "speed", activity: activity, provider: provider)
                let quiet = activity.wakeState == .active ? metrics.quietTaskCount : 0
                let taskTitle = "Codex · " + activity.summary + (quiet > 0 ? " · \(quiet) 项无新记录" : "") + (speed.isEmpty ? "" : " ·" + speed)
                if self.taskStatusMenuItem.title != taskTitle { self.taskStatusMenuItem.title = taskTitle }
                let quota = metrics.quotaSummary(provider: provider, login: login) ?? ""
                if self.quotaMenuItem.title != quota {
                    self.quotaMenuItem.title = quota
                    self.quotaMenuItem.isHidden = quota.isEmpty
                }
                if preferences.alerts && !(missing && login.failed) {
                    self.guardNotifications.checkQuota(missing ? account : providerWindows)
                }
            }.store(in: &bindings)
        TaskActivityMonitor.shared.$snapshot.combineLatest(model.$preferences.map(\.notifyWhenTasksFinish).removeDuplicates()).sink { [weak self] activity, enabled in
            guard let self else { return }
            if self.completionNotice.receive(activity.wakeState, enabled: enabled, activeServers: activity.activeServerIDs, liveServers: activity.liveServerIDs) {
                self.guardNotifications.sendTaskCompletion()
            }
        }.store(in: &bindings)
    }

    private func bindTrayStyle() {
        model.$preferences.map(\.trayStyle).removeDuplicates().sink { [weak self] style in
            guard let self else { return }
            self.panel?.close()
            self.statusItem?.menu = style == .menu ? self.menu : nil
        }.store(in: &bindings)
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
        proxyMenuItem.title = "代理 · " + (model.endpointConfiguration.map(proxyEndpoint(for:)) ?? "代理地址或端口无效")
        toggleItem.state = model.preferences.guardSettings.enabled ? .on : .off
        wakeToggleItem.state = model.preferences.keepAwakeDuringTasks ? .on : .off
        statusMenuItem.title = LaunchGuard.shared.status + (LaunchGuard.shared.controllerSummary.map { " · 上次检查：" + $0 } ?? "")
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

    // MARK: - 菜单操作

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

    @objc private func showMonitor() { showPage(.monitor) }
    @objc private func showProxy() { showPage(.proxy) }
    @objc private func showProtection() { showPage(.protection) }

    func showPage(_ page: SettingsPage) {
        model.selectedPage = page
        panel?.close()
        if settingsWindow?.isKeyWindow != true { showSettings() }
    }

    // MARK: - 主窗口

    private func mainWindow() -> NSWindow {
        if let settingsWindow { return settingsWindow }
        let window = makeProxySettingsWindow(model: model, notifications: guardNotifications)
        window.delegate = self
        window.isReleasedWhenClosed = false
        settingsWindow = window
        return window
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

    func windowDidChangeOcclusionState(_ notification: Notification) {
        let exposed = settingsWindow?.occlusionState.contains(.visible) == true
        if model.windowExposed != exposed { model.windowExposed = exposed }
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
