import Foundation
import Darwin

struct ProxyConfiguration: Sendable {
    let host: String
    let port: Int
    let bypass: [String]
}

struct ProxyProbeIdentity: Equatable {
    let host: String?
    let port: Int?
}

func proxyEndpoint(for configuration: ProxyConfiguration) -> String {
    let host = configuration.host.contains(":") && !configuration.host.hasPrefix("[") ? "[\(configuration.host)]" : configuration.host
    return "\(host):\(configuration.port)"
}

extension URLComponents {
    var hasValidServicePort: Bool {
        // Foundation also returns nil for an explicit port larger than Int.max.
        if let port { return (1...65535).contains(port) }
        return rangeOfPort == nil
    }
}

func normalizedProxyHost(from value: String) -> String? {
    guard !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
    var host = value.trimmingCharacters(in: .whitespaces)
    if host.isEmpty { return "127.0.0.1" }
    let bracketed = host.hasPrefix("[") || host.hasSuffix("]")
    if bracketed {
        guard host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 else { return nil }
        host.removeFirst()
        host.removeLast()
    }
    if host.contains(":") {
        // 带作用域的 IPv6 在 URL 与启动参数中的转义规则不同，不能共用同一个地址。
        var address = in6_addr()
        guard !host.contains("%"), host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        return host.lowercased()
    }
    guard !bracketed, host.utf8.count <= 253 else { return nil }
    if host.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets.allSatisfy({ octet in
            guard let value = Int(octet) else { return false }
            return (0...255).contains(value) && String(value) == String(octet)
        }) else { return nil }
        var address = in_addr()
        return host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 ? host : nil
    }
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    let labels = name.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.allSatisfy({ label in
        !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
        label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
    }) else { return nil }
    return host.lowercased()
}

// ChatGPT 启动环境和 Codex .env 共用同一组键和值。Chromium 的 <local> 不是 NO_PROXY 规则。
let proxyEnvironmentKeys: Set<String> = ["http_proxy", "https_proxy", "all_proxy", "no_proxy"]

func environmentBypassList(from entries: [String]) -> String {
    entries.filter { $0 != "<local>" }.map { $0.hasPrefix("*.") ? String($0.dropFirst()) : $0 }.joined(separator: ",")
}

func proxyVariables(_ configuration: ProxyConfiguration) -> [(String, String)] {
    let proxy = "http://\(proxyEndpoint(for: configuration))"
    let bypass = environmentBypassList(from: configuration.bypass)
    return ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"].map { ($0, proxy) }
        + [("NO_PROXY", bypass), ("no_proxy", bypass)]
}
