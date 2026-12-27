import Foundation

let defaultProxyHost = "127.0.0.1"
let defaultProxyPort = "7890"
let defaultBypassEntries: [String] = {
    var entries = ["localhost", "127.0.0.1", "::1", "<local>", "*.local", "10.0.0.0/8"]
    #if LOCAL_BYPASS
    entries += localBypassEntries
    #endif
    entries += ["*.aliyuncs.com", "*.cn", "*.volces.com", "*.baidubce.com", "*.deepseek.com", "*.kimi.com", "*.minimaxi.com", "*.qq.com"]
    var seen = Set<String>()
    return entries.filter { seen.insert($0).inserted }
}()
let builtInBypassRules = Set(defaultBypassEntries)

// Only the JSON record has optional fields. Runtime changes replace one complete value.
struct ProxyPreferences: Equatable {
    var proxyHost: String
    var proxyPort: String
    var bypassEntries: [String]
    var hasManuallySavedProxySettings: Bool
    var guardSettings: LaunchGuardSettings
    var relaunchAfterGuardExit: Bool
    var autoSyncCodexEnvironment: Bool
    var keepAwakeDuringTasks: Bool
    var keepAwakeOnPower: Bool
    var keepAwakeOnLidOpen: Bool
    var pauseManualWakeOnLidClose: Bool
    var notifyWhenTasksFinish: Bool
    var startHidden: Bool
    var closeToMenuBar: Bool
    var trayStyle: TrayStyle
    var serviceCheckMinutes: ServiceCheckInterval
    var notifyProxyChanges: Bool

    static let initial = ProxySettings(proxyHost: defaultProxyHost, proxyPort: defaultProxyPort, bypassList: defaultBypassEntries,
                                       hasManuallySavedProxySettings: false, trayStyle: .panel).resolved

    func matches(_ configuration: ProxyConfiguration) -> Bool {
        normalizedProxyHost(from: proxyHost) == configuration.host && Int(proxyPort) == configuration.port && bypassEntries == configuration.bypass
    }

    var fileValue: ProxySettings {
        ProxySettings(proxyHost: proxyHost, proxyPort: proxyPort, bypassList: bypassEntries,
                      hasManuallySavedProxySettings: hasManuallySavedProxySettings, launchGuard: guardSettings,
                      autoSyncCodexEnvironment: autoSyncCodexEnvironment, keepAwakeDuringTasks: keepAwakeDuringTasks, keepAwakeOnPower: keepAwakeOnPower,
                      keepAwakeOnLidOpen: keepAwakeOnLidOpen, pauseManualWakeOnLidClose: pauseManualWakeOnLidClose,
                      notifyWhenTasksFinish: notifyWhenTasksFinish, startHidden: startHidden, closeToMenuBar: closeToMenuBar, trayStyle: trayStyle,
                      serviceCheckMinutes: serviceCheckMinutes, notifyProxyChanges: notifyProxyChanges, relaunchAfterGuardExit: relaunchAfterGuardExit)
    }
}

extension ProxySettings {
    var resolved: ProxyPreferences {
        ProxyPreferences(proxyHost: proxyHost, proxyPort: proxyPort, bypassEntries: normalizedEntries(from: bypassList.joined(separator: "\n")),
                         hasManuallySavedProxySettings: hasManuallySavedProxySettings, guardSettings: launchGuard ?? LaunchGuardSettings(),
                         relaunchAfterGuardExit: relaunchAfterGuardExit ?? false, autoSyncCodexEnvironment: autoSyncCodexEnvironment ?? false,
                         keepAwakeDuringTasks: keepAwakeDuringTasks ?? false, keepAwakeOnPower: keepAwakeOnPower ?? false,
                         keepAwakeOnLidOpen: keepAwakeOnLidOpen ?? false, pauseManualWakeOnLidClose: pauseManualWakeOnLidClose ?? false,
                         notifyWhenTasksFinish: notifyWhenTasksFinish ?? false, startHidden: startHidden ?? false, closeToMenuBar: closeToMenuBar ?? true,
                         trayStyle: trayStyle ?? .menu, serviceCheckMinutes: serviceCheckMinutes ?? .fiveMinutes, notifyProxyChanges: notifyProxyChanges ?? false)
    }
}

func normalizedEntries(from value: String) -> [String] {
    var seen = Set<String>()
    return value
        .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && seen.insert($0).inserted }
}
