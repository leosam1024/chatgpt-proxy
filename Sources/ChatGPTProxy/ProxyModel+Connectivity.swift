import Foundation

enum PortProbeState {
    case unknown
    case checking
    case open
    case listening
    case closed

    var label: String {
        switch self {
        case .unknown: return "未探测"
        case .checking: return "探测中"
        case .open: return "官网可达"
        case .listening: return "已连接 · 上游未通"
        case .closed: return "连接未成功"
        }
    }
}

enum ServiceAccessState: Equatable {
    case unknown
    case checking
    case reachable
    case unreachable

    var label: String {
        switch self {
        case .unknown: return "未检测"
        case .checking: return "检测中"
        case .reachable: return "网络可达"
        case .unreachable: return "无法访问"
        }
    }
}

enum ServiceKind: String, CaseIterable, Sendable {
    case website = "ChatGPT 官网"
    case codex = "Codex（ChatGPT 登录）"
    case api = "Codex（API Key）"
    case custom = "Codex（自定义 Provider · 代理）"
    case customDirect = "Codex（自定义 Provider · 直连）"
}

struct ServiceProbeLog {
    var summaries: [ServiceKind: String] = [:]

    mutating func entry(for kind: ServiceKind, result: HTTPProbeResult, automatic: Bool) -> String? {
        let summary = result.summary
        let previous = summaries.updateValue(summary, forKey: kind)
        guard !automatic || previous != summary else { return nil }
        return "\(kind.rawValue)：\(summary)，\(result.latencyMilliseconds.map { "\($0) ms" } ?? "无延时")"
    }
}

struct ProxyProbeIdentity: Equatable {
    let host: String?
    let port: Int?
}

struct ProxyPortGroup: Identifiable {
    let name: String
    let ports: [Int]

    var id: String { name }
}

private let proxyPortGroups = [
    ProxyPortGroup(name: "Clash / Mihomo", ports: [7890, 7891, 7892, 7893, 7894]),
    ProxyPortGroup(name: "Clash Verge Rev", ports: [7897, 7898, 7899]),
    ProxyPortGroup(name: "Shadowsocks", ports: [1080]),
    ProxyPortGroup(name: "v2rayN", ports: [10808, 10809]),
    ProxyPortGroup(name: "Surge Mac", ports: [6152, 6153])
]
private let commonProxyPorts = proxyPortGroups.flatMap(\.ports)
let chatGPTWebsiteURL = "https://chatgpt.com/"
private let codexChatGPTResponsesAPIURL = "https://chatgpt.com/backend-api/codex/responses"
private let openAIResponsesAPIURL = "https://api.openai.com/v1/responses"

extension ProxyBypassDecision {
    var preferredRoute: ServiceKind? {
        switch self {
        case .direct: return .customDirect
        case .proxy: return .custom
        case .unknown: return nil
        }
    }

    var routeSummary: String {
        switch self {
        case let .direct(rule): return "按规则直连 · 命中 \(rule)"
        case .proxy: return "按规则使用代理 · 未命中跳过规则"
        case .unknown: return "无法确定线路，请对比代理和直连结果"
        }
    }
}

extension ProxyModel {
    var displayedProxyPortGroups: [ProxyPortGroup] {
        guard let port = Int(preferences.proxyPort), (1...65535).contains(port), !commonProxyPorts.contains(port) else { return proxyPortGroups }
        return proxyPortGroups + [ProxyPortGroup(name: "自定义", ports: [port])]
    }

    var currentProxyIdentity: ProxyProbeIdentity {
        ProxyProbeIdentity(host: normalizedProxyHost(from: preferences.proxyHost)?.lowercased(), port: Int(preferences.proxyPort).flatMap { (1...65535).contains($0) ? $0 : nil })
    }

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
        // Do not interrupt text editing with immediate network requests. Launch checks a new endpoint on demand.
        automaticServiceSchedule.postpone()
        scheduleNextServiceCheck()
    }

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
              let proxy = installerProxyConfiguration, preferences.bypassEntries.allSatisfy(isValidBypassEntry) else { return [] }
        let websiteDue = backgroundWebsiteSchedule.isDue(every: preferences.serviceCheckMinutes)
        if !windowVisible { return websiteDue ? [.website] : [] }
        // A one-minute schedule must not skip four probes because the launch cache lasts five minutes.
        let needsWebsite = websiteDue || connectivityCache.checkedAt(host: proxy.host, port: proxy.port) == nil
        return ServiceKind.allCases.filter { $0 != .website || needsWebsite }
    }

    var defersServiceChecks: Bool {
        isLaunching || isUpdatingCodexEnvironment || hasPendingDialog || isNetworkSettling || isNetworkSuspended
    }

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

    func scheduleNextServiceCheck() {
        serviceCheckTimer?.invalidate()
        serviceCheckTimer = nil
        guard settingsLoaded, !isCheckingNetwork, !defersServiceChecks, preferences.serviceCheckMinutes != .manual,
              windowVisible || preferences.notifyProxyChanges, settingsStorageError == nil,
              installerProxyConfiguration != nil, preferences.bypassEntries.allSatisfy(isValidBypassEntry) else { return }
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
        // A background website probe refreshes the launch cache, not the full service schedule.
        if windowVisible { automaticServiceSchedule.postpone() }
        startNetworkOperation(.scheduled) { [self] in await checkServices(kinds, reportSummary: false, includeExitIP: windowVisible) }
    }

    var customProviderBypassDecision: ProxyBypassDecision {
        guard let customProviderBaseURL else { return .unknown }
        return proxyBypassDecision(url: customProviderBaseURL, entries: preferences.bypassEntries)
    }

    func refreshProviderAfterExternalChange() {
        guard !isCheckingNetwork, !isLaunching else { pendingProviderRefresh = true; return }
        pendingProviderRefresh = false
        let previous = provider
        loadCustomProviderConfiguration()
        if provider != previous, provider != nil {
            automaticServiceSchedule.requestNow()
            checkServicesAutomaticallyIfDue()
        }
    }

    func resetServiceProbeStates() {
        connectivityCache.invalidate()
        lastFullServiceCheck = nil
        serviceResults.removeAll()
        serviceProbeLog.summaries.removeAll()
        checkingServices.removeAll()
    }

    func loadCustomProviderConfiguration() {
        let value = loadProviderEndpoint()
        if provider != value {
            if inspectedService == .custom { inspectedService = nil }
            if let provider, bypassPreviewAddress == provider.url { bypassPreviewAddress = "" }
            provider = value
            lastFullServiceCheck = nil
            history[.custom] = nil
            history[.customDirect] = nil
            serviceResults[.custom] = nil
            serviceResults[.customDirect] = nil
            serviceProbeLog.summaries[.custom] = nil
            serviceProbeLog.summaries[.customDirect] = nil
        }
    }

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

    func recordWebsiteResult(_ result: HTTPProbeResult, host: String, port: Int) {
        connectivityCache.record(result, host: host, port: port)
        // Waking invalidates the launch cache, but must not double-count a recent background probe.
        backgroundWebsiteSchedule.postpone()
        checkingServices.remove(.website)
        serviceResults[.website] = result
        portResults[port] = result
        history[.website, default: ServiceHistory()].record(result)
        if preferences.notifyProxyChanges, proxyHealth.record(reachable: result.isReachable) {
            ProxyAppDelegate.shared?.guardNotifications.sendProxyChange(reachable: result.isReachable)
        }
    }

    func displayedResult(_ kind: ServiceKind) -> HTTPProbeResult? {
        // A scheduled refresh shouldn't blank every row while the previous result is still on screen.
        checkingServices.contains(kind) && !isAutomaticServiceCheck ? nil : serviceResults[kind]
    }

    func serviceState(_ kind: ServiceKind) -> ServiceAccessState {
        guard let result = displayedResult(kind) else { return checkingServices.contains(kind) ? .checking : .unknown }
        return result.isReachable ? .reachable : .unreachable
    }

    var monitoredServices: [ServiceKind] {
        var kinds: [ServiceKind] = [.website, .codex, .api]
        if provider != nil { kinds.append(.custom) }
        return kinds
    }

    func monitoredRoute(_ kind: ServiceKind) -> ServiceKind? {
        kind == .custom ? customProviderBypassDecision.preferredRoute : kind
    }

    func monitoredState(_ kind: ServiceKind) -> ServiceAccessState {
        if let route = monitoredRoute(kind) { return serviceState(route) }
        let proxy = serviceState(.custom)
        return proxy == serviceState(.customDirect) ? proxy : .unknown
    }

    var serviceOverview: (reachable: Int, failed: Int, total: Int) {
        let states = monitoredServices.map(monitoredState)
        return (states.filter { $0 == .reachable }.count, states.filter { $0 == .unreachable }.count, states.count)
    }

    func portState(_ port: Int) -> PortProbeState {
        if isProbingPorts { return .checking }
        guard let result = portResults[port] else { return .unknown }
        return result.isReachable ? .open : result.connectionEstablished ? .listening : .closed
    }

    func serviceURL(_ kind: ServiceKind) -> String? {
        switch kind {
        case .website: return chatGPTWebsiteURL
        case .codex: return codexChatGPTResponsesAPIURL
        case .api: return openAIResponsesAPIURL
        case .custom, .customDirect: return customProviderBaseURL
        }
    }

    func checkAllServices() {
        startNetworkOperation { [self] in await checkServices(ServiceKind.allCases) }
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
        // API hosts can work even when the website is blocked; never invent their result.
        await checkServices([.codex, .api, .custom, .customDirect], reportSummary: false, websiteAlreadyChecked: true, includeExitIP: isAutomatic && preferences.serviceCheckMinutes != .manual)
        guard !Task.isCancelled, networkRevision == revision else { return }
        let ports = available.map(String.init).joined(separator: " · ")
        if available.isEmpty {
            showError("未找到能访问官网的端口，已保留 \(preferences.proxyPort)。可在「运行监控」查看各服务结果。")
        } else {
            showStatus("可用端口：\(ports)。当前选择 \(preferences.proxyPort)\(preferences.hasManuallySavedProxySettings ? "（已锁定）" : "")。")
        }
        appendLauncherLog("端口检测完成，可用：\(ports)，当前：\(preferences.proxyPort)")
    }

    func checkServices(_ kinds: [ServiceKind], reportSummary: Bool = true, websiteAlreadyChecked: Bool = false, includeExitIP: Bool = false) async {
        await waitForStableNetwork()
        guard !Task.isCancelled, !isNetworkSuspended else { return }
        if kinds.contains(.custom) || kinds.contains(.customDirect) { loadCustomProviderConfiguration() }
        guard let configuration = validatedConfiguration() else { return }
        let identity = currentProxyIdentity
        let identifier = networkOperationID
        let revision = networkRevision
        let providerURL = customProviderBaseURL
        let endpoints = kinds.compactMap { kind in serviceURL(kind).map { (kind, $0) } }
        guard !endpoints.isEmpty else { showStatus("未找到有效的自定义 Provider，已隐藏该项。"); return }
        checkingServices.formUnion(endpoints.map { $0.0 })
        if kinds.contains(.website) { connectivityCache.invalidate() }
        if reportSummary { showStatus("正在检测服务连通性…") }
        async let exitCheck: Void = includeExitIP ? checkExitIP() : ()
        var logEntries: [String] = []
        await withTaskGroup(of: (ServiceKind, HTTPProbeResult).self) { group in
            for (kind, url) in endpoints {
                group.addTask {
                    let isAPI = kind == .codex || kind == .api
                    let route: HTTPProbeRoute = kind == .customDirect ? .direct : .proxy(host: configuration.host, port: configuration.port)
                    return (kind, await probeHTTPService(route: route, url: url, method: isAPI ? "POST" : "GET", requestBody: isAPI ? "{}" : nil))
                }
            }
            for await (kind, result) in group {
                guard !Task.isCancelled, networkOperationID == identifier, currentProxyIdentity == identity, networkRevision == revision else { continue }
                guard kind != .custom && kind != .customDirect || customProviderBaseURL == providerURL else { continue }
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
        guard !Task.isCancelled, networkOperationID == identifier, currentProxyIdentity == identity, networkRevision == revision else { return }
        if !logEntries.isEmpty { appendLauncherLog(logEntries.joined(separator: "；")) }
        if kinds.contains(.codex) && kinds.contains(.api) {
            if websiteAlreadyChecked || kinds.contains(.website) { lastFullServiceCheck = Date() }
            automaticServiceSchedule.postpone()
        }
        guard reportSummary else { return }
        if endpoints.count == 1, let kind = endpoints.first?.0, let result = serviceResults[kind] {
            let message = "\(kind.rawValue)：\(serviceState(kind).label) · \(result.summary)"
            if result.isReachable { showStatus(message) } else { showError(message) }
            return
        }
        let preferredRoute = customProviderBypassDecision.preferredRoute
        if kinds == [.custom, .customDirect] {
            let message = "自定义服务：代理\(serviceState(.custom).label)，直连\(serviceState(.customDirect).label)。"
            let reachable = preferredRoute.map { serviceState($0) == .reachable } ?? kinds.contains { serviceState($0) == .reachable }
            if reachable { showStatus(message) } else { showError(message) }
            return
        }
        let failures: [String] = endpoints.compactMap { kind, _ in
            if kind == .custom || kind == .customDirect {
                if let preferredRoute {
                    guard kind == preferredRoute else { return nil }
                } else if serviceResults[.custom]?.isReachable != false || serviceResults[.customDirect]?.isReachable != false {
                    return nil
                }
            }
            return serviceResults[kind]?.isReachable == false ? "\(kind.rawValue)：\(serviceResults[kind]?.summary ?? "无响应")" : nil
        }
        if failures.isEmpty {
            showStatus("服务检测完成，当前规则所选线路可达。")
        } else { showError(failures.joined(separator: "；")) }
    }
}
