import AppKit
import Combine

struct LaunchRequest {
    let configuration: ProxyConfiguration
    let networkRevision: UUID
}

enum PendingAlert {
    case restartChatGPT([NSRunningApplication], LaunchRequest)
    case proxyUnavailable(LaunchRequest)
    case forceTerminateChatGPT([NSRunningApplication], LaunchRequest)
    case importConfiguration
    case restoreBackup
    case reloadConfiguration
    case enableVergeController
}

@MainActor
final class ProxyModel: ObservableObject {
    let settingsFileURL: URL

    init(settingsFileURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/chatgpt-proxy.json")) {
        self.settingsFileURL = settingsFileURL
    }

    @Published var selectedPage = SettingsPage.monitor
    @Published var inspectedService: ServiceKind?
    @Published var bypassPreviewAddress = ""
    @Published var showsSidebar = true
    let configurationWatcher = ConfigurationWatcher()
    lazy var loginStartup = LoginStartup()
    @Published var preferences = ProxyPreferences.initial {
        didSet { preferencesDidChange(from: oldValue) }
    }
    @Published var isCheckingGuardController = false
    var pendingVergeConfiguration: ClashVergeConfiguration?
    @Published var vergeConfigurationStatus = ""
    @Published var settingsLoaded = false
    var savedSettings: ProxySettings?
    @Published var settingsStorageError: String?

    @Published var newBypassEntry = ""
    @Published var bypassSearch = ""
    @Published var statusMessage = ""
    @Published var statusIsError = false

    @Published var provider: ProviderEndpoint?
    var customProviderBaseURL: String? { provider?.url }
    var history: [ServiceKind: ServiceHistory] = [:]

    @Published var serviceResults: [ServiceKind: HTTPProbeResult] = [:]
    var serviceProbeLog = ServiceProbeLog()
    @Published var portResults: [Int: HTTPProbeResult] = [:]
    @Published var installation: ChatGPTInstallation? {
        didSet {
            if oldValue?.applicationURL != installation?.applicationURL || oldValue?.bundleIdentifier != installation?.bundleIdentifier {
                refreshClients()
            }
        }
    }
    private var clientPIDs: [pid_t] = []
    @Published private(set) var clientArguments: [[String]?] = []
    var clientIsRunning: Bool { !clientArguments.isEmpty }

    func refreshClients() {
        let pids = runningChatGPTApplications().map(\.processIdentifier).sorted()
        guard pids != clientPIDs else { return }
        clientPIDs = pids
        clientArguments = pids.map { processArguments($0).flatMap(proxyLaunchFlags) }
    }

    var networkTask: Task<Void, Never>?
    var networkOperationID = UUID()
    var connectivityCache = ConnectivityCache()
    let networkChangeMonitor = NetworkChangeMonitor()
    var networkRevision = UUID()
    var networkRecoveryTask: Task<Void, Never>?
    var isNetworkSettling = false
    var isNetworkSuspended = false
    var observedProxyIdentity: ProxyProbeIdentity?
    @Published var windowVisible = false
    var needsInitialPortProbe = false
    var serviceCheckTimer: Timer?
    var automaticServiceSchedule = ConnectivityCheckSchedule()
    var backgroundWebsiteSchedule = ConnectivityCheckSchedule()
    @Published var exitIPReport: ExitIPReport?
    @Published var isCheckingExitIP = false
    @Published var lastFullServiceCheck: Date?
    enum NetworkOperation { case idle, scheduled, manual, initialPorts, ports }
    @Published var networkOperation: NetworkOperation = .idle {
        didSet {
            // Initial selection may finish normally or be cancelled by hiding the window.
            if oldValue == .initialPorts && networkOperation != .initialPorts { scheduleCodexEnvironmentSync() }
        }
    }
    var isCheckingNetwork: Bool { networkOperation != .idle }
    var isAutomaticServiceCheck: Bool { networkOperation == .scheduled }
    var isProbingPorts: Bool { networkOperation == .ports || networkOperation == .initialPorts }
    @Published var pendingAlert: PendingAlert? { didSet { scheduleNextServiceCheck() } }
    @Published var pendingReset: ProxyReset? { didSet { scheduleNextServiceCheck() } }
    @Published var isLaunching = false {
        didSet {
            if !isLaunching && pendingProviderRefresh { refreshProviderAfterExternalChange() }
            scheduleNextServiceCheck()
        }
    }
    @Published var isUpdatingCodexEnvironment = false { didSet { scheduleNextServiceCheck() } }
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
    @Published var showsInstaller = false { didSet { scheduleNextServiceCheck() } }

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
                     "代理：\(endpoint)", "端口锁定：\(preferences.hasManuallySavedProxySettings ? "是" : "否")",
                     "服务检测：\(preferences.serviceCheckMinutes.title)",
                     "任务：\(TaskActivityMonitor.shared.snapshot.summary)", "保活：\(TaskWakeController.shared.status)", "守护：\(LaunchGuard.shared.status)"]
        if preferences.keepAwakeOnPower { lines.append("接电保活：" + PowerWake.shared.status) }
        if preferences.keepAwakeOnLidOpen { lines.append("开盖保活：" + LidWake.shared.status) }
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

    private let launcherLog = LauncherLog(fileURL: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ChatGPT Proxy/launcher.log"))

    func openLog() {
        Task {
            do {
                try await launcherLog.append("打开启动器日志")
                if !NSWorkspace.shared.open(launcherLog.fileURL) { showError("无法打开启动日志，请确认日志文件可读。") }
            } catch { showError("无法写入启动日志，请检查日志目录和权限。") }
        }
    }

    func appendLauncherLog(_ message: String) {
        Task { [launcherLog] in try? await launcherLog.append(message) }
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
