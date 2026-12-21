import Foundation

@MainActor
func runTaskWakeTests() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw NSError(domain: "TaskWakeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    func snapshot(_ state: TaskWakeState, active: Set<String> = [], live: Set<String>? = ["server-a"]) -> TaskActivitySnapshot {
        TaskActivitySnapshot(kind: state == .active ? .active : .unknown, summary: "", detail: "", observedAt: Date(), wakeState: state, activeServerIDs: active, liveServerIDs: live, runningTurns: active, uncertainTurns: state == .unknown && live?.contains("server-a") == true ? ["server-a"] : [])
    }
    var creates = 0
    var releases = 0
    var failCreate = false
    var failRelease = false
    let controller = TaskWakeController(createAssertion: {
        creates += 1
        if failCreate { throw NSError(domain: "test", code: 123) }
        return 42
    }, releaseAssertion: { id in
        try require(id == 42, "Release exactly the assertion we created")
        releases += 1
        if failRelease { throw NSError(domain: "test", code: 456) }
    })
    controller.configure(enabled: true)
    try require(!controller.isHolding && creates == 0, "Unknown at startup must not acquire an assertion")
    controller.receive(snapshot(.active, active: ["server-a"]))
    try require(controller.isHolding && creates == 1, "An observed unfinished task acquires the assertion")
    controller.configure(enabled: true)
    controller.receive(snapshot(.active, active: ["server-a"]))
    try require(creates == 1 && releases == 0, "Repeated configuration and long-running tasks must reuse the assertion")
    controller.receive(snapshot(.unknown, live: nil))
    try require(controller.isHolding && releases == 0 && controller.status.contains("暂不可确认"), "Collection failures must preserve an existing assertion with a reason")
    controller.receive(snapshot(.unknown))
    try require(controller.isHolding && releases == 0, "An unresolved task in a live process must keep the assertion")
    controller.receive(snapshot(.finished))
    try require(!controller.isHolding && releases == 1, "All observed tasks completed releases the assertion")
    controller.receive(snapshot(.active, active: ["server-a"]))
    controller.receive(snapshot(.unknown, live: ["different-server"]))
    try require(!controller.isHolding && releases == 2, "The corresponding server exiting releases even if another server remains")
    controller.receive(snapshot(.active, active: ["server-a"]))
    controller.configure(enabled: false)
    try require(!controller.isHolding && releases == 3, "Turning the feature off restores normal sleep")
    controller.receive(snapshot(.active, active: ["server-a"]))
    try require(creates == 3, "Disabled monitoring must not reacquire")
    failCreate = true
    controller.configure(enabled: true)
    try require(!controller.isHolding && controller.status.contains("123"), "Creation errors must not claim wake protection")
    failCreate = false
    controller.receive(snapshot(.active, active: ["server-a"]))
    failRelease = true
    controller.receive(snapshot(.notRunning, live: []))
    try require(controller.isHolding && controller.status.contains("456"), "Release errors must preserve the actual assertion state")
    failRelease = false
    controller.receive(snapshot(.notRunning, live: []))
    try require(!controller.isHolding, "The next update retries a failed release")
    controller.receive(snapshot(.active, active: ["server-a"]))
    controller.stop()
    try require(!controller.isHolding, "Application shutdown releases its assertion")
    let mixed = TaskWakeController(createAssertion: { 1 }, releaseAssertion: { _ in })
    mixed.configure(enabled: true)
    mixed.receive(snapshot(.active, active: ["turn-a", "turn-b"], live: ["server-a", "server-b"]))
    mixed.receive(snapshot(.active, active: ["turn-b"], live: ["server-a", "server-b"]))
    mixed.receive(TaskActivitySnapshot(kind: .unknown, summary: "", detail: "", observedAt: nil, liveServerIDs: ["server-a"]))
    try require(!mixed.isHolding, "A finished turn's idle server cannot keep the assertion alive after the other task exits")
    print("Task wake tests passed")
}
