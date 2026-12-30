import SwiftUI

@MainActor
struct SettingsDialogs: ViewModifier {
    @ObservedObject var model: ProxyModel

    func body(content: Content) -> some View {
        content
            .alert(alertTitle, isPresented: alertIsPresented) {
                switch model.pendingAlert {
                case let .restartChatGPT(applications, request):
                    Button("仅打开现有窗口", action: model.openExistingWindow)
                    Button("应用并重启", role: .destructive) {
                        Task { await model.restartAndLaunch(applications, request: request) }
                    }
                    Button("取消", role: .cancel) { }
                case let .proxyUnavailable(request):
                    Button("取消", role: .cancel) { }
                    Button("重新检测官网") {
                        model.pendingAlert = nil
                        model.connectivityCache.invalidate()
                        model.startNetworkOperation { await model.prepareToLaunch() }
                    }
                    Button("忽略检测并启动", role: .destructive) {
                        model.pendingAlert = nil
                        // 先结束当前对话框，避免 SwiftUI 同时呈现重启确认框。
                        Task { @MainActor in await model.continueLaunchAfterProxyCheck(request) }
                    }
                case .importConfiguration:
                    Button("取消", role: .cancel) { model.pendingConfigurationImport = nil }
                    Button("导入并应用") { model.importConfiguration() }
                case .restoreBackup:
                    Button("取消", role: .cancel) { }
                    Button("还原备份", role: .destructive) { model.restoreConfigurationBackup() }
                case .reloadConfiguration:
                    Button("取消", role: .cancel) { }
                    Button("载入磁盘配置", role: .destructive) { model.reloadSettingsFromDisk(discardingEdits: true) }
                case .enableVergeController:
                    Button("取消", role: .cancel) { model.pendingVergeConfiguration = nil }
                    Button("备份并启用本机控制接口") { model.enableVergeController() }
                case let .forceTerminateChatGPT(applications, request):
                    Button("取消", role: .cancel) { }
                    Button("强制退出并重启", role: .destructive) {
                        Task { await model.restartAndLaunch(applications, request: request, force: true) }
                    }
                case nil:
                    Button("好", role: .cancel) { }
                }
            } message: {
                Text(alertMessage)
            }
            .sheet(item: $model.pendingReset) { plan in
                ProxyResetSheet(model: model, plan: plan)
            }
            .sheet(isPresented: $model.showsInstaller) {
                ChatGPTInstallerView(proxyConfiguration: model.endpointConfiguration) {
                    model.showsInstaller = false
                    model.installation = discoverChatGPTInstallation()
                }
            }
    }

    private var alertIsPresented: Binding<Bool> {
        Binding(
            get: { model.pendingAlert != nil },
            set: { isPresented in
                if !isPresented {
                    model.pendingAlert = nil
                }
            }
        )
    }

    private var alertTitle: String {
        switch model.pendingAlert {
        case .restartChatGPT: return "应用当前代理并重启 ChatGPT？"
        case .proxyUnavailable: return "官网连通性检查未通过"
        case .forceTerminateChatGPT: return "ChatGPT 无法正常退出"
        case .importConfiguration: return "导入代理配置？"
        case .restoreBackup: return "还原本机配置备份？"
        case .reloadConfiguration: return "重新载入磁盘配置？"
        case .enableVergeController: return "启用 Clash Verge 本机控制接口？"
        case nil: return "ChatGPT Proxy"
        }
    }

    private func restartScope(_ applications: [NSRunningApplication]) -> String {
        let remaining = applications.filter { !$0.isTerminated }
        guard remaining.count > 1 || remaining.first?.bundleURL?.standardizedFileURL != model.installation?.applicationURL.standardizedFileURL else { return "" }
        let paths = remaining.map { $0.bundleURL?.path ?? "PID \($0.processIdentifier)" }.joined(separator: "\n")
        return paths.isEmpty ? "" : "将退出以下 \(remaining.count) 个 ChatGPT 实例：\n\(paths)\n"
    }

    private var alertMessage: String {
        switch model.pendingAlert {
        case let .restartChatGPT(applications, request):
            let count = TaskActivityMonitor.shared.snapshot.desktopActiveCount
            let warning = count > 0 ? "检测到 \(count) 个桌面任务正在运行，重启可能中断任务。\n" : ""
            let endpoint = proxyEndpoint(for: request.configuration)
            return warning + restartScope(applications) + "代理：\(endpoint) · 跳过 \(request.configuration.bypass.count) 条规则\n仅打开现有窗口不会应用新配置。"
        case let .proxyUnavailable(request):
            return "通过 \(proxyEndpoint(for: request.configuration)) 访问 ChatGPT 官网的检测未通过。请确认代理软件已启动且网络正常；可重测官网，或忽略检测继续启动。"
        case .importConfiguration:
            return model.configurationImportSummary + "\n将替换代理与跳过规则，保留本机 Secret 和各项自动行为开关。当前配置会先备份；已开启自动同步时也会更新 .env。"
        case .restoreBackup:
            return "将用备份替换完整的本机配置，包括代理、跳过规则、Secret、守护和保活设置。当前配置会先备份，可再次还原以撤销。若备份中开启了自动同步，代理配置变化时会更新 Codex .env。"
        case .reloadConfiguration:
            return "放弃当前尚未保存的修改，载入磁盘配置。有效配置会立即应用到启动守护和保活设置；已开启自动同步时也会更新 .env。"
        case .enableVergeController:
            return "请先从 Clash Verge 菜单完全退出。确认后备份 config.yaml 和 verge.yaml，仅启用回环控制接口；缺少 Secret 或仍使用默认密码时生成 256 位随机 Secret，已有有效密码保持不变。\n不会开启 TUN、修改代理线路或自动重启。完成后请重新打开 Clash Verge，再点击“检查 TUN”。"
        case let .forceTerminateChatGPT(applications, _):
            return restartScope(applications) + "ChatGPT 在 10 秒内未退出。强制退出后将用当前代理重启，未保存的内容可能丢失。"
        case nil:
            return ""
        }
    }
}
