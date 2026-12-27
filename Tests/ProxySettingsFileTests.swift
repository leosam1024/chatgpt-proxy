import Foundation
import Darwin

func runProxySettingsFileTests() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-settings-tests-\(UUID().uuidString)")
    let url = directory.appendingPathComponent("settings.json")
    let suite = "proxy-settings-tests-\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw NSError(domain: suite, code: 1) }
    defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
    let fallback = ProxySettings(proxyHost: "127.0.0.1", proxyPort: "7890", bypassList: ["fallback"], hasManuallySavedProxySettings: false)
    let cleanURL = directory.appendingPathComponent("clean.json")
    let (fresh, firstInstall) = try loadOrCreateProxySettings(fileURL: cleanURL, legacyDefaults: defaults, fallback: fallback)
    guard firstInstall, try readProxySettings(fileURL: cleanURL) == fresh,
          fresh.startHidden == true, fresh.closeToMenuBar == true, fresh.trayStyle == .panel,
          fresh.autoSyncCodexEnvironment == true, fresh.launchGuard?.enabled == true, fresh.relaunchAfterGuardExit == true,
          fresh.keepAwakeDuringTasks == true, fresh.pauseManualWakeOnLidClose == true,
          fresh.resolved.keepAwakeOnPower == false, fresh.resolved.keepAwakeOnLidOpen == false,
          fresh.resolved.notifyWhenTasksFinish == false, fresh.resolved.notifyProxyChanges == false else { throw NSError(domain: suite, code: 52) }
    var customized = fresh
    customized.startHidden = false
    customized.autoSyncCodexEnvironment = false
    customized.launchGuard?.enabled = false
    customized.trayStyle = .menu
    try saveProxySettings(customized, fileURL: cleanURL, expected: fresh)
    let (reloaded, repeated) = try loadOrCreateProxySettings(fileURL: cleanURL, legacyDefaults: defaults, fallback: fallback)
    guard !repeated, reloaded == customized else { throw NSError(domain: suite, code: 53) }
    defaults.set("custom", forKey: "proxyHost")
    defaults.set("one, two\none", forKey: "bypassList")
    let (migrated, isFirstInstall) = try loadOrCreateProxySettings(fileURL: url, legacyDefaults: defaults, fallback: fallback)
    guard !isFirstInstall, migrated.proxyHost == "custom", migrated.bypassList == ["one", "two"], migrated.proxyPort == "7890" else { throw NSError(domain: suite, code: 2) }
    guard migrated.resolved.relaunchAfterGuardExit == false else { throw NSError(domain: suite, code: 48) }
    guard migrated.resolved.closeToMenuBar == true, migrated.resolved.trayStyle == .menu else { throw NSError(domain: suite, code: 49) }
    guard migrated.resolved.serviceCheckMinutes == .fiveMinutes else { throw NSError(domain: suite, code: 51) }
    guard migrated.resolved.keepAwakeOnLidOpen == false, migrated.resolved.pauseManualWakeOnLidClose == false else { throw NSError(domain: suite, code: 50) }
    var guarded = migrated
    guarded.closeToMenuBar = false
    guarded.trayStyle = .panel
    guarded.serviceCheckMinutes = .oneMinute
    guarded.startHidden = true
    guarded.keepAwakeOnPower = true
    guarded.keepAwakeOnLidOpen = true
    guarded.pauseManualWakeOnLidClose = true
    guarded.relaunchAfterGuardExit = true
    guarded.launchGuard = LaunchGuardSettings(enabled: true, controller: "http://127.0.0.1:9097", secret: "test-only")
    try saveProxySettings(guarded, fileURL: url, expected: migrated)
    guard try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: url)) == guarded else { throw NSError(domain: suite, code: 30) }
    try saveProxySettings(migrated, fileURL: url, expected: guarded)
    guard try readProxySettings(fileURL: url) == migrated else { throw NSError(domain: suite, code: 31) }
    var automatic = migrated
    automatic.autoSyncCodexEnvironment = true
    guard automatic.shouldAutoSyncEnvironment(comparedTo: migrated),
          !automatic.shouldAutoSyncEnvironment(comparedTo: automatic),
          !migrated.shouldAutoSyncEnvironment(comparedTo: automatic) else { throw NSError(domain: suite, code: 32) }
    var changed = automatic
    changed.bypassList.append("*.example.test")
    guard changed.shouldAutoSyncEnvironment(comparedTo: automatic) else { throw NSError(domain: suite, code: 33) }
    changed = automatic
    changed.proxyPort = "7897"
    guard changed.shouldAutoSyncEnvironment(comparedTo: automatic) else { throw NSError(domain: suite, code: 34) }
    changed = automatic
    changed.launchGuard = LaunchGuardSettings(enabled: true)
    guard !changed.shouldAutoSyncEnvironment(comparedTo: automatic) else { throw NSError(domain: suite, code: 35) }
    try saveProxySettings(automatic, fileURL: url, expected: migrated)
    guard try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: url)).autoSyncCodexEnvironment == true else { throw NSError(domain: suite, code: 36) }
    var disabled = automatic
    disabled.autoSyncCodexEnvironment = false
    try saveProxySettings(disabled, fileURL: url, expected: automatic)
    guard try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: url)).autoSyncCodexEnvironment == false else { throw NSError(domain: suite, code: 37) }
    guard migrated.keepAwakeDuringTasks == nil else { throw NSError(domain: suite, code: 38) }
    var awake = disabled
    awake.keepAwakeDuringTasks = true
    try saveProxySettings(awake, fileURL: url, expected: disabled)
    guard try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: url)).keepAwakeDuringTasks == true else { throw NSError(domain: suite, code: 39) }
    disabled.keepAwakeDuringTasks = false
    try saveProxySettings(disabled, fileURL: url, expected: awake)
    guard try JSONDecoder().decode(ProxySettings.self, from: Data(contentsOf: url)).keepAwakeDuringTasks == false else { throw NSError(domain: suite, code: 40) }
    changed = automatic
    changed.keepAwakeDuringTasks = true
    guard !changed.shouldAutoSyncEnvironment(comparedTo: automatic) else { throw NSError(domain: suite, code: 41) }
    guard migrated.notifyProxyChanges == nil, migrated.resolved.notifyProxyChanges == false else { throw NSError(domain: suite, code: 42) }
    var notifications = disabled
    notifications.notifyProxyChanges = true
    guard !notifications.shouldAutoSyncEnvironment(comparedTo: disabled) else { throw NSError(domain: suite, code: 43) }
    try saveProxySettings(notifications, fileURL: url, expected: disabled)
    guard try readProxySettings(fileURL: url).notifyProxyChanges == true else { throw NSError(domain: suite, code: 44) }
    try saveProxySettings(disabled, fileURL: url, expected: notifications)
    guard try readProxySettings(fileURL: url).notifyProxyChanges == nil else { throw NSError(domain: suite, code: 45) }
    let data = try Data(contentsOf: url)
    guard data.last == 10, String(data: data, encoding: .utf8)?.contains("\n  ") == true else { throw NSError(domain: suite, code: 3) }
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    guard (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600 else { throw NSError(domain: suite, code: 4) }
    var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    object["futureField"] = ["value": 42]
    object["launchGuard"] = ["enabled": false, "controller": "http://127.0.0.1:9090", "secret": "", "futureOption": 42]
    object["hasAddedPrivateNetworkBypassV1"] = true
    object["hasAddedDomesticModelBypassV1"] = false
    object["hasManuallySavedProxySettings"] = true
    object["bypassList"] = ["custom.example", "*.custom.test"]
    try JSONSerialization.data(withJSONObject: object).write(to: url)
    let cleaned = try loadOrCreateProxySettings(fileURL: url, legacyDefaults: defaults, fallback: fallback).settings
    let cleanedData = try Data(contentsOf: url)
    let cleanedObject = try JSONSerialization.jsonObject(with: cleanedData) as! [String: Any]
    guard cleaned.hasManuallySavedProxySettings, cleaned.bypassList == ["custom.example", "*.custom.test"],
          cleaned.proxyHost == "custom", cleaned.proxyPort == "7890",
          (cleanedObject["futureField"] as? [String: Int])?["value"] == 42,
          (cleanedObject["launchGuard"] as? [String: Any])?["futureOption"] as? Int == 42,
          ["hasAddedPrivateNetworkBypassV1", "hasAddedDomesticModelBypassV1"].allSatisfy({ cleanedObject[$0] == nil }),
          cleanedData.last == 10, String(data: cleanedData, encoding: .utf8)?.contains("\n  ") == true else { throw NSError(domain: suite, code: 10) }
    object = cleanedObject
    object["hasAddedDomesticModelBypassV1"] = true
    try JSONSerialization.data(withJSONObject: object).write(to: url)
    var updated = cleaned
    updated.proxyPort = "9999"
    try saveProxySettings(updated, fileURL: url, expected: cleaned)
    let saved = try Data(contentsOf: url)
    let savedObject = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
    guard (savedObject["futureField"] as? [String: Int])?["value"] == 42, savedObject["hasAddedDomesticModelBypassV1"] == nil else { throw NSError(domain: suite, code: 5) }
    do { try saveProxySettings(migrated, fileURL: url, expected: cleaned); throw NSError(domain: suite, code: 6) }
    catch ProxySettingsFileError.changedExternally { }
    try Data("{invalid".utf8).write(to: url)
    do { _ = try loadOrCreateProxySettings(fileURL: url, legacyDefaults: defaults, fallback: fallback); throw NSError(domain: suite, code: 11) }
    catch is DecodingError { }
    do { try saveProxySettings(updated, fileURL: url); throw NSError(domain: suite, code: 7) }
    catch is DecodingError { }
    guard try Data(contentsOf: url) == Data("{invalid".utf8) else { throw NSError(domain: suite, code: 8) }
    try FileManager.default.removeItem(at: url)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: directory.appendingPathComponent("missing"))
    do { _ = try loadOrCreateProxySettings(fileURL: url, legacyDefaults: defaults, fallback: fallback); throw NSError(domain: suite, code: 9) }
    catch is ProxySettingsFileError { }
    print("Proxy settings file tests passed")
}
