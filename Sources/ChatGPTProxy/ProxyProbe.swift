import Foundation

enum HTTPProbeRoute: Sendable {
    case proxy(host: String, port: Int)
    case direct
}

let httpProbeTimeoutSeconds = 3

enum ProbeStageState: Sendable {
    case passed, failed, unknown
}

struct ProbeStageDiagnostic: Sendable {
    let title: String
    let detail: String
    let state: ProbeStageState
}

struct HTTPProbeResult: Sendable {
    let isReachable: Bool
    let latencyMilliseconds: Int?
    let statusCode: Int?
    let failure: String?
    var directPeerIP: String? = nil
    var connectionEstablished = false
    var connectStatusCode: Int? = nil
    var diagnostics: [ProbeStageDiagnostic] = []
    var suggestion: String? = nil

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

// Interpret only curl's measured stages; a timeout alone cannot identify the failed hop.
func interpretedHTTPProbe(fields: [String], exitCode: Int32, cancelled: Bool, isDirect: Bool, usesTLS: Bool, elapsed: Double) -> HTTPProbeResult {
    func seconds(_ index: Int) -> Double {
        guard fields.indices.contains(index), let value = Double(fields[index]), value.isFinite, value > 0 else { return 0 }
        return value
    }
    let code = fields.first.flatMap(Int.init).flatMap { (200...599).contains($0) ? $0 : nil }
    let connectCode = fields.count > 1 ? Int(fields[1]).flatMap { (100...599).contains($0) ? $0 : nil } : nil
    let tunneled = !isDirect && usesTLS
    let tunnelEstablished = connectCode.map { (200...299).contains($0) } ?? false
    let proxyAuthenticationRequired = code == 407 || connectCode == 407
    let reached = !cancelled && !proxyAuthenticationRequired && code != nil && (!tunneled || tunnelEstablished)
    let connected = seconds(4) > 0 || connectCode != nil || code != nil
    let tlsEstablished = usesTLS && (seconds(5) > 0 || reached)
    let latency = max(1, Int((seconds(2) > 0 ? seconds(2) : elapsed) * 1_000))
    let failure: String?
    if cancelled { failure = "已取消" }
    else if proxyAuthenticationRequired { failure = "HTTP 407 · 代理需要认证" }
    else if tunneled, let connectCode, !tunnelEstablished { failure = "HTTP \(connectCode) · 代理隧道未建立" }
    else if !reached {
        switch exitCode {
        case 5, 6: failure = "主机名解析失败"
        case 7: failure = isDirect ? "目标地址连接失败" : "代理端口连接失败"
        case 28: failure = "连接超时（最多 \(httpProbeTimeoutSeconds) 秒）"
        case 35: failure = "TLS 握手失败"
        case 60: failure = "TLS 证书校验失败"
        case 52: failure = "服务未返回 HTTP 响应"
        case 56: failure = "数据接收失败（具体原因无法确认）"
        default: failure = "未收到有效响应（curl \(exitCode)）"
        }
    } else { failure = nil }
    var steps: [ProbeStageDiagnostic] = []
    let connectionTitle = isDirect ? "目标连接" : "代理连接"
    if connected {
        steps.append(ProbeStageDiagnostic(title: connectionTitle, detail: "TCP 已建立", state: .passed))
    } else if !cancelled && [5, 6, 7].contains(exitCode) {
        steps.append(ProbeStageDiagnostic(title: connectionTitle, detail: exitCode == 7 ? "TCP 连接失败" : "主机名解析失败", state: .failed))
    } else {
        steps.append(ProbeStageDiagnostic(title: connectionTitle, detail: "是否建立 TCP 连接无法确认", state: .unknown))
    }
    if tunneled {
        if let connectCode {
            steps.append(ProbeStageDiagnostic(title: "代理隧道", detail: "CONNECT HTTP \(connectCode)" + (connectCode == 407 ? " · 需要认证" : ""), state: tunnelEstablished ? .passed : .failed))
        } else {
            steps.append(ProbeStageDiagnostic(title: "代理隧道", detail: "未收到 CONNECT 响应，原因无法确认", state: .unknown))
        }
    }
    if usesTLS {
        let canHandshake = connected && (!tunneled || tunnelEstablished)
        let tlsFailed = !cancelled && canHandshake && [35, 60].contains(exitCode) && !tlsEstablished
        steps.append(ProbeStageDiagnostic(title: "TLS", detail: tlsEstablished ? "握手及证书校验已通过" : tlsFailed ? (exitCode == 60 ? "证书校验失败" : "握手失败") : canHandshake ? "握手是否完成无法确认" : "未确认进入 TLS 阶段", state: tlsEstablished ? .passed : tlsFailed ? .failed : .unknown))
    }
    let finalCode = (!tunneled || tunnelEstablished) && !proxyAuthenticationRequired ? code : nil
    let httpDetail = finalCode.map { "HTTP \($0)" + (!isDirect && !usesTLS ? " · 响应来源无法确认" : "") } ?? "未收到目标 HTTP 响应"
    steps.append(ProbeStageDiagnostic(title: "目标 HTTP", detail: httpDetail, state: finalCode == nil ? .unknown : .passed))
    let suggestion: String?
    if cancelled { suggestion = nil }
    else if proxyAuthenticationRequired { suggestion = "代理要求认证，请检查代理客户端的 HTTP / Mixed 端口及认证设置。" }
    else if reached { suggestion = nil }
    else if !connected && [5, 6, 7].contains(exitCode) { suggestion = isDirect ? "检查目标地址、DNS 和直连网络。" : "检查代理客户端是否运行，主机和 HTTP / Mixed 端口是否正确；不支持纯 SOCKS 端口。" }
    else if connected && tunneled && !tunnelEstablished { suggestion = "检查 HTTP / Mixed 端口、代理节点和目标访问规则。纯 SOCKS 端口无法建立 HTTP 隧道。" }
    else if [35, 60].contains(exitCode) { suggestion = "检查系统时间、证书及代理的 TLS 检查设置；本检测不会跳过证书校验。" }
    else { suggestion = "现有结果无法确认具体原因。检查目标服务、代理节点和网络后重试。" }
    return HTTPProbeResult(isReachable: reached, latencyMilliseconds: reached ? latency : nil,
                           statusCode: proxyAuthenticationRequired ? 407 : finalCode, failure: failure,
                           directPeerIP: isDirect && reached && fields.count > 3 ? fields[3] : nil,
                           connectionEstablished: connected, connectStatusCode: connectCode,
                           diagnostics: steps, suggestion: suggestion)
}

func probeHTTPService(host: String, port: Int, url: String, method: String = "GET", requestBody: String? = nil) async -> HTTPProbeResult {
    await probeHTTPService(route: .proxy(host: host, port: port), url: url, method: method, requestBody: requestBody)
}

func probeHTTPService(route: HTTPProbeRoute, url: String, method: String = "GET", requestBody: String? = nil) async -> HTTPProbeResult {
    let timeout = String(httpProbeTimeoutSeconds)
    // --disable must be first: ignore ~/.curlrc, including credentials and extra URLs.
    var arguments = ["--disable", "--silent", "--globoff", "--output", "/dev/null",
                     "--connect-timeout", timeout, "--max-time", timeout, "--proto", "=http,https",
                     "--write-out", "%{http_code}\n%{http_connect}\n%{time_starttransfer}\n%{remote_ip}\n%{time_connect}\n%{time_appconnect}"]
    let isDirect: Bool
    switch route {
    case let .proxy(host, port):
        isDirect = false
        let proxy = ProxyConfiguration(host: host, port: port, bypass: [])
        arguments += ["--noproxy", "", "--proxy", "http://\(proxyEndpoint(for: proxy))"]
    case .direct:
        isDirect = true
        arguments += ["--proxy", "", "--noproxy", "*"]
    }
    if method != "GET" { arguments += ["--request", method] }
    if let requestBody { arguments += ["--header", "Content-Type: application/json", "--data-raw", requestBody] }
    arguments += ["--url", url]
    let environment = ProcessInfo.processInfo.environment.filter { !proxyEnvironmentKeys.contains($0.key.lowercased()) }
    let startedAt = ProcessInfo.processInfo.systemUptime
    let fields: [String]
    let exitCode: Int32
    do {
        // curl handles the network deadline. Give it time to write measurements even when the body stalls.
        let result = try await runCommand(executableURL: URL(fileURLWithPath: "/usr/bin/curl"), arguments: arguments,
                                          environment: environment, timeout: TimeInterval(httpProbeTimeoutSeconds) + 0.25)
        guard !result.signalled else {
            return HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil,
                                   failure: Task.isCancelled ? "已取消" : "系统网络检测工具异常退出")
        }
        fields = String(decoding: result.stdout, as: UTF8.self).components(separatedBy: "\n")
        exitCode = result.exitCode
    } catch CommandError.timeout {
        fields = []
        exitCode = 28
    } catch is CancellationError {
        return HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "已取消")
    } catch {
        return HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "无法启动系统网络检测工具")
    }
    return interpretedHTTPProbe(fields: fields, exitCode: exitCode, cancelled: Task.isCancelled,
                                isDirect: isDirect, usesTLS: URLComponents(string: url)?.scheme?.lowercased() == "https",
                                elapsed: ProcessInfo.processInfo.systemUptime - startedAt)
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
