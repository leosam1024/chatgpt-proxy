import Combine
import Foundation

@MainActor
func runBackgroundFeaturesTests() async throws {
    func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw NSError(domain: "BackgroundFeatures", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let guarded = ProxyModel()
    guarded.preferences.guardSettings.enabled = true
    let disabled = await guarded.reopenAfterGuardExit()
    try require(disabled.0 == nil && disabled.1.contains("已关闭"), "Guard restart must honor the disabled switch")
    guarded.preferences.relaunchAfterGuardExit = true
    guarded.isLaunching = true
    let busy = await guarded.reopenAfterGuardExit()
    try require(busy.0 == nil && guarded.isLaunching, "Never take over an existing launch")
    guarded.isLaunching = false
    guarded.preferences.proxyPort = "0"
    let invalid = await guarded.reopenAfterGuardExit()
    try require(invalid.0 == nil && guarded.statusIsError && guarded.pendingAlert == nil && !guarded.isLaunching, "Invalid settings stop the automatic launch without prompting")

    var health = ProxyHealth()
    let responses = [false, false, true, false, false, false, false, true, true]
    let notices = responses.enumerated().compactMap { index, reachable in
        health.record(reachable: reachable) ? index : nil
    }
    try require(notices == [5, 7], "Only the third consecutive failure and first recovery should notify")

    let model = ProxyModel()
    let fresh = model.preferences.fileValue
    try require(fresh.serviceCheckMinutes == .fiveMinutes && fresh.notifyProxyChanges == false, "Default to foreground service checks every five minutes")
    try require(fresh.autoSyncCodexEnvironment == false && fresh.launchGuard?.enabled == false, "Do not run automatic actions before loading the configuration")
    model.newBypassEntry = "LOCALHOST, api.test;*.extra.test\nAPI.test"
    model.addBypassEntries()
    try require(model.preferences.fileValue.bypassList == fresh.bypassList + ["api.test", "*.extra.test"], "Batch additions preserve order and ignore case-insensitive duplicates")
    model.removeBypassEntry("api.test")
    try require(model.preferences.fileValue.bypassList == fresh.bypassList + ["*.extra.test"], "A removed rule disappears from the saved configuration")
    model.synchronizeProxyIdentity()
    model.automaticServiceSchedule.requestNow()
    try require(model.scheduledServices.isEmpty, "Hidden windows must not probe by default")
    model.preferences.notifyProxyChanges = true
    try require(model.scheduledServices == [.website], "Only probe the website when monitoring in the menu bar")
    let failure = HTTPProbeResult(isReachable: false, latencyMilliseconds: nil, statusCode: nil, failure: "连接超时")
    let overview = ProxyModel()
    let reachable = HTTPProbeResult(isReachable: true, latencyMilliseconds: 100, statusCode: 401, failure: nil)
    overview.serviceResults = [.website: reachable, .codex: reachable, .api: reachable, .custom: failure, .customDirect: reachable]
    try require(overview.serviceOverview == (3, 0, 3), "Count reachable services, not HTTP success codes or inactive providers")
    overview.provider = ProviderEndpoint(name: "custom", url: "https://api.example.org/v1")
    try require(overview.serviceOverview == (3, 1, 4), "Only the configured proxy route contributes to the provider summary")
    overview.preferences.bypassEntries.append("*.example.org")
    try require(overview.serviceOverview == (4, 0, 4), "Changing the bypass rule switches the summary to the direct result")
    try require(overview.monitoredRoute(.custom) == .customDirect && overview.displayedResult(.customDirect)?.latencyMilliseconds == 100, "Use the latency of the matching route")
    overview.removeBypassEntry("*.example.org")
    try require(overview.monitoredState(.custom) == .unreachable && overview.serviceOverview == (3, 1, 4), "Removing a rule immediately restores the cached proxy result in both pages")
    model.portResults[7890] = HTTPProbeResult(isReachable: true, latencyMilliseconds: 250, statusCode: 200, failure: nil)
    model.recordWebsiteResult(failure, host: model.preferences.proxyHost, port: 7890)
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
    model.preferences.proxyPort = "7897"
    model.synchronizeProxyIdentity()
    try require(model.exitIPReport == nil, "Changing proxy endpoint invalidates both exit addresses")
    try require(model.proxyHealth.failures == 0 && model.scheduledServices.isEmpty, "Do not transfer failures to another proxy or probe while editing")
    model.recordWebsiteResult(failure, host: model.preferences.proxyHost, port: 7897)
    model.preferences.notifyProxyChanges = false
    try require(model.proxyHealth.failures == 0, "Disabling alerts clears the failure streak")

    model.settingsLoaded = true
    model.windowVisible = true
    model.preferences.serviceCheckMinutes = .oneMinute
    let previous = Date().addingTimeInterval(-61)
    model.automaticServiceSchedule.postpone(now: previous)
    model.backgroundWebsiteSchedule.postpone(now: previous)
    try require(model.scheduledServices == ServiceKind.allCases, "One-minute monitoring must refresh the website even while its launch cache is still valid")
    model.pendingAlert = .restoreBackup
    model.checkServicesAutomaticallyIfDue()
    try require(model.serviceCheckTimer == nil && !model.isCheckingNetwork, "An open confirmation must not keep rearming the overdue check")
    model.pendingAlert = nil
    model.pendingReset = ProxyReset(original: model.preferences.fileValue, rules: model.preferences.bypassEntries)
    model.checkServicesAutomaticallyIfDue()
    try require(model.serviceCheckTimer == nil && !model.isCheckingNetwork, "Selecting a reset scope must defer automatic checks")
    model.pendingReset = nil
    model.preferences.serviceCheckMinutes = .fifteenMinutes
    model.scheduleNextServiceCheck()
    let scheduled = model.serviceCheckTimer
    try require((scheduled?.fireDate.timeIntervalSinceNow ?? 0) > 830, "Changing interval reschedules the next check relative to the previous one")
    model.hideWindow()
    try require(scheduled?.isValid == false && model.serviceCheckTimer == nil, "Do not wake a hidden app without alerts")
    model.preferences.notifyProxyChanges = true
    model.startNetworkOperation(.scheduled) {}
    model.preferences.serviceCheckMinutes = .manual
    model.automaticServiceSchedule.requestNow()
    model.checkServicesAutomaticallyIfDue()
    try require(model.serviceCheckTimer == nil && !model.isCheckingNetwork, "Manual mode disables automatic background requests even with alerts enabled")

    let recovery = ProxyModel()
    recovery.preferences.serviceCheckMinutes = .manual
    recovery.preferences.proxyPort = "7897"
    recovery.preferences.hasManuallySavedProxySettings = true
    recovery.preferences.notifyProxyChanges = true
    let settings = recovery.preferences.fileValue
    recovery.needsInitialPortProbe = true
    recovery.connectivityCache.record(reachable, host: recovery.preferences.proxyHost, port: 7897)
    recovery.serviceResults[.website] = reachable
    recovery.portResults[7897] = reachable
    recovery.exitIPReport = ExitIPReport(direct: .failure("old"), proxy: .failure("old"))
    _ = recovery.proxyHealth.record(reachable: false)
    recovery.networkEnvironmentDidChange()
    let obsoleteRevision = recovery.networkRevision
    try require(recovery.connectivityCache.checkedAt(host: recovery.preferences.proxyHost, port: 7897) == nil && recovery.serviceResults.isEmpty && recovery.portResults.isEmpty && recovery.exitIPReport == nil, "A path event immediately invalidates every displayed network result and launch cache")
    try require(recovery.isNetworkSettling && !recovery.needsInitialPortProbe && recovery.proxyHealth.failures == 0, "Wait for a stable network without scanning ports or carrying a transient failure streak")
    recovery.networkEnvironmentDidChange()
    recovery.networkEnvironmentDidStabilize(revision: obsoleteRevision)
    try require(recovery.isNetworkSettling, "An obsolete debounce completion must not finish a newer network transition")
    recovery.networkRecoveryTask?.cancel()
    recovery.networkEnvironmentDidStabilize(revision: recovery.networkRevision)
    try require(!recovery.isNetworkSettling && !recovery.isCheckingNetwork && recovery.serviceCheckTimer == nil, "Manual mode invalidates old results but never starts an automatic request")
    try require(recovery.preferences.fileValue == settings, "Network recovery never edits the endpoint, lock or saved settings")
    recovery.suspendNetworkChecksForSleep()
    recovery.networkEnvironmentDidChange()
    try require(recovery.isNetworkSuspended && recovery.networkRecoveryTask == nil && recovery.serviceCheckTimer == nil, "Sleeping suppresses checks and does not arm a new recovery task")
    recovery.resumeNetworkChecksAfterWake()
    try require(!recovery.isNetworkSuspended && recovery.isNetworkSettling, "Wake schedules one stable-path refresh instead of checking immediately")
    recovery.networkRecoveryTask?.cancel()
    recovery.networkEnvironmentDidStabilize(revision: recovery.networkRevision)

    for _ in 0..<ProxyHealth.failureThreshold { _ = recovery.proxyHealth.record(reachable: false) }
    recovery.networkEnvironmentDidChange()
    try require(recovery.proxyHealth.failures == ProxyHealth.failureThreshold && recovery.proxyHealth.record(reachable: true), "Keep an already reported outage across a path switch so its first recovery can notify")
    recovery.networkRecoveryTask?.cancel()
    recovery.networkEnvironmentDidStabilize(revision: recovery.networkRevision)

    let inFlight = ProxyModel()
    inFlight.preferences.serviceCheckMinutes = .manual
    inFlight.startNetworkOperation { await Task.yield() }
    let operation = inFlight.networkOperationID
    inFlight.networkEnvironmentDidChange()
    try require(inFlight.isCheckingNetwork && inFlight.networkOperationID == operation && !inFlight.isAutomaticServiceCheck, "A path change preserves an in-flight manual operation")
    inFlight.isLaunching = true
    inFlight.networkRecoveryTask?.cancel()
    inFlight.networkEnvironmentDidStabilize(revision: inFlight.networkRevision)
    try require(inFlight.isLaunching && inFlight.networkOperationID == operation, "Recovery does not take over a launch")
    inFlight.isLaunching = false
    inFlight.cancelNetworkOperation()

    let cadence = ProxyModel()
    cadence.preferences.notifyProxyChanges = true
    cadence.recordWebsiteResult(reachable, host: cadence.preferences.proxyHost, port: 7890)
    cadence.networkEnvironmentDidChange()
    cadence.networkRecoveryTask?.cancel()
    cadence.networkEnvironmentDidStabilize(revision: cadence.networkRevision)
    try require(cadence.scheduledServices.isEmpty, "A quick network switch must retain the hidden website monitoring deadline")
    cadence.backgroundWebsiteSchedule.requestNow()
    try require(cadence.scheduledServices == [.website], "Hidden monitoring only resumes website checks, not port scans or APIs")
    cadence.windowVisible = true
    try require(cadence.scheduledServices == ServiceKind.allCases, "A visible window refreshes all services after a network transition")
    cadence.startNetworkOperation(.scheduled) {}
    let automaticOperation = cadence.networkOperationID
    cadence.networkEnvironmentDidChange()
    try require(!cadence.isCheckingNetwork && cadence.networkOperationID != automaticOperation, "A superseded automatic check is cancelled before its old results can notify")
    cadence.networkRecoveryTask?.cancel()
    cadence.networkEnvironmentDidStabilize(revision: cadence.networkRevision)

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
    defer { watcher.stop() }
    let replaced = directory.appendingPathComponent("replaced")
    let nested = replaced.appendingPathComponent("config.toml")
    try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
    var changes: [Set<URL>] = []
    watcher.start(paths: [nested]) { changes.append($0) }
    try FileManager.default.moveItem(at: replaced, to: directory.appendingPathComponent("old"))
    try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
    try await Task.sleep(nanoseconds: 700_000_000)
    let beforeCreation = changes.count
    try Data("new".utf8).write(to: nested)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(changes.count > beforeCreation, "A replaced parent still reports creation of a previously missing config file")
    watcher.start(paths: [file, nested]) { changes.append($0) }
    let beforeFirst = changes.count
    try require(watcher.errorMessage == nil, "Existing directory must be watched even before file creation")
    try Data("first".utf8).write(to: file, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    let first = changes.count
    try require(first > beforeFirst && changes.last == [file], "Atomic creation must reload only the affected configuration")
    try Data("replacement".utf8).write(to: file, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(changes.count > first, "Watching the parent survives atomic file replacement")
    let second = changes.count
    let handle = try FileHandle(forWritingTo: file)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data("inplace".utf8))
    try handle.close()
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(changes.count > second, "In-place edits to existing files also trigger reload")
    try Data("both".utf8).write(to: file, options: .atomic)
    try Data("both".utf8).write(to: nested, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(changes.last == [file, nested], "A coalesced update identifies every changed file")
    let third = changes.count
    try Data("unrelated".utf8).write(to: directory.appendingPathComponent("unrelated.log"), options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(changes.count == third, "Unrelated directory writes must not reread configuration")
    watcher.stop()
    try Data("stopped".utf8).write(to: file, options: .atomic)
    try await Task.sleep(nanoseconds: 700_000_000)
    try require(changes.count == third, "Stopping cancels future reloads")
    print("Background features tests passed")
}
