import Foundation

private extension TaskActivityReader {
    func sampleFiles(listing: String, starts: [Int32: Date], cliPIDs: Set<Int32> = []) throws -> TaskActivitySample {
        try sampleFiles(logs: taskActivityLogs(listing: listing, serverStarts: starts), starts: starts, cliPIDs: cliPIDs)
    }
}

func runTaskActivityTests() throws {
    func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw NSError(domain: "TaskActivityTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let bundle = "/Applications/ChatGPT.app"
    let executable = bundle + "/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
    let processes = " 20 10 \(executable)\n21 999 \(executable)\n22 10 /opt/homebrew/bin/codex\n23 20 \(executable)\n"
    try require(taskActivityProcesses(processList: processes, parents: [10: bundle]).desktop == [20], "Only the current app's bundled children may be inspected")
    let helper = bundle + "/Contents/Frameworks/Codex Framework.framework/Versions/158/Helpers/Codex (Aperitif).app/Contents/MacOS/Codex (Aperitif)"
    let helpers = "24 11 \(executable)\n11 10 \(helper)\n12 999 \(helper)\n25 12 \(executable)\n"
    try require(taskActivityProcesses(processList: processes + helpers, parents: [10: bundle]).desktop == [20, 24], "Recognize the bundled server behind ChatGPT’s helper, but not an unrelated helper")
    let start = ISO8601DateFormatter().date(from: "2026-11-07T10:00:00Z")!
    let newerStart = start.addingTimeInterval(20)
    let pathA = "/home/.codex/sessions/rollout-a.jsonl"
    let pathB = "/home/.codex/sessions/rollout-b.jsonl"
    let shared = "/home/.codex/sessions/rollout-shared.jsonl"
    let listing = "p20\nn\(pathA)\nn\(shared)\np21\nn\(pathB)\nn\(shared)\np999\nn/home/.codex/sessions/rollout-unrelated.jsonl\n"
    let logs = taskActivityLogs(listing: listing, serverStarts: [20: start, 21: newerStart])
    let boundaries = logs.mapValues(\.start)
    try require(logs[shared]?.servers.count == 2, "Shared logs retain both live owners")
    try require(boundaries[pathA] == start && boundaries[pathB] == newerStart && boundaries.count == 3, "Rollouts must keep their process ownership")
    try require(boundaries[shared] == newerStart, "Shared logs use the newer process boundary")

    func line(_ type: String, id: String = "turn-a", at: String = "2026-11-07T10:00:10.000Z") -> String {
        "{\"timestamp\":\"\(at)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"\(type)\",\"turn_id\":\"\(id)\"}}\n"
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("task-lifecycle-tests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("rollout.jsonl")
    func restore(_ text: String, boundary: Date? = nil) throws -> (state: TaskLifecycle, offset: UInt64) {
        let data = Data(text.utf8)
        try data.write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try restoreTaskLifecycle(handle: handle, size: UInt64(data.count), notBefore: boundary ?? start)
    }
    let wholeSeconds = line("task_started", at: "2026-11-07T10:00:10Z") + line("task_complete", at: "2026-11-07T10:00:11Z")
    try require(try restore(wholeSeconds).state == .finished, "Whole-second timestamps must not leave a completed task uncertain")
    let withOffset = line("task_started", at: "2026-11-07T18:00:10.123456+08:00") + line("task_complete", at: "2026-11-07T10:00:11.123456789Z")
    try require(try restore(withOffset).state == .finished, "CLI timestamps can include offsets and fractional seconds")
    let filler = "{\"type\":\"response_item\",\"payload\":\"" + String(repeating: "x", count: 180000) + "\"}\n"
    let large = line("task_started") + String(repeating: filler, count: 8)
    let restored = try restore(large)
    try require(restored.state == .running("turn-a") && restored.offset == UInt64(large.utf8.count), "Restore a task start far beyond 64 KiB without a recent-activity timeout")
    let partial = line("task_complete")
    let half = String(partial.prefix(partial.count / 2))
    let pending = try restore(large + half)
    try require(pending.state == .running("turn-a") && pending.offset == restored.offset, "Incomplete trailing completion must not end a task")
    try require(try restore(line("task_started"), boundary: newerStart).state == .unknown, "Ignore pre-restart task starts")
    try require(try restore(line("task_started", id: "")).state == .unknown, "Missing task identity cannot establish a lifecycle")
    for ending in ["task_complete", "turn_aborted"] {
        let result = try restore(large + line(ending) + line("token_count"))
        try require(result.state == .finished, "Explicit completion/abort must survive delayed token events")
    }
    try require(try restore(line("task_complete") + line("task_started", id: "turn-b")).state == .running("turn-b"), "The newest task lifecycle wins")
    try require(try restore("{broken}\n").state == .unknown, "Malformed records remain unknown")

    let crossed = line("task_started", id: "turn-b") + line("task_complete", id: "turn-a")
    try require(try restore(crossed).state == .uncertain("turn-b"), "Restoring must not finish B from an unrelated A completion")
    try require(try restore(crossed + line("turn_aborted", id: "turn-b")).state == .finished, "Matching completion resolves a restored turn")
    let splitRecord = line("task_started") + filler
    let incomplete = try restore(String(splitRecord.dropLast()))
    try require(incomplete.state == .running("turn-a") && incomplete.offset == UInt64(line("task_started").utf8.count), "Partial text spanning several blocks must remain uncommitted")
    let chunked = splitRecord + partial
    try Data(chunked.utf8).write(to: file)
    let chunkHandle = try FileHandle(forReadingFrom: file)
    defer { try? chunkHandle.close() }
    let chunkResult = try advanceTaskLifecycle(handle: chunkHandle, from: incomplete.offset, to: UInt64(chunked.utf8.count), state: incomplete.state, notBefore: start)
    try require(chunkResult.state == .finished && chunkResult.offset == UInt64(chunked.utf8.count), "A completed long record cannot hide the next lifecycle event")

    let huge = String(repeating: "a", count: 1_048_576) + "\\\"text\\\\"
    let noisy = "{\"type\":\"response_item\",\"payload\":{\"output\":\"\(huge)\"}}\n"
    try require(try restore(line("task_started") + noisy).state == .running("turn-a"), "Large tool output must not obscure the task start")
    let final = "{\"timestamp\":\"2026-11-07T10:00:13Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"last_agent_message\":\"\(huge)\",\"turn_id\":\"turn-a\"}}\n"
    let giant = line("task_started") + final
    let previous = try restore(giant)
    try require(previous.state == .finished, "A large final message still carries its task completion")
    let giantHandle = try FileHandle(forReadingFrom: file)
    defer { try? giantHandle.close() }
    let giantResult = try advanceTaskLifecycle(handle: giantHandle, from: 0, to: previous.offset, state: .unknown, notBefore: start)
    try require(giantResult.state == .finished && giantResult.offset == previous.offset, "Live and restored lifecycle agree across long escaped strings")

    let increment = line("task_complete") + line("task_started", id: "turn-b")
    let combined = large + increment
    try Data(combined.utf8).write(to: file)
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let advanced = try advanceTaskLifecycle(handle: handle, from: restored.offset, to: UInt64(combined.utf8.count), state: restored.state, notBefore: start)
    try require(advanced.state == .running("turn-b") && advanced.offset == UInt64(combined.utf8.count), "Incremental reads must process completion and subsequent start in order")
    var state = TaskLifecycle.running("turn-b")
    state.apply(.ignored)
    try require(state == .running("turn-b"), "Silence and unrelated events never finish a task")
    state.apply(.ended("wrong-turn"))
    try require(state == .uncertain("turn-b"), "An unrelated completion cannot release an observed running task")
    state.apply(.invalid)
    try require(state == .uncertain("turn-b"), "Read/parse uncertainty preserves the unresolved task")
    state.apply(.ended("also-wrong"))
    try require(state == .uncertain("turn-b"), "Uncertainty must preserve turn identity until a matching completion")
    state.apply(.ended("turn-b"))
    try require(state == .finished, "A matching explicit completion resolves the uncertain task")
    state.apply(.started("turn-c")); state.apply(.ended("turn-c"))
    try require(state == .finished, "A new complete lifecycle resolves uncertainty")
    let sessions = directory.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let closedLog = sessions.appendingPathComponent("rollout-closed.jsonl")
    let openListing = "p20\nn\(closedLog.path)\n"
    for ending in ["task_complete", "turn_aborted"] {
        let reader = TaskActivityReader()
        try Data(line("task_started").utf8).write(to: closedLog)
        try require(try reader.sampleFiles(listing: openListing, starts: [20: start]).state == .active, "The initial open log establishes the running task")
        let writer = try FileHandle(forWritingTo: closedLog)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data((line(ending) + line("task_started", id: "unrelated-new-task")).utf8))
        try writer.close()
        let closedSample = try reader.sampleFiles(listing: "", starts: [20: start])
        try require(closedSample.state == .finished && closedSample.activeCount == 0, "Completion written just before FD closure must reach the final sample and release wake protection")
    }
    let incremental = TaskActivityReader()
    let incompleteEnd = line("task_complete").dropLast()
    try Data((line("task_started") + incompleteEnd).utf8).write(to: closedLog)
    for _ in 0..<2 {
        try require(try incremental.sampleFiles(listing: openListing, starts: [20: start]).state == .active, "A cached partial end must not release wake protection")
    }
    let tail = try FileHandle(forWritingTo: closedLog)
    try tail.seekToEnd()
    try tail.write(contentsOf: Data([10]))
    try tail.close()
    try require(try incremental.sampleFiles(listing: openListing, starts: [20: start]).state == .finished, "The completed final line must invalidate the cached stamp")
    try Data(line("task_started", id: "turn-c").utf8).write(to: closedLog, options: .atomic)
    let changedOwner = "p21\nn\(closedLog.path)\n"
    _ = try incremental.sampleFiles(listing: openListing, starts: [20: start])
    let moved = try incremental.sampleFiles(listing: changedOwner, starts: [20: start, 21: start], cliPIDs: [21])
    try require(moved.cliActiveCount == 1 && moved.runningTurns == ["turn-c"], "The same unchanged log can change owners")

    let hidden = sessions.appendingPathComponent("temporarily-unavailable")
    try FileManager.default.moveItem(at: closedLog, to: hidden)
    try require(try incremental.sampleFiles(listing: changedOwner, starts: [21: start]).state == .unknown, "A missing file cannot prove completion")
    try require(!incremental.hasChangedLog([closedLog.path]), "An unchanged unreadable file must not repeatedly schedule work")
    let finalWriter = try FileHandle(forWritingTo: hidden)
    try finalWriter.seekToEnd()
    try finalWriter.write(contentsOf: Data(line("task_complete", id: "turn-c").utf8))
    try finalWriter.close()
    try FileManager.default.moveItem(at: hidden, to: closedLog)
    try require(incremental.hasChangedLog([closedLog.path]), "Fallback polling must detect recovery from unreadability")
    try require(try incremental.sampleFiles(listing: "", starts: [21: start]).state == .finished, "Recover the matching completion after a transient read failure and closure")

    let uncertainReader = TaskActivityReader()
    try Data(line("task_started").utf8).write(to: closedLog)
    _ = try uncertainReader.sampleFiles(listing: openListing, starts: [20: start])
    try require(try uncertainReader.sampleFiles(listing: "", starts: [20: start]).state == .unknown, "Closing a log without a matching completion must preserve uncertainty")
    let rewriteReader = TaskActivityReader()
    _ = try rewriteReader.sampleFiles(listing: openListing, starts: [20: start])
    let rewrite = try FileHandle(forWritingTo: closedLog)
    try rewrite.truncate(atOffset: 0)
    try rewrite.write(contentsOf: Data(line("task_started", id: "different-longer-turn").utf8))
    try rewrite.close()
    let replaced = try rewriteReader.sampleFiles(listing: openListing, starts: [20: start])
    try require(replaced.runningTurns == ["different-longer-turn"], "A truncate and regrow between observations must not continue from inside the replacement event")
    let beforeRename = try CodexLogStamp(path: closedLog.path)
    try Data(line("task_started").utf8).write(to: closedLog, options: .atomic)
    do {
        let handle = try beforeRename.openLog(closedLog.path)
        try handle.close()
        try require(false, "An old stamp must not be used to parse a file replaced before open")
    } catch is CocoaError { }
    let cliProcesses = "10 1 /Applications/ChatGPT.app/Contents/MacOS/ChatGPT\n20 10 \(executable)\n30 20 /some/helper\n31 30 \(executable)\n40 400 /usr/local/vendor/bin/codex\n41 1 /custom/.codex/packages/app-server-daemon/releases/0.166/bin/codex\n42 400 /usr/local/bin/node\n43 400 /some/codex-helper\n44 1 \(executable)\n45 30 /external/bin/codex\n"
    try require(taskActivityProcesses(processList: cliProcesses, parents: [:]).cli == [40, 41, 45], "Independent CLI, including one launched by desktop tools, and reparented managed daemon are included; bundled app-servers and wrappers are excluded")
    let cliLog = sessions.appendingPathComponent("rollout-cli.jsonl")
    let desktopLog = sessions.appendingPathComponent("rollout-desktop.jsonl")
    let cliReader = TaskActivityReader()
    let idleCLI = try cliReader.sampleFiles(listing: "p40\n", starts: [40: start], cliPIDs: [40])
    try require(idleCLI.activeCount == 0 && idleCLI.cliProcessCount == 1, "A running CLI without a task must not acquire wake protection")
    try Data(line("task_started", id: "cli-turn").utf8).write(to: cliLog)
    let cliListing = "p40\nn\(cliLog.path)\n"
    let cliActive = try cliReader.sampleFiles(listing: cliListing, starts: [40: start], cliPIDs: [40])
    try require(cliActive.state == .active && cliActive.cliActiveCount == 1 && cliActive.activeCount == 1, "CLI-only tasks work without a desktop application")
    try Data((line("task_started", id: "cli-turn") + line("task_complete", id: "cli-turn")).utf8).write(to: cliLog)
    let waitingCLI = try cliReader.sampleFiles(listing: cliListing, starts: [40: start], cliPIDs: [40])
    try require(waitingCLI.state == .finished && waitingCLI.cliActiveCount == 0 && waitingCLI.cliProcessCount == 1, "Completion releases protection even while CLI/daemon stays alive waiting for input")
    let missingLog = sessions.appendingPathComponent("rollout-missing.jsonl")
    let unreadableListing = cliListing + "p20\nn\(missingLog.path)\n"
    try require(try cliReader.sampleFiles(listing: unreadableListing, starts: [20: start, 40: start], cliPIDs: [40]).state == .unknown, "An unreadable concurrent log cannot establish that all observed tasks have finished")
    try Data(line("task_started", id: "desktop-turn").utf8).write(to: missingLog)
    try require(try cliReader.sampleFiles(listing: unreadableListing, starts: [20: start, 40: start], cliPIDs: [40]).state == .active, "A later successful read discovers the concurrent task")
    _ = try cliReader.sampleFiles(listing: cliListing, starts: [40: start], cliPIDs: [40])
    try Data(line("task_started", id: "cli-turn-b").utf8).write(to: cliLog)
    try Data(line("task_started", id: "desktop-turn").utf8).write(to: desktopLog)
    let mixedListing = cliListing + "p20\nn\(desktopLog.path)\n"
    let mixed = try cliReader.sampleFiles(listing: mixedListing, starts: [20: start, 40: start], cliPIDs: [40])
    try require(mixed.activeCount == 2 && mixed.cliActiveCount == 1 && mixed.runningTurns == ["desktop-turn", "cli-turn-b"], "Desktop and CLI tasks aggregate without double counting")
    try require(mixed.waitOwners[desktopLog.path] == CodexWaitOwner(pid: 20, started: start, shared: false), "Separate processes do not share upload counters")
    let sameProcess = try TaskActivityReader().sampleFiles(listing: "p20\nn\(cliLog.path)\nn\(desktopLog.path)\n", starts: [20: start])
    try require(sameProcess.waitOwners.count == 2 && sameProcess.waitOwners.values.allSatisfy(\.shared), "Parallel turns on one process must not claim its rate as their own")
    try Data((line("task_started", id: "desktop-turn") + line("task_complete", id: "desktop-turn")).utf8).write(to: desktopLog)
    let desktopDone = try cliReader.sampleFiles(listing: mixedListing, starts: [20: start, 40: start], cliPIDs: [40])
    try require(desktopDone.state == .active && desktopDone.cliActiveCount == 1 && desktopDone.runningTurns == ["cli-turn-b"] && desktopDone.activeServers == cliActive.activeServers, "Desktop completion must not release a still-running CLI task")
    let cliExited = try cliReader.sampleFiles(listing: "p20\nn\(desktopLog.path)\n", starts: [20: start])
    try require(cliExited.activeCount == 0 && cliExited.liveServers.count == 1, "Exited CLI owners must not leave stale running tasks")
    let reused = try cliReader.sampleFiles(listing: cliListing, starts: [40: newerStart], cliPIDs: [40])
    try require(reused.activeCount == 0, "Reused CLI PID or resumed old log cannot inherit an earlier unfinished task")
    let resumeLog = sessions.appendingPathComponent("rollout-resume.jsonl")
    let resumeReader = TaskActivityReader()
    let resumeListing = "p20\nn\(resumeLog.path)\n"
    try Data((line("task_started") + line("task_complete")).utf8).write(to: resumeLog)
    let finished = try resumeReader.sampleFiles(listing: resumeListing, starts: [20: start])
    try require(finished.activeLogs.isEmpty && finished.logPaths.contains(resumeLog.path), "Finished logs remain discoverable without a per-file watcher")
    try require(!resumeReader.hasChangedLog([resumeLog.path]), "Duplicate file events must not schedule another unchanged sample")
    let resumeWriter = try FileHandle(forWritingTo: resumeLog)
    defer { try? resumeWriter.close() }
    try resumeWriter.seekToEnd()
    try resumeWriter.write(contentsOf: Data(line("task_started", id: "resumed-turn").utf8))
    try require(resumeReader.hasChangedLog([resumeLog.path]), "Detect resumed writes even when Codex holds its writer open")
    let resumedSample = try resumeReader.sampleFiles(listing: resumeListing, starts: [20: start])
    try require(resumedSample.runningTurns == ["resumed-turn"] && Set(resumedSample.activeLogs.keys) == [resumeLog.path], "Resumed tasks reacquire active watching and wake ownership")
    try require(!resumeReader.hasChangedLog([resumeLog.path]), "A duplicate file event is consumed once")
    try resumeWriter.write(contentsOf: Data(line("task_complete", id: "resumed-turn").utf8))
    let resumedDone = try resumeReader.sampleFiles(listing: resumeListing, starts: [20: start])
    try require(resumedDone.activeLogs.isEmpty && resumedDone.state == .finished && resumedDone.changedLogs == [resumeLog.path], "Finishing releases the watcher without omitting the last metrics update")
    let alignedLog = sessions.appendingPathComponent("rollout-aligned.jsonl")
    let alignedListing = "p20\nn\(alignedLog.path)\n"
    let alignedReader = TaskActivityReader()
    let oldStart = line("task_started", id: "turn-a")
    let newStart = line("task_started", id: "turn-b")
    try require(oldStart.utf8.count == newStart.utf8.count, "Aligned rewrite fixture preserves the first record length")
    try Data(oldStart.utf8).write(to: alignedLog)
    _ = try alignedReader.sampleFiles(listing: alignedListing, starts: [20: start])
    let alignedWriter = try FileHandle(forWritingTo: alignedLog)
    try alignedWriter.truncate(atOffset: 0)
    try alignedWriter.write(contentsOf: Data((newStart + line("token_count")).utf8))
    try alignedWriter.close()
    let aligned = try alignedReader.sampleFiles(listing: alignedListing, starts: [20: start])
    try require(aligned.runningTurns == ["turn-b"], "Boundary-aligned same-inode rewrites must restore the new task instead of keeping the old one")
    let closedAligned = TaskActivityReader()
    let oldPadded = String(oldStart.dropLast()) + " \n"
    let completion = line("task_complete", id: "turn-a")
    try require(oldPadded.utf8.count == completion.utf8.count, "Closed rewrite fixture preserves its cursor boundary")
    try Data(oldPadded.utf8).write(to: alignedLog)
    _ = try closedAligned.sampleFiles(listing: alignedListing, starts: [20: start])
    let closedAlignedWriter = try FileHandle(forWritingTo: alignedLog)
    try closedAlignedWriter.truncate(atOffset: 0)
    try closedAlignedWriter.write(contentsOf: Data((completion + newStart).utf8))
    try closedAlignedWriter.close()
    let closedReplacement = try closedAligned.sampleFiles(listing: "", starts: [20: start])
    try require(closedReplacement.state == .finished && closedReplacement.runningTurns.isEmpty,
                "A rewritten closed log can resolve its old task without claiming a new task's ownership")
    let idleCadence = MonitorCadence(lightweight: true, active: false, hasLogs: false, displaysSpeed: true)
    let hiddenCadence = MonitorCadence(lightweight: true, active: true, hasLogs: true, displaysSpeed: false)
    let liveCadence = MonitorCadence(lightweight: true, active: true, hasLogs: true, displaysSpeed: true)
    try require(idleCadence.processInterval == 90 && idleCadence.logInterval == nil && !idleCadence.ticksSpeed,
                "Idle monitoring without files only needs the low-frequency process timer")
    try require(hiddenCadence.logInterval == 2 && hiddenCadence.processInterval == 30 && !hiddenCadence.ticksSpeed && liveCadence.ticksSpeed,
                "Hiding throughput stops only the speed clock, not task detection")
    let fallback = MonitorCadence(lightweight: true, active: false, hasLogs: true, displaysSpeed: false)
    try require(fallback.logInterval == 5, "Idle open logs retain lightweight checks for resumed tasks")
    let normal = MonitorCadence(lightweight: false, active: false, hasLogs: true, displaysSpeed: false)
    try require(normal.logInterval == 2 && normal.processInterval == 30, "Disabling light monitoring restores normal cadence")

    var attention = TaskAttentionNotice()
    var task = CodexTaskMetric(id: "private-session", path: "private-path", parentID: nil, isCLI: true, model: nil, provider: nil,
                               phase: .tool, outputTokensPerSecond: nil, speedEstimated: false, lastEventAt: nil, warning: nil,
                               turnID: "cli-turn-b", attention: .approval)
    var running = TaskActivitySnapshot(kind: .active, summary: "", detail: "", observedAt: nil, wakeState: .active, runningTurns: ["other"])
    func notice(_ prompts: Bool = true, _ failures: Bool = true, inactivity: Bool = false) -> String? {
        attention.receive(tasks: [task], activity: running, prompts: prompts, failures: failures, inactivity: inactivity)
    }
    try require(notice() == nil, "Historical events cannot trigger notifications")
    running.runningTurns = mixed.runningTurns
    try require(notice(false, false) == nil, "No alerts when disabled")
    try require(notice() == "1 项任务：等待审批" && notice() == nil, "Alert once without including session, log path or prompt text")
    running.wakeState = .unknown
    try require(notice() == nil, "Temporary uncertainty is not a new alert")
    running.wakeState = .active
    try require(notice() == nil, "The same prompt after temporary uncertainty must stay quiet")
    task.attention = nil
    task.consecutiveToolFailures = 2
    try require(notice() == nil, "Under threshold")
    task.consecutiveToolFailures = 3
    try require(notice(true, false) == nil && notice() != nil, "Failure alerts are independent of approval alerts")
    task.consecutiveToolFailures = 4
    try require(notice() == nil, "A single failure streak notifies only once")
    task.consecutiveToolFailures = 0
    _ = notice()
    task.consecutiveToolFailures = 3
    try require(notice() != nil, "Recovery rearms the alert")
    task.phase = .waiting
    task.consecutiveToolFailures = 0
    task.title = "private-title"
    task.turn = CodexTurnMetric(startedAt: start, elapsedSeconds: 190)
    task.phaseStartedAt = start
    task.lastEventAt = start
    try require(notice() == nil, "Quiet periods never opt the user into a notification")
    try require(notice(inactivity: true) == "1 项任务：已连续 3 分钟无新记录" && notice(inactivity: true) == nil,
                "A quiet episode notifies once without sharing the task title")
    task.lastEventAt = start.addingTimeInterval(190)
    try require(notice(inactivity: true) == nil, "New progress clears a quiet alert")
    task.turn?.elapsedSeconds = 380
    try require(notice(inactivity: true) != nil, "A later quiet episode can notify again")
    print("Task activity tests passed")
}
