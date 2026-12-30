import Foundation
import Darwin

struct LaunchGuardSettings: Codable, Equatable {
    var enabled = false
    var controller = "http://127.0.0.1:9090"
    var secret = ""
}

enum TrayStyle: String, Codable { case menu, panel }

struct ProxySettings: Codable, Equatable {
    var proxyHost: String
    var proxyPort: String
    var bypassList: [String]
    var hasManuallySavedProxySettings: Bool
    var launchGuard: LaunchGuardSettings? = nil
    var autoSyncCodexEnvironment: Bool? = nil
    var keepAwakeDuringTasks: Bool? = nil
    var keepAwakeOnPower: Bool? = nil
    var keepAwakeOnLidOpen: Bool? = nil
    var pauseManualWakeOnLidClose: Bool? = nil
    var notifyWhenTasksFinish: Bool? = nil
    var startHidden: Bool? = nil
    var closeToMenuBar: Bool? = nil
    var trayStyle: TrayStyle? = nil
    var serviceCheckMinutes: ServiceCheckInterval? = nil
    var notifyProxyChanges: Bool? = nil
    var relaunchAfterGuardExit: Bool? = nil

    func shouldAutoSyncEnvironment(comparedTo previous: ProxySettings) -> Bool {
        autoSyncCodexEnvironment == true && (previous.autoSyncCodexEnvironment != true ||
            proxyHost != previous.proxyHost || proxyPort != previous.proxyPort || bypassList != previous.bypassList)
    }
}

enum ProxySettingsFileError: LocalizedError {
    case invalidFile
    case tooLarge
    case changedExternally
    case system(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidFile: return "配置文件不是普通文件或格式无效"
        case .tooLarge: return "配置文件超过 1 MiB"
        case .changedExternally: return "配置文件已被其他程序修改或删除"
        case .system(let code): return "文件操作失败：\(String(cString: strerror(code)))（\(code)）"
        }
    }
}

let proxySettingsMaximumSize = 1024 * 1024
private let obsoleteSettingsKeys = ["hasAddedPrivateNetworkBypassV1", "hasAddedDomesticModelBypassV1"]

// String(data:encoding:) can discard the UTF-8 BOM. Reject bad bytes without losing a valid prefix.
func configurationText(_ data: Data) -> String? {
    let text = String(decoding: data, as: UTF8.self)
    return text.utf8.elementsEqual(data) ? text : nil
}

// Validate the open descriptor so a file replacement cannot turn the read into a blocking pipe.
func readProxySettingsData(_ url: URL) throws -> Data? {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 {
        if errno == ENOENT { return nil }
        throw ProxySettingsFileError.system(errno)
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw ProxySettingsFileError.system(errno) }
    guard (info.st_mode & S_IFMT) == S_IFREG else { throw ProxySettingsFileError.invalidFile }
    guard info.st_size <= proxySettingsMaximumSize else { throw ProxySettingsFileError.tooLarge }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count < 0 { if errno == EINTR { continue }; throw ProxySettingsFileError.system(errno) }
        if count == 0 { break }
        result.append(contentsOf: buffer.prefix(count))
        guard result.count <= proxySettingsMaximumSize else { throw ProxySettingsFileError.tooLarge }
    }
    return result
}

func settingsData(_ settings: ProxySettings, preserving existing: Data?) throws -> Data {
    let encoded = try JSONEncoder().encode(settings)
    guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { throw ProxySettingsFileError.invalidFile }
    for key in ["launchGuard", "autoSyncCodexEnvironment", "keepAwakeDuringTasks", "keepAwakeOnPower", "keepAwakeOnLidOpen", "pauseManualWakeOnLidClose", "notifyWhenTasksFinish", "startHidden", "closeToMenuBar", "trayStyle", "serviceCheckMinutes", "notifyProxyChanges", "relaunchAfterGuardExit"] where object[key] == nil {
        object[key] = NSNull()
    }
    if let existing = existing {
        // Decode before merging so malformed or incomplete files are never overwritten.
        _ = try JSONDecoder().decode(ProxySettings.self, from: existing)
        guard let old = try JSONSerialization.jsonObject(with: existing) as? [String: Any] else { throw ProxySettingsFileError.invalidFile }
        for (key, value) in old where object[key] == nil { object[key] = value }
        if let oldGuard = old["launchGuard"] as? [String: Any], let newGuard = object["launchGuard"] as? [String: Any] {
            object["launchGuard"] = oldGuard.merging(newGuard) { _, newValue in newValue }
        }
    }
    for key in obsoleteSettingsKeys { object.removeValue(forKey: key) }
    var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0a)
    guard data.count <= proxySettingsMaximumSize else { throw ProxySettingsFileError.tooLarge }
    return data
}

func writePrivateConfigurationData(_ data: Data, to url: URL, previous: Data?) throws {
    guard data.count <= proxySettingsMaximumSize else { throw ProxySettingsFileError.tooLarge }
    let parent = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let temporary = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ProxySettingsFileError.system(errno) }
    defer { close(fd); unlink(temporary.path) }
    try data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let count = write(fd, base.advanced(by: offset), bytes.count - offset)
            if count < 0 { if errno == EINTR { continue }; throw ProxySettingsFileError.system(errno) }
            guard count > 0 else { throw ProxySettingsFileError.invalidFile }
            offset += count
        }
    }
    guard fsync(fd) == 0 else { throw ProxySettingsFileError.system(errno) }
    if previous == nil {
        guard renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, url.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ProxySettingsFileError.changedExternally }
            throw ProxySettingsFileError.system(errno)
        }
    } else {
        guard try readProxySettingsData(url) == previous else { throw ProxySettingsFileError.changedExternally }
        guard rename(temporary.path, url.path) == 0 else { throw ProxySettingsFileError.system(errno) }
    }
}

// A failed update must not consume the previous undo point.
func replaceWithPrivateBackup(_ data: Data, at url: URL, previous: Data, backup: URL, previousBackup: Data?) throws {
    guard url.resolvingSymlinksInPath() != backup.resolvingSymlinksInPath() else { throw ProxySettingsFileError.invalidFile }
    try writePrivateConfigurationData(previous, to: backup, previous: previousBackup)
    do {
        try writePrivateConfigurationData(data, to: url, previous: previous)
    } catch {
        if let previousBackup { try writePrivateConfigurationData(previousBackup, to: backup, previous: previous) }
        throw error
    }
}

private func loadExistingProxySettings(_ data: Data, fileURL: URL) throws -> ProxySettings {
    let settings = try JSONDecoder().decode(ProxySettings.self, from: data)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProxySettingsFileError.invalidFile }
    if obsoleteSettingsKeys.contains(where: { object[$0] != nil }) {
        try writePrivateConfigurationData(settingsData(settings, preserving: data), to: fileURL, previous: data)
    }
    return settings
}

func loadOrCreateProxySettings(fileURL: URL, legacyDefaults: UserDefaults, fallback: ProxySettings) throws -> (settings: ProxySettings, isFirstInstall: Bool) {
    if let data = try readProxySettingsData(fileURL) {
        return (try loadExistingProxySettings(data, fileURL: fileURL), false)
    }
    var settings = fallback
    let host = legacyDefaults.string(forKey: "proxyHost")
    let port = legacyDefaults.string(forKey: "proxyPort")
    let bypass = legacyDefaults.string(forKey: "bypassList")
    let locked = legacyDefaults.object(forKey: "hasManuallySavedProxySettings")
    let isFirstInstall = host == nil && port == nil && bypass == nil && locked == nil
    if isFirstInstall {
        settings.launchGuard = LaunchGuardSettings(enabled: true)
        settings.relaunchAfterGuardExit = true
        settings.autoSyncCodexEnvironment = true
        settings.keepAwakeDuringTasks = true
        settings.pauseManualWakeOnLidClose = true
        settings.startHidden = true
        settings.closeToMenuBar = true
        settings.trayStyle = .panel
    }
    settings.proxyHost = host ?? fallback.proxyHost
    settings.proxyPort = port ?? fallback.proxyPort
    if let list = bypass { settings.bypassList = normalizedEntries(from: list) }
    if locked != nil { settings.hasManuallySavedProxySettings = legacyDefaults.bool(forKey: "hasManuallySavedProxySettings") }
    do { try writePrivateConfigurationData(settingsData(settings, preserving: nil), to: fileURL, previous: nil) }
    catch ProxySettingsFileError.changedExternally {
        guard let data = try readProxySettingsData(fileURL) else { throw ProxySettingsFileError.changedExternally }
        return (try loadExistingProxySettings(data, fileURL: fileURL), false)
    }
    return (settings, isFirstInstall)
}

func saveProxySettings(_ settings: ProxySettings, fileURL: URL, expected: ProxySettings? = nil) throws {
    let old = try readProxySettingsData(fileURL)
    if let expected = expected {
        guard let old = old, try JSONDecoder().decode(ProxySettings.self, from: old) == expected else { throw ProxySettingsFileError.changedExternally }
    }
    try writePrivateConfigurationData(settingsData(settings, preserving: old), to: fileURL, previous: old)
}

func readProxySettings(fileURL: URL) throws -> ProxySettings {
    guard let data = try readProxySettingsData(fileURL) else { throw CocoaError(.fileNoSuchFile) }
    return try JSONDecoder().decode(ProxySettings.self, from: data)
}
