import AppKit
import Combine
import Darwin
import Foundation

enum TaskActivityKind: Equatable { case notRunning, active, unknown }
enum TaskWakeState: Equatable { case notRunning, active, finished, unknown }

struct TaskActivitySnapshot: Equatable {
    let kind: TaskActivityKind
    let summary: String
    let detail: String
    let observedAt: Date?
    var activeCount: Int = 0
    var desktopActiveCount: Int = 0
    var wakeState: TaskWakeState = .unknown
    var activeServerIDs: Set<String> = []
    var liveServerIDs: Set<String>? = nil
    var runningTurns: Set<String> = []
    var uncertainTurns: Set<String> = []
}

enum TaskLifecycle: Equatable {
    case unknown
    case uncertain(String)
    case running(String)
    case finished

    var unresolvedID: String? {
        switch self {
        case .running(let id), .uncertain(let id): return id
        case .unknown, .finished: return nil
        }
    }

    mutating func apply(_ record: TaskLifecycleRecord) {
        switch record {
        case .started(let id): self = .running(id)
        case .ended(let id):
            if let current = unresolvedID, current != id { self = .uncertain(current) }
            else { self = .finished }
        case .invalid:
            self = unresolvedID.map(TaskLifecycle.uncertain) ?? .unknown
        case .ignored, .predatesProcess: break
        }
    }

}

enum TaskLifecycleRecord {
    case started(String)
    case ended(String)
    case ignored
    case predatesProcess
    case invalid

    // Decode lifecycle fields only; tool output and message bodies can be many MiB.
    private struct Event: Decodable {
        enum Keys: String, CodingKey { case timestamp, type, payload, turnID = "turn_id" }
        let timestamp: String?
        let type: String?
        let turnID: String?

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            guard (try? values.decode(String.self, forKey: .type)) == "event_msg",
                  let payload = try? values.nestedContainer(keyedBy: Keys.self, forKey: .payload) else {
                timestamp = nil
                type = nil
                turnID = nil
                return
            }
            type = try? payload.decode(String.self, forKey: .type)
            turnID = try? payload.decode(String.self, forKey: .turnID)
            timestamp = try? values.decode(String.self, forKey: .timestamp)
        }
    }

    private static let fractionalTimestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let wholeTimestamp = ISO8601DateFormatter()

    static func parse(_ line: Data, notBefore: Date) -> TaskLifecycleRecord {
        guard let event = try? JSONDecoder().decode(Event.self, from: line) else { return .invalid }
        guard let type = event.type, ["task_started", "task_complete", "turn_aborted"].contains(type) else { return .ignored }
        guard let timestamp = event.timestamp,
              let date = (timestamp.contains(".") ? fractionalTimestamp : wholeTimestamp).date(from: timestamp),
              let id = event.turnID, !id.isEmpty else { return .invalid }
        guard date >= notBefore else { return .predatesProcess }
        return type == "task_started" ? .started(id) : .ended(id)
    }
}

// Only the lifecycle metadata is retained, never messages or tool arguments.
func restoreTaskLifecycle(handle: FileHandle, size: UInt64, notBefore: Date, previous: TaskLifecycle = .unknown) throws -> (state: TaskLifecycle, offset: UInt64) {
    var position = size
    var fragments: [Data] = []
    var committed = size
    var atEnd = true
    // A finish alone cannot tell us which turn was running. Replay from the most recent start.
    var suffix: [TaskLifecycleRecord] = []
    func replay(from initial: TaskLifecycle) -> TaskLifecycle {
        var state = initial
        for record in suffix.reversed() { state.apply(record) }
        return state
    }
    while position > 0 {
        let start = position > 65536 ? position - 65536 : 0
        try handle.seek(toOffset: start)
        let bytes = try handle.read(upToCount: Int(position - start)) ?? Data()
        guard bytes.count == Int(position - start) else { throw CocoaError(.fileReadUnknown) }
        // Split each block once. A single tool result can span hundreds of blocks.
        let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        for (index, part) in lines.enumerated().reversed() {
            if index == 0 && start > 0 {
                if !atEnd { fragments.append(part) }
                continue
            }
            if atEnd {
                committed = start + UInt64(part.startIndex)
                atEnd = false
                continue
            }
            var line = part
            if !fragments.isEmpty { line.reserveCapacity(part.count + fragments.reduce(0) { $0 + $1.count }) }
            while let fragment = fragments.popLast() { line.append(fragment) }
            if line.isEmpty { continue }
            let record = TaskLifecycleRecord.parse(line, notBefore: notBefore)
            switch record {
            case .ignored: continue
            case .started(let id): return (replay(from: .running(id)), committed)
            case .ended, .invalid: suffix.append(record)
            case .predatesProcess: return (suffix.isEmpty ? .unknown : replay(from: previous), committed)
            }
        }
        position = start
    }
    return (suffix.isEmpty ? .unknown : replay(from: previous), committed)
}

func advanceTaskLifecycle(handle: FileHandle, from offset: UInt64, to size: UInt64, state: TaskLifecycle, notBefore: Date, onlyResolveCurrentTask: Bool = false) throws -> (state: TaskLifecycle, offset: UInt64) {
    try handle.seek(toOffset: offset)
    var result = state
    var position = offset
    var committed = offset
    var fragment = Data()
    while position < size {
        let length = Int(min(65536, size - position))
        let bytes = try handle.read(upToCount: length) ?? Data()
        guard bytes.count == length else { throw CocoaError(.fileReadUnknown) }
        var cursor = bytes.startIndex
        while let newline = bytes[cursor...].firstIndex(of: 10) {
            fragment.append(bytes[cursor..<newline])
            cursor = newline + 1
            committed = position + UInt64(cursor)
            if !fragment.isEmpty {
                let record = TaskLifecycleRecord.parse(fragment, notBefore: notBefore)
                if onlyResolveCurrentTask {
                    if case .ended(let id) = record, id == state.unresolvedID { result = .finished }
                } else { result.apply(record) }
                fragment.removeAll(keepingCapacity: fragment.count <= 65536)
            }
        }
        fragment.append(bytes[cursor...])
        position += UInt64(bytes.count)
    }
    if onlyResolveCurrentTask && result != .finished { result = state.unresolvedID.map(TaskLifecycle.uncertain) ?? .unknown }
    return (result, committed)
}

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

func taskActivityProcessStart(_ pid: Int32) throws -> Date {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size else { throw CocoaError(.fileReadUnknown) }
    let start = info.kp_proc.p_starttime
    return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
}

private func taskActivityArguments(_ pid: Int32) -> [String]? {
    var maximum: Int32 = 0
    var size = MemoryLayout<Int32>.size
    var maximumMIB = [CTL_KERN, KERN_ARGMAX]
    guard sysctl(&maximumMIB, 2, &maximum, &size, nil, 0) == 0, maximum > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: Int(maximum))
    size = bytes.count
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    guard bytes.withUnsafeMutableBytes({ sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
    return decodeLaunchArguments(Array(bytes.prefix(size)))
}

private func taskActivityCommand(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    timeout.cancel()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
    return String(decoding: data, as: UTF8.self)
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
    var monitoredProcessCount = 0
}

// All reader access is serialized on the monitor's utility queue.
final class TaskActivityReader: @unchecked Sendable {
    private struct FileStamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let seconds: Int
        let nanoseconds: Int

        init(_ path: String) throws {
            var info = stat()
            guard stat(path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            inode = info.st_ino
            size = UInt64(info.st_size)
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private struct ObservedFile {
        var stamp: FileStamp?
        var offset: UInt64
        var serverStart: Date
        var owners: Set<String>
        var state: TaskLifecycle
        var unreadable = false
    }
    private var files: [String: ObservedFile] = [:]

    func sample(parents: [Int32: String]) throws -> TaskActivitySample {
        let processList = try taskActivityCommand("/bin/ps", ["-U", String(getuid()), "-o", "pid=,ppid=,comm="])
        let (candidates, cliPIDs) = taskActivityProcesses(processList: processList, parents: parents)
        var servers: [Int32] = []
        for pid in candidates {
            guard let arguments = taskActivityArguments(pid) else { throw CocoaError(.fileReadUnknown) }
            if arguments.contains("app-server") { servers.append(pid) }
        }
        servers.append(contentsOf: cliPIDs.sorted())
        let starts = try Dictionary(uniqueKeysWithValues: servers.map { ($0, try taskActivityProcessStart($0)) })
        let listing = servers.isEmpty ? "" : try taskActivityCommand("/usr/sbin/lsof", ["-n", "-P", "-a", "-p", servers.map(String.init).joined(separator: ","), "-Fpn"])
        return try sampleFiles(listing: listing, starts: starts, cliPIDs: cliPIDs)
    }

    func sampleFiles(listing: String, starts: [Int32: Date], cliPIDs: Set<Int32> = []) throws -> TaskActivitySample {
        let live = Set(starts.map { taskServerID($0.key, $0.value) })
        files = files.filter { !$0.value.owners.isDisjoint(with: live) }
        guard !starts.isEmpty else { return TaskActivitySample(state: .notRunning, activeCount: 0, observedCount: 0, activeServers: [], liveServers: []) }
        let logs = taskActivityLogs(listing: listing, serverStarts: starts)
        for path in Array(files.keys) where logs[path] == nil {
            guard var previous = files[path], previous.state.unresolvedID != nil else { files.removeValue(forKey: path); continue }
            do {
                let stamp = try FileStamp(path)
                guard stamp.inode == previous.stamp?.inode, stamp.size >= previous.offset else { throw CocoaError(.fileReadUnknown) }
                if stamp == previous.stamp {
                    // Closure without an end event is uncertainty, not completion.
                    previous.state.apply(.invalid)
                    files[path] = previous
                    continue
                }
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                defer { try? handle.close() }
                // A closed log may contain the final event; it cannot establish ownership of a new task.
                let result = try advanceTaskLifecycle(handle: handle, from: previous.offset, to: stamp.size, state: previous.state, notBefore: previous.serverStart, onlyResolveCurrentTask: true)
                previous.offset = result.offset
                previous.stamp = stamp
                previous.state = result.state
                previous.unreadable = false
            } catch { previous.state.apply(.invalid); previous.unreadable = true }
            files[path] = previous
        }
        for (path, log) in logs {
            let start = log.start
            do {
                let stamp = try FileStamp(path)
                let previous = files[path]
                if var cached = previous, cached.serverStart == start, cached.stamp == stamp, !cached.unreadable {
                    if cached.owners != log.servers {
                        cached.owners = log.servers
                        files[path] = cached
                    }
                    continue
                }
                let size = stamp.size
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path, isDirectory: false))
                defer { try? handle.close() }
                let result: (state: TaskLifecycle, offset: UInt64)
                if let previous, let old = previous.stamp, old.inode == stamp.inode, previous.serverStart == start, old.size < size {
                    result = try advanceTaskLifecycle(handle: handle, from: previous.offset, to: size, state: previous.state, notBefore: start)
                } else {
                    result = try restoreTaskLifecycle(handle: handle, size: size, notBefore: start, previous: previous.flatMap { $0.serverStart == start ? $0.state : nil } ?? .unknown)
                }
                var state = result.state
                if state == .unknown, previous?.serverStart == start, let unresolved = previous?.state.unresolvedID {
                    state = .uncertain(unresolved)
                }
                files[path] = ObservedFile(stamp: stamp, offset: result.offset, serverStart: start, owners: log.servers, state: state)
            } catch {
                if var previous = files[path], previous.serverStart == start {
                    previous.state.apply(.invalid)
                    previous.unreadable = true
                    files[path] = previous
                } else {
                    files[path] = ObservedFile(stamp: nil, offset: 0, serverStart: start, owners: log.servers, state: .unknown, unreadable: true)
                }
            }
        }
        // Notifications must retain uncertain owners, but not owners whose tasks already ended.
        let pending = files.values.filter { $0.state.unresolvedID != nil }
        let active = pending.filter { if case .running = $0.state { return true }; return false }
        let uncertainTurns = Set(pending.compactMap { if case .uncertain(let id) = $0.state { return id }; return nil })
        let hasFinished = files.values.contains { $0.state == .finished }
        let hasUnreadableFile = files.values.contains { $0.unreadable }
        let state: TaskWakeState = !active.isEmpty ? .active : !uncertainTurns.isEmpty || hasUnreadableFile || !hasFinished ? .unknown : .finished
        let cliIDs = Set(starts.filter { cliPIDs.contains($0.key) }.map { taskServerID($0.key, $0.value) })
        return TaskActivitySample(state: state, activeCount: active.count, observedCount: files.count, activeServers: pending.reduce(into: Set<String>()) { $0.formUnion($1.owners.intersection(live)) }, liveServers: live,
                                  runningTurns: Set(active.compactMap { $0.state.unresolvedID }), uncertainTurns: uncertainTurns,
                                  cliActiveCount: active.filter { !$0.owners.isDisjoint(with: cliIDs) }.count, cliProcessCount: cliIDs.count, monitoredProcessCount: starts.count)
    }
}

@MainActor
final class TaskActivityMonitor: ObservableObject {
    static let shared = TaskActivityMonitor()
    @Published private(set) var snapshot = TaskActivitySnapshot(kind: .unknown, summary: "任务状态未知", detail: "尚未检查本机 Codex 任务。", observedAt: nil)
    private var timer: Timer?
    private var refreshing = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private let reader = TaskActivityReader()
    private let queue = DispatchQueue(label: "ChatGPTProxy.task-activity", qos: .utility)
    private static let coverage = "观察 ChatGPT 内置 Codex 和当前用户独立 Codex CLI 打开的任务日志；不覆盖普通聊天、远程任务或其他 CLI。等待输入不触发保活，长时间无输出不代表任务结束。"

    func start() {
        guard timer == nil else { return }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      ["com.openai.chat", "com.openai.codex"].contains(app.bundleIdentifier ?? "") else { return }
                Task { @MainActor in self?.refresh() }
            })
        }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        timer.tolerance = 1
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    func refresh() {
        guard !refreshing else { return }
        let apps = NSWorkspace.shared.runningApplications.filter {
            ["com.openai.chat", "com.openai.codex"].contains($0.bundleIdentifier ?? "") && $0.bundleURL?.lastPathComponent == "ChatGPT.app" && !$0.isTerminated
        }
        let parents = Dictionary(uniqueKeysWithValues: apps.compactMap { app in app.bundleURL.map { (app.processIdentifier, $0.path) } })
        let identities = apps.map { ($0.processIdentifier, $0.launchDate) }
        refreshing = true
        queue.async { [reader] in
            let result = autoreleasepool { Result { try reader.sample(parents: parents) } }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshing = false
                guard identities.allSatisfy({ NSRunningApplication(processIdentifier: $0.0)?.launchDate == $0.1 }) else { self.refresh(); return }
                switch result {
                case .success(let sample):
                    let desktopCount = sample.activeCount - sample.cliActiveCount
                    let summary: String
                    switch sample.state {
                    case .active: summary = "运行中 · 桌面 \(desktopCount) / CLI \(sample.cliActiveCount)"
                    case .finished: summary = "已观察任务已结束"
                    case .notRunning: summary = "未发现本机 Codex 任务进程"
                    case .unknown: summary = sample.observedCount == 0 ? "等待本机任务记录 · CLI \(sample.cliProcessCount) 个进程" : "任务状态未知"
                    }
                    self.snapshot = TaskActivitySnapshot(kind: sample.state == .active ? .active : sample.state == .notRunning ? .notRunning : .unknown, summary: summary, detail: "每 5 秒检查当前用户进程，CLI \(sample.cliProcessCount) 个，已观察 \(sample.observedCount) 个本机会话。" + Self.coverage, observedAt: Date(), activeCount: sample.activeCount, desktopActiveCount: desktopCount, wakeState: sample.state, activeServerIDs: sample.activeServers, liveServerIDs: sample.liveServers, runningTurns: sample.runningTurns, uncertainTurns: sample.uncertainTurns)
                case .failure:
                    self.snapshot = TaskActivitySnapshot(kind: .unknown, summary: "任务状态未知", detail: "无法读取当前应用的任务状态；不会将读取失败判定为任务结束。" + Self.coverage, observedAt: Date())
                }
            }
        }
    }
}
