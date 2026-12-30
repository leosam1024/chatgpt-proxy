import Darwin
import Foundation

// Activity and accounting must agree on whether a path still identifies the same log.
struct CodexLogStamp: Equatable {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
    let identity: Identity
    let size: UInt64
    let seconds: Int
    let nanoseconds: Int

    init(path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        identity = Identity(device: info.st_dev, inode: info.st_ino)
        size = UInt64(info.st_size)
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    func openLog(_ path: String) throws -> FileHandle {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == identity.device, info.st_ino == identity.inode, info.st_size >= size else {
            close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func isAppend(to previous: Self, at offset: UInt64, boundary: CodexLogBoundary?, handle: FileHandle) throws -> Bool {
        guard previous.identity == identity, size > previous.size else { return false }
        guard offset > 0 else { return true }
        if let boundary { return try CodexLogBoundary(handle: handle, at: offset) == boundary }
        return try readCodexBlock(handle, at: offset - 1, length: 1).first == 10
    }
}

// Keep only the last short record's identity, never message or tool content. This detects
// boundary-aligned rewrites near the cursor; changes earlier in the file remain out of scope.
struct CodexLogBoundary: Equatable {
    private struct Payload: Decodable, Equatable {
        let type, id, response_id, turn_id, thread_id, call_id: String?
    }
    private struct Record: Decodable, Equatable {
        let type, timestamp: String
        let ordinal: Int?
        let payload: Payload
    }
    private let start: UInt64
    private let record: Record

    init?(handle: FileHandle, at offset: UInt64) throws {
        guard offset > 0 else { return nil }
        let length = Int(min(offset, 4096))
        let bytes = try readCodexBlock(handle, at: offset - UInt64(length), length: length)
        guard bytes.last == 10 else { return nil }
        let line = bytes.dropLast()
        let beginning: Int
        if let newline = line.lastIndex(of: 10) { beginning = newline + 1 }
        else if offset <= 4096 { beginning = 0 }
        else { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: line[beginning...]) else { return nil }
        start = offset - UInt64(length) + UInt64(beginning)
        self.record = record
    }
}

private let maxCodexRecord = 1_048_576
private let codexBlockSize = 65_536

private extension Data {
    func containsByte(_ value: Int32) -> Bool {
        withUnsafeBytes { memchr($0.baseAddress, value, $0.count) != nil }
    }
}

func readCodexBlock(_ handle: FileHandle, at offset: UInt64, length: Int) throws -> Data {
    var data = Data(count: length)
    let count = data.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, length, off_t(offset)) }
    guard count == length else { throw CocoaError(.fileReadUnknown) }
    return data
}

// Advance only past complete records. An oversized line stays unbuffered until the next newline.
func readCodexLines(handle: FileHandle, from offset: UInt64, to size: UInt64,
                    consume: (Data?, Range<UInt64>) throws -> Void) throws -> UInt64 {
    var position = offset
    var committed = offset
    var fragment = Data()
    while position < size {
        let length = Int(min(UInt64(codexBlockSize), size - position))
        let bytes = try readCodexBlock(handle, at: position, length: length)
        var cursor = bytes.startIndex
        while let end = bytes.withUnsafeBytes({ $0[cursor...].firstIndex(of: 10) }) {
            let range = committed..<(position + UInt64(end))
            if range.count > maxCodexRecord {
                try consume(nil, range)
            } else if !range.isEmpty {
                if fragment.isEmpty {
                    try consume(bytes[cursor..<end], range)
                } else {
                    fragment.append(bytes[cursor..<end])
                    try consume(fragment, range)
                }
            }
            fragment.removeAll(keepingCapacity: fragment.count <= codexBlockSize)
            cursor = end + 1
            committed = range.upperBound + 1
        }
        position += UInt64(length)
        if position - committed <= maxCodexRecord { fragment.append(bytes[cursor...]) }
        else { fragment.removeAll(keepingCapacity: false) }
    }
    return committed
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

private let fractionalTimestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
private let wholeTimestamp = Date.ISO8601FormatStyle()

func codexLogTimestamp(_ timestamp: String) -> Date? {
    try? (timestamp.contains(".") ? fractionalTimestamp : wholeTimestamp).parse(timestamp)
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

    static func parse(_ line: Data, notBefore: Date) -> TaskLifecycleRecord {
        guard let event = try? JSONDecoder().decode(Event.self, from: line) else { return .invalid }
        guard let type = event.type, ["task_started", "task_complete", "turn_aborted"].contains(type) else { return .ignored }
        guard let timestamp = event.timestamp,
              let date = codexLogTimestamp(timestamp),
              let id = event.turnID, !id.isEmpty else { return .invalid }
        guard date >= notBefore else { return .predatesProcess }
        return type == "task_started" ? .started(id) : .ended(id)
    }

    static func parseLarge(handle: FileHandle, range: Range<UInt64>, notBefore: Date) throws -> TaskLifecycleRecord {
        guard let data = try projectLarge(handle: handle, range: range) else { return .ignored }
        return parse(data, notBefore: notBefore)
    }

    // An exceptionally long final response can share a record with task_complete. Keep the
    // JSON structure and metadata, eliding long strings instead of loading the entire response.
    static func projectLarge(handle: FileHandle, range: Range<UInt64>) throws -> Data? {
        var projected: [UInt8] = []
        var stringStart: Int?
        var skipping = false
        var escaped = false
        var position = range.lowerBound
        while position < range.upperBound {
            let length = Int(min(UInt64(codexBlockSize), range.upperBound - position))
            let bytes = try readCodexBlock(handle, at: position, length: length)
            position += UInt64(length)
            if skipping, bytes.last != 92, !bytes.containsByte(34) {
                escaped = false
                continue
            }
            let fits = bytes.withUnsafeBytes { buffer in
                for byte in buffer {
                    if let start = stringStart {
                        if escaped { escaped = false }
                        else if byte == 92 { escaped = true }
                        else if byte == 34 { stringStart = nil; skipping = false }
                        if skipping { continue }
                        if stringStart != nil, projected.count - start >= codexBlockSize {
                            projected.removeSubrange(start...)
                            skipping = true
                            continue
                        }
                    } else if byte == 34 { stringStart = projected.count + 1 }
                    guard projected.count < maxCodexRecord else { return false }
                    projected.append(byte)
                }
                return true
            }
            guard fits else { return nil }
        }
        return Data(projected)
    }
}

// Only the lifecycle metadata is retained, never messages or tool arguments.
func restoreTaskLifecycle(handle: FileHandle, size: UInt64, notBefore: Date, previous: TaskLifecycle = .unknown) throws -> (state: TaskLifecycle, offset: UInt64) {
    var position = size
    var fragments: [Data] = []
    var committed: UInt64?
    var lineEnd = size
    // A finish alone cannot tell us which turn was running. Replay from the most recent start.
    var suffix: [TaskLifecycleRecord] = []
    func replay(from initial: TaskLifecycle) -> TaskLifecycle {
        var state = initial
        for record in suffix.reversed() { state.apply(record) }
        return state
    }
    while position > 0 {
        let start = position - min(position, UInt64(codexBlockSize))
        let bytes = try readCodexBlock(handle, at: start, length: Int(position - start))
        if start > 0 && !bytes.containsByte(10) {
            if committed != nil && lineEnd - start <= maxCodexRecord { fragments.append(bytes) }
            position = start
            continue
        }
        let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        for (index, part) in lines.enumerated().reversed() {
            let lineStart = start + UInt64(part.startIndex)
            if index == 0 && start > 0 {
                if committed != nil && lineEnd - lineStart <= maxCodexRecord { fragments.append(part) }
                continue
            }
            defer { lineEnd = lineStart > 0 ? lineStart - 1 : 0 }
            guard let committed else { committed = lineStart; continue }
            guard lineEnd > lineStart else { fragments.removeAll(); continue }
            let record: TaskLifecycleRecord
            if lineEnd - lineStart > maxCodexRecord {
                fragments.removeAll()
                record = try TaskLifecycleRecord.parseLarge(handle: handle, range: lineStart..<lineEnd, notBefore: notBefore)
            } else {
                var line = part
                if !fragments.isEmpty { line.reserveCapacity(Int(lineEnd - lineStart)) }
                while let fragment = fragments.popLast() { line.append(fragment) }
                record = TaskLifecycleRecord.parse(line, notBefore: notBefore)
            }
            switch record {
            case .ignored: continue
            case .started(let id): return (replay(from: .running(id)), committed)
            case .ended, .invalid: suffix.append(record)
            case .predatesProcess: return (suffix.isEmpty ? .unknown : replay(from: previous), committed)
            }
        }
        position = start
    }
    return (suffix.isEmpty ? .unknown : replay(from: previous), committed ?? 0)
}

func advanceTaskLifecycle(handle: FileHandle, from offset: UInt64, to size: UInt64, state: TaskLifecycle, notBefore: Date, onlyResolveCurrentTask: Bool = false) throws -> (state: TaskLifecycle, offset: UInt64) {
    var result = state
    let committed = try readCodexLines(handle: handle, from: offset, to: size) { data, range in
        let record: TaskLifecycleRecord
        if let data { record = TaskLifecycleRecord.parse(data, notBefore: notBefore) }
        else { record = try TaskLifecycleRecord.parseLarge(handle: handle, range: range, notBefore: notBefore) }
        if onlyResolveCurrentTask {
            if case .ended(let id) = record, id == state.unresolvedID { result = .finished }
        } else { result.apply(record) }
    }
    if onlyResolveCurrentTask && result != .finished { result = state.unresolvedID.map(TaskLifecycle.uncertain) ?? .unknown }
    return (result, committed)
}
