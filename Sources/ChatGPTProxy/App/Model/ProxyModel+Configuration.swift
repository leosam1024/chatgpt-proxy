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
                // 首次运行展示端口选择；以后才采用已保存的静默启动偏好。
                beginMonitoring(hidden: background)
            } else if #available(macOS 13, *) {
                beginMonitoring(hidden: preferences.startHidden || background)
            } else {
                // macOS 12 的登录代理总会传 --background，即使用户要求显示窗口。
                beginMonitoring(hidden: saved.startHidden ?? background)
            }
            // 前台未锁定时，由端口探测结束触发同步，避免把临时端口写入 .env。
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

    // MARK: - 运行策略与持久化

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
        // 先更新磁盘基线，避免 preferences 的 didSet 把刚读到的配置重新写回。
        savedSettings = saved
        preferences = saved.resolved
        settingsStorageError = nil
        applyGuardSettings()
        applyWakeSettings()
        scheduleNextServiceCheck()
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
            // 保存失败时保留输入草稿；策略开关必须与实际运行的版本一致。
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

    // MARK: - 导入、导出与还原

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
}
