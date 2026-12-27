import Foundation

final class CodexMetricsEngine {
    private struct Usage: Decodable {
        var input_tokens: Int?
        var output_tokens: Int?
        var cached_input_tokens: Int?
        var cache_write_input_tokens: Int?

        var nonnegative: Bool {
            (input_tokens ?? 0) >= 0 && (output_tokens ?? 0) >= 0 &&
            (cached_input_tokens ?? 0) >= 0 && (cache_write_input_tokens ?? 0) >= 0
        }

        // 只约束单次响应；长会话的累计计数器用完整的 64 位，先求差再校验。
        var validResponse: Bool {
            let input = input_tokens ?? 0, output = output_tokens ?? 0
            return nonnegative && UInt32(exactly: input) != nil && UInt32(exactly: output) != nil
        }

        func difference(from previous: Usage) -> Usage {
            func delta(_ key: KeyPath<Usage, Int?>) -> Int {
                max(0, (self[keyPath: key] ?? 0) - (previous[keyPath: key] ?? 0))
            }
            return Usage(input_tokens: delta(\.input_tokens), output_tokens: delta(\.output_tokens),
                         cached_input_tokens: cached_input_tokens != nil && previous.cached_input_tokens != nil ? delta(\.cached_input_tokens) : nil,
                         cache_write_input_tokens: delta(\.cache_write_input_tokens))
        }
    }
    private struct Info: Decodable {
        var total_token_usage: Usage?
        var last_token_usage: Usage?
    }
    private struct Window: Decodable {
        var used_percent: Double?
        var window_minutes: Double?
        var resets_at: Double?
        var resets_in_seconds: Double?
    }
    private struct Limits: Decodable {
        var limit_id: String?
        var plan_type: String?
        var primary: Window?
        var secondary: Window?
    }
    private struct Spawn: Decodable { var parent_thread_id: String? }
    private struct Subagent: Decodable { var thread_spawn: Spawn? }
    private struct Source: Decodable {
        var subagent: Subagent?
        enum CodingKeys: String, CodingKey { case subagent }
        init(from decoder: Decoder) throws {
            guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            subagent = try? values.decode(Subagent.self, forKey: .subagent)
        }
    }
    private struct Item: Decodable {
        var id: String?
        var type: String?
        var status: String?
        var exit_code: Int?
    }
    private struct Payload: Decodable {
        var item: Item?
        var effort: String?
        var type: String?
        var id: String?
        var model: String?
        var model_provider: String?
        var parent_thread_id: String?
        var source: Source?
        var response_id: String?
        var thread_id: String?
        var turn_id: String?
        var call_id: String?
        var exit_code: Int?
        var success: Bool?
        var isBlocking: Bool?
        var role: String?
        var name: String?
        var status: String?
        var usage: Usage?
        var info: Info?
        var rate_limits: Limits?
        var subagent_history_start_ordinal: Int?
    }
    private struct Line: Decodable {
        var type: String
        var timestamp: String
        var ordinal: Int?
        var payload: Payload
    }
    private final class Session {
        var id: String
        var parent: String?
        var model: String?
        var effort: String?
        var provider: String?
        var created: Date?
        var ordinal: Int?
        var last: Date?
        var start: Date?
        var firstOutputWait: TimeInterval?
        var phaseStarted: Date?
        var segments: [DateInterval] = []
        var phase = CodexMetricPhase.waiting
        var modern = false
        var previousTotal: Usage?
        var recent: [Response] = []
        var quotas: [CodexQuotaMetric] = []
        var turn: CodexTurnMetric?
        var turnID: String?
        var turnResponses: Set<String> = []
        var repeatedFailures = 0
        var runningTools: Set<String> = []
        var completedTools: Set<String> = []
        var prompts: [String: CodexAttention] = [:]
        var attention: CodexAttention? { prompts.values.contains(.approval) ? .approval : prompts.values.first }
        var latestWait: TimeInterval?
        var betweenRequests = false
        // 用量结算不代表下一请求已发出。无明确阶段的间隔和人工等待单独归类。
        var timingPhase: CodexMetricPhase? {
            attention != nil || (betweenRequests && phase == .waiting) ? nil : phase
        }

        init(id: String) { self.id = id }

        func usage(for event: Line, at date: Date) -> (usage: Usage, key: String)? {
            let p = event.payload
            if event.type == "token_usage_record", let usage = p.usage {
                guard usage.validResponse else { return nil }
                modern = true
                let key = p.response_id.map { "response:" + $0 } ?? "record:\(p.thread_id ?? id):\(date.timeIntervalSince1970)"
                return (usage, key)
            }
            guard event.type == "event_msg", p.type == "token_count", !modern,
                  let total = p.info?.total_token_usage, total.nonnegative else { return nil }
            let usage = previousTotal.map { total.difference(from: $0) } ?? p.info?.last_token_usage
            previousTotal = total
            guard let usage, usage.validResponse else { return nil }
            return (usage, "legacy:\(id):\(total.input_tokens ?? 0):\(total.output_tokens ?? 0)")
        }

        func startTurn(_ id: String?, at date: Date) {
            turnID = id
            betweenRequests = false
            turn = CodexTurnMetric(startedAt: date)
            turnResponses.removeAll()
            repeatedFailures = 0
            runningTools.removeAll()
            completedTools.removeAll()
            prompts.removeAll()
            phaseStarted = date
            start = date
            firstOutputWait = nil
            latestWait = nil
            segments = []
            phase = .waiting
        }

        func beginTool(_ id: String?, at date: Date, prompt: CodexAttention? = nil) {
            if let start, date > start { segments.append(DateInterval(start: start, end: date)) }
            start = nil
            betweenRequests = false
            runningTools.insert(id ?? "")
            prompts[id ?? ""] = prompt
            phase = .tool
        }

        func endTool(_ id: String?, at date: Date, failed: Bool?) {
            // 命令完成和函数返回可能是同一个调用；并行时只在最后一个返回后恢复模型计时。
            if let id, !completedTools.insert(id).inserted { return }
            let key = id ?? ""
            runningTools.remove(key)
            prompts.removeValue(forKey: key)
            repeatedFailures = failed == true ? repeatedFailures + 1 : 0
            guard runningTools.isEmpty else { return }
            betweenRequests = false
            phase = .waiting
            start = date
        }

        func observeOutput(at date: Date) {
            if let started = turn?.startedAt, turn?.firstOutputWaitSeconds == nil {
                turn?.firstOutputWaitSeconds = max(0, date.timeIntervalSince(started))
            }
            guard runningTools.isEmpty else { return }
            phase = .generating
            if firstOutputWait == nil, let start {
                firstOutputWait = segments.reduce(0) { $0 + $1.duration } + max(0, date.timeIntervalSince(start))
            }
        }

        func matchesTurn(_ id: String?) -> Bool {
            guard let id, !id.isEmpty, let turnID else { return true }
            return id == turnID
        }

        func apply(_ event: Line, at date: Date) {
            let p = event.payload
            if event.type == "event_msg", p.type == "task_started" {
                startTurn(p.turn_id, at: date)
                return
            }
            guard phase != .finished, matchesTurn(p.turn_id) else { return }
            let prior = phase, priorAttention = attention
            turn?.advance(to: date, phase: timingPhase)
            if event.type == "event_msg" {
                switch p.type {
                case "task_complete", "turn_aborted":
                    phase = .finished
                    start = nil
                    prompts.removeAll()
                    runningTools.removeAll()
                case "item_started", "item_completed":
                    guard let item = p.item else { break }
                    switch item.type {
                    case "CommandExecution", "McpToolCall", "DynamicToolCall", "CollabAgentToolCall", "FileChange", "WebSearch":
                        if p.type == "item_started" {
                            beginTool(item.id, at: date)
                        } else {
                            endTool(item.id, at: date, failed: item.exit_code.map { $0 != 0 } ?? item.status.map { $0.lowercased() == "failed" })
                        }
                    case "Reasoning", "AgentMessage": observeOutput(at: date)
                    default: break
                    }
                case "agent_message", "agent_reasoning": observeOutput(at: date)
                case "exec_approval_request", "apply_patch_approval_request", "request_permissions":
                    beginTool(p.call_id, at: date, prompt: .approval)
                case "request_user_input":
                    if p.isBlocking != false { beginTool(p.call_id, at: date, prompt: .userInput) }
                    else if prompts[p.call_id ?? ""] == .userInput { endTool(p.call_id, at: date, failed: nil) }
                case "exec_command_begin", "patch_apply_begin": beginTool(p.call_id, at: date)
                case "exec_command_end", "patch_apply_end":
                    let failed = p.exit_code.map { $0 != 0 } ?? p.success.map { !$0 } ?? p.status.map { $0 == "failed" }
                    endTool(p.call_id, at: date, failed: failed)
                default: break
                }
            } else if event.type == "response_item" {
                switch p.type {
                case "function_call", "custom_tool_call", "local_shell_call":
                    let prompt: CodexAttention? = p.name == "request_user_input" ? .userInput : p.name == "request_permissions" ? .approval : nil
                    beginTool(p.call_id ?? p.id, at: date, prompt: prompt)
                case "web_search_call":
                    if p.status == "completed" || p.status == "failed" { endTool(p.id, at: date, failed: p.status == "failed") }
                    else { beginTool(p.id, at: date) }
                case "function_call_output", "custom_tool_call_output":
                    endTool(p.call_id, at: date, failed: p.status.map { $0 == "failed" || $0 == "error" })
                case "reasoning": observeOutput(at: date)
                case "message" where p.role == "assistant": observeOutput(at: date)
                default: break
                }
            }
            if prior != phase || priorAttention != attention { phaseStarted = date }
        }
    }
    // 阶梯价要按单次请求重估；全天只留去重、计价所需的字段。
    private struct Bill {
        let date: Date
        let sessionID: String
        let model: String?
        let input: Int
        let cached: Int?
        let write: Int
        let output: Int
    }
    private struct Response {
        let date: Date
        let sessionID: String
        let group: ModelGroup?
        let duration: TimeInterval?
        let firstOutputWait: TimeInterval?
        let output: Int
        let segments: [DateInterval]
    }
    private struct ModelGroup: Hashable {
        let provider: String
        let model: String

        init?(provider: String?, model: String?) {
            guard let provider, !provider.isEmpty, let model, !model.isEmpty else { return nil }
            self.provider = provider
            self.model = model
        }
    }
    private struct Timings {
        var count = 0
        var seconds = 0.0
        var output = 0
        var peak = 0.0
        var speedSum = 0.0
        var waits = 0
        var waitSeconds = 0.0
        var rate: Double? { seconds > 0 ? Double(output) / seconds : nil }

        mutating func record(_ response: Response, duration: Double) {
            count += 1
            seconds += duration
            output += response.output
            let speed = Double(response.output) / duration
            peak = max(peak, speed)
            speedSum += speed
            if let wait = response.firstOutputWait {
                waits += 1
                waitSeconds += wait
            }
        }
    }
    private var sessions: [String: Session] = [:]
    private var savedQuotas: [String: [CodexQuotaMetric]] = [:]
    private var bills: [String: Bill] = [:]
    private var pending: [String: Response] = [:]
    private var recent: [Response] = []
    private var byMinute: [Int: [ModelGroup?: Timings]] = [:]
    private var groups: [ModelGroup: Timings] = [:]
    private var bySession: [String: [ModelGroup: Timings]] = [:]
    private var day: Date?
    private var nextUpdate = Date.distantPast
    private var daily = CodexSnapshot()
    var prices = CodexPrice.bundled {
        didSet {
            daily.todayCostUSD = nil
            daily.unpricedResponses = 0
            daily.priceDate = prices.updated
            for (key, bill) in bills where bill.date >= (day ?? .distantFuture) && pending[key] == nil {
                addCost(bill)
            }
        }
    }
    private var observedAt: Date?
    private let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let whole = ISO8601DateFormatter()

    func reset(path: String) {
        sessions.removeValue(forKey: path)
        savedQuotas.removeValue(forKey: path)
    }

    func retainSessions(paths: Set<String>) {
        for (path, session) in sessions where !paths.contains(path) {
            if !session.quotas.isEmpty { savedQuotas[path] = session.quotas }
            sessions.removeValue(forKey: path)
        }
    }

    func consume(_ line: Data, path: String) {
        guard let event = try? JSONDecoder().decode(Line.self, from: line),
              let date = fractional.date(from: event.timestamp) ?? whole.date(from: event.timestamp) else { return }
        let s: Session
        if let existing = sessions[path] { s = existing }
        else {
            s = Session(id: path)
            sessions[path] = s
            savedQuotas.removeValue(forKey: path)
        }
        let p = event.payload
        if event.type == "session_meta" {
            if s.created == nil {
                s.id = p.id ?? path
                s.parent = p.parent_thread_id ?? p.source?.subagent?.thread_spawn?.parent_thread_id
                s.provider = p.model_provider.flatMap { $0.isEmpty ? nil : $0 }
                s.created = date
                s.ordinal = p.subagent_history_start_ordinal
            }
            return
        }
        if let created = s.created, date < created.addingTimeInterval(-2) { return }
        if let first = s.ordinal, let ordinal = event.ordinal, ordinal < first { return }
        s.last = date
        observedAt = max(observedAt ?? date, date)
        if event.type == "turn_context" {
            if let model = p.model { s.model = model }
            s.effort = p.effort
            if let provider = p.model_provider, provider != s.provider {
                s.provider = provider
                s.quotas = []
            }
        }
        s.apply(event, at: date)
        if let (usage, key) = s.usage(for: event, at: date), (usage.input_tokens ?? 0) > 0 || (usage.output_tokens ?? 0) > 0 {
            record(usage, key: key, payload: p, at: date, session: s)
        }
        if event.type == "event_msg", p.type == "token_count", let limits = p.rate_limits, let provider = s.provider,
           provider != "openai" || limits.limit_id == nil || limits.limit_id == "codex" {
            let quotas = [("primary", limits.primary), ("secondary", limits.secondary)].compactMap { key, window -> CodexQuotaMetric? in
                guard let window, let used = window.used_percent else { return nil }
                let reset = window.resets_at.map(Date.init(timeIntervalSince1970:)) ?? window.resets_in_seconds.map { date.addingTimeInterval($0) }
                return CodexQuotaMetric(key: key, usedPercent: used, minutes: window.window_minutes, resetsAt: reset,
                                        observedAt: date, provider: provider, planType: limits.plan_type)
            }
            if !quotas.isEmpty { s.quotas = quotas }
        }
    }

    private func record(_ usage: Usage, key: String, payload p: Payload, at date: Date, session s: Session) {
        // 重读同一会话时恢复本轮的请求边界，但不能再记账或把父会话副本算入子任务。
        guard bills[key].map({ $0.sessionID == s.id && $0.date == date }) ?? true else { return }
        let current = s.matchesTurn(p.turn_id)
        if current && !s.turnResponses.insert(key).inserted { return }
        var segments = current ? s.segments : []
        if current, let start = s.start, date > start { segments.append(DateInterval(start: start, end: date)) }
        let elapsed = segments.reduce(0) { $0 + $1.duration }
        let duration: TimeInterval? = elapsed >= 0.5 && elapsed <= 300 ? elapsed : nil
        let model = p.model ?? s.model
        let response = Response(date: date, sessionID: s.id, group: ModelGroup(provider: s.provider, model: model),
                                duration: duration, firstOutputWait: current ? s.firstOutputWait : nil, output: usage.output_tokens ?? 0, segments: segments)
        if bills[key] == nil {
            let input = usage.input_tokens ?? 0
            bills[key] = Bill(date: date, sessionID: s.id, model: model, input: input, cached: usage.cached_input_tokens.map { min(input, $0) },
                              write: usage.cache_write_input_tokens ?? 0, output: response.output)
            pending[key] = response
            nextUpdate = .distantPast
        }
        // 延迟到达的旧轮用量只记账，不能打断新一轮的计时。
        guard current else { return }
        s.turn?.requestCount += 1
        s.betweenRequests = true
        s.latestWait = s.firstOutputWait
        if duration != nil {
            s.recent.append(response)
            if s.recent.count > 5 { s.recent.removeFirst() }
        }
        s.segments = []
        s.start = s.phase == .tool || s.phase == .finished ? nil : date
        s.firstOutputWait = nil
        if s.phase == .generating {
            s.phase = .waiting
            s.phaseStarted = date
        }
    }

    private func addCost(_ bill: Bill) {
        if let cost = prices.estimate(model: bill.model, input: bill.input, cached: bill.cached ?? 0, write: bill.write, output: bill.output) {
            daily.todayCostUSD = (daily.todayCostUSD ?? 0) + cost
        } else { daily.unpricedResponses += 1 }
    }

    private func recordToday(_ response: Response, bill: Bill) {
        daily.todayRequestCount += 1
        daily.todayInputTokens += bill.input
        daily.todayOutputTokens += bill.output
        if let cached = bill.cached {
            daily.todayCacheReportedInput += bill.input
            daily.todayCachedTokens += cached
        }
        addCost(bill)
        guard let duration = response.duration else { return }
        daily.todayTimedCount += 1
        daily.todayResponseSeconds += duration
        if let group = response.group {
            groups[group, default: Timings()].record(response, duration: duration)
            bySession[response.sessionID, default: [:]][group, default: Timings()].record(response, duration: duration)
        }
    }

    // 今日用量和 60 分钟图表（含 30 分钟比较基线）需要同一个读取起点。
    static func historyStart(now: Date, startOfDay: Date) -> Date {
        let minute = Int(now.timeIntervalSince1970 / 60)
        return min(startOfDay, Date(timeIntervalSince1970: Double(minute - 89) * 60))
    }

    private func summarize(now: Date, startOfDay: Date) {
        guard now >= nextUpdate || day != startOfDay else { return }
        let minute = Int(now.timeIntervalSince1970 / 60)
        nextUpdate = Date(timeIntervalSince1970: Double(minute + 1) * 60)
        let cutoff = Self.historyStart(now: now, startOfDay: startOfDay)
        if day != startOfDay {
            day = startOfDay
            daily = CodexSnapshot()
            daily.priceDate = prices.updated
            groups.removeAll()
            bySession.removeAll()
            bills = bills.filter { $0.value.date >= cutoff }
            savedQuotas = savedQuotas.filter { ($0.value.first?.observedAt ?? .distantPast) >= startOfDay }
        }
        byMinute = byMinute.filter { $0.key >= minute - 89 }
        let halfHourAgo = now.addingTimeInterval(-1800)
        recent.removeAll { $0.date < halfHourAgo }
        var future: [String: Response] = [:]
        for (key, response) in pending {
            if response.date < cutoff { bills.removeValue(forKey: key); continue }
            if response.date > now {
                nextUpdate = min(nextUpdate, response.date)
                future[key] = response
                continue
            }
            if response.date >= startOfDay, let bill = bills[key] { recordToday(response, bill: bill) }
            guard let duration = response.duration else { continue }
            if response.date >= halfHourAgo { recent.append(response) }
            let bucket = Int(response.date.timeIntervalSince1970 / 60)
            if bucket >= minute - 89 {
                byMinute[bucket, default: [:]][response.group, default: Timings()].record(response, duration: duration)
            }
        }
        pending = future
        daily.providerComparisons = groups.map { group, timing in
            CodexProviderComparison(provider: group.provider, model: group.model,
                averageResponseSeconds: timing.seconds / Double(timing.count),
                averageTokensPerSecond: Double(timing.output) / timing.seconds, peakTokensPerSecond: timing.peak,
                sampleCount: timing.count, outputTokens: timing.output,
                confidence: timing.count >= 10 ? "较充分" : timing.count >= 3 ? "有限" : "样本不足",
                firstOutputWaitSeconds: timing.waits == 0 ? nil : timing.waitSeconds / Double(timing.waits), firstOutputSampleCount: timing.waits)
        }.sorted { $0.id < $1.id }
        daily.history = history(ending: minute, byMinute: byMinute)
    }

    private func otherSessionRate(_ session: Session) -> Double? {
        guard let group = ModelGroup(provider: session.provider, model: session.model), let total = groups[group] else { return nil }
        let own = bySession[session.id]?[group] ?? Timings()
        guard total.count > own.count else { return nil }
        return Double(total.output - own.output) / (total.seconds - own.seconds)
    }

    private func history(ending minute: Int, byMinute: [Int: [ModelGroup?: Timings]]) -> [CodexSpeedPoint] {
        // 每组只读前 30 个分钟桶；未知模型计入均速，但不参与降速比较。
        (minute - 59...minute).map { index in
            var point = CodexSpeedPoint(date: Date(timeIntervalSince1970: Double(index) * 60), tokensPerSecond: 0)
            guard let groups = byMinute[index] else { return point }
            var seconds = 0.0, ratioSum = 0.0
            var ratioCount = 0
            for (group, samples) in groups {
                point.sampleCount += samples.count
                point.outputTokens += samples.output
                point.peakTokensPerSecond = max(point.peakTokensPerSecond, samples.peak)
                seconds += samples.seconds
                guard let group else { continue }
                var count = 0, output = 0
                var duration = 0.0
                for previous in (index - 30)..<index {
                    guard let baseline = byMinute[previous]?[group] else { continue }
                    count += baseline.count
                    output += baseline.output
                    duration += baseline.seconds
                }
                if count >= 3, output > 0 {
                    ratioSum += samples.speedSum / (Double(output) / duration)
                    ratioCount += samples.count
                }
            }
            point.tokensPerSecond = Double(point.outputTokens) / seconds
            point.averageResponseSeconds = seconds / Double(point.sampleCount)
            if ratioCount > 0 { point.slowdownRatio = ratioSum / Double(ratioCount) }
            return point
        }
    }

    private func taskMetric(_ s: Session, path: String, isCLI: Bool, now: Date) -> CodexTaskMetric {
        let group = ModelGroup(provider: s.provider, model: s.model)
        let liveStart = now.addingTimeInterval(-3)
        let stableStart = now.addingTimeInterval(-600)
        let referenceStart = now.addingTimeInterval(-1800)
        var stable = Timings(), baseline = Timings()
        var latest: Response?
        var live = 0.0
        for sample in recent where sample.sessionID == s.id && sample.date >= stableStart && sample.date <= now {
            guard let duration = sample.duration else { continue }
            if sample.date > liveStart {
                let seconds = sample.segments.reduce(0.0) { sum, segment in
                    sum + max(0, min(now, segment.end).timeIntervalSince(max(liveStart, segment.start)))
                }
                live += Double(sample.output) * seconds / duration / 3
            }
            if let group, group == sample.group {
                stable.record(sample, duration: duration)
                if sample.date > (latest?.date ?? .distantPast) { latest = sample }
            }
        }

        // 每秒刷新时直接累计样本，不为各任务反复复制 30 分钟的响应数组。
        var local = Timings(), peers = Timings()
        let estimating = s.phase == .generating && s.start != nil && s.last.map { (0...300).contains(now.timeIntervalSince($0)) } == true
        if let group {
            if estimating {
                for sample in s.recent where sample.group == group && sample.date >= stableStart && sample.date <= now {
                    if let duration = sample.duration { local.record(sample, duration: duration) }
                }
            }
            for sample in recent where sample.date >= referenceStart && sample.date <= now && sample.group == group {
                guard let duration = sample.duration else { continue }
                if sample.date < (latest?.date ?? now) { baseline.record(sample, duration: duration) }
                if estimating && local.count == 0 && sample.sessionID != s.id { peers.record(sample, duration: duration) }
            }
        }
        var estimated = false
        if estimating, let start = s.start, let reference = local.rate ?? peers.rate ?? otherSessionRate(s) {
            estimated = true
            live += reference * max(0, now.timeIntervalSince(max(start, liveStart))) / 3
        }
        if s.phase == .finished { live = 0 }
        var task = CodexTaskMetric(id: s.id, path: path, parentID: s.parent, effort: s.effort, isCLI: isCLI,
                                   model: s.model, provider: s.provider, phase: s.phase, outputTokensPerSecond: live > 0 ? live : nil,
                                   speedEstimated: estimated, lastEventAt: s.last, warning: s.repeatedFailures >= 3 ? "工具连续失败 \(s.repeatedFailures) 次" : nil)
        task.averageTokensPerSecond = stable.rate
        task.averageSampleCount = stable.count
        task.turn = s.turn
        task.turnID = s.turnID
        task.attention = s.attention
        task.consecutiveToolFailures = s.repeatedFailures
        task.turn?.advance(to: now, phase: s.timingPhase)
        task.firstOutputWaitSeconds = s.firstOutputWait ?? s.latestWait
        task.phaseStartedAt = s.phaseStarted
        task.baselineSampleCount = baseline.count
        if let latest, let duration = latest.duration, let rate = baseline.rate, rate > 0, baseline.count >= 3 {
            task.slowdownRatio = Double(latest.output) / duration / rate
        }
        return task
    }

    func snapshot(active: [String: Bool], now: Date) -> CodexSnapshot {
        let startOfDay = Calendar.current.startOfDay(for: now)
        summarize(now: now, startOfDay: startOfDay)
        var result = daily
        result.observedAt = observedAt
        var taskIDs = Set<String>()
        var parents: [String: String] = [:]
        result.tasks = active.keys.sorted().compactMap { path in
            guard let session = sessions[path], taskIDs.insert(session.id).inserted else { return nil }
            parents[session.id] = session.parent
            return taskMetric(session, path: path, isCLI: active[path] == true, now: now)
        }
        func root(_ task: CodexTaskMetric) -> String {
            var id = task.id
            var seen: Set<String> = []
            while seen.insert(id).inserted, let parent = parents[id] { id = parent }
            return id
        }
        result.tasks.sort {
            let lhs = root($0), rhs = root($1)
            if lhs != rhs { return lhs < rhs }
            if ($0.parentID == nil) != ($1.parentID == nil) { return $0.parentID == nil }
            return $0.id < $1.id
        }
        let speeds = result.tasks.compactMap(\.outputTokensPerSecond)
        result.outputTokensPerSecond = speeds.isEmpty ? nil : speeds.reduce(0, +)
        result.speedEstimated = result.tasks.contains { $0.speedEstimated }
        let cutoff = now.addingTimeInterval(-600)
        var measured = Timings()
        for sample in recent where sample.date >= cutoff && sample.date <= now {
            if let duration = sample.duration { measured.record(sample, duration: duration) }
        }
        result.averageTokensPerSecond = measured.rate
        result.measuredSampleCount = measured.count
        result.peakTokensPerSecond = measured.count > 0 ? measured.peak : nil
        let providers = Set(result.tasks.compactMap(\.provider))
        // 两个窗口来自同一份快照，切换套餐后不能拼入旧会话的另一个窗口。
        var newest: [String: [CodexQuotaMetric]] = [:]
        func consider(_ quotas: [CodexQuotaMetric]) {
            guard let first = quotas.first, active.isEmpty || providers.contains(first.provider) else { return }
            if first.observedAt > (newest[first.provider]?.first?.observedAt ?? .distantPast) {
                newest[first.provider] = quotas
            }
        }
        for (path, s) in sessions where active[path] != nil || (s.last ?? .distantPast) >= startOfDay { consider(s.quotas) }
        for quotas in savedQuotas.values where (quotas.first?.observedAt ?? .distantPast) >= startOfDay { consider(quotas) }
        result.quotas = newest.keys.sorted().flatMap { newest[$0] ?? [] }
        return result
    }
}
