import Darwin
import Foundation

func taskActivityProcesses(processList: String, parents: [Int32: String]) -> (desktop: [Int32], cli: Set<Int32>) {
    var launchers = parents
    var bundled: [(pid: Int32, parent: Int32, path: Substring)] = []
    var cli: Set<Int32> = []
    for line in processList.split(separator: "\n") {
        let fields = line.split(maxSplits: 2, whereSeparator: { $0.isWhitespace })
        guard fields.count == 3, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { continue }
        let path = fields[2]
        if let bundle = parents[parent], path.hasPrefix(bundle + "/Contents/Frameworks/"), path.contains("/Helpers/") {
            launchers[pid] = bundle
        }
        guard path == "codex" || path.hasSuffix("/codex") else { continue }
        if path.contains(".app/Contents/Resources/codex-cli/") {
            bundled.append((pid, parent, path))
        } else {
            cli.insert(pid)
        }
    }
    // ps can list a bundled server before its helper.
    let desktop = bundled.compactMap { row -> Int32? in
        guard let bundle = launchers[row.parent], row.path == bundle + "/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex" else { return nil }
        return row.pid
    }
    return (desktop, cli)
}

struct TaskLogOwners {
    var start: Date
    var servers: Set<String>
}

func taskActivityLogs(listing: String, serverStarts: [Int32: Date]) -> [String: TaskLogOwners] {
    var server: (id: String, start: Date)?
    var logs: [String: TaskLogOwners] = [:]
    for line in listing.split(separator: "\n") {
        if line.first == "p" {
            server = Int32(line.dropFirst()).flatMap { pid in
                serverStarts[pid].map { (taskServerID(pid, $0), $0) }
            }
        } else if line.first == "n", let server, line.hasSuffix(".jsonl") {
            let path = line.dropFirst()
            guard path.contains("/sessions/"), path.split(separator: "/").last?.hasPrefix("rollout-") == true else { continue }
            // A shared file cannot establish which server wrote it; use the newer start boundary.
            let key = String(path)
            var log = logs[key] ?? TaskLogOwners(start: server.start, servers: [])
            log.start = max(log.start, server.start)
            log.servers.insert(server.id)
            logs[key] = log
        }
    }
    return logs
}

private func taskServerID(_ pid: Int32, _ start: Date) -> String { "\(pid):\(start.timeIntervalSince1970)" }

struct TaskActivitySample {
    let state: TaskWakeState
    let activeCount: Int
    let observedCount: Int
    let activeServers: Set<String>
    let liveServers: Set<String>
    var runningTurns: Set<String> = []
    var uncertainTurns: Set<String> = []
    var cliActiveCount = 0
    var cliProcessCount = 0
    var logPaths: [String] = []
    var activeLogs: [String: Bool] = [:]
    var waitOwners: [String: CodexWaitOwner] = [:]
    var changedLogs = Set<String>()
}

// Only publish a new process snapshot after both ps and lsof succeed.
actor TaskActivitySampler {
    private let reader = TaskActivityReader()
    private var fileWatcher: CodexDirectoryWatcher?
    private var lastProcessCheck = Date.distantPast
    private var logs: [String: TaskLogOwners] = [:]
    private var starts: [Int32: Date] = [:]
    private var cliPIDs: Set<Int32> = []

    func watch(path: String, changed: @escaping @Sendable ([String]) -> Void) {
        fileWatcher = CodexDirectoryWatcher(path: path, changed: changed)
    }

    func hasChangedLog(_ paths: Set<String>) -> Bool { reader.hasChangedLog(paths) }

    func sample(parents: [Int32: String], forceProcesses: Bool) async throws -> TaskActivitySample {
        if forceProcesses || Date().timeIntervalSince(lastProcessCheck) >= 30 {
            let output = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/bin/ps"),
                                                     arguments: ["-U", String(getuid()), "-o", "pid=,ppid=,comm="], timeout: 3)
            let processes = taskActivityProcesses(processList: String(decoding: output, as: UTF8.self), parents: parents)
            var servers = processes.cli
            for pid in processes.desktop {
                guard let arguments = processArguments(pid) else { throw CocoaError(.fileReadUnknown) }
                if arguments.contains("app-server") { servers.insert(pid) }
            }
            let observed = try Dictionary(uniqueKeysWithValues: servers.map { ($0, try processStartDate($0)) })
            if servers.isEmpty {
                logs.removeAll()
            } else {
                let files = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/sbin/lsof"),
                                                        arguments: ["-n", "-P", "-a", "-p", servers.sorted().map(String.init).joined(separator: ","), "-Fpn"], timeout: 3)
                logs = taskActivityLogs(listing: String(decoding: files, as: UTF8.self), serverStarts: observed)
            }
            starts = observed
            cliPIDs = processes.cli
            lastProcessCheck = Date()
        }
        return try autoreleasepool { try reader.sampleFiles(logs: logs, starts: starts, cliPIDs: cliPIDs) }
    }
}

final class TaskActivityReader {
    private struct ObservedFile {
        var stamp: CodexLogStamp?
        var offset: UInt64
        var boundary: CodexLogBoundary?
        var serverStart: Date
        var owners: Set<String>
        var state: TaskLifecycle
        var unreadable = false
    }
    private var files: [String: ObservedFile] = [:]

    func hasChangedLog(_ paths: Set<String>) -> Bool {
        paths.contains { path in
            guard let entry = files[path] else { return false }
            let stamp = try? CodexLogStamp(path: path)
            return stamp != entry.stamp && (stamp != nil || !entry.unreadable)
        }
    }

    func sampleFiles(logs: [String: TaskLogOwners], starts: [Int32: Date], cliPIDs: Set<Int32> = []) throws -> TaskActivitySample {
        let processes = Dictionary(uniqueKeysWithValues: starts.map { (taskServerID($0.key, $0.value), $0.key) })
        let live = Set(processes.keys)
        files = files.filter { !$0.value.owners.isDisjoint(with: live) }
        guard !starts.isEmpty else { return TaskActivitySample(state: .notRunning, activeCount: 0, observedCount: 0, activeServers: [], liveServers: []) }
        var changed = Set<String>()
        for path in Array(files.keys) where logs[path] == nil {
            guard var previous = files[path], previous.state.unresolvedID != nil else { files.removeValue(forKey: path); continue }
            do {
                let stamp = try CodexLogStamp(path: path)
                guard let old = previous.stamp, stamp.identity == old.identity else { throw CocoaError(.fileReadUnknown) }
                if stamp == previous.stamp {
                    // Closure without an end event is uncertainty, not completion.
                    previous.state.apply(.invalid)
                    files[path] = previous
                    continue
                }
                let handle = try stamp.openLog(path)
                defer { try? handle.close() }
                let offset = try stamp.isAppend(to: old, at: previous.offset, boundary: previous.boundary, handle: handle) ? previous.offset : 0
                // A closed log may contain the final event; it cannot establish ownership of a new task.
                let result = try advanceTaskLifecycle(handle: handle, from: offset, to: stamp.size, state: previous.state, notBefore: previous.serverStart, onlyResolveCurrentTask: true)
                changed.insert(path)
                previous.offset = result.offset
                previous.boundary = try CodexLogBoundary(handle: handle, at: result.offset)
                previous.stamp = stamp
                previous.state = result.state
                previous.unreadable = false
            } catch { previous.state.apply(.invalid); previous.unreadable = true }
            files[path] = previous
        }
        for (path, log) in logs {
            let start = log.start
            do {
                let stamp = try CodexLogStamp(path: path)
                let previous = files[path]
                if var cached = previous, cached.serverStart == start, cached.stamp == stamp, !cached.unreadable {
                    if cached.owners != log.servers {
                        cached.owners = log.servers
                        files[path] = cached
                    }
                    continue
                }
                let size = stamp.size
                let handle = try stamp.openLog(path)
                defer { try? handle.close() }
                let result: (state: TaskLifecycle, offset: UInt64)
                if let previous, let old = previous.stamp, previous.serverStart == start,
                   try stamp.isAppend(to: old, at: previous.offset, boundary: previous.boundary, handle: handle) {
                    result = try advanceTaskLifecycle(handle: handle, from: previous.offset, to: size, state: previous.state, notBefore: start)
                } else {
                    result = try restoreTaskLifecycle(handle: handle, size: size, notBefore: start, previous: previous.flatMap { $0.serverStart == start ? $0.state : nil } ?? .unknown)
                }
                var state = result.state
                if state == .unknown, previous?.serverStart == start, let unresolved = previous?.state.unresolvedID {
                    state = .uncertain(unresolved)
                }
                changed.insert(path)
                files[path] = ObservedFile(stamp: stamp, offset: result.offset, boundary: try CodexLogBoundary(handle: handle, at: result.offset), serverStart: start, owners: log.servers, state: state)
            } catch {
                if var previous = files[path], previous.serverStart == start {
                    previous.state.apply(.invalid)
                    previous.unreadable = true
                    files[path] = previous
                } else {
                    files[path] = ObservedFile(stamp: nil, offset: 0, boundary: nil, serverStart: start, owners: log.servers, state: .unknown, unreadable: true)
                }
            }
        }
        // Notifications must retain uncertain owners, but not owners whose tasks already ended.
        let pending = files.filter { $0.value.state.unresolvedID != nil }
        let active = pending.values.filter { if case .running = $0.state { return true }; return false }
        let uncertainTurns = Set(pending.values.compactMap { if case .uncertain(let id) = $0.state { return id }; return nil })
        let hasFinished = files.values.contains { $0.state == .finished }
        let hasUnreadableFile = files.values.contains { $0.unreadable }
        let state: TaskWakeState = !active.isEmpty ? .active : !uncertainTurns.isEmpty || hasUnreadableFile || !hasFinished ? .unknown : .finished
        let cliIDs = Set(starts.filter { cliPIDs.contains($0.key) }.map { taskServerID($0.key, $0.value) })
        let activeServers = pending.values.reduce(into: Set<String>()) { $0.formUnion($1.owners.intersection(live)) }
        let counts = pending.values.flatMap(\.owners).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let owners = pending.compactMapValues { file -> CodexWaitOwner? in
            guard case .running = file.state, file.owners.count == 1, let server = file.owners.first, let pid = processes[server] else { return nil }
            return CodexWaitOwner(pid: pid, started: file.serverStart, shared: counts[server] != 1)
        }
        return TaskActivitySample(state: state, activeCount: active.count, observedCount: files.count, activeServers: activeServers, liveServers: live,
                                  runningTurns: Set(active.compactMap { $0.state.unresolvedID }), uncertainTurns: uncertainTurns,
                                  cliActiveCount: active.filter { !$0.owners.isDisjoint(with: cliIDs) }.count, cliProcessCount: cliIDs.count,
                                  logPaths: Array(files.keys),
                                  activeLogs: pending.mapValues { !$0.owners.isDisjoint(with: cliIDs) }, waitOwners: owners, changedLogs: changed)
    }
}
