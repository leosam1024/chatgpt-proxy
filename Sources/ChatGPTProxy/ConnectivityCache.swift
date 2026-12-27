import Foundation

/// A single current proxy's website result; changing settings must explicitly invalidate it.
/// Successful checks last five minutes; failures only delay a retry briefly.
struct ConnectivityCache: Sendable {
    static let validityInterval: TimeInterval = 300
    static let failureValidityInterval: TimeInterval = 15

    private struct Entry: Sendable {
        let host: String
        let port: Int
        let result: HTTPProbeResult
        let checkedAt: Date
    }

    private var entry: Entry?

    mutating func invalidate() {
        entry = nil
    }

    mutating func record(_ result: HTTPProbeResult, host: String, port: Int, checkedAt: Date = Date()) {
        entry = Entry(host: host.lowercased(), port: port, result: result, checkedAt: checkedAt)
    }

    func result(host: String, port: Int, now: Date = Date()) -> HTTPProbeResult? {
        guard let entry = matchingEntry(host: host, port: port) else { return nil }
        let age = now.timeIntervalSince(entry.checkedAt)
        // A clock adjustment into the past must not extend a stale entry's lifetime.
        let lifetime = entry.result.isReachable ? Self.validityInterval : Self.failureValidityInterval
        guard age >= 0, age < lifetime else { return nil }
        return entry.result
    }

    /// Keep the last check's timestamp available for display even once it becomes stale.
    func checkedAt(host: String, port: Int) -> Date? {
        matchingEntry(host: host, port: port)?.checkedAt
    }

    private func matchingEntry(host: String, port: Int) -> Entry? {
        guard let entry, entry.host == host.lowercased(), entry.port == port else { return nil }
        return entry
    }
}

enum ServiceCheckInterval: Int, CaseIterable, Codable, Sendable {
    case manual = 0, oneMinute = 1, fiveMinutes = 5, fifteenMinutes = 15

    var title: String { self == .manual ? "仅手动" : "每 \(rawValue) 分钟" }
    var seconds: TimeInterval { TimeInterval(rawValue * 60) }
}

/// Keep the reference time, not the old deadline, so changing the interval takes effect immediately.
struct ConnectivityCheckSchedule: Sendable {
    private var lastCheck: Date?
    private var requested: Date?

    mutating func postpone(now: Date = Date()) {
        lastCheck = now
        requested = nil
    }

    mutating func requestNow(now: Date = Date()) {
        requested = now
    }

    func nextCheckAt(every interval: ServiceCheckInterval) -> Date? {
        guard interval != .manual else { return nil }
        return requested ?? lastCheck?.addingTimeInterval(interval.seconds)
    }

    func delay(every interval: ServiceCheckInterval, now: Date = Date()) -> TimeInterval {
        guard let next = nextCheckAt(every: interval) else { return 0 }
        let remaining = next.timeIntervalSince(now)
        return remaining > interval.seconds ? 0 : max(0, remaining)
    }

    func isDue(every interval: ServiceCheckInterval = .fiveMinutes, now: Date = Date()) -> Bool {
        interval != .manual && delay(every: interval, now: now) == 0
    }
}

struct ProxyHealth {
    static let failureThreshold = 3
    private(set) var failures = 0

    // Notify only on entering an outage or on the first successful response after one.
    mutating func record(reachable: Bool) -> Bool {
        let wasDown = failures == Self.failureThreshold
        failures = reachable ? 0 : min(failures + 1, Self.failureThreshold)
        return wasDown != (failures == Self.failureThreshold)
    }
}
