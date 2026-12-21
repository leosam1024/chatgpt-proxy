import Foundation

struct ProxyConfiguration: Sendable {
    let host: String
    let port: Int
    let bypass: [String]
}

enum HTTPProbeRoute: Sendable {
    case proxy(host: String, port: Int)
    case direct
}

let httpProbeTimeoutSeconds = 3

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct CodexEnvironmentUpdateResult {
    let path: String
    let backupPath: String?
    let removedProxyEntryCount: Int
    var didChange = true
}

let codexEnvironmentManagedMarker = "# Managed by ChatGPT Proxy"
let proxyEnvironmentKeys: Set<String> = ["http_proxy", "https_proxy", "all_proxy", "no_proxy"]

func proxyEndpoint(for configuration: ProxyConfiguration) -> String {
    let host = configuration.host.contains(":") && !configuration.host.hasPrefix("[") ? "[\(configuration.host)]" : configuration.host
    return "\(host):\(configuration.port)"
}

struct HTTPProbeResult: Sendable {
    let isReachable: Bool
    let latencyMilliseconds: Int?
    let statusCode: Int?
    let failure: String?
    var directPeerIP: String? = nil

    var summary: String {
        if let failure { return failure }
        let code = statusCode.map { "HTTP \($0)" } ?? "已响应"
        switch statusCode {
        case 401: return "\(code) · 需要登录/密钥"
        case 403: return "\(code) · 访问受限"
        case 404: return "\(code) · 未找到资源"
        case 429: return "\(code) · 请求受限"
        case let code? where code >= 500: return "HTTP \(code) · 服务端异常"
        default: return code
        }
    }
}

// Process is accessed under a lock so cancellation before, during, and after launch is safe.
private final class ProbeProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var isCancelled = false

    func run(_ child: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return false }
        try child.run()
        process = child
        return true
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    func finish() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    var cancellationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }
}

func probeHTTPService(host: String, port: Int, url: String, method: String = "GET", requestBody: String? = nil) async -> HTTPProbeResult {
    await probeHTTPService(route: .proxy(host: host, port: port), url: url, method: method, requestBody: requestBody)
}

func probeHTTPService(route: HTTPProbeRoute, url: String, method: String = "GET", requestBody: String? = nil) async -> HTTPProbeResult {
    let runner = ProbeProcess()
    return await withTaskCancellationHandler(operation: {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                // --disable MUST be first: ignore ~/.curlrc, including credentials and extra URLs.
                let timeout = String(httpProbeTimeoutSeconds)
                var arguments = ["--disable", "--silent", "--globoff", "--output", "/dev/null", "--connect-timeout", timeout, "--max-time", timeout, "--proto", "=http,https", "--write-out", "%{http_code}\n%{http_connect}\n%{time_starttransfer}\n%{remote_ip}"]
                let isDirect: Bool
                switch route {
                case let .proxy(host, port):
                    isDirect = false
                    arguments += ["--noproxy", "", "--proxy", "http://\(proxyEndpoint(for: ProxyConfiguration(host: host, port: port, bypass: [])))"]
                case .direct:
                    isDirect = true
                    arguments += ["--proxy", "", "--noproxy", "*"]
                }
                if method != "GET" { arguments += ["--request", method] }
                if let requestBody { arguments += ["--header", "Content-Type: application/json", "--data", requestBody] }
                arguments += ["--url", url]
                process.arguments = arguments
                process.environment = ProcessInfo.processInfo.environment.filter { !proxyEnvironmentKeys.contains($0.key.lowercased()) }
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                let startedAt = ProcessInfo.processInfo.systemUptime
                let result: HTTPProbeResult
                do {
                    guard try runner.run(process) else {
                        continuation.resume(returning: HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "已取消"))
                        return
                    }
                    process.waitUntilExit()
                    let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
                    let code = fields.first.flatMap(Int.init).flatMap { (200...599).contains($0) ? $0 : nil }
                    let connectCode = fields.count > 1 ? Int(fields[1]) : nil
                    let cancelled = runner.cancellationRequested || process.terminationReason == .uncaughtSignal
                    let proxyAuthenticationRequired = code == 407 || connectCode == 407
                    // Receiving the target's final HTTP response proves reachability even
                    // if its body subsequently stalls or disconnects. CONNECT alone does not.
                    let reached = !cancelled && !proxyAuthenticationRequired && code != nil
                    let responseSeconds = fields.count > 2 ? Double(fields[2]) : nil
                    let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                    let latency = max(1, Int((responseSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? elapsed) * 1_000))
                    let failure: String?
                    if cancelled { failure = "已取消" }
                    else if proxyAuthenticationRequired { failure = "HTTP 407 · 代理需要认证" }
                    else if !reached {
                        switch process.terminationStatus {
                        case 5, 6: failure = "主机名解析失败"
                        case 7: failure = isDirect ? "目标地址连接失败" : "代理端口连接失败"
                        case 28: failure = "连接超时（最多 \(httpProbeTimeoutSeconds) 秒）"
                        case 35, 60: failure = "TLS 握手或证书校验失败"
                        case 52: failure = "服务未返回 HTTP 响应"
                        case 56: failure = isDirect ? "目标连接中断" : "代理隧道或连接中断"
                        default: failure = "未收到有效响应（curl \(process.terminationStatus)）"
                        }
                    } else { failure = nil }
                    // With CONNECT, curl's peer is the proxy, not the service.
                    let directPeerIP = isDirect && reached && fields.count > 3 ? fields[3] : nil
                    result = HTTPProbeResult(isReachable: reached, latencyMilliseconds: reached ? latency : nil, statusCode: proxyAuthenticationRequired ? 407 : code, failure: failure, directPeerIP: directPeerIP)
                } catch {
                    result = HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "无法启动系统网络检测工具")
                }
                runner.finish()
                continuation.resume(returning: result)
            }
        }
    }, onCancel: { runner.cancel() })
}

func probeHTTPProxyPorts(host: String, ports: [Int]) async -> [Int: HTTPProbeResult] {
    await withTaskGroup(of: (Int, HTTPProbeResult).self) { group in
        for port in ports {
            group.addTask { (port, await probeHTTPService(host: host, port: port, url: "https://chatgpt.com/")) }
        }
        var results: [Int: HTTPProbeResult] = [:]
        for await (port, result) in group { results[port] = result }
        return results
    }
}
