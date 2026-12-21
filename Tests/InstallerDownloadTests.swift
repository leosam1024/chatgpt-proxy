import CFNetwork
import Darwin
import Foundation

private func requireInstallerDownload(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw NSError(domain: "InstallerDownloadTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

private final class InstallerDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [(Int64, Int64?)] = []
    func append(_ received: Int64, _ expected: Int64?) { lock.lock(); snapshots.append((received, expected)); lock.unlock() }
    var values: [(Int64, Int64?)] { lock.lock(); defer { lock.unlock() }; return snapshots }
}

private final class InstallerTestServer: @unchecked Sendable {
    let port: Int
    private let listener: Int32
    private let response: Data?
    private let lock = NSLock()
    private let completion = DispatchGroup()
    private var stopped = false
    private var recordedRequest: String?

    init(status: Int = 200, body: Data = Data("installer fixture".utf8), location: String? = nil, hang: Bool = false, extraContentLength: Int = 0) throws {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        guard listener >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(listener, 1) == 0 else {
            let error = errno
            Darwin.close(listener)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(listener, $0, &length) }
        }
        guard named == 0 else {
            let error = errno
            Darwin.close(listener)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        let locationHeader = location.map { "Location: \($0)\r\n" } ?? ""
        response = hang ? nil : Data("HTTP/1.1 \(status) Test\r\nContent-Length: \(body.count + extraContentLength)\r\nContent-Type: application/octet-stream\r\n\(locationHeader)Connection: close\r\n\r\n".utf8) + body
        completion.enter()
        DispatchQueue.global(qos: .userInitiated).async { self.serve() }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/ChatGPTInstaller.dmg")! }
    var request: String? { lock.lock(); defer { lock.unlock() }; return recordedRequest }
    private var shouldStop: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped = true; lock.unlock(); _ = completion.wait(timeout: .now() + 2) }

    private func readable(_ descriptor: Int32) -> Bool {
        var descriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return Darwin.poll(&descriptor, 1, 25) > 0
    }

    private func serve() {
        defer { Darwin.close(listener); completion.leave() }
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
        lock.lock(); recordedRequest = String(data: received, encoding: .utf8); lock.unlock()
        if let response {
            response.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var sent = 0
                while sent < buffer.count {
                    let count = Darwin.send(client, base.advanced(by: sent), buffer.count - sent, 0)
                    guard count > 0 else { return }
                    sent += count
                }
            }
        } else {
            while !shouldStop {
                guard readable(client) else { continue }
                if Darwin.recv(client, &bytes, bytes.count, 0) <= 0 { return }
            }
        }
    }
}

func runInstallerDownloadTests() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("chatgpt-proxy-download-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let direct = installerDownloadSessionConfiguration(proxy: nil)
    try requireInstallerDownload(direct.httpCookieStorage == nil && direct.urlCredentialStorage == nil && direct.urlCache == nil, "Downloads must not read cookies, cached files, or credentials")
    try requireInstallerDownload(direct.connectionProxyDictionary?[kCFNetworkProxiesHTTPEnable as String] as? Int == 0, "Direct downloads must disable HTTP system proxies")
    try requireInstallerDownload(direct.connectionProxyDictionary?[kCFNetworkProxiesProxyAutoConfigEnable as String] as? Int == 0, "Direct downloads must disable PAC")
    let proxySettings = installerDownloadSessionConfiguration(proxy: ProxyConfiguration(host: "127.0.0.1", port: 7897, bypass: ["*"]))
    try requireInstallerDownload(proxySettings.connectionProxyDictionary?[kCFNetworkProxiesHTTPSPort as String] as? Int == 7897, "HTTPS downloads must use the configured proxy")
    try requireInstallerDownload((proxySettings.connectionProxyDictionary?[kCFNetworkProxiesExceptionsList as String] as? [String])?.isEmpty == true, "Proxy downloads must not import bypass rules")

    do {
        let bytes = Data(repeating: 0x5a, count: 131_072)
        let server = try InstallerTestServer(body: bytes)
        defer { server.stop() }
        let progress = InstallerDownloadProgress()
        let destination = try await ChatGPTInstallerDownload(sourceURL: server.url, proxy: nil, temporaryRootURL: root, progress: { progress.append($0, $1) }).download()
        try requireInstallerDownload(try Data(contentsOf: destination) == bytes, "A successful download must contain every response byte")
        try requireInstallerDownload(destination.lastPathComponent == "ChatGPTInstaller.dmg", "Return the completed DMG path")
        try requireInstallerDownload(progress.values.contains(where: { $0.0 == Int64(bytes.count) && $0.1 == Int64(bytes.count) }), "Progress must report downloaded and total bytes")
        try requireInstallerDownload(try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber == NSNumber(value: 0o600), "Downloaded files must be private")
        try removeChatGPTInstallerDownload(at: destination)
        try requireInstallerDownload(!FileManager.default.fileExists(atPath: destination.deletingLastPathComponent().path), "Cleanup removes only the download's UUID directory")
    }

    do {
        let server = try InstallerTestServer()
        defer { server.stop() }
        let source = URL(string: "http://installer.example.invalid/ChatGPTInstaller.dmg")!
        let proxy = ProxyConfiguration(host: "127.0.0.1", port: server.port, bypass: ["*"])
        let destination = try await ChatGPTInstallerDownload(sourceURL: source, proxy: proxy, temporaryRootURL: root, progress: { _, _ in }).download()
        try requireInstallerDownload(server.request?.hasPrefix("GET http://installer.example.invalid/ChatGPTInstaller.dmg HTTP/") == true, "A proxy download must use the selected HTTP proxy even for nonlocal targets")
        try removeChatGPTInstallerDownload(at: destination)
    }

    for (status, body, redirect, extraLength) in [(404, Data("not found".utf8), Optional<String>.none, 0), (200, Data(), nil, 0), (302, Data(), "http://127.0.0.1:1/not-followed", 0), (200, Data("partial".utf8), nil, 100)] {
        let server = try InstallerTestServer(status: status, body: body, location: redirect, extraContentLength: extraLength)
        defer { server.stop() }
        var failed = false
        do { _ = try await ChatGPTInstallerDownload(sourceURL: server.url, proxy: nil, temporaryRootURL: root, progress: { _, _ in }).download() }
        catch {
            failed = true
            if status == 302 { try requireInstallerDownload((error as? InstallerDownloadError)?.errorDescription == InstallerDownloadError.redirectRejected.errorDescription, "Redirects must be rejected without following the target") }
        }
        try requireInstallerDownload(failed, "HTTP failures, empty/truncated bodies, and redirects must fail")
        try requireInstallerDownload(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty, "Failed downloads must clean their attempt directory")
    }

    do {
        let server = try InstallerTestServer(hang: true)
        defer { server.stop() }
        let pending = Task { try await ChatGPTInstallerDownload(sourceURL: server.url, proxy: nil, temporaryRootURL: root, progress: { _, _ in }).download() }
        defer { pending.cancel() }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while server.request == nil && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try requireInstallerDownload(server.request != nil, "Cancellation fixture must have an active network request")
        pending.cancel()
        do { _ = try await pending.value; throw NSError(domain: "InstallerDownloadTests", code: 1) }
        catch is CancellationError { }
        try requireInstallerDownload(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty, "Cancelled downloads must clean their attempt directory")
    }

    do {
        let server = try InstallerTestServer(hang: true)
        defer { server.stop() }
        var timedOut = false
        do { _ = try await ChatGPTInstallerDownload(sourceURL: server.url, proxy: nil, temporaryRootURL: root, requestTimeout: 0.3, resourceTimeout: 0.5, progress: { _, _ in }).download() }
        catch { timedOut = (error as NSError).code == NSURLErrorTimedOut }
        try requireInstallerDownload(timedOut, "Hung downloads must time out")
        try requireInstallerDownload(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty, "Timed-out downloads must clean their attempt directory")
    }

    do {
        let firstServer = try InstallerTestServer(body: Data("first".utf8))
        let secondServer = try InstallerTestServer(body: Data("second".utf8))
        defer { firstServer.stop(); secondServer.stop() }
        async let first = ChatGPTInstallerDownload(sourceURL: firstServer.url, proxy: nil, temporaryRootURL: root, progress: { _, _ in }).download()
        async let second = ChatGPTInstallerDownload(sourceURL: secondServer.url, proxy: nil, temporaryRootURL: root, progress: { _, _ in }).download()
        let (firstURL, secondURL) = try await (first, second)
        try requireInstallerDownload(firstURL != secondURL, "Concurrent downloads must have distinct paths")
        try requireInstallerDownload(try Data(contentsOf: firstURL) == Data("first".utf8) && Data(contentsOf: secondURL) == Data("second".utf8), "Concurrent downloads must not overwrite each other")
        try removeChatGPTInstallerDownload(at: firstURL)
        try removeChatGPTInstallerDownload(at: secondURL)
    }

    let unrelated = root.appendingPathComponent("unrelated-file")
    try Data("keep".utf8).write(to: unrelated)
    var refused = false
    do { try removeChatGPTInstallerDownload(at: unrelated) } catch { refused = true }
    try requireInstallerDownload(refused && FileManager.default.fileExists(atPath: unrelated.path), "Cleanup must refuse unrelated paths")
    print("Installer download tests passed: proxy/direct configuration, streaming progress, HTTP errors, redirects, cancellation, timeout, isolated concurrency, scoped cleanup")
}

#if INSTALLER_DOWNLOAD_STANDALONE
@main
struct InstallerDownloadTestRunner {
    static func main() async throws { try await runInstallerDownloadTests() }
}
#endif
