import Foundation

private struct ConnectivityCacheTestFailure: Error, CustomStringConvertible {
    let description: String
}

func runConnectivityCacheTests() throws {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ description: String) throws {
        guard condition() else { throw ConnectivityCacheTestFailure(description: description) }
        checks += 1
    }

    let checkedAt = Date(timeIntervalSince1970: 1_000_000)
    let reachable = HTTPProbeResult(isReachable: true, latencyMilliseconds: 123, statusCode: 200, failure: nil)
    let failed = HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "连接超时")
    var history = ServiceHistory()
    history.record(reachable, at: checkedAt)
    history.record(failed, at: checkedAt.addingTimeInterval(1))
    let hour = history.summary(at: checkedAt.addingTimeInterval(2))
    try check(hour?.percent == 50 && hour?.mean == 123 && hour?.failures == 1, "Average only successful attempts and track the failure streak")
    try check(history.summary(at: checkedAt.addingTimeInterval(3601)) == nil, "Expire old samples even without new probes")
    let bands = [1500, 1501, 2500, 2501].map { ServiceHistory.LatencyBand(milliseconds: $0) }
    try check(bands == [.normal, .slow, .slow, .verySlow], "Latency changes color only above 1500 and 2500 ms")
    var log = ServiceProbeLog()
    let slower = HTTPProbeResult(isReachable: true, latencyMilliseconds: 456, statusCode: 200, failure: nil)
    try check(log.entry(for: .website, result: reachable, automatic: true) != nil, "Record the first automatic result")
    try check(log.entry(for: .website, result: slower, automatic: true) == nil, "Skip latency-only changes")
    try check(log.entry(for: .website, result: failed, automatic: true) != nil, "Record a failure")
    try check(log.entry(for: .website, result: failed, automatic: true) == nil, "Skip repeated failures")
    try check(log.entry(for: .website, result: reachable, automatic: true) != nil, "Record recovery")
    try check(log.entry(for: .website, result: slower, automatic: false)?.contains("456 ms") == true, "Manual checks retain latency")

    var changes = NetworkPathChangeDetector()
    try check(!changes.changed(to: "wifi/ipv4"), "The initial path establishes a baseline without requesting recovery")
    try check(!changes.changed(to: "wifi/ipv4"), "An unchanged path does not trigger a refresh")
    try check(changes.changed(to: "vpn/ipv4"), "A route change triggers recovery")
    try check(changes.changed(to: "wifi/ipv4"), "Returning to a previous path is also a new change")

    var cache = ConnectivityCache()

    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt) == nil, "An empty cache has no result")
    try check(cache.checkedAt(host: "127.0.0.1", port: 7890) == nil, "An empty cache has no check timestamp")
    cache.record(reachable, host: "127.0.0.1", port: 7890, checkedAt: checkedAt)
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt)?.isReachable == true, "A just-recorded result is reusable")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt)?.latencyMilliseconds == 123, "Cached response latency is preserved")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt)?.statusCode == 200, "Cached HTTP status is preserved")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt.addingTimeInterval(299.999)) != nil, "A result remains fresh immediately before five minutes")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt.addingTimeInterval(300)) == nil, "A result expires at exactly five minutes")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt.addingTimeInterval(301)) == nil, "An older result is not reusable")
    try check(cache.checkedAt(host: "127.0.0.1", port: 7890) == checkedAt, "Stale result timestamp remains available for display")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt.addingTimeInterval(-0.001)) == nil, "Future-dated results fail closed after a backwards clock adjustment")
    try check(cache.result(host: "127.0.0.1", port: 7897, now: checkedAt) == nil, "Changing the proxy port cannot reuse a result")
    try check(cache.result(host: "127.0.0.2", port: 7890, now: checkedAt) == nil, "Changing the proxy host cannot reuse a result")
    try check(cache.checkedAt(host: "127.0.0.1", port: 7897) == nil, "A different endpoint does not display another endpoint's timestamp")

    cache.record(failed, host: "127.0.0.1", port: 7890, checkedAt: checkedAt)
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt)?.isReachable == false, "Failure results are cached as well as successful results")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt)?.failure == "连接超时", "The original failure explanation is preserved")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt.addingTimeInterval(14.999)) != nil, "Failures are briefly reusable before fifteen seconds")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt.addingTimeInterval(15)) == nil, "Failures expire at exactly fifteen seconds so a recovered proxy can be retried")
    try check(cache.checkedAt(host: "127.0.0.1", port: 7890) == checkedAt, "An expired failure keeps its original display timestamp")

    cache.record(reachable, host: "Proxy.Example", port: 7890, checkedAt: checkedAt)
    try check(cache.result(host: "proxy.example", port: 7890, now: checkedAt) != nil, "DNS hostnames compare case-insensitively")
    try check(cache.checkedAt(host: "PROXY.EXAMPLE", port: 7890) == checkedAt, "Timestamp lookup shares hostname normalization")
    try check(cache.result(host: "127.0.0.1", port: 7890, now: checkedAt) == nil, "Recording another endpoint replaces the old entry rather than retaining history")

    cache.invalidate()
    try check(cache.result(host: "proxy.example", port: 7890, now: checkedAt) == nil, "Changing settings and returning to the original endpoint must not reuse invalidated results")
    try check(cache.checkedAt(host: "proxy.example", port: 7890) == nil, "Invalidation clears the timestamp as well")
    cache.invalidate()
    try check(cache.result(host: "proxy.example", port: 7890, now: checkedAt) == nil, "Repeated invalidation is harmless")

    let later = checkedAt.addingTimeInterval(60)
    cache.record(reachable, host: "proxy.example", port: 7890, checkedAt: later)
    try check(cache.checkedAt(host: "proxy.example", port: 7890) == later, "A new check replaces the timestamp after invalidation")
    try check(cache.result(host: "proxy.example", port: 7890, now: later.addingTimeInterval(299)) != nil, "New check receives a complete freshness interval")

    var schedule = ConnectivityCheckSchedule()
    try check(schedule.nextCheckAt(every: .fiveMinutes) == nil, "A new refresh schedule has no previous deadline")
    try check(schedule.isDue(now: checkedAt), "A new schedule requests an initial check")
    schedule.postpone(now: checkedAt)
    try check(schedule.nextCheckAt(every: .fiveMinutes) == checkedAt.addingTimeInterval(300), "Completed checks schedule the next refresh five minutes later")
    try check(!schedule.isDue(every: .oneMinute, now: checkedAt.addingTimeInterval(59)) && schedule.isDue(every: .oneMinute, now: checkedAt.addingTimeInterval(60)), "Shorter intervals use the previous completion time")
    try check(schedule.delay(every: .fifteenMinutes, now: checkedAt.addingTimeInterval(60)) == 840, "A longer interval doesn't reset the elapsed minute")
    try check(!schedule.isDue(now: checkedAt), "A completed check is not immediately repeated")
    try check(!schedule.isDue(now: checkedAt.addingTimeInterval(299)), "Periodic checks remain deferred immediately before five minutes")
    try check(schedule.isDue(now: checkedAt.addingTimeInterval(300)), "Periodic checks become due at exactly five minutes")
    try check(schedule.isDue(now: checkedAt.addingTimeInterval(301)), "An overdue check is still requested")
    try check(schedule.isDue(now: checkedAt.addingTimeInterval(-1)), "A backwards clock adjustment cannot extend the scheduled delay")

    schedule.requestNow(now: later)
    try check(schedule.nextCheckAt(every: .fiveMinutes) == later, "Explicit refresh replaces a previously scheduled deadline")
    try check(!schedule.isDue(every: .manual, now: later), "Manual mode suppresses scheduled requests even after wake")
    try check(schedule.isDue(now: later), "Explicit refresh is immediately due")
    schedule.postpone(now: later)
    try check(schedule.nextCheckAt(every: .fiveMinutes) == later.addingTimeInterval(300), "A later completion replaces the earlier periodic deadline")
    try check(!schedule.isDue(now: checkedAt.addingTimeInterval(300)), "The old deadline does not trigger an early check after a recent completion")
    try check(!schedule.isDue(now: later.addingTimeInterval(299)), "A rescheduled check retains the full new interval")
    try check(schedule.isDue(now: later.addingTimeInterval(300)), "A rescheduled check becomes due at the new deadline")
    print("Connectivity cache tests: \(checks) passed")
}
