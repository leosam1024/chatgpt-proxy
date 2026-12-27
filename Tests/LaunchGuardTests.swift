import Darwin
import Foundation

private func requireGuard(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw NSError(domain: "LaunchGuardTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

private final class GuardTestController: @unchecked Sendable {
    let port: Int
    private let listener: Int32
    private let done = DispatchGroup()
    private let lock = NSLock()
    private var received = ""
    var request: String { lock.lock(); defer { lock.unlock() }; return received }

    init(status: Int = 200, body: String = "", stall: Bool = false, redirect: String? = nil) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        listener = descriptor
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else { close(descriptor); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { close(descriptor); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        port = Int(UInt16(bigEndian: address.sin_port))
        done.enter()
        DispatchQueue.global().async {
            defer { close(self.listener); self.done.leave() }
            var readiness = pollfd(fd: self.listener, events: Int16(POLLIN), revents: 0)
            guard poll(&readiness, 1, 2000) > 0 else { return }
            let client = accept(self.listener, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = recv(client, &buffer, buffer.count, 0)
            if count > 0 {
                self.lock.lock()
                self.received = String(decoding: buffer.prefix(count), as: UTF8.self)
                self.lock.unlock()
            }
            if stall { Thread.sleep(forTimeInterval: 0.8); return }
            let location = redirect.map { "Location: \($0)\r\n" } ?? ""
            let reply = "HTTP/1.1 \(status) Test\r\n\(location)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            reply.withCString { _ = send(client, $0, reply.utf8.count, 0) }
        }
    }

    func finish() { _ = done.wait(timeout: .now() + 3) }
}

func runLaunchGuardTests() async throws {
    let restarted = GuardNotice.restartResult(restarted: true, message: "直接打开时未指定代理，且 Clash TUN 已关闭。")
    let notRestarted = GuardNotice.restartResult(restarted: false, message: "代理检测未通过。")
    try requireGuard(restarted.kind == .restarted && restarted.title.contains("已通过代理重启") && !restarted.message.contains("请"), "Successful restart must report the final result without asking for manual intervention")
    try requireGuard(notRestarted.kind == .attention && notRestarted.title == "未能自动重启 ChatGPT" && notRestarted.message == "代理检测未通过。", "Failed restart must retain the reason without claiming success")
    let exited = GuardNotice.exitResult(accepted: true, exited: true)
    let pendingNotice = GuardNotice.exitResult(accepted: true, exited: false)
    let rejected = GuardNotice.exitResult(accepted: false, exited: false)
    try requireGuard(exited.title == "ChatGPT 已退出" && exited.message.contains("TUN 已关闭"), "Confirmed exit notice must explain its cause")
    try requireGuard(pendingNotice.title == "ChatGPT 尚未退出" && pendingNotice.message.contains("2 秒"), "Pending exit must not claim the app exited")
    try requireGuard(rejected.title == "ChatGPT 尚未退出" && rejected.message.contains("未接受"), "Rejected termination must report failure")
    try requireGuard(GuardNotice.preview.message.contains("没有退出任何应用"), "Preview must be clearly distinguished from a real exit")
    try requireGuard(launchProxyArguments(["ChatGPT"]) == .missing, "No arguments must require a TUN check")
    try requireGuard(launchProxyArguments(["ChatGPT", "--proxy-server=http=127.0.0.1:7890;https=127.0.0.1:7890"]) == .configured, "Launcher proxy arguments must pass")
    try requireGuard(launchProxyArguments(["ChatGPT", "--proxy-server", "socks5://127.0.0.1:7897"]) == .configured, "Separate proxy value must pass")
    for options in [["--proxy-server="], ["--proxy-server"], ["--proxy-server=direct://"], ["--proxy-server=127.0.0.1:99999"], ["--proxy-server=127.0.0.1:7890", "--no-proxy-server"], ["--proxy-pac-url=http://localhost/proxy.pac"], ["--proxy-server=127.0.0.1:7890", "--proxy-server=127.0.0.1:7897"]] {
        try requireGuard(launchProxyArguments(["ChatGPT"] + options) == .unknown, "Ambiguous proxy options must not terminate: \(options)")
    }
    try requireGuard(launchProxyArguments(["ChatGPT", "--", "--proxy-server=127.0.0.1:7890"]) == .missing, "Positional text is not a proxy switch")
    let endpoint = "127.0.0.1:7890"
    let rules = ["localhost", "*.example.org"]
    let flags = chatGPTProxyArguments(endpoint: endpoint, bypass: rules)
    let running = proxyLaunchFlags(["ChatGPT", "-psn_1"] + flags + ["--", "--proxy-server=ignored"])
    try requireGuard(ProxyApplicationState(arguments: [running], endpoint: endpoint, bypass: rules) == .applied, "Compare only ChatGPT launch switches, not other arguments")
    try requireGuard(ProxyApplicationState(arguments: [running], endpoint: endpoint, bypass: ["localhost"]) == .pending, "A rule change needs a restart even if the proxy is unchanged")
    try requireGuard(ProxyApplicationState(arguments: [running], endpoint: "127.0.0.1:7897", bypass: rules) == .pending, "A new port needs a restart")
    try requireGuard(ProxyApplicationState(arguments: [running, nil], endpoint: endpoint, bypass: rules) == .unknown, "Never claim all clients applied the proxy if one is unreadable")
    var count: Int32 = 2
    var bytes = withUnsafeBytes(of: &count) { Array($0) }
    bytes += Array("/Applications/ChatGPT.app/Contents/MacOS/ChatGPT\0\0ChatGPT\0--proxy-server=127.0.0.1:7890\0SECRET=not-an-argument\0".utf8)
    try requireGuard(decodeLaunchArguments(bytes) == ["ChatGPT", "--proxy-server=127.0.0.1:7890"], "argv decoder must exclude environment")
    try requireGuard(decodeLaunchArguments([1, 0, 0, 0, 65]) == nil, "Truncated argv must be unknown")
    try requireGuard(launchGuardControllerURL("http://127.0.0.1:9090")?.path == "/configs", "Loopback controller must target /configs")
    try requireGuard(launchGuardControllerURL("http://[::1]:9090") != nil, "IPv6 loopback controller must work")
    for address in ["https://127.0.0.1:9090", "http://example.com:9090", "http://u:p@localhost:9090", "http://localhost:9090/other"] {
        try requireGuard(launchGuardControllerURL(address) == nil, "Controller must stay local and use explicit endpoint")
    }
    try requireGuard(launchGuardTUNEnabled(Data(#"{"tun":{"enable":false}}"#.utf8)) == false, "TUN false must be explicit")
    for json in [#"{"tun":{"enable":0}}"#, #"{"tun":{"enable":"false"}}"#, "{}", "invalid"] {
        try requireGuard(launchGuardTUNEnabled(Data(json.utf8)) == nil, "Malformed TUN state must be unknown")
    }
    let controller = try GuardTestController(body: #"{"tun":{"enable":false}}"#)
    for invalid in ["a\r\nb", "a\u{0}b"] {
        let result = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(controller.port)", secret: invalid)
        try requireGuard(result == .failure(.invalidSecret), "Control characters never reach an HTTP header")
    }
    let enabled = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(controller.port)", secret: "test-only")
    controller.finish()
    try requireGuard(enabled == .success(false), "Live local controller false response must be recognized")
    try requireGuard(controller.request.contains("GET /configs ") && controller.request.contains("Bearer test-only"), "Controller request must carry auth and correct path")
    let active = try GuardTestController(body: #"{"tun":{"enable":true}}"#)
    let monitor = await LaunchGuard()
    var settings = LaunchGuardSettings(enabled: true, controller: "http://127.0.0.1:\(active.port)")
    await monitor.configure(settings, restart: false) { (nil, "") }
    let beforeCheck = await monitor.status
    await monitor.checkController()
    let activeResult = await monitor.controllerResult
    let afterCheck = await monitor.status
    try requireGuard(afterCheck == beforeCheck, "A manual TUN check must not overwrite the guard decision")
    settings.secret = "new-test-secret"
    await monitor.configure(settings, restart: false) { (nil, "") }
    let stale = await monitor.controllerResult
    try requireGuard(stale == nil, "Changed controller credentials invalidate the previous check")
    active.finish()
    try requireGuard(activeResult == .success(true), "Live local controller true response must be recognized")
    let delayed = try GuardTestController(stall: true)
    settings.controller = "http://127.0.0.1:\(delayed.port)"
    await monitor.configure(settings, restart: false) { (nil, "") }
    let inFlight = Task { await monitor.checkController() }
    for _ in 0..<100 where delayed.request.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
    try requireGuard(!delayed.request.isEmpty, "The controller must receive the probe before switching")
    settings.controller = "http://127.0.0.1:\(active.port)"
    await monitor.configure(settings, restart: false) { (nil, "") }
    await inFlight.value
    let lateResult = await monitor.controllerResult
    try requireGuard(lateResult == nil, "A late timeout from a replaced controller must not appear under the new address")
    let unauthorized = try GuardTestController(status: 401, body: #"{"tun":{"enable":false}}"#)
    let unauthorizedResult = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(unauthorized.port)", secret: "")
    unauthorized.finish()
    try requireGuard(unauthorizedResult == .failure(.http(401)), "Unauthorized state must not terminate an application")
    let redirect = try GuardTestController(status: 302, redirect: "http://127.0.0.1:\(controller.port)/configs")
    let redirected = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(redirect.port)", secret: "test-only")
    redirect.finish()
    try requireGuard(redirected == .failure(.http(302)), "Redirect must remain unknown")
    let disconnected = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(redirect.port)", secret: "")
    try requireGuard(disconnected == .failure(.unreachable), "Closed control port must be distinguished from timeout")
    let malformed = try GuardTestController(body: "{}")
    let missingState = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(malformed.port)", secret: "")
    malformed.finish()
    try requireGuard(missingState == .failure(.invalidResponse), "Missing TUN state is not a network failure")
    let oversized = try GuardTestController(body: #"{"tun":{"enable":false}}"# + String(repeating: " ", count: 1024 * 1024))
    let oversizedState = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(oversized.port)", secret: "")
    oversized.finish()
    try requireGuard(oversizedState == .failure(.invalidResponse), "An oversized response cannot trigger a client exit")
    let stalled = try GuardTestController(stall: true)
    let start = Date()
    let timedOut = await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(stalled.port)", secret: "")
    let elapsed = Date().timeIntervalSince(start)
    stalled.finish()
    try requireGuard(timedOut == .failure(.timeout) && elapsed < 1.5, "Stalled controller must not block for seconds")
    let cancelled = try GuardTestController(stall: true)
    let cancellationStart = Date()
    let pending = Task { await queryLaunchGuardTUN(controller: "http://127.0.0.1:\(cancelled.port)", secret: "") }
    try await Task.sleep(nanoseconds: 50_000_000)
    pending.cancel()
    let cancelledResult = await pending.value
    let cancellationElapsed = Date().timeIntervalSince(cancellationStart)
    cancelled.finish()
    try requireGuard(cancelledResult == .failure(.cancelled) && cancellationElapsed < 1.5, "Cancelled query must return unknown promptly")
    print("Launch guard tests passed; no application was terminated")
}
