import Foundation

private struct CodexHistoryFailure: Error, CustomStringConvertible {
    var description: String
}

func runCodexHistoryTests() async throws {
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
    try check(snapshot.today.outputTokens == 80 && snapshot.today.requestCount == 1, "A resumed old-directory session counts only today's response")
    let cache = try Data(contentsOf: reader.historyIndexURL!)
    let cacheText = String(decoding: cache, as: UTF8.self)
    try check(!cacheText.contains("PRIVATE_BODY") && !cacheText.contains("token_usage_record") && !cacheText.contains("response_id"), "The index contains paths/dates, never record content")
    let indexDate = try FileManager.default.attributesOfItem(atPath: reader.historyIndexURL!.path)[.modificationDate] as! Date
    let permissions = try FileManager.default.attributesOfItem(atPath: reader.historyIndexURL!.path)[.posixPermissions] as! NSNumber
    try check(permissions.intValue == 0o600, "Only the current user can read the local history index")
    snapshot = reader.read(paths: [resumed.path], active: [:], now: now.addingTimeInterval(31))
    try check(snapshot.today.outputTokens == 80 && snapshot.tasks.isEmpty, "Closing a log does not discard usage or create active tasks")
    let unchangedDate = try FileManager.default.attributesOfItem(atPath: reader.historyIndexURL!.path)[.modificationDate] as! Date
    try check(unchangedDate == indexDate, "An unchanged refresh does not write the index")

    let restarted = CodexMetricsFileReader(homeURL: home)
    snapshot = restarted.read(paths: [], active: [:], now: now.addingTimeInterval(32))
    try check(snapshot.today.outputTokens == 80 && snapshot.tasks.isEmpty, "Restart restores closed cross-day usage from the path index")
    try append(try usage("today", output: 80, at: now.addingTimeInterval(-1)), to: resumed, modified: now.addingTimeInterval(33))
    try append(try usage("next", output: 40, at: now.addingTimeInterval(34)), to: resumed, modified: now.addingTimeInterval(34))
    snapshot = restarted.read(paths: [resumed.path], active: [:], now: now.addingTimeInterval(35))
    try check(snapshot.today.outputTokens == 120 && snapshot.today.requestCount == 2, "Appends and replayed shared response IDs count once")

    let older = calendar.date(byAdding: .day, value: -20, to: today)!
    let rangeHome = temporary.appendingPathComponent("usage-ranges")
    let dayOne = calendar.date(byAdding: .day, value: -6, to: today)!
    var records = try line("session_meta", ["id": "old-thread"], at: older)
    records.append(try line("turn_context", ["model": "gpt-6.1-terra"], at: older))
    records.append(try usage("outside", output: 999, at: dayOne.addingTimeInterval(-3)))
    func response(_ id: String, _ input: Int, _ cached: Int?, _ seconds: Double, at end: Date) throws -> Data {
        var counts = ["input_tokens": input, "output_tokens": input / 10]
        counts["cached_input_tokens"] = cached
        let start = try line("event_msg", ["type": "task_started"], at: end.addingTimeInterval(-seconds))
        return try start + line("token_usage_record", ["response_id": id, "usage": counts], at: end)
    }
    records.append(try response("first", 300, 120, 2, at: dayOne))
    let prior = try response("prior", 100, 60, 4, at: yesterday)
    records.append(prior)
    records.append(try response("current", 50, 0, 9, at: today))
    let rangeFile = try makeLog(home: rangeHome, day: older, name: "resumed", data: records, modified: now)
    _ = try makeLog(home: rangeHome, day: yesterday, name: "copy", data: prior, modified: yesterday)
    try usage("ignored", output: 500, at: yesterday).write(to: rangeFile.appendingPathExtension("zst"))
    let live = CodexMetricsFileReader(homeURL: rangeHome)
    let todayOnly = CodexUsagePeriod(.today, now: now)
    let priorDay = CodexUsagePeriod(.yesterday, now: now)
    let week = CodexUsagePeriod(.week, now: now)
    var current = live.read(paths: [rangeFile.path], active: [:], now: now)
    var totals = CodexUsageHistory()
    try check(totals.total(for: todayOnly, snapshot: current)?.requestCount == 1 && totals.total(for: priorDay, snapshot: current) == nil,
              "Today needs no archive scan, and an unloaded day is not zero usage")
    totals = try await totals.loading(priorDay, home: rangeHome, prices: .bundled)
    let priorOnly = totals.total(for: priorDay, snapshot: current)
    try check(priorOnly?.inputTokens == 100 && priorOnly?.averageResponseSeconds == 4 && priorOnly?.requestCount == 1,
              "Yesterday includes its midnight, not today's; copied responses and compressed files are excluded")
    totals = try await totals.loading(week, home: rangeHome, prices: .bundled)
    try append(try response("new", 50, nil, 17, at: now), to: rangeFile, modified: now.addingTimeInterval(1))
    current = live.read(paths: [rangeFile.path], active: [:], now: now.addingTimeInterval(1))
    let weekly = totals.total(for: week, snapshot: current)
    try check(weekly?.requestCount == 4 && weekly?.inputTokens == 500 && weekly?.outputTokens == 50 && weekly?.averageResponseSeconds == 8
              && weekly?.cacheHitRatio == 0.4 && abs((weekly?.costUSD ?? 0) - 0.000579) < 1e-9 && totals.total(for: priorDay, snapshot: current) == priorOnly,
              "Seven local days include live appends, sum per-request prices, and weight time and cache by their own denominators")
    let nextDay = CodexUsagePeriod(.yesterday, now: calendar.date(byAdding: .day, value: 1, to: now)!)
    totals = try await totals.loading(nextDay, home: rangeHome, prices: .bundled)
    try check(totals.total(for: nextDay, snapshot: current) == current.today, "After midnight the finished day is read once, without replaying live totals")

    // Models the journal forwarding an old file changed entirely while the proxy was stopped.
    var offlineData = try line("session_meta", ["id": "offline", "model_provider": "openai"], at: older)
    offlineData.append(try usage("offline", output: 30, at: now.addingTimeInterval(40)))
    let offline = try makeLog(home: home, day: older, name: "offline", data: offlineData, modified: now.addingTimeInterval(40))
    snapshot = restarted.read(paths: [offline.path], active: [:], now: now.addingTimeInterval(80))
    try check(snapshot.today.outputTokens == 150 && snapshot.tasks.isEmpty, "Journal-discovered offline writes contribute usage without implying activity")
    let offlineRestart = CodexMetricsFileReader(homeURL: home)
    snapshot = offlineRestart.read(paths: [], active: [:], now: now.addingTimeInterval(81))
    try check(snapshot.today.outputTokens == 150, "An offline-discovered path is indexed for future restarts")

    let outside = temporary.appendingPathComponent("rollout-outside.jsonl")
    try usage("outside", output: 500, at: now).write(to: outside)
    var alteredIndex = try JSONSerialization.jsonObject(with: Data(contentsOf: restarted.historyIndexURL!)) as! [String: Any]
    var indexedPaths = alteredIndex["paths"] as! [String: Any]
    indexedPaths[outside.path] = today.timeIntervalSinceReferenceDate
    alteredIndex["paths"] = indexedPaths
    try JSONSerialization.data(withJSONObject: alteredIndex).write(to: restarted.historyIndexURL!)
    snapshot = CodexMetricsFileReader(homeURL: home).read(paths: [], active: [:], now: now.addingTimeInterval(81))
    try check(snapshot.today.outputTokens == 150, "Persisted index paths outside this CODEX_HOME sessions tree are not read")

    let partial = try usage("partial", output: 7, at: now.addingTimeInterval(82))
    try append(Data(partial.dropLast()), to: offline, modified: now.addingTimeInterval(82))
    snapshot = offlineRestart.read(paths: [offline.path], active: [:], now: now.addingTimeInterval(83))
    try check(snapshot.today.outputTokens == 150, "Incomplete JSONL is not committed")
    try append(Data([10]), to: offline, modified: now.addingTimeInterval(84))
    snapshot = offlineRestart.read(paths: [offline.path], active: [:], now: now.addingTimeInterval(85))
    try check(snapshot.today.outputTokens == 157, "Completing a partial line commits exactly once")
    _ = offlineRestart.read(paths: [], active: [:], now: now.addingTimeInterval(800))
    snapshot = offlineRestart.read(paths: [resumed.path], active: [resumed.path: true], now: now.addingTimeInterval(801))
    try check(snapshot.today.outputTokens == 157 && snapshot.tasks.first?.model == "gpt-6.1-terra", "A pruned closed session rehydrates context without double-counting usage")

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
    try check(snapshot.today.outputTokens == 7, "Equal-length rewrites are detected; already observed usage remains deduplicated")
    try Data().write(to: rewritten)
    _ = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(3))
    try append(try usage("c", output: 3, at: now.addingTimeInterval(4)), to: rewritten, modified: now.addingTimeInterval(4))
    snapshot = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(5))
    try check(snapshot.today.outputTokens == 10, "A truncated log can grow again without losing the new record")
    let writer = try FileHandle(forWritingTo: rewritten)
    try writer.truncate(atOffset: 0)
    try writer.write(contentsOf: usage("rewrite-longer-than-last-record", output: 11, at: now.addingTimeInterval(6)))
    try writer.close()
    snapshot = rewrites.read(paths: [rewritten.path], active: [:], now: now.addingTimeInterval(7))
    try check(snapshot.today.outputTokens == 21, "An in-place replacement larger than the previous observation is read from its start")

    let alignedHome = temporary.appendingPathComponent("aligned-rewrite-home")
    let alignedFile = try makeLog(home: alignedHome, day: today, name: "aligned", data: first, modified: now)
    let alignedReader = CodexMetricsFileReader(homeURL: alignedHome)
    _ = alignedReader.read(paths: [alignedFile.path], active: [:], now: now)
    let alignedWriter = try FileHandle(forWritingTo: alignedFile)
    try alignedWriter.truncate(atOffset: 0)
    try alignedWriter.write(contentsOf: second + usage("c", output: 2, at: now))
    try alignedWriter.close()
    snapshot = alignedReader.read(paths: [alignedFile.path], active: [:], now: now.addingTimeInterval(1))
    try check(snapshot.today.requestCount == 3 && snapshot.today.outputTokens == 9 && snapshot.today.inputTokens == 18,
              "A larger same-inode rewrite is re-read even when its first new record ends exactly at the old cursor")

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
    try check(snapshot.today.outputTokens == 15 && snapshot.today.inputTokens == 50, "Cross-midnight legacy totals retain their previous-day baseline")
    snapshot = CodexMetricsFileReader(homeURL: boundaryHome).read(paths: [], active: [:], now: today.addingTimeInterval(4))
    try check(snapshot.today.outputTokens == 15 && snapshot.tasks.isEmpty, "A restart reconstructs a midnight delta without yesterday's cumulative total")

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
    try check(snapshot.today.requestCount == 0 && snapshot.history.first(where: { $0.sampleCount > 0 })?.slowdownRatio == 0.5,
              "A cold start just after midnight keeps the comparison baseline but excludes yesterday's bill")

    let discoveryHome = temporary.appendingPathComponent("discovery-home")
    let discoverable = try makeLog(home: discoveryHome, day: older, name: "unseen", data: try usage("unseen", output: 19, at: now), modified: now)
    let discovery = CodexMetricsFileReader(homeURL: discoveryHome)
    snapshot = discovery.read(paths: [], active: [:], now: now)
    try check(snapshot.today.outputTokens == 19, "First-install bounded metadata discovery finds recently modified historical files")
    try discovery.clearHistoryIndex()
    try check(!FileManager.default.fileExists(atPath: discovery.historyIndexURL!.path) && FileManager.default.fileExists(atPath: discoverable.path), "Clearing the index preserves source sessions")
    snapshot = discovery.read(paths: [], active: [:], now: now.addingTimeInterval(1))
    try check(snapshot.today.outputTokens == 19 && FileManager.default.fileExists(atPath: discovery.historyIndexURL!.path), "Rebuilding recreates the index without duplicating same-day usage")
    let blocked = CodexMetricsFileReader(homeURL: temporary.appendingPathComponent("blocked-index"))
    let conflictingFile = blocked.historyIndexURL!.appendingPathComponent("unrelated")
    try FileManager.default.createDirectory(at: blocked.historyIndexURL!, withIntermediateDirectories: true)
    try Data([1]).write(to: conflictingFile)
    let usable = blocked.read(paths: [discoverable.path], active: [:], now: now)
    try check(usable.today.outputTokens == 19 && blocked.indexWriteFailed, "Index failure cannot block valid usage")
    try check((try? blocked.clearHistoryIndex()) == nil && FileManager.default.fileExists(atPath: conflictingFile.path), "Rebuilding the index must never delete a directory at the configured path")
    let titleHome = temporary.appendingPathComponent("title-home")
    var titledData = try line("session_meta", ["id": "named-root", "cwd": "/synthetic/workspace"], at: now)
    titledData.append(try line("event_msg", ["type": "task_started"], at: now))
    let titledLog = try makeLog(home: titleHome, day: today, name: "titled", data: titledData, modified: now)
    let titlesFile = titleHome.appendingPathComponent("session_index.jsonl")
    func titleLine(_ id: String, _ title: String) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: ["id": id, "thread_name": title, "updated_at": "synthetic"])
        data.append(10)
        return data
    }
    var titleData = try titleLine("named-root", "Original title")
    titleData.append(Data("invalid-json\n".utf8))
    titleData.append(try titleLine("named-root", "  Latest   task title  "))
    try titleData.write(to: titlesFile)
    let titles = CodexMetricsFileReader(homeURL: titleHome)
    snapshot = titles.read(paths: [titledLog.path], active: [titledLog.path: true], now: now)
    try check(snapshot.tasks.first?.displayTitle == "Latest task title", "The local index supplies the latest title without reading message bodies")
    snapshot = titles.engine.snapshot(active: [titledLog.path: true], now: now.addingTimeInterval(1))
    try check(snapshot.tasks.first?.displayTitle == "Latest task title", "Clock-only speed updates preserve the session title")
    let titleCache = String(decoding: try Data(contentsOf: titles.historyIndexURL!), as: UTF8.self)
    try check(!titleCache.contains("Latest task title") && !titleCache.contains("thread_name"), "Titles are not persisted into the history cache")
    try titleLine("named-root", "Renamed task").write(to: titlesFile)
    snapshot = titles.read(paths: [], active: [titledLog.path: true], now: now.addingTimeInterval(31))
    try check(snapshot.tasks.first?.displayTitle == "Renamed task", "A changed title index refreshes on the existing discovery cadence")
    try Data("broken-index\n".utf8).write(to: titlesFile)
    snapshot = titles.read(paths: [], active: [titledLog.path: true], now: now.addingTimeInterval(62))
    try check(snapshot.tasks.first?.displayTitle == "workspace · med-root", "A damaged title index leaves metrics and a useful fallback available")
    try FileManager.default.removeItem(at: titlesFile)
    snapshot = titles.read(paths: [], active: [titledLog.path: true], now: now.addingTimeInterval(93))
    try check(snapshot.tasks.first?.displayTitle == "workspace · med-root", "An absent title index does not block metrics")
    var childData = try line("session_meta", ["id": "named-child", "parent_thread_id": "named-root", "agent_nickname": "Named reviewer"], at: now)
    childData.append(try line("event_msg", ["type": "task_started"], at: now))
    let childLog = try makeLog(home: titleHome, day: today, name: "child", data: childData, modified: now)
    try titleLine("named-child", "Inherited root title").write(to: titlesFile)
    snapshot = titles.read(paths: [childLog.path], active: [childLog.path: true], now: now.addingTimeInterval(124))
    try check(snapshot.tasks.first?.displayTitle == "Named reviewer", "A child nickname takes precedence over its indexed inherited title")
    var image = Data(#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,"#.utf8)
    image.append(Data(repeating: 65, count: 1_100_000))
    image.append(Data("\"}]}}\n".utf8))
    try append(image, to: childLog, modified: now.addingTimeInterval(125))
    func imageContext(_ offset: Double) -> CodexImageContext? {
        titles.read(paths: [childLog.path], active: [childLog.path: true], now: now.addingTimeInterval(offset)).tasks.first?.imageContext
    }
    try check(imageContext(125) == .current, "An oversized image is detected without decoding its body")
    try append(line("event_msg", ["type": "task_started"], at: now.addingTimeInterval(126)), to: childLog, modified: now.addingTimeInterval(126))
    try check(imageContext(126) == .history, "The previous turn's image is not a new attachment")
    try append(line("compacted", [:], at: now.addingTimeInterval(127)), to: childLog, modified: now.addingTimeInterval(127))
    try check(imageContext(127) == nil, "Compaction clears stale image hints")

    let recentHome = temporary.appendingPathComponent("recent")
    var main = try line("session_meta", ["id": "root", "source": "cli"], at: now)
    for index in 1...3 {
        let start = now.addingTimeInterval(Double(index * 10))
        main.append(try line("event_msg", ["type": "task_started", "turn_id": "t\(index)"], at: start))
        let response = try usage("r\(index)", output: index, at: start.addingTimeInterval(1))
        main.append(response)
        main.append(response)
        main.append(try line("event_msg", ["type": "task_complete", "turn_id": "t\(index)"], at: start.addingTimeInterval(2)))
    }
    main.append(try line("event_msg", ["type": "task_started", "turn_id": "next"], at: now.addingTimeInterval(33)))
    let mainLog = try makeLog(home: recentHome, day: today, name: "a", data: main, modified: now.addingTimeInterval(33))
    var other = try line("session_meta", ["id": "second"], at: now)
    other.append(try line("event_msg", ["type": "task_started", "turn_id": "other"], at: now.addingTimeInterval(19)))
    other.append(try line("event_msg", ["type": "task_complete", "turn_id": "other"], at: now.addingTimeInterval(25)))
    _ = try makeLog(home: recentHome, day: today, name: "b", data: other, modified: now.addingTimeInterval(25))
    var child = try line("session_meta", ["id": "child", "parent_thread_id": "root"], at: now)
    child.append(try line("event_msg", ["type": "task_started", "turn_id": "child"], at: now.addingTimeInterval(32)))
    child.append(try line("event_msg", ["type": "task_complete", "turn_id": "child"], at: now.addingTimeInterval(33)))
    _ = try makeLog(home: recentHome, day: today, name: "c", data: child, modified: now.addingTimeInterval(33))
    let recent = CodexMetricsFileReader(homeURL: recentHome)
    snapshot = recent.read(paths: [mainLog.path], active: [mainLog.path: true], now: now.addingTimeInterval(35))
    try check(snapshot.activeTasks.map(\.turnID) == ["next"] && snapshot.recentCompleted.map(\.turnID) == ["t3", "other", "t2"]
              && snapshot.recentCompleted.map(\.turn?.outputTokens) == [3, 0, 2] && snapshot.today.requestCount == 3,
              "Keep the newest three completed main turns by end time, independently of file order, children and the current turn")
    let end = now.addingTimeInterval(40)
    try titleLine("root", "CLI task").write(to: recentHome.appendingPathComponent("session_index.jsonl"))
    let large = #"{"timestamp":"\#(formatter.string(from: end))","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"\#(String(repeating: "x", count: 1_100_000))","turn_id":"next"}}"#
    try append(Data((large + "\n").utf8), to: mainLog, modified: end)
    snapshot = recent.read(paths: [mainLog.path], active: [:], now: end.addingTimeInterval(31))
    try check(snapshot.recentCompleted.map(\.turnID) == ["next", "t3", "other"] && snapshot.recentCompleted.first?.turn?.elapsedSeconds == 7
              && snapshot.recentCompleted[1].displayTitle == "CLI task",
              "A long final message and a closed owner cannot hide the final lifecycle event")
    try recent.clearHistoryIndex()
    let reread = recent.read(paths: [], active: [:], now: end.addingTimeInterval(100))
    try check(reread.recentCompleted == snapshot.recentCompleted && reread.recentCompleted.first?.displayTitle == "CLI task"
              && reread.recentCompleted.first?.isCLI == true && reread.activeTasks.isEmpty && reread.today.requestCount == 3,
              "Replaying completed turns preserves their source and title without duplicate tasks or billing")

    do {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        NSTimeZone.default = TimeZone(secondsFromGMT: 8 * 3600)!
        let midnight = Calendar.current.startOfDay(for: now)
        let localNoon = midnight.addingTimeInterval(43200)
        let zoneHome = temporary.appendingPathComponent("time-zone")
        var records = try usage("before", output: 5, at: midnight.addingTimeInterval(-1800))
        records.append(try line("turn_context", ["model": "example", "model_provider": "p"], at: localNoon.addingTimeInterval(-5)))
        records.append(try line("event_msg", ["type": "task_started"], at: localNoon.addingTimeInterval(-4)))
        records.append(try usage("after", output: 7, at: localNoon.addingTimeInterval(-1)))
        let log = try makeLog(home: zoneHome, day: localNoon, name: "zone", data: records, modified: localNoon)
        let reader = CodexMetricsFileReader(homeURL: zoneHome)
        for (hour, expected) in [(8, 7), (9, 12), (8, 7)] {
            NSTimeZone.default = TimeZone(secondsFromGMT: hour * 3600)!
            let current = reader.read(paths: [log.path], active: [:], now: localNoon)
            try check(current.today.outputTokens == expected && current.providerComparisons.first?.sampleCount == 1
                      && current.history.reduce(0, { $0 + $1.sampleCount }) == 1,
                      "Rebuild totals at the local day boundary without losing or duplicating response samples")
        }
    }
    print("Codex history tests passed")
}
