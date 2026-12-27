import Foundation
import Combine
import Darwin

struct LoginQuotaReading: Equatable {
    private(set) var windows: [CodexQuotaMetric] = []
    private(set) var failed = false

    mutating func record(_ result: [CodexQuotaMetric]?, at now: Date) -> Date {
        failed = result == nil
        if let result { windows = result }
        let nextReset = windows.compactMap(\.resetsAt).filter { $0 > now }.min() ?? .distantFuture
        return min(now.addingTimeInterval(failed ? 60 : 300), nextReset)
    }
}

@MainActor
final class CodexLoginQuota: ObservableObject {
    static let shared = CodexLoginQuota()
    @Published private(set) var reading = LoginQuotaReading()
    @Published private(set) var status = "等待查询 ChatGPT 登录账号"
    private var next = Date.distantPast
    private var loading = false

    func refresh(force: Bool = false) {
        guard !loading, force || Date() >= next else { return }
        loading = true
        status = "正在查询 ChatGPT 登录账号…"
        Task {
            let result = await Task.detached(priority: .utility) { try? Self.query() }.value
            next = reading.record(result, at: Date())
            status = result == nil ? "账号查询失败，请检查 Codex 登录与网络。" : "登录账号未提供可用额度窗口。"
            loading = false
        }
    }

    nonisolated static func decodeWindows(_ result: [String: Any], now: Date) -> [CodexQuotaMetric] {
        let buckets = result["rateLimitsByLimitId"] as? [String: Any]
        let main = result["rateLimits"] as? [String: Any]
        guard let limits = buckets?["codex"] as? [String: Any] ?? main,
              (limits["limitId"] as? String ?? "codex") == "codex" else { return [] }
        let plan = limits["planType"] as? String ?? main?["planType"] as? String
        let windows = ["primary", "secondary"].compactMap { key -> CodexQuotaMetric? in
            guard let window = limits[key] as? [String: Any], let used = window["usedPercent"] as? Double else { return nil }
            let reset = (window["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            return CodexQuotaMetric(key: key, usedPercent: used, minutes: window["windowDurationMins"] as? Double,
                                    resetsAt: reset, observedAt: now, provider: "login", planType: plan)
        }
        // Keep reset metadata so an old CLI response can be shown as pending, never as renewed.
        return windows.sorted { ($0.minutes ?? .max) < ($1.minutes ?? .max) }
    }

    nonisolated static func query() throws -> [CodexQuotaMetric] {
        let installs = CodexCLIInstallation.discoverAll()
        guard let cli = installs.first(where: { $0.source == .bundled }) ?? installs.first else { throw CocoaError(.fileNoSuchFile) }
        return try query(executable: cli.executable)
    }

    nonisolated static func query(executable: URL, deadline: DispatchTime = .now() + 12) throws -> [CodexQuotaMetric] {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = ["app-server", "--listen", "stdio://"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = executable.deletingLastPathComponent().path + ":" + (env["PATH"] ?? "")
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        // CLI 在握手后退出时，只让本管道写入抛错，不让 SIGPIPE 结束整个应用。
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try process.run()
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning { process.terminate() }
        }
        try writer.write(contentsOf: Data(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"chatgpt_proxy","version":"1"}}}"#.utf8) + [10])
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var expectedID = 1
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            // 即使启动脚本退出后子进程仍持有 stdout，读取也必须在同一个期限内结束。
            let now = DispatchTime.now()
            guard now < deadline else { throw URLError(.timedOut) }
            let remaining = max(1, (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
            let ready = poll(&fd, 1, Int32(clamping: remaining))
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 { throw URLError(.timedOut) }
            guard ready > 0 else { throw CocoaError(.fileReadUnknown) }
            // 只取这次可读的字节，不等 CLI 填满缓冲区才发送下一步请求。
            let count = Darwin.read(fd.fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw CocoaError(.fileReadUnknown) }
            buffer.append(contentsOf: chunk.prefix(count))
            guard buffer.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer.prefix(upTo: end)
                buffer.removeSubrange(...end)
                guard let obj = try JSONSerialization.jsonObject(with: line) as? [String:Any], obj["id"] as? Int == expectedID else { continue }
                guard let result = obj["result"] as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
                if expectedID == 2 { return decodeWindows(result, now: Date()) }
                expectedID = 2
                try writer.write(contentsOf: Data(#"{"method":"initialized","params":{}}"#.utf8) + [10])
                try writer.write(contentsOf: Data(#"{"id":2,"method":"account/rateLimits/read","params":{}}"#.utf8) + [10])
            }
        }
    }
}
