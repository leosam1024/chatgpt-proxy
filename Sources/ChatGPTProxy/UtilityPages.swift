import SwiftUI

private struct SettingsSection<Content: View>: View {
    let title: String
    let symbol: String
    var status: String? = nil
    var spacing: CGFloat = 10
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: 8) {
                SectionHeading(title: title, symbol: symbol)
                if let status {
                    Spacer()
                    Text(status).font(.callout).foregroundStyle(Color.supportingText)
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .settingsSurface()
    }
}

private struct PreferenceRow: View {
    let title: String
    let detail: String
    var active = false
    @Binding var enabled: Bool
    @Environment(\.isEnabled) private var interactive
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                enabled.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fontWeight(.medium)
                    if !detail.isEmpty {
                        HStack(spacing: 5) {
                            if active {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                            }
                            Text(detail).note()
                        }
                    }
                }
                .padding(4).padding(.trailing, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityHidden(true)
            Toggle(title, isOn: $enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel(title).accessibilityHint(detail)
        }
        .background(RoundedRectangle(cornerRadius: 7).fill(hovered && interactive ? Color.accentColor.opacity(0.09) : .clear))
        .onHover { hovered = $0 }
        .padding(.leading, -4).padding(.vertical, -4)
    }
}

private extension Text {
    func note() -> some View {
        font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
private struct LocalMonitorSettings: View {
    @ObservedObject private var monitor = TaskActivityMonitor.shared
    @AppStorage("codexLightMonitoring") private var lightweight = true

    private var indexSummary: String {
        if monitor.indexWriteFailed { return "索引未能写入磁盘" }
        if monitor.discoveringHistory { return "正在补齐历史用量" }
        return monitor.indexStatus.isEmpty ? "仅记录会话路径和日期" : monitor.indexStatus
    }

    var body: some View {
        SettingsSection(title: "本机监控", symbol: "speedometer", spacing: 9) {
            PreferenceRow(title: "轻量监控", detail: "空闲时减少进程检查，日志变动仍及时更新。", enabled: $lightweight)
                .help("空闲时每 90 秒校准一次进程，有任务时每 30 秒校准。关闭后始终每 30 秒校准。")
            Divider()
            HStack {
                Text(monitor.priceStatus + " · 每 6 小时更新").note()
                Spacer(minLength: 4)
                Button(monitor.isUpdatingPrices ? "更新中…" : "更新价格表") { monitor.updatePricesIfDue(force: true) }
                    .disabled(monitor.isUpdatingPrices)
                    .help("从 Agent Speed 获取公开价格，重新计算今日估算费用。")
            }
            HStack {
                Text(indexSummary).note()
                Spacer(minLength: 4)
                Button("重建用量索引") { monitor.rebuildHistoryIndex() }
                    .disabled(monitor.isRebuildingIndex)
                    .help("重建 ChatGPT Proxy 的本地索引，不修改 Codex 会话或配置。")
            }
        }
    }
}

private struct WakeFootnote: View {
    let sources: WakeSources
    @State private var justEnded = false

    var body: some View {
        Label(sources.detail(justEnded: justEnded), systemImage: "info.circle")
            .font(.callout).foregroundStyle(Color.supportingText)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: sources.manual) { justEnded = !$0 }
            .task(id: justEnded) {
                guard justEnded else { return }
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if !Task.isCancelled { justEnded = false }
            }
    }
}

extension ContentView {
    var protectionSummary: some View {
        let sources = wakeSources
        return HStack(spacing: 12) {
            if let active = sources.active {
                Label("正在保活 · " + active, systemImage: "bolt.fill")
            } else if sources.paused {
                Label("手动保活已暂停", systemImage: "pause.circle")
            } else {
                Label("系统可自动休眠", systemImage: "moon")
            }
            Spacer()
            WakeFootnote(sources: sources)
        }
        .font(.headline).frame(minHeight: 28)
    }

    var protectionPage: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 12) {
                SettingsSection(title: "手动保活", symbol: "timer") {
                    ManualWakeControls(wake: globalWake, paused: wakeSources.paused)
                    Divider()
                    PreferenceRow(title: "合盖时忽略手动保活", detail: lidPolicyDetail, enabled: $model.preferences.pauseManualWakeOnLidClose)
                        .disabled(model.settingsStorageError != nil)
                }
                automaticWake
            }.frame(maxWidth: .infinity)
            VStack(spacing: 12) {
                launchProtection
                notificationTools
            }.frame(maxWidth: .infinity)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var automaticWake: some View {
        let sources = wakeSources
        return SettingsSection(title: "自动保活", symbol: "bolt.fill") {
            PreferenceRow(title: "开盖时保活", detail: model.preferences.keepAwakeOnLidOpen || sources.lidOpen ? lidWake.status : "开盖即生效，使用电池时也会保持唤醒。",
                          active: sources.lidOpen, enabled: $model.preferences.keepAwakeOnLidOpen)
            Divider()
            PreferenceRow(title: "接电时保活", detail: model.preferences.keepAwakeOnPower || sources.power ? powerWake.status : "拔掉电源只会结束这一项保活。",
                          active: sources.power, enabled: $model.preferences.keepAwakeOnPower)
            Divider()
            PreferenceRow(title: "Codex 任务期间保活", detail: model.preferences.keepAwakeDuringTasks || sources.task ? taskWake.status : "检测到桌面版或 CLI 任务时保持唤醒。",
                          active: sources.task, enabled: $model.preferences.keepAwakeDuringTasks)
        }.disabled(model.settingsStorageError != nil)
    }

    private var lidPolicyDetail: String {
        if model.preferences.pauseManualWakeOnLidClose && lidWake.closed == nil { return "无法识别开合状态，手动保活照常进行。" }
        return "合盖后继续计时，开盖时未到期才恢复保活。"
    }

    private var launchProtection: some View {
        SettingsSection(title: "启动守护", symbol: "shield.lefthalf.filled", status: launchMonitor.status) {
            PreferenceRow(title: "检查新启动的 ChatGPT", detail: "无代理参数且 TUN 关闭时退出；状态未知时放行。", enabled: $model.preferences.guardSettings.enabled)
            Divider()
            PreferenceRow(title: "退出后用代理重启", detail: "仅在守护确认退出后启动一次。", enabled: $model.preferences.relaunchAfterGuardExit)
                .disabled(!model.preferences.guardSettings.enabled)
            Divider()
            HStack {
                Text("Clash 控制接口").fontWeight(.medium)
                Spacer()
                Button("读取 Clash Verge 配置", action: model.readVergeConfiguration)
                    .disabled(model.isCheckingGuardController)
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("控制地址（非代理端口）").note()
                    TextField("控制地址", text: $model.preferences.guardSettings.controller)
                        .accessibilityLabel("Clash 控制地址")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Secret（可选）").note()
                    SecureField("Secret", text: $model.preferences.guardSettings.secret)
                        .accessibilityLabel("Clash 控制接口密钥，可选")
                }.frame(width: 104)
                Button(model.isCheckingGuardController ? "检查中…" : "检查 TUN") {
                    model.isCheckingGuardController = true
                    Task {
                        await launchMonitor.checkController()
                        model.isCheckingGuardController = false
                    }
                }.disabled(model.isCheckingGuardController)
            }.textFieldStyle(.roundedBorder)
            if let summary = launchMonitor.controllerSummary {
                if case .failure = launchMonitor.controllerResult {
                    InlineWarning(message: summary)
                } else {
                    Label("上次检查：" + summary, systemImage: "checkmark.circle").font(.callout).textSelection(.enabled)
                }
            } else {
                Text(model.isCheckingGuardController ? "正在连接 Clash 控制接口…" : "仅读取 TUN 状态，不修改 Clash 设置。").note()
            }
            if !model.vergeConfigurationStatus.isEmpty {
                Text(model.vergeConfigurationStatus).note()
            }
        }.disabled(model.settingsStorageError != nil)
    }

    private var notificationTools: some View {
        SettingsSection(title: "通知与提醒", symbol: "bell", status: notifications.status, spacing: 9) {
            PreferenceRow(title: "代理异常与恢复", detail: "官网连续 \(ProxyHealth.failureThreshold) 次连接失败时提醒，恢复后再通知。", enabled: $model.preferences.notifyProxyChanges)
                .disabled(model.settingsStorageError != nil)
                .onChange(of: model.preferences.notifyProxyChanges) { if $0 && notifications.canRequestAuthorization { notifications.requestAuthorization() } }
                .help(proxyNotificationDetail)
            if model.preferences.notifyProxyChanges && !notifications.authorized {
                Text("需开启系统通知才能收到代理提醒。").note()
            } else if model.preferences.notifyProxyChanges && model.preferences.serviceCheckMinutes == .manual {
                HStack {
                    Text(proxyNotificationDetail).note()
                    Spacer()
                    Button("前往运行监控") { model.selectedPage = .monitor }
                        .controlSize(.small).help("在服务连通性中设置定时检测")
                }
            } else if model.preferences.notifyProxyChanges && model.proxyHealth.failures > 0 {
                InlineWarning(message: proxyNotificationDetail)
            } else if model.preferences.notifyProxyChanges {
                Text(proxyNotificationDetail).note()
            }
            Divider()
            PreferenceRow(title: "全部 Codex 任务结束", detail: completionDetail, enabled: $model.preferences.notifyWhenTasksFinish)
                .disabled(model.settingsStorageError != nil)
                .onChange(of: model.preferences.notifyWhenTasksFinish) { if $0 && notifications.canRequestAuthorization { notifications.requestAuthorization() } }
                .help("本机任务全部完成或中断时通知一次，进程退出不算完成。")
            PreferenceRow(title: "Codex 等待审批或输入", detail: "", enabled: $attentionAlerts)
                .onChange(of: attentionAlerts) { if $0 && notifications.canRequestAuthorization { notifications.requestAuthorization() } }
                .help("仅在运行中的任务明确请求审批或输入时通知，不以无输出时间推断。")
            PreferenceRow(title: "工具连续失败 3 次", detail: "", enabled: $toolFailureAlerts)
                .onChange(of: toolFailureAlerts) { if $0 && notifications.canRequestAuthorization { notifications.requestAuthorization() } }
                .help("同一轮任务连续失败时只通知一次，成功后重新计数。")
            Divider()
            HStack {
                if notifications.canRequestAuthorization { Button("开启系统通知") { notifications.requestAuthorization() } }
                Button("通知设置…") { notifications.openNotificationSettings() }
                Spacer()
                Button("测试守护提醒") { ProxyAppDelegate.shared?.presentGuardNotice(.preview) }
                    .help("系统通知不可用时，守护提醒会改用浮窗。测试不会退出或重启 ChatGPT。")
            }
        }
    }

    private var proxyNotificationDetail: String {
        if model.preferences.serviceCheckMinutes == .manual { return "已选「仅手动」，收起后暂停检测。" }
        guard model.preferences.notifyProxyChanges else { return "开启后，收起到菜单栏仍\(model.preferences.serviceCheckMinutes.title)检查官网。" }
        let failures = model.proxyHealth.failures
        if failures > 0 && failures < ProxyHealth.failureThreshold { return "连续失败 \(failures) / \(ProxyHealth.failureThreshold) 次" }
        if !notifications.proxyStatus.isEmpty { return notifications.proxyStatus }
        return "收起后\(model.preferences.serviceCheckMinutes.title)仅检查官网。"
    }

    private var completionDetail: String {
        if !model.preferences.notifyWhenTasksFinish { return "全部完成或中断后通知一次。" }
        return notifications.authorized ? notifications.completionStatus : "需开启系统通知才能收到任务提醒。"
    }

    var settingsPage: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 12) {
                clientTools
                startupTools
            }.frame(maxWidth: .infinity)
            VStack(spacing: 12) {
                configurationTools
                LocalMonitorSettings()
                diagnosticTools
            }.frame(maxWidth: .infinity)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var startupTools: some View {
        SettingsSection(title: "窗口与菜单栏", symbol: "macwindow", spacing: 12) {
            PreferenceRow(title: "开机自启", detail: loginStartup.status, enabled: Binding(get: { loginStartup.enabled }, set: { loginStartup.setEnabled($0) }))
            if loginStartup.requiresApproval { Button("登录项设置") { loginStartup.openSystemSettings() } }
            Group {
                PreferenceRow(title: "静默启动", detail: "启动后仅显示菜单栏图标。", enabled: $model.preferences.startHidden)
                PreferenceRow(title: "关闭时收起到菜单栏", detail: model.preferences.closeToMenuBar ? "关窗后继续运行，按 ⌘Q 退出。" : "关闭即退出，停止守护和自动保活，手动保活继续。", enabled: $model.preferences.closeToMenuBar)
                Divider()
                HStack {
                    Text("菜单栏样式").fontWeight(.medium)
                    Spacer()
                    Picker("菜单栏样式", selection: $model.preferences.trayStyle) {
                        Text("面板").tag(TrayStyle.panel)
                        Text("菜单").tag(TrayStyle.menu)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 130)
                }
            }.disabled(model.settingsStorageError != nil)
            HStack {
                Text("菜单栏显示").fontWeight(.medium)
                Spacer()
                Picker("菜单栏显示", selection: $menuMetric) {
                    Text("仅图标").tag("icon")
                    Text("任务数量").tag("tasks")
                    Text("输出速度").tag("speed")
                    Text("剩余额度").tag("quota")
                }.labelsHidden().frame(width: 130).help("空闲时恢复仅图标；估算速度以 ≈ 标记。")
            }
        }
    }

    var environmentTools: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeading(title: "Codex 环境变量", symbol: "terminal")
                Spacer(minLength: 8)
                Toggle("自动同步", isOn: $model.preferences.autoSyncCodexEnvironment)
                    .font(.callout).toggleStyle(.switch).controlSize(.small)
                    .disabled(model.settingsStorageError != nil || model.isUpdatingCodexEnvironment)
                    .help("代理和跳过规则变更后自动写入 .env，重启 ChatGPT 或 CLI 后生效。")
            }
            HStack(spacing: 8) {
                Text(model.displayCodexEnvironmentPath).font(.callout).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(model.displayCodexEnvironmentPath)
                Spacer(minLength: 0)
                Button {
                    do {
                        let file = try codexHomeURL().appendingPathComponent(".env")
                        guard FileManager.default.fileExists(atPath: file.path) else {
                            model.showError("尚未创建 .env，请先点击「创建 / 更新」。")
                            return
                        }
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    } catch { model.showError(error.localizedDescription) }
                } label: {
                    Image(systemName: "folder")
                }.accessibilityLabel("在 Finder 显示 .env").help("在 Finder 显示 .env")
                Button(model.isUpdatingCodexEnvironment ? "更新中…" : "创建 / 更新") {
                    Task { await model.createOrUpdateCodexEnvironment() }
                }.disabled(model.isBusy).help("保留非代理配置，修改前自动备份。")
            }
            Text(model.environmentSyncStatus.isEmpty ? "仅同步代理变量，自动备份；重启 ChatGPT 或 CLI 后生效。" : model.environmentSyncStatus)
                .font(.callout).foregroundStyle(model.environmentSyncFailed ? Color.red : Color.supportingText)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .topLeading).settingsSurface()
    }

    private var clientTools: some View {
        SettingsSection(title: "客户端与命令行", symbol: "arrow.down.circle") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("ChatGPT").fontWeight(.medium)
                    if let app = model.installation, app.canLaunch {
                        Text("\(app.version ?? "未知版本") · \(app.architectureSummary)").note().textSelection(.enabled)
                    } else { Text(model.installationSummary).note() }
                }
                Spacer(minLength: 4)
                Button(model.installation == nil ? "下载 ChatGPT…" : "下载 / 更新…") { model.showsInstaller = true }
                    .disabled(model.isBusy).help("打开 ChatGPT 官方安装器下载窗口")
            }
            Divider()
            CodexCLIRow(cli: cliUpdater)
        }
    }

    private var diagnosticTools: some View {
        SettingsSection(title: "诊断与日志", symbol: "waveform.path.ecg", status: "ChatGPT Proxy " + model.appVersion) {
            HStack {
                Text("诊断已隐去密钥和地址。").note()
                Spacer()
                Button("打开启动日志", action: model.openLog)
                Button("复制诊断", action: model.copyDiagnostics)
            }
        }
    }

    private var configurationTools: some View {
        SettingsSection(title: "配置管理", symbol: "folder") {
            HStack {
                Text("导出不含密钥和本机开关。").note()
                Spacer(minLength: 0)
                Button("导入…", action: model.selectConfigurationImport).disabled(model.isBusy)
                Button("导出…", action: model.exportConfiguration).disabled(model.settingsStorageError != nil)
            }
            Divider()
            HStack {
                Text("chatgpt-proxy.json").font(.callout).foregroundStyle(Color.supportingText)
                Spacer()
                Button("打开配置文件") { NSWorkspace.shared.open(model.settingsFileURL) }
            }
            Divider()
            HStack {
                Text(model.hasConfigurationBackup ? "本机备份含密钥，请勿分享。" : "导入或重置前自动备份。").note()
                Spacer(minLength: 0)
                Button("还原备份…") { model.pendingAlert = .restoreBackup }
                    .disabled(model.isBusy || !model.hasConfigurationBackup)
            }
            Divider()
            HStack {
                Text("代理地址、端口和跳过规则").note()
                Spacer(minLength: 0)
                Button("选择重置项…") {
                    if let saved = model.savedSettings {
                        model.pendingReset = ProxyReset(original: saved, rules: model.preferences.bypassEntries)
                    }
                }
                .disabled(model.isBusy || model.savedSettings == nil)
                .help("选择要恢复默认值的项目，确认前不会修改配置")
            }
            if !model.externalConfigurationStatus.isEmpty { Text(model.externalConfigurationStatus).note() }
            if let error = model.configurationWatcher.errorMessage { InlineWarning(message: error) }
        }
    }
}

@MainActor
struct ProxyResetSheet: View {
    @ObservedObject var model: ProxyModel
    @State var plan: ProxyReset

    var body: some View {
        let updated = plan.result
        let changed = model.savedSettings != plan.original || model.settingsStorageError != nil
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("重置代理设置").font(.title2.bold())
                Text(atDefaults ? "代理地址、端口和跳过规则都已是默认值。" : "只重置勾选的项目。启动守护、保活和其他偏好保持不变。").note()
            }
            VStack(alignment: .leading, spacing: 12) {
                option("重置代理地址与端口", detail: endpointDetail, selected: $plan.resetEndpoint, available: !plan.endpointIsDefault)
                Divider()
                option("恢复内置跳过规则", detail: builtInDetail, selected: $plan.restoreBuiltIn, available: plan.builtIn != defaultBypassEntries)
                Divider()
                option("删除自定义跳过规则", detail: customDetail, selected: $plan.removeCustom, available: !plan.custom.isEmpty)
                if !plan.custom.isEmpty {
                    ScrollView {
                        Text(plan.custom.joined(separator: "\n"))
                            .font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: CGFloat(min(4, plan.custom.count)) * 17).padding(.leading, 21)
                }
            }
            .toggleStyle(.checkbox).padding(14).settingsSurface()
            if changed {
                InlineWarning(message: "配置已变更或不可用，请取消并重新检查配置。")
            } else if !atDefaults {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.hasConfigurationBackup ? "操作前用当前配置替换上次备份，可在「配置管理」中还原。" : "操作前自动备份当前配置，可在「配置管理」中还原。").note()
                    if plan.original.autoSyncCodexEnvironment == true {
                        Text("地址、端口或规则变更后，会自动同步到 Codex .env。").note()
                    }
                }
            }
            HStack {
                Spacer()
                Button(atDefaults ? "完成" : "取消") { model.pendingReset = nil }.keyboardShortcut(.cancelAction)
                if !atDefaults {
                    Button(confirmTitle, role: plan.removeCustom ? .destructive : nil) { model.resetProxy(plan) }
                        .buttonStyle(.borderedProminent).tint(plan.removeCustom ? .red : .accentColor)
                        .disabled(updated == plan.original || model.isBusy || changed)
                }
            }
        }
        .padding(22).frame(width: 440).background(Color(nsColor: .windowBackgroundColor))
    }

    private var atDefaults: Bool {
        plan.endpointIsDefault && plan.builtIn == defaultBypassEntries && plan.custom.isEmpty
    }

    private var confirmTitle: String {
        if !plan.removeCustom { return "备份并重置" }
        let action = plan.resetEndpoint || plan.restoreBuiltIn ? "重置并删除" : "备份并删除"
        return "\(action) \(plan.custom.count) 条规则"
    }

    @ViewBuilder
    private func option(_ title: String, detail: String, selected: Binding<Bool>, available: Bool) -> some View {
        if available {
            Toggle(isOn: selected) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.medium)
                    Text(detail).note()
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
        } else {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle").frame(width: 16).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(detail).note()
            }
        }
    }

    private var endpointDetail: String {
        let endpoint = "\(defaultProxyHost):\(defaultProxyPort)"
        if plan.endpointIsDefault { return "已使用 \(endpoint)，端口未锁定。" }
        let current = model.installerProxyConfiguration.map(proxyEndpoint(for:)) ?? "地址或端口无效"
        let address = current == endpoint ? "保留 \(endpoint)" : "\(current) → \(endpoint)"
        let unlock = plan.original.hasManuallySavedProxySettings ? "，解除端口锁定" : ""
        return "\(address)\(unlock)\n下次打开 ChatGPT Proxy 时自动探测端口。"
    }

    private var builtInDetail: String {
        if plan.builtIn == defaultBypassEntries { return "已包含全部 \(defaultBypassEntries.count) 条内置跳过规则。" }
        let existing = Set(plan.builtIn.map { $0.lowercased() })
        let missing = defaultBypassEntries.filter { !existing.contains($0) }
        if missing.isEmpty { return "按默认写法和顺序整理 \(defaultBypassEntries.count) 条内置规则。" }
        return "补回以下 \(missing.count) 条，恢复后共 \(defaultBypassEntries.count) 条：\n\(missing.joined(separator: "、 "))"
    }

    private var customDetail: String {
        if plan.custom.isEmpty { return "没有自定义跳过规则。" }
        let action = plan.removeCustom ? "将删除" : "默认保留"
        return "\(action)以下 \(plan.custom.count) 条规则" + (plan.custom.count > 4 ? "（滚动查看）：" : "：")
    }
}

private struct CodexCLIRow: View {
    @ObservedObject var cli: CodexCLIUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Codex CLI").font(.headline)
                if let latest = cli.latestVersion {
                    Text("稳定版 " + latest).font(.callout).foregroundStyle(Color.supportingText)
                }
                Spacer()
                Button(cli.busy && !cli.updating ? "检查中…" : "刷新", action: cli.refresh)
                    .disabled(cli.busy)
                Button(cli.updating ? "更新中…" : "更新 CLI", action: cli.update)
                    .help("仅更新选中的 " + cli.source + " 安装，不会切换 PATH。")
                    .disabled(cli.busy || !cli.canUpdate)
            }
            ForEach(cli.installations, id: \.executable.path) { item in
                let path = item.executable.path
                Button { cli.select(path) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: cli.selectedPath == path ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(cli.selectedPath == path ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(item.source.rawValue).fontWeight(.medium)
                                Text(cli.versions[path] ?? "读取中…").monospacedDigit().lineLimit(1).truncationMode(.middle)
                                if cli.zshPath == path {
                                    Text("zsh PATH").foregroundStyle(Color.primary).font(.callout)
                                        .help(cli.zshWrapped ? "zsh 中的 codex 是函数或别名。此处显示 zsh 在 PATH 中找到的外部程序，未执行该函数或别名。" : "登录 zsh 优先找到的外部命令。")
                                } else if cli.effectivePath == path {
                                    Text("应用 PATH").foregroundStyle(Color.primary).font(.callout).help("图形应用优先找到的外部命令。")
                                }
                            }
                            Text(path).font(.callout).foregroundStyle(Color.supportingText).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 5).padding(.horizontal, 7)
                    .background(RoundedRectangle(cornerRadius: 6).fill(cli.selectedPath == path ? Color.accentColor.opacity(0.11) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(cli.busy)
                .accessibilityAddTraits(cli.selectedPath == path ? .isSelected : [])
                .help(path + " → " + item.target.path)
            }
            if !cli.message.isEmpty {
                Text(cli.message).font(.callout).foregroundStyle(cli.failed ? Color.red : Color.supportingText)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .help(cli.path ?? "只管理独立安装的 Codex CLI，不修改 ChatGPT 内置版本")
        .onAppear { cli.refreshIfNeeded() }
    }
}
