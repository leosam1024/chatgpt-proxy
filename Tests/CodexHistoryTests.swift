import Foundation

private struct CodexHistoryFailure: Error, CustomStringConvertible {
    var description: String
}

func runCodexHistoryTests() throws {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let now = today.addingTimeInterval(43200)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw CodexHistoryFailure(description: message) }
    }
    func line(_ type: String, _ payload: [String: Any], at date: Date) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": formatter.string(from: date), "payload": payload])
        data.append(10)
        return data
    }
    func usage(_ id: String, output: Int, at date: Date) throws -> Data {
        try line("token_usage_record", ["response_id": id, "usage": ["input_tokens": output * 2, "output_tokens": output]], at: date)
    }
    func makeLog(home: URL, day: Date, name: String, data: Data, modified: Date) throws -> URL {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        let directory = home.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("rollout-\(name).jsonl")
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }
    func append(_ data: Data, to file: URL, modified: Date) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    let home = temporary.appendingPathComponent("custom-codex-home")
    var data = try line("session_meta", ["id": "resumed", "model_provider": "openai"], at: yesterday)
    data.append(try line("turn_context", ["model": "gpt-6.1-terra"], at: yesterday))
    data.append(try usage("yesterday", output: 900, at: yesterday.addingTimeInterval(30)))
    data.append(try line("event_msg", ["type": "task_started"], at: now.addingTimeInterval(-10)))
    data.append(try usage("today", output: 80, at: now.addingTimeInterval(-1)))
    data.append(try line("response_item", ["type": "message", "role": "user", "content": "PRIVATE_BODY_MUST_NOT_BE_CACHED"], at: now))
    let resumed = try makeLog(home: home, day: yesterday, name: "resumed", data: data, modified: now)
    let reader = CodexMetricsFileReader(homeURL: home)
    var snapshot = reader.read(paths: [resumed.path], active: [resumed.path: true], now: now)
    try check(snapshot.todayOutputTokens == 80 && snapshot.todayRequestCount == 1, "A resumed old-directory session counts only today's response")
    let cache = try Data(contentsOf: reader.historyIndexURL!)
    let cacheText = String(decoding: cache, as: UTF8.self)
    try check(!cacheText.contains("PRIVATE_BODY") && !cacheText.contains("token_usage_record") && !cacheText.contains("response_id"), "The index contains paths/dates, never record content")
    let indexDate = try FileManager.default.attributesOfItem(atPath: reader.historyIndexURL!.path)[.modificationDate] as! Date
    let permissions = try FileManager.default.attributesOfItem(atPath: reader.historyIndexURL!.path)[.posixPermissions] as! NSNumber
    try check(permissions.intValue == 0o600, "Only the current user can read the local history index")
    snapshot = reader.read(paths: [resumed.path], active: [:], now: now.addingTimeInterval(31))
    try check(snapshot.todayOutputTokens == 80 && snapshot.tasks.isEmpty, "Closing a log does not discard usage or create active tasks")
    let unchangedDate = try FileManager.default.attributesOfItem(atPath: reader.historyIndexURL!.path)[.modificationDate] as! Date
    try check(unchangedDate == indexDate, "An unchanged refresh does not write the index")

    let restarted = CodexMetricsFileReader(homeURL: home)
    snapshot = restarted.read(paths: [], active: [:], now: now.addingTimeInterval(32))
    try check(snapshot.todayOutputTokens == 80 && snapshot.tasks.isEmpty, "Restart restores closed cross-day usage from the path index")
    try append(try usage("today", output: 80, at: now.addingTimeInterval(-1)), to: resumed, modified: now.addingTimeInterval(33))
    try append(try usage("next", output: 40, at: now.addingTimeInterval(34)), to: resumed, modified: now.addingTimeInterval(34))
    snapshot = restarted.read(paths: [resumed.path], active: [:], now: now.addingTimeInterval(35))
    try check(snapshot.todayOutputTokens == 120 && snapshot.todayRequestCount == 2, "Appends and replayed shared response IDs count once")

    // Models the journal forwarding an old file changed entirely while the proxy was stopped.
    let older = calendar.date(byAdding: .day, value: -20, to: today)!
    var offlineData = try line("session_meta", ["id": "offline", "model_provider": "openai"], at: older)
    offlineData.append(try usage("offline", output: 30, at: now.addingTimeInterval(40)))
    let offline = try makeLog(home: home, day: older, name: "offline", data: offlineData, modified: now.addingTimeInterval(40))
    snapshot = restarted.read(paths: [offline.path], active: [:], now: now.addingTimeInterval(80))
    try check(snapshot.todayOutputTokens == 150 && snapshot.tasks.isEmpty, "Journal-discovered offline writes contribute usage without implying activity")
    let offlineRestart = CodexMetricsFileReader(homeURL: home)
    snapshot = offlineRestart.read(paths: [], active: [:], now: now.addingTimeInterval(81))
    try check(snapshot.todayOutputTokens == 150, "An offline-discovered path is indexed for future restarts")

    let outside = temporary.appendingPathComponent("rollout-outside.jsonl")
    try usage("outside", output: 500, at: now).write(to: outside)
    var alteredIndex = try JSONSerialization.jsonObject(with: Data(contentsOf: restarted.historyIndexURL!)) as! [String: Any]
    var indexedPaths = alteredIndex["paths"] as! [String: Any]
    indexedPaths[outside.path] = today.timeIntervalSinceReferenceDate
    alteredIndex["paths"] = indexedPaths
    try JSONSerialization.data(withJSONObject: alteredIndex).write(to: restarted.historyIndexURL!)
    snapshot = CodexMetricsFileReader(homeURL: home).read(paths: [], active: [:], now: now.addingTimeInterval(81))
    try check(snapshot.todayOutputTokens == 150, "Persisted index paths outside this CODEX_HOME sessions tree are not read")

    let partial = try usage("partial", output: 7, at: now.addingTimeInterval(82))
    try append(Data(partial.dropLast()), to: offline, modified: now.addingTimeInterval(82))
    snapshot = offlineRestart.read(paths: [offline.path], active: [:], now: now.addingTimeInterval(83))
    try check(snapshot.todayOutputTokens == 150, "Incomplete JSONL is not committed")
    try append(Data([10]), to: offline, modified: now.addingTimeInterval(84))
    snapshot = offlineRestart.read(paths: [offline.path], active: [:], now: now.addingTimeInterval(85))
    try check(snapshot.todayOutputTokens == 157, "Completing a partial line commits exactly once")
    _ = offlineRestart.read(paths: [], active: [:], now: now.addingTimeInterval(800))
    snapshot = offlineRestart.read(paths: [resumed.path], active: [resumed.path: true], now: now.addingTimeInterval(801))
    try check(snapshot.todayOutputTokens == 157 && snapshot.tasks.first?.model == "gpt-6.1-terra", "A pruned closed session rehydrates context without double-counting usage")

    // Rewrites with the same inode/length must reset the byte cursor too.
    let rewriteHome = temporary.appendingPathComponent("rewrite-home")
    let first = try usage("a", output: 4, at: now)
    let second = try usage("b", output: 3, at: now)
    try check(first.count == second.count, "Rewrite fixture has equal byte length")
    let rewritten = try makeLog(home: rewriteHome, day: today, name: "rewrite", data: first, modified: now)
    let rewrites = CodexMetricsFileReader(homeURL: rewriteHome)
    _ = rewrites.read(paths: [rewritten.path], active: [:], now: now)
    try second.write(to: rewritten)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(1)], ofItemAtPath: rewritten.path)
    snapshot = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(2))
    try check(snapshot.todayOutputTokens == 7, "Equal-length rewrites are detected; already observed usage remains deduplicated")
    try Data().write(to: rewritten)
    _ = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(3))
    try append(try usage("c", output: 3, at: now.addingTimeInterval(4)), to: rewritten, modified: now.addingTimeInterval(4))
    snapshot = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(5))
    try check(snapshot.todayOutputTokens == 10, "A truncated log can grow again without losing the new record")
    let writer = try FileHandle(forWritingTo: rewritten)
    try writer.truncate(atOffset: 0)
    try writer.write(contentsOf: usage("rewrite-longer-than-last-record", output: 11, at: now.addingTimeInterval(6)))
    try writer.close()
    snapshot = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(7))
    try check(snapshot.todayOutputTokens == 21, "An in-place replacement larger than the previous observation is read from its start")

    let boundaryHome = temporary.appendingPathComponent("boundary-home")
    var legacyData = try line("session_meta", ["id": "legacy"], at: yesterday)
    legacyData.append(try line("event_msg", ["type": "token_count", "info": [
        "total_token_usage": ["input_tokens": 100, "output_tokens": 10],
        "last_token_usage": ["input_tokens": 100, "output_tokens": 10]
    ]], at: today.addingTimeInterval(-2)))
    let boundaryFile = try makeLog(home: boundaryHome, day: yesterday, name: "legacy", data: legacyData, modified: today.addingTimeInterval(-2))
    let boundaryReader = CodexMetricsFileReader(homeURL: boundaryHome)
    _ = boundaryReader.read(paths: [boundaryFile.path], active: [boundaryFile.path: true], now: today.addingTimeInterval(-1))
    try append(try line("event_msg", ["type": "token_count", "info": [
        "total_token_usage": ["input_tokens": 150, "output_tokens": 25]
    ]], at: today.addingTimeInterval(2)), to: boundaryFile, modified: today.addingTimeInterval(2))
    snapshot = boundaryReader.read(paths: [boundaryFile.path], active: [boundaryFile.path: true], now: today.addingTimeInterval(3))
    try check(snapshot.todayOutputTokens == 15 && snapshot.todayInputTokens == 50, "Cross-midnight legacy totals retain their previous-day baseline")
    snapshot = CodexMetricsFileReader(homeURL: boundaryHome).read(paths: [], active: [:], now: today.addingTimeInterval(4))
    try check(snapshot.todayOutputTokens == 15 && snapshot.tasks.isEmpty, "A restart reconstructs a midnight delta without yesterday's cumulative total")

    let baselineHome = temporary.appendingPathComponent("baseline-home")
    for minute in [-75, -74, -73, -57] {
        let finish = today.addingTimeInterval(Double(minute * 60))
        let start = finish.addingTimeInterval(-5)
        let id = "closed-\(minute)"
        var data = try line("session_meta", ["id": id, "model_provider": "openai"], at: start)
        data.append(try line("turn_context", ["model": "example"], at: start))
        data.append(try line("event_msg", ["type": "task_started"], at: start))
        data.append(try usage(id, output: minute == -57 ? 50 : 100, at: finish))
        _ = try makeLog(home: baselineHome, day: yesterday, name: id, data: data, modified: finish)
    }
    snapshot = CodexMetricsFileReader(homeURL: baselineHome).read(paths: [], active: [:], now: today.addingTimeInterval(60))
    try check(snapshot.todayRequestCount == 0 && snapshot.history.first(where: { $0.sampleCount > 0 })?.slowdownRatio == 0.5,
              "A cold start just after midnight keeps the comparison baseline but excludes yesterday's bill")

    let discoveryHome = temporary.appendingPathComponent("discovery-home")
    let discoverable = try makeLog(home: discoveryHome, day: older, name: "unseen", data: try usage("unseen", output: 19, at: now), modified: now)
    let discovery = CodexMetricsFileReader(homeURL: discoveryHome)
    snapshot = discovery.read(paths: [], active: [:], now: now)
    try check(snapshot.todayOutputTokens == 19, "First-install bounded metadata discovery finds recently modified historical files")
    try discovery.clearHistoryIndex()
    try check(!FileManager.default.fileExists(atPath: discovery.historyIndexURL!.path) && FileManager.default.fileExists(atPath: discoverable.path), "Clearing the index preserves source sessions")
    snapshot = discovery.read(paths: [], active: [:], now: now.addingTimeInterval(1))
    try check(snapshot.todayOutputTokens == 19 && FileManager.default.fileExists(atPath: discovery.historyIndexURL!.path), "Rebuilding recreates the index without duplicating same-day usage")
    let blocked = CodexMetricsFileReader(homeURL: temporary.appendingPathComponent("blocked-index"))
    let conflictingFile = blocked.historyIndexURL!.appendingPathComponent("unrelated")
    try FileManager.default.createDirectory(at: blocked.historyIndexURL!, withIntermediateDirectories: true)
    try Data([1]).write(to: conflictingFile)
    let usable = blocked.read(paths: [discoverable.path], active: [:], now: now)
    try check(usable.todayOutputTokens == 19 && blocked.indexWriteFailed, "Index failure cannot block valid usage")
    try check((try? blocked.clearHistoryIndex()) == nil && FileManager.default.fileExists(atPath: conflictingFile.path), "Rebuilding the index must never delete a directory at the configured path")
    print("Codex history tests passed")
}
