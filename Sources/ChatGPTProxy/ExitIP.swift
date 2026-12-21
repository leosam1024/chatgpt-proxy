import Foundation
import Network

struct ExitIP: Sendable {
    let address: String
    let location: String

    init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = object["ip"] as? String, IPv4Address(ip) != nil || IPv6Address(ip) != nil else { return nil }
        address = ip
        var country = (object["country_code"] ?? object["country"]) as? String
        if let code = country, code.count == 2 {
            country = Locale(identifier: "zh_Hans_CN").localizedString(forRegionCode: code.uppercased()) ?? code
        }
        var parts = [String]()
        for part in [country, object["region"] as? String, object["city"] as? String].compactMap({ $0 }) {
            if !part.isEmpty && !parts.contains(part) { parts.append(part) }
        }
        location = parts.joined(separator: " · ")
    }
}

enum ExitIPResult: Sendable {
    case success(ExitIP, source: String)
    case failure(String)

    static let sources = [
        URL(string: "https://ipinfo.io/json")!,
        URL(string: "https://api.ip.sb/geoip")!,
        URL(string: "https://api.ipify.org?format=json")!
    ]

    static func query(route: HTTPProbeRoute, sources: [URL] = sources) async -> ExitIPResult {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "ChatGPTProxy/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "macOS")"]
        switch route {
        case .direct:
            configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        case let .proxy(host, port):
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port
            ]
        }

        let deadline = ProcessInfo.processInfo.systemUptime + Double(httpProbeTimeoutSeconds)
        var failure = "查询超时"
        for (index, url) in sources.enumerated() {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, !Task.isCancelled else { break }
            // Reserve time for the remaining sources within one deadline per route.
            let timeout = index == sources.count - 1 ? remaining : min(1.5, remaining * 0.6)
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            do {
                let (data, response) = try await session.data(from: url, delegate: NoRedirectDelegate())
                guard let response = response as? HTTPURLResponse else { failure = "无法读取响应"; continue }
                guard response.statusCode == 200 else { failure = "HTTP \(response.statusCode)"; continue }
                guard let value = ExitIP(data) else { failure = "未返回有效 IP"; continue }
                return .success(value, source: url.host!)
            } catch let error as URLError where error.code == .timedOut {
                failure = "查询超时"
            } catch {
                failure = error.localizedDescription
            }
        }
        return .failure(failure)
    }
}

struct ExitIPReport: Sendable {
    let direct: ExitIPResult
    let proxy: ExitIPResult
    let date = Date()

    var summary: String {
        switch (direct, proxy) {
        case let (.success(a, _), .success(b, _)):
            if a.address.contains(":") != b.address.contains(":") { return "IPv4 / IPv6 不可直接比较" }
            return a.address == b.address ? "IP 相同" : "IP 不同"
        case (.failure, .failure): return "查询失败"
        default: return "部分成功"
        }
    }
}
