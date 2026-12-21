import Foundation

private struct PortableProxySettings: Codable {
    let proxyHost: String
    let proxyPort: String
    let bypassList: [String]
    let hasManuallySavedProxySettings: Bool
    let launchGuardController: String?
}

enum ConfigurationTransferError: LocalizedError {
    case invalid(String)
    case missingBackup

    var errorDescription: String? {
        switch self {
        case .invalid(let detail): return "无法导入配置：\(detail)"
        case .missingBackup: return "尚无可还原的本机配置备份"
        }
    }
}

struct ProxyReset: Identifiable {
    let id = UUID()
    let original: ProxySettings
    let builtIn: [String]
    let custom: [String]
    var resetEndpoint = false
    var restoreBuiltIn = false
    var removeCustom = false

    init(original: ProxySettings, rules: [String]) {
        self.original = original
        builtIn = rules.filter { builtInBypassRules.contains($0.lowercased()) }
        custom = rules.filter { !builtInBypassRules.contains($0.lowercased()) }
    }

    var endpointIsDefault: Bool {
        original.proxyHost == defaultProxyHost && original.proxyPort == defaultProxyPort && !original.hasManuallySavedProxySettings
    }

    var result: ProxySettings {
        var settings = original
        if resetEndpoint {
            settings.proxyHost = defaultProxyHost
            settings.proxyPort = defaultProxyPort
            settings.hasManuallySavedProxySettings = false
        }
        if restoreBuiltIn || removeCustom {
            settings.bypassList = (restoreBuiltIn ? defaultBypassEntries : builtIn) + (removeCustom ? [] : custom)
        }
        return settings
    }
}

enum ConfigurationTransfer {
    static func exportData(_ settings: ProxySettings) throws -> Data {
        let portable = PortableProxySettings(proxyHost: settings.proxyHost, proxyPort: settings.proxyPort,
            bypassList: settings.bypassList, hasManuallySavedProxySettings: settings.hasManuallySavedProxySettings,
            launchGuardController: settings.launchGuard?.controller)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(portable)
        data.append(0x0a)
        _ = try importedSettings(from: data, preserving: settings)
        return data
    }

    static func importedSettings(from data: Data, preserving current: ProxySettings) throws -> ProxySettings {
        guard data.count <= proxySettingsMaximumSize else { throw ConfigurationTransferError.invalid("文件超过 1 MiB") }
        let portable = try JSONDecoder().decode(PortableProxySettings.self, from: data)
        guard normalizedProxyHost(from: portable.proxyHost) != nil,
              let port = Int(portable.proxyPort), (1...65535).contains(port),
              !portable.proxyPort.isEmpty, portable.proxyPort.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw ConfigurationTransferError.invalid("代理地址或端口无效")
        }
        guard portable.bypassList.allSatisfy({ entry in
            !entry.isEmpty && !entry.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || ",;\"'=".unicodeScalars.contains($0)
            })
        }) else { throw ConfigurationTransferError.invalid("跳过代理规则包含空格、引号、等号或分隔符") }
        if let controller = portable.launchGuardController, launchGuardControllerURL(controller) == nil {
            throw ConfigurationTransferError.invalid("Clash 控制地址必须为本机 HTTP 控制接口")
        }
        // Automatic actions and credentials belong to this Mac, not the shared configuration.
        var imported = current
        imported.proxyHost = portable.proxyHost
        imported.proxyPort = portable.proxyPort
        imported.bypassList = portable.bypassList
        imported.hasManuallySavedProxySettings = portable.hasManuallySavedProxySettings
        if let controller = portable.launchGuardController {
            var guardSettings = imported.launchGuard ?? LaunchGuardSettings()
            guardSettings.controller = controller
            imported.launchGuard = guardSettings
        }
        return imported
    }

    static func backupURL(for fileURL: URL) -> URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("chatgpt-proxy.before-restore.json")
    }

    @discardableResult
    static func importData(_ data: Data, fileURL: URL, expected: ProxySettings) throws -> ProxySettings {
        let settings = try importedSettings(from: data, preserving: expected)
        try replace(settings, fileURL: fileURL, expected: expected)
        return settings
    }

    static func reset(_ plan: ProxyReset, fileURL: URL) throws -> ProxySettings {
        let updated = plan.result
        guard updated != plan.original else { return updated }
        try replace(updated, fileURL: fileURL, expected: plan.original)
        return updated
    }

    @discardableResult
    static func restore(fileURL: URL, expected: ProxySettings) throws -> ProxySettings {
        let backup = backupURL(for: fileURL)
        guard let data = try readProxySettingsData(backup) else { throw ConfigurationTransferError.missingBackup }
        let settings = try JSONDecoder().decode(ProxySettings.self, from: data)
        try replace(settings, fileURL: fileURL, expected: expected, restoring: data)
        return settings
    }

    private static func replace(_ settings: ProxySettings, fileURL: URL, expected: ProxySettings, restoring backupData: Data? = nil) throws {
        guard let current = try readProxySettingsData(fileURL),
              try JSONDecoder().decode(ProxySettings.self, from: current) == expected else { throw ProxySettingsFileError.changedExternally }
        let backup = backupURL(for: fileURL)
        let previousBackup = try readProxySettingsData(backup)
        if let backupData, previousBackup != backupData { throw ProxySettingsFileError.changedExternally }
        // Restore the original bytes, including fields unknown to this version. Imports retain local extensions.
        let replacement = try backupData ?? settingsData(settings, preserving: current)
        try writePrivateConfigurationData(current, to: backup, previous: previousBackup)
        do {
            try writePrivateConfigurationData(replacement, to: fileURL, previous: current)
        } catch {
            if let previousBackup { try writePrivateConfigurationData(previousBackup, to: backup, previous: current) }
            throw error
        }
    }
}
