import AppKit

extension ProxyModel {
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

    func cancelScheduledEnvironmentSync() {
        codexEnvironmentSyncTask?.cancel()
        codexEnvironmentSyncTask = nil
        hasPendingEnvironmentSync = false
        isWaitingForEnvironmentSync = false
    }

    func updateEnvironmentSync(after previous: ProxySettings) {
        if !preferences.autoSyncCodexEnvironment {
            cancelScheduledEnvironmentSync()
            if previous.autoSyncCodexEnvironment == true || previous.proxyHost != preferences.proxyHost || previous.proxyPort != preferences.proxyPort || previous.bypassList != preferences.bypassEntries {
                environmentSyncStatus = "自动同步已关闭，可手动更新 .env。"
                environmentSyncFailed = false
            }
        } else if preferences.fileValue.shouldAutoSyncEnvironment(comparedTo: previous) {
            scheduleCodexEnvironmentSync()
        }
    }

    func scheduleCodexEnvironmentSync() {
        guard preferences.autoSyncCodexEnvironment, settingsStorageError == nil else { return }
        codexEnvironmentSyncTask?.cancel()
        isWaitingForEnvironmentSync = true
        if environmentSyncFailed && statusMessage == environmentSyncStatus { showStatus("") }
        environmentSyncStatus = "等待同步…"
        environmentSyncFailed = false
        codexEnvironmentSyncTask = Task {
            do { try await Task.sleep(nanoseconds: 500_000_000) }
            catch { return }
            codexEnvironmentSyncTask = nil
            isWaitingForEnvironmentSync = false
            await createOrUpdateCodexEnvironment(automatically: true)
        }
    }

    func createOrUpdateCodexEnvironment(automatically: Bool = false) async {
        if automatically {
            guard preferences.autoSyncCodexEnvironment, settingsStorageError == nil else { return }
            if isUpdatingCodexEnvironment { hasPendingEnvironmentSync = true; return }
        } else {
            guard !isBusy else { return }
            cancelScheduledEnvironmentSync()
        }
        guard let configuration = validatedConfiguration() else {
            environmentSyncStatus = "代理配置无效，未更新 .env。修正后重试。"
            environmentSyncFailed = true
            return
        }
        let wasLocked = preferences.hasManuallySavedProxySettings
        isUpdatingCodexEnvironment = true
        defer {
            isUpdatingCodexEnvironment = false
            if hasPendingEnvironmentSync {
                hasPendingEnvironmentSync = false
                if !isWaitingForEnvironmentSync { scheduleCodexEnvironmentSync() }
            }
        }
        environmentSyncFailed = false
        environmentSyncStatus = "正在更新 Codex .env…"
        let update = await Task.detached(priority: .userInitiated) {
            try updateCodexEnvironment(configuration: configuration)
        }.result
        // An external edit can arrive while the file is being written. Never reapply the old port or rules.
        guard settingsStorageError == nil, !isWaitingForEnvironmentSync, !hasPendingEnvironmentSync,
              preferences.matches(configuration), !automatically || preferences.autoSyncCodexEnvironment else { return }
        do {
            let result = try update.get()
            if !automatically && preferences.hasManuallySavedProxySettings == wasLocked {
                persistConfiguration(configuration, markAsManual: true)
                guard settingsStorageError == nil else { return }
            }
            let action = automatically ? "自动同步" : "更新"
            environmentSyncStatus = result.didChange ? "\(action)完成 · \(Date().formatted(date: .omitted, time: .standard))" : "Codex .env 已与当前配置一致，无需写入。"
            if !automatically {
                showStatus(result.didChange ? "已更新 Codex .env，重启 ChatGPT 或 CLI 后生效。" : environmentSyncStatus)
            }
            appendLauncherLog("\(action) Codex .env：\(result.path)，\(result.didChange ? "已写入" : "内容未变")")
        } catch {
            environmentSyncFailed = true
            environmentSyncStatus = "同步 .env 失败：\(error.localizedDescription)"
            showError(environmentSyncStatus)
            appendLauncherLog(environmentSyncStatus)
        }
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
