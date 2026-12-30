import Foundation

// 账本跨游标保留；日汇总和分钟桶增量更新，跨天或压缩修正时才从内存重建。
final class CodexMetricStatistics {
    private typealias Response = CodexMetricResponse
    private typealias ModelGroup = CodexMetricModelGroup

    // 同一条用量可用于计价但不参与速度统计。分段明细仅留在短期窗口内。
    private struct Bill {
        var response: Response
        let model: String?
        let input: Int
        let cached: Int?
        let write: Int

        func cost(at prices: CodexPrice) -> Double? {
            prices.estimate(model: model, input: input, cached: cached ?? 0, write: write, output: response.output)
        }

        func usage(at prices: CodexPrice) -> CodexUsage {
            let estimate = cost(at: prices)
            return CodexUsage(costUSD: estimate, unpricedResponses: estimate == nil ? 1 : 0, inputTokens: input,
                              outputTokens: response.output, requestCount: 1, timedCount: response.duration == nil ? 0 : 1,
                              responseSeconds: response.duration ?? 0, cachedTokens: cached ?? 0, cacheReportedInput: cached == nil ? 0 : input)
        }
    }

    private struct Timings {
        var count = 0
        var seconds = 0.0
        var output = 0
        var peak = 0.0
        var waits = 0
        var waitSeconds = 0.0
        var rate: Double? { seconds > 0 ? Double(output) / seconds : nil }

        mutating func record(_ response: Response, duration: Double) {
            count += 1
            seconds += duration
            output += response.output
            let speed = Double(response.output) / duration
            peak = max(peak, speed)
            if let wait = response.firstOutputWait {
                waits += 1
                waitSeconds += wait
            }
        }
    }

    private var bills: [String: Bill] = [:]
    private var pending: Set<String> = []
    private var recent: [Response] = []
    private var byMinute: [Int: [ModelGroup?: Timings]] = [:]
    private var groups: [ModelGroup: Timings] = [:]
    private var bySession: [String: [ModelGroup: Timings]] = [:]
    private var nextUpdate = Date.distantPast
    private var daily = CodexSnapshot()
    var prices = CodexPrice.bundled {
        didSet {
            daily.today.costUSD = nil
            daily.today.unpricedResponses = 0
            daily.priceDate = prices.updated
            for (key, bill) in bills where bill.response.date >= (daily.todayStart ?? .distantFuture) && !pending.contains(key) {
                if let cost = bill.cost(at: prices) { daily.today.costUSD = (daily.today.costUSD ?? 0) + cost }
                else { daily.today.unpricedResponses += 1 }
            }
        }
    }

    var todayStart: Date? { daily.todayStart }

    // 重读同一文件仍需恢复轮次计时，但父会话中复制的响应不能占用子任务的计时。
    func acceptsResponse(key: String, sessionID: String, at date: Date) -> Bool {
        bills[key].map { $0.response.sessionID == sessionID && $0.response.date == date } ?? true
    }

    func record(_ response: CodexMetricResponse, usage: CodexMetricEvent.Usage, model: String?, key: String, since cutoff: Date) {
        // 旧记录只衔接会话计时，不进入当前账本和趋势图。
        guard response.date >= cutoff, bills[key] == nil else { return }
        let input = usage.input_tokens ?? 0
        bills[key] = Bill(response: response, model: model, input: input, cached: usage.cached_input_tokens.map { min(input, $0) },
                          write: usage.cache_write_input_tokens ?? 0)
        pending.insert(key)
        nextUpdate = .distantPast
    }

    func removeCompactionTiming(for key: String) {
        guard let response = bills[key]?.response, response.duration != nil else { return }
        bills[key]?.response.duration = nil
        if !pending.contains(key) {
            // 完成标记晚于汇总到达时，只从内存重算，不重读日志。
            recent.removeAll { $0.sessionID == response.sessionID && $0.date == response.date }
            daily.todayStart = nil
        }
    }

    func collectUsage(interval: Range<Date>, calendar: Calendar, prices: CodexPrice, buckets: inout [Date: CodexUsage], seen: inout Set<String>) {
        for (key, bill) in bills where interval.contains(bill.response.date) && seen.insert(key).inserted {
            let day = calendar.startOfDay(for: bill.response.date)
            buckets[day]?.add(bill.usage(at: prices))
        }
    }

    func snapshot(now: Date, startOfDay: Date) -> CodexSnapshot {
        summarize(now: now, startOfDay: startOfDay)
        var result = daily
        let cutoff = now.addingTimeInterval(-600)
        var measured = Timings()
        for sample in recent where sample.date >= cutoff && sample.date <= now {
            if let duration = sample.duration { measured.record(sample, duration: duration) }
        }
        result.averageTokensPerSecond = measured.rate
        result.measuredSampleCount = measured.count
        result.peakTokensPerSecond = measured.count > 0 ? measured.peak : nil
        return result
    }

    private func recordToday(_ bill: Bill) {
        daily.today.add(bill.usage(at: prices))
        let response = bill.response
        guard let duration = response.duration else { return }
        if let group = response.group {
            groups[group, default: Timings()].record(response, duration: duration)
            bySession[response.sessionID, default: [:]][group, default: Timings()].record(response, duration: duration)
        }
    }

    private func summarize(now: Date, startOfDay: Date) {
        guard now >= nextUpdate || daily.todayStart != startOfDay else { return }
        let minute = Int(now.timeIntervalSince1970 / 60)
        nextUpdate = Date(timeIntervalSince1970: Double(minute + 1) * 60)
        let cutoff = CodexMetricsEngine.historyStart(now: now, startOfDay: startOfDay)
        if daily.todayStart != startOfDay {
            daily = CodexSnapshot(priceDate: prices.updated, todayStart: startOfDay)
            groups.removeAll()
            bySession.removeAll()
            bills = bills.filter { $0.value.response.date >= cutoff }
            byMinute.removeAll()
            pending = Set(bills.keys)
        }
        byMinute = byMinute.filter { $0.key >= minute - 89 }
        let halfHourAgo = now.addingTimeInterval(-1800)
        recent.removeAll { $0.date < halfHourAgo }
        var future = Set<String>()
        for key in pending {
            guard let bill = bills[key] else { continue }
            let response = bill.response
            if response.date < cutoff { bills.removeValue(forKey: key); continue }
            if response.date > now {
                nextUpdate = min(nextUpdate, response.date)
                future.insert(key)
                continue
            }
            if response.date >= startOfDay { recordToday(bill) }
            bills[key]?.response.segments = []
            guard let duration = response.duration else { continue }
            if response.date >= halfHourAgo && !response.segments.isEmpty { recent.append(response) }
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

    private func otherSessionRate(_ session: CodexMetricSession) -> Double? {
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
            var seconds = 0.0, observedOutput = 0, expectedOutput = 0.0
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
                    observedOutput += samples.output
                    expectedOutput += samples.seconds * Double(output) / duration
                }
            }
            point.tokensPerSecond = Double(point.outputTokens) / seconds
            point.averageResponseSeconds = seconds / Double(point.sampleCount)
            if expectedOutput > 0 { point.slowdownRatio = Double(observedOutput) / expectedOutput }
            return point
        }
    }

    func applyMeasurements(to task: inout CodexTaskMetric, session s: CodexMetricSession, now: Date) {
        guard s.phase != .finished else { return }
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
        let estimating = s.phase == .generating && s.start != nil && s.last.map { (0...3).contains(now.timeIntervalSince($0)) } == true
        if let group {
            if estimating {
                for sample in s.recent.suffix(5) where sample.group == group && sample.date >= stableStart && sample.date <= now {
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
        task.outputTokensPerSecond = live > 0 ? live : nil
        task.speedEstimated = estimated
        task.warning = s.repeatedFailures >= 3 ? "工具连续失败 \(s.repeatedFailures) 次" : nil
        task.imageContext = s.imageContext
        task.averageTokensPerSecond = stable.rate
        task.averageSampleCount = stable.count
        task.attention = s.attention
        task.turn?.advance(to: now, phase: s.timingPhase)
        task.baselineSampleCount = baseline.count
        if let latest, let duration = latest.duration, let rate = baseline.rate, rate > 0, baseline.count >= 3 {
            task.slowdownRatio = Double(latest.output) / duration / rate
        }
    }
}
