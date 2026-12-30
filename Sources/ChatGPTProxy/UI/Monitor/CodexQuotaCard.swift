import SwiftUI

@MainActor
struct CodexQuotaCard: View {
    let local: [CodexQuotaMetric]
    let providerName: String?
    let now: Date
    @ObservedObject var notifications: GuardSystemNotifications
    @ObservedObject private var loginQuota = CodexLoginQuota.shared
    @AppStorage("codexLowQuotaAlerts") private var quotaAlerts = false

    var body: some View {
        // 登录账号额度只在当前服务没有记录时单独展示，不能拼成同一组窗口。
        let reading = loginQuota.reading
        let quotas = local.isEmpty ? reading.windows.activeWindows(at: now) : local
        let stale = local.isEmpty && reading.failed
        let expired = local.isEmpty ? reading.windows.filter { ($0.resetsAt ?? .distantFuture) <= now } : []
        let source = local.isEmpty
            ? (providerName == nil ? "ChatGPT 登录账号" : "ChatGPT 账号 · 非当前服务额度")
            : (providerName.map { "当前服务 · " + $0 } ?? "Codex 官方 · 本机会话")
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionHeading(title: "Codex 额度", symbol: "gauge")
                Spacer()
                if stale && !quotas.isEmpty {
                    Label("刷新失败", systemImage: "exclamationmark.triangle")
                        .font(.subheadline).foregroundStyle(Color.supportingText)
                        .help("显示上次成功读取的未过期记录，不触发低额度提醒。")
                }
                if let plan = quotas.first?.planName {
                    Text(plan).font(.callout.weight(.semibold)).foregroundStyle(Color.accentColor)
                        .accessibilityLabel("套餐：" + plan)
                }
            }
            HStack(spacing: 5) {
                Text(source).lineLimit(1).truncationMode(.middle).help(source)
                Spacer(minLength: 0)
                if let observed = quotas.map(\.observedAt).min() {
                    Text((stale ? "上次 " : "") + observed.formatted(date: Calendar.current.isDateInToday(observed) ? .omitted : .numeric, time: .shortened) + (stale ? "" : " 更新"))
                        .monospacedDigit().fixedSize().help(observed.formatted(date: .long, time: .standard))
                }
            }
            .font(.subheadline).foregroundStyle(Color.supportingText)
            if !expired.isEmpty {
                Text(expired.map(\.name).joined(separator: "、") + "已到重置时间，等待更新。")
                    .font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
            }
            if quotas.isEmpty && expired.isEmpty {
                codexEmptyState("暂无额度信息", detail: loginQuota.status)
            } else {
                ForEach(quotas) { item in
                    quotaWindow(item)
                }
            }
            Divider()
            HStack {
                if quotaAlerts && !notifications.authorized {
                    Button("通知设置…") { notifications.openNotificationSettings() }
                        .controlSize(.small).help("系统通知未开启，暂时无法发送额度提醒")
                }
                Toggle(isOn: $quotaAlerts) {
                    Text("低于 10% 时通知").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch).controlSize(.small)
                .onChange(of: quotaAlerts) { if $0 && notifications.canRequestAuthorization { notifications.requestAuthorization() } }
            }
        }.padding(12).settingsSurface()
    }

    private func quotaWindow(_ item: CodexQuotaMetric) -> some View {
        let remaining = 100 - item.usedPercent
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(item.name).fontWeight(.medium)
                if let reset = item.resetsAt {
                    Text(remainingTime(until: reset)).font(.subheadline).foregroundStyle(Color.supportingText)
                }
                Spacer(minLength: 0)
                Text("剩余 \(Int(remaining))%").fontWeight(.medium)
                    .foregroundStyle(remaining < 10 ? Color.red : Color.primary)
            }
            ProgressView(value: remaining, total: 100)
                .tint(remaining < 10 ? .red : remaining <= 30 ? .orange : .accentColor)
                .accessibilityHidden(true)
            if let period = item.periodText() {
                HStack(spacing: 6) {
                    if item.startsAt != nil { Text("周期") }
                    Text(period)
                }.font(.subheadline).foregroundStyle(Color.supportingText)
                    .help((item.startsAt == nil ? "" : "起点按重置时间减去周期时长推算。") + "本地时区：" + TimeZone.current.identifier)
            }
        }.monospacedDigit().accessibilityElement(children: .combine)
    }

    private func remainingTime(until date: Date) -> String {
        let minutes = Int(date.timeIntervalSince(now) / 60)
        if minutes >= 1440 { return "\(minutes / 1440) 天 \(minutes / 60 % 24) 小时后重置" }
        if minutes >= 60 { return "\(minutes / 60) 小时 \(minutes % 60) 分后重置" }
        if minutes > 0 { return "\(minutes) 分钟后重置" }
        return "即将重置"
    }
}
