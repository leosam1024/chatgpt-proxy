import AppKit
import Combine

enum PendingAlert {
    case restartChatGPT([NSRunningApplication])
    case proxyUnavailable(host: String, port: Int)
    case forceTerminateChatGPT([NSRunningApplication])
    case importConfiguration
    case restoreBackup
    case reloadConfiguration
    case enableVergeController
}

@MainActor
final class ProxyModel: ObservableObject {
    @Published var selectedPage = SettingsPage.connection
    @Published var showsSidebar = true
    let configurationWatcher = ConfigurationWatcher()
    lazy var loginStartup = LoginStartup()
    @Published var relaunchAfterGuardExit = false
    @Published var guardSettings = LaunchGuardSettings()
    @Published var isCheckingGuardController = false
    var pendingVergeConfiguration: ClashVergeConfiguration?
    @Published var vergeConfigurationStatus = ""
    @Published var proxyHost = defaultProxyHost
    @Published var proxyPort = defaultProxyPort
    @Published var bypassEntries = defaultBypassEntries
    @Published var hasManuallySavedProxySettings = false
    @Published var settingsLoaded = false
    var savedSettings: ProxySettings?
    @Published var settingsStorageError: String?

    @Published var newBypassEntry = ""
    @Published var bypassSearch = ""
    @Published var statusMessage = "设置自动保存，重启 ChatGPT 后应用代理。"
    @Published var statusIsError = false

    @Published var provider: ProviderEndpoint?
    var customProviderBaseURL: String? { provider?.url }
    var history: [ServiceKind: ServiceHistory] = [:]

    @Published var serviceResults: [ServiceKind: HTTPProbeResult] = [:]
    var serviceProbeLog = ServiceProbeLog()
    @Published var portResults: [Int: HTTPProbeResult] = [:]
    @Published var installation: ChatGPTInstallation?
    var networkTask: Task<Void, Never>?
    var networkOperationID = UUID()
    var connectivityCache = ConnectivityCache()
    var observedProxyIdentity: ProxyProbeIdentity?
    var windowVisible = false
    var needsInitialPortProbe = false
    var serviceCheckTimer: Timer?
    @Published var serviceCheckInterval: ServiceCheckInterval = .fiveMinutes {
        didSet {
            if serviceCheckInterval == .manual && isAutomaticServiceCheck { cancelNetworkOperation() }
        }
    }
    var automaticServiceSchedule = ConnectivityCheckSchedule()
    var backgroundWebsiteSchedule = ConnectivityCheckSchedule()
    @Published var exitIPReport: ExitIPReport?
    @Published var isCheckingExitIP = false
    @Published var lastFullServiceCheck: Date?
    @Published var isCheckingNetwork = false
    var isAutomaticServiceCheck = false
    @Published var isProbingPorts = false
    @Published var pendingAlert: PendingAlert?
    @Published var pendingReset: ProxyReset?
    @Published var isLaunching = false
    @Published var isUpdatingCodexEnvironment = false
    @Published var autoSyncCodexEnvironment = false
    @Published var keepAwakeDuringTasks = false
    @Published var keepAwakeOnPower = false
    @Published var keepAwakeOnLidOpen = false
    @Published var pauseManualWakeOnLidClose = false
    @Published var notifyWhenTasksFinish = false
    @Published var startHidden = false
    @Published var closeToMenuBar = true
    @Published var trayStyle: TrayStyle = .panel
    @Published var notifyProxyChanges = false {
        didSet {
            if oldValue && !notifyProxyChanges {
                proxyHealth = ProxyHealth()
                ProxyAppDelegate.shared?.guardNotifications.clearProxyStatus()
            }
        }
    }
    @Published var proxyHealth = ProxyHealth()
    @Published var checkingServices: Set<ServiceKind> = []
    @Published var externalConfigurationStatus = ""
    var pendingProviderRefresh = false
    @Published var hasConfigurationBackup = false
    var pendingConfigurationImport: Data?
    @Published var configurationImportSummary = ""
    var codexEnvironmentSyncTask: Task<Void, Never>?
    var hasPendingEnvironmentSync = false
    @Published var isWaitingForEnvironmentSync = false
    @Published var environmentSyncStatus = ""
    @Published var environmentSyncFailed = false
    @Published var showsInstaller = false

    var hasPendingDialog: Bool { pendingAlert != nil || pendingReset != nil || showsInstaller }

    var isBusy: Bool {
        (isCheckingNetwork && !isAutomaticServiceCheck) || isLaunching || isUpdatingCodexEnvironment || settingsStorageError != nil
    }

    var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(version) (\(build))"
    }

    var idleClientActionTitle: String { installation == nil ? "下载 ChatGPT…" : "启动 ChatGPT" }

    var idleClientStatus: String {
        guard let installation else { return "未安装 ChatGPT" }
        return installation.canLaunch ? "ChatGPT 未启动" : "客户端不可用"
    }

    var installationSummary: String {
        guard let installation else { return "未找到 ChatGPT.app；仍可检测网络和更新 Codex .env。" }
        return installation.incompatibilityReason ?? "已安装 ChatGPT \(installation.version ?? "未知版本") · \(installation.architectureSummary)"
    }

    func copyDiagnostics() {
        let endpoint = installerProxyConfiguration.map {
            let type = ["127.0.0.1", "::1", "localhost"].contains($0.host) ? "本机" : "自定义地址"
            return "\(type):\($0.port)"
        } ?? "配置无效"
        var lines = ["ChatGPT Proxy \(appVersion)", "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
                     "芯片：\(ApplicationHost.current.supportsARM64 ? "Apple Silicon" : "Intel")", installationSummary,
                     "代理：\(endpoint)", "端口锁定：\(hasManuallySavedProxySettings ? "是" : "否")",
                     "服务检测：\(serviceCheckInterval.title)",
                     "任务：\(TaskActivityMonitor.shared.snapshot.summary)", "保活：\(TaskWakeController.shared.status)", "守护：\(LaunchGuard.shared.status)"]
        if keepAwakeOnPower { lines.append("接电保活：" + PowerWake.shared.status) }
        if keepAwakeOnLidOpen { lines.append("开盖保活：" + LidWake.shared.status) }
        if let session = GlobalWake.shared.session { lines.append("手动保活：" + session.menuTitle(closed: LidWake.shared.closed)) }
        if let result = LaunchGuard.shared.controllerSummary { lines.append("上次 TUN 检查：" + result) }
        if let configuration = installerProxyConfiguration, let checkedAt = connectivityCache.checkedAt(host: configuration.host, port: configuration.port) {
            lines.append("官网检测：\(checkedAt.formatted(date: .numeric, time: .standard))；启动缓存\(connectivityCache.result(host: configuration.host, port: configuration.port) == nil ? "已过期" : "有效")")
        }
        for kind in ServiceKind.allCases where serviceURL(kind) != nil {
            let result = displayedResult(kind)
            // Deliberately omit URLs, configuration, and credentials.
            lines.append("\(kind.rawValue)：\(result?.summary ?? serviceState(kind).label)\(result?.latencyMilliseconds.map { " · \($0) ms" } ?? "")")
        }
        if customProviderBaseURL != nil {
            switch customProviderBypassDecision {
            case .direct: lines.append("自定义地址线路：预计直连")
            case .proxy: lines.append("自定义地址线路：预计走代理")
            case .unknown: lines.append("自定义地址线路：无法判断")
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        showStatus("诊断信息已复制（不含配置原文或登录凭据）。")
    }

    private func launcherLogURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ChatGPT Proxy", isDirectory: true)
            .appendingPathComponent("launcher.log", isDirectory: false)
    }

    func openLog() {
        appendLauncherLog("打开启动器日志")
        if !NSWorkspace.shared.open(launcherLogURL()) { showError("无法打开启动日志，请确认日志文件可读。") }
    }

    func appendLauncherLog(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        let fileManager = FileManager.default
        let logURL = launcherLogURL()
        let directoryURL = logURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fileSize = (try? fileManager.attributesOfItem(atPath: logURL.path)[.size] as? NSNumber)?.intValue ?? 0
            if fileSize > 1_048_576 {
                let previousURL = directoryURL.appendingPathComponent("launcher.previous.log")
                try? fileManager.removeItem(at: previousURL)
                try fileManager.moveItem(at: logURL, to: previousURL)
            }
            if !fileManager.fileExists(atPath: logURL.path) {
                guard fileManager.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
            }
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            return
        }
    }

    func showStatus(_ message: String) {
        statusIsError = false
        statusMessage = message
    }

    func showError(_ message: String) {
        statusIsError = true
        statusMessage = message
    }
}
