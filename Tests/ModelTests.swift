import Foundation

@MainActor
func runModelTests() async throws {
    func check(_ value: Bool, _ description: String) throws {
        if !value { throw NSError(domain: "ProxyModel", code: 1, userInfo: [NSLocalizedDescriptionKey: description]) }
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("chatgpt-proxy.json")
    let original = ProxySettings(proxyHost: "", proxyPort: "7890", bypassList: ["localhost", "*.example.test"], hasManuallySavedProxySettings: true,
                                 serviceCheckMinutes: .manual)
    try saveProxySettings(original, fileURL: url)
    let model = ProxyModel(settingsFileURL: url)
    model.savedSettings = original
    model.preferences = original.resolved
    model.settingsLoaded = true
    let backup = ConfigurationTransfer.backupURL(for: url)
    let alias = dir.appendingPathComponent("another.json")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
    try check(!model.canExportConfiguration(to: url) && !model.canExportConfiguration(to: backup) && !model.canExportConfiguration(to: alias),
              "A portable export cannot replace live settings or their backup")
    try check(model.canExportConfiguration(to: dir.appendingPathComponent("shared.json")), "A separate export file is allowed")

    model.preferences.notifyWhenTasksFinish = true
    let written = try readProxySettings(fileURL: url)
    try check(written.notifyWhenTasksFinish == true && written.resolved == model.preferences && !model.windowVisible, "Menu-only edits persist without a SwiftUI window")
    try check(!model.isWaitingForEnvironmentSync && model.serviceCheckTimer == nil, "Unrelated preferences must not schedule writes or probes")
    try Data("{".utf8).write(to: url, options: .atomic)
    model.reloadSettingsFromDisk()
    try check(model.settingsStorageError != nil && model.preferences == written.resolved, "Invalid external edits keep the last usable preferences")
    try JSONEncoder().encode(written).write(to: url, options: .atomic)
    model.reloadSettingsFromDisk()
    try check(model.settingsStorageError == nil, "Repairing the file restores automatic saves")

    var updated = written
    updated.proxyPort = "7897"
    try saveProxySettings(updated, fileURL: url, expected: written)
    model.preferences.proxyPort = "7891"
    try check(model.settingsStorageError != nil && (try readProxySettings(fileURL: url)) == updated, "Never overwrite a different on-disk revision")
    model.reloadSettingsFromDisk(discardingEdits: true)
    try check(model.settingsStorageError == nil && model.preferences.proxyPort == "7897", "Explicit reload applies the disk revision")

    let request = LaunchRequest(configuration: ProxyConfiguration(host: "127.0.0.1", port: 7897, bypass: updated.bypassList),
                                networkRevision: model.networkRevision)
    try check(model.isCurrentLaunchRequest(request), "Empty host uses the tested loopback endpoint")
    model.preferences.bypassEntries.append("*.test")
    try check(!model.isCurrentLaunchRequest(request), "Changed bypass rules invalidate a pending restart")
    model.preferences.bypassEntries = updated.bypassList
    model.suspendNetworkChecksForSleep()
    try check(!model.isCurrentLaunchRequest(request), "A stale confirmation cannot authorize a restart on a different network")

    model.preferences.autoSyncCodexEnvironment = true
    let beforeError = try Data(contentsOf: url)
    try check(model.isWaitingForEnvironmentSync, "An edit can schedule sync without a visible window")
    try Data("{".utf8).write(to: url, options: .atomic)
    model.reloadSettingsFromDisk()
    try check(!model.isWaitingForEnvironmentSync && model.environmentSyncFailed, "Invalid settings cancel a pending environment write")
    try beforeError.write(to: url, options: .atomic)
    model.reloadSettingsFromDisk()
    try check(model.isWaitingForEnvironmentSync && !model.environmentSyncFailed, "Restoring the file resumes the interrupted sync")
    model.preferences.autoSyncCodexEnvironment = false
    try check(!model.isWaitingForEnvironmentSync, "Disabling automatic sync must cancel the queued write")

    let guardEnabled = model.preferences.guardSettings.enabled
    try Data("{".utf8).write(to: url, options: .atomic)
    model.preferences.guardSettings.enabled.toggle()
    try check(model.settingsStorageError != nil && model.preferences.guardSettings.enabled == guardEnabled,
              "A menu switch cannot show a policy change the app failed to apply")

    let initial = ProxyModel(settingsFileURL: url)
    initial.preferences.autoSyncCodexEnvironment = true
    initial.preferences.serviceCheckMinutes = .manual
    initial.settingsLoaded = true
    initial.needsInitialPortProbe = true
    initial.showWindow()
    try check(initial.isProbingPorts && !initial.isWaitingForEnvironmentSync, "Wait for initial port selection before syncing")
    initial.hideWindow()
    try check(!initial.isCheckingNetwork && initial.isWaitingForEnvironmentSync && initial.preferences.proxyPort == "7890",
              "Hiding the window before a probe starts keeps the selected port and queues its sync")
    initial.cancelScheduledEnvironmentSync()

    let log = LauncherLog(fileURL: dir.appendingPathComponent("launcher.log"))
    let previous = dir.appendingPathComponent("launcher.previous.log")
    try Data(count: 1_048_577).write(to: log.fileURL)
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: false)
    let unrelated = previous.appendingPathComponent("unrelated")
    try Data().write(to: unrelated)
    do { try await log.append("test") } catch { }
    try check(FileManager.default.fileExists(atPath: unrelated.path), "Log rotation cannot delete a directory")
    try FileManager.default.removeItem(at: previous)
    try await log.append("resumed")
    let logged = try String(contentsOf: log.fileURL, encoding: .utf8)
    try check(logged.hasSuffix("resumed\n") && (try Data(contentsOf: previous)).count == 1_048_577, "A failed rotation preserves the log and the next one can succeed")
    print("Proxy settings lifecycle tests passed")
}
