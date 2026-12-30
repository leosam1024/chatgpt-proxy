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

let chatGPTWebsiteURL = "https://chatgpt.com/"

enum ServiceKind: String, CaseIterable, Sendable {
    case website = "ChatGPT 官网"
    case codex = "Codex（ChatGPT 登录）"
    case api = "Codex（API Key）"
    case custom = "Codex（自定义 Provider · 代理）"
    case customDirect = "Codex（自定义 Provider · 直连）"

    static let customRoutes: [Self] = [.custom, .customDirect]

    var isCustom: Bool { Self.customRoutes.contains(self) }

    func probe(url: String, proxy: ProxyConfiguration) async -> HTTPProbeResult {
        let route: HTTPProbeRoute = self == .customDirect ? .direct : .proxy(host: proxy.host, port: proxy.port)
        // 官方 Responses 接口只发送空 JSON，不携带 API Key 或用户输入。
        if self == .codex || self == .api {
            return await probeHTTPService(route: route, url: url, method: "POST", requestBody: "{}")
        }
        return await probeHTTPService(route: route, url: url)
    }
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

struct ProxyPortGroup: Identifiable {
    let name: String
    let ports: [Int]

    var id: String { name }

    static let common = [
        ProxyPortGroup(name: "Clash / Mihomo", ports: [7890, 7891, 7892, 7893, 7894]),
        ProxyPortGroup(name: "Clash Verge Rev", ports: [7897, 7898, 7899]),
        ProxyPortGroup(name: "Shadowsocks", ports: [1080]),
        ProxyPortGroup(name: "v2rayN", ports: [10808, 10809]),
        ProxyPortGroup(name: "Surge Mac", ports: [6152, 6153])
    ]
}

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
