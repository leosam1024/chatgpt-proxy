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
        logInterval = hasLogs ? (idle ? 5 : 2) : nil
        ticksSpeed = active && displaysSpeed
    }
}

@MainActor
final class TaskActivityMonitor: ObservableObject {
    static let shared = TaskActivityMonitor()
    @Published private(set) var snapshot = TaskActivitySnapshot(kind: .unknown, summary: "任务状态未知", detail: "尚未检查本机 Codex 任务。", observedAt: nil)
    @Published private(set) var metrics = CodexSnapshot()
    @Published private(set) var usageHistory = CodexUsageHistory()
    @Published private(set) var priceStatus = "内置价格"
    @Published private(set) var isUpdatingPrices = false
    @Published private(set) var indexStatus = ""
    @Published private(set) var isRebuildingIndex = false
    @Published private(set) var discoveringHistory = false
    @Published private(set) var indexWriteFailed = false

    private var started = false
    private var processTimer: Timer?
    private var stampTimer: Timer?
    private var speedTimer: Timer?
    private var lightweight = true
    private var displaysSpeed = false
    private var monitorVisible = false
    var panelVisible = false { didSet { updateTimers() } }

    private var refreshing = false
    private let sampler = TaskActivitySampler()
    private var parents: [Int32: String] = [:]
    private var parentIdentities: [(Int32, Date?)] = []
    private static let coverage = "观察 ChatGPT 内置 Codex 和当前用户独立 Codex CLI 打开的任务日志；不覆盖普通聊天、远程任务或其他 CLI。等待输入不触发保活，长时间无输出不代表任务结束。"
    private var pendingRefresh = false
    private var pendingProcessCheck = false
    private var knownLogs = Set<String>()
    private var logSources: [String: DispatchSourceFileSystemObject] = [:]
    private var pendingDiscovery = false
    private var pendingLogPaths = Set<String>()
    private var needsLogDiscovery = false

    // 日志游标和用量账本只在 metricsQueue 上变更，主线程只接收快照。
    private let metricsQueue = DispatchQueue(label: "ChatGPTProxy.metrics", qos: .utility)
    private let metricsReader = CodexMetricsFileReader()
    private var readingMetrics = false
    private var metricsPending = false
    private var pendingMetricPaths = Set<String>()
    private var activeMetrics: [String: Bool] = [:]
    private var waitOwners = [String: CodexWaitOwner]()
    private var waitDiagnostics = CodexWaitDiagnostics()
    private var waitCheck: Task<Void, Never>?
    private var rebuildReady = false

    private let priceCache = CodexPriceCache()
    private var currentPrices = CodexPrice.bundled
    private var nextPriceCheck = Date.distantFuture

    // MARK: - 监控周期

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

    func configure(lightweight: Bool, displaysSpeed: Bool, monitorVisible: Bool) {
        let openingMonitor = monitorVisible && !self.monitorVisible
        self.lightweight = lightweight
        self.displaysSpeed = displaysSpeed
        self.monitorVisible = monitorVisible
        updateTimers()
        if openingMonitor && started && !metrics.recentCompleted.isEmpty { readMetrics(clockOnly: true) }
    }

    private func updateTimers() {
        guard started else { return }
        let cadence = MonitorCadence(lightweight: lightweight, active: !activeMetrics.isEmpty, hasLogs: !knownLogs.isEmpty,
                                     displaysSpeed: displaysSpeed || monitorVisible || panelVisible)
        if processTimer?.timeInterval != cadence.processInterval {
            processTimer?.invalidate()
            let process = Timer(fire: Date().addingTimeInterval(cadence.processInterval), interval: cadence.processInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            process.tolerance = cadence.processInterval / 10
            RunLoop.main.add(process, forMode: .common)
            processTimer = process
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

    // MARK: - 日志监听与进程归属

    private func watchOpenLogs(_ paths: Set<String>) {
        for path in logSources.keys where !paths.contains(path) {
            logSources.removeValue(forKey: path)?.cancel()
        }
        for path in paths where logSources[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self, let current = self.logSources[path] else { return }
                if !current.data.intersection([.rename, .delete]).isEmpty {
                    self.logSources.removeValue(forKey: path)?.cancel()
                    self.codexLogsChanged([])
                    return
                }
                self.codexLogsChanged([path])
            }
            logSources[path] = source
            source.resume()
        }
    }

    private func codexLogsChanged(_ paths: [String]) {
        needsLogDiscovery = needsLogDiscovery || paths.isEmpty || paths.contains { !knownLogs.contains($0) }
        pendingLogPaths.formUnion(paths)
        if paths.isEmpty {
            metricsQueue.async { [metricsReader] in metricsReader.requestHistoryDiscovery() }
        }
        guard !pendingDiscovery else { return }
        pendingDiscovery = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.pendingDiscovery = false
            let paths = self.pendingLogPaths
            self.pendingLogPaths.removeAll()
            let discover = self.needsLogDiscovery
            self.needsLogDiscovery = false
            // 关闭的日志仍可补全历史；是否属于活跃任务只由进程采样判定。
            if discover {
                self.pendingMetricPaths.formUnion(paths)
                self.refresh()
            } else {
                self.checkKnownLogs(paths)
            }
        }
    }

    private func checkKnownLogs(_ paths: Set<String>? = nil) {
        // FSEvents 不保证及时报告仍被 Codex 持有的已完成日志再次写入。
        let paths = paths ?? knownLogs
        guard !paths.isEmpty else { return }
        Task(priority: .utility) { [weak self, sampler] in
            if await sampler.hasChangedLog(paths) { self?.refresh(forceProcesses: false) }
        }
    }

    func refresh(forceProcesses: Bool = true) {
        if forceProcesses { updatePricesIfDue() }
        guard !refreshing else {
            // 合并采样期间到达的事件，但不能用轻量刷新覆盖进程重查请求。
            pendingRefresh = true
            pendingProcessCheck = pendingProcessCheck || forceProcesses
            return
        }
        if forceProcesses {
            let apps = chatGPTBundleIdentifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
                .filter { $0.bundleURL?.lastPathComponent == "ChatGPT.app" && !$0.isTerminated }
            parents = Dictionary(apps.compactMap { app in app.bundleURL.map { (app.processIdentifier, $0.path) } }, uniquingKeysWith: { first, _ in first })
            parentIdentities = apps.map { ($0.processIdentifier, $0.launchDate) }
        }
        let parents = self.parents
        let identities = parentIdentities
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
            guard !forceProcesses || identities.allSatisfy({ NSRunningApplication(processIdentifier: $0.0)?.launchDate == $0.1 }) else { self.refresh(); return }
            guard let sample else {
                self.waitOwners = [:]
                self.readMetrics(includeKnownLogs: forceProcesses)
                self.snapshot = TaskActivitySnapshot(kind: .unknown, summary: "任务状态未知", detail: "无法读取当前应用的任务状态；不会将读取失败判定为任务结束。" + Self.coverage, observedAt: Date())
                return
            }
            self.pendingMetricPaths.formUnion(sample.changedLogs)
            self.pendingMetricPaths.formUnion(self.activeMetrics.keys.filter { sample.activeLogs[$0] == nil })
            self.knownLogs = Set(sample.logPaths)
            self.watchOpenLogs(Set(sample.activeLogs.keys))
            self.activeMetrics = sample.activeLogs
            self.waitOwners = sample.waitOwners
            self.updateTimers()
            self.readMetrics(includeKnownLogs: forceProcesses)
            let activity = self.activitySnapshot(sample, checkedAt: forceProcesses ? Date() : self.snapshot.observedAt)
            if self.snapshot != activity { self.snapshot = activity }
        }
    }

    private func activitySnapshot(_ sample: TaskActivitySample, checkedAt: Date?) -> TaskActivitySnapshot {
        let desktopCount = sample.activeCount - sample.cliActiveCount
        let summary: String
        switch sample.state {
        case .active: summary = "运行中 · 桌面 \(desktopCount) / CLI \(sample.cliActiveCount)"
        case .finished: summary = "已观察任务已结束"
        case .notRunning: summary = "未发现本机 Codex 任务进程"
        case .unknown: summary = sample.observedCount == 0 ? "等待本机任务记录 · CLI \(sample.cliProcessCount) 个进程" : "任务状态未知"
        }
        let kind: TaskActivityKind = sample.state == .active ? .active : sample.state == .notRunning ? .notRunning : .unknown
        return TaskActivitySnapshot(
            kind: kind, summary: summary,
            detail: "日志变化时更新，CLI 进程 \(sample.cliProcessCount) 个，已观察 \(sample.observedCount) 个本机会话。" + Self.coverage,
            observedAt: checkedAt, activeCount: sample.activeCount, desktopActiveCount: desktopCount, wakeState: sample.state,
            activeServerIDs: sample.activeServers, liveServerIDs: sample.liveServers,
            runningTurns: sample.runningTurns, uncertainTurns: sample.uncertainTurns
        )
    }

    // MARK: - 实时指标与等待诊断

    private func readMetrics(clockOnly: Bool = false, includeKnownLogs: Bool = true) {
        if !clockOnly && includeKnownLogs { pendingMetricPaths.formUnion(knownLogs) }
        guard !readingMetrics else { metricsPending = true; return }
        let paths = clockOnly ? [] : Array(pendingMetricPaths)
        if !clockOnly { pendingMetricPaths.removeAll() }
        readingMetrics = true
        metricsQueue.async { [metricsReader, activeMetrics, monitorVisible] in
            let value = autoreleasepool {
                let now = Date()
                // 秒级时钟只推进已知阶段的时长，不重读会话文件。
                var snapshot = clockOnly
                    ? metricsReader.engine.snapshot(active: activeMetrics, now: now)
                    : metricsReader.read(paths: paths, active: activeMetrics, now: now)
                if monitorVisible { metricsReader.applyTransports(to: &snapshot, now: now) }
                return snapshot
            }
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
                var snapshot = value
                self.waitDiagnostics.apply(to: &snapshot, owners: self.waitOwners)
                if self.metrics != snapshot { self.metrics = snapshot }
                self.scheduleWaitCheck()
                if self.metricsPending {
                    self.metricsPending = false
                    self.readMetrics(includeKnownLogs: false)
                }
            }
        }
    }

    private func scheduleWaitCheck() {
        guard let next = waitDiagnostics.nextCheck else {
            waitCheck?.cancel()
            waitCheck = nil
            return
        }
        guard waitCheck == nil else { return }
        waitCheck = Task(priority: .utility) { [weak self] in
            let delay = min(15, next.timeIntervalSinceNow)
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            let now = Date()
            let due = self.waitDiagnostics.due(at: now)
            let readings = await CodexWaitDiagnostics.read(due, at: now)
            guard !Task.isCancelled else { return }
            self.waitCheck = nil
            self.waitDiagnostics.record(readings, for: due, at: Date())
            self.readMetrics(clockOnly: true)
        }
    }

    // MARK: - 历史用量、索引与价格

    func loadUsageHistory(_ period: CodexUsagePeriod) async throws {
        let revision = usageHistory.id
        let result = try await usageHistory.loading(period, home: codexHomeURL(), prices: currentPrices)
        try Task.checkCancellation()
        guard usageHistory.id == revision else { return }
        usageHistory = result
    }

    func clearUsageHistory() {
        usageHistory = CodexUsageHistory()
    }

    func rebuildHistoryIndex() {
        guard !isRebuildingIndex else { return }
        clearUsageHistory()
        isRebuildingIndex = true
        indexStatus = "正在重建索引…"
        metricsQueue.async { [metricsReader] in
            let result = Result { try metricsReader.clearHistoryIndex() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success:
                    self.rebuildReady = true
                    self.pendingMetricPaths.formUnion(self.knownLogs)
                    self.refresh(forceProcesses: false)
                case .failure(let error):
                    self.isRebuildingIndex = false
                    self.indexStatus = "重建失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func applyPrices(_ prices: CodexPrice, status: String) {
        if prices.version != currentPrices.version || prices.updated != currentPrices.updated { clearUsageHistory() }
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
                applyPrices(prices, status: "已同步价格")
            } catch {
                priceStatus = "更新失败，沿用上次可用价格"
            }
            nextPriceCheck = Date().addingTimeInterval(CodexPriceCache.interval)
        }
    }
}
