import Foundation

// 同一路径重读时重建会话状态；跨会话的去重账本不在这里清空。
final class CodexMetricSession {
    private(set) var id: String
    private(set) var parent: String?
    var isCLI = false
    private(set) var isSubagent = false
    private(set) var workingDirectory: String?
    private(set) var agentTitle: String?
    var imageContext: CodexImageContext?
    private(set) var model: String?
    private(set) var effort: String?
    private(set) var fastMode = false
    private(set) var provider: String?
    private(set) var created: Date?
    private(set) var ordinal: Int?
    private(set) var last: Date?
    private(set) var start: Date?
    private(set) var firstOutputWait: TimeInterval?
    private(set) var phaseStarted: Date?
    private var segments: [DateInterval] = []
    private(set) var phase = CodexMetricPhase.waiting
    private var hasResponseUsageRecords = false
    private var previousTotal: CodexMetricEvent.Usage?
    private(set) var recent: [CodexMetricResponse] = []
    private(set) var quotas: [CodexQuotaMetric] = []
    private(set) var turn: CodexTurnMetric?
    private(set) var turnID: String?
    private var turnResponses: Set<String> = []
    private(set) var repeatedFailures = 0
    private var runningTools: [String: CodexMetricPhase] = [:]
    private var completedTools: Set<String> = []
    private var prompts: [String: CodexAttention] = [:]
    var attention: CodexAttention? { prompts.values.contains(.approval) ? .approval : prompts.values.first }
    private(set) var latestWait: TimeInterval?
    private var waitAtUsage: (key: String, wait: CodexWait, longest: CodexWait?)?
    var timingPhase: CodexMetricPhase? { attention == nil ? phase : nil }

    init(id: String) { self.id = id }

    func applyMetadata(_ payload: CodexMetricEvent.Payload, path: String, at date: Date) {
        guard created == nil else { return }
        id = payload.id ?? path
        parent = payload.parent_thread_id ?? payload.source?.subagent?.thread_spawn?.parent_thread_id
        isCLI = payload.source?.isCLI == true
        isSubagent = parent != nil || payload.source?.subagent != nil
        provider = payload.model_provider.flatMap { $0.isEmpty ? nil : $0 }
        created = date
        ordinal = payload.subagent_history_start_ordinal
        workingDirectory = payload.cwd?.value
        let spawn = payload.source?.subagent?.thread_spawn
        agentTitle = CodexTaskMetric.cleanTitle(payload.agent_nickname?.value) ?? CodexTaskMetric.cleanTitle(spawn?.agent_nickname?.value)
            ?? CodexTaskMetric.cleanTitle(payload.agent_role?.value) ?? CodexTaskMetric.cleanTitle(spawn?.agent_role?.value)
    }

    private func applyContext(_ event: CodexMetricEvent, at date: Date) {
        let payload = event.payload
        if event.type == "event_msg", payload.type == "thread_settings_applied", payload.thread_id == id {
            let tier = payload.thread_settings?.service_tier?.value
            fastMode = tier == "priority" || tier == "fast"
        }
        if event.type == "turn_context" {
            if let cwd = payload.cwd?.value { workingDirectory = cwd }
            if let model = payload.model { self.model = model }
            effort = payload.effort?.value
            if let provider = payload.model_provider, provider != self.provider {
                self.provider = provider
                quotas = []
            }
        }
        if event.type == "event_msg", payload.type == "token_count", let limits = payload.rate_limits, let provider,
           provider != "openai" || limits.limit_id == nil || limits.limit_id == "codex" {
            let windows = [("primary", limits.primary), ("secondary", limits.secondary)].compactMap { key, window -> CodexQuotaMetric? in
                guard let window, let used = window.used_percent else { return nil }
                let reset = window.resets_at.map(Date.init(timeIntervalSince1970:)) ?? window.resets_in_seconds.map { date.addingTimeInterval($0) }
                return CodexQuotaMetric(key: key, usedPercent: used, minutes: window.window_minutes, resetsAt: reset,
                                        observedAt: date, provider: provider, planType: limits.plan_type)
            }
            if !windows.isEmpty { quotas = windows }
        }
    }

    func apply(_ event: CodexMetricEvent, at date: Date) {
        // 额度和会话设置可能晚于本轮结束，不能被下面的轮次过滤丢弃。
        applyContext(event, at: date)
        let payload = event.payload
        if event.type == "event_msg", payload.type == "task_started" {
            startTurn(payload.turn_id, at: date)
            return
        }
        guard phase != .finished, matchesTurn(payload.turn_id) else { return }
        let prior = phase, priorAttention = attention
        turn?.advance(to: date, phase: timingPhase)
        if event.type == "event_msg" { applyMessage(payload, at: date) }
        else if event.type == "response_item" { applyResponseItem(payload, at: date) }
        if prior != phase || priorAttention != attention { changedPhase(from: prior, at: date) }
    }

    func matchesTurn(_ id: String?) -> Bool {
        guard let id, !id.isEmpty, let turnID else { return true }
        return id == turnID
    }

    // 压缩用量可能先于完成事件到达；只回拨有起止证据的等待区间。
    func finishCompaction(_ payload: CodexMetricEvent.Payload, at date: Date) -> String? {
        guard matchesTurn(payload.turn_id), let boundary = phaseStarted, turn != nil else { return nil }
        if phase == .compacting {
            phase = .betweenRequests
            phaseStarted = date
            last = date
            start = date
            return nil
        }
        guard phase.isWaiting, let from = payload.started_at_ms, let to = payload.completed_at_ms else { return nil }
        let begin = Date(timeIntervalSince1970: Double(from) / 1000)
        let end = min(date, Date(timeIntervalSince1970: Double(to) / 1000))
        guard begin < end, boundary <= end else { return nil }
        let previous = phase
        var waiting = previous
        var key: String?
        if phase == .betweenRequests, let prior = waitAtUsage, prior.wait.end == boundary, begin >= prior.wait.start, begin < boundary {
            key = prior.key
            turn?.longestWait = prior.longest
            turn?.add(begin.timeIntervalSince(boundary), to: prior.wait.phase)
            phaseStarted = prior.wait.start
            waiting = prior.wait.phase
            if recent.last?.date == boundary { recent.removeLast() }
        } else if begin < boundary { return nil }
        phase = .compacting
        changedPhase(from: waiting, at: begin)
        turn?.add(max(boundary, begin).timeIntervalSince(date), to: previous)
        turn?.compactionSeconds += end.timeIntervalSince(begin)
        turn?.intervalSeconds += date.timeIntervalSince(end)
        waitAtUsage = nil
        phase = .betweenRequests
        phaseStarted = end
        last = end
        start = end
        return key
    }

    func usage(for event: CodexMetricEvent, at date: Date) -> (usage: CodexMetricEvent.Usage, key: String)? {
        let payload = event.payload
        // 新格式按响应记账，出现后停止使用同一会话的旧累计计数。
        if event.type == "token_usage_record", let usage = payload.usage {
            guard usage.validResponse else { return nil }
            hasResponseUsageRecords = true
            let key = payload.response_id.map { "response:" + $0 } ?? "record:\(payload.thread_id ?? id):\(date.timeIntervalSince1970)"
            return (usage, key)
        }
        guard event.type == "event_msg", payload.type == "token_count", !hasResponseUsageRecords,
              let total = payload.info?.total_token_usage, total.nonnegative else { return nil }
        let usage = previousTotal.map { total.difference(from: $0) } ?? payload.info?.last_token_usage
        previousTotal = total
        guard let usage, usage.validResponse else { return nil }
        return (usage, "legacy:\(id):\(total.input_tokens ?? 0):\(total.output_tokens ?? 0)")
    }

    func prepareResponse(usage: CodexMetricEvent.Usage, key: String, turnID: String?, model responseModel: String?, at date: Date) -> CodexMetricResponse? {
        let current = matchesTurn(turnID)
        if current && !turnResponses.insert(key).inserted { return nil }
        var measuredSegments = current ? segments : []
        if current, let start, date > start { measuredSegments.append(DateInterval(start: start, end: date)) }
        let elapsed = measuredSegments.reduce(0) { $0 + $1.duration }
        // 批量补写或过长空档仍计用量，但不作为速度样本。
        let duration: TimeInterval? = elapsed >= 0.5 && elapsed <= 300 && phase != .compacting ? elapsed : nil
        return CodexMetricResponse(date: date, sessionID: id, group: CodexMetricModelGroup(provider: provider, model: responseModel),
                                   duration: duration, firstOutputWait: current ? firstOutputWait : nil, output: usage.output_tokens ?? 0, segments: measuredSegments)
    }

    func settleUsage(_ usage: CodexMetricEvent.Usage, response: CodexMetricResponse, key: String, at date: Date) {
        last = date
        turn?.requestCount += 1
        turn?.inputTokens += usage.input_tokens ?? 0
        turn?.outputTokens += usage.output_tokens ?? 0
        if let first = firstOutputWait { latestWait = first }
        waitAtUsage = nil
        if phase.isWaiting, segments.isEmpty, firstOutputWait == nil, let start = phaseStarted {
            waitAtUsage = (key, CodexWait(phase: phase, start: start, end: date), turn?.longestWait)
        }
        if response.duration != nil {
            recent.append(response)
            // 最近五个样本之外多留一条，便于移除稍后被确认是压缩的最新用量。
            if recent.count > 6 { recent.removeFirst() }
        }
        segments = []
        firstOutputWait = nil
        // 用量结算不代表下一请求已发出；等到工具结束或下一条输出才有新证据。
        if runningTools.isEmpty && phase != .finished && phase != .compacting {
            start = date
            let previous = phase
            phase = .betweenRequests
            changedPhase(from: previous, at: date)
        }
    }

    func taskSummary(path: String, title: String?) -> CodexTaskMetric {
        var task = CodexTaskMetric(id: id, path: path, parentID: parent, effort: effort, fastMode: fastMode, isCLI: isCLI,
                                   model: model, provider: provider, phase: phase, outputTokensPerSecond: nil,
                                   speedEstimated: false, lastEventAt: last, warning: nil)
        task.title = (parent == nil ? nil : agentTitle) ?? title
        task.workingDirectory = workingDirectory
        task.turn = turn
        task.turnID = turnID
        task.consecutiveToolFailures = repeatedFailures
        task.firstOutputWaitSeconds = firstOutputWait ?? latestWait
        task.phaseStartedAt = phaseStarted
        return task
    }

    private func startTurn(_ id: String?, at date: Date) {
        if imageContext != nil { imageContext = .history }
        turnID = id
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
        last = date
        waitAtUsage = nil
        segments = []
        phase = .waiting
    }

    private func changedPhase(from previous: CodexMetricPhase, at date: Date) {
        last = date
        if previous.isWaiting, let start = phaseStarted, date.timeIntervalSince(start) > (turn?.longestWait?.duration ?? 0) {
            turn?.longestWait = CodexWait(phase: previous, start: start, end: date, next: phase)
        }
        phaseStarted = date
    }

    private func beginTool(_ id: String?, at date: Date, kind: CodexMetricPhase = .tool, prompt: CodexAttention? = nil) {
        if let start, date > start { segments.append(DateInterval(start: start, end: date)) }
        start = nil
        runningTools[id ?? ""] = kind
        prompts[id ?? ""] = prompt
        phase = runningTools.count == 1 ? kind : .tool
    }

    private func endTool(_ id: String?, at date: Date, failed: Bool?) {
        // 命令完成和函数返回可能是同一个调用；并行时只在最后一个返回后恢复模型计时。
        if let id, !completedTools.insert(id).inserted { return }
        let key = id ?? ""
        runningTools.removeValue(forKey: key)
        prompts.removeValue(forKey: key)
        repeatedFailures = failed == true ? repeatedFailures + 1 : 0
        if let first = runningTools.values.first {
            phase = runningTools.count == 1 ? first : .tool
            return
        }
        phase = .afterTool
        start = date
    }

    private func observeOutput(at date: Date) {
        last = date
        if let started = turn?.startedAt, turn?.firstOutputWaitSeconds == nil {
            turn?.firstOutputWaitSeconds = max(0, date.timeIntervalSince(started))
        }
        guard runningTools.isEmpty else { return }
        phase = .generating
        if firstOutputWait == nil, let start {
            firstOutputWait = segments.reduce(0) { $0 + $1.duration } + max(0, date.timeIntervalSince(start))
        }
    }

    private func applyMessage(_ payload: CodexMetricEvent.Payload, at date: Date) {
        switch payload.type {
        case "task_complete", "turn_aborted":
            phase = .finished
            start = nil
            prompts.removeAll()
            runningTools.removeAll()
        case "item_started", "item_completed":
            guard let item = payload.item else { break }
            if item.type == "ContextCompaction", payload.type == "item_started", phase.isWaiting {
                phase = .compacting
                start = nil
            } else if let kind = item.toolPhase {
                if payload.type == "item_started" {
                    beginTool(item.id, at: date, kind: kind)
                } else {
                    endTool(item.id, at: date, failed: item.exit_code.map { $0 != 0 } ?? item.status.map { $0.lowercased() == "failed" })
                }
            } else if item.type == "Reasoning" || item.type == "AgentMessage" {
                observeOutput(at: date)
            }
        case "agent_message", "agent_reasoning": observeOutput(at: date)
        case "exec_approval_request", "apply_patch_approval_request", "request_permissions":
            beginTool(payload.call_id, at: date, prompt: .approval)
        case "request_user_input":
            if payload.isBlocking != false { beginTool(payload.call_id, at: date, prompt: .userInput) }
            else if prompts[payload.call_id ?? ""] == .userInput { endTool(payload.call_id, at: date, failed: nil) }
        case "exec_command_begin": beginTool(payload.call_id, at: date, kind: .command)
        case "patch_apply_begin": beginTool(payload.call_id, at: date, kind: .fileChange)
        case "exec_command_end", "patch_apply_end":
            let failed = payload.exit_code.map { $0 != 0 } ?? payload.success.map { !$0 } ?? payload.status.map { $0 == "failed" }
            endTool(payload.call_id, at: date, failed: failed)
        default: break
        }
    }

    private func applyResponseItem(_ payload: CodexMetricEvent.Payload, at date: Date) {
        switch payload.type {
        case "function_call", "custom_tool_call", "local_shell_call":
            let prompt: CodexAttention? = payload.name == "request_user_input" ? .userInput : payload.name == "request_permissions" ? .approval : nil
            beginTool(payload.call_id ?? payload.id, at: date, kind: payload.toolPhase, prompt: prompt)
        case "web_search_call":
            if payload.status == "completed" || payload.status == "failed" { endTool(payload.id, at: date, failed: payload.status == "failed") }
            else { beginTool(payload.id, at: date, kind: .webSearch) }
        case "function_call_output", "custom_tool_call_output":
            endTool(payload.call_id, at: date, failed: payload.status.map { $0 == "failed" || $0 == "error" })
        case "reasoning": observeOutput(at: date)
        case "message" where payload.role == "assistant": observeOutput(at: date)
        default: break
        }
    }
}
