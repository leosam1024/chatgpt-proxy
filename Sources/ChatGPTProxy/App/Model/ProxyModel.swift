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

/// 窗口和菜单栏共享同一个模型。这里只保存跨操作的状态，各项操作由同名扩展协调。
@MainActor
final class ProxyModel: ObservableObject {
    let settingsFileURL: URL

    init(settingsFileURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/chatgpt-proxy.json")) {
        self.settingsFileURL = settingsFileURL
    }

    // MARK: - 窗口与提示

    @Published var selectedPage = SettingsPage.monitor
    @Published var inspectedService: ServiceKind?
    @Published var showsSidebar = true
    @Published var windowVisible = false
    @Published var windowExposed = false
    @Published var statusMessage = ""
    @Published var statusIsError = false
    @Published var pendingAlert: PendingAlert? { didSet { scheduleNextServiceCheck() } }
    @Published var pendingReset: ProxyReset? { didSet { scheduleNextServiceCheck() } }
    @Published var showsInstaller = false { didSet { scheduleNextServiceCheck() } }

    var hasPendingDialog: Bool { pendingAlert != nil || pendingReset != nil || showsInstaller }

    var isBusy: Bool {
        (isCheckingNetwork && !isAutomaticServiceCheck) || isLaunching || isUpdatingCodexEnvironment || settingsStorageError != nil
    }

    func showStatus(_ message: String) {
        statusIsError = false
        statusMessage = message
    }

    func showError(_ message: String) {
        statusIsError = true
        statusMessage = message
    }

    // MARK: - 偏好与配置文件

    let configurationWatcher = ConfigurationWatcher()
    lazy var loginStartup = LoginStartup()
    @Published var preferences = ProxyPreferences.initial {
        didSet { preferencesDidChange(from: oldValue) }
    }
    @Published var settingsLoaded = false
    var savedSettings: ProxySettings?
    @Published var settingsStorageError: String?
    @Published var externalConfigurationStatus = ""
    @Published var hasConfigurationBackup = false
    var pendingConfigurationImport: Data?
    @Published var configurationImportSummary = ""

    @Published var bypassPreviewAddress = ""
    @Published var newBypassEntry = ""
    @Published var bypassSearch = ""

    @Published var isCheckingGuardController = false
    var pendingVergeConfiguration: ClashVergeConfiguration?
    @Published var vergeConfigurationStatus = ""

    // MARK: - Codex 环境变量

    @Published var isUpdatingCodexEnvironment = false { didSet { scheduleNextServiceCheck() } }
    var codexEnvironmentSyncTask: Task<Void, Never>?
    var hasPendingEnvironmentSync = false
    @Published var isWaitingForEnvironmentSync = false
    @Published var environmentSyncStatus = ""
    @Published var environmentSyncFailed = false

    // MARK: - 客户端

    @Published var installation: ChatGPTInstallation? {
        didSet {
            if oldValue?.applicationURL != installation?.applicationURL || oldValue?.bundleIdentifier != installation?.bundleIdentifier {
                refreshClients()
            }
        }
    }
    private var clientPIDs: [pid_t] = []
    @Published private(set) var clientArguments: [[String]?] = []
    @Published var isLaunching = false {
        didSet {
            if !isLaunching && pendingProviderRefresh { refreshProviderAfterExternalChange() }
            scheduleNextServiceCheck()
        }
    }

    var clientIsRunning: Bool { !clientArguments.isEmpty }

    func refreshClients() {
        let pids = runningChatGPTApplications().map(\.processIdentifier).sorted()
        guard pids != clientPIDs else { return }
        clientPIDs = pids
        clientArguments = pids.map { processArguments($0).flatMap(proxyLaunchFlags) }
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

    // MARK: - 网络检测与调度

    var networkTask: Task<Void, Never>?
    // 操作 ID 区分取消和重试；网络版本区分同一代理地址下的不同网络环境。
    var networkOperationID = UUID()
    var networkRevision = UUID()
    let networkChangeMonitor = NetworkChangeMonitor()
    var networkRecoveryTask: Task<Void, Never>?
    var isNetworkSettling = false
    var isNetworkSuspended = false
    var observedProxyIdentity: ProxyProbeIdentity?

    var needsInitialPortProbe = false
    var serviceCheckTimer: Timer?
    var automaticServiceSchedule = ConnectivityCheckSchedule()
    var backgroundWebsiteSchedule = ConnectivityCheckSchedule()

    enum NetworkOperation { case idle, scheduled, manual, initialPorts, ports }
    @Published var networkOperation: NetworkOperation = .idle {
        didSet {
            // 首次选端口结束（包括收起窗口导致的取消）后，才允许把最终端口写入 .env。
            if oldValue == .initialPorts && networkOperation != .initialPorts { scheduleCodexEnvironmentSync() }
        }
    }
    var isCheckingNetwork: Bool { networkOperation != .idle }
    var isAutomaticServiceCheck: Bool { networkOperation == .scheduled }
    var isProbingPorts: Bool { networkOperation == .ports || networkOperation == .initialPorts }

    @Published var provider: ProviderEndpoint?
    var customProviderBaseURL: String? { provider?.url }
    var pendingProviderRefresh = false
    @Published var proxyHealth = ProxyHealth()
    @Published var checkingServices: Set<ServiceKind> = []
    @Published var serviceResults: [ServiceKind: HTTPProbeResult] = [:]
    var serviceProbeLog = ServiceProbeLog()
    @Published var portResults: [Int: HTTPProbeResult] = [:]
    var history: [ServiceKind: ServiceHistory] = [:]
    var connectivityCache = ConnectivityCache()
    @Published var exitIPReport: ExitIPReport?
    @Published var isCheckingExitIP = false
    @Published var lastFullServiceCheck: Date?

    // MARK: - 版本与日志

    var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(version) (\(build))"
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
}
