import Foundation

enum CodexMetricPhase: String, Equatable {
    case waiting, generating, tool, finished
    var title: String {
        switch self {
        case .waiting: return "等待响应"
        case .generating: return "正在生成"
        case .tool: return "执行工具"
        case .finished: return "已完成"
        }
    }
}

enum CodexAttention: Equatable {
    case approval, userInput
    var title: String { self == .approval ? "等待审批" : "等待用户输入" }
}

struct CodexTurnMetric: Equatable {
    let startedAt: Date
    var elapsedSeconds = 0.0
    var waitingSeconds = 0.0
    var generatingSeconds = 0.0
    var toolSeconds = 0.0
    var otherSeconds = 0.0
    var firstOutputWaitSeconds: Double?
    var requestCount = 0
    // 日志只有阶段事件，不是模型或工具的精确起止计时。
    let estimated = true

    mutating func advance(to date: Date, phase: CodexMetricPhase?) {
        guard phase != .finished else { return }
        let delta = max(0, date.timeIntervalSince(startedAt) - elapsedSeconds)
        elapsedSeconds += delta
        switch phase {
        case .waiting: waitingSeconds += delta
        case .generating: generatingSeconds += delta
        case .tool: toolSeconds += delta
        case nil: otherSeconds += delta
        case .finished: break
        }
    }
}

struct CodexTaskMetric: Identifiable, Equatable {
    var id: String
    var path: String
    var parentID: String?
    var effort: String? = nil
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

struct CodexSnapshot: Equatable {
    var tasks: [CodexTaskMetric] = []
    var outputTokensPerSecond: Double?
    var speedEstimated = false
    var priceDate = CodexPrice.bundled.updated
    var todayCostUSD: Double?
    var unpricedResponses = 0
    var todayInputTokens = 0
    var todayOutputTokens = 0
    var todayRequestCount = 0
    var todayTimedCount = 0
    var todayResponseSeconds: TimeInterval = 0
    var todayCachedTokens = 0
    var todayCacheReportedInput = 0
    var averageResponseSeconds: TimeInterval? {
        todayTimedCount > 0 ? todayResponseSeconds / Double(todayTimedCount) : nil
    }
    var cacheHitRatio: Double? {
        todayCacheReportedInput > 0 ? Double(todayCachedTokens) / Double(todayCacheReportedInput) : nil
    }
    var history: [CodexSpeedPoint] = []
    var quotas: [CodexQuotaMetric] = []
    var observedAt: Date?
    var averageTokensPerSecond: Double? = nil
    var peakTokensPerSecond: Double? = nil
    var measuredSampleCount = 0
    var providerComparisons: [CodexProviderComparison] = []
}
