import Darwin
import Foundation

// Keep cancellation and timeout decisions synchronized with process creation and teardown.
private final class CommandController: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    private var timeoutWork: DispatchWorkItem?
    private var drainTimeoutWork: DispatchWorkItem?
    private var killWork: DispatchWorkItem?

    func start(_ child: Process, timeout: TimeInterval) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try child.run()
        process = child
        let work = DispatchWorkItem { [weak self] in self?.stop(isTimeout: true) }
        timeoutWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: work)
    }

    func stop(isTimeout: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        if isTimeout { timedOut = true } else { cancelled = true }
        guard let child = process, child.isRunning else { return }
        child.terminate()
        let work = DispatchWorkItem { [weak self, weak child] in
            guard let self, let child else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.process === child && child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
        }
        killWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: work)
    }

    func finish() -> (cancelled: Bool, timedOut: Bool) {
        lock.lock()
        defer { lock.unlock() }
        process = nil
        timeoutWork?.cancel()
        drainTimeoutWork?.cancel()
        killWork?.cancel()
        return (cancelled, timedOut)
    }

    var shouldStopReading: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled || timedOut
    }

    func beginOutputDrainGracePeriod() {
        lock.lock()
        defer { lock.unlock() }
        // A descendant can inherit stdout/stderr after the command itself exits.
        let work = DispatchWorkItem { [weak self] in self?.stop(isTimeout: true) }
        drainTimeoutWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: work)
    }
}

struct CommandOutput: Sendable {
    let stdout: Data
    let stderr: Data
    let stdoutTruncated: Bool
    let exitCode: Int32
    let signalled: Bool
}

enum CommandError: LocalizedError {
    case timeout(String)
    case read(Int32)
    case incomplete(String)
    case failed(String, Int32, String)

    var errorDescription: String? {
        switch self {
        case .timeout(let tool): return "\(tool) 执行超时，操作已停止。"
        case .read(let code): return "无法读取命令输出（\(code)）。"
        case .incomplete(let tool): return "\(tool) 的输出超过 1 MiB，无法获取完整结果。"
        case .failed(let tool, let code, let detail): return "\(tool) 执行失败（\(code)）。\(detail)"
        }
    }
}

private struct CommandStream {
    private(set) var data = Data()
    private(set) var truncated = false

    mutating func capture(_ buffer: [UInt8], count: Int) {
        let size = min(count, 1_048_576 - data.count)
        if size < count { truncated = true }
        if size > 0 { data.append(contentsOf: buffer.prefix(size)) }
    }
}

private func drainCommandPipes(_ handles: [FileHandle], process: Process, controller: CommandController) throws -> [CommandStream] {
    defer { for handle in handles { try? handle.close() } }
    var streams = try handles.map { handle -> pollfd in
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw CommandError.read(errno) }
        return pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    }
    var outputs = Array(repeating: CommandStream(), count: streams.count)
    var buffer = [UInt8](repeating: 0, count: 65_536)
    var draining = false
    // One worker drains both streams. Keep reading after the capture limit to avoid blocking the child.
    while streams.contains(where: { $0.fd >= 0 }) && !controller.shouldStopReading {
        if !draining && !process.isRunning {
            controller.beginOutputDrainGracePeriod()
            draining = true
        }
        let ready = streams.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), 100) }
        if ready < 0 {
            if errno == EINTR { continue }
            throw CommandError.read(errno)
        }
        for index in streams.indices where streams[index].fd >= 0 && streams[index].revents != 0 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(streams[index].fd, $0.baseAddress, $0.count) }
            if count > 0 {
                outputs[index].capture(buffer, count: count)
            } else if count == 0 {
                streams[index].fd = -1
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                throw CommandError.read(errno)
            }
        }
    }
    return outputs
}

func runCommand(executableURL: URL, arguments: [String], environment: [String: String]? = nil, timeout: TimeInterval = 60) async throws -> CommandOutput {
    let controller = CommandController()
    return try await withTaskCancellationHandler(operation: {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                let errors = Pipe()
                process.executableURL = executableURL
                process.arguments = arguments
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = errors
                do {
                    try controller.start(process, timeout: timeout)
                    let streams = try drainCommandPipes([output.fileHandleForReading, errors.fileHandleForReading], process: process, controller: controller)
                    process.waitUntilExit()
                    let result = controller.finish()
                    if result.cancelled { throw CancellationError() }
                    if result.timedOut { throw CommandError.timeout(executableURL.lastPathComponent) }
                    continuation.resume(returning: CommandOutput(stdout: streams[0].data, stderr: streams[1].data, stdoutTruncated: streams[0].truncated,
                                                                exitCode: process.terminationStatus, signalled: process.terminationReason == .uncaughtSignal))
                } catch {
                    if process.isRunning {
                        controller.stop()
                        process.waitUntilExit()
                    }
                    _ = controller.finish()
                    continuation.resume(throwing: error)
                }
            }
        }
    }, onCancel: { controller.stop() })
}

func runCheckedCommand(executableURL: URL, arguments: [String], timeout: TimeInterval = 60, requireCompleteOutput: Bool = true) async throws -> Data {
    let result = try await runCommand(executableURL: executableURL, arguments: arguments, timeout: timeout)
    guard !result.signalled, result.exitCode == 0 else {
        let detail = String(decoding: result.stderr.prefix(2048), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw CommandError.failed(executableURL.lastPathComponent, result.exitCode, String(detail.prefix(500)))
    }
    if requireCompleteOutput && result.stdoutTruncated { throw CommandError.incomplete(executableURL.lastPathComponent) }
    return result.stdout
}
