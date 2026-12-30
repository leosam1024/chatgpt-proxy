import Foundation
import Combine
import Darwin

enum WakeDuration: Int, CaseIterable {
    case five = 300, ten = 600, half = 1800, hour = 3600, two = 7200, six = 21600, twelve = 43200
    case custom = -1, today = -2, deadline = -3, untilRestart = 0

    static let quick: [Self] = [.half, .two, .six]

    var title: String {
        switch self {
        case .custom: return "自定义分钟数…"
        case .deadline: return "截止时间…"
        case .today: return "到今天结束（24:00）"
        case .untilRestart: return "直到电脑重启"
        default: return rawValue < 3600 ? "\(rawValue / 60) 分钟" : "\(rawValue / 3600) 小时"
        }
    }

    static func midnight(after now: Date, calendar: Calendar = .current) -> Date? {
        calendar.dateInterval(of: .day, for: now)?.end
    }

    static func seconds(until end: Date, now: Date) -> Int? {
        guard end > now, end.timeIntervalSince(now) <= Double(Int32.max) else { return nil }
        return Int(ceil(end.timeIntervalSince(now)))
    }
}

@MainActor
final class GlobalWake: ObservableObject {
    static let shared = GlobalWake()
    private static let key = "globalWakeSession"
    private let defaults: UserDefaults
    private var observer: DispatchSourceProcess?
    private var pauseOnClose = false
    @Published private(set) var session: Session?
    @Published private(set) var error: String?

    struct Session: Codable, Equatable {
        let pid: Int32
        let start: Date
        let seconds: Int
        var lidAware: Bool?
        var deadline: Date?
        var originalSeconds: Int?

        var end: Date { deadline ?? start.addingTimeInterval(TimeInterval(seconds)) }
        func paused(closed: Bool?) -> Bool { lidAware == true && closed == true }

        var presetSeconds: Int { originalSeconds ?? seconds }

        func menuTitle(closed: Bool?) -> String {
            paused(closed: closed) ? "已暂停 · " + summary : summary
        }

        var summary: String {
            guard seconds > 0 else { return "直到电脑重启" }
            return end.formatted(.dateTime.month(.defaultDigits).day().hour().minute()) + " 结束"
        }

        func countdown(at now: Date) -> String {
            guard seconds > 0 else { return summary }
            guard let remaining = WakeDuration.seconds(until: end, now: now) else { return "即将结束" }
            let minutes = (remaining + 59) / 60
            let hours = minutes >= 60 ? "\(minutes / 60) 小时" : ""
            let rest = minutes % 60 == 0 ? "" : "\(minutes % 60) 分钟"
            let calendar = Calendar.current
            let day = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: end)).day
            let deadline: String
            switch day {
            case 0: deadline = "今天 " + end.formatted(date: .omitted, time: .shortened) + " 结束"
            case 1: deadline = "明天 " + end.formatted(date: .omitted, time: .shortened) + " 结束"
            default: deadline = summary
            }
            return "剩余 " + hours + rest + " · " + deadline
        }

        // PID 可能被复用。恢复或终止独立计时进程前，必须同时核对启动时间和完整命令。
        var matches: Bool {
            guard pid > 1, (try? processStartDate(pid)) == start else { return false }
            guard let actual = processArguments(pid), let executable = actual.first else { return false }
            guard let expected = GlobalWake.command(seconds: seconds, deadline: deadline, lidAware: lidAware == true) else { return false }
            return actual.dropFirst().elementsEqual(expected.arguments) &&
                URL(fileURLWithPath: executable).resolvingSymlinksInPath() == expected.url.resolvingSymlinksInPath()
        }
    }

    nonisolated private static func command(seconds: Int, deadline: Date?, lidAware: Bool) -> (url: URL, arguments: [String])? {
        if lidAware {
            guard let executable = Bundle.main.executableURL else { return nil }
            return (executable, [LidTimer.flag, String(deadline?.timeIntervalSince1970 ?? 0)])
        }
        return (URL(fileURLWithPath: "/usr/bin/caffeinate"), seconds == 0 ? ["-i"] : ["-i", "-t", String(seconds)])
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.key) else { return }
        if let saved = try? PropertyListDecoder().decode(Session.self, from: data), saved.matches {
            pauseOnClose = saved.lidAware == true
            observe(saved)
        } else { defaults.removeObject(forKey: Self.key) }
    }

    deinit { observer?.cancel() }

    func start(until end: Date) {
        guard let seconds = WakeDuration.seconds(until: end, now: Date()) else {
            error = "请选择未来的有效时间。"
            return
        }
        replace(seconds: seconds, deadline: end)
    }

    func setLidPolicy(_ enabled: Bool) {
        pauseOnClose = enabled
        guard let session, (session.lidAware == true) != enabled else { return }
        // 切换合盖策略时沿用原截止时间，不重新开始倒计时。
        let deadline = session.seconds == 0 ? nil : session.end
        replace(seconds: session.presetSeconds, deadline: deadline)
    }

    func start(seconds: Int) {
        replace(seconds: seconds, deadline: seconds == 0 ? nil : Date().addingTimeInterval(TimeInterval(seconds)))
    }

    private func replace(seconds: Int, deadline: Date?) {
        let remaining: Int
        if let deadline {
            let now = Date()
            if deadline <= now { stop(); return }
            guard let duration = WakeDuration.seconds(until: deadline, now: now) else {
                error = "保活截止时间超出范围，请重新选择。"
                return
            }
            remaining = duration
        } else {
            remaining = 0
        }
        guard let command = Self.command(seconds: remaining, deadline: deadline, lidAware: pauseOnClose) else {
            error = "找不到手动保活程序，请重新安装 ChatGPT Proxy。"
            return
        }
        let child = Process()
        child.executableURL = command.url
        child.arguments = command.arguments
        child.environment = [:]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            let pid = child.processIdentifier
            let next = Session(pid: pid, start: try processStartDate(pid), seconds: remaining,
                               lidAware: pauseOnClose, deadline: deadline, originalSeconds: seconds)
            let data = try PropertyListEncoder().encode(next)
            guard next.matches else { throw CocoaError(.executableNotLoadable) }
            stop()
            guard session == nil else { child.terminate(); return }
            defaults.set(data, forKey: Self.key)
            observe(next)
        } catch {
            if child.isRunning { child.terminate() }
            self.error = "无法启动手动保活：\(error.localizedDescription)"
        }
    }

    func stop() {
        error = nil
        guard let session else { return }
        if session.matches, kill(session.pid, SIGTERM) != 0, errno != ESRCH {
            error = "未能结束手动保活，请重试。"
            return
        }
        clear()
    }

    private func observe(_ current: Session) {
        session = current
        let source = DispatchSource.makeProcessSource(identifier: current.pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.session == current else { return }
            if current.lidAware == true && (current.seconds == 0 || current.end.timeIntervalSinceNow > 1) {
                self.error = "手动保活意外结束，请重新选择时长。"
            }
            self.clear()
        }
        observer = source
        source.resume()
        if !current.matches { clear() }
    }

    private func clear() {
        observer?.cancel()
        observer = nil
        session = nil
        defaults.removeObject(forKey: Self.key)
    }
}
