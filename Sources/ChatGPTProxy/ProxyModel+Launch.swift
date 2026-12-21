import AppKit

extension ProxyModel {
    func prepareToLaunch() async {
        guard await checkLaunchProxy(automatic: false) else { return }
        await continueLaunchAfterProxyCheck()
    }

    func reopenAfterGuardExit() async -> (NSRunningApplication?, String) {
        guard guardSettings.enabled, relaunchAfterGuardExit, !Task.isCancelled else { return (nil, "自动重启已关闭。") }
        guard !isBusy, !isWaitingForEnvironmentSync, !hasPendingDialog else {
            return (nil, "启动器正忙或配置不可用，请在代理设置中检查后手动启动。")
        }
        if isAutomaticServiceCheck { cancelNetworkOperation() }
        isLaunching = true
        defer { isLaunching = false }
        let settings = currentSettings
        let ready = await checkLaunchProxy(automatic: true)
        guard !Task.isCancelled, guardSettings.enabled, relaunchAfterGuardExit, currentSettings == settings, settingsStorageError == nil, !hasPendingDialog else {
            return (nil, "配置或守护状态已变化，已取消自动重启。")
        }
        guard ready else { return (nil, statusMessage) }
        guard let application = await launchChatGPT(automatic: true) else { return (nil, statusMessage) }
        return (application, "直接打开时未指定代理，且 Clash TUN 已关闭。")
    }

    private func checkLaunchProxy(automatic: Bool) async -> Bool {
        synchronizeProxyIdentity(cancelNetwork: false)
        guard let configuration = validatedLaunchConfiguration() else { return false }
        let result: HTTPProbeResult
        if let cached = connectivityCache.result(host: configuration.host, port: configuration.port) {
            appendLauncherLog("启动复用 5 分钟内的官网检测结果：\(cached.summary)")
            serviceResults[.website] = cached
            result = cached
            if cached.isReachable { showStatus("复用 5 分钟内的官网检测结果，代理地址和端口未变，不再重复请求。") }
        } else {
            let identity = currentProxyIdentity
            let identifier = networkOperationID
            connectivityCache.invalidate()
            if !automatic { checkingServices.insert(.website) }
            showStatus("正在检查 \(configuration.host):\(configuration.port) 的 HTTP 代理…")
            result = await probeHTTPService(host: configuration.host, port: configuration.port, url: chatGPTWebsiteURL)
            guard !Task.isCancelled, currentProxyIdentity == identity, automatic || networkOperationID == identifier else { return false }
            recordWebsiteResult(result, host: configuration.host, port: configuration.port)
        }
        if !result.isReachable {
            showError("代理检测未通过：\(result.summary)。请检查代理后重试。")
            if !automatic { pendingAlert = .proxyUnavailable(host: configuration.host, port: configuration.port) }
        }
        return result.isReachable
    }

    private func validatedLaunchConfiguration() -> ProxyConfiguration? {
        installation = discoverChatGPTInstallation()
        guard let installation else { showError("请先将 ChatGPT.app 安装到 /Applications 或 ~/Applications。"); return nil }
        guard installation.canLaunch else { showError(installation.incompatibilityReason ?? "当前系统无法运行此 ChatGPT 客户端。"); return nil }
        guard let configuration = validatedConfiguration() else { return nil }
        do { _ = try codexHomeURL(); return configuration }
        catch { showError(error.localizedDescription); return nil }
    }

    func continueLaunchAfterProxyCheck() async {
        let applications = runningChatGPTApplications()
        if !applications.isEmpty {
            pendingAlert = .restartChatGPT(applications)
        } else {
            _ = await launchChatGPT()
        }
    }

    func restartAndLaunch(_ applications: [NSRunningApplication], force: Bool = false) async {
        guard !isBusy, !isWaitingForEnvironmentSync, validatedLaunchConfiguration() != nil else { return }
        isLaunching = true
        let action = force ? "强制退出" : "请求退出"
        showStatus("正在\(action) ChatGPT…")
        // Only the instances shown at confirmation may be terminated, including on a force retry.
        for application in applications where !application.isTerminated {
            let accepted = force ? application.forceTerminate() : application.terminate()
            appendLauncherLog("\(action) ChatGPT PID \(application.processIdentifier)：\(accepted ? "已接受" : "未接受")")
        }
        for _ in 0..<(force ? 20 : 40) {
            if applications.allSatisfy(\.isTerminated) {
                _ = await launchChatGPT()
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        isLaunching = false
        appendLauncherLog("\(action) ChatGPT 超时")
        if force {
            showError("仍无法结束 ChatGPT，请在“活动监视器”中结束后重试。")
        } else {
            showError("ChatGPT 未能在 10 秒内正常退出。")
            pendingAlert = .forceTerminateChatGPT(applications)
        }
    }

    private func launchChatGPT(automatic: Bool = false) async -> NSRunningApplication? {
        guard let configuration = validatedConfiguration() else {
            isLaunching = false
            return nil
        }
        installation = discoverChatGPTInstallation()
        guard let installation, installation.canLaunch else {
            isLaunching = false
            showError(installation?.incompatibilityReason ?? "未找到可运行的 ChatGPT.app。")
            return nil
        }
        let applicationURL = installation.applicationURL
        if !runningChatGPTApplications().isEmpty {
            isLaunching = false
            showError("ChatGPT 已在运行，未重复启动。需要切换代理时请选择“应用并重启…”。")
            return nil
        }

        persistConfiguration(configuration, markAsManual: false)
        isLaunching = true
        let endpoint = proxyEndpoint(for: configuration)
        let proxyURL = "http://\(endpoint)"
        var environment = Dictionary(uniqueKeysWithValues: proxyVariables(configuration))
        do { environment["CODEX_HOME"] = try codexHomeURL().path }
        catch { isLaunching = false; showError(error.localizedDescription); return nil }

        let openConfiguration = NSWorkspace.OpenConfiguration()
        openConfiguration.activates = true
        openConfiguration.createsNewApplicationInstance = true
        openConfiguration.allowsRunningApplicationSubstitution = false
        openConfiguration.arguments = [
            "--proxy-server=http=\(endpoint);https=\(endpoint)",
            "--proxy-bypass-list=\(configuration.bypass.joined(separator: ";"))"
        ]
        openConfiguration.environment = environment
        appendLauncherLog("请求通过 LaunchServices 启动 \(applicationURL.path)，代理 \(proxyURL)，绕过规则 \(configuration.bypass.count) 条")

        defer {
            isLaunching = false
            if !automatic && statusIsError && !windowVisible { ProxyAppDelegate.shared?.showSettings() }
        }
        do {
            let application = try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: openConfiguration)
            guard application.processIdentifier > 0, !application.isTerminated, application.bundleIdentifier == installation.bundleIdentifier else {
                appendLauncherLog("启动结果异常：LaunchServices 未返回匹配的 ChatGPT 进程")
                showError("系统未返回匹配的 ChatGPT 进程，请查看启动日志。")
                return nil
            }
            appendLauncherLog("通过 LaunchServices 启动 ChatGPT，PID \(application.processIdentifier)，代理 \(proxyURL)")
            showStatus("ChatGPT 已通过标准应用方式启动：HTTP/HTTPS/ALL_PROXY 均为 \(proxyURL)，PID \(application.processIdentifier)。")
            return application
        } catch {
            appendLauncherLog("启动失败：\(error.localizedDescription)")
            showError("启动失败：\(error.localizedDescription)")
            return nil
        }
    }

    func runningChatGPTApplications() -> [NSRunningApplication] {
        guard let installation else { return [] }
        return NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && ($0.bundleURL?.standardizedFileURL == installation.applicationURL.standardizedFileURL ||
            ($0.bundleIdentifier == installation.bundleIdentifier && $0.localizedName == "ChatGPT"))
        }
    }

}
