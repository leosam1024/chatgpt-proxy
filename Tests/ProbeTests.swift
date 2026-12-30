import Darwin
import Foundation

private func requireProbe(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw NSError(domain: "ProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

// Bind port zero so the kernel chooses an available port. A bound non-listening socket
// is also useful for a deterministic connection-refused test without racing another process.
private func boundProbeSocket() throws -> (descriptor: Int32, port: Int) {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bindResult = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0 else {
        let error = errno
        Darwin.close(descriptor)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    var addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(descriptor, $0, &addressLength) }
    }
    guard nameResult == 0 else {
        let error = errno
        Darwin.close(descriptor)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    return (descriptor, Int(UInt16(bigEndian: address.sin_port)))
}

private final class LocalProbeProxy: @unchecked Sendable {
    enum BodyMode { case complete, stalled, truncated, streamed }
    let port: Int
    var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }
    private let listener: Int32
    private let responseStatus: Int?
    private let bodyMode: BodyMode
    private let body: String
    private let lock = NSLock()
    private let completion = DispatchGroup()
    private var stopped = false
    private var recordedRequest: String?
    private var responseWritten = false

    init(status: Int?, bodyMode: BodyMode = .complete, body: String = "") throws {
        let socket = try boundProbeSocket()
        port = socket.port
        listener = socket.descriptor
        responseStatus = status
        self.bodyMode = bodyMode
        self.body = body
        guard Darwin.listen(listener, 1) == 0 else {
            let error = errno
            Darwin.close(listener)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        completion.enter()
        DispatchQueue.global(qos: .userInitiated).async { self.serve() }
    }

    var request: String? {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequest
    }

    var didSendResponse: Bool {
        lock.lock()
        defer { lock.unlock() }
        return responseWritten
    }

    private var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        _ = completion.wait(timeout: .now() + 2)
    }

    private func readable(_ descriptor: Int32) -> Bool {
        var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return Darwin.poll(&pollDescriptor, 1, 50) > 0
    }

    private func serve() {
        defer {
            Darwin.close(listener)
            completion.leave()
        }
        while !shouldStop && !readable(listener) { }
        guard !shouldStop else { return }
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { Darwin.close(client) }
        var suppressSIGPIPE: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &suppressSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
        var bytes = [UInt8](repeating: 0, count: 4_096)
        var received = Data()
        while !shouldStop && received.count < 16_384 {
            guard readable(client) else { continue }
            let count = Darwin.recv(client, &bytes, bytes.count, 0)
            guard count > 0 else { return }
            received.append(contentsOf: bytes.prefix(count))
            if received.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard !shouldStop else { return }
        lock.lock()
        recordedRequest = String(data: received, encoding: .utf8)
        lock.unlock()
        if let responseStatus {
            let content = bodyMode == .complete || bodyMode == .streamed ? body : "x"
            let length = bodyMode == .streamed ? "" : "Content-Length: \(bodyMode == .complete ? body.utf8.count : 100)\r\n"
            let response = Data("HTTP/1.1 \(responseStatus) Test\r\n\(length)Connection: close\r\n\r\n\(content)".utf8)
            response.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var sent = 0
                while sent < buffer.count {
                    let count = Darwin.send(client, base.advanced(by: sent), buffer.count - sent, 0)
                    guard count > 0 else { break }
                    sent += count
                }
            }
            lock.lock()
            responseWritten = true
            lock.unlock()
        }
        if responseStatus == nil || bodyMode == .stalled {
            // Keep the request pending until cancellation closes curl's connection.
            while !shouldStop {
                guard readable(client) else { continue }
                if Darwin.recv(client, &bytes, bytes.count, 0) <= 0 { return }
            }
        }
    }
}

private func waitForProxyRequest(_ proxy: LocalProbeProxy) async throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while proxy.request == nil && ProcessInfo.processInfo.systemUptime < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    try requireProbe(proxy.request != nil, "Local proxy did not receive the test request")
}

// Run serially: the NO_PROXY regression temporarily changes this test process's
// environment, then restores both values exactly. Requests stay on loopback.
func runProbeTests() async throws {
    do {
        let refused = interpretedHTTPProbe(fields: ["000", "000", "0", "", "0", "0"], exitCode: 7, cancelled: false, isDirect: false, usesTLS: true, elapsed: 0.01)
        try requireProbe(!refused.connectionEstablished && refused.diagnostics.first?.state == .failed, "A refused proxy connection must not claim a reachable port")
        let pending = interpretedHTTPProbe(fields: ["000", "000", "0", "127.0.0.1", "0.001", "0"], exitCode: 28, cancelled: false, isDirect: false, usesTLS: true, elapsed: 3)
        try requireProbe(pending.connectionEstablished && pending.diagnostics[1].state == .unknown && pending.diagnostics[1].detail.contains("无法确认"), "TCP success alone cannot identify a tunnel timeout's cause")
        let tls = interpretedHTTPProbe(fields: ["000", "200", "0", "127.0.0.1", "0.001", "0"], exitCode: 60, cancelled: false, isDirect: false, usesTLS: true, elapsed: 0.05)
        try requireProbe(tls.connectionEstablished && tls.connectStatusCode == 200 && tls.diagnostics[1].state == .passed && tls.diagnostics[2].state == .failed && tls.statusCode == nil, "Successful CONNECT followed by certificate failure must be separate from target HTTP")
        let denied = interpretedHTTPProbe(fields: ["502", "502", "0", "127.0.0.1", "0.001", "0"], exitCode: 56, cancelled: false, isDirect: false, usesTLS: true, elapsed: 0.05)
        try requireProbe(!denied.isReachable && denied.connectionEstablished && denied.statusCode == nil && denied.connectStatusCode == 502 && denied.diagnostics[1].state == .failed, "A proxy-generated CONNECT failure must not become a target HTTP response")
    }
    do {
        let target = try LocalProbeProxy(status: 401)
        defer { target.stop() }
        let rawURL = "http://127.0.0.1:\(target.port)/v1/models?api_key=must-not-be-sent&token=private-token"
        let provider = providerEndpoint(in: "[model_providers.private]\nbase_url='\(rawURL)'\n")!
        let result = await probeHTTPService(route: .direct, url: provider.url)
        try requireProbe(target.request?.hasPrefix("GET /v1/models HTTP/") == true && target.request?.contains("must-not-be-sent") == false && target.request?.contains("private-token") == false, "Automatic provider probes must send only the query-free URL")
        try requireProbe(result.isReachable && result.statusCode == 401 && !result.summary.contains("private-token"), "A login-required endpoint remains network-reachable without leaking query values")
    }
    do {
        let proxy = try LocalProbeProxy(status: 403)
        let limited = try LocalProbeProxy(status: 429, bodyMode: .stalled)
        let malformed = try LocalProbeProxy(status: 200, body: #"{"ip":"not-an-ip"}"#)
        let target = try LocalProbeProxy(status: 200, body: #"{"ip":"2001:db8::7","country_code":"CN","region":"Beijing","city":"Beijing"}"#)
        let unused = try LocalProbeProxy(status: 200)
        defer { proxy.stop(); limited.stop(); malformed.stop(); target.stop(); unused.stop() }
        _ = await ExitIPResult.query(route: .proxy(host: "127.0.0.1", port: proxy.port), sources: [URL(string: "https://example.invalid/")!])
        let result = await ExitIPResult.query(route: .direct, sources: [limited.url, malformed.url, target.url, unused.url])
        try requireProbe(proxy.request?.contains("CONNECT example.invalid:443") == true && target.request != nil, "Exit checks must use their selected routes")
        try requireProbe(limited.request != nil && malformed.request != nil && unused.request == nil, "Retry rate limits and invalid IPs, then stop at first success")
        guard case let .success(ip, _) = result else { throw NSError(domain: "Expected a valid fallback IP", code: 1) }
        let country = Locale(identifier: "zh_Hans_CN").localizedString(forRegionCode: "CN")!
        try requireProbe(ip.address == "2001:db8::7" && ip.location == "\(country) · Beijing", "Show the IPv6 address, country and distinct regions")
        let sameIP = ExitIP(Data(#"{"ip":"2001:0db8:0000:0000:0000:0000:0000:0007"}"#.utf8))
        guard let sameIP else { throw NSError(domain: "Expected a long-form IPv6 address", code: 1) }
        let report = ExitIPReport(direct: result, proxy: .success(sameIP, source: "test"))
        try requireProbe(report.summary == "IP 相同", "Equivalent IPv6 addresses can use different text forms")
        try requireProbe(ExitIP(Data(#"{"ip":"192.0.2.1\u0000invalid"}"#.utf8)) == nil, "An IP must not be truncated at an embedded NUL")
        let primary = ExitIP(Data(#"{"ip":"192.0.2.1","country":"US","region":"California"}"#.utf8))
        let addressOnly = ExitIP(Data(#"{"ip":"192.0.2.2"}"#.utf8))
        try requireProbe(primary?.location == "美国 · California" && addressOnly?.address == "192.0.2.2" && addressOnly?.location == "", "Support IPinfo and IP-only responses")
    }
    do {
        let full = #"{"ip":"192.0.2.1","extra":""# + String(repeating: "x", count: 300_000) + #""}"#
        let oversized = try LocalProbeProxy(status: 200, bodyMode: .streamed, body: full)
        let healthy = try LocalProbeProxy(status: 200, body: #"{"ip":"192.0.2.2"}"#)
        defer { oversized.stop(); healthy.stop() }
        let result = await ExitIPResult.query(route: .direct, sources: [oversized.url, healthy.url])
        guard case let .success(ip, _) = result else { throw NSError(domain: "Expected a valid fallback after a large response", code: 1) }
        try requireProbe(ip.address == "192.0.2.2" && oversized.request != nil, "Bound streamed IP responses even without Content-Length")
    }
    do {
        let slow = try LocalProbeProxy(status: nil)
        let unused = try LocalProbeProxy(status: 200)
        defer { slow.stop(); unused.stop() }
        let pending = Task { await ExitIPResult.query(route: .direct, sources: [slow.url, unused.url]) }
        try await waitForProxyRequest(slow)
        pending.cancel()
        _ = await pending.value
        try requireProbe(unused.request == nil, "Closing an exit check must not contact another IP service")
    }
    do {
        let servers = try (0..<3).map { _ in try LocalProbeProxy(status: nil) }
        defer { servers.forEach { $0.stop() } }
        let start = ProcessInfo.processInfo.systemUptime
        let result = await ExitIPResult.query(route: .direct, sources: servers.map(\.url))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        if case .success = result { try requireProbe(false, "Unresponsive exit sources cannot provide a valid IP") }
        try requireProbe(servers.allSatisfy { $0.request != nil } && elapsed >= 2.5 && elapsed < 4.5, "Exit sources must share a three-second deadline: \(elapsed)")
    }
    let targetURL = "http://127.0.0.1:1/probe"
    for code in [200, 401, 403, 503, 407] {
        let proxy = try LocalProbeProxy(status: code)
        defer { proxy.stop() }
        let result = await probeHTTPService(route: .proxy(host: "127.0.0.1", port: proxy.port), url: targetURL)
        try requireProbe(result.statusCode == code, "Expected HTTP \(code), received \(String(describing: result.statusCode))")
        try requireProbe(result.connectionEstablished, "An HTTP response proves the proxy TCP connection succeeded")
        try requireProbe(result.isReachable == (code != 407), "Incorrect reachability for HTTP \(code)")
        try requireProbe((result.latencyMilliseconds != nil) == (code != 407), "Incorrect latency availability for HTTP \(code)")
        try requireProbe(proxy.request?.hasPrefix("GET \(targetURL) HTTP/") == true, "Request did not use the HTTP proxy request form")
        if code == 407 { try requireProbe(result.failure?.contains("407") == true, "Proxy authentication failure must be explained") }
    }

    for connectStatus in [407, 502, 200] {
        let proxy = try LocalProbeProxy(status: connectStatus)
        defer { proxy.stop() }
        let result = await probeHTTPService(route: .proxy(host: "127.0.0.1", port: proxy.port), url: "https://example.test/probe")
        try requireProbe(proxy.request?.hasPrefix("CONNECT example.test:443 HTTP/") == true, "HTTPS regression must exercise CONNECT")
        try requireProbe(!result.isReachable && result.latencyMilliseconds == nil, "CONNECT responses alone must not prove target reachability")
        if connectStatus == 407 {
            try requireProbe(result.statusCode == 407 && result.failure == "HTTP 407 · 代理需要认证", "CONNECT 407 must explain that the proxy requires authentication")
        } else {
            try requireProbe(result.connectionEstablished && result.connectStatusCode == connectStatus && result.statusCode == nil, "CONNECT alone must not appear as a target HTTP response")
        }
    }

    for bodyMode: LocalProbeProxy.BodyMode in [.stalled, .truncated] {
        let server = try LocalProbeProxy(status: 200, bodyMode: bodyMode)
        defer { server.stop() }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = await probeHTTPService(route: .direct, url: "http://127.0.0.1:\(server.port)/probe")
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        try requireProbe(result.isReachable && result.statusCode == 200 && result.failure == nil, "A target HTTP response remains reachable when its body stalls or truncates")
        try requireProbe(result.latencyMilliseconds != nil && result.latencyMilliseconds! < 2_000, "Latency must measure response arrival rather than waiting for the response body")
        if bodyMode == .stalled { try requireProbe(elapsed >= 2.5 && elapsed < 5, "Stalled bodies must still respect the three-second total deadline") }
    }

    do {
        let server = try LocalProbeProxy(status: 200, bodyMode: .stalled)
        defer { server.stop() }
        let pending = Task { await probeHTTPService(route: .direct, url: "http://127.0.0.1:\(server.port)/probe") }
        defer { pending.cancel() }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !server.didSendResponse && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try requireProbe(server.didSendResponse, "Cancellation regression must send target HTTP headers before cancellation")
        pending.cancel()
        let result = await pending.value
        try requireProbe(!result.isReachable && result.failure == "已取消" && result.latencyMilliseconds == nil, "Cancellation must dominate an already received HTTP response")
    }

    do {
        let oldUppercase = getenv("NO_PROXY").map { String(cString: $0) }
        let oldLowercase = getenv("no_proxy").map { String(cString: $0) }
        defer {
            if let oldUppercase { setenv("NO_PROXY", oldUppercase, 1) } else { unsetenv("NO_PROXY") }
            if let oldLowercase { setenv("no_proxy", oldLowercase, 1) } else { unsetenv("no_proxy") }
        }
        setenv("NO_PROXY", "*", 1)
        setenv("no_proxy", "*", 1)
        let proxy = try LocalProbeProxy(status: 200)
        defer { proxy.stop() }
        let result = await probeHTTPService(route: .proxy(host: "127.0.0.1", port: proxy.port), url: targetURL)
        try requireProbe(result.isReachable && proxy.request != nil, "NO_PROXY=* bypassed the explicitly selected proxy")
    }

    do {
        let proxy = try LocalProbeProxy(status: 502)
        let target = try LocalProbeProxy(status: 201)
        defer { proxy.stop(); target.stop() }
        let keys = Array(proxyEnvironmentKeys) + proxyEnvironmentKeys.map { $0.uppercased() }
        let savedEnvironment = keys.map { key in (key, getenv(key).map { String(cString: $0) }) }
        defer {
            for (key, value) in savedEnvironment {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        for key in keys { setenv(key, key.lowercased() == "no_proxy" ? "" : "http://127.0.0.1:\(proxy.port)", 1) }
        let url = "http://127.0.0.1:\(target.port)/probe"
        let directResult = await probeHTTPService(route: .direct, url: url)
        try requireProbe(directResult.isReachable && directResult.statusCode == 201, "Direct requests must reach the target despite inherited proxies")
        try requireProbe(target.request?.hasPrefix("GET /probe HTTP/") == true, "Direct requests must use the origin request form")
        try requireProbe(proxy.request == nil, "Direct requests must not touch the proxy")
        let proxyResult = await probeHTTPService(route: .proxy(host: "127.0.0.1", port: proxy.port), url: url)
        try requireProbe(proxyResult.statusCode == 502 && proxy.request?.hasPrefix("GET \(url) HTTP/") == true, "Proxy and direct probes of one URL must use separate routes and results")
        try requireProbe(directResult.directPeerIP == "127.0.0.1" && proxyResult.directPeerIP == nil, "Only the direct peer is a known destination IP")
    }

    do {
        let closedPort = try boundProbeSocket()
        defer { Darwin.close(closedPort.descriptor) }
        let result = await probeHTTPService(route: .proxy(host: "127.0.0.1", port: closedPort.port), url: targetURL)
        try requireProbe(!result.isReachable && !result.connectionEstablished && result.statusCode == nil && result.failure != nil, "A non-listening port must fail with a diagnostic")
        let directResult = await probeHTTPService(route: .direct, url: "http://127.0.0.1:\(closedPort.port)/probe")
        try requireProbe(!directResult.isReachable && directResult.directPeerIP == nil && directResult.statusCode == nil && directResult.failure != nil && !directResult.summary.contains("代理"), "A failed direct request must report a target/timeout failure rather than a proxy: \(directResult.summary)")
    }

    do {
        let proxy = try LocalProbeProxy(status: nil)
        defer { proxy.stop() }
        let pending = Task { await probeHTTPService(route: .proxy(host: "127.0.0.1", port: proxy.port), url: targetURL) }
        defer { pending.cancel() }
        try await waitForProxyRequest(proxy)
        let cancelledAt = ProcessInfo.processInfo.systemUptime
        pending.cancel()
        let result = await pending.value
        let cancellationSeconds = ProcessInfo.processInfo.systemUptime - cancelledAt
        try requireProbe(!result.isReachable, "Cancelled request must not be reachable")
        try requireProbe(result.failure == "已取消", "Cancelled request must be reported as cancelled")
        try requireProbe(cancellationSeconds < 2, "Cancellation took \(cancellationSeconds) seconds instead of terminating promptly")
    }
    do {
        let target = try LocalProbeProxy(status: nil)
        defer { target.stop() }
        let pending = Task { await probeHTTPService(route: .direct, url: "http://127.0.0.1:\(target.port)/probe") }
        defer { pending.cancel() }
        try await waitForProxyRequest(target)
        let cancelledAt = ProcessInfo.processInfo.systemUptime
        pending.cancel()
        let result = await pending.value
        try requireProbe(result.failure == "已取消" && ProcessInfo.processInfo.systemUptime - cancelledAt < 2, "Direct requests must cancel promptly")
    }
    for isDirect in [false, true] {
        let pendingServer = try LocalProbeProxy(status: nil)
        defer { pendingServer.stop() }
        let route: HTTPProbeRoute = isDirect ? .direct : .proxy(host: "127.0.0.1", port: pendingServer.port)
        let url = isDirect ? "http://127.0.0.1:\(pendingServer.port)/probe" : targetURL
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = await probeHTTPService(route: route, url: url)
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        try requireProbe(result.connectionEstablished && pendingServer.request != nil, "Timeout regression must exercise a connected server that never responds")
        try requireProbe(!result.isReachable && result.failure == "连接超时（最多 3 秒）", "Both routes must enforce and report the three-second total timeout: \(result.summary)")
        try requireProbe(elapsed >= 2.5 && elapsed < 5, "The three-second deadline took \(elapsed) seconds")
    }
    print("Probe tests passed: exit IP fallback, direct peer IP, HTTP/CONNECT classification, partial bodies and latency, forced routes, environment isolation, closed port, cancellation, three-second deadlines")
}
