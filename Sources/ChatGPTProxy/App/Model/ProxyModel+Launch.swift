import AppKit

extension ProxyModel {
    func openExistingWindow() {
        runningChatGPTApplications().first?.activate(options: [.activateIgnoringOtherApps])
    }

    func requestLaunch() {
        guard !isBusy, !isWaitingForEnvironmentSync, !hasPendingDialog else {
            ProxyAppDelegate.shared?.showSettings()
            return
        }
        startNetworkOperation { [self] in
            await prepareToLaunch()
            if !windowVisible && statusIsError { ProxyAppDelegate.shared?.showSettings() }
        }
    }

    func prepareToLaunch() async {
        guard let request = await checkLaunchProxy(automatic: false) else { return }
        await continueLaunchAfterProxyCheck(request)
    }

    func reopenAfterGuardExit() async -> (NSRunningApplication?, String) {
        guard preferences.guardSettings.enabled, preferences.relaunchAfterGuardExit, !Task.isCancelled else { return (nil, "自动重启已关闭。") }
        guard !isBusy, !isWaitingForEnvironmentSync, !hasPendingDialog else {
            return (nil, "启动器正忙或配置不可用，请在代理设置中检查后手动启动。")
        }
        if isAutomaticServiceCheck { cancelNetworkOperation() }
        isLaunching = true
        defer { isLaunching = false }
        let settings = preferences
        let request = await checkLaunchProxy(automatic: true)
        guard !Task.isCancelled, preferences.guardSettings.enabled, preferences.relaunchAfterGuardExit, preferences == settings, settingsStorageError == nil, !hasPendingDialog else {
            return (nil, "配置或守护状态已变化，已取消自动重启。")
        }
        guard let request else { return (nil, statusMessage) }
        guard let application = await launchChatGPT(request, automatic: true) else { return (nil, statusMessage) }
        return (application, "直接打开时未指定代理，且 Clash TUN 已关闭。")
    }

    private func checkLaunchProxy(automatic: Bool) async -> LaunchRequest? {
        synchronizeProxyIdentity(cancelNetwork: false)
        guard let configuration = validatedLaunchConfiguration() else {
            if !automatic && installation == nil {
                if !windowVisible { ProxyAppDelegate.shared?.showSettings() }
                showsInstaller = true
            }
            return nil
        }
        let result: HTTPProbeResult
        if let cached = connectivityCache.result(host: configuration.host, port: configuration.port) {
            let lifetime = cached.isReachable ? "5 分钟" : "15 秒"
            appendLauncherLog("启动复用 \(lifetime)内的官网检测结果：\(cached.summary)")
            serviceResults[.website] = cached
            result = cached
            if cached.isReachable { showStatus("复用 5 分钟内的官网检测结果，代理地址和端口未变，不再重复请求。") }
        } else {
            let identity = currentProxyIdentity
            let identifier = networkOperationID
            connectivityCache.invalidate()
            var latest: HTTPProbeResult
            repeat {
                await waitForStableNetwork()
                guard !Task.isCancelled, !isNetworkSuspended, currentProxyIdentity == identity, automatic || networkOperationID == identifier else { return nil }
                let revision = networkRevision
                if !automatic { checkingServices.insert(.website) }
                showStatus("正在检查 \(configuration.host):\(configuration.port) 的 HTTP 代理…")
                latest = await probeHTTPService(route: .proxy(host: configuration.host, port: configuration.port), url: chatGPTWebsiteURL)
                guard !Task.isCancelled, currentProxyIdentity == identity, automatic || networkOperationID == identifier else { return nil }
                if networkRevision == revision { break }
                // Retry a manual launch on the settled path instead of consuming an obsolete result.
                if automatic || isNetworkSuspended { return nil }
            } while true
            result = latest
            recordWebsiteResult(result, host: configuration.host, port: configuration.port)
        }
        let request = LaunchRequest(configuration: configuration, networkRevision: networkRevision)
        guard isCurrentLaunchRequest(request) else { return nil }
        if !result.isReachable {
            showError("代理检测未通过：\(result.summary)。请检查代理后重试。")
            if !automatic { presentLaunchAlert(.proxyUnavailable(request)) }
            return nil
        }
        return request
    }

    private func validatedLaunchConfiguration() -> ProxyConfiguration? {
        installation = discoverChatGPTInstallation()
        guard let installation else { showError("请先将 ChatGPT.app 安装到 /Applications 或 ~/Applications。"); return nil }
        guard installation.canLaunch else { showError(installation.incompatibilityReason ?? "当前系统无法运行此 ChatGPT 客户端。"); return nil }
        guard let configuration = validatedConfiguration() else { return nil }
        do { _ = try codexHomeURL(); return configuration }
        catch { showError(error.localizedDescription); return nil }
    }

    private func presentLaunchAlert(_ alert: PendingAlert) {
        if !windowVisible { ProxyAppDelegate.shared?.showSettings() }
        pendingAlert = alert
    }

    // A confirmation only authorizes the proxy, bypass rules and network that were checked.
    func isCurrentLaunchRequest(_ request: LaunchRequest) -> Bool {
        guard !Task.isCancelled, settingsStorageError == nil else { return false }
        guard networkRevision == request.networkRevision, !isNetworkSuspended, !isNetworkSettling,
              preferences.matches(request.configuration) else {
            showError("代理设置或网络已变化，请重新检测后再启动。")
            return false
        }
        return true
    }

    func continueLaunchAfterProxyCheck(_ request: LaunchRequest) async {
        guard isCurrentLaunchRequest(request) else { return }
        let applications = runningChatGPTApplications()
        if !applications.isEmpty {
            presentLaunchAlert(.restartChatGPT(applications, request))
        } else {
            isLaunching = true
            defer { isLaunching = false }
            _ = await launchChatGPT(request)
        }
    }

    func restartAndLaunch(_ applications: [NSRunningApplication], request: LaunchRequest, force: Bool = false) async {
        guard isCurrentLaunchRequest(request), !isBusy, !isWaitingForEnvironmentSync, validatedLaunchConfiguration() != nil else { return }
        isLaunching = true
        defer { isLaunching = false }
        let action = force ? "强制退出" : "请求退出"
        showStatus("正在\(action) ChatGPT…")
        // Only the instances shown at confirmation may be terminated, including on a force retry.
        for application in applications where !application.isTerminated {
            let accepted = force ? application.forceTerminate() : application.terminate()
            appendLauncherLog("\(action) ChatGPT PID \(application.processIdentifier)：\(accepted ? "已接受" : "未接受")")
        }
        for _ in 0..<(force ? 20 : 40) {
            if applications.allSatisfy(\.isTerminated) { break }
            do { try await Task.sleep(nanoseconds: 250_000_000) }
            catch { return }
        }
        if applications.allSatisfy(\.isTerminated) {
            _ = await launchChatGPT(request)
            return
        }
        appendLauncherLog("\(action) ChatGPT 超时")
        if force {
            showError("仍无法结束 ChatGPT，请在“活动监视器”中结束后重试。")
        } else {
            showError("ChatGPT 未能在 10 秒内正常退出。")
            presentLaunchAlert(.forceTerminateChatGPT(applications, request))
        }
    }

    private func launchChatGPT(_ request: LaunchRequest, automatic: Bool = false) async -> NSRunningApplication? {
        defer {
            if !automatic && statusIsError && !windowVisible { ProxyAppDelegate.shared?.showSettings() }
        }
        guard isCurrentLaunchRequest(request), let configuration = validatedLaunchConfiguration(), let installation else { return nil }
        let applicationURL = installation.applicationURL
        if !runningChatGPTApplications().isEmpty {
            showError("ChatGPT 已在运行，未重复启动。需要切换代理时请选择“应用并重启…”。")
            return nil
        }

        persistConfiguration(configuration, markAsManual: false)
        guard settingsStorageError == nil else { return nil }
        let endpoint = proxyEndpoint(for: configuration)
        let proxyURL = "http://\(endpoint)"
        var environment = Dictionary(uniqueKeysWithValues: proxyVariables(configuration))
        do { environment["CODEX_HOME"] = try codexHomeURL().path }
        catch { showError(error.localizedDescription); return nil }

        let openConfiguration = NSWorkspace.OpenConfiguration()
        openConfiguration.activates = true
        openConfiguration.createsNewApplicationInstance = true
        openConfiguration.allowsRunningApplicationSubstitution = false
        openConfiguration.arguments = chatGPTProxyArguments(endpoint: endpoint, bypass: configuration.bypass)
        openConfiguration.environment = environment
        appendLauncherLog("请求通过 LaunchServices 启动 \(applicationURL.path)，代理 \(proxyURL)，绕过规则 \(configuration.bypass.count) 条")

        do {
            let application = try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: openConfiguration)
            guard application.processIdentifier > 0, !application.isTerminated, application.bundleIdentifier == installation.bundleIdentifier else {
                appendLauncherLog("启动结果异常：LaunchServices 未返回匹配的 ChatGPT 进程")
                showError("系统未返回匹配的 ChatGPT 进程，请查看启动日志。")
                return nil
            }
            appendLauncherLog("通过 LaunchServices 启动 ChatGPT，PID \(application.processIdentifier)，代理 \(proxyURL)")
            showStatus("已按当前代理配置启动 ChatGPT。")
            if !automatic && selectedPage == .proxy { selectedPage = .monitor }
            return application
        } catch {
            appendLauncherLog("启动失败：\(error.localizedDescription)")
            showError("启动失败：\(error.localizedDescription)")
            return nil
        }
    }

    func runningChatGPTApplications() -> [NSRunningApplication] {
        guard let installation else { return [] }
        let appURL = installation.applicationURL.standardizedFileURL
        return NSRunningApplication.runningApplications(withBundleIdentifier: installation.bundleIdentifier).filter {
            !$0.isTerminated && ($0.bundleURL?.standardizedFileURL == appURL || $0.localizedName == "ChatGPT")
        }
    }

}
