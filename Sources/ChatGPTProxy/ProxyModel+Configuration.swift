import AppKit
import UniformTypeIdentifiers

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

extension ProxyModel {
    func loadSettings() {
        guard !settingsLoaded else { return }
        refreshConfigurationBackup()
        do {
            let (saved, isFirstInstall) = try loadOrCreateProxySettings(fileURL: settingsFileURL, legacyDefaults: .standard, fallback: currentSettings)
            applyLoadedSettings(saved)
            let background = ProcessInfo.processInfo.arguments.contains("--background")
            if isFirstInstall {
                if !loginStartup.enabled { loginStartup.setEnabled(true) }
                // Show the initial port selection once. Subsequent launches use the saved preference.
                beginMonitoring(hidden: background)
            } else if #available(macOS 13, *) {
                beginMonitoring(hidden: startHidden || background)
            } else {
                // The macOS 12 login agent always passes --background, even for a visible login.
                beginMonitoring(hidden: saved.startHidden ?? background)
            }
            // A visible, unlocked launch syncs after selecting the port, not before detection finishes.
            if autoSyncCodexEnvironment && (hasManuallySavedProxySettings || !windowVisible) { scheduleCodexEnvironmentSync() }
        } catch {
            settingsStorageError = error.localizedDescription
            showError("配置读取失败：\(error.localizedDescription)；请检查 ~/.codex/chatgpt-proxy.json 后重新打开。")
        }
    }

    private func beginMonitoring(hidden: Bool) {
        settingsLoaded = true
        configurationWatcher.start(paths: [settingsFileURL] + ((try? codexHomeURL()).map { [$0.appendingPathComponent("config.toml")] } ?? []))
        windowVisible = !hidden
        synchronizeProxyIdentity()
        installation = discoverChatGPTInstallation()
        loadCustomProviderConfiguration()
        needsInitialPortProbe = !hasManuallySavedProxySettings
        automaticServiceSchedule.requestNow()
        checkServicesAutomaticallyIfDue()
    }

    var currentSettings: ProxySettings {
        ProxySettings(proxyHost: proxyHost, proxyPort: proxyPort, bypassList: bypassEntries,
                      hasManuallySavedProxySettings: hasManuallySavedProxySettings, launchGuard: guardSettings,
                      autoSyncCodexEnvironment: autoSyncCodexEnvironment, keepAwakeDuringTasks: keepAwakeDuringTasks, keepAwakeOnPower: keepAwakeOnPower,
                      keepAwakeOnLidOpen: keepAwakeOnLidOpen, pauseManualWakeOnLidClose: pauseManualWakeOnLidClose,
                      notifyWhenTasksFinish: notifyWhenTasksFinish, startHidden: startHidden, closeToMenuBar: closeToMenuBar, trayStyle: trayStyle,
                      serviceCheckMinutes: serviceCheckInterval, notifyProxyChanges: notifyProxyChanges, relaunchAfterGuardExit: relaunchAfterGuardExit)
    }

    var settingsFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/chatgpt-proxy.json")
    }

    var builtInBypassCount: Int {
        bypassEntries.filter { builtInBypassRules.contains($0.lowercased()) }.count
    }

    var visibleBypassEntries: [String] {
        let query = bypassSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? bypassEntries : bypassEntries.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    func exportConfiguration() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "ChatGPT-Proxy-配置.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ConfigurationTransfer.exportData(currentSettings).write(to: url, options: .atomic)
            showStatus("已导出配置，不包含 Secret 和本机自动行为开关。")
        } catch { showError("配置导出失败：\(error.localizedDescription)") }
    }

    func selectConfigurationImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let data = try readProxySettingsData(url.resolvingSymlinksInPath()) else { throw CocoaError(.fileNoSuchFile) }
            let settings = try ConfigurationTransfer.importedSettings(from: data, preserving: currentSettings)
            configurationImportSummary = "代理：\(normalizedProxyHost(from: settings.proxyHost) ?? settings.proxyHost):\(settings.proxyPort) · \(settings.bypassList.count) 条跳过规则"
            pendingConfigurationImport = data
            pendingAlert = .importConfiguration
        } catch { showError("配置导入失败：\(error.localizedDescription)") }
    }

    func importConfiguration() {
        guard let data = pendingConfigurationImport, let previous = savedSettings else { return }
        do {
            let imported = try ConfigurationTransfer.importData(data, fileURL: settingsFileURL, expected: previous)
            applyTransferredSettings(imported)
            pendingConfigurationImport = nil
            showStatus("已导入配置；原配置已备份。重新启动 ChatGPT 后应用代理。")
        } catch { showError("配置导入失败：\(error.localizedDescription)") }
    }

    func restoreConfigurationBackup() {
        guard let previous = savedSettings else { return }
        do {
            let restored = try ConfigurationTransfer.restore(fileURL: settingsFileURL, expected: previous)
            applyTransferredSettings(restored)
            showStatus("已还原本机配置，再次还原可撤销。通过本工具重启 ChatGPT 后应用代理。")
        } catch { showError("配置恢复失败：\(error.localizedDescription)") }
    }

    func refreshConfigurationBackup() {
        hasConfigurationBackup = FileManager.default.fileExists(atPath: ConfigurationTransfer.backupURL(for: settingsFileURL).path)
    }

    private func applyTransferredSettings(_ settings: ProxySettings) {
        refreshConfigurationBackup()
        let previous = currentSettings
        applyLoadedSettings(settings)
        synchronizeProxyIdentity()
        updateEnvironmentSync(after: previous)
    }

    var installerProxyConfiguration: ProxyConfiguration? {
        guard let host = normalizedProxyHost(from: proxyHost), let port = Int(proxyPort), (1...65535).contains(port) else { return nil }
        return ProxyConfiguration(host: host, port: port, bypass: [])
    }

    var displayCodexEnvironmentPath: String {
        guard let homeURL = try? codexHomeURL() else {
            return "$CODEX_HOME/.env（路径无效）"
        }
        let path = homeURL.appendingPathComponent(".env").path
        return abbreviatedHomePath(path)
    }

    var displayCodexHomePath: String {
        guard let homeURL = try? codexHomeURL() else {
            return "$CODEX_HOME（路径无效）"
        }
        return abbreviatedHomePath(homeURL.path)
    }

    private func abbreviatedHomePath(_ path: String) -> String {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(homePath + "/") ? "~/" + path.dropFirst(homePath.count + 1) : path
    }

    private func normalizedEntries(from value: String) -> [String] {
        var seen = Set<String>()
        return value
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func isValidBypassEntry(_ entry: String) -> Bool {
        !entry.isEmpty && !entry.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || ",;\"'=".unicodeScalars.contains($0)
        })
    }

    func addBypassEntries() {
        let additions = normalizedEntries(from: newBypassEntry)
        guard !additions.isEmpty else { return }
        guard additions.allSatisfy(isValidBypassEntry) else {
            showError("跳过代理规则不能包含空格、引号、等号或控制字符。多个规则请用逗号、分号或换行分隔。")
            return
        }
        var seen = Set(bypassEntries.map { $0.lowercased() })
        let added = additions.filter { seen.insert($0.lowercased()).inserted }
        guard !added.isEmpty else {
            showStatus("这些规则已存在，无需重复添加。")
            return
        }
        bypassEntries += added
        newBypassEntry = ""
        bypassSearch = ""
        showStatus("已添加 \(added.count) 条跳过代理规则。重新启动 ChatGPT 后生效。")
    }

    func removeBypassEntry(_ entry: String) {
        bypassEntries.removeAll { $0 == entry }
        showStatus("已删除 \(entry)。重新启动 ChatGPT 后生效。")
    }

    private func applyGuardSettings() {
        LaunchGuard.shared.start()
        LaunchGuard.shared.configure(guardSettings, restart: relaunchAfterGuardExit) { [weak self] in
            guard let self else { return (nil, "启动器已关闭。") }
            return await self.reopenAfterGuardExit()
        }
        ProxyAppDelegate.shared?.guardEnabled = guardSettings.enabled
    }

    private func applyWakeSettings() {
        TaskWakeController.shared.configure(enabled: keepAwakeDuringTasks)
        PowerWake.shared.configure(enabled: keepAwakeOnPower)
        LidWake.shared.configure(keepOpen: keepAwakeOnLidOpen, pauseManual: pauseManualWakeOnLidClose)
        ProxyAppDelegate.shared?.taskWakeEnabled = keepAwakeDuringTasks
        ProxyAppDelegate.shared?.notifyWhenTasksFinish = notifyWhenTasksFinish
        ProxyAppDelegate.shared?.proxyDescription = installerProxyConfiguration.map(proxyEndpoint(for:)) ?? "代理地址或端口无效"
    }

    private func applyLoadedSettings(_ saved: ProxySettings) {
        savedSettings = saved
        let settings = saved.resolved
        proxyHost = settings.proxyHost
        proxyPort = settings.proxyPort
        bypassEntries = normalizedEntries(from: settings.bypassList.joined(separator: "\n"))
        hasManuallySavedProxySettings = settings.hasManuallySavedProxySettings
        guardSettings = settings.launchGuard!
        relaunchAfterGuardExit = settings.relaunchAfterGuardExit!
        autoSyncCodexEnvironment = settings.autoSyncCodexEnvironment!
        keepAwakeDuringTasks = settings.keepAwakeDuringTasks!
        keepAwakeOnPower = settings.keepAwakeOnPower!
        keepAwakeOnLidOpen = settings.keepAwakeOnLidOpen!
        pauseManualWakeOnLidClose = settings.pauseManualWakeOnLidClose!
        notifyWhenTasksFinish = settings.notifyWhenTasksFinish!
        startHidden = settings.startHidden!
        closeToMenuBar = settings.closeToMenuBar!
        trayStyle = settings.trayStyle!
        serviceCheckInterval = settings.serviceCheckMinutes!
        notifyProxyChanges = settings.notifyProxyChanges!
        settingsStorageError = nil
        applyGuardSettings()
        applyWakeSettings()
        scheduleNextServiceCheck()
    }

    func readVergeConfiguration() {
        do {
            let configuration = try ClashVergeConfiguration()
            if configuration.needsSetup {
                pendingVergeConfiguration = configuration
                pendingAlert = .enableVergeController
            } else {
                applyVergeConfiguration(configuration)
            }
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }

    func enableVergeController() {
        guard let configuration = pendingVergeConfiguration else { return }
        pendingVergeConfiguration = nil
        do {
            let updated = try configuration.enableLocalController {
                NSWorkspace.shared.runningApplications.contains {
                    $0.bundleIdentifier == "io.github.clash-verge-rev.clash-verge-rev"
                }
            }
            guardSettings = try updated.settings(enabled: guardSettings.enabled)
            persistCurrentSettings()
            vergeConfigurationStatus = settingsStorageError == nil
                ? "配置已备份并更新。请重新打开 Clash Verge，再点击“检查 TUN”；控制接口未开放到局域网。"
                : "Clash Verge 配置已更新，但本软件配置保存失败。请先处理磁盘配置错误，再重新读取 Clash Verge 配置。"
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }

    private func applyVergeConfiguration(_ configuration: ClashVergeConfiguration) {
        do {
            guardSettings = try configuration.settings(enabled: guardSettings.enabled)
            persistCurrentSettings()
            guard settingsStorageError == nil else {
                vergeConfigurationStatus = "已读取，但 ChatGPT Proxy 配置保存失败，请先处理磁盘配置错误。"
                return
            }
            vergeConfigurationStatus = "已读取控制接口与 Secret，未修改 Clash Verge；正在验证连接。"
            isCheckingGuardController = true
            Task {
                await LaunchGuard.shared.checkController()
                vergeConfigurationStatus = "已回填控制接口，Secret 仅保存在本机配置中。"
                isCheckingGuardController = false
            }
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }

    func persistCurrentSettings() {
        guard settingsLoaded, settingsStorageError == nil, let previous = savedSettings else { return }
        let settings = currentSettings
        guard settings != previous.resolved else { return }
        do {
            try saveProxySettings(settings, fileURL: settingsFileURL, expected: previous)
            savedSettings = settings
            applyGuardSettings()
            applyWakeSettings()
            scheduleNextServiceCheck()
            updateEnvironmentSync(after: previous)
        } catch {
            settingsStorageError = error.localizedDescription
            codexEnvironmentSyncTask?.cancel()
            isWaitingForEnvironmentSync = false
            hasPendingEnvironmentSync = false
            showError("配置保存失败，已暂停写入：\(error.localizedDescription)。可重新载入磁盘配置。")
        }
    }

    func reloadSettingsFromDisk(discardingEdits: Bool = false) {
        guard settingsLoaded || discardingEdits else { return }
        let wasLoaded = settingsLoaded
        do {
            let loaded = try readProxySettings(fileURL: settingsFileURL)
            if !discardingEdits, loaded == savedSettings {
                if currentSettings == loaded.resolved, settingsStorageError != nil {
                    settingsStorageError = nil
                    scheduleNextServiceCheck()
                    showStatus("磁盘配置已恢复有效，继续自动保存。")
                }
                return
            }
            guard discardingEdits || currentSettings == savedSettings?.resolved else {
                throw ProxySettingsFileError.changedExternally
            }
            let previous = currentSettings
            applyLoadedSettings(loaded)
            if wasLoaded {
                synchronizeProxyIdentity()
            } else {
                beginMonitoring(hidden: false)
            }
            updateEnvironmentSync(after: previous)
            externalConfigurationStatus = "已载入外部配置 · " + Date().formatted(date: .omitted, time: .standard)
        } catch {
            settingsStorageError = error.localizedDescription
            showError("外部配置无法载入，保留当前运行设置并暂停写入：\(error.localizedDescription)")
        }
    }

    func resetProxy(_ plan: ProxyReset) {
        defer { pendingReset = nil }
        do {
            let updated = try ConfigurationTransfer.reset(plan, fileURL: settingsFileURL)
            applyTransferredSettings(updated)
            if plan.restoreBuiltIn || plan.removeCustom { bypassSearch = "" }
            showStatus("已重置所选项，可还原备份。通过本工具重启 ChatGPT 后应用新的代理和跳过规则。")
        } catch {
            showError("未能重置代理设置：\(error.localizedDescription)")
        }
    }

    func lockPort() {
        guard let configuration = validatedConfiguration() else { return }
        persistConfiguration(configuration, markAsManual: true)
        showStatus("已锁定端口，启动时不再自动探测或切换。")
    }

    func persistConfiguration(_ configuration: ProxyConfiguration, markAsManual: Bool) {
        proxyHost = configuration.host
        proxyPort = String(configuration.port)
        synchronizeProxyIdentity()
        bypassEntries = configuration.bypass
        if markAsManual {
            hasManuallySavedProxySettings = true
        }
    }

    private func updateEnvironmentSync(after previous: ProxySettings) {
        if !autoSyncCodexEnvironment {
            codexEnvironmentSyncTask?.cancel()
            hasPendingEnvironmentSync = false
            isWaitingForEnvironmentSync = false
        } else if currentSettings.shouldAutoSyncEnvironment(comparedTo: previous) {
            scheduleCodexEnvironmentSync()
        }
    }

    func scheduleCodexEnvironmentSync() {
        codexEnvironmentSyncTask?.cancel()
        isWaitingForEnvironmentSync = true
        environmentSyncStatus = "等待同步…"
        environmentSyncFailed = false
        codexEnvironmentSyncTask = Task {
            do { try await Task.sleep(nanoseconds: 500_000_000) }
            catch { return }
            isWaitingForEnvironmentSync = false
            guard autoSyncCodexEnvironment, settingsStorageError == nil else { return }
            await createOrUpdateCodexEnvironment(automatically: true)
        }
    }

    func createOrUpdateCodexEnvironment(automatically: Bool = false) async {
        if automatically {
            guard autoSyncCodexEnvironment, settingsStorageError == nil else { return }
            if isUpdatingCodexEnvironment { hasPendingEnvironmentSync = true; return }
        } else {
            guard !isBusy else { return }
            codexEnvironmentSyncTask?.cancel()
            isWaitingForEnvironmentSync = false
        }
        guard let configuration = validatedConfiguration() else {
            environmentSyncStatus = "代理配置无效，未更新 .env。修正后重试。"
            environmentSyncFailed = true
            return
        }
        isUpdatingCodexEnvironment = true
        environmentSyncFailed = false
        environmentSyncStatus = "正在更新 Codex .env…"
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try updateCodexEnvironment(configuration: configuration)
            }.value
            if !automatically { persistConfiguration(configuration, markAsManual: true) }
            let action = automatically ? "自动同步" : "更新"
            environmentSyncStatus = result.didChange ? "\(action)完成 · \(Date().formatted(date: .omitted, time: .standard))" : "Codex .env 已与当前配置一致，无需写入。"
            showStatus(result.didChange ? "\(action) Codex .env 完成，已写入 HTTP/HTTPS/ALL_PROXY 和跳过代理规则。重启 ChatGPT/Codex 后生效。" : environmentSyncStatus)
            appendLauncherLog("\(action) Codex .env：\(result.path)，\(result.didChange ? "已写入" : "内容未变")")
        } catch {
            environmentSyncFailed = true
            environmentSyncStatus = "同步 .env 失败：\(error.localizedDescription)"
            showError(environmentSyncStatus)
            appendLauncherLog(environmentSyncStatus)
        }
        isUpdatingCodexEnvironment = false
        if hasPendingEnvironmentSync {
            hasPendingEnvironmentSync = false
            if autoSyncCodexEnvironment { scheduleCodexEnvironmentSync() }
        }
    }

    func validatedConfiguration() -> ProxyConfiguration? {
        guard let host = normalizedProxyHost(from: proxyHost) else {
            showError("代理地址格式不正确。请填写主机名或 IP，例如 127.0.0.1。")
            return nil
        }
        guard let port = Int(proxyPort), (1...65535).contains(port) else {
            showError("代理端口必须是 1 到 65535 之间的数字。")
            return nil
        }
        guard bypassEntries.allSatisfy(isValidBypassEntry) else {
            showError("跳过代理规则包含无效字符，请删除空格、引号或等号。")
            return nil
        }
        return ProxyConfiguration(host: host, port: port, bypass: bypassEntries)
    }

    func openCodexDirectory() {
        do {
            let homeURL = try codexHomeURL()
            let fileManager = FileManager.default
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: homeURL.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else {
                    throw NSError(domain: "ChatGPTProxy", code: 9, userInfo: [NSLocalizedDescriptionKey: "\(homeURL.path) 不是目录。"])
                }
            } else {
                try fileManager.createDirectory(at: homeURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            guard NSWorkspace.shared.open(homeURL) else {
                throw NSError(domain: "ChatGPTProxy", code: 10, userInfo: [NSLocalizedDescriptionKey: "Finder 无法打开 \(homeURL.path)。"])
            }
            showStatus("已在 Finder 中打开 \(displayCodexHomePath)。")
            appendLauncherLog("打开 Codex 目录：\(homeURL.path)")
        } catch {
            showError("打开 Codex 目录失败：\(error.localizedDescription)")
            appendLauncherLog("打开 Codex 目录失败：\(error.localizedDescription)")
        }
    }

}
