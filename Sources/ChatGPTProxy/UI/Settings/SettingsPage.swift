import SwiftUI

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
                    .help("从 Agent Speed 获取公开价格，用于估算各时段的费用。")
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

extension ContentView {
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
