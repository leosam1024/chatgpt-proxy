import Foundation

extension ProxyModel {
    func synchronizeProxyIdentity(cancelNetwork: Bool = true) {
        let identity = currentProxyIdentity
        guard observedProxyIdentity != identity else { return }
        if cancelNetwork {
            cancelNetworkOperation()
            if observedProxyIdentity != nil { showStatus("") }
        }
        exitIPReport = nil
        if observedProxyIdentity?.host != identity.host {
            portResults = [:]
        }
        observedProxyIdentity = identity
        history.removeAll()
        backgroundWebsiteSchedule = ConnectivityCheckSchedule()
        proxyHealth = ProxyHealth()
        ProxyAppDelegate.shared?.guardNotifications.clearProxyStatus()
        resetServiceProbeStates()
        // 编辑主机或端口时只清理旧结果，不随每次按键发送请求。
        automaticServiceSchedule.postpone()
        scheduleNextServiceCheck()
    }

    func resetServiceProbeStates() {
        connectivityCache.invalidate()
        lastFullServiceCheck = nil
        serviceResults.removeAll()
        serviceProbeLog.summaries.removeAll()
        checkingServices.removeAll()
    }

    func refreshProviderAfterExternalChange() {
        guard !isCheckingNetwork, !isLaunching else { pendingProviderRefresh = true; return }
        pendingProviderRefresh = false
        if loadCustomProviderConfiguration(), provider != nil {
            automaticServiceSchedule.requestNow()
            checkServicesAutomaticallyIfDue()
        }
    }

    @discardableResult
    func loadCustomProviderConfiguration() -> Bool {
        let value = loadProviderEndpoint()
        let previous = provider
        guard value != previous else { return false }
        provider = value
        guard previous?.url != value?.url || previous?.name != value?.name || previous?.hasRedactedQuery != value?.hasRedactedQuery else { return false }
        if inspectedService == .custom { inspectedService = nil }
        if let previous, bypassPreviewAddress == previous.url { bypassPreviewAddress = "" }
        lastFullServiceCheck = nil
        for kind in ServiceKind.customRoutes {
            history[kind] = nil
            serviceResults[kind] = nil
            serviceProbeLog.summaries[kind] = nil
        }
        return true
    }

    // MARK: - 端口和出口 IP

    func checkExitIP() async {
        await waitForStableNetwork()
        let identity = currentProxyIdentity
        let revision = networkRevision
        guard !isCheckingExitIP, !Task.isCancelled, !isNetworkSuspended, let host = identity.host, let port = identity.port else { return }
        isCheckingExitIP = true
        defer { isCheckingExitIP = false }
        async let direct = ExitIPResult.query(route: .direct)
        async let proxy = ExitIPResult.query(route: .proxy(host: host, port: port))
        let report = await ExitIPReport(direct: direct, proxy: proxy)
        guard !Task.isCancelled, currentProxyIdentity == identity, networkRevision == revision else { return }
        exitIPReport = report
    }

    func probeCandidatePorts() async {
        let isAutomatic = networkOperation == .initialPorts
        await waitForStableNetwork()
        guard !Task.isCancelled, !isNetworkSuspended else { return }
        guard let host = normalizedProxyHost(from: preferences.proxyHost) else {
            showError("代理地址格式不正确，无法探测端口。")
            return
        }
        let initialIdentity = currentProxyIdentity
        let revision = networkRevision
        let selectedPort = initialIdentity.port
        let candidates = displayedProxyPortGroups.flatMap(\.ports)
        connectivityCache.invalidate()
        showStatus(isAutomatic ? "首次启动，正在通过常用 HTTP 代理端口检测网络…" : "正在检测常用端口及当前端口…")
        let results = await probeHTTPProxyPorts(host: host, ports: candidates)
        guard !Task.isCancelled, currentProxyIdentity == initialIdentity, networkRevision == revision else { return }
        portResults = results
        let available = candidates.filter { results[$0]?.isReachable == true }
        if isAutomatic, !preferences.hasManuallySavedProxySettings, !available.contains(selectedPort ?? -1), let first = available.first {
            preferences.proxyPort = String(first)
        } else if isAutomatic && selectedPort == nil { preferences.proxyPort = defaultProxyPort }
        networkOperation = .manual
        guard let current = currentProxyIdentity.port, let result = results[current] else {
            showStatus(available.isEmpty ? "未找到能连通 ChatGPT 官网的端口，请检查代理设置。" : "探测完成，请选择可用端口或输入端口号。")
            return
        }
        recordWebsiteResult(result, host: host, port: current)
        // 官网检测结果不能代表 API 连通性，保留前者并单独检测其余服务。
        await checkServices(ServiceKind.allCases.filter { $0 != .website }, reportSummary: false, websiteAlreadyChecked: true, includeExitIP: isAutomatic && preferences.serviceCheckMinutes != .manual)
        guard !Task.isCancelled, networkRevision == revision else { return }
        let ports = available.map(String.init).joined(separator: " · ")
        if available.isEmpty {
            showError("未找到能访问官网的端口，已保留 \(preferences.proxyPort)。可在「运行监控」查看各服务结果。")
        } else {
            showStatus("可用端口：\(ports)。当前选择 \(preferences.proxyPort)\(preferences.hasManuallySavedProxySettings ? "（已锁定）" : "")。")
        }
        appendLauncherLog("端口检测完成，可用：\(ports)，当前：\(preferences.proxyPort)")
    }

    // MARK: - 服务连通性

    func checkAllServices() {
        startNetworkOperation { [self] in await checkServices(ServiceKind.allCases) }
    }

    func checkServices(_ kinds: [ServiceKind], reportSummary: Bool = true, websiteAlreadyChecked: Bool = false, includeExitIP: Bool = false) async {
        await waitForStableNetwork()
        guard !Task.isCancelled, !isNetworkSuspended else { return }
        if kinds.contains(where: \.isCustom) { loadCustomProviderConfiguration() }
        guard let configuration = validatedConfiguration() else { return }
        let identity = currentProxyIdentity
        let identifier = networkOperationID
        let revision = networkRevision
        let providerURL = customProviderBaseURL
        let endpoints = kinds.compactMap { kind in serviceURL(kind).map { (kind, $0) } }
        guard !endpoints.isEmpty else { showStatus("未找到有效的自定义 Provider，已隐藏该项。"); return }
        let requested = endpoints.map { $0.0 }
        checkingServices.formUnion(requested)

        // 即使用户切回原地址，上一轮或切网前的异步响应也不能覆盖当前结果。
        func isCurrent() -> Bool {
            !Task.isCancelled && networkOperationID == identifier && currentProxyIdentity == identity && networkRevision == revision
        }

        if kinds.contains(.website) { connectivityCache.invalidate() }
        if reportSummary { showStatus("正在检测服务连通性…") }
        async let exitCheck: Void = includeExitIP ? checkExitIP() : ()
        var logEntries: [String] = []
        await withTaskGroup(of: (ServiceKind, HTTPProbeResult).self) { group in
            for (kind, url) in endpoints {
                group.addTask { (kind, await kind.probe(url: url, proxy: configuration)) }
            }
            for await (kind, result) in group {
                guard isCurrent() else { continue }
                guard !kind.isCustom || customProviderBaseURL == providerURL else { continue }
                if kind == .website { recordWebsiteResult(result, host: configuration.host, port: configuration.port) }
                else {
                    checkingServices.remove(kind)
                    serviceResults[kind] = result
                    history[kind, default: ServiceHistory()].record(result)
                }
                if let entry = serviceProbeLog.entry(for: kind, result: result, automatic: isAutomaticServiceCheck) {
                    logEntries.append(entry)
                }
            }
        }
        await exitCheck
        guard isCurrent() else { return }
        if !logEntries.isEmpty { appendLauncherLog(logEntries.joined(separator: "；")) }
        if kinds.contains(.codex) && kinds.contains(.api) {
            if websiteAlreadyChecked || kinds.contains(.website) { lastFullServiceCheck = Date() }
            automaticServiceSchedule.postpone()
        }
        if reportSummary { showServiceSummary(for: requested) }
    }

    func recordWebsiteResult(_ result: HTTPProbeResult, host: String, port: Int) {
        connectivityCache.record(result, host: host, port: port)
        // 唤醒后启动缓存会失效，后台失败计数仍应遵循原本的检测周期。
        backgroundWebsiteSchedule.postpone()
        checkingServices.remove(.website)
        serviceResults[.website] = result
        portResults[port] = result
        history[.website, default: ServiceHistory()].record(result)
        if preferences.notifyProxyChanges, proxyHealth.record(reachable: result.isReachable) {
            ProxyAppDelegate.shared?.guardNotifications.sendProxyChange(reachable: result.isReachable)
        }
    }

    private func showServiceSummary(for kinds: [ServiceKind]) {
        if kinds.count == 1, let kind = kinds.first, let result = serviceResults[kind] {
            let message = "\(kind.rawValue)：\(serviceState(kind).label) · \(result.summary)"
            if result.isReachable { showStatus(message) } else { showError(message) }
            return
        }
        let preferredRoute = customProviderBypassDecision.preferredRoute
        if kinds == ServiceKind.customRoutes {
            let message = "自定义服务：代理\(serviceState(.custom).label)，直连\(serviceState(.customDirect).label)。"
            let reachable = preferredRoute.map { serviceState($0) == .reachable } ?? kinds.contains { serviceState($0) == .reachable }
            if reachable { showStatus(message) } else { showError(message) }
            return
        }
        // 自定义服务只以规则选择的线路为准；无法推断线路时，两条线路均失败才报错。
        let bothFailed = ServiceKind.customRoutes.allSatisfy { serviceResults[$0]?.isReachable == false }
        let failures = kinds.compactMap { kind -> String? in
            guard let result = serviceResults[kind], !result.isReachable else { return nil }
            if kind.isCustom {
                let relevant = preferredRoute.map { kind == $0 } ?? bothFailed
                guard relevant else { return nil }
            }
            return "\(kind.rawValue)：\(result.summary)"
        }
        if failures.isEmpty {
            showStatus("服务检测完成，当前规则所选线路可达。")
        } else { showError(failures.joined(separator: "；")) }
    }
}
