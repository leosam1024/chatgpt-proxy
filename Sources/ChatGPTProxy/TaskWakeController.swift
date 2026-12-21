import Combine
import Foundation
import IOKit.pwr_mgt

func createIdleSleepAssertion(_ reason: String) throws -> UInt32 {
    var identifier: IOPMAssertionID = 0
    let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &identifier)
    guard result == kIOReturnSuccess else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
    return identifier
}

func releaseIdleSleepAssertion(_ identifier: UInt32) throws {
    let result = IOPMAssertionRelease(identifier)
    guard result == kIOReturnSuccess else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
}

struct IdleSleepHold {
    private var id: UInt32?
    var active: Bool { id != nil }

    mutating func set(_ enabled: Bool, reason: String) throws {
        if enabled && id == nil {
            id = try createIdleSleepAssertion(reason)
        } else if !enabled, let id {
            try releaseIdleSleepAssertion(id)
            self.id = nil
        }
    }
}

@MainActor
final class TaskWakeController: ObservableObject {
    static let shared = TaskWakeController(monitor: .shared)
    @Published private(set) var status = "任务保活已关闭"
    @Published private(set) var isHolding = false
    private var enabled = false
    private var assertionID: UInt32?
    private var heldTurns: Set<String> = []
    private var subscription: AnyCancellable?
    private let monitor: TaskActivityMonitor?
    private let createAssertion: () throws -> UInt32
    private let releaseAssertion: (UInt32) throws -> Void
    private var latest = TaskActivitySnapshot(kind: .unknown, summary: "", detail: "", observedAt: nil)

    init(monitor: TaskActivityMonitor? = nil, createAssertion: @escaping () throws -> UInt32 = { try createIdleSleepAssertion("ChatGPT Proxy: observed local Codex task is unfinished") }, releaseAssertion: @escaping (UInt32) throws -> Void = releaseIdleSleepAssertion) {
        self.monitor = monitor
        self.createAssertion = createAssertion
        self.releaseAssertion = releaseAssertion
    }

    func configure(enabled: Bool) {
        self.enabled = enabled
        if enabled, subscription == nil, let monitor {
            monitor.start()
            subscription = monitor.$snapshot.sink { [weak self] snapshot in self?.receive(snapshot) }
            return
        }
        receive(latest)
    }

    func stop() {
        enabled = false
        subscription = nil
        release(reason: "任务保活已关闭")
    }

    func receive(_ snapshot: TaskActivitySnapshot) {
        latest = snapshot
        guard enabled else { release(reason: "任务保活已关闭"); return }
        switch snapshot.wakeState {
        case .active:
            heldTurns.formIntersection(snapshot.uncertainTurns)
            heldTurns.formUnion(snapshot.runningTurns)
            if assertionID == nil {
                do { assertionID = try createAssertion(); isHolding = true }
                catch { setStatus("无法阻止自动休眠：创建断言失败（\((error as NSError).code)）"); return }
            }
            setStatus("本机任务执行中，正在保活")
        case .finished: release(reason: "任务已结束，等待下一项任务")
        case .notRunning: release(reason: "等待本机桌面版或 CLI 任务")
        case .unknown:
            if assertionID != nil {
                if snapshot.liveServerIDs != nil {
                    heldTurns.formIntersection(snapshot.uncertainTurns)
                    if heldTurns.isEmpty { release(reason: "原任务已结束或进程已退出，等待下一项任务"); return }
                }
                setStatus("任务状态暂不可确认，继续保活至任务结束或进程退出")
            } else { setStatus("等待本机桌面版或 CLI 任务") }
        }
    }

    private func setStatus(_ value: String) {
        if status != value { status = value }
    }

    private func release(reason: String) {
        guard let identifier = assertionID else { heldTurns.removeAll(); setStatus(reason); return }
        do {
            try releaseAssertion(identifier)
            assertionID = nil
            heldTurns.removeAll()
            isHolding = false
            setStatus(reason)
        } catch {
            setStatus("释放防休眠断言失败（\((error as NSError).code)），仍在阻止自动休眠；将重试")
        }
    }
}
