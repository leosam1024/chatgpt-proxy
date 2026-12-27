import Foundation

struct TaskAttentionNotice {
    struct Signal: Hashable {
        let turn: String
        let reason: String
    }
    private var ongoing = Set<Signal>()

    mutating func receive(tasks: [CodexTaskMetric], activity: TaskActivitySnapshot, prompts: Bool, failures: Bool) -> String? {
        guard prompts || failures else { ongoing.removeAll(); return nil }
        // A temporarily unreadable log cannot resolve an alert or confirm a new one.
        if activity.wakeState == .unknown { return nil }
        var current = ongoing.filter { activity.uncertainTurns.contains($0.turn) }
        for task in tasks where task.phase != .finished {
            guard let turn = task.turnID, activity.runningTurns.contains(turn) else { continue }
            if prompts, let attention = task.attention { current.insert(Signal(turn: turn, reason: attention.title)) }
            if failures, task.consecutiveToolFailures >= 3 { current.insert(Signal(turn: turn, reason: "工具连续失败至少 3 次")) }
        }
        let changed = current.subtracting(ongoing)
        ongoing = current
        guard !changed.isEmpty else { return nil }
        let count = Set(changed.map(\.turn)).count
        return "\(count) 项任务：" + Set(changed.map(\.reason)).sorted().joined(separator: "、")
    }
}

struct TaskCompletionNotice {
    private var observedActive = false
    private var observedServers: Set<String> = []

    mutating func receive(_ state: TaskWakeState, enabled: Bool, activeServers: Set<String> = [], liveServers: Set<String>? = nil) -> Bool {
        guard enabled else { observedActive = false; observedServers.removeAll(); return false }
        if let liveServers, !observedServers.isSubset(of: liveServers) {
            observedActive = false
            observedServers.removeAll()
        }
        switch state {
        case .active:
            observedActive = true
            observedServers = activeServers
        case .finished:
            let notify = observedActive
            observedActive = false
            observedServers.removeAll()
            return notify
        case .notRunning: observedActive = false; observedServers.removeAll()
        case .unknown:
            if !activeServers.isEmpty { observedServers.formIntersection(activeServers) }
        }
        return false
    }
}
