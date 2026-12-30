import Foundation

struct ServiceHistory {
    enum LatencyBand: CaseIterable {
        case normal, slow, verySlow

        init(milliseconds: Int) {
            switch milliseconds {
            case ...1500: self = .normal
            case ...2500: self = .slow
            default: self = .verySlow
            }
        }

        var range: String {
            switch self {
            case .normal: return "≤ 1500 ms"
            case .slow: return "1501–2500 ms"
            case .verySlow: return "> 2500 ms"
            }
        }
    }

    struct Sample {
        let date: Date
        let reachable: Bool
        let latency: Int?
    }
    private var samples: [Sample] = []

    mutating func record(_ result: HTTPProbeResult, at now: Date = Date()) {
        samples.removeAll { now.timeIntervalSince($0.date) >= 3600 }
        samples.append(Sample(date: now, reachable: result.isReachable, latency: result.latencyMilliseconds))
    }

    func summary(at now: Date = Date()) -> (count: Int, percent: Int, mean: Int?, failures: Int, recent: [Sample])? {
        let hour = samples.filter { now.timeIntervalSince($0.date) < 3600 }
        guard !hour.isEmpty else { return nil }
        let successes = hour.filter(\.reachable)
        let times = successes.compactMap(\.latency)
        return (hour.count, 100 * successes.count / hour.count, times.isEmpty ? nil : times.reduce(0,+) / times.count,
                hour.reversed().prefix { !$0.reachable }.count, Array(hour.suffix(12)))
    }
}
