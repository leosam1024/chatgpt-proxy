import Combine
import Foundation
import IOKit.ps

@MainActor
final class PowerWake: ObservableObject {
    static let shared = PowerWake()
    @Published private(set) var isHolding = false
    @Published private(set) var status = "已关闭"
    private var source: CFRunLoopSource?
    private var hold = IdleSleepHold()

    func configure(enabled: Bool) {
        if !enabled {
            if let source { CFRunLoopSourceInvalidate(source) }
            source = nil
            update(onAC: false, inactive: "已关闭")
            return
        }
        guard source == nil else { return }
        guard let listener = IOPSNotificationCreateRunLoopSource({ _ in
            Task { @MainActor in PowerWake.shared.refresh() }
        }, nil)?.takeRetainedValue() else {
            status = "无法监听电源变化，请重新开启"
            return
        }
        source = listener
        CFRunLoopAddSource(CFRunLoopGetMain(), listener, .commonModes)
        refresh()
    }

    private func refresh() {
        guard source != nil else { return }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
            update(onAC: nil)
            return
        }
        update(onAC: (type as String) == kIOPSACPowerValue)
    }

    func update(onAC: Bool?, inactive: String = "等待接入电源") {
        do {
            try hold.set(onAC == true, reason: "ChatGPT Proxy: external power connected")
            if isHolding != hold.active { isHolding = hold.active }
            let next = onAC.map { $0 ? "已接通电源，正在保活" : inactive } ?? "无法确认供电状态，接电保活已暂停"
            if status != next { status = next }
        } catch {
            status = (onAC == true ? "启用失败" : "释放失败，仍在保活") + "（\((error as NSError).code)）"
        }
    }
}

struct WakeSources {
    let manual: Bool
    let power: Bool
    let task: Bool
    let lidOpen: Bool
    let paused: Bool

    init(session: GlobalWake.Session?, closed: Bool?, lidOpen: Bool, power: Bool, task: Bool) {
        self.manual = session != nil
        self.paused = session?.paused(closed: closed) == true
        self.lidOpen = lidOpen
        self.power = power
        self.task = task
    }

    private var automatic: [String] {
        var names: [String] = []
        if lidOpen { names.append("开盖") }
        if power { names.append("接电") }
        if task { names.append("任务") }
        return names
    }

    var active: String? {
        let names = (manual && !paused ? ["手动"] : []) + automatic
        return names.isEmpty ? nil : names.joined(separator: "、")
    }

    func detail(justEnded: Bool) -> String {
        let other = automatic.joined(separator: "、")
        if paused {
            return other.isEmpty ? "开盖时若未到期，将恢复手动保活。" : "手动保活已暂停，\(other)保活仍在生效。"
        }
        if manual {
            return other.isEmpty ? "退出应用后，手动保活仍会继续。" : "结束手动保活后，\(other)保活仍会继续。"
        }
        if justEnded {
            return other.isEmpty ? "手动保活已结束，Mac 可按系统设置自动休眠。" : "手动保活已结束，\(other)保活仍在生效。"
        }
        return "任一条件生效即可防止自动休眠，仍可息屏和锁屏。"
    }
}
