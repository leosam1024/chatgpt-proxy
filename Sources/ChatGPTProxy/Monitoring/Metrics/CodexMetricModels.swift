import Foundation

enum CodexMetricPhase: String, Equatable {
    case waiting, afterTool, betweenRequests, generating, compacting, tool, agentWait, command, webSearch, fileChange, mcp, finished

    var isWaiting: Bool { self == .waiting || self == .afterTool || self == .betweenRequests }

    var title: String {
        switch self {
        case .waiting: return "等待首次输出"
        case .afterTool: return "工具后等待"
        case .betweenRequests: return "等待下一步"
        case .generating: return "正在生成"
        case .compacting: return "压缩上下文"
        case .tool: return "执行工具"
        case .agentWait: return "等待子任务"
        case .command: return "执行命令"
        case .webSearch: return "检索网页"
        case .fileChange: return "修改文件"
        case .mcp: return "调用 MCP"
        case .finished: return "已完成"
        }
    }
}

struct CodexWait: Hashable {
    let phase: CodexMetricPhase
    let start: Date
    var end: Date?
    var next: CodexMetricPhase?
    var duration: TimeInterval { end?.timeIntervalSince(start) ?? 0 }
}

enum CodexAttention: Equatable {
    case approval, userInput
    var title: String { self == .approval ? "等待审批" : "等待用户输入" }
}

struct CodexTurnMetric: Equatable {
    let startedAt: Date
    var elapsedSeconds = 0.0
    var initialWaitSeconds = 0.0
    var afterToolSeconds = 0.0
    var intervalSeconds = 0.0
    var compactionSeconds = 0.0
    var generatingSeconds = 0.0
    var executionSeconds = 0.0
    var agentWaitSeconds = 0.0
    var promptSeconds = 0.0
    var longestWait: CodexWait?
    var waitingSeconds: Double { initialWaitSeconds + afterToolSeconds }
    var toolSeconds: Double { executionSeconds + agentWaitSeconds }
    var otherSeconds: Double { promptSeconds + intervalSeconds + compactionSeconds }
    var firstOutputWaitSeconds: Double?
    var requestCount = 0
    var inputTokens = 0
    var outputTokens = 0
    // 日志只有阶段事件，不是模型或工具的精确起止计时。
    let estimated = true

    mutating func advance(to date: Date, phase: CodexMetricPhase?) {
        guard phase != .finished else { return }
        let delta = max(0, date.timeIntervalSince(startedAt) - elapsedSeconds)
        elapsedSeconds += delta
        add(delta, to: phase)
    }

    mutating func add(_ delta: TimeInterval, to phase: CodexMetricPhase?) {
        switch phase {
        case .waiting: initialWaitSeconds += delta
        case .afterTool: afterToolSeconds += delta
        case .betweenRequests: intervalSeconds += delta
        case .compacting: compactionSeconds += delta
        case .generating: generatingSeconds += delta
        case .tool, .command, .webSearch, .fileChange, .mcp: executionSeconds += delta
        case .agentWait: agentWaitSeconds += delta
        case nil: promptSeconds += delta
        case .finished: break
        }
    }
}

struct CodexTaskMetric: Identifiable, Equatable {
    struct TurnKey: Hashable {
        let thread: String
        let turn: String?
    }

    var id: String
    var path: String
    var parentID: String?
    var effort: String? = nil
    var fastMode = false
    var transport: CodexTransport?
    var isCLI: Bool
    var model: String?
    var provider: String?
    var phase: CodexMetricPhase
    var outputTokensPerSecond: Double?
    var speedEstimated: Bool
    var lastEventAt: Date?
    var warning: String?
    var averageTokensPerSecond: Double? = nil
    var averageSampleCount = 0
    var firstOutputWaitSeconds: Double? = nil
    var phaseStartedAt: Date? = nil
    var slowdownRatio: Double? = nil
    var baselineSampleCount = 0
    var turn: CodexTurnMetric?
    var turnID: String?
    var attention: CodexAttention?
    var consecutiveToolFailures = 0
    var title: String? = nil
    var workingDirectory: String? = nil
    var imageContext: CodexImageContext?
    var waitTrace: CodexRequestTrace?
    var upload: CodexUpload?
    var waitUpload: CodexUpload?
    var longestWaitUpload: CodexUpload?

    var turnKey: TurnKey { TurnKey(thread: id, turn: turnID) }
    var completedAt: Date? { phase == .finished ? phaseStartedAt : nil }

    var displayTitle: String {
        if let title { return title }
        let directory = workingDirectory.map { ($0 as NSString).lastPathComponent } ?? ""
        let label = directory.isEmpty ? (parentID == nil ? "Codex 任务" : "子任务") : directory
        let key = id == path ? (path as NSString).deletingPathExtension : id
        return "\(label) · \(key.suffix(8))"
    }

    static func cleanTitle(_ value: String?) -> String? {
        guard let value else { return nil }
        let title = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.isEmpty ? nil : String(title.prefix(80))
    }

    static let quietThreshold: TimeInterval = 180

    var currentWait: CodexWait? {
        guard phase.isWaiting, let phaseStartedAt, let turn, phaseStartedAt >= turn.startedAt else { return nil }
        return CodexWait(phase: phase, start: phaseStartedAt)
    }

    var quietDuration: TimeInterval? {
        guard phase.isWaiting || phase == .generating, attention == nil, warning == nil,
              consecutiveToolFailures < 3, let turn, let lastEventAt, let phaseStartedAt else { return nil }
        let lastProgress = max(turn.startedAt, lastEventAt, phaseStartedAt)
        let duration = turn.elapsedSeconds - lastProgress.timeIntervalSince(turn.startedAt)
        return duration >= Self.quietThreshold ? duration : nil
    }
}

struct CodexSpeedPoint: Identifiable, Equatable {
    var id: Date { date }
    var date: Date
    var tokensPerSecond: Double
    var sampleCount = 0
    var outputTokens = 0
    var peakTokensPerSecond: Double = 0
    var averageResponseSeconds: Double? = nil
    var slowdownRatio: Double? = nil
}

struct CodexProviderComparison: Identifiable, Equatable {
    var id: String { provider + ":" + model }
    var provider: String
    var model: String
    var averageResponseSeconds: Double
    var averageTokensPerSecond: Double
    var peakTokensPerSecond: Double
    var sampleCount: Int
    var outputTokens: Int
    var confidence: String
    var firstOutputWaitSeconds: Double? = nil
    var firstOutputSampleCount = 0
}

struct CodexUsage: Equatable, Sendable {
    var costUSD: Double?
    var unpricedResponses = 0
    var inputTokens = 0
    var outputTokens = 0
    var requestCount = 0
    var timedCount = 0
    var responseSeconds: TimeInterval = 0
    var cachedTokens = 0
    var cacheReportedInput = 0

    var averageResponseSeconds: TimeInterval? {
        timedCount > 0 ? responseSeconds / Double(timedCount) : nil
    }
    var cacheHitRatio: Double? {
        cacheReportedInput > 0 ? Double(cachedTokens) / Double(cacheReportedInput) : nil
    }

    mutating func add(_ other: Self) {
        if let cost = other.costUSD { costUSD = (costUSD ?? 0) + cost }
        unpricedResponses += other.unpricedResponses
        inputTokens += other.inputTokens
        outputTokens += other.outputTokens
        requestCount += other.requestCount
        timedCount += other.timedCount
        responseSeconds += other.responseSeconds
        cachedTokens += other.cachedTokens
        cacheReportedInput += other.cacheReportedInput
    }
}

struct CodexSnapshot: Equatable {
    static let completedLimit = 3
    var tasks: [CodexTaskMetric] = []
    var recentCompleted: [CodexTaskMetric] = []
    var activeTasks: [CodexTaskMetric] { tasks.filter { $0.phase != .finished } }
    var quietTaskCount: Int { tasks.lazy.filter { $0.quietDuration != nil }.count }
    var outputTokensPerSecond: Double?
    var speedEstimated = false
    var priceDate = CodexPrice.bundled.updated
    var todayStart: Date?
    var today = CodexUsage()
    var history: [CodexSpeedPoint] = []
    var quotas: [CodexQuotaMetric] = []
    var observedAt: Date?
    var averageTokensPerSecond: Double? = nil
    var peakTokensPerSecond: Double? = nil
    var measuredSampleCount = 0
    var providerComparisons: [CodexProviderComparison] = []
}

// 内部样本保留模型请求区间；工具执行时间不参与吞吐量统计。
struct CodexMetricResponse {
    let date: Date
    let sessionID: String
    let group: CodexMetricModelGroup?
    var duration: TimeInterval?
    let firstOutputWait: TimeInterval?
    let output: Int
    var segments: [DateInterval]
}

struct CodexMetricModelGroup: Hashable {
    let provider: String
    let model: String

    init?(provider: String?, model: String?) {
        guard let provider, !provider.isEmpty, let model, !model.isEmpty else { return nil }
        self.provider = provider
        self.model = model
    }
}
