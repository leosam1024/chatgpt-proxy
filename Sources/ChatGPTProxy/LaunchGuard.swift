import AppKit
import Combine
import Darwin
import Foundation

struct GuardNotice: Equatable {
    enum Kind { case attention, restarted, preview }
    let title: String
    let message: String
    var kind: Kind = .attention

    static func exitResult(accepted: Bool, exited: Bool, waitSeconds: Int = 2) -> GuardNotice {
        if exited {
            return GuardNotice(title: "ChatGPT 已退出", message: "启动时未指定代理，且 Clash TUN 已关闭。请从 ChatGPT Proxy 重新启动。")
        }
        let reason = accepted ? "等待 \(waitSeconds) 秒后应用仍在运行。" : "应用未接受退出请求。"
        return GuardNotice(title: "ChatGPT 尚未退出", message: reason + "请先保存会话，再手动应用代理并重启。")
    }

    static func restartResult(restarted: Bool, message: String) -> GuardNotice {
        GuardNotice(title: restarted ? "已通过代理重启 ChatGPT" : "未能自动重启 ChatGPT",
                    message: message, kind: restarted ? .restarted : .attention)
    }

    static let preview = GuardNotice(title: "启动守护提醒测试", message: "这是一条测试提醒，没有退出任何应用。", kind: .preview)
}

enum LaunchProxyArguments: Equatable {
    case configured
    case missing
    case unknown
}

func launchProxyArguments(_ arguments: [String]) -> LaunchProxyArguments {
    let options = arguments.dropFirst().prefix { $0 != "--" }
    if options.contains(where: { $0 == "--no-proxy-server" || $0.hasPrefix("--no-proxy-server=") || $0 == "--proxy-pac-url" || $0.hasPrefix("--proxy-pac-url=") || $0 == "--proxy-auto-detect" }) { return .unknown }
    var values: [String] = []
    let list = Array(options)
    for (index, argument) in list.enumerated() {
        if argument.hasPrefix("--proxy-server=") { values.append(String(argument.dropFirst("--proxy-server=".count))) }
        else if argument == "--proxy-server" {
            guard index + 1 < list.count else { return .unknown }
            values.append(list[index + 1])
        }
    }
    guard !values.isEmpty else { return .missing }
    guard values.count == 1, !values[0].isEmpty else { return .unknown }
    for mapping in values[0].split(separator: ";", omittingEmptySubsequences: false) {
        let pair = mapping.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if pair.count == 2 && !["http", "https", "socks", "ftp"].contains(String(pair[0])) { return .unknown }
        let endpoints = pair.last!.split(separator: ",", omittingEmptySubsequences: false)
        for endpoint in endpoints {
            let value = String(endpoint)
            guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }) else { return .unknown }
            let url = URLComponents(string: value.contains("://") ? value : "http://" + value)
            guard let url, ["http", "https", "socks4", "socks5", "socks"].contains(url.scheme ?? ""),
                  let host = url.host, !host.isEmpty, let port = url.port, (1...65535).contains(port),
                  url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil, url.fragment == nil else { return .unknown }
        }
    }
    return .configured
}

func decodeLaunchArguments(_ bytes: [UInt8]) -> [String]? {
    guard bytes.count > MemoryLayout<Int32>.size else { return nil }
    var argc: Int32 = 0
    withUnsafeMutableBytes(of: &argc) { $0.copyBytes(from: bytes.prefix(4)) }
    guard argc > 0, Int(argc) <= bytes.count else { return nil }
    var cursor = 4
    // KERN_PROCARGS2: argc, executable path, padding, argc NUL-terminated arguments, environment.
    guard let executableEnd = bytes[cursor...].firstIndex(of: 0) else { return nil }
    cursor = executableEnd + 1
    while cursor < bytes.count && bytes[cursor] == 0 { cursor += 1 }
    var result: [String] = []
    for _ in 0..<argc {
        guard cursor < bytes.count, let end = bytes[cursor...].firstIndex(of: 0),
              let value = String(bytes: bytes[cursor..<end], encoding: .utf8) else { return nil }
        result.append(value)
        cursor = end + 1
    }
    return result
}

func processArguments(_ pid: pid_t) -> [String]? {
    var maximum: Int32 = 0
    var size = MemoryLayout<Int32>.size
    var maximumMIB = [CTL_KERN, KERN_ARGMAX]
    guard sysctl(&maximumMIB, 2, &maximum, &size, nil, 0) == 0, maximum > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: Int(maximum))
    size = bytes.count
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    let result = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
    guard result == 0 else { return nil }
    return decodeLaunchArguments(Array(bytes.prefix(size)))
}

func launchGuardControllerURL(_ address: String) -> URL? {
    guard var url = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
          url.scheme == "http", ["127.0.0.1", "localhost", "[::1]", "::1"].contains(url.host ?? ""),
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          url.path.isEmpty || url.path == "/", let port = url.port, (1...65535).contains(port) else { return nil }
    url.path = "/configs"
    return url.url
}

func launchGuardTUNEnabled(_ data: Data) -> Bool? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tun = root["tun"] as? [String: Any], let enabled = tun["enable"] as? NSNumber,
          CFGetTypeID(enabled) == CFBooleanGetTypeID() else { return nil }
    return enabled.boolValue
}

enum TUNFailure: Error, Equatable {
    case invalidAddress, invalidSecret, unreachable, timeout, invalidResponse, cancelled
    case http(Int), transport(Int)

    var message: String {
        switch self {
        case .invalidAddress: return "控制地址无效，请填写本机 HTTP 控制接口及端口"
        case .invalidSecret: return "Secret 含换行，请重新读取 Clash Verge 配置"
        case .unreachable: return "连不上控制接口，请确认 Clash 已运行并核对控制端口"
        case .timeout: return "控制接口在 0.5 秒内未响应，请重试"
        case .invalidResponse: return "响应中没有有效的 TUN 状态，请确认使用的是控制端口而非代理端口"
        case .http(401): return "认证失败（HTTP 401），请核对 Secret 或重新读取 Clash Verge 配置"
        case .http(403): return "访问被拒绝（HTTP 403），请检查控制接口权限"
        case .http(let code): return "控制接口返回 HTTP \(code)，请核对控制端口"
        case .transport(let code): return "控制请求失败（网络错误 \(code)），请重试"
        case .cancelled: return "已取消检查"
        }
    }
}

func queryLaunchGuardTUN(controller: String, secret: String) async -> Result<Bool, TUNFailure> {
    guard let url = launchGuardControllerURL(controller) else { return .failure(.invalidAddress) }
    guard !secret.contains("\r"), !secret.contains("\n") else { return .failure(.invalidSecret) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [:]
    configuration.timeoutIntervalForRequest = 0.5
    configuration.timeoutIntervalForResource = 0.5
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.5)
    if !secret.isEmpty { request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
    return await withTaskGroup(of: Result<Bool, TUNFailure>.self) { group in
        group.addTask {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return .failure(.invalidResponse) }
                guard http.statusCode == 200 else { return .failure(.http(http.statusCode)) }
                guard let enabled = launchGuardTUNEnabled(data) else { return .failure(.invalidResponse) }
                return .success(enabled)
            } catch let error as URLError {
                switch error.code {
                case .cannotConnectToHost, .cannotFindHost: return .failure(.unreachable)
                case .timedOut: return .failure(.timeout)
                case .cancelled: return .failure(.cancelled)
                default: return .failure(.transport(error.errorCode))
                }
            } catch { return .failure(.transport((error as NSError).code)) }
        }
        group.addTask {
            do { try await Task.sleep(nanoseconds: 500_000_000); return .failure(.timeout) }
            catch { return .failure(.cancelled) }
        }
        let result = await group.next()!
        group.cancelAll()
        return result
    }
}

@MainActor
final class LaunchGuard: ObservableObject {
    static let shared = LaunchGuard()
    let exitNotices = PassthroughSubject<GuardNotice, Never>()
    @Published private(set) var status = "启动守护已关闭"
    @Published private(set) var controllerResult: Result<Bool, TUNFailure>?

    var controllerSummary: String? {
        switch controllerResult {
        case .success(true): return "Clash TUN 已开启"
        case .success(false): return "Clash TUN 已关闭"
        case .failure(let failure): return failure.message
        case nil: return nil
        }
    }

    private var enabled = false
    private var controller = ""
    private var secret = ""
    private var observer: NSObjectProtocol?
    private var tasks: [pid_t: Task<Void, Never>] = [:]
    private var observed: [pid_t: Date] = [:]
    private var generation = 0

    typealias Relaunch = @MainActor () async -> (NSRunningApplication?, String)
    private var relaunch: Relaunch?
    private var reopening = false
    private var reopenedApp: NSRunningApplication?

    func configure(_ settings: LaunchGuardSettings, restart: Bool, launch: @escaping Relaunch) {
        let enabled = settings.enabled
        let controller = settings.controller
        let secret = settings.secret
        let changed = (relaunch != nil) != restart
        relaunch = restart ? launch : nil
        guard changed || self.enabled != enabled || self.controller != controller || self.secret != secret else { return }
        generation += 1
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        self.enabled = enabled
        if self.controller != controller || self.secret != secret { controllerResult = nil }
        self.controller = controller
        self.secret = secret
        status = !enabled ? "启动守护已关闭" : launchGuardControllerURL(controller) == nil ? "Clash 控制地址无效；无代理参数的启动将只提示，不退出" : "正在守护新启动的 ChatGPT"
    }

    func checkController() async {
        let epoch = generation
        controllerResult = nil
        let tun = await queryLaunchGuardTUN(controller: controller, secret: secret)
        guard generation == epoch, !Task.isCancelled else { return }
        controllerResult = tun
    }

    func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in self?.didLaunch(application) }
        }
    }

    private func isChatGPT(_ app: NSRunningApplication) -> Bool {
        let paths = ["/Applications/ChatGPT.app", NSHomeDirectory() + "/Applications/ChatGPT.app"]
        guard let bundleURL = app.bundleURL?.standardizedFileURL, paths.contains(bundleURL.path),
              ["com.openai.chat", "com.openai.codex"].contains(app.bundleIdentifier ?? ""),
              let bundle = Bundle(url: bundleURL), bundle.bundleIdentifier == app.bundleIdentifier,
              bundle.executableURL?.standardizedFileURL == app.executableURL?.standardizedFileURL else { return false }
        return true
    }

    private func didLaunch(_ app: NSRunningApplication) {
        guard enabled, isChatGPT(app), !app.isTerminated, let date = app.launchDate else { return }
        let pid = app.processIdentifier
        guard observed[pid] != date else { return }
        observed[pid] = date
        // Keep identities only for living processes; a later PID reuse has a different launch date.
        observed = observed.filter { NSRunningApplication(processIdentifier: $0.key)?.launchDate == $0.value }
        let epoch = generation
        tasks[pid]?.cancel()
        tasks[pid] = Task { [weak self] in
            guard let self else { return }
            await self.inspect(app, date: date, epoch: epoch)
            if self.generation == epoch && self.observed[pid] == date { self.tasks.removeValue(forKey: pid) }
        }
    }

    private func current(_ app: NSRunningApplication, date: Date, epoch: Int) -> Bool {
        enabled && generation == epoch && !Task.isCancelled && !app.isTerminated &&
        NSRunningApplication(processIdentifier: app.processIdentifier)?.launchDate == date && isChatGPT(app)
    }

    private func inspect(_ app: NSRunningApplication, date: Date, epoch: Int) async {
        guard current(app, date: date, epoch: epoch) else { return }
        guard let arguments = processArguments(app.processIdentifier) else { status = "无法读取 ChatGPT 启动参数，未退出应用"; return }
        switch launchProxyArguments(arguments) {
        case .configured:
            if !reopening && reopenedApp != app { status = "ChatGPT 已带代理参数，已放行" }
            return
        case .unknown: status = "ChatGPT 代理参数无法确认，未退出应用"; return
        case .missing: break
        }
        status = "ChatGPT 未带代理参数，正在查询 Clash TUN"
        let tun = await queryLaunchGuardTUN(controller: controller, secret: secret)
        guard current(app, date: date, epoch: epoch) else { return }
        switch tun {
        case .failure(let reason): status = "未退出 ChatGPT：" + reason.message; return
        case .success(true): status = "Clash TUN 已开启，已放行 ChatGPT"; return
        case .success(false): break
        }
        guard app.terminate() else {
            status = "ChatGPT 未接受正常退出请求，请手动处理"
            exitNotices.send(.exitResult(accepted: false, exited: app.isTerminated))
            return
        }
        status = "未带代理参数且 TUN 关闭，已请求 ChatGPT 正常退出"
        let canRestart = relaunch != nil && !reopening && reopenedApp != app
        let waitSeconds = canRestart ? 10 : 2
        // Observe only this exit request, never a later user-initiated quit.
        for _ in 0..<(waitSeconds * 10) {
            if app.isTerminated { break }
            do { try await Task.sleep(nanoseconds: 100_000_000) }
            catch { return }
        }
        let exited = app.isTerminated || NSRunningApplication(processIdentifier: app.processIdentifier)?.launchDate != date
        guard enabled, generation == epoch, !Task.isCancelled else { return }
        if exited, canRestart, !reopening, let relaunch {
            reopening = true
            status = "ChatGPT 已退出，正在按当前代理配置重启…"
            let (application, message) = await relaunch()
            reopenedApp = application
            reopening = false
            guard enabled, generation == epoch, !Task.isCancelled else { return }
            let restarted = application?.isTerminated == false
            let notice = GuardNotice.restartResult(restarted: restarted, message: application?.isTerminated == true ? "新启动的 ChatGPT 已退出，请检查后手动启动。" : message)
            status = restarted ? notice.title : notice.title + " · " + notice.message
            exitNotices.send(notice)
            return
        }
        exitNotices.send(.exitResult(accepted: true, exited: exited, waitSeconds: waitSeconds))
        status = exited ? "已退出未带代理参数的 ChatGPT，请从代理启动器打开" : "ChatGPT 尚未退出，未强制终止；请先保存会话再手动退出"
    }
}
