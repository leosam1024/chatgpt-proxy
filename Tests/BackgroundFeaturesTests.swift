import Combine
import Foundation

@MainActor
func runBackgroundFeaturesTests() async throws {
    func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw NSError(domain: "BackgroundFeatures", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let guarded = ProxyModel()
    guarded.guardSettings.enabled = true
    let disabled = await guarded.reopenAfterGuardExit()
    try require(disabled.0 == nil && disabled.1.contains("已关闭"), "Guard restart must honor the disabled switch")
    guarded.relaunchAfterGuardExit = true
    guarded.isLaunching = true
    let busy = await guarded.reopenAfterGuardExit()
    try require(busy.0 == nil && guarded.isLaunching, "Never take over an existing launch")
    guarded.isLaunching = false
    guarded.proxyPort = "0"
    let invalid = await guarded.reopenAfterGuardExit()
    try require(invalid.0 == nil && guarded.statusIsError && guarded.pendingAlert == nil && !guarded.isLaunching, "Invalid settings stop the automatic launch without prompting")

    var health = ProxyHealth()
    let responses = [false, false, true, false, false, false, false, true, true]
    let notices = responses.enumerated().compactMap { index, reachable in
        health.record(reachable: reachable) ? index : nil
    }
    try require(notices == [5, 7], "Only the third consecutive failure and first recovery should notify")

    let model = ProxyModel()
    let fresh = model.currentSettings
    try require(fresh.serviceCheckMinutes == .fiveMinutes && fresh.notifyProxyChanges == false, "Default to foreground service checks every five minutes")
    try require(fresh.autoSyncCodexEnvironment == false && fresh.launchGuard?.enabled == false, "Do not run automatic actions before loading the configuration")
    model.newBypassEntry = "LOCALHOST, api.test;*.extra.test\nAPI.test"
    model.addBypassEntries()
    try require(model.currentSettings.bypassList == fresh.bypassList + ["api.test", "*.extra.test"], "Batch additions preserve order and ignore case-insensitive duplicates")
    model.removeBypassEntry("api.test")
    try require(model.currentSettings.bypassList == fresh.bypassList + ["*.extra.test"], "A removed rule disappears from the saved configuration")
    model.synchronizeProxyIdentity()
    model.automaticServiceSchedule.requestNow()
    try require(model.scheduledServices.isEmpty, "Hidden windows must not probe by default")
    model.notifyProxyChanges = true
    try require(model.scheduledServices == [.website], "Only probe the website when monitoring in the menu bar")
    let failure = HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "连接超时")
    let overview = ProxyModel()
    let reachable = HTTPProbeResult(isReachable: true, latencyMilliseconds: 100, statusCode: 401, failure: nil)
    overview.serviceResults = [.website: reachable, .codex: reachable, .api: reachable, .custom: failure, .customDirect: reachable]
    try require(overview.serviceOverview == (3, 0, 3), "Count reachable services, not HTTP success codes or inactive providers")
    overview.provider = ProviderEndpoint(name: "custom", url: "https://api.example.org/v1")
    try require(overview.serviceOverview == (3, 1, 4), "Only the configured proxy route contributes to the provider summary")
    overview.bypassEntries.append("*.example.org")
    try require(overview.serviceOverview == (4, 0, 4), "Changing the bypass rule switches the summary to the direct result")
    model.portResults[7890] = HTTPProbeResult(isReachable: true, latencyMilliseconds: 250, statusCode: 200, failure: nil)
    model.recordWebsiteResult(failure, host: model.proxyHost, port: 7890)
    try require(model.portState(7890) == .closed && model.portState(7897) == .unknown, "Website refresh updates only the tested port")
    try require(model.proxyHealth.failures == 1 && model.scheduledServices.isEmpty, "Do not count a cached failure twice")
    model.windowVisible = true
    try require(model.scheduledServices == [.codex, .api, .custom, .customDirect], "Returning from background should reuse the recent website result")
    model.windowVisible = false
    model.connectivityCache.invalidate()
    model.automaticServiceSchedule.requestNow()
    try require(model.scheduledServices.isEmpty, "A quick sleep/wake must not repeat a background check")
    model.backgroundWebsiteSchedule.requestNow()
    try require(model.scheduledServices == [.website], "Resume hidden website monitoring at the next deadline")
    model.exitIPReport = ExitIPReport(direct: .failure("查询超时"), proxy: .failure("查询超时"))
    model.proxyPort = "7897"
    model.synchronizeProxyIdentity()
    try require(model.exitIPReport == nil, "Changing proxy endpoint invalidates both exit addresses")
    try require(model.proxyHealth.failures == 0 && model.scheduledServices.isEmpty, "Do not transfer failures to another proxy or probe while editing")
    model.recordWebsiteResult(failure, host: model.proxyHost, port: 7897)
    model.notifyProxyChanges = false
    try require(model.proxyHealth.failures == 0, "Disabling alerts clears the failure streak")

    model.settingsLoaded = true
    model.windowVisible = true
    model.serviceCheckInterval = .oneMinute
    let previous = Date().addingTimeInterval(-61)
    model.automaticServiceSchedule.postpone(now: previous)
    model.backgroundWebsiteSchedule.postpone(now: previous)
    try require(model.scheduledServices == ServiceKind.allCases, "One-minute monitoring must refresh the website even while its launch cache is still valid")
    model.pendingAlert = .restoreBackup
    model.checkServicesAutomaticallyIfDue()
    try require(model.serviceCheckTimer == nil && !model.isCheckingNetwork, "An open confirmation must not keep rearming the overdue check")
    model.pendingAlert = nil
    model.pendingReset = ProxyReset(original: model.currentSettings, rules: model.bypassEntries)
    model.checkServicesAutomaticallyIfDue()
    try require(model.serviceCheckTimer == nil && !model.isCheckingNetwork, "Selecting a reset scope must defer automatic checks")
    model.pendingReset = nil
    model.serviceCheckInterval = .fifteenMinutes
    model.scheduleNextServiceCheck()
    let scheduled = model.serviceCheckTimer
    try require((scheduled?.fireDate.timeIntervalSinceNow ?? 0) > 830, "Changing interval reschedules the next check relative to the previous one")
    model.hideWindow()
    try require(scheduled?.isValid == false && model.serviceCheckTimer == nil, "Do not wake a hidden app without alerts")
    model.notifyProxyChanges = true
    model.startNetworkOperation(automatic: true) {}
    model.serviceCheckInterval = .manual
    model.automaticServiceSchedule.requestNow()
    model.checkServicesAutomaticallyIfDue()
    try require(model.serviceCheckTimer == nil && !model.isCheckingNetwork, "Manual mode disables automatic background requests even with alerts enabled")

    var notice = TaskCompletionNotice()
    try require(!notice.receive(.finished, enabled: true), "No completion notification for historical idle state")
    try require(!notice.receive(.active, enabled: true), "Starting work does not notify")
    try require(!notice.receive(.unknown, enabled: true), "Unknown does not finish a task")
    try require(notice.receive(.finished, enabled: true), "Confirmed completion notifies after activity")
    try require(!notice.receive(.finished, enabled: true), "Repeated finished state notifies only once")
    _ = notice.receive(.active, enabled: true)
    _ = notice.receive(.notRunning, enabled: true)
    try require(!notice.receive(.finished, enabled: true), "Process exit is not task completion")
    _ = notice.receive(.active, enabled: true)
    _ = notice.receive(.unknown, enabled: false)
    try require(!notice.receive(.finished, enabled: true), "Disabling notification resets activity")

    _ = notice.receive(.active, enabled: true, activeServers: ["A"], liveServers: ["A", "B"])
    _ = notice.receive(.unknown, enabled: true, liveServers: ["A", "B"])
    try require(!notice.receive(.finished, enabled: true, liveServers: ["B"]), "Another server's old completed log must not turn a process exit into completion")
    _ = notice.receive(.active, enabled: true, activeServers: ["B"], liveServers: ["B"])
    try require(notice.receive(.finished, enabled: true, liveServers: ["B"]), "A live observed server can still complete normally")

    _ = notice.receive(.active, enabled: true, activeServers: ["A", "B"], liveServers: ["A", "B"])
    _ = notice.receive(.active, enabled: true, activeServers: ["B"], liveServers: ["A", "B"])
    try require(notice.receive(.finished, enabled: true, liveServers: ["B"]), "An already finished worker exiting must not suppress the final worker’s completion")

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("config.toml")
    let watcher = ConfigurationWatcher()
    watcher.start(paths: [file])
    defer { watcher.stop() }
    try require(watcher.errorMessage == nil, "Existing directory must be watched even before file creation")
    try Data("first".utf8).write(to: file, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    let first = watcher.revision
    try require(first > 0, "Atomic file creation triggers reload")
    try Data("replacement".utf8).write(to: file, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(watcher.revision > first, "Watching the parent survives atomic file replacement")
    let second = watcher.revision
    let handle = try FileHandle(forWritingTo: file)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data("inplace".utf8))
    try handle.close()
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(watcher.revision > second, "In-place edits to existing files also trigger reload")
    let third = watcher.revision
    try Data("unrelated".utf8).write(to: directory.appendingPathComponent("unrelated.log"), options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(watcher.revision == third, "Unrelated directory writes must not reread configuration")
    watcher.stop()
    try Data("stopped".utf8).write(to: file, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(watcher.revision == third, "Stopping cancels future reloads")
    print("Background features tests passed")
}
