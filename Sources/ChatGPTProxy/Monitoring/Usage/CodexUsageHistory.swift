import Foundation

enum CodexUsageRange: String, CaseIterable, Sendable {
    case today = "今天", yesterday = "昨天", week = "近 7 天"

    var priorDays: Int {
        switch self {
        case .today: return 0
        case .yesterday: return 1
        case .week: return 6
        }
    }
}

struct CodexUsagePeriod: Equatable, Sendable {
    let range: CodexUsageRange
    let calendar: Calendar
    let today: Date
    let days: [Date]

    init(_ range: CodexUsageRange, now: Date, calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        self.range = range
        self.calendar = calendar
        self.today = today
        days = (-range.priorDays..<0).map { calendar.startOfDay(for: calendar.date(byAdding: .day, value: $0, to: today)!) }
    }
}

// 只缓存已结束的本地自然日。今日沿用实时引擎，跨天后补读缺少的日期。
struct CodexUsageHistory: Sendable {
    let id = UUID()
    private var days: [Date: CodexUsage] = [:]
    private var incomplete = Set<Date>()
    private var timeZone = TimeZone.current

    func total(for period: CodexUsagePeriod, snapshot: CodexSnapshot) -> CodexUsage? {
        var total = CodexUsage()
        if period.range != .yesterday, snapshot.todayStart == period.today { total = snapshot.today }
        if period.range == .today { return total }
        guard timeZone == period.calendar.timeZone else { return nil }
        for day in period.days {
            guard let value = days[day] else { return nil }
            total.add(value)
        }
        return total
    }

    func isIncomplete(_ period: CodexUsagePeriod) -> Bool {
        !incomplete.isDisjoint(with: period.days)
    }

    private func files(in home: URL, since start: Date) throws -> (logs: [(path: String, stamp: CodexLogStamp)], partial: Bool) {
        let root = home.appendingPathComponent("sessions")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        var files: [(path: String, stamp: CodexLogStamp)] = []
        var failed = false
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
            errorHandler: { _, error in
                if (error as NSError).code != NSFileReadNoSuchFileError { failed = true }
                return true
            }) else { throw CocoaError(.fileReadUnknown) }
        for case let file as URL in entries {
            try Task.checkCancellation()
            guard file.pathExtension == "jsonl", file.lastPathComponent.hasPrefix("rollout-") else { continue }
            do {
                let info = try file.resourceValues(forKeys: keys)
                guard info.isRegularFile == true, let modified = info.contentModificationDate, modified >= start else { continue }
                files.append((file.path, try CodexLogStamp(path: file.path)))
            } catch { failed = true }
        }
        return (files.sorted { $0.path < $1.path }, failed)
    }

    func loading(_ period: CodexUsagePeriod, home: URL, prices: CodexPrice) async throws -> Self {
        let calendar = period.calendar
        var history = timeZone == calendar.timeZone ? self : Self()
        history.timeZone = calendar.timeZone
        let missing = period.days.filter { history.days[$0] == nil }
        guard let start = missing.first, let last = missing.last else { return history }
        let end = calendar.date(byAdding: .day, value: 1, to: last)!
        let oldest = calendar.date(byAdding: .day, value: -CodexUsageRange.week.priorDays, to: period.today)!
        history.days = history.days.filter { $0.key >= oldest }
        history.incomplete = history.incomplete.filter { $0 >= oldest }
        var buckets = Dictionary(uniqueKeysWithValues: missing.map { ($0, CodexUsage()) })
        var seen = Set<String>()
        let candidates = try files(in: home, since: start)
        var partial = candidates.partial
        for (path, stamp) in candidates.logs {
            try Task.checkCancellation()
            do {
                try autoreleasepool {
                    try CodexMetricsEngine().collectHistory(path: path, stamp: stamp, interval: start..<end, calendar: calendar,
                                                          prices: prices, buckets: &buckets, seen: &seen)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { partial = true }
        }
        if partial { history.incomplete.formUnion(missing) }
        history.days.merge(buckets) { _, new in new }
        return history
    }
}
