import AppKit
import Combine
import Darwin
import Foundation

enum TaskActivityKind: Equatable { case notRunning, active, unknown }
enum TaskWakeState: Equatable { case notRunning, active, finished, unknown }

struct TaskActivitySnapshot: Equatable {
    let kind: TaskActivityKind
    let summary: String
    let detail: String
    let observedAt: Date?
    var activeCount: Int = 0
    var desktopActiveCount: Int = 0
    var wakeState: TaskWakeState = .unknown
    var activeServerIDs: Set<String> = []
    var liveServerIDs: Set<String>? = nil
    var runningTurns: Set<String> = []
    var uncertainTurns: Set<String> = []
}

struct MonitorCadence {
    let processInterval: TimeInterval
    let logInterval: TimeInterval?
    let ticksSpeed: Bool

    init(lightweight: Bool, active: Bool, hasLogs: Bool, displaysSpeed: Bool) {
        let idle = lightweight && !active
        processInterval = idle ? 90 : 30
        logInterval = hasLogs ? (idle ? 10 : 2) : nil
        ticksSpeed = active && displaysSpeed
    }
}

@MainActor
final class TaskActivityMonitor: ObservableObject {
    static let shared = TaskActivityMonitor()
    @Published private(set) var snapshot = TaskActivitySnapshot(kind: .unknown, summary: "任务状态未知", detail: "尚未检查本机 Codex 任务。", observedAt: nil)
    @Published private(set) var metrics = CodexSnapshot()
    private var knownLogs = Set<String>()
    private var logSources: [String: DispatchSourceFileSystemObject] = [:]
    private var writePending = false

    private func watchOpenLogs(_ paths: Set<String>) {
        for path in logSources.keys where !paths.contains(path) {
            logSources.removeValue(forKey: path)?.cancel()
        }
        knownLogs = paths
        for path in paths where logSources[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self, let current = self.logSources[path] else { return }
                if !current.data.intersection([.rename, .delete]).isEmpty {
                    self.logSources.removeValue(forKey: path)?.cancel()
                    self.refresh()
                    return
                }
                guard !self.writePending else { return }
                self.writePending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.writePending = false
                    self?.checkKnownLogs()
                }
            }
            logSources[path] = source
            source.resume()
        }
    }
    private var stampTimer: Timer?
    private var pendingRefresh = false
    private var pendingProcessCheck = false
    private let metricsQueue = DispatchQueue(label: "ChatGPTProxy.metrics", qos: .utility)
    private let metricsReader = CodexMetricsFileReader()
    private var readingMetrics = false
    private var metricsPending = false
    private var pendingMetricPaths = Set<String>()
    private var pendingDiscovery = false

    private var activeMetrics: [String: Bool] = [:]
    private var speedTimer: Timer?
    private var lightweight = true
    private var displaysSpeed = false
    var panelVisible = false { didSet { updateTimers() } }

    func configure(lightweight: Bool, displaysSpeed: Bool) {
        self.lightweight = lightweight
        self.displaysSpeed = displaysSpeed
        updateTimers()
    }

    private var started = false
    private func updateTimers() {
        guard started else { return }
        let cadence = MonitorCadence(lightweight: lightweight, active: !activeMetrics.isEmpty, hasLogs: !knownLogs.isEmpty,
                                     displaysSpeed: displaysSpeed || panelVisible)
        if timer?.timeInterval != cadence.processInterval {
            timer?.invalidate()
            let process = Timer(fire: Date().addingTimeInterval(cadence.processInterval), interval: cadence.processInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            process.tolerance = cadence.processInterval / 10
            RunLoop.main.add(process, forMode: .common)
            timer = process
        }
        if stampTimer?.timeInterval != cadence.logInterval {
            stampTimer?.invalidate()
            stampTimer = nil
            if let interval = cadence.logInterval {
                let stamps = Timer(fire: Date().addingTimeInterval(interval), interval: interval, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.checkKnownLogs() }
                }
                stamps.tolerance = interval / 10
                RunLoop.main.add(stamps, forMode: .common)
                stampTimer = stamps
            }
        }
        if !cadence.ticksSpeed {
            speedTimer?.invalidate()
            speedTimer = nil
        } else if speedTimer == nil {
            speedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.readingMetrics, self.speedTimer != nil else { return }
                    self.readMetrics(clockOnly: true)
                }
            }
        }
    }

    private func readMetrics(clockOnly: Bool = false) {
        if !clockOnly { pendingMetricPaths.formUnion(knownLogs) }
        guard !readingMetrics else { metricsPending = true; return }
        let paths = clockOnly ? [] : Array(pendingMetricPaths)
        if !clockOnly { pendingMetricPaths.removeAll() }
        readingMetrics = true
        metricsQueue.async { [metricsReader, activeMetrics] in
            let value = autoreleasepool { clockOnly ? metricsReader.engine.snapshot(active: activeMetrics, now: Date()) : metricsReader.read(paths: paths, active: activeMetrics, now: Date()) }
            let discovering = metricsReader.isDiscoveringHistory
            let indexFailed = metricsReader.indexWriteFailed
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.readingMetrics = false
                if !clockOnly {
                    if self.discoveringHistory != discovering { self.discoveringHistory = discovering }
                    if self.indexWriteFailed != indexFailed { self.indexWriteFailed = indexFailed }
                    if self.rebuildReady && !discovering {
                        self.rebuildReady = false
                        self.isRebuildingIndex = false
                        self.indexStatus = indexFailed ? "索引未能写入磁盘" : "已重建近期索引"
                    }
                }
                if self.metrics != value { self.metrics = value }
                if self.metricsPending {
                    self.metricsPending = false
                    self.readMetrics()
                }
            }
        }
    }
    private var timer: Timer?
    private var refreshing = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private let sampler = TaskActivitySampler()
    private static let coverage = "观察 ChatGPT 内置 Codex 和当前用户独立 Codex CLI 打开的任务日志；不覆盖普通聊天、远程任务或其他 CLI。等待输入不触发保活，长时间无输出不代表任务结束。"

    private let priceCache = CodexPriceCache()
    private var currentPrices = CodexPrice.bundled
    private var nextPriceCheck = Date.distantFuture
    @Published private(set) var priceStatus = "内置价格"
    @Published private(set) var isUpdatingPrices = false
    @Published private(set) var indexStatus = ""
    @Published private(set) var isRebuildingIndex = false
    @Published private(set) var discoveringHistory = false
    @Published private(set) var indexWriteFailed = false
    private var rebuildReady = false

    func rebuildHistoryIndex() {
        guard !isRebuildingIndex else { return }
        isRebuildingIndex = true
        indexStatus = "正在重建索引…"
        metricsQueue.async { [metricsReader] in
            let result = Result { try metricsReader.clearHistoryIndex() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success:
                    self.rebuildReady = true
                    self.refresh(forceProcesses: false)
                case .failure(let error):
                    self.isRebuildingIndex = false
                    self.indexStatus = "重建失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func applyPrices(_ prices: CodexPrice, status: String) {
        currentPrices = prices
        priceStatus = status
        metricsQueue.async { [metricsReader] in metricsReader.engine.prices = prices }
        refresh(forceProcesses: false)
    }

    func updatePricesIfDue(force: Bool = false) {
        guard !isUpdatingPrices, force || Date() >= nextPriceCheck else { return }
        isUpdatingPrices = true
        nextPriceCheck = .distantFuture
        Task {
            defer { isUpdatingPrices = false }
            do {
                let prices = try await priceCache.download(replacing: currentPrices)
                nextPriceCheck = Date().addingTimeInterval(CodexPriceCache.interval)
                applyPrices(prices, status: "已同步价格")
            } catch {
                priceStatus = "更新失败，沿用上次可用价格"
                nextPriceCheck = Date().addingTimeInterval(CodexPriceCache.interval)
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            if let (prices, due) = await priceCache.load() {
                nextPriceCheck = due
                applyPrices(prices, status: "缓存价格")
            } else {
                nextPriceCheck = .distantPast
            }
            updatePricesIfDue()
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      ["com.openai.chat", "com.openai.codex"].contains(app.bundleIdentifier ?? "") else { return }
                Task { @MainActor in self?.refresh() }
            })
        }
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        if let home = try? codexHomeURL() {
            let path = home.appendingPathComponent("sessions").path
            Task(priority: .utility) { [sampler] in
                await sampler.watch(path: path) { [weak self] paths in
                    Task { @MainActor in self?.codexLogsChanged(paths) }
                }
            }
        }
        updateTimers()
        refresh()
    }

    private func codexLogsChanged(_ paths: [String]) {
        let needsDiscovery = paths.isEmpty || paths.contains { !knownLogs.contains($0) }
        guard needsDiscovery else { checkKnownLogs(); return }
        if paths.isEmpty {
            metricsQueue.async { [metricsReader] in metricsReader.requestHistoryDiscovery() }
        }
        // A journal replay may include closed sessions. Only process discovery can mark a task active.
        pendingMetricPaths.formUnion(paths)
        guard !pendingDiscovery else { return }
        pendingDiscovery = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.pendingDiscovery = false
            self?.refresh()
        }
    }

    private func checkKnownLogs() {
        guard !knownLogs.isEmpty else { return }
        Task(priority: .utility) { [weak self, sampler] in
            if await sampler.hasChangedLog() { self?.refresh(forceProcesses: false) }
        }
    }

    func refresh(forceProcesses: Bool = true) {
        if forceProcesses { updatePricesIfDue() }
        guard !refreshing else { pendingRefresh = true; pendingProcessCheck = pendingProcessCheck || forceProcesses; return }
        let apps = NSWorkspace.shared.runningApplications.filter {
            ["com.openai.chat", "com.openai.codex"].contains($0.bundleIdentifier ?? "") && $0.bundleURL?.lastPathComponent == "ChatGPT.app" && !$0.isTerminated
        }
        let parents = Dictionary(apps.compactMap { app in app.bundleURL.map { (app.processIdentifier, $0.path) } }, uniquingKeysWith: { first, _ in first })
        let identities = apps.map { ($0.processIdentifier, $0.launchDate) }
        refreshing = true
        Task(priority: .utility) { [weak self, sampler] in
            let sample = try? await sampler.sample(parents: parents, forceProcesses: forceProcesses)
            guard let self else { return }
            self.refreshing = false
            defer {
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    let force = self.pendingProcessCheck
                    self.pendingProcessCheck = false
                    self.refresh(forceProcesses: force)
                }
            }
            guard identities.allSatisfy({ NSRunningApplication(processIdentifier: $0.0)?.launchDate == $0.1 }) else { self.refresh(); return }
            guard let sample else {
                self.readMetrics()
                self.snapshot = TaskActivitySnapshot(kind: .unknown, summary: "任务状态未知", detail: "无法读取当前应用的任务状态；不会将读取失败判定为任务结束。" + Self.coverage, observedAt: Date())
                return
            }
            self.watchOpenLogs(Set(sample.logPaths))
            self.activeMetrics = sample.activeLogs
            self.updateTimers()
            self.readMetrics()
            self.snapshot = self.activitySnapshot(sample)
        }
    }

    private func activitySnapshot(_ sample: TaskActivitySample) -> TaskActivitySnapshot {
        let desktopCount = sample.activeCount - sample.cliActiveCount
        let summary: String
        switch sample.state {
        case .active: summary = "运行中 · 桌面 \(desktopCount) / CLI \(sample.cliActiveCount)"
        case .finished: summary = "已观察任务已结束"
        case .notRunning: summary = "未发现本机 Codex 任务进程"
        case .unknown: summary = sample.observedCount == 0 ? "等待本机任务记录 · CLI \(sample.cliProcessCount) 个进程" : "任务状态未知"
        }
        return TaskActivitySnapshot(kind: sample.state == .active ? .active : sample.state == .notRunning ? .notRunning : .unknown, summary: summary, detail: "日志变化时更新，CLI 进程 \(sample.cliProcessCount) 个，已观察 \(sample.observedCount) 个本机会话。" + Self.coverage, observedAt: Date(), activeCount: sample.activeCount, desktopActiveCount: desktopCount, wakeState: sample.state, activeServerIDs: sample.activeServers, liveServerIDs: sample.liveServers, runningTurns: sample.runningTurns, uncertainTurns: sample.uncertainTurns)
    }
}
