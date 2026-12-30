import Foundation

extension ProxyModel {
    var displayedProxyPortGroups: [ProxyPortGroup] {
        let groups = ProxyPortGroup.common
        guard let port = currentProxyIdentity.port, !groups.contains(where: { $0.ports.contains(port) }) else { return groups }
        return groups + [ProxyPortGroup(name: "自定义", ports: [port])]
    }

    func portState(_ port: Int) -> PortProbeState {
        if isProbingPorts { return .checking }
        guard let result = portResults[port] else { return .unknown }
        return result.isReachable ? .open : result.connectionEstablished ? .listening : .closed
    }

    func serviceURL(_ kind: ServiceKind) -> String? {
        switch kind {
        case .website: return chatGPTWebsiteURL
        case .codex: return "https://chatgpt.com/backend-api/codex/responses"
        case .api: return "https://api.openai.com/v1/responses"
        case .custom, .customDirect: return customProviderBaseURL
        }
    }

    var customProviderBypassDecision: ProxyBypassDecision {
        guard let customProviderBaseURL else { return .unknown }
        return proxyBypassDecision(url: customProviderBaseURL, entries: preferences.bypassEntries)
    }

    func displayedResult(_ kind: ServiceKind) -> HTTPProbeResult? {
        // 定时刷新保留上次结果；手动检测才将对应行切换为“检测中”。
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
}
