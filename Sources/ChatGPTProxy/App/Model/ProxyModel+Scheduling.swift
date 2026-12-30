import Foundation

extension ProxyModel {
    func hideWindow() {
        guard windowVisible else { return }
        inspectedService = nil
        windowVisible = false
        cancelNetworkOperation()
    }

    func showWindow() {
        windowVisible = true
        checkServicesAutomaticallyIfDue()
    }

    var scheduledServices: [ServiceKind] {
        guard windowVisible || preferences.notifyProxyChanges, automaticServiceSchedule.isDue(every: preferences.serviceCheckMinutes),
              let proxy = endpointConfiguration, preferences.bypassEntries.allSatisfy(isValidBypassEntry) else { return [] }
        let websiteDue = backgroundWebsiteSchedule.isDue(every: preferences.serviceCheckMinutes)
        if !windowVisible { return websiteDue ? [.website] : [] }
        // 官网探测跟随用户设置的周期，不能被启动前五分钟的复用窗口延迟。
        let needsWebsite = websiteDue || connectivityCache.checkedAt(host: proxy.host, port: proxy.port) == nil
        return ServiceKind.allCases.filter { $0 != .website || needsWebsite }
    }

    var defersServiceChecks: Bool {
        isLaunching || isUpdatingCodexEnvironment || hasPendingDialog || isNetworkSettling || isNetworkSuspended
    }

    func scheduleNextServiceCheck() {
        serviceCheckTimer?.invalidate()
        serviceCheckTimer = nil
        guard settingsLoaded, !isCheckingNetwork, !defersServiceChecks, preferences.serviceCheckMinutes != .manual,
              windowVisible || preferences.notifyProxyChanges, settingsStorageError == nil,
              endpointConfiguration != nil, preferences.bypassEntries.allSatisfy(isValidBypassEntry) else { return }
        let delay = automaticServiceSchedule.delay(every: preferences.serviceCheckMinutes)
        let wait = windowVisible ? delay : max(delay, backgroundWebsiteSchedule.delay(every: preferences.serviceCheckMinutes))
        let timer = Timer(fire: Date().addingTimeInterval(max(5, wait)), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkServicesAutomaticallyIfDue() }
        }
        timer.tolerance = 1
        serviceCheckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func checkServicesAutomaticallyIfDue() {
        defer { scheduleNextServiceCheck() }
        guard settingsLoaded, !isCheckingNetwork, !defersServiceChecks, settingsStorageError == nil else { return }
        if windowVisible && needsInitialPortProbe {
            needsInitialPortProbe = false
            if !preferences.hasManuallySavedProxySettings {
                automaticServiceSchedule.postpone()
                startNetworkOperation(.initialPorts) { [self] in await probeCandidatePorts() }
                return
            }
        }
        let kinds = scheduledServices
        guard !kinds.isEmpty else { return }
        // 后台只检查官网；回到前台时仍要按原周期补齐其余服务。
        if windowVisible { automaticServiceSchedule.postpone() }
        startNetworkOperation(.scheduled) { [self] in await checkServices(kinds, reportSummary: false, includeExitIP: windowVisible) }
    }

    // MARK: - 操作互斥与取消

    func startNetworkOperation(_ kind: NetworkOperation = .manual, _ operation: @escaping @MainActor () async -> Void) {
        guard !isBusy else { return }
        if isAutomaticServiceCheck { cancelNetworkOperation() }
        let identifier = UUID()
        networkOperationID = identifier
        networkOperation = kind
        networkTask = Task {
            guard !Task.isCancelled, networkOperationID == identifier else { return }
            await operation()
            guard networkOperationID == identifier else { return }
            networkOperation = .idle
            networkTask = nil
            if pendingProviderRefresh { refreshProviderAfterExternalChange() }
            scheduleNextServiceCheck()
        }
    }

    func cancelNetworkOperation(reportStatus: Bool = false) {
        if isCheckingNetwork && !isAutomaticServiceCheck && !isLaunching && !statusIsError { showStatus("") }
        networkTask?.cancel()
        networkOperationID = UUID()
        networkTask = nil
        networkOperation = .idle
        checkingServices.removeAll()
        if pendingProviderRefresh {
            Task { [weak self] in
                guard let self, self.pendingProviderRefresh else { return }
                self.refreshProviderAfterExternalChange()
            }
        }
        if reportStatus {
            automaticServiceSchedule.postpone()
            showStatus(preferences.serviceCheckMinutes == .manual ? "检测已取消。" : "检测已取消，\(preferences.serviceCheckMinutes.rawValue) 分钟后再自动检测。")
        }
        scheduleNextServiceCheck()
    }
}
