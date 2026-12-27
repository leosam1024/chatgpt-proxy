import Foundation

@MainActor
func runGlobalWakeTests() async throws {
    func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw NSError(domain: "GlobalWakeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    try require(WakeDuration.allCases.map(\.rawValue).filter { $0 > 0 } == [300, 600, 1800, 3600, 7200, 21600, 43200], "Incorrect preset durations")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let late = Date(timeIntervalSince1970: 86399.7)
    guard let midnight = WakeDuration.midnight(after: late, calendar: calendar) else { throw NSError(domain: "GlobalWakeTests", code: 2) }
    try require(WakeDuration.seconds(until: midnight, now: late) == 1, "Never turn the last fraction of a day into indefinite wake")
    try require(WakeDuration.seconds(until: midnight, now: late.addingTimeInterval(-3599)) == 3600, "End at local midnight")
    try require(WakeDuration.seconds(until: midnight, now: midnight) == nil && WakeDuration.seconds(until: late, now: midnight) == nil, "Expired deadlines must not start indefinite wake")
    try require(WakeDuration.seconds(until: midnight.addingTimeInterval(43200), now: late) == 43201, "Tomorrow noon")
    let key = "GlobalWakeTests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: key)!
    defer { defaults.removePersistentDomain(forName: key) }
    var wake: GlobalWake? = GlobalWake(defaults: defaults)
    defer { wake?.stop() }
    wake?.start(seconds: 10)
    guard let first = wake?.session else { throw CocoaError(.executableNotLoadable) }
    wake?.start(seconds: .max)
    try require(wake?.error != nil && wake?.session == first && first.matches, "An invalid deadline must not interrupt a running timer")
    let power = PowerWake()
    defer { power.configure(enabled: false) }
    power.update(onAC: true)
    try require(power.isHolding && first.matches, "AC and manual wake can run together")
    power.update(onAC: nil)
    try require(!power.isHolding && first.matches && power.status.contains("无法确认"), "Unavailable power data pauses only the AC assertion")
    power.update(onAC: true)
    try require(power.isHolding, "AC wake resumes on the next confirmed power change")
    power.update(onAC: false)
    try require(!power.isHolding && first.matches, "Unplugging only stops AC wake")
    let combined = WakeSources(session: first, closed: false, lidOpen: true, power: true, task: true)
    try require(combined.active == "手动、开盖、接电、任务", "Show all active reasons")
    let remaining = WakeSources(session: nil, closed: nil, lidOpen: false, power: false, task: true)
    try require(remaining.active == "任务" && remaining.detail(justEnded: true).contains("任务保活仍在生效"), "Codex continues after unplug and timer expiry")
    try require(WakeSources(session: nil, closed: nil, lidOpen: false, power: false, task: false).active == nil, "No active wake reasons")
    power.update(onAC: true)
    wake = nil
    wake = GlobalWake(defaults: defaults)
    try require(wake?.session == first && first.matches, "Reconnect to the live helper after reopening")
    wake?.start(seconds: 1)
    try require(wake?.session?.seconds == 1, "Replace the old deadline")
    try await Task.sleep(nanoseconds: 1_500_000_000)
    try require(!first.matches && wake?.session == nil, "Replacement and expiry must release both processes")
    wake?.start(seconds: 10)
    try require(power.isHolding, "Timer expiry must not release AC wake")
    let current = wake?.session
    wake?.stop()
    try await Task.sleep(nanoseconds: 200_000_000)
    try require(current?.matches == false && GlobalWake(defaults: defaults).session == nil, "Early cancellation must clear the session")
    let manual = GlobalWake(defaults: defaults)
    let lid = LidWake(manual: manual)
    defer { lid.stop(); manual.stop() }
    manual.start(seconds: 15)
    guard let original = manual.session else { throw CocoaError(.executableNotLoadable) }
    lid.configure(keepOpen: true, pauseManual: true)
    try await Task.sleep(nanoseconds: 300_000_000)
    guard let timed = manual.session else { throw CocoaError(.executableNotLoadable) }
    try require(timed.matches && timed.end == original.end && !original.matches, "Switch policy without extending the deadline")
    try require(GlobalWake(defaults: defaults).session == timed, "Recover the lid-aware session after reopening")
    lid.update(closed: true)
    let closed = WakeSources(session: timed, closed: lid.closed, lidOpen: lid.isHolding, power: true, task: true)
    try require(closed.paused && closed.active == "接电、任务", "Closing the lid only suspends manual and open-lid wake")
    lid.update(closed: false)
    try require(lid.isHolding && !timed.paused(closed: lid.closed) && manual.session == timed, "Reopen without resetting the countdown")
    lid.update(closed: nil)
    try require(!lid.isHolding && !timed.paused(closed: lid.closed), "Unknown state must neither enable lid wake nor pause the timer")
    lid.configure(keepOpen: false, pauseManual: false)
    try require(manual.session?.end == original.end && manual.session?.paused(closed: true) == false, "Disable the rule without changing the deadline")
    lid.configure(keepOpen: false, pauseManual: true)
    manual.start(seconds: 0)
    try require(manual.session?.paused(closed: true) == true && manual.session?.deadline == nil, "Until restart also respects lid policy")
    manual.start(seconds: 1)
    try require(manual.session?.paused(closed: true) == true && manual.session?.seconds == 1, "Start a lid-aware timer")
    lid.update(closed: true)
    try await Task.sleep(nanoseconds: 1_500_000_000)
    lid.update(closed: false)
    try require(manual.session == nil && manual.error == nil && !lid.isHolding, "Expired manual wake must not restart on lid open")
    print("Global wake tests passed")
}
