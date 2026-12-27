import SwiftUI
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

private struct DeadlinePicker: View {
    @State var date: Date
    let changed: (Date) -> Void

    var body: some View {
        VStack(spacing: 12) {
            DatePicker("截止时间", selection: $date, displayedComponents: [.date, .hourAndMinute])
                .labelsHidden().datePickerStyle(.field)
            HStack {
                Button("今晚 24:00") {
                    if let midnight = WakeDuration.midnight(after: Date()) { date = midnight }
                }
                Button("明天 12:00") {
                    if let midnight = WakeDuration.midnight(after: Date()),
                       let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: midnight) { date = noon }
                }
            }
        }
        .padding(5)
        .onChange(of: date) { changed($0) }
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

        // Match both process birth and command before stopping a saved session.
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

    func select(_ duration: WakeDuration) {
        switch duration {
        case .today:
            let now = Date()
            guard let end = WakeDuration.midnight(after: now), let seconds = WakeDuration.seconds(until: end, now: now) else {
                error = "无法计算今天的结束时间，请选择其他时长。"
                return
            }
            replace(seconds: seconds, deadline: end)
        case .deadline:
            if let seconds = chooseDeadline() { start(seconds: seconds) }
        case .custom:
            let dialog = NSAlert()
            dialog.messageText = "自定义手动保活"
            dialog.informativeText = "输入 1 至 1440 分钟。确认后从现在开始计时。"
            let field = NSTextField(string: "45")
            field.frame.size = NSSize(width: 240, height: 24)
            dialog.accessoryView = field
            dialog.window.initialFirstResponder = field
            dialog.addButton(withTitle: "开始计时")
            dialog.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            while dialog.runModal() == .alertFirstButtonReturn {
                if let value = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), (1...1440).contains(value) {
                    start(seconds: value * 60)
                    return
                }
                dialog.informativeText = "请输入 1 至 1440 之间的整数。"
            }
        default: start(seconds: duration.rawValue)
        }
    }

    private func chooseDeadline() -> Int? {
        let dialog = NSAlert()
        dialog.messageText = "设置保活截止时间"
        guard var end = WakeDuration.midnight(after: Date()) else {
            error = "无法计算今天的结束时间，请选择其他时长。"
            return nil
        }
        let confirm = dialog.addButton(withTitle: session == nil ? "开始保活" : "更新截止时间")
        dialog.addButton(withTitle: "取消")
        func update(_ value: Date) {
            guard let start = Calendar.current.dateInterval(of: .minute, for: value)?.start else {
                confirm.isEnabled = false
                dialog.informativeText = "请选择有效的截止时间。"
                return
            }
            end = start
            confirm.isEnabled = WakeDuration.seconds(until: end, now: Date()) != nil
            dialog.informativeText = confirm.isEnabled
                ? "保活至 " + end.formatted(.dateTime.year().month().day().weekday().hour().minute())
                : "请选择未来的有效时间。"
        }
        update(end)
        defer { dialog.accessoryView = nil }
        let picker = NSHostingView(rootView: DeadlinePicker(date: end, changed: update))
        picker.setFrameSize(picker.fittingSize)
        dialog.accessoryView = picker
        NSApp.activate(ignoringOtherApps: true)
        while dialog.runModal() == .alertFirstButtonReturn {
            if let seconds = WakeDuration.seconds(until: end, now: Date()) { return seconds }
            update(end)
        }
        return nil
    }

    func setLidPolicy(_ enabled: Bool) {
        pauseOnClose = enabled
        guard let session, (session.lidAware == true) != enabled else { return }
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

struct ManualWakeControls: View {
    @ObservedObject var wake: GlobalWake
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let session = wake.session {
                HStack(spacing: 6) {
                    if paused { Image(systemName: "pause.circle.fill").foregroundStyle(.orange).accessibilityLabel("合盖已暂停") }
                    if session.seconds == 0 {
                        Text(session.summary)
                    } else {
                        TimelineView(.periodic(from: session.start, by: 60)) { context in
                            Text(session.countdown(at: context.date)).monospacedDigit()
                        }
                    }
                    Spacer()
                    Button("结束手动保活", action: wake.stop)
                        .help("不影响开盖、接电和任务保活")
                }.font(.callout)
            } else {
                Text("选择时长立即开始，或在「更多」中指定截止时间。")
                    .font(.callout).foregroundStyle(Color.supportingText)
            }
            HStack(spacing: 7) {
                ForEach(WakeDuration.quick, id: \.self) { duration in
                    let selected = wake.session?.presetSeconds == duration.rawValue
                    Button {
                        wake.select(duration)
                    } label: {
                        HStack(spacing: 4) {
                            if selected { Image(systemName: "checkmark") }
                            Text(duration.title)
                        }.frame(maxWidth: .infinity)
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help("从现在起计时：" + duration.title)
                }
                Menu("更多") { WakeChoices(quickHidden: true) }.fixedSize()
            }
            if let error = wake.error { InlineWarning(message: error) }
        }
    }
}

private struct WakeChoices: View {
    let quickHidden: Bool

    var body: some View {
        ForEach(WakeDuration.allCases.filter { !quickHidden || !WakeDuration.quick.contains($0) }, id: \.self) { duration in
            if duration == .today || duration == .untilRestart { Divider() }
            Button(duration.title) { GlobalWake.shared.select(duration) }
        }
    }
}

struct GlobalWakeMenu: View {
    @ObservedObject var wake = GlobalWake.shared
    @ObservedObject var lid = LidWake.shared
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("手动保活")
                Spacer()
                Menu(wake.session?.menuTitle(closed: lid.closed) ?? "选择时长") {
                    WakeChoices(quickHidden: false)
                    if wake.session != nil {
                        Divider()
                        Button("结束手动保活", action: wake.stop)
                    }
                }.fixedSize()
            }
            if let error = wake.error { InlineWarning(message: error) }
        }
    }
}
