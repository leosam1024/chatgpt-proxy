import Foundation
import SQLite3

private struct CodexRequestTraceFailure: Error, CustomStringConvertible {
    let description: String
}

func checkCodexRequestTrace() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).standardizedFileURL
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("logs_2.sqlite")
    var database: OpaquePointer?
    guard sqlite3_open(file.path, &database) == SQLITE_OK else { throw CodexRequestTraceFailure(description: "Create synthetic database") }
    defer { sqlite3_close(database) }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw CodexRequestTraceFailure(description: "Synthetic SQL failed") }
    }
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw CodexRequestTraceFailure(description: message) }
    }
    let turn = "11111111-1111-4111-8111-111111111111"
    let otherTurn = "22222222-2222-4222-8222-222222222222"
    try execute("CREATE TABLE logs(ts INTEGER, ts_nanos INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT, level TEXT); CREATE INDEX idx_logs_thread_id_ts ON logs(thread_id, ts, ts_nanos)")
    func insert(_ seconds: Int, _ nanos: Int, _ message: String, thread: String = "thread", turnID: String? = nil, target: String = "codex_http_client::client") throws {
        let body = "sampling_request{turn.id=\(turnID ?? turn)}: \(message)".replacingOccurrences(of: "'", with: "''")
        try execute("INSERT INTO logs VALUES(\(seconds), \(nanos), '\(thread)', '\(target)', '\(body)', 'DEBUG')")
    }
    func latest(_ start: Double = 100, _ end: Double = 102, thread: String = "thread", turnID: String? = nil, at url: URL? = nil) -> CodexRequestTrace? {
        CodexRequestTrace.latest(in: url ?? file, threadID: thread, turnID: turnID ?? turn, from: Date(timeIntervalSince1970: start), through: Date(timeIntervalSince1970: end))
    }
    try insert(100, 250_000_000, "Request completed method=POST url=https://example.invalid/v1/responses status=200 OK headers=synthetic")
    try check(latest(100.25, 100.25) == CodexRequestTrace(date: Date(timeIntervalSince1970: 100.25), status: 200), "Includes both exact subsecond boundaries")
    try check(latest(100.5) == nil && latest(99, 100) == nil, "Excludes records outside either boundary")
    try check(latest(thread: "other") == nil && latest(turnID: otherTurn) == nil, "Requires the same thread and turn")
    try insert(100, 500_000_000, "Request completed method=POST url=http://127.0.0.1:54321/v1/responses status=200 OK headers=synthetic")
    try check(latest(100.5, 100.5)?.status == 200, "Reads model requests through a local HTTP provider")
    try insert(100, 750_000_000, "Request completed method=POST url=https://example.invalid/responses status=503 Service Unavailable headers=synthetic")
    try check(latest()?.status == 503, "Returns the latest model HTTP status, including non-2xx")
    try insert(101, 0, "Request completed method=POST url=http://127.0.0.1:54321/v1/responses/compact status=200 OK headers=synthetic")
    try insert(101, 0, "Request completed method=POST url=http://127.0.0.1:54321/mcp status=200 OK headers=synthetic")
    try insert(101, 0, "Request completed method=POST url=https://example.invalid/responses status=200 OK headers=synthetic", target: "mcp_client")
    try insert(101, 0, "Request completed method=POST url=https://example.invalid/responses status=invalid headers=status=200")
    try insert(101, 0, "Request completed method=POST url=https://example.invalid/responses status=200 OK headers=synthetic", turnID: turn + "extra")
    try check(latest()?.status == 503, "Ignores compact, MCP, malformed statuses and turn prefix matches")
    try insert(101, 250_000_000, "Request failed method=POST url=https://example.invalid/v1/responses error=synthetic")
    try check(latest() == CodexRequestTrace(date: Date(timeIntervalSince1970: 101.25), status: nil), "Only an explicit request failure produces a nil HTTP status")
    let start = Date(timeIntervalSince1970: 100)
    let reader = CodexMetricsFileReader(homeURL: directory)
    var task = CodexTaskMetric(id: "thread", path: "sample", parentID: nil, isCLI: true, model: nil, provider: nil, phase: .generating,
                               outputTokensPerSecond: nil, speedEstimated: false, lastEventAt: nil, warning: nil,
                               turn: CodexTurnMetric(startedAt: start), turnID: turn)
    func transport(_ seconds: Double) -> CodexTransport? {
        var snapshot = CodexSnapshot(tasks: [task])
        reader.applyTransports(to: &snapshot, now: start.addingTimeInterval(seconds))
        return snapshot.tasks.first?.transport
    }
    let ws = #"model_client.stream_responses_websocket{transport="responses_websocket" websocket.warmup=false}:responses_websocket.stream_request{transport="responses_websocket" api.path="/responses"}: endpoint="/responses""#
    let http = #"responses.stream_request{transport="responses_http" http.method="POST" api.path="/responses"}: endpoint="/responses""#
    try insert(102, 0, ws.replacingOccurrences(of: "warmup=false", with: "warmup=true"), target: "feedback_tags")
    try insert(102, 1, ws, thread: "another", target: "feedback_tags")
    try insert(102, 2, ws, turnID: turn + "x", target: "feedback_tags")
    try insert(102, 3, ws, turnID: otherTurn, target: "feedback_tags")
    try check(transport(3) == nil, "Warmup, other threads and other turns do not identify a request")
    try insert(104, 0, ws, target: "feedback_tags")
    try check(transport(8) == .webSocket, "A non-warmup Responses send identifies WebSocket")
    task.turnID = otherTurn
    try check(transport(9) == nil, "A cached transport must not cross a turn boundary")
    task.turnID = turn
    try insert(104, 1, http, target: "feedback_tags")
    try check(transport(13) == .http, "A later HTTP request supersedes WebSocket on fallback")
    var finished = task
    finished.phase = .finished
    finished.phaseStartedAt = start.addingTimeInterval(3)
    finished.turnID = otherTurn
    var concurrent = CodexSnapshot(tasks: [task], recentCompleted: [finished])
    reader.applyTransports(to: &concurrent, now: start.addingTimeInterval(14))
    try check(concurrent.tasks.first?.transport == .http && concurrent.recentCompleted.first?.transport == .webSocket,
              "A new turn in the same thread cannot replace the completed turn's transport")
    // The last sampling request may reach SQLite after task_complete reaches JSONL.
    try insert(102, 500_000_000, http, turnID: otherTurn, target: "feedback_tags")
    reader.applyTransports(to: &concurrent, now: start.addingTimeInterval(20))
    try check(concurrent.recentCompleted.first?.transport == .http, "Late HTTP fallback corrects the completed turn")
    let missing = directory.appendingPathComponent("missing.sqlite")
    try check(latest(at: missing) == nil && !FileManager.default.fileExists(atPath: missing.path), "Missing databases are never created")
    let link = directory.appendingPathComponent("link.sqlite")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    try check(latest(at: link) == nil, "Does not follow database symlinks")
    for suffix in ["-wal", "-shm"] {
        let sidecar = URL(fileURLWithPath: file.path + suffix)
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: file)
        try check(latest() == nil, "Does not follow WAL or shared-memory symlinks")
        try FileManager.default.removeItem(at: sidecar)
    }
    try execute("BEGIN EXCLUSIVE")
    try check(latest() == nil, "A locked database is unavailable without waiting")
    try execute("ROLLBACK")
    try Data().write(to: URL(fileURLWithPath: file.path + "-wal"))
    try check(latest() == nil && !FileManager.default.fileExists(atPath: file.path + "-shm"), "Does not create missing WAL shared memory")
    try FileManager.default.removeItem(atPath: file.path + "-wal")
    try execute("PRAGMA journal_mode = WAL")
    try insert(101, 500_000_000, "Request completed method=POST url=https://example.invalid/responses status=429 Too Many Requests headers=synthetic")
    try check(latest()?.status == 429, "Reads an active WAL using existing shared memory")
    try execute("DROP TABLE logs")
    try check(latest() == nil, "Incompatible schemas are unavailable")
}
