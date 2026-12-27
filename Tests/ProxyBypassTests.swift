import Foundation

func runProxyBypassTests() throws {
    var checks = 0
    func check(_ url: String, _ entries: [String], _ expected: ProxyBypassDecision) throws {
        guard proxyBypassDecision(url: url, entries: entries) == expected else {
            throw NSError(domain: "ProxyBypassTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unexpected bypass decision for \(url), rules: \(entries)"])
        }
        checks += 1
    }
    try check("https://api.example.test:8443/v1", ["*.example.test"], .direct(rule: "*.example.test"))
    try check("https://example.test/v1", ["*.example.test"], .proxy)
    try check("https://notexample.test/v1", ["*.example.test"], .proxy)
    try check("https://a.example.test.evil.test/v1", ["*.example.test"], .proxy)
    try check("https://API.EXAMPLE.CN./v1", ["*.cn"], .direct(rule: "*.cn"))
    try check("https://api.example.cn/v1", [".cn"], .direct(rule: ".cn"))
    try check("https://api.example.cn/v1", ["api.example.cn"], .direct(rule: "api.example.cn"))
    try check("https://a.api.example.cn/v1", ["api.example.cn"], .proxy)
    try check("https://api.example.test/v1", ["*"], .direct(rule: "*"))
    try check("https://api.example.test:18443/v1", ["https://*.example.test:18443"], .direct(rule: "https://*.example.test:18443"))
    try check("https://api.example.test:18443/v1", ["http://*.example.test:18443"], .proxy)
    try check("https://api.example.test:18443/v1", ["*.example.test:443"], .proxy)
    try check("https://api.example.test/v1", ["*.example.test:443"], .direct(rule: "*.example.test:443"))
    try check("https://api.example.test/v1", ["*example.test"], .unknown)
    try check("https://api.example.test/v1", ["<unsupported>"], .unknown)
    try check("https://api.example.test/v1", ["<unsupported>", "*.example.test"], .direct(rule: "*.example.test"))
    try check("https://printer/v1", ["<local>"], .direct(rule: "<local>"))
    try check("https://printer.example/v1", ["<local>"], .proxy)
    try check("https://10.20.30.40/v1", ["<local>"], .proxy)
    try check("https://10.20.30.40/v1", ["10.0.0.0/8"], .direct(rule: "10.0.0.0/8"))
    try check("https://11.20.30.40/v1", ["10.0.0.0/8"], .proxy)
    try check("https://internal.example.test/v1", ["10.0.0.0/8"], .proxy)
    try check("https://10.20.30.40/v1", ["10.20.30.40/32"], .direct(rule: "10.20.30.40/32"))
    try check("https://10.20.30.41/v1", ["10.20.30.40/32"], .proxy)
    try check("https://10.20.30.40/v1", ["0.0.0.0/0"], .direct(rule: "0.0.0.0/0"))
    try check("https://10.20.30.40/v1", ["10.0.0.0/33"], .unknown)
    try check("https://[fd00::1234]:18443/v1", ["fd00::/8"], .direct(rule: "fd00::/8"))
    try check("https://[fd00::1234]:18443/v1", ["[fd00:0:0::1234]:18443"], .direct(rule: "[fd00:0:0::1234]:18443"))
    try check("https://[fd00::1234]/v1", ["fd00::1234/128"], .direct(rule: "fd00::1234/128"))
    try check("https://localhost/v1", [], .direct(rule: "本地地址（默认绕过）"))
    try check("https://127.2.3.4/v1", [], .direct(rule: "本地地址（默认绕过）"))
    try check("https://[::1]/v1", [], .direct(rule: "本地地址（默认绕过）"))
    try check("https://localhost/v1", ["<-loopback>"], .unknown)
    try check("file:///tmp/example", ["*"], .unknown)
    for (input, expected) in [
        (" api.example.cn ", ProxyBypassDecision.direct(rule: "*.example.cn")),
        ("example.cn", .proxy), ("http://example.org:8080/v1", .direct(rule: "http://example.org:8080")),
        ("10.4.5.6:443", .direct(rule: "10.0.0.0/8")), ("fd00::1", .direct(rule: "fd00::/8")),
        ("[fd00::7]:8080", .direct(rule: "fd00::/8"))
    ] {
        guard previewProxyBypass(input, entries: ["*.example.cn", "http://example.org:8080", "10.0.0.0/8", "fd00::/8"]) == expected else {
            throw NSError(domain: "ProxyBypassTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Preview failed: \(input)"])
        }
        checks += 1
    }
    for input in ["", "*.cn", "http://", "https://user:pass@example.cn", "example.org:0", "example.org:65536", "example.org:18446744073709551615", "ftp://example.org", "a b"] {
        guard previewProxyBypass(input, entries: ["*"]) == nil else {
            throw NSError(domain: "ProxyBypassTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Accepted invalid preview: \(input)"])
        }
        checks += 1
    }
    print("Proxy bypass tests: \(checks) passed")
}
