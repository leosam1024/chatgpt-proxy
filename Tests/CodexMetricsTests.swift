import Foundation

private struct CodexMetricsFailure: Error, CustomStringConvertible {
    var description: String
}

func runCodexMetricsTests() throws {
    let engine = CodexMetricsEngine()
    let epoch = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func send(_ type: String, _ payload: [String: Any], _ seconds: Double, _ path: String = "parent") throws {
        let data = try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": formatter.string(from: epoch.addingTimeInterval(seconds)), "payload": payload])
        engine.consume(data, path: path)
    }
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw CodexMetricsFailure(description: message) }
    }
    try send("session_meta", ["id": "p", "source": "cli", "model_provider": "openai"], 0)
    try send("turn_context", ["model": "example-model"], 0)
    try send("event_msg", ["type": "task_started"], 1)
    try send("event_msg", ["type": "agent_message"], 2)
    try send("token_usage_record", ["response_id": "r1", "usage": ["input_tokens": 100, "output_tokens": 80]], 6)
    var result = engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(7))
    try check(result.today.inputTokens == 100 && result.today.outputTokens == 80, "Modern usage counted once")
    try check(result.tasks.first?.model == "example-model" && result.tasks.first?.isCLI == true, "Session context and source")
    try check(abs((result.outputTokensPerSecond ?? 0) - 32.0 / 3) < 1e-8 && !result.speedEstimated, "Three second throughput distributes measured output over response intervals")
    try send("token_usage_record", ["response_id": "r1", "usage": ["input_tokens": 100, "output_tokens": 80]], 6)
    try send("event_msg", ["type": "token_count", "info": ["total_token_usage": ["input_tokens": 100, "output_tokens": 80]]], 7)
    result = engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(7))
    try check(result.today.outputTokens == 80, "Modern and legacy records cannot double count")
    try send("event_msg", ["type": "agent_message"], 8)
    result = engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(9))
    try check(result.speedEstimated && abs((result.outputTokensPerSecond ?? 0) - 16.0) < 1e-8, "In-flight speed is explicitly estimated")
    try send("event_msg", ["type": "token_count", "rate_limits": [
        "plan_type": "plus", "limit_id": "codex",
        "primary": ["used_percent": 42.0, "window_minutes": 300, "resets_at": epoch.addingTimeInterval(3600).timeIntervalSince1970],
        "secondary": ["used_percent": 17.0, "window_minutes": 10080, "resets_in_seconds": 604790]
    ]], 10)
    result = engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(11))
    try check(result.quotas.first?.provider == "openai" && result.quotas.first?.usedPercent == 42, "Quota retains provider and percentage")
    let plus = result.currentQuotas(provider: nil, now: epoch.addingTimeInterval(11))
    try check(plus.map(\.name) == ["5 小时额度", "7 天额度"] && plus.first?.planName == "Plus", "Plus windows keep their own durations")
    try check(plus.first?.startsAt == epoch.addingTimeInterval(-14400) && plus.last?.startsAt == epoch, "Absolute and relative resets determine independent start times")
    try check(result.currentQuotas(provider: nil, now: epoch.addingTimeInterval(3600)) == [plus[1]], "The five-hour reset does not remove the weekly allowance")
    try send("session_meta", ["id": "child", "parent_thread_id": "p", "model_provider": "custom"], 12, "child")
    try send("token_usage_record", ["response_id": "r1", "usage": ["input_tokens": 100, "output_tokens": 80]], 13, "child")
    result = engine.snapshot(active: ["child": false], now: epoch.addingTimeInterval(14))
    try check(result.tasks.first?.parentID == "p" && result.quotas.isEmpty, "Child identity and provider-scoped quota")
    try check(result.today.outputTokens == 80, "Shared response IDs deduplicate parent-child copies")
    try check(result.today.requestCount == 1 && result.today.averageResponseSeconds == 5 && result.today.cacheHitRatio == nil,
              "Shared responses count once; missing cache telemetry is not a zero hit rate")
    try send("event_msg", ["type": "task_complete"], 15)
    result = engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(16))
    try check(result.tasks.first?.phase == .finished && result.outputTokensPerSecond == nil, "Finished tasks have no live speed")
    try send("event_msg", ["type": "task_started"], 17)
    try send("event_msg", ["type": "item_completed", "item": ["type": "Reasoning"]], 18)
    try check(engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(18)).tasks.first?.phase == .generating, "Reasoning phase")
    try send("response_item", ["type": "function_call"], 19)
    try send("token_usage_record", ["response_id": "tool", "usage": ["output_tokens": 10]], 20)
    try check(engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(20)).tasks.first?.phase == .tool, "Usage cannot end a tool call")
    for second in 21...23 {
        try send("event_msg", ["type": "item_completed", "item": ["type": "CommandExecution", "exit_code": 1]], Double(second))
    }
    try check(engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(24)).tasks.first?.warning != nil, "Repeated failed commands")
    try send("token_usage_record", ["response_id": "burst", "usage": ["output_tokens": 1000]], 23.01)
    result = engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(24))
    try check(result.today.outputTokens == 1090 && result.history.allSatisfy { $0.tokensPerSecond <= 16 }, "Batched events add tokens but no speed spikes")
    try check(result.today.requestCount == 3 && result.today.timedCount == 2 && result.today.averageResponseSeconds == 3.5,
              "Untimed requests count towards volume but do not dilute the mean latency")
    try check(result.currentQuotas(provider: ProviderEndpoint(name: "other", url: "https://example.test"), now: epoch).isEmpty, "Provider changes hide official quota")
    try check(result.currentQuotas(provider: nil, now: epoch.addingTimeInterval(604800)).isEmpty, "Expired quotas disappear")
    try check(result.today.costUSD == nil && result.today.unpricedResponses > 0, "Unknown models are not free")
    try send("token_usage_record", ["model": "gpt-6.3-astra", "response_id": "priced", "usage": ["input_tokens": 1000, "cached_input_tokens": 500, "cache_write_input_tokens": 100, "output_tokens": 40, "reasoning_output_tokens": 10]], 25)
    result = engine.snapshot(active: [:], now: epoch.addingTimeInterval(26))
    try check(abs((result.today.costUSD ?? 0) - 0.006) < 1e-9, "Cache classes and reasoning must not be billed twice")
    try check(result.today.cacheHitRatio == 0.5 && result.today.cacheReportedInput == 1000, "Only input with reported cache data is eligible")
    let feed = #"{"version":21,"schema":1,"updated":"2026-12-22","currency":"USD","unit":"perMillionTokens","models":[{"provider":"openai","id":"example-model","prices":{"input":1,"output":1}}]}"#
    engine.prices = CodexPrice(data: Data(feed.utf8))!
    let repriced = engine.snapshot(active: [:], now: epoch.addingTimeInterval(26))
    try check(repriced.today.unpricedResponses == 1 && abs((repriced.today.costUSD ?? 0) - 0.00119) < 1e-9
              && repriced.today.requestCount == result.today.requestCount, "The price feed can change without new log events")
    try check(CodexPrice.bundled.estimate(model: "gpt-6.3-astra", input: 300000, cached: 0, write: 0, output: 0) == 4.8, "Long context rate per response")
    try send("session_meta", ["id": "upgraded", "model_provider": "openai"], 26, "upgraded")
    try send("event_msg", ["type": "token_count", "rate_limits": [
        "plan_type": "promax", "primary": ["used_percent": 1, "window_minutes": 10080, "resets_in_seconds": 500000]
    ]], 27, "upgraded")
    let updated = engine.snapshot(active: [:], now: epoch.addingTimeInterval(28)).currentQuotas(provider: nil, now: epoch.addingTimeInterval(28))
    try check(updated.count == 1 && updated.first?.planName == "Pro 500", "A new plan replaces the entire snapshot, including old secondary windows")
    engine.retainSessions(paths: ["parent"])
    try check(engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(28)).quotas == updated,
              "Eviction keeps the newest complete quota snapshot for the active provider")
    engine.reset(path: "parent")
    try check(engine.snapshot(active: ["parent": true], now: epoch.addingTimeInterval(16)).tasks.isEmpty, "Reset removes stale lifecycle state")
    engine.consume(Data("invalid".utf8), path: "bad")
    try check(engine.snapshot(active: [:], now: epoch.addingTimeInterval(7200)).history.allSatisfy { $0.sampleCount == 0 }, "History expires into empty continuous minute buckets")
    var timing = CodexMetricsEngine()
    func timed(_ type: String, _ payload: [String: Any], _ seconds: Double, path: String = "timing") throws {
        timing.consume(try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": formatter.string(from: epoch.addingTimeInterval(seconds)), "payload": payload]), path: path)
    }
    try timed("session_meta", ["id": "timing", "model_provider": "p"], 0)
    try timed("turn_context", ["model": "m"], 0)
    for index in 0..<7 {
        let start = Double(index * 20 + 1)
        try timed("event_msg", ["type": "task_started"], start)
        try timed("event_msg", ["type": "agent_message"], start + 2)
        try timed("token_usage_record", ["response_id": "timed-\(index)", "usage": ["output_tokens": (index + 1) * 100]], start + 10)
    }
    let stable = timing.snapshot(active: ["timing": false], now: epoch.addingTimeInterval(132))
    try check(stable.measuredSampleCount == 7 && stable.averageTokensPerSecond == 40, "Ten minute stable speed weights all measured model durations")
    try check(stable.history.count == 60 && stable.history.reduce(0, { $0 + $1.sampleCount }) == 7 && stable.history.reduce(0, { $0 + $1.outputTokens }) == 2800, "Sixty contiguous minute buckets retain sample and token totals")
    try check(stable.providerComparisons.first?.firstOutputSampleCount == 7 && stable.providerComparisons.first?.firstOutputWaitSeconds == 2, "Provider comparison keeps observable first output waits and confidence samples")
    try timed("event_msg", ["type": "agent_message"], 135)
    let live = timing.snapshot(active: ["timing": false], now: epoch.addingTimeInterval(138))
    try check(live.speedEstimated && live.outputTokensPerSecond == 50, "Estimation uses the session's last five measured responses")
    try check(live.tasks.first?.phaseStartedAt == epoch.addingTimeInterval(135), "Phase timestamp only advances on stage transition")
    try timed("event_msg", ["type": "token_count"], 139)
    let paused = timing.snapshot(active: ["timing": false], now: epoch.addingTimeInterval(139))
    try check(!paused.speedEstimated && paused.outputTokensPerSecond == nil && paused.averageTokensPerSecond == 40,
              "Metadata cannot keep an estimate alive after three seconds without output")
    try timed("session_meta", ["id": "other", "model_provider": "p"], 140, path: "other")
    try timed("turn_context", ["model": "m"], 140, path: "other")
    try timed("event_msg", ["type": "task_started"], 141, path: "other")
    try timed("event_msg", ["type": "agent_message"], 142, path: "other")
    let fallback = timing.snapshot(active: ["other": true], now: epoch.addingTimeInterval(145))
    try check(fallback.speedEstimated && fallback.outputTokensPerSecond == 40, "Cold session uses same provider and model measured cohort")
    try timed("session_meta", ["id": "unknown"], 140, path: "unknown")
    try timed("turn_context", ["model": "m"], 140, path: "unknown")
    try timed("event_msg", ["type": "agent_message"], 142, path: "unknown")
    try check(timing.snapshot(active: ["unknown": true], now: epoch.addingTimeInterval(145)).outputTokensPerSecond == nil, "Unknown provider cannot borrow another provider's rate")
    try timed("event_msg", ["type": "task_started"], 150)
    try timed("event_msg", ["type": "agent_message"], 152)
    try timed("response_item", ["type": "function_call"], 160)
    try timed("response_item", ["type": "function_call_output"], 200)
    try timed("token_usage_record", ["response_id": "tool-excluded", "usage": ["output_tokens": 200]], 210)
    let tools = timing.snapshot(active: ["timing": false], now: epoch.addingTimeInterval(211))
    let comparison = tools.providerComparisons.first!
    try check(abs(comparison.averageTokensPerSecond - 3000.0 / 90) < 1e-8, "Tool wall time excluded without losing model time before and after tool")
    try check(tools.today.averageResponseSeconds == 11.25 && comparison.averageResponseSeconds == tools.today.averageResponseSeconds,
              "Both mean durations use the 90 measured seconds across eight requests, excluding 40 seconds in tools")
    try check(tools.tasks.first?.slowdownRatio != nil && tools.tasks.first?.baselineSampleCount == 7, "Slowdown compares latest response only against earlier same-provider model samples")
    let later = timing.snapshot(active: ["timing": false], now: epoch.addingTimeInterval(220))
    try check(later.outputTokensPerSecond == nil && later.averageTokensPerSecond != nil, "Live rate expires while stable average remains without any log writes")
    let lastPoint = later.history.last!
    try check(lastPoint.averageResponseSeconds == 20 && abs((lastPoint.slowdownRatio ?? 0) - 0.25) < 1e-8,
              "Minute timing excludes tool execution; the slowdown baseline excludes the current minute")
    try timed("response_item", ["type": "function_call"], 221)
    try timed("token_usage_record", ["response_id": "tool-start", "usage": ["output_tokens": 4]], 222)
    try timed("response_item", ["type": "function_call_output"], 230)
    try timed("event_msg", ["type": "agent_message"], 232)
    try check(timing.snapshot(active: ["timing": true], now: epoch.addingTimeInterval(233)).tasks.first?.firstOutputWaitSeconds == 2,
              "A response following a tool call starts waiting when the tool returns, not when the first output arrives")

    timing = CodexMetricsEngine()
    let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: epoch))!
    let boundary = midnight.timeIntervalSince(epoch)
    let first = ["input_tokens": 100, "cached_input_tokens": 0, "output_tokens": 20]
    let next = ["input_tokens": 400, "cached_input_tokens": 240, "output_tokens": 80]
    try timed("event_msg", ["type": "task_started"], boundary - 14, path: "legacy")
    try timed("event_msg", ["type": "token_count", "info": ["last_token_usage": first, "total_token_usage": first]], boundary - 10, path: "legacy")
    try timed("event_msg", ["type": "token_count", "info": ["total_token_usage": first]], boundary - 8, path: "legacy")
    try timed("token_usage_record", ["response_id": "empty", "usage": ["input_tokens": 0, "output_tokens": 0]], boundary - 7)
    try timed("event_msg", ["type": "token_count", "info": ["total_token_usage": next]], boundary - 3, path: "legacy")
    let before = timing.snapshot(active: [:], now: midnight.addingTimeInterval(-4))
    try check(before.today.requestCount == 1 && before.today.cacheHitRatio == 0, "Explicit cache misses and no-op usage events")
    let after = timing.snapshot(active: [:], now: midnight.addingTimeInterval(-1))
    try check(after.today.requestCount == 2 && after.today.cacheHitRatio == 0.6 && after.today.responseSeconds == 11,
              "Legacy deltas are weighted by input and repeated counters must not restart the timer")
    let tomorrow = timing.snapshot(active: [:], now: midnight)
    try check(tomorrow.today.requestCount == 0 && tomorrow.today.averageResponseSeconds == nil && tomorrow.today.cacheHitRatio == nil
              && tomorrow.providerComparisons.isEmpty && tomorrow.history.dropLast().last?.sampleCount == 2,
              "The daily summary resets at local midnight while the speed chart retains the previous minute")

    timing = CodexMetricsEngine()
    func current(_ second: Double) -> CodexSnapshot {
        timing.snapshot(active: ["timing": true], now: epoch.addingTimeInterval(second))
    }
    func replayTurn() throws {
        try timed("session_meta", ["id": "session", "model_provider": "openai"], 0)
        try timed("turn_context", ["model": "example-model"], 0)
        try timed("event_msg", ["type": "task_started", "turn_id": "a"], 0)
        try timed("event_msg", ["type": "agent_message"], 2)
        try timed("response_item", ["type": "function_call", "call_id": "a"], 4)
        try timed("response_item", ["type": "function_call", "call_id": "b"], 5)
        try timed("token_usage_record", ["response_id": "first", "usage": ["output_tokens": 80]], 6)
        try timed("event_msg", ["type": "exec_approval_request", "call_id": "a"], 7)
        try timed("response_item", ["type": "function_call_output", "call_id": "b"], 8)
    }
    try replayTurn()
    let blocked = current(9).tasks.first!
    try check(blocked.turnID == "a" && blocked.attention == .approval && blocked.phase == .tool && blocked.turn?.toolSeconds == 3 && blocked.turn?.otherSeconds == 2,
              "Parallel tools share wall time, and an unrelated result cannot resolve an approval")
    try timed("event_msg", ["type": "exec_command_begin", "call_id": "a"], 10)
    try check(current(10).tasks.first?.attention == nil, "Starting the approved command resolves its prompt")
    try timed("event_msg", ["type": "item_completed", "item": ["type": "CommandExecution", "id": "a", "exit_code": 1]], 11)
    try timed("response_item", ["type": "function_call_output", "call_id": "a", "status": "failed"], 11.5)
    try timed("event_msg", ["type": "agent_message"], 12)
    try timed("token_usage_record", ["response_id": "second", "usage": ["output_tokens": 40]], 13)
    try timed("event_msg", ["type": "task_complete", "turn_id": "a"], 16)
    let closed = current(20)
    let turn = closed.tasks.first!.turn!
    try check(turn.initialWaitSeconds == 2 && turn.afterToolSeconds == 1 && turn.promptSeconds == 3 && turn.intervalSeconds == 3,
              "Initial wait, continuation, approval and unconfirmed request intervals are disjoint")
    try check(turn.estimated && turn.elapsedSeconds == 16 && turn.waitingSeconds == 3 && turn.generatingSeconds == 3
              && turn.toolSeconds == 4 && turn.otherSeconds == 6 && turn.requestCount == 2 && turn.firstOutputWaitSeconds == 2,
              "Turn breakdown freezes on completion, preserving human wait and the gap after the final response as other")
    try check(closed.today.responseSeconds == 6 && closed.tasks.first?.consecutiveToolFailures == 1 && closed.tasks.first?.firstOutputWaitSeconds == 1,
              "Mirrored result events count once and do not move the next request boundary")
    try timed("event_msg", ["type": "task_started", "turn_id": "b"], 21)
    try timed("event_msg", ["type": "task_complete", "turn_id": "a"], 22)
    let nextTurn = current(23).tasks.first!
    try check(nextTurn.phase == .waiting && nextTurn.firstOutputWaitSeconds == nil && nextTurn.turn?.requestCount == 0
              && nextTurn.consecutiveToolFailures == 0 && nextTurn.attention == nil, "New turns cannot inherit a previous result, warning, or late completion")
    try timed("event_msg", ["type": "request_user_input", "isBlocking": false, "call_id": "async"], 24)
    try check(current(25).tasks.first?.attention == nil, "A nonblocking question does not require intervention")
    try timed("response_item", ["type": "function_call", "name": "request_user_input", "call_id": "q"], 26)
    try check(current(27).tasks.first?.attention == .userInput, "Explicit user input is distinct from approval")
    try timed("response_item", ["type": "function_call_output", "call_id": "q"], 28)
    try check(current(29).tasks.first?.attention == nil, "An answer clears the corresponding prompt")
    try timed("event_msg", ["type": "request_permissions", "call_id": "permission"], 30)
    try timed("event_msg", ["type": "turn_aborted", "turn_id": "b"], 31)
    try check(current(32).tasks.first?.attention == nil, "Aborted turns clear outstanding approval requests")

    timing.retainSessions(paths: [])
    let evicted = current(33)
    try check(evicted.tasks.isEmpty && evicted.today.requestCount == 2 && evicted.measuredSampleCount == 2,
              "Dropping a cursor must not drop its accumulated usage or recent measurements")
    try check(evicted.recentCompleted.map(\.turnID) == ["a"] && evicted.recentCompleted.first?.turn == turn
              && turn.outputTokens == 120 && evicted.outputTokensPerSecond == nil,
              "Only confirmed completions survive eviction; later turns, aborts and stale completions leave their timing frozen")
    try replayTurn()
    try timed("response_item", ["type": "function_call_output", "call_id": "a"], 11)
    try timed("event_msg", ["type": "agent_message"], 12)
    try timed("token_usage_record", ["response_id": "second", "usage": ["output_tokens": 40]], 13)
    try timed("token_usage_record", ["response_id": "third", "usage": ["output_tokens": 20]], 15)
    let replayed = current(34)
    try check(replayed.tasks.first?.turn?.requestCount == 3 && replayed.today.requestCount == 3 && replayed.today.responseSeconds == 8
              && replayed.measuredSampleCount == 3 && replayed.history.last?.sampleCount == 3, "Replaying a cursor restores timing but only bills new responses")
    let late = current(4000)
    try check(late.history.allSatisfy { $0.sampleCount == 0 } && late.today.requestCount == 3 && late.providerComparisons.first?.sampleCount == 3,
              "Expired detail does not remove daily model totals")
    try timed("session_meta", ["id": "new", "model_provider": "openai"], 4001, path: "new")
    try timed("turn_context", ["model": "example-model"], 4001, path: "new")
    try timed("event_msg", ["type": "task_started"], 4001, path: "new")
    try timed("event_msg", ["type": "agent_message"], 4002, path: "new")
    try check(timing.snapshot(active: ["new": false], now: epoch.addingTimeInterval(4004)).outputTokensPerSecond == 17.5,
              "A cold session can still estimate using its daily cohort after recent detail expires")
    try timed("token_usage_record", ["response_id": "fourth", "usage": ["output_tokens": 10]], 4005, path: "new")
    timing.prices = CodexPrice(data: Data(feed.utf8))!
    let repricedLate = current(4006)
    try check(repricedLate.today.requestCount == 4 && abs((repricedLate.today.costUSD ?? 0) - 0.00015) < 1e-9,
              "A price update revalues earlier bills and charges pending usage exactly once")
    try timed("event_msg", ["type": "task_started", "turn_id": "fresh"], 4007)
    try timed("token_usage_record", ["turn_id": "stale", "response_id": "delayed", "usage": ["output_tokens": 5]], 4008)
    try timed("token_usage_record", ["turn_id": "fresh", "response_id": "current", "usage": ["output_tokens": 5]], 4010)
    let delayed = current(4011)
    try check(delayed.tasks.first?.turn?.requestCount == 1 && delayed.today.requestCount == 6
              && delayed.today.responseSeconds == repricedLate.today.responseSeconds + 3,
              "A late usage record from an earlier turn is billed without borrowing the current turn's timer")

    // Compaction usage can be flushed separately from its completion marker.
    for split in [false, true] {
        timing = CodexMetricsEngine()
        try timed("session_meta", ["id": "session", "model_provider": "p"], 0)
        try timed("turn_context", ["model": "example-model"], 0)
        try timed("event_msg", ["type": "task_started", "turn_id": "current"], 0)
        try timed("event_msg", ["type": "agent_message"], 2)
        try timed("response_item", ["type": "function_call", "call_id": "tool"], 4)
        try timed("token_usage_record", ["response_id": "first", "usage": ["output_tokens": 40]], 4)
        try timed("response_item", ["type": "function_call_output", "call_id": "tool"], 5)
        try timed("token_usage_record", ["response_id": "summary", "usage": ["input_tokens": 120, "output_tokens": 360]], 10)
        if split { _ = current(10) }
        let start = Int64(epoch.timeIntervalSince1970) * 1000
        let finished: [String: Any] = ["type": "item_completed", "turn_id": "current", "item": ["type": "ContextCompaction"],
                                       "started_at_ms": start + 6000, "completed_at_ms": start + 10500]
        try timed("event_msg", finished, 10.5)
        let compacted = current(11)
        let turn = compacted.tasks[0].turn!
        try check(turn.afterToolSeconds == 1 && turn.compactionSeconds == 4.5 && turn.intervalSeconds == 0.5
                  && turn.longestWait?.duration == 2 && turn.elapsedSeconds == turn.waitingSeconds + turn.generatingSeconds + turn.toolSeconds + turn.otherSeconds,
                  "Only the attested interval is compaction, not the longest wait or part of the next request")
        try check(compacted.today.timedCount == 1 && compacted.today.averageResponseSeconds == 4 && compacted.averageTokensPerSecond == 10
                  && compacted.history.last?.sampleCount == 1 && compacted.providerComparisons.first?.peakTokensPerSecond == 10,
                  "Compaction cannot change latency, recent speed, minute samples or provider peaks")
        try timed("event_msg", ["type": "agent_message"], 11)
        try timed("token_usage_record", ["response_id": "next", "usage": ["output_tokens": 30]], 13)
        let resumed = current(14)
        try check(resumed.today.inputTokens == 120 && resumed.today.outputTokens == 430 && resumed.today.requestCount == 3
                  && resumed.tasks.first?.turn?.requestCount == 3 && resumed.today.responseSeconds == 6.5
                  && resumed.tasks.first?.firstOutputWaitSeconds == 0.5 && resumed.measuredSampleCount == 2,
                  "Keep all usage and resume timing from the end of compaction")
    }

    timing = CodexMetricsEngine()
    try timed("session_meta", ["id": "rates", "model_provider": "p"], 0)
    try timed("turn_context", ["model": "m"], 0)
    for (begin, duration, output) in [(0, 5, 50), (10, 5, 50), (20, 5, 50), (60, 1, 20), (65, 9, 20)] {
        try timed("event_msg", ["type": "task_started"], Double(begin))
        try timed("token_usage_record", ["response_id": "r-\(begin)", "usage": ["output_tokens": output]], Double(begin + duration))
    }
    let point = current(75).history.last!
    try check(point.tokensPerSecond == 4 && point.slowdownRatio == 0.4,
              "The slowdown color uses the same duration weighting as the minute bar")

    timing = CodexMetricsEngine()
    try timed("token_usage_record", ["response_id": "bad", "usage": ["input_tokens": Int.max, "output_tokens": 1]], 1)
    try timed("token_usage_record", ["response_id": "good", "usage": ["input_tokens": 20, "output_tokens": 5]], 2)
    for (index, total) in [5_000_000_000, Int.min, 5_000_000_030].enumerated() {
        try timed("event_msg", ["type": "token_count", "info": ["total_token_usage": ["input_tokens": total]]],
                  Double(index + 3), path: "legacy")
    }
    let recovered = current(6)
    try check(recovered.today.inputTokens == 50 && recovered.today.outputTokens == 5 && recovered.today.requestCount == 2,
              "A corrupt counter cannot overflow totals or replace the last valid 64-bit legacy baseline")

    let reset = Date(timeIntervalSince1970: 1798945292)
    let observed = reset.addingTimeInterval(-600000)
    let week: [String: Any] = ["usedPercent": 0.0, "windowDurationMins": 10080.0, "resetsAt": reset.timeIntervalSince1970]
    let pro: [String: Any] = ["planType": "pro", "primary": week]
    let account = CodexLoginQuota.decodeWindows(["rateLimitsByLimitId": ["codex": pro, "other": ["primary": week]]], now: observed)
    try check(account.count == 1 && account.first?.planName == "Pro 200", "Keep the single weekly Codex bucket even at zero usage")
    try check(account.first?.periodText(timeZone: TimeZone(secondsFromGMT: 28800)!) == "2026/12/27 11:01 → 2027/01/03 11:01", "A cross-year interval shows both local years and two-digit minutes")
    let short: [String: Any] = ["usedPercent": 4.0, "windowDurationMins": 300.0, "resetsAt": observed.addingTimeInterval(1200).timeIntervalSince1970]
    let reversed: [String: Any] = ["primary": week, "secondary": short, "planType": "prolite"]
    let both = CodexLoginQuota.decodeWindows(["rateLimits": reversed], now: observed)
    try check(both.map(\.minutes) == [300, 10080] && both.first?.planName == "Pro 100", "Window order and count follow the data, not the plan")
    var reading = LoginQuotaReading()
    _ = reading.record(both, at: observed)
    let beforeReset = observed.addingTimeInterval(1190)
    let due = reading.record(nil, at: beforeReset)
    try check(reading.failed && reading.windows == both && due == observed.addingTimeInterval(1200),
              "A failed refresh keeps the previous values and wakes at the first reset")
    let retry = reading.record(nil, at: due)
    try check(reading.windows.activeWindows(at: due).map(\.minutes) == [10080] && retry == due.addingTimeInterval(60),
              "Never show expired quota as renewed, or retry every second after a reset")
    try check(CodexSnapshot().quotaSummary(provider: nil, login: reading, now: due)?.contains("上次") == true,
              "Stale readings are visibly distinct in the menu")
    let delayedReset = CodexLoginQuota.decodeWindows(["rateLimits": reversed], now: retry)
    _ = reading.record(delayedReset, at: retry)
    try check(reading.windows.count == 2 && reading.windows.activeWindows(at: retry).map(\.minutes) == [10080],
              "Expired reset metadata stays available for a pending label, never as a new percentage")
    _ = reading.record([], at: retry)
    try check(!reading.failed && reading.windows.isEmpty, "A successful empty reading does not retain stale data")
    let partial = CodexLoginQuota.decodeWindows(["rateLimits": ["primary": ["usedPercent": 3.0, "resetsAt": reset.timeIntervalSince1970]]], now: observed)
    try check(partial.count == 1 && partial[0].planName == nil && partial[0].startsAt == nil, "No invented start or plan without evidence")
    let invalidReset = ["usedPercent": 99.0, "resetsAt": 1e60]
    let mixed = CodexLoginQuota.decodeWindows(["rateLimits": ["primary": invalidReset, "secondary": week]], now: observed)
    try check(mixed.map(\.minutes) == [10080], "Discard an unrepresentable reset without hiding the valid window")
    try checkTaskDescriptionsAndQuietTime()
    try checkCodexRequestTrace()
    try checkLoginQuotaProcess()
    print("Codex metrics tests passed")
}

private func checkLoginQuotaProcess() throws {
    let cli = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cli) }
    func install(_ body: String) throws {
        try ("#!/bin/sh\nset -eu\nread -r request\n" + body + "\n").write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    }

    try install(#"""
    exec 0<&-
    echo '{"id":1,"result":{}}'
    """#)
    do {
        _ = try CodexLoginQuota.query(executable: cli)
        throw CodexMetricsFailure(description: "A closed CLI input must fail the query, not terminate the app")
    } catch is CocoaError {}

    try install("exec /bin/sleep 2")
    do {
        _ = try CodexLoginQuota.query(executable: cli, deadline: .now() + 0.15)
        throw CodexMetricsFailure(description: "A stalled CLI must time out")
    } catch let error as URLError where error.code == .timedOut {}

    try install(#"""
    echo '{"id":1,"result":{}}'
    read -r initialized
    read -r limits
    echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":42}}}}'
    """#)
    let windows = try CodexLoginQuota.query(executable: cli)
    guard windows.map(\.usedPercent) == [42] else { throw CodexMetricsFailure(description: "Quota query did not recover") }
}

private func checkTaskDescriptionsAndQuietTime() throws {
    let engine = CodexMetricsEngine()
    let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    let formatter = ISO8601DateFormatter()
    func send(_ type: String, _ payload: [String: Any], _ seconds: Double, path: String = "root") throws {
        let data = try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": formatter.string(from: epoch.addingTimeInterval(seconds)), "payload": payload])
        engine.consume(data, path: path)
    }
    func task(_ seconds: Double, path: String = "root") -> CodexTaskMetric {
        engine.snapshot(active: [path: true], now: epoch.addingTimeInterval(seconds)).tasks[0]
    }
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw CodexMetricsFailure(description: message) }
    }
    try send("session_meta", ["id": "root-12345678", "cwd": "/synthetic/project", "agent_nickname": 42,
                              "model_provider": "openai", "effort": ["unexpected": true]], 0)
    try send("turn_context", ["model": "synthetic-model", "cwd": 42, "effort": 99], 0)
    try check(task(200).displayTitle == "project · 12345678" && task(200).model == "synthetic-model",
              "Malformed optional metadata does not discard identity, directory, or model")
    try check(task(200).quietDuration == nil,
              "Without a known running turn, an old metadata timestamp is not inactivity evidence")
    try send("event_msg", ["type": "task_started", "turn_id": "turn"], 1)
    try send("event_msg", ["type": "thread_settings_applied", "thread_id": "root-12345678", "thread_settings": ["service_tier": "priority"]], 2)
    try send("event_msg", ["type": "thread_settings_applied", "thread_id": "other", "thread_settings": ["service_tier": "default"]], 3)
    try check(task(3).fastMode, "Fast belongs to the matching thread only")
    try send("event_msg", ["type": "thread_settings_applied", "thread_id": "root-12345678", "thread_settings": ["service_tier": "default"]], 4)
    try check(!task(4).fastMode, "Switching back to standard clears the bolt")
    try send("event_msg", ["type": "agent_message", "turn_id": "previous"], 150)
    try check(task(180).quietDuration == nil
              && task(181).quietDuration == 180 && task(181).currentWait?.phase == .waiting,
              "Late events from other turns cannot hide an initial wait of 180 seconds")
    try send("event_msg", ["type": "agent_reasoning"], 190)
    try send("event_msg", ["type": "token_count"], 340)
    try check(task(200).quietDuration == nil
              && task(370).quietDuration == 180,
              "Fresh progress clears inactivity even when the total turn is already long")
    try send("response_item", ["type": "function_call", "call_id": "command"], 380)
    try check(task(700).quietDuration == nil, "Long tools are not quiet model requests")
    try send("response_item", ["type": "function_call_output", "call_id": "command"], 710)
    try check(task(890).quietDuration == 180 && task(890).currentWait?.phase == .afterTool,
              "Tool completion starts a new waiting interval")
    try send("event_msg", ["type": "exec_approval_request", "call_id": "approval"], 900)
    try check(task(1200).quietDuration == nil, "Approval waits are not model inactivity")
    try send("event_msg", ["type": "task_started", "turn_id": "next"], 1210)
    try check(task(1210).turn?.longestWait == nil, "A new turn clears prior wait evidence")
    try send("event_msg", ["type": "request_user_input", "call_id": "input"], 1211)
    try check(task(1500).quietDuration == nil, "User input waits are not model inactivity")
    try send("event_msg", ["type": "turn_aborted", "turn_id": "next"], 1510)
    try check(task(1800).quietDuration == nil, "Finished turns have no inactivity hint")
    try send("event_msg", ["type": "task_started"], 1810)
    for second in 1811...1813 {
        try send("event_msg", ["type": "exec_command_end", "call_id": "failure-\(second)", "exit_code": 1], Double(second))
    }
    try check(task(2200).quietDuration == nil, "Tool failure warnings take precedence over inactivity")
    try send("event_msg", ["type": "task_started", "turn_id": "parallel"], 2210)
    try send("response_item", ["type": "function_call", "call_id": "child", "name": "wait_agent"], 2211)
    try send("response_item", ["type": "function_call", "call_id": "command", "name": "exec_command"], 2212)
    try send("response_item", ["type": "function_call_output", "call_id": "command"], 2214)
    let child = task(2450)
    try check(child.phase == .agentWait && child.quietDuration == nil && child.turn?.agentWaitSeconds == 237 && child.turn?.executionSeconds == 2,
              "Child wait resumes after a parallel command and isn't an unresponsive model")
    try send("response_item", ["type": "function_call_output", "call_id": "child"], 2451)
    try send("event_msg", ["type": "item_completed", "item": ["type": "Reasoning"]], 2923)
    let resumed = task(2924)
    try check(resumed.currentWait == nil && resumed.turn?.longestWait == CodexWait(phase: .afterTool,
              start: epoch.addingTimeInterval(2451), end: epoch.addingTimeInterval(2923), next: .generating),
              "Retain the exact longest resolved wait including what came next")
    try send("token_usage_record", ["response_id": "closed", "usage": ["output_tokens": 20]], 2925)
    try check(task(2931).phase == .betweenRequests && task(2931).turn?.intervalSeconds == 6,
              "Usage accounting alone doesn't prove that a new request was sent")
    try send("session_meta", ["id": "child-abcdefgh", "cwd": "/synthetic/project", "source": ["subagent": ["thread_spawn": [
        "parent_thread_id": "root-12345678", "agent_nickname": "  Focused   reviewer ", "agent_role": 42
    ]]]], 0, path: "child")
    try check(task(1, path: "child").displayTitle == "Focused reviewer" && task(1, path: "child").parentID == "root-12345678",
              "Subagents use their nickname even when another optional spawn field is malformed")
    try send("session_meta", ["id": "role-abcdefgh", "parent_thread_id": "root-12345678", "agent_role": "Code reviewer"], 0, path: "role")
    try check(task(1, path: "role").displayTitle == "Code reviewer", "A subagent role can describe an unnamed agent")
    try send("session_meta", ["id": "bare-abcdefgh"], 0, path: "bare")
    try check(task(1, path: "bare").displayTitle == "Codex 任务 · abcdefgh", "Missing names and directories still produce a distinct nonempty label")
}
