import Darwin
import Foundation

func isValidBypassEntry(_ entry: String) -> Bool {
    !entry.isEmpty && !entry.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || ",;\"'=".unicodeScalars.contains($0)
    })
}

// A prediction from the current Chromium-style list, not proof of a client's active route.
enum ProxyBypassDecision: Equatable {
    case direct(rule: String)
    case proxy
    case unknown
}

func previewProxyBypass(_ input: String, entries: [String]) -> ProxyBypassDecision? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let address = !text.hasPrefix("[") && literalAddress(text)?.count == 16 ? "[\(text)]" : text
    let value = address.contains("://") ? address : "https://" + address
    guard let url = URLComponents(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          url.user == nil, url.password == nil, let host = url.host, !host.isEmpty, normalizedProxyHost(from: host) != nil,
          url.hasValidServicePort, let absolute = url.url?.absoluteString else { return nil }
    return proxyBypassDecision(url: absolute, entries: entries)
}

private func normalizedBypassHost(_ value: String) -> String {
    var host = value.lowercased()
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    while host.hasSuffix(".") { host.removeLast() }
    return host
}

private func literalAddress(_ value: String) -> [UInt8]? {
    let host = normalizedBypassHost(value)
    for (family, length) in [(AF_INET, 4), (AF_INET6, 16)] {
        var bytes = [UInt8](repeating: 0, count: length)
        if inet_pton(family, host, &bytes) == 1 { return bytes }
    }
    return nil
}

private func matchesCIDR(host: String, rule: String) -> Bool? {
    let parts = rule.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let network = literalAddress(String(parts[0])), let prefix = Int(parts[1]), (0...network.count * 8).contains(prefix) else { return nil }
    guard let address = literalAddress(host), address.count == network.count else { return false }
    for index in network.indices {
        let bits = min(8, max(0, prefix - index * 8))
        let mask = bits == 0 ? UInt8(0) : UInt8(truncatingIfNeeded: 0xff << (8 - bits))
        if address[index] & mask != network[index] & mask { return false }
    }
    return true
}

private func matchesBypassRule(_ original: String, host: String, scheme: String, port: Int) -> Bool? {
    var rule = original.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if rule == "<local>" { return !host.contains(".") && literalAddress(host) == nil }
    if let separator = rule.range(of: "://") {
        guard String(rule[..<separator.lowerBound]) == scheme else { return false }
        rule = String(rule[separator.upperBound...])
    }
    if rule.contains("/") { return matchesCIDR(host: host, rule: rule) }
    if rule.hasPrefix("[") {
        guard let closing = rule.firstIndex(of: "]") else { return nil }
        let suffix = rule[rule.index(after: closing)...]
        if !suffix.isEmpty {
            guard suffix.first == ":", let rulePort = Int(suffix.dropFirst()), (1...65535).contains(rulePort) else { return nil }
            guard rulePort == port else { return false }
        }
        rule = String(rule[...closing])
    } else if rule.filter({ $0 == ":" }).count == 1, let separator = rule.lastIndex(of: ":") {
        guard let rulePort = Int(rule[rule.index(after: separator)...]), (1...65535).contains(rulePort) else { return nil }
        guard rulePort == port else { return false }
        rule = String(rule[..<separator])
    }
    rule = normalizedBypassHost(rule)
    if rule == "*" { return true }
    if rule.hasPrefix("*.") { rule.removeFirst() }
    if rule.hasPrefix("."), rule.count > 1, !rule.contains("*") { return host.hasSuffix(rule) }
    if rule.contains("*") || rule.contains("<") || rule.contains(">") || rule.isEmpty { return nil }
    if let ruleAddress = literalAddress(rule) { return literalAddress(host) == ruleAddress }
    return host == rule
}

func proxyBypassDecision(url value: String, entries: [String]) -> ProxyBypassDecision {
    guard let url = URL(string: value), let rawHost = url.host, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return .unknown }
    let host = normalizedBypassHost(rawHost)
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    // Subtractive rules change Chromium's implicit bypass semantics and need a full resolver.
    guard !entries.contains(where: { $0.lowercased() == "<-loopback>" }) else { return .unknown }
    var hasUnknownRule = false
    for rule in entries {
        switch matchesBypassRule(rule, host: host, scheme: scheme, port: port) {
        case true?: return .direct(rule: rule)
        case false?: break
        case nil: hasUnknownRule = true
        }
    }
    let implicitRules = ["127.0.0.0/8", "169.254.0.0/16", "::1/128", "fe80::/10"]
    if host == "localhost" || host.hasSuffix(".localhost") || implicitRules.contains(where: { matchesCIDR(host: host, rule: $0) == true }) {
        return .direct(rule: "本地地址（默认绕过）")
    }
    return hasUnknownRule ? .unknown : .proxy
}
