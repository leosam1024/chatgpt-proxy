import Foundation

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
