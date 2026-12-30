import SwiftUI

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
        SettingsSection(title: "启动守护", symbol: "shield.lefthalf.filled", status: launchMonitor.status, spacing: 8) {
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
        SettingsSection(title: "通知与提醒", symbol: "bell", status: notifications.status, spacing: 7) {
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
            PreferenceRow(title: "等待或生成时 3 分钟无新记录", detail: "", enabled: $inactivityAlerts)
                .onChange(of: inactivityAlerts) { if $0 && notifications.canRequestAuthorization { notifications.requestAuthorization() } }
                .help("仅提醒持续没有新日志的等待或生成阶段，不含工具、审批和用户输入。收到新记录后才会再次提醒。")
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
        if !model.preferences.notifyWhenTasksFinish { return "" }
        return notifications.authorized ? notifications.completionStatus : "需开启系统通知才能收到任务提醒。"
    }

}
