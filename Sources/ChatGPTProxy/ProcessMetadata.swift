import Darwin
import Foundation

func processStartDate(_ pid: Int32) throws -> Date {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size else { throw CocoaError(.fileReadUnknown) }
    let start = info.kp_proc.p_starttime
    return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
}

func decodeLaunchArguments(_ bytes: [UInt8]) -> [String]? {
    guard bytes.count > MemoryLayout<Int32>.size else { return nil }
    var argc: Int32 = 0
    withUnsafeMutableBytes(of: &argc) { $0.copyBytes(from: bytes.prefix(4)) }
    guard argc > 0, Int(argc) <= bytes.count else { return nil }
    var cursor = 4
    // KERN_PROCARGS2: argc, executable path, padding, argc NUL-terminated arguments, environment.
    guard let executableEnd = bytes[cursor...].firstIndex(of: 0) else { return nil }
    cursor = executableEnd + 1
    while cursor < bytes.count && bytes[cursor] == 0 { cursor += 1 }
    var result: [String] = []
    for _ in 0..<argc {
        guard cursor < bytes.count, let end = bytes[cursor...].firstIndex(of: 0),
              let value = String(bytes: bytes[cursor..<end], encoding: .utf8) else { return nil }
        result.append(value)
        cursor = end + 1
    }
    return result
}

func processArguments(_ pid: pid_t) -> [String]? {
    var maximum: Int32 = 0
    var size = MemoryLayout<Int32>.size
    var maximumMIB = [CTL_KERN, KERN_ARGMAX]
    guard sysctl(&maximumMIB, 2, &maximum, &size, nil, 0) == 0, maximum > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: Int(maximum))
    size = bytes.count
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    let result = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
    guard result == 0, size <= bytes.count else { return nil }
    bytes.removeLast(bytes.count - size)
    return decodeLaunchArguments(bytes)
}
