import Foundation
import Network

struct ExitIP: Sendable {
    let address: String
    let location: String
    let addressBytes: Data

    init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = object["ip"] as? String, !ip.utf8.contains(0),
              let bytes = IPv4Address(ip)?.rawValue ?? IPv6Address(ip)?.rawValue else { return nil }
        addressBytes = bytes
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
            guard let host = url.host else { failure = "查询地址无效"; continue }
            // Reserve time for the remaining sources within one deadline per route.
            let timeout = index == sources.count - 1 ? remaining : min(1.5, remaining * 0.6)
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            do {
                let (data, response) = try await session.metadata(for: URLRequest(url: url), delegate: NoRedirectDelegate())
                guard response.statusCode == 200 else { failure = "HTTP \(response.statusCode)"; continue }
                guard let value = ExitIP(data) else { failure = "未返回有效 IP"; continue }
                return .success(value, source: host)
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
            if a.addressBytes.count != b.addressBytes.count { return "IPv4 / IPv6 不可直接比较" }
            return a.addressBytes == b.addressBytes ? "IP 相同" : "IP 不同"
        case (.failure, .failure): return "查询失败"
        default: return "部分成功"
        }
    }
}
