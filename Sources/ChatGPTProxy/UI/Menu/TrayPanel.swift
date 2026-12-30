import SwiftUI

@MainActor
struct TrayPanel: View {
    enum Action { case apply, open, mainWindow, quit }
    @ObservedObject var model: ProxyModel
    @ObservedObject private var activity = TaskActivityMonitor.shared
    @ObservedObject private var power = PowerWake.shared
    @ObservedObject private var lid = LidWake.shared
    @ObservedObject private var wake = TaskWakeController.shared
    @ObservedObject private var manual = GlobalWake.shared
    @ObservedObject private var login = CodexLoginQuota.shared
    private var running: Bool { model.clientIsRunning }
    let perform: (Action) -> Void

    private var monitorLink: some View {
        let metrics = activity.metrics
        let current = activity.snapshot
        let overview = model.serviceOverview
        let speed = metrics.menuTitle(mode: "speed", activity: current, provider: model.provider)
        let services = overview.failed > 0 ? "\(overview.failed) 项服务不可达"
            : overview.reachable == 0 ? "服务待检测" : "\(overview.reachable) / \(overview.total) 项可达"
        return Button { ProxyAppDelegate.shared?.showPage(.monitor) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Label("运行监控", systemImage: "chart.bar.xaxis").font(.callout.weight(.semibold))
                    Spacer()
                    Text(services).foregroundStyle(overview.failed > 0 ? Color.orange : Color.supportingText)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if current.wakeState == .active, metrics.quietTaskCount > 0 {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("\(current.activeCount) 项任务 · \(metrics.quietTaskCount) 项无新记录")
                    } else {
                        Text(current.wakeState == .active ? "\(current.activeCount) 项任务 · 桌面 \(current.desktopActiveCount) / CLI \(current.activeCount - current.desktopActiveCount)" : current.summary)
                    }
                    Spacer(minLength: 0)
                    if !speed.isEmpty { Text(speed).fontWeight(.medium) }
                }
                if let summary = metrics.quotaSummary(provider: model.provider, login: login.reading) {
                    Text(summary).foregroundStyle(Color.supportingText)
                }
            }.font(.callout).monospacedDigit().contentShape(Rectangle())
        }.buttonStyle(.plain).help("查看任务耗时、服务连通性与额度")
    }

    var body: some View {
        let sources = WakeSources(session: manual.session, closed: lid.closed, lidOpen: lid.isHolding, power: power.isHolding, task: wake.isHolding)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("ChatGPT Proxy").font(.headline)
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(running ? Color.green : .secondary).frame(width: 7, height: 7)
                    Text(running ? "ChatGPT 运行中" : model.idleClientStatus).font(.callout)
                }.fixedSize().accessibilityElement(children: .combine)
            }
            HStack {
                Text(model.endpointConfiguration.map(proxyEndpoint(for:)) ?? "代理地址或端口无效")
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(Color.supportingText)
                    .textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("代理配置") { ProxyAppDelegate.shared?.showPage(.proxy) }.controlSize(.small)
            }
            HStack(spacing: 8) {
                Button { perform(.apply) } label: {
                    Label(running ? "应用并重启 ChatGPT…" : model.idleClientActionTitle, systemImage: running ? "arrow.clockwise" : model.installation == nil ? "arrow.down.circle" : "play.fill")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(model.isBusy || model.isWaitingForEnvironmentSync)
                if running { Button("显示 ChatGPT") { perform(.open) } }
            }
            trayToggle("启动守护", $model.preferences.guardSettings.enabled)
            Divider()
            monitorLink
            Divider()
            HStack {
                Label("保活", systemImage: "bolt.fill").font(.callout.weight(.semibold))
                Spacer()
                Text(sources.active.map { $0 + "保活中" } ?? (sources.paused ? "手动保活已暂停" : "系统可自动休眠"))
                    .foregroundStyle(Color.supportingText)
            }.font(.callout)
            GlobalWakeMenu()
            trayToggle("合盖时忽略手动保活", $model.preferences.pauseManualWakeOnLidClose)
            trayToggle("开盖时保活", $model.preferences.keepAwakeOnLidOpen, status: model.preferences.keepAwakeOnLidOpen || lid.isHolding ? lid.status : nil)
            trayToggle("接电时保活", $model.preferences.keepAwakeOnPower, status: model.preferences.keepAwakeOnPower || power.isHolding ? power.status : nil)
            trayToggle("Codex 任务期间保活", $model.preferences.keepAwakeDuringTasks)
            Divider()
            HStack {
                Button { perform(.mainWindow) } label: { Label("打开 Proxy 主窗口", systemImage: "macwindow") }
                Spacer()
                Button("退出") { perform(.quit) }
            }
        }
        .padding(16).frame(width: 360)
        // A status-item popover is interactive even when the foreground app owns the key window.
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.appearsActive, true)
    }

    private func trayToggle(_ title: String, _ enabled: Binding<Bool>, status: String? = nil) -> some View {
        let editable = model.settingsLoaded && model.settingsStorageError == nil
        let track = enabled.wrappedValue ? Color.accentColor : Color.primary.opacity(0.12)
        return HStack(spacing: 10) {
            Button { enabled.wrappedValue.toggle() } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let status {
                        Text(status).font(.callout).foregroundStyle(Color.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
            Toggle(title, isOn: enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .background(Capsule().fill(editable ? track : .clear))
                .accessibilityLabel(Text(title)).accessibilityHint(Text(status ?? ""))
        }
        .disabled(!editable)
    }
}
