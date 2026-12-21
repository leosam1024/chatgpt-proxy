import Foundation

func runConfigurationTransferTests() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-transfer-tests-\(UUID().uuidString)")
    let file = directory.appendingPathComponent("chatgpt-proxy.json")
    defer { try? FileManager.default.removeItem(at: directory) }
    func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "ConfigurationTransferTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let original = ProxySettings(proxyHost: "", proxyPort: "7890", bypassList: ["localhost", "*.example.test"],
        hasManuallySavedProxySettings: true,
        launchGuard: LaunchGuardSettings(enabled: true, controller: "http://127.0.0.1:9090", secret: "local-secret"),
        autoSyncCodexEnvironment: true, keepAwakeDuringTasks: true, notifyProxyChanges: true, relaunchAfterGuardExit: true)
    let exported = try ConfigurationTransfer.exportData(original)
    let text = String(decoding: exported, as: UTF8.self)
    try check(!text.contains("local-secret") && !text.contains("secret") && !text.contains("autoSyncCodexEnvironment") && !text.contains("keepAwakeDuringTasks") && !text.contains("notifyProxyChanges") && !text.contains("relaunchAfterGuardExit"), "Portable export must omit credentials and local automatic behavior")
    try check(text.contains("\n  ") && exported.last == 10, "Export should be formatted JSON")
    var receiver = original
    receiver.proxyHost = "192.168.1.2"
    receiver.proxyPort = "7897"
    receiver.launchGuard = LaunchGuardSettings(enabled: false, controller: "http://127.0.0.1:9097", secret: "receiver-secret")
    receiver.autoSyncCodexEnvironment = false
    receiver.keepAwakeDuringTasks = false
    receiver.notifyProxyChanges = false
    receiver.relaunchAfterGuardExit = false
    let imported = try ConfigurationTransfer.importedSettings(from: exported, preserving: receiver)
    try check(imported.proxyHost == "" && imported.proxyPort == "7890" && imported.bypassList == original.bypassList, "Proxy settings must import")
    try check(imported.launchGuard?.secret == "receiver-secret" && imported.launchGuard?.enabled == false && imported.launchGuard?.controller == "http://127.0.0.1:9090", "Import must preserve recipient credentials and guard switch")
    try check(imported.autoSyncCodexEnvironment == false && imported.keepAwakeDuringTasks == false && imported.relaunchAfterGuardExit == false, "Import must preserve local automatic actions")
    try saveProxySettings(receiver, fileURL: file)
    let before = try Data(contentsOf: file)
    try ConfigurationTransfer.importData(exported, fileURL: file, expected: receiver)
    let backup = ConfigurationTransfer.backupURL(for: file)
    try check(try Data(contentsOf: backup) == before, "Import must back up previous file")
    let permissions = try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber
    try check(permissions?.intValue == 0o600, "Backup contains credentials and must be private")
    let restored = try ConfigurationTransfer.restore(fileURL: file, expected: imported)
    try check(restored == receiver && (try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: file))) == receiver, "Restore must recover complete local settings")
    let undoneRestore = try ConfigurationTransfer.restore(fileURL: file, expected: receiver)
    try check(undoneRestore == imported, "Restore must itself be undoable")
    do {
        _ = try ConfigurationTransfer.importData(exported, fileURL: file, expected: receiver)
        throw NSError(domain: "ConfigurationTransferTests", code: 2)
    } catch ProxySettingsFileError.changedExternally { }
    var invalid = try JSONSerialization.jsonObject(with: exported) as! [String: Any]
    invalid["launchGuard"] = ["enabled": true, "controller": "http://127.0.0.1:1234", "secret": "foreign-secret"]
    invalid["autoSyncCodexEnvironment"] = true
    invalid["keepAwakeDuringTasks"] = true
    invalid["notifyWhenTasksFinish"] = true
    invalid["startHidden"] = true
    invalid["notifyProxyChanges"] = true
    let injected = try ConfigurationTransfer.importedSettings(from: JSONSerialization.data(withJSONObject: invalid), preserving: receiver)
    try check(injected == imported, "Unknown credential and automatic-action fields must not import")
    invalid["proxyHost"] = "http://127.0.0.1"
    do {
        _ = try ConfigurationTransfer.importedSettings(from: JSONSerialization.data(withJSONObject: invalid), preserving: receiver)
        throw NSError(domain: "ConfigurationTransferTests", code: 3)
    } catch is ConfigurationTransferError { }
    invalid["proxyHost"] = ""
    invalid["bypassList"] = ["*.example.test\nHTTP_PROXY=bad"]
    do {
        _ = try ConfigurationTransfer.importedSettings(from: JSONSerialization.data(withJSONObject: invalid), preserving: receiver)
        throw NSError(domain: "ConfigurationTransferTests", code: 4)
    } catch is ConfigurationTransferError { }
    let unchanged = try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: file))
    try check(unchanged == imported, "Rejected imports must leave settings untouched")
    var allEnabled = imported
    allEnabled.autoSyncCodexEnvironment = true
    allEnabled.keepAwakeDuringTasks = true
    allEnabled.notifyWhenTasksFinish = true
    allEnabled.startHidden = true
    allEnabled.closeToMenuBar = false
    allEnabled.trayStyle = .panel
    allEnabled.notifyProxyChanges = true
    try saveProxySettings(allEnabled, fileURL: file, expected: imported)
    let oldBackup = ProxySettings(proxyHost: "", proxyPort: "7890", bypassList: [], hasManuallySavedProxySettings: true)
    try JSONEncoder().encode(oldBackup).write(to: backup)
    let restoredOld = try ConfigurationTransfer.restore(fileURL: file, expected: allEnabled)
    try check(restoredOld == oldBackup && (try readProxySettings(fileURL: file)) == oldBackup, "Restoring absent optional fields must clear current true values on disk")
    var expanded = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    expanded["futureField"] = "local"
    let localBytes = try JSONSerialization.data(withJSONObject: expanded)
    try localBytes.write(to: file)
    expanded["futureField"] = "saved"
    let savedBytes = try JSONSerialization.data(withJSONObject: expanded)
    try savedBytes.write(to: backup)
    _ = try ConfigurationTransfer.restore(fileURL: file, expected: oldBackup)
    try check(try Data(contentsOf: file) == savedBytes && Data(contentsOf: backup) == localBytes, "Restore must swap complete files including unknown fields")
    expanded["bypassList"] = [String(repeating: "x", count: 1_048_400)]
    let compact = try JSONSerialization.data(withJSONObject: expanded)
    try check(compact.count < 1_048_576, "The portable input fits before formatting")
    do {
        _ = try ConfigurationTransfer.importData(compact, fileURL: file, expected: oldBackup)
        throw NSError(domain: "ConfigurationTransferTests", code: 7)
    } catch ProxySettingsFileError.tooLarge { }
    try check(try Data(contentsOf: file) == savedBytes && Data(contentsOf: backup) == localBytes, "Oversized merged settings must preserve both live settings and recovery point")
    var invalidExport = original
    invalidExport.launchGuard?.controller = "http://127.0.0.1:9090/?secret=do-not-export"
    do {
        _ = try ConfigurationTransfer.exportData(invalidExport)
        throw NSError(domain: "ConfigurationTransferTests", code: 5)
    } catch is ConfigurationTransferError { }
    try FileManager.default.removeItem(at: backup)
    try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: file)
    do {
        _ = try ConfigurationTransfer.restore(fileURL: file, expected: oldBackup)
        throw NSError(domain: "ConfigurationTransferTests", code: 6)
    } catch is ProxySettingsFileError { }
    try check((try readProxySettings(fileURL: file)) == oldBackup, "Rejected symbolic backup must not change live settings")

    let resetFile = directory.appendingPathComponent("reset/chatgpt-proxy.json")
    let resetBackup = ConfigurationTransfer.backupURL(for: resetFile)
    var local = original
    local.proxyHost = "192.168.1.5"
    local.proxyPort = "7897"
    local.bypassList = ["localhost", "*.example.test", "*.QQ.COM"]
    try saveProxySettings(local, fileURL: resetFile)
    var plan = ProxyReset(original: local, rules: local.bypassList)
    try check(try ConfigurationTransfer.reset(plan, fileURL: resetFile) == local && !FileManager.default.fileExists(atPath: resetBackup.path),
              "An empty selection must not change settings or consume the backup slot")
    plan.resetEndpoint = true
    var expected = local
    expected.proxyHost = "127.0.0.1"
    expected.proxyPort = "7890"
    expected.hasManuallySavedProxySettings = false
    try check(plan.result == expected, "Resetting the endpoint must unlock the port and leave all rules and preferences intact")
    plan.resetEndpoint = false
    plan.removeCustom = true
    try check(plan.result.bypassList == ["localhost", "*.QQ.COM"], "Removing custom rules must not reinstate missing built-in entries")
    plan.removeCustom = false
    plan.restoreBuiltIn = true
    expected = local
    expected.bypassList = defaultBypassEntries + ["*.example.test"]
    let reset = try ConfigurationTransfer.reset(plan, fileURL: resetFile)
    try check(reset == expected && (try readProxySettings(fileURL: resetFile)) == expected && reset.shouldAutoSyncEnvironment(comparedTo: local),
              "Restoring built-ins preserves custom rules, proxy, lock, guard credentials and auto-sync")
    plan.removeCustom = true
    try check(plan.result.bypassList == defaultBypassEntries, "A full rule reset must require explicit custom-rule removal")
    do {
        _ = try ConfigurationTransfer.reset(plan, fileURL: resetFile)
        throw NSError(domain: "ConfigurationTransferTests", code: 8)
    } catch ProxySettingsFileError.changedExternally { }
    try check(try ConfigurationTransfer.restore(fileURL: resetFile, expected: reset) == local, "A stale reset must leave the current configuration and its undo backup intact")
    print("Configuration transfer tests passed")
}
