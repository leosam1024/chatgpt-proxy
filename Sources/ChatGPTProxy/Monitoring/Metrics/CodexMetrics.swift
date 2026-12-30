import Foundation

// 实时日志由文件读取器按完整 JSONL 行增量交付；这里协调会话、账本和快照。
final class CodexMetricsEngine {
    private static let sessionClockTolerance: TimeInterval = 2
    private static let inlineImage = Data(#""image_url":"data:image/"#.utf8)
    private let decoder = JSONDecoder()
    private let statistics = CodexMetricStatistics()
    private var sessions: [String: CodexMetricSession] = [:]
    private var recentCompleted: [CodexTaskMetric] = []
    private var savedQuotas: [String: [CodexQuotaMetric]] = [:]
    private var observedAt: Date?
    var sessionTitles: [String: String] = [:] {
        didSet {
            // 短任务可能先结束，会话名称才写入索引。
            for i in recentCompleted.indices where recentCompleted[i].title == nil {
                recentCompleted[i].title = sessionTitles[recentCompleted[i].id]
            }
        }
    }

    var prices: CodexPrice {
        get { statistics.prices }
        set { statistics.prices = newValue }
    }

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

    func observeLargeRecord(_ prefix: Data, path: String) {
        guard prefix.range(of: Data(#""type":"response_item""#.utf8)) != nil,
              prefix.range(of: Data(#""type":"input_image""#.utf8)) != nil,
              prefix.range(of: Self.inlineImage) != nil else { return }
        sessions[path]?.imageContext = .current
    }

    func consume(_ line: Data, path: String, since cutoff: Date = .distantPast) {
        guard let event = try? decoder.decode(CodexMetricEvent.self, from: line),
              let date = codexLogTimestamp(event.timestamp) else { return }
        let session: CodexMetricSession
        if let existing = sessions[path] { session = existing }
        else {
            session = CodexMetricSession(id: path)
            sessions[path] = session
            savedQuotas.removeValue(forKey: path)
        }
        let payload = event.payload
        if event.type == "session_meta" {
            session.applyMetadata(payload, path: path, at: date)
            return
        }
        if let created = session.created, date < created.addingTimeInterval(-Self.sessionClockTolerance) { return }
        if let first = session.ordinal, let ordinal = event.ordinal, ordinal < first { return }
        if event.type == "compacted" || (payload.type == "item_completed" && payload.item?.type == "ContextCompaction") {
            session.imageContext = nil
        } else if event.type == "response_item", payload.role == "user" || payload.type == "function_call_output" || payload.type == "custom_tool_call_output",
                  line.range(of: Self.inlineImage) != nil {
            session.imageContext = .current
        }
        observedAt = max(observedAt ?? date, date)
        let wasFinished = session.phase == .finished
        session.apply(event, at: date)
        if !wasFinished { retainCompletion(session, event: event, path: path, at: date) }
        if event.type == "event_msg", payload.type == "item_completed", payload.item?.type == "ContextCompaction",
           let key = session.finishCompaction(payload, at: date) {
            statistics.removeCompactionTiming(for: key)
        }
        if let (usage, key) = session.usage(for: event, at: date), (usage.input_tokens ?? 0) > 0 || (usage.output_tokens ?? 0) > 0 {
            record(usage, key: key, payload: payload, at: date, session: session, since: cutoff)
        }
    }

    private func record(_ usage: CodexMetricEvent.Usage, key: String, payload: CodexMetricEvent.Payload, at date: Date, session: CodexMetricSession, since cutoff: Date) {
        guard statistics.acceptsResponse(key: key, sessionID: session.id, at: date) else { return }
        let model = payload.model ?? session.model
        guard let response = session.prepareResponse(usage: usage, key: key, turnID: payload.turn_id, model: model, at: date) else { return }
        statistics.record(response, usage: usage, model: model, key: key, since: cutoff)
        // 延迟到达的旧轮用量只记账，不能打断新一轮的计时。
        guard session.matchesTurn(payload.turn_id) else { return }
        session.settleUsage(usage, response: response, key: key, at: date)
        if session.phase == .finished, let index = recentCompleted.firstIndex(where: { $0.id == session.id && $0.turnID == session.turnID }) {
            recentCompleted[index].turn = session.turn
        }
    }

    // 只收正常完成的主任务轮次，按完成时间而非文件读取顺序排列。
    private func retainCompletion(_ session: CodexMetricSession, event: CodexMetricEvent, path: String, at date: Date) {
        guard session.phase == .finished, event.payload.type == "task_complete", !session.isSubagent,
              let turn = event.payload.turn_id, !turn.isEmpty, turn == session.turnID,
              let start = session.turn?.startedAt, start <= date else { return }
        let task = session.taskSummary(path: path, title: sessionTitles[session.id])
        recentCompleted.removeAll { $0.turnKey == task.turnKey }
        let position = recentCompleted.firstIndex { ($0.completedAt ?? .distantPast) < date } ?? recentCompleted.count
        recentCompleted.insert(task, at: position)
        if recentCompleted.count > CodexSnapshot.completedLimit { recentCompleted.removeLast() }
    }

    // 单个文件先完成压缩计时修正，再按响应 ID 跨文件去重。
    func collectHistory(path: String, stamp: CodexLogStamp, interval: Range<Date>, calendar: Calendar, prices: CodexPrice,
                        buckets: inout [Date: CodexUsage], seen: inout Set<String>) throws {
        enum Skip: Error { case newerSession }
        let handle = try stamp.openLog(path)
        defer { try? handle.close() }
        let latestCreation = interval.upperBound.addingTimeInterval(Self.sessionClockTolerance)
        do {
            _ = try readCodexLines(handle: handle, from: 0, to: stamp.size) { data, _ in
                try Task.checkCancellation()
                guard let data else { return }
                consume(data, path: path, since: interval.lowerBound)
                if let created = sessions[path]?.created, created >= latestCreation { throw Skip.newerSession }
            }
        } catch Skip.newerSession { return }
        statistics.collectUsage(interval: interval, calendar: calendar, prices: prices, buckets: &buckets, seen: &seen)
    }

    // 今日用量与 60 分钟趋势共用起点，额外保留 30 分钟降速基线。
    static func historyStart(now: Date, startOfDay: Date) -> Date {
        let minute = Int(now.timeIntervalSince1970 / 60)
        return min(startOfDay, Date(timeIntervalSince1970: Double(minute - 89) * 60))
    }

    func snapshot(active: [String: Bool], now: Date) -> CodexSnapshot {
        let startOfDay = Calendar.current.startOfDay(for: now)
        if statistics.todayStart != startOfDay {
            savedQuotas = savedQuotas.filter { ($0.value.first?.observedAt ?? .distantPast) >= startOfDay }
        }
        var result = statistics.snapshot(now: now, startOfDay: startOfDay)
        result.observedAt = observedAt
        result.recentCompleted = recentCompleted
        result.tasks = activeTasks(active, now: now)
        let speeds = result.tasks.compactMap(\.outputTokensPerSecond)
        result.outputTokensPerSecond = speeds.isEmpty ? nil : speeds.reduce(0, +)
        result.speedEstimated = result.tasks.contains { $0.speedEstimated }
        result.quotas = latestQuotas(active: active, providers: Set(result.tasks.compactMap(\.provider)), startOfDay: startOfDay)
        return result
    }

    private func activeTasks(_ active: [String: Bool], now: Date) -> [CodexTaskMetric] {
        var taskIDs = Set<String>()
        var parents: [String: String] = [:]
        var tasks: [CodexTaskMetric] = active.keys.sorted().compactMap { path in
            guard let session = sessions[path], taskIDs.insert(session.id).inserted else { return nil }
            parents[session.id] = session.parent
            session.isCLI = active[path] == true
            var task = session.taskSummary(path: path, title: sessionTitles[session.id])
            statistics.applyMeasurements(to: &task, session: session, now: now)
            return task
        }
        func root(_ task: CodexTaskMetric) -> String {
            var id = task.id
            var seen: Set<String> = []
            while seen.insert(id).inserted, let parent = parents[id] { id = parent }
            return id
        }
        tasks.sort {
            let lhs = root($0), rhs = root($1)
            if lhs != rhs { return lhs < rhs }
            if ($0.parentID == nil) != ($1.parentID == nil) { return $0.parentID == nil }
            return $0.id < $1.id
        }
        return tasks
    }

    private func latestQuotas(active: [String: Bool], providers: Set<String>, startOfDay: Date) -> [CodexQuotaMetric] {
        // 两个窗口来自同一份快照，切换套餐后不能拼入旧会话的另一个窗口。
        var newest: [String: [CodexQuotaMetric]] = [:]
        func consider(_ quotas: [CodexQuotaMetric]) {
            guard let first = quotas.first, active.isEmpty || providers.contains(first.provider) else { return }
            if first.observedAt > (newest[first.provider]?.first?.observedAt ?? .distantPast) {
                newest[first.provider] = quotas
            }
        }
        for (path, session) in sessions where active[path] != nil || (session.quotas.first?.observedAt ?? .distantPast) >= startOfDay { consider(session.quotas) }
        for quotas in savedQuotas.values where (quotas.first?.observedAt ?? .distantPast) >= startOfDay { consider(quotas) }
        return newest.keys.sorted().flatMap { newest[$0] ?? [] }
    }
}
