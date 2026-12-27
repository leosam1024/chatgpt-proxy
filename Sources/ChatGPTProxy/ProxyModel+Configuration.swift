import AppKit
import UniformTypeIdentifiers

extension ProxyModel {
    func loadSettings() {
        guard !settingsLoaded else { return }
        refreshConfigurationBackup()
        do {
            let (saved, isFirstInstall) = try loadOrCreateProxySettings(fileURL: settingsFileURL, legacyDefaults: .standard, fallback: preferences.fileValue)
            applyLoadedSettings(saved)
            let background = ProcessInfo.processInfo.arguments.contains("--background")
            if isFirstInstall {
                selectedPage = .proxy
                if !loginStartup.enabled { loginStartup.setEnabled(true) }
                // Show the initial port selection once. Subsequent launches use the saved preference.
                beginMonitoring(hidden: background)
            } else if #available(macOS 13, *) {
                beginMonitoring(hidden: preferences.startHidden || background)
            } else {
                // The macOS 12 login agent always passes --background, even for a visible login.
                beginMonitoring(hidden: saved.startHidden ?? background)
            }
            // A visible, unlocked launch syncs after selecting the port, not before detection finishes.
            if preferences.autoSyncCodexEnvironment && (preferences.hasManuallySavedProxySettings || !windowVisible) { scheduleCodexEnvironmentSync() }
        } catch {
            selectedPage = .proxy
            settingsStorageError = error.localizedDescription
            showError("配置读取失败：\(error.localizedDescription)；请检查 ~/.codex/chatgpt-proxy.json 后重新打开。")
        }
    }

    private func beginMonitoring(hidden: Bool) {
        settingsLoaded = true
        let backup = ConfigurationTransfer.backupURL(for: settingsFileURL)
        let providerFile = try? codexHomeURL().appendingPathComponent("config.toml")
        let paths = [settingsFileURL, backup, providerFile].compactMap { $0 }
        configurationWatcher.start(paths: paths) { [weak self] changed in
            guard let self else { return }
            if changed.contains(backup) { self.refreshConfigurationBackup() }
            if changed.contains(self.settingsFileURL) { self.reloadSettingsFromDisk() }
            if let providerFile, changed.contains(providerFile) { self.refreshProviderAfterExternalChange() }
        }
        windowVisible = !hidden
        synchronizeProxyIdentity()
        installation = discoverChatGPTInstallation()
        loadCustomProviderConfiguration()
        needsInitialPortProbe = !preferences.hasManuallySavedProxySettings
        automaticServiceSchedule.requestNow()
        checkServicesAutomaticallyIfDue()
    }

    var builtInBypassCount: Int {
        preferences.bypassEntries.filter { builtInBypassRules.contains($0.lowercased()) }.count
    }

    var visibleBypassEntries: [String] {
        let query = bypassSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? preferences.bypassEntries : preferences.bypassEntries.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    func exportConfiguration() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "ChatGPT-Proxy-配置.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard canExportConfiguration(to: url) else {
            showError("导出文件不能覆盖本机配置或还原备份，请选择其他文件名。")
            return
        }
        do {
            try ConfigurationTransfer.exportData(preferences.fileValue).write(to: url, options: .atomic)
            showStatus("已导出配置，不包含 Secret 和本机自动行为开关。")
        } catch { showError("配置导出失败：\(error.localizedDescription)") }
    }

    func canExportConfiguration(to url: URL) -> Bool {
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        let protected = [settingsFileURL, ConfigurationTransfer.backupURL(for: settingsFileURL)]
        return !protected.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == target }
    }

    func selectConfigurationImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let data = try readProxySettingsData(url.resolvingSymlinksInPath()) else { throw CocoaError(.fileNoSuchFile) }
            let settings = try ConfigurationTransfer.importedSettings(from: data, preserving: preferences.fileValue)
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
        let backup = ConfigurationTransfer.backupURL(for: settingsFileURL)
        hasConfigurationBackup = (try? backup.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private func applyTransferredSettings(_ settings: ProxySettings) {
        refreshConfigurationBackup()
        let previous = preferences.fileValue
        applyLoadedSettings(settings)
        synchronizeProxyIdentity()
        updateEnvironmentSync(after: previous)
    }

    var installerProxyConfiguration: ProxyConfiguration? {
        guard let host = normalizedProxyHost(from: preferences.proxyHost), let port = Int(preferences.proxyPort), (1...65535).contains(port) else { return nil }
        return ProxyConfiguration(host: host, port: port, bypass: [])
    }

    func addBypassEntries() {
        let additions = normalizedEntries(from: newBypassEntry)
        guard !additions.isEmpty else { return }
        guard additions.allSatisfy(isValidBypassEntry) else {
            showError("跳过代理规则不能包含空格、引号、等号或控制字符。多个规则请用逗号、分号或换行分隔。")
            return
        }
        var seen = Set(preferences.bypassEntries.map { $0.lowercased() })
        let added = additions.filter { seen.insert($0.lowercased()).inserted }
        guard !added.isEmpty else {
            showStatus("这些规则已存在，无需重复添加。")
            return
        }
        preferences.bypassEntries += added
        guard settingsStorageError == nil else { return }
        newBypassEntry = ""
        bypassSearch = ""
        showStatus("已添加 \(added.count) 条跳过代理规则。重新启动 ChatGPT 后生效。")
    }

    func removeBypassEntry(_ entry: String) {
        preferences.bypassEntries.removeAll { $0 == entry }
        guard settingsStorageError == nil else { return }
        showStatus("已删除 \(entry)。重新启动 ChatGPT 后生效。")
    }

    private func applyGuardSettings() {
        LaunchGuard.shared.start()
        LaunchGuard.shared.configure(preferences.guardSettings, restart: preferences.relaunchAfterGuardExit) { [weak self] in
            guard let self else { return (nil, "启动器已关闭。") }
            return await self.reopenAfterGuardExit()
        }
    }

    private func applyWakeSettings() {
        TaskWakeController.shared.configure(enabled: preferences.keepAwakeDuringTasks)
        PowerWake.shared.configure(enabled: preferences.keepAwakeOnPower)
        LidWake.shared.configure(keepOpen: preferences.keepAwakeOnLidOpen, pauseManual: preferences.pauseManualWakeOnLidClose)
    }

    private func applyLoadedSettings(_ saved: ProxySettings) {
        savedSettings = saved
        preferences = saved.resolved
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
            preferences.guardSettings = try updated.settings(enabled: preferences.guardSettings.enabled)
            vergeConfigurationStatus = settingsStorageError == nil
                ? "配置已备份并更新。请重新打开 Clash Verge，再点击“检查 TUN”；控制接口未开放到局域网。"
                : "Clash Verge 配置已更新，但本软件配置保存失败。请先处理磁盘配置错误，再重新读取 Clash Verge 配置。"
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }

    private func applyVergeConfiguration(_ configuration: ClashVergeConfiguration) {
        do {
            preferences.guardSettings = try configuration.settings(enabled: preferences.guardSettings.enabled)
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

    func preferencesDidChange(from old: ProxyPreferences) {
        guard preferences != old else { return }
        if preferences.serviceCheckMinutes == .manual && isAutomaticServiceCheck { cancelNetworkOperation() }
        if old.notifyProxyChanges && !preferences.notifyProxyChanges {
            proxyHealth = ProxyHealth()
            ProxyAppDelegate.shared?.guardNotifications.clearProxyStatus()
        }
        if old.proxyHost != preferences.proxyHost || old.proxyPort != preferences.proxyPort {
            synchronizeProxyIdentity(cancelNetwork: !isProbingPorts)
        }
        persistCurrentSettings()
    }

    private func persistCurrentSettings() {
        guard settingsLoaded, settingsStorageError == nil, let previous = savedSettings else { return }
        let old = previous.resolved
        guard preferences != old else { return }
        let settings = preferences.fileValue
        do {
            try saveProxySettings(settings, fileURL: settingsFileURL, expected: previous)
            savedSettings = settings
            if preferences.guardSettings != old.guardSettings || preferences.relaunchAfterGuardExit != old.relaunchAfterGuardExit {
                applyGuardSettings()
            }
            if preferences.keepAwakeDuringTasks != old.keepAwakeDuringTasks || preferences.keepAwakeOnPower != old.keepAwakeOnPower ||
                preferences.keepAwakeOnLidOpen != old.keepAwakeOnLidOpen || preferences.pauseManualWakeOnLidClose != old.pauseManualWakeOnLidClose {
                applyWakeSettings()
            }
            if preferences.serviceCheckMinutes != old.serviceCheckMinutes || preferences.notifyProxyChanges != old.notifyProxyChanges || preferences.bypassEntries != old.bypassEntries {
                scheduleNextServiceCheck()
            }
            updateEnvironmentSync(after: previous)
        } catch {
            pauseSettingsWrites(error)
            // Keep the editable proxy draft, but switches must reflect the last applied policy.
            var applied = old
            applied.proxyHost = preferences.proxyHost
            applied.proxyPort = preferences.proxyPort
            applied.bypassEntries = preferences.bypassEntries
            if preferences != applied { preferences = applied }
            showError("配置保存失败，已暂停写入：\(error.localizedDescription)。可重新载入磁盘配置。")
            if !windowVisible {
                Task { [weak self] in
                    guard let self, !self.windowVisible, self.settingsStorageError != nil else { return }
                    ProxyAppDelegate.shared?.showSettings()
                }
            }
        }
    }

    private func pauseSettingsWrites(_ error: Error) {
        settingsStorageError = error.localizedDescription
        serviceCheckTimer?.invalidate()
        serviceCheckTimer = nil
        if isWaitingForEnvironmentSync || isUpdatingCodexEnvironment {
            environmentSyncStatus = "配置异常，已暂停同步 .env。"
            environmentSyncFailed = true
        }
        cancelScheduledEnvironmentSync()
    }

    func reloadSettingsFromDisk(discardingEdits: Bool = false) {
        guard settingsLoaded || discardingEdits else { return }
        let wasLoaded = settingsLoaded
        let wasPaused = settingsStorageError != nil
        do {
            let loaded = try readProxySettings(fileURL: settingsFileURL)
            if !discardingEdits, loaded == savedSettings {
                if preferences == loaded.resolved, settingsStorageError != nil {
                    settingsStorageError = nil
                    if preferences.autoSyncCodexEnvironment { scheduleCodexEnvironmentSync() }
                    scheduleNextServiceCheck()
                    showStatus("磁盘配置已恢复有效，继续自动保存。")
                }
                return
            }
            guard discardingEdits || preferences == savedSettings?.resolved else {
                throw ProxySettingsFileError.changedExternally
            }
            let previous = preferences.fileValue
            applyLoadedSettings(loaded)
            if wasLoaded {
                synchronizeProxyIdentity()
            } else {
                beginMonitoring(hidden: false)
            }
            if wasPaused && preferences.autoSyncCodexEnvironment { scheduleCodexEnvironmentSync() }
            else { updateEnvironmentSync(after: previous) }
            externalConfigurationStatus = "已载入外部配置 · " + Date().formatted(date: .omitted, time: .standard)
        } catch {
            pauseSettingsWrites(error)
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
        guard settingsStorageError == nil else { return }
        showStatus("已锁定端口，启动时不再自动探测或切换。")
    }

    func persistConfiguration(_ configuration: ProxyConfiguration, markAsManual: Bool) {
        var updated = preferences
        updated.proxyHost = configuration.host
        updated.proxyPort = String(configuration.port)
        updated.bypassEntries = configuration.bypass
        if markAsManual { updated.hasManuallySavedProxySettings = true }
        if updated != preferences { preferences = updated }
    }

    func validatedConfiguration() -> ProxyConfiguration? {
        guard let host = normalizedProxyHost(from: preferences.proxyHost) else {
            showError("代理地址格式不正确。请填写主机名或 IP，例如 127.0.0.1。")
            return nil
        }
        guard let port = Int(preferences.proxyPort), (1...65535).contains(port) else {
            showError("代理端口必须是 1 到 65535 之间的数字。")
            return nil
        }
        guard preferences.bypassEntries.allSatisfy(isValidBypassEntry) else {
            showError("跳过代理规则包含无效字符，请删除空格、引号或等号。")
            return nil
        }
        return ProxyConfiguration(host: host, port: port, bypass: preferences.bypassEntries)
    }
}
