import AppKit

extension ProxyModel {
    func consistencyRows() -> [ConsistencyRow] {
        guard let saved = try? readProxySettings(fileURL: settingsFileURL),
              let host = normalizedProxyHost(from: saved.proxyHost), let port = Int(saved.proxyPort), (1...65535).contains(port) else {
            return [ConsistencyRow(id: "保存配置", detail: "未知：配置缺失、无效或无法读取")]
        }
        let configuration = ProxyConfiguration(host: host, port: port, bypass: saved.bypassList)
        let endpoint = proxyEndpoint(for: configuration)
        var rows = [ConsistencyRow(id: "保存配置", detail: endpoint)]
        if let home = try? codexHomeURL(), let data = try? readCodexEnvironment(homeURL: home).data,
           let contents = configurationText(data), let comparison = try? environmentComparison(contents, configuration: configuration) {
            rows += comparison
        } else {
            rows.append(ConsistencyRow(id: "Codex .env", detail: "未知：缺失或无法解析"))
        }
        let apps = runningChatGPTApplications()
        if apps.isEmpty { rows.append(ConsistencyRow(id: "ChatGPT", detail: "未运行")) }
        for (index, app) in apps.enumerated() {
            let title = apps.count == 1 ? "ChatGPT" : "ChatGPT \(index + 1)"
            guard let flags = processArguments(app.processIdentifier).flatMap(proxyLaunchFlags) else {
                rows.append(ConsistencyRow(id: title, detail: "未知：无法确认运行参数")); continue
            }
            for expected in chatGPTProxyArguments(endpoint: endpoint, bypass: saved.bypassList) {
                let flag = expected.dropFirst(2).prefix { $0 != "=" }
                let matches = flags.filter { $0.hasPrefix("--\(flag)=") }
                rows.append(ConsistencyRow(id: "\(title) · \(flag)", detail: matches.isEmpty ? "缺失或未生效" : matches == [expected] ? "一致" : "冲突"))
            }
        }
        return rows
    }

    func copyDiagnostics() {
        let endpoint = endpointConfiguration.map {
            let type = ["127.0.0.1", "::1", "localhost"].contains($0.host) ? "本机" : "自定义地址"
            return "\(type):\($0.port)"
        } ?? "配置无效"
        var lines = ["ChatGPT Proxy \(appVersion)", "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
                     "芯片：\(ApplicationHost.current.supportsARM64 ? "Apple Silicon" : "Intel")", installationSummary,
                     "代理：\(endpoint)", "端口锁定：\(preferences.hasManuallySavedProxySettings ? "是" : "否")",
                     "服务检测：\(preferences.serviceCheckMinutes.title)",
                     "任务：\(TaskActivityMonitor.shared.snapshot.summary)", "保活：\(TaskWakeController.shared.status)", "守护：\(LaunchGuard.shared.status)"]
        if preferences.keepAwakeOnPower { lines.append("接电保活：" + PowerWake.shared.status) }
        if preferences.keepAwakeOnLidOpen { lines.append("开盖保活：" + LidWake.shared.status) }
        if let session = GlobalWake.shared.session { lines.append("手动保活：" + session.menuTitle(closed: LidWake.shared.closed)) }
        if let result = LaunchGuard.shared.controllerSummary { lines.append("上次 TUN 检查：" + result) }
        if let configuration = endpointConfiguration, let checkedAt = connectivityCache.checkedAt(host: configuration.host, port: configuration.port) {
            lines.append("官网检测：\(checkedAt.formatted(date: .numeric, time: .standard))；启动缓存\(connectivityCache.result(host: configuration.host, port: configuration.port) == nil ? "已过期" : "有效")")
        }
        for kind in ServiceKind.allCases where serviceURL(kind) != nil {
            let result = displayedResult(kind)
            // 诊断文本可被粘贴到公开渠道，只写检测结果，不带 URL、启动参数或凭据。
            lines.append("\(kind.rawValue)：\(result?.summary ?? serviceState(kind).label)\(result?.latencyMilliseconds.map { " · \($0) ms" } ?? "")")
        }
        if customProviderBaseURL != nil {
            switch customProviderBypassDecision {
            case .direct: lines.append("自定义地址线路：预计直连")
            case .proxy: lines.append("自定义地址线路：预计走代理")
            case .unknown: lines.append("自定义地址线路：无法判断")
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        showStatus("诊断信息已复制（不含配置原文或登录凭据）。")
    }
}
