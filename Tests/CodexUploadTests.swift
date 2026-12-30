import Foundation

func runCodexUploadTests() throws {
    func check(_ value: Bool, _ message: String) throws {
        guard value else { throw NSError(domain: "CodexUploadTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let start = Date(timeIntervalSince1970: 100)
    func time(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
    let owner = CodexWaitOwner(pid: 42, started: start, shared: false)
    var task = CodexTaskMetric(id: "thread", path: "file", isCLI: false, phase: .afterTool, speedEstimated: false,
                               phaseStartedAt: start, turn: CodexTurnMetric(startedAt: start), turnID: "turn", imageContext: .current)
    var probe = CodexWaitDiagnostics()
    func current() -> CodexTaskMetric {
        var snapshot = CodexSnapshot(tasks: [task])
        probe.apply(to: &snapshot, owners: [task.path: owner])
        return snapshot.tasks[0]
    }
    let error = CodexRequestTrace(date: time(12), status: 503)
    func sample(_ t: Double, _ out: Int, retries: Int = 0, queued: Int = 0, trace: CodexRequestTrace? = nil) -> CodexTaskMetric {
        let counters = """
        ,interface,state,bytes_in,bytes_out,re-tx,
        codex.42,,,100,100,0,
        tcp4 192.0.2.2:49152<->192.0.2.1:443,en0,Established,100,\(out),\(retries),
        codex.99,,,100,100,0,
        tcp4 192.0.2.2:49152<->192.0.2.1:443,en0,Established,100,123456,0,
        """
        let flows = CodexTCPFlow.parse(counters, sockets: [42: [49152: .init(id: 1, queued: queued)]])
        let due = probe.due(at: time(t))
        probe.record(due.mapValues { _ in .init(trace: trace, flows: flows[42] ?? []) }, for: due, at: time(t))
        return current()
    }
    try check(current().upload == nil && probe.nextCheck == time(15), "No upload inference from an image or a short wait")
    try check(sample(15, 1000, trace: error).upload == nil && probe.nextCheck == time(20), "First reading is only a baseline")
    try check(sample(20, 63_000, retries: 12_000, trace: error).upload == nil, "One burst alone is not sustained upload")
    let slow = sample(25, 120_000, retries: 19_000, trace: error)
    try check(slow.upload?.status == .sending(10_000) && slow.upload?.slow == true && slow.upload?.retransmitting == true, "10 KB/s net during a retry, not 11.4 KB/s wire rate")
    try check(sample(30, 120_000, retries: 19_000, queued: 100_000).upload == nil, "A single queued sample is inconclusive")
    for second in stride(from: 35, through: 55, by: 5) {
        try check(sample(Double(second), 120_000, retries: 19_000, queued: 100_000).upload?.status == .queued, "Stall requires 30 continuous seconds")
    }
    try check(sample(60, 124_000, retries: 23_000, queued: 100_000).upload?.status == .stalled(30), "Retries alone do not advance the upload")
    let headers = CodexRequestTrace(date: time(63), status: 200)
    let received = sample(65, 1_000_000, retries: 23_000, trace: headers)
    try check(received.upload == nil && received.waitTrace == headers && probe.nextCheck == nil, "Response headers stop the live upload check")
    task.turn?.longestWait = CodexWait(phase: .afterTool, start: start, end: time(67), next: .generating)
    task.phase = .generating
    try check(current().longestWaitUpload?.status == .stalled(30) && probe.nextCheck == nil, "The recorded stall survives recovery for the matching longest wait")
    var finished = task
    finished.phase = .finished
    var archive = CodexSnapshot(recentCompleted: [finished])
    probe.apply(to: &archive, owners: [:])
    try check(archive.recentCompleted.first?.longestWaitUpload?.status == .stalled(30) && probe.nextCheck == nil,
              "A completed turn retains its upload evidence without scheduling more checks")
    task.turnID = "new"
    try check(current().longestWaitUpload == nil, "Do not transfer the previous turn's evidence")

    let local = CodexTCPFlow.parse(",interface,state,bytes_in,bytes_out,re-tx,\ncodex.42,,,0,0,0,\ntcp6 ::1.49200<->::1.49153,lo0,Established,10,100,0,",
                                  sockets: [42: [49200: .init(id: 2, queued: 100_000)]])[42] ?? []
    var tracker = CodexUploadTracker()
    func observe(_ t: Double, _ flows: [CodexTCPFlow], shared: Bool = false) -> CodexUpload? {
        tracker.observe(flows, at: time(t), shared: shared, image: nil)
    }
    try check(observe(0, local) == nil && observe(5, local)?.local == true, "Loopback observations are explicitly local")
    try check(observe(10, local, shared: true)?.status == .shared, "Shared traffic has no per-task speed")
    try check(observe(50, local) == nil && observe(55, []) == nil, "Missing samples and sleep cannot create a stall")
    print("Codex upload tests passed")
}
