import Combine
import Foundation

// Only a confirmed lid state may change either policy. A sleeping display isn't a closed lid.
@MainActor
final class LidWake: ObservableObject {
    static let shared = LidWake(manual: .shared)
    private let manual: GlobalWake
    private let monitor = LidMonitor()
    private var keepOpen = false
    private var hold = IdleSleepHold()
    @Published private(set) var closed: Bool?
    @Published private(set) var isHolding = false
    @Published private(set) var error: String?

    init(manual: GlobalWake) { self.manual = manual }

    func configure(keepOpen: Bool, pauseManual: Bool) {
        self.keepOpen = keepOpen
        manual.setLidPolicy(pauseManual)
        if !keepOpen && !pauseManual {
            stop()
        } else if !monitor.isRunning {
            monitor.start { [weak self] in self?.update(closed: $0) }
        } else {
            update(closed: closed)
        }
    }

    func stop() {
        monitor.stop()
        keepOpen = false
        update(closed: nil)
    }

    func update(closed: Bool?) {
        if self.closed != closed { self.closed = closed }
        do {
            try hold.set(keepOpen && closed == false, reason: "ChatGPT Proxy: lid open")
            if isHolding != hold.active { isHolding = hold.active }
            if error != nil { error = nil }
        } catch {
            self.error = (hold.active ? "释放失败，仍在保活" : "开盖保活启用失败") + "（\((error as NSError).code)）"
        }
    }

    var status: String {
        if let error { return error }
        guard let closed else { return "无法识别开合状态，未启用开盖保活" }
        return closed ? "已合盖，等待开盖" : "已开盖，正在保活"
    }
}

// A timed session must still react to lid changes after the GUI exits.
@MainActor
enum LidTimer {
    nonisolated static let flag = "--manual-wake-until"

    static func runIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == flag else { return }
        guard args.count == 3, let timestamp = Double(args[2]), timestamp.isFinite, timestamp >= 0 else { exit(EXIT_FAILURE) }
        let deadline = timestamp == 0 ? nil : Date(timeIntervalSince1970: timestamp)
        let monitor = LidMonitor()
        var hold = IdleSleepHold()
        monitor.start { closed in
            if let deadline, deadline <= Date() { exit(EXIT_SUCCESS) }
            do {
                try hold.set(closed != true, reason: "ChatGPT Proxy: manual session (pause on lid close)")
            } catch { exit(EXIT_FAILURE) }
        }
        withExtendedLifetime(monitor) {
            RunLoop.main.run(until: deadline ?? .distantFuture)
        }
        exit(EXIT_SUCCESS)
    }
}
