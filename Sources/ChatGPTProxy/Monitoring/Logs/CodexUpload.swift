import Darwin
import Foundation

enum CodexImageContext { case current, history }

struct CodexWaitDiagnostics {
    struct Key: Hashable {
        let thread: String
        let turn: String
        let start: Date
    }

    struct Reading {
        let trace: CodexRequestTrace?
        let flows: [CodexTCPFlow]
    }

    private struct Record {
        let owner: CodexWaitOwner
        var next: Date?
        var image: CodexImageContext?
        var tracker = CodexUploadTracker()
        var trace: CodexRequestTrace?
        var upload: CodexUpload?
        var highlight: CodexUpload?
    }

    private var records = [Key: Record]()
    private var nextBatch = Date.distantPast
    var nextCheck: Date? { records.values.compactMap(\.next).min().map { max($0, nextBatch) } }

    mutating func apply(to snapshot: inout CodexSnapshot, owners: [String: CodexWaitOwner]) {
        var keep = [Key: Record]()
        func longestUpload(_ task: CodexTaskMetric) -> CodexUpload? {
            guard let turn = task.turnID, let longest = task.turn?.longestWait, longest.duration >= 30 else { return nil }
            let key = Key(thread: task.id, turn: turn, start: longest.start)
            guard var past = records[key], let upload = past.highlight, let end = longest.end, upload.date <= end else { return nil }
            past.next = nil
            past.tracker = CodexUploadTracker()
            keep[key] = past
            return upload
        }
        for index in snapshot.recentCompleted.indices {
            if let upload = longestUpload(snapshot.recentCompleted[index]) {
                snapshot.recentCompleted[index].longestWaitUpload = upload
            }
        }
        for index in snapshot.tasks.indices {
            let task = snapshot.tasks[index]
            guard let turn = task.turnID else { continue }
            if let upload = longestUpload(task) { snapshot.tasks[index].longestWaitUpload = upload }
            guard let wait = task.currentWait, task.attention == nil, task.warning == nil, let owner = owners[task.path] else { continue }
            let key = Key(thread: task.id, turn: turn, start: wait.start)
            var record = records[key].flatMap { $0.owner == owner ? $0 : nil } ?? Record(owner: owner, next: wait.start.addingTimeInterval(15))
            record.image = task.imageContext
            snapshot.tasks[index].upload = record.upload
            snapshot.tasks[index].waitUpload = record.highlight
            snapshot.tasks[index].waitTrace = record.trace
            keep[key] = record
        }
        records = keep
    }

    func due(at date: Date) -> [Key: CodexWaitOwner] {
        guard date >= nextBatch else { return [:] }
        return records.compactMapValues { ($0.next ?? .distantFuture) <= date ? $0.owner : nil }
    }

    static func read(_ due: [Key: CodexWaitOwner], at date: Date) async -> [Key: Reading] {
        let file = try? codexHomeURL().appendingPathComponent("logs_2.sqlite")
        var traces = [Key: CodexRequestTrace]()
        for key in due.keys {
            guard !Task.isCancelled else { return [:] }
            if let file {
                traces[key] = CodexRequestTrace.latest(in: file, threadID: key.thread, turnID: key.turn, from: key.start, through: date)
            }
        }
        // 失败后 Codex 可能在同一段等待内重试，旧的失败记录不能挡住后续上行。
        let owners = Set(due.compactMap { traces[$0.key]?.succeeded == true ? nil : $0.value })
        let flows = await CodexTCPFlow.sample(owners: owners)
        var result = [Key: Reading]()
        for (key, owner) in due {
            let trace = traces[key]
            result[key] = Reading(trace: trace, flows: flows[owner.pid] ?? [])
        }
        return result
    }

    mutating func record(_ readings: [Key: Reading], for due: [Key: CodexWaitOwner], at date: Date) {
        // 多个任务的等待起点不同，但每轮只启动一次按 PID 过滤的采样。
        if !readings.isEmpty { nextBatch = date.addingTimeInterval(5) }
        for (key, reading) in readings {
            guard var record = records[key], record.next != nil, record.owner == due[key] else { continue }
            if let trace = reading.trace, trace != record.trace {
                record.trace = trace
                record.tracker = CodexUploadTracker()
                if let upload = record.highlight, upload.date > trace.date { record.highlight = nil }
            }
            let received = record.trace?.succeeded == true
            record.upload = received ? nil : record.tracker.observe(reading.flows, at: date, shared: record.owner.shared, image: record.image)
            if let upload = record.upload, upload.priority >= (record.highlight?.priority ?? 0) { record.highlight = upload }
            if received { record.next = nil }
            records[key] = record
        }
    }
}

struct CodexWaitOwner: Hashable {
    let pid: Int32
    let started: Date
    let shared: Bool
}

struct CodexUpload: Equatable {
    enum Status: Equatable {
        case sending(Double)
        case queued
        case stalled(TimeInterval)
        case shared
    }
    let status: Status
    let date: Date
    let local: Bool
    let retransmitting: Bool
    let image: CodexImageContext?

    var slow: Bool {
        if case .sending(let rate) = status { return rate < 64_000 }
        return false
    }

    // 恢复后的瞬间高速发送不应覆盖先前记录到的积压。
    fileprivate var priority: Int {
        switch status {
        case .shared: return 0
        case .sending: return slow ? 3 : 1
        case .queued: return 2
        case .stalled: return 4
        }
    }
}

struct CodexUploadTracker {
    private var previous: [UInt64: CodexTCPFlow] = [:]
    private var sampledAt: Date?
    private var candidate: UInt64?
    private var stoppedAt: Date?

    mutating func observe(_ flows: [CodexTCPFlow], at date: Date, shared: Bool, image: CodexImageContext?) -> CodexUpload? {
        let interval = sampledAt.map { date.timeIntervalSince($0) } ?? 0
        defer {
            sampledAt = date
            previous = Dictionary(flows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        // 有积压时至少两次看到非空大队列；没有积压时要求连续两个间隔以上行为主。
        let matches = flows.compactMap { flow -> (flow: CodexTCPFlow, delta: Int64, queued: Bool, retries: Bool)? in
            guard (1...12).contains(interval), let old = previous[flow.id], flow.local == old.local,
                  flow.sent >= old.sent, flow.received >= old.received, flow.retries >= old.retries else { return nil }
            let delta = flow.sent - old.sent
            let backedUp = min(flow.queued, old.queued) >= 16_384
            let incoming = flow.received - old.received
            guard backedUp || (delta >= 4096 && incoming <= 4096 && incoming < delta / 8) else { return nil }
            return (flow, delta, backedUp, flow.retries > old.retries)
        }
        let prior = candidate
        candidate = matches.count == 1 ? matches[0].flow.id : nil
        if prior != candidate || matches.first?.delta != 0 { stoppedAt = nil }
        guard let match = matches.first(where: { $0.queued || $0.flow.id == prior }) else { return nil }
        if shared || matches.count > 1 {
            return CodexUpload(status: .shared, date: date, local: false, retransmitting: false, image: nil)
        }
        let status: CodexUpload.Status
        if match.delta >= 1024 {
            status = .sending(Double(match.delta) / interval)
        } else if match.delta > 0 {
            status = .queued
        } else {
            if stoppedAt == nil { stoppedAt = sampledAt }
            let seconds = date.timeIntervalSince(stoppedAt ?? date)
            status = seconds >= 30 ? .stalled(seconds) : .queued
        }
        return CodexUpload(status: status, date: date, local: match.flow.local, retransmitting: match.retries, image: image)
    }
}

struct CodexTCPFlow {
    let id: UInt64
    let queued: Int
    let sent: Int64
    let received: Int64
    let retries: Int64
    let local: Bool

    struct Socket {
        let id: UInt64
        let queued: Int
    }

    // 只读取持有当前任务日志的进程。端口用于本次匹配，跨采样靠内核连接编号避免端口复用。
    private static func sockets(_ pid: Int32) -> [UInt16: Socket] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [:] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride)
        let size = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard size > 0 else { return [:] }
        var byPort = [UInt16: Socket]()
        var ambiguous = Set<UInt16>()
        for fd in fds.prefix(Int(size) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let length = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, length) == length,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_ESTABLISHED else { continue }
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            let socket = Socket(id: tcp.tcpsi_ini.insi_gencnt, queued: Int(info.psi.soi_snd.sbi_cc))
            if byPort.updateValue(socket, forKey: port) != nil { ambiguous.insert(port) }
        }
        for port in ambiguous { byPort.removeValue(forKey: port) }
        return byPort
    }

    static func parse(_ counters: String, sockets: [Int32: [UInt16: Socket]]) -> [Int32: [CodexTCPFlow]] {
        var result = [Int32: [CodexTCPFlow]]()
        let rows = counters.split(separator: "\n")
        guard let header = rows.first else { return [:] }
        let columns = header.split(separator: ",", omittingEmptySubsequences: false)
        guard let connection = columns.firstIndex(of: ""), let state = columns.firstIndex(of: "state"), let out = columns.firstIndex(of: "bytes_out"),
              let interface = columns.firstIndex(of: "interface"), let input = columns.firstIndex(of: "bytes_in"),
              let retry = columns.firstIndex(of: "re-tx") else { return [:] }
        var pid: Int32?
        for row in rows.dropFirst() {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count > connection else { continue }
            let name = fields[connection]
            guard name.hasPrefix("tcp4 ") || name.hasPrefix("tcp6 ") else {
                pid = name.split(separator: ".").last.flatMap { Int32($0) }
                continue
            }
            guard let pid, fields.count > max(interface, state, input, out, retry), fields[state] == "Established", !fields[interface].isEmpty,
                  let end = name.firstIndex(of: "<"), let port = name[..<end].split(whereSeparator: { $0 == ":" || $0 == "." }).last.flatMap({ UInt16($0) }),
                  let socket = sockets[pid]?[port], let bytes = Int64(fields[out]), let retries = Int64(fields[retry]),
                  let received = Int64(fields[input]), bytes >= retries, retries >= 0, received >= 0 else { continue }
            // bytes_out 包含重传；lo0 只能说明数据在发往本机，不能代表公网进度。
            let flow = CodexTCPFlow(id: socket.id, queued: socket.queued, sent: bytes - retries,
                                    received: received, retries: retries, local: fields[interface] == "lo0")
            result[pid, default: []].append(flow)
        }
        return result
    }

    static func sample(owners: Set<CodexWaitOwner>) async -> [Int32: [CodexTCPFlow]] {
        var byPID = [Int32: [UInt16: Socket]]()
        for owner in owners where (try? processStartDate(owner.pid)) == owner.started {
            let connections = sockets(owner.pid)
            if !connections.isEmpty { byPID[owner.pid] = connections }
        }
        guard !byPID.isEmpty else { return [:] }
        let args = ["-n", "-m", "tcp", "-L", "1", "-x", "-J", "interface,state,bytes_in,bytes_out,re-tx"] + byPID.keys.sorted().flatMap { ["-p", String($0)] }
        guard let counters = try? await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/nettop"), arguments: args, timeout: 3) else { return [:] }
        return parse(String(decoding: counters, as: UTF8.self), sockets: byPID)
    }
}
