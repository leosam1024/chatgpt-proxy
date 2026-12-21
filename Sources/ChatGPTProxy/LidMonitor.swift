import Foundation
import IOKit
import IOKit.pwr_mgt

@MainActor
final class LidMonitor {
    private var changed: ((Bool?) -> Void)?
    private var root: io_service_t = 0
    private var interest: io_object_t = 0
    private var port: IONotificationPortRef?
    private var powerPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var powerConnection: io_connect_t = 0

    var isRunning: Bool { interest != 0 }

    // IOKit message macros in IOPM.h and IOMessage.h are unavailable to Swift.
    private static let clamshellChange: UInt32 = 0xe000_0000 | (13 << 14) | 0x100
    private static let canSleep: UInt32 = 0xe000_0270
    private static let willSleep: UInt32 = 0xe000_0280
    private static let didWake: UInt32 = 0xe000_0300

    func start(_ changed: @escaping (Bool?) -> Void) {
        stop()
        self.changed = changed
        let context = Unmanaged.passUnretained(self).toOpaque()
        root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) {
            self.port = port
            let result = IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { context, _, message, _ in
                guard let context else { return }
                MainActor.assumeIsolated {
                    guard message == LidMonitor.clamshellChange else { return }
                    Unmanaged<LidMonitor>.fromOpaque(context).takeUnretainedValue().report()
                }
            }, context, &interest)
            guard result == kIOReturnSuccess else { stop(); changed(nil); return }
            CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        } else { stop(); changed(nil); return }
        powerConnection = IORegisterForSystemPower(context, &powerPort, { context, _, message, argument in
            guard let context else { return }
            MainActor.assumeIsolated {
                let monitor = Unmanaged<LidMonitor>.fromOpaque(context).takeUnretainedValue()
                if message == LidMonitor.canSleep || message == LidMonitor.willSleep {
                    IOAllowPowerChange(monitor.powerConnection, Int(bitPattern: argument))
                } else if message == LidMonitor.didWake {
                    monitor.report()
                }
            }
        }, &powerNotifier)
        if let powerPort {
            CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(powerPort).takeUnretainedValue(), .commonModes)
        }
        report()
    }

    func stop() {
        changed = nil
        if interest != 0 { IOObjectRelease(interest); interest = 0 }
        if let port { IONotificationPortDestroy(port); self.port = nil }
        if powerNotifier != 0 { IODeregisterForSystemPower(&powerNotifier); powerNotifier = 0 }
        if powerConnection != 0 { IOServiceClose(powerConnection); powerConnection = 0 }
        if let powerPort { IONotificationPortDestroy(powerPort); self.powerPort = nil }
        if root != 0 { IOObjectRelease(root); root = 0 }
    }

    private func report() {
        let state = root == 0 ? nil : IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
        changed?(state)
    }
}
