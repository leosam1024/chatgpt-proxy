import SwiftUI

@MainActor
struct CodexMonitorPage: View {
    @ObservedObject var model: ProxyModel
    @ObservedObject var notifications: GuardSystemNotifications
    @ObservedObject private var monitor = TaskActivityMonitor.shared
    @ObservedObject private var loginQuota = CodexLoginQuota.shared
    @AppStorage("codexLowQuotaAlerts") private var quotaAlerts = false

    @State private var now = Date()
    @State private var showsProviders = false
    @State private var showsTaskInspector = false
    @State private var selectedTaskID: String?

    private var metrics: CodexSnapshot { monitor.metrics }
    private var activeTasks: [CodexTaskMetric] { metrics.tasks.filter { $0.phase != .finished } }
    private var providerQuotas: [CodexQuotaMetric] { metrics.currentQuotas(provider: model.provider, now: now) }

    var body: some View {
        let active = activeTasks
        let refreshSeconds = model.windowVisible ? 15 : 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionHeading(title: "Codex 概览", symbol: "chart.bar.xaxis")
                Text(monitor.discoveringHistory ? "正在补齐今日用量…" : "本机今日 · 桌面与 CLI")
                    .font(.callout).foregroundStyle(Color.supportingText)
                Spacer()
                Text(metrics.observedAt.map { "最近记录 " + $0.formatted(date: .omitted, time: .standard) } ?? "等待本机会话记录")
                    .font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
                Button {
                    monitor.refresh()
                    if providerQuotas.isEmpty { loginQuota.refresh(force: true) }
                } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("刷新 Codex 监控").help("刷新本机任务、用量和额度，不检测网络服务")
            }
            overview
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    history
                    tasks(active)
                }.frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 12) {
                    ServicePanel(model: model)
                    quota
                }.frame(width: 310)
            }
        }
        .task(id: refreshSeconds) {
            guard refreshSeconds > 0 else { return }
            while !Task.isCancelled {
                now = Date()
                if providerQuotas.isEmpty { loginQuota.refresh() }
                try? await Task.sleep(nanoseconds: UInt64(refreshSeconds) * 1_000_000_000)
            }
        }
    }

    private var overview: some View {
        let requests = metrics.todayRequestCount
        let input = metrics.todayInputTokens, output = metrics.todayOutputTokens
        let reported = metrics.todayCacheReportedInput
        let cacheDetail: String
        if reported == 0 {
            cacheDetail = "暂无缓存记录"
        } else if reported < input {
            cacheDetail = String(format: "覆盖 %.1f%% 的输入", 100 * Double(reported) / Double(input))
        } else {
            cacheDetail = "命中 \(compact(metrics.todayCachedTokens)) token"
        }
        return HStack(spacing: 0) {
            metric("今日请求数", value: requests.formatted(),
                   detail: requests == 0 ? "暂无用量记录" : "平均输出 \(compact(output / requests)) token")
                .help("按本机今天记录的非空用量去重。一次提问可能调用模型多次；不含服务检测、普通聊天或未上报用量的请求。")
            Divider()
            metric("平均响应耗时", value: metrics.averageResponseSeconds.map(elapsed) ?? "—",
                   detail: metrics.todayTimedCount > 0 ? "\(metrics.todayTimedCount.formatted()) 次有效计时" : "暂无有效计时")
                .help("今日 \(requests) 次请求中，\(metrics.todayTimedCount) 次有有效计时。按本机记录估算，包含等待和生成，扣除工具执行时间。仅统计 0.5–300 秒的样本，不是网络延迟。")
            Divider()
            metric("Token 用量", value: compact(input + output, precise: true), detail: "输入 \(compact(input)) · 输出 \(compact(output))")
                .help("今日输入 \(input.formatted()) token（含缓存），输出 \(output.formatted()) token。")
            Divider()
            metric("缓存命中率", value: metrics.cacheHitRatio.map { String(format: "%.1f%%", $0 * 100) } ?? "—", detail: cacheDetail)
                .help("命中 \(metrics.todayCachedTokens.formatted()) ÷ 已上报缓存信息的输入 \(reported.formatted()) token。未报告缓存的请求不参与计算。")
            Divider()
            metric("今日估算费用", value: costText,
                   detail: metrics.unpricedResponses > 0 ? "未计入 \(metrics.unpricedResponses) 次请求" : "API 等值 · 美元")
                .help("\(monitor.priceStatus)，每 6 小时检查更新。按 Agent Speed \(metrics.priceDate) 标准 API 价格估算，区分缓存和长上下文。不是订阅或中转服务账单。")
        }.fixedSize(horizontal: false, vertical: true).padding(.vertical, 12).settingsSurface()
    }

    private func metric(_ title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(Color.supportingText)
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            Text(detail).font(.caption).foregroundStyle(Color.supportingText).lineLimit(1)
        }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
            .contentShape(Rectangle()).accessibilityElement(children: .combine)
    }

    private var history: some View {
        let peak = metrics.history.lazy.filter { $0.sampleCount > 0 }.map(\.peakTokensPerSecond).max()
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionHeading(title: "生成速度", symbol: "waveform.path.ecg")
                Text("近 1 小时 · tok/s").font(.callout).foregroundStyle(Color.supportingText)
                Spacer()
                Button("服务商对比") { showsProviders.toggle() }
                    .popover(isPresented: $showsProviders, arrowEdge: .trailing) { providerPanel.background(Color(nsColor: .windowBackgroundColor)) }
            }
            HStack(spacing: 12) {
                rate("实时吞吐", value: metrics.outputTokensPerSecond, estimated: metrics.speedEstimated)
                    .help("所有活跃任务近 3 秒的输出速度。≈ 表示含历史估算；等待或执行工具时可能没有输出。")
                rate("10 分钟均速", value: metrics.averageTokensPerSecond)
                    .help("虚线表示近 10 分钟的总输出 token ÷ 总响应耗时，按时长加权。" + confidence(metrics.measuredSampleCount))
                rate("小时峰值", value: peak)
                    .help("近 1 小时内，单次响应的最高输出速度。")
            }
            if peak != nil {
                SpeedTrend(points: metrics.history, baseline: metrics.averageTokensPerSecond).equatable()
            } else {
                empty("近 1 小时没有生成样本", detail: "Codex 完成响应后，这里会按分钟显示输出速度。")
                    .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
            }
        }.padding(14).settingsSurface()
    }

    private func rate(_ label: String, value: Double?, estimated: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(label).font(.callout).foregroundStyle(Color.supportingText)
            Text(speed(value, estimated: estimated)).font(.system(size: 17, weight: .semibold)).monospacedDigit()
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private var providerPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "今日服务商对比", symbol: "chart.bar.xaxis")
            Text("按服务商和模型分开统计。平均耗时按请求计算，均速按响应时长加权。")
                .font(.caption).foregroundStyle(Color.supportingText)
            if metrics.providerComparisons.isEmpty {
                empty("暂无可比较样本", detail: "不同 Provider 的响应完成后，在这里按模型展示。")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        ForEach(metrics.providerComparisons) { comparison in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(comparison.provider).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(comparison.provider)
                                    Spacer()
                                    Text("平均耗时 " + elapsed(comparison.averageResponseSeconds)).monospacedDigit().fixedSize()
                                }
                                HStack {
                                    Text(comparison.model).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text("首输出 " + (comparison.firstOutputWaitSeconds.map(elapsed) ?? "—")).fixedSize()
                                        .help("首条可观察输出等待均值，\(comparison.firstOutputSampleCount) 个样本。不是网络首字节延迟。")
                                }.font(.callout).foregroundStyle(Color.supportingText)
                                Text("均速 \(speed(comparison.averageTokensPerSecond, estimated: false)) · 峰值 \(speed(comparison.peakTokensPerSecond, estimated: false)) tok/s · \(comparison.sampleCount) 次 · \(compact(comparison.outputTokens)) token · \(comparison.confidence)")
                                    .font(.caption).foregroundStyle(Color.supportingText)
                            }
                            Divider()
                        }
                    }
                }.frame(maxHeight: 300)
            }
            Text("不同任务、推理强度和输出长度会影响速度；不是服务商排名。")
                .font(.caption).foregroundStyle(Color.supportingText)
        }.padding(18).frame(width: 430)
    }

    private func tasks(_ active: [CodexTaskMetric]) -> some View {
        let children = active.filter { $0.parentID != nil }.count
        let cli = active.filter(\.isCLI).count
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeading(title: "当前任务", symbol: "list.bullet.rectangle")
                if !active.isEmpty {
                    Text(children > 0 ? "\(active.count - children) 个主任务 · \(children) 个子任务" : "\(active.count) 个活跃")
                        .font(.callout).foregroundStyle(Color.supportingText)
                }
                Spacer()
                Text("桌面 \(active.count - cli) · CLI \(cli)")
                    .font(.callout).foregroundStyle(Color.supportingText)
            }
            if metrics.tasks.isEmpty {
                empty("暂无可观察任务", detail: "运行 Codex 桌面任务或 CLI 后自动显示。")
            } else {
                ForEach(Array(metrics.tasks.prefix(2))) { task in
                    TaskButton(task: task) {
                        selectedTaskID = task.id
                        showsTaskInspector = true
                    }
                    if task.id != metrics.tasks.prefix(2).last?.id { Divider() }
                }
                if metrics.tasks.count > 2 {
                    Button("查看全部 \(metrics.tasks.count) 项任务") {
                        selectedTaskID = nil
                        showsTaskInspector = true
                    }
                }
            }
        }.padding(14).settingsSurface()
            .popover(isPresented: $showsTaskInspector, arrowEdge: .trailing) {
                TaskInspector(selectedTaskID: $selectedTaskID)
                    .padding(18).frame(width: 390).background(Color(nsColor: .windowBackgroundColor))
            }
    }

    private var quota: some View {
        let local = providerQuotas
        let reading = loginQuota.reading
        let quotas = local.isEmpty ? reading.windows.activeWindows(at: now) : local
        let stale = local.isEmpty && reading.failed
        let expired = local.isEmpty ? reading.windows.filter { ($0.resetsAt ?? .distantFuture) <= now } : []
        let source = local.isEmpty
            ? (model.provider == nil ? "ChatGPT 登录账号" : "ChatGPT 账号 · 非当前服务额度")
            : (model.provider.map { "当前服务 · " + $0.name } ?? "Codex 官方 · 本机会话")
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
                empty("暂无额度信息", detail: loginQuota.status)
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

    private var costText: String {
        guard let cost = metrics.todayCostUSD else { return "—" }
        if cost > 0 && cost < 0.01 { return "< $0.01" }
        return String(format: "$%.2f", cost)
    }

    private func compact(_ value: Int, precise: Bool = false) -> String {
        guard value >= 1_000 else { return String(value) }
        let (unit, suffix) = value >= 1_000_000_000 ? (1e9, "B") : value >= 1_000_000 ? (1e6, "M") : (1e3, "K")
        let number = Double(value) / unit
        let decimals = precise || number < 10 ? 2 : number < 100 ? 1 : 0
        return String(format: "%.*f", decimals, number) + suffix
    }
}

private func confidence(_ count: Int) -> String {
    if count == 0 { return "暂无实测样本" }
    if count < 3 { return "\(count) 次 · 样本不足" }
    if count < 10 { return "\(count) 次 · 有限参考" }
    return "\(count) 次 · 较充分"
}

private func elapsed(_ seconds: Double) -> String {
    let value = max(0, seconds)
    if value < 60 { return String(format: "%.1f 秒", value) }
    if value < 3600 { return "\(Int(value) / 60) 分 \(Int(value) % 60) 秒" }
    return "\(Int(value) / 3600) 时 \(Int(value) / 60 % 60) 分"
}

private func empty(_ title: String, detail: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
        Text(title).font(.callout.weight(.medium))
        Text(detail).font(.caption).foregroundStyle(Color.supportingText)
    }.padding(.vertical, 8)
}

private func speed(_ value: Double?, estimated: Bool) -> String {
    guard let value else { return "—" }
    return (estimated ? "≈" : "") + String(format: "%.0f", value)
}

private struct TaskButton: View {
    let task: CodexTaskMetric
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                TaskSummary(task: task)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 2)
        }.buttonStyle(NavigationRowStyle()).padding(.horizontal, -9)
            .accessibilityHint("查看本轮任务的耗时分布")
    }
}

private struct TaskSummary: View {
    let task: CodexTaskMetric

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                if task.parentID != nil { Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary) }
                Circle().fill(task.attention != nil || task.warning != nil ? Color.orange : task.phase == .finished ? Color.secondary : Color.green).frame(width: 6, height: 6)
                Text(task.isCLI ? "CLI" : "桌面").fontWeight(.medium)
                Text(task.attention?.title ?? task.phase.title).foregroundStyle(Color.supportingText)
                if let started = task.phaseStartedAt, task.phase != .finished {
                    Text(elapsed(Date().timeIntervalSince(started))).font(.caption).monospacedDigit().foregroundStyle(Color.supportingText)
                }
                Spacer()
                Text(speed(task.outputTokensPerSecond, estimated: task.speedEstimated) + " tok/s").monospacedDigit()
                    .help("最近 3 秒实时吞吐量；≈ 表示包含估算。")
            }
            HStack(spacing: 7) {
                Text([task.model ?? "模型未提供", task.effort].compactMap { $0 }.joined(separator: " · ")).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("均速 " + speed(task.averageTokensPerSecond, estimated: false))
                    .foregroundStyle(task.slowdownRatio.map { $0 < 0.5 ? Color.red : $0 < 0.8 ? Color.orange : Color.supportingText } ?? Color.supportingText)
                    .help(confidence(task.averageSampleCount) + "；该会话近期完成响应均速。降速色与同 Provider、模型此前历史比较，基准 \(task.baselineSampleCount) 个样本。")
                Text("最近首输出 " + (task.firstOutputWaitSeconds.map(elapsed) ?? "—"))
                    .help("本会话最近一次响应从请求开始到首条可观察模型输出事件的时间，受本地日志写入时机影响；不是网络首字节延迟。")
            }.font(.subheadline).foregroundStyle(Color.supportingText)
            if let warning = task.warning {
                Label {
                    Text(warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                }.font(.subheadline)
            }
        }
    }
}

@MainActor
private struct TaskInspector: View {
    @Binding var selectedTaskID: String?
    @ObservedObject private var monitor = TaskActivityMonitor.shared

    var body: some View {
        let metrics = monitor.metrics
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeading(title: selectedTaskID == nil ? "当前任务" : "本轮耗时", symbol: selectedTaskID == nil ? "list.bullet.rectangle" : "timer")
                Spacer()
                if selectedTaskID != nil && metrics.tasks.count > 1 {
                    Button("全部任务") { selectedTaskID = nil }.controlSize(.small)
                }
            }
            if let selectedTaskID {
                if let task = metrics.tasks.first(where: { $0.id == selectedTaskID }) {
                    TaskSummary(task: task)
                    Divider()
                    if let turn = task.turn {
                        timingBreakdown(turn)
                    } else {
                        empty("本轮计时不完整", detail: "未观察到本轮开始事件，暂不计算耗时占比。")
                    }
                } else {
                    empty("任务已离开当前列表", detail: "仅展示本机仍可观察的任务。")
                }
            } else if metrics.tasks.isEmpty {
                Text("暂无可观察任务").foregroundStyle(Color.supportingText)
            } else if metrics.tasks.count <= 3 {
                taskRows
            } else {
                ScrollView { taskRows.padding(.horizontal, 9) }.frame(height: 300)
            }
        }
    }

    private var taskRows: some View {
        VStack(spacing: 10) {
            ForEach(monitor.metrics.tasks) { task in
                TaskButton(task: task) { selectedTaskID = task.id }
                if task.id != monitor.metrics.tasks.last?.id { Divider() }
            }
        }
    }

    private func timingBreakdown(_ turn: CodexTurnMetric) -> some View {
        let parts: [(title: String, seconds: Double, color: Color)] = [
            ("等待响应", turn.waitingSeconds, .orange), ("模型生成", turn.generatingSeconds, .blue),
            ("工具执行", turn.toolSeconds, .teal), ("人工等待及其他", turn.otherSeconds, .secondary)
        ]
        let total = turn.elapsedSeconds
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已用 " + elapsed(total)).font(.headline)
                Spacer()
                Text("记录到 \(turn.requestCount) 次请求").font(.callout).foregroundStyle(Color.supportingText)
            }
            if total > 0 {
                GeometryReader { bar in
                    HStack(spacing: 0) {
                        ForEach(parts.indices, id: \.self) { index in
                            parts[index].color.frame(width: bar.size.width * parts[index].seconds / total)
                        }
                    }
                }.frame(height: 9).clipShape(Capsule()).accessibilityHidden(true)
            }
            ForEach(parts.indices, id: \.self) { index in
                let part = parts[index]
                HStack(spacing: 8) {
                    Circle().fill(part.color).frame(width: 8, height: 8)
                    Text(part.title)
                    Spacer()
                    Text(elapsed(part.seconds))
                    Text(total > 0 ? String(format: "%.0f%%", 100 * part.seconds / total) : "—")
                        .frame(width: 47, alignment: .trailing).foregroundStyle(Color.supportingText)
                }.accessibilityElement(children: .combine)
            }
            Divider()
            HStack {
                Text("本轮首次输出")
                Spacer()
                Text(turn.firstOutputWaitSeconds.map(elapsed) ?? "尚未观察到")
            }
            Text("按本机日志估算。并行工具按实际经过时间计，人工等待和无法归类的间隔合并显示。")
                .font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
        }.monospacedDigit()
    }
}

private struct SpeedTrend: View, Equatable {
    let points: [CodexSpeedPoint]
    let baseline: Double?
    @State private var hovered: Int?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.baseline == rhs.baseline && lhs.points == rhs.points
    }

    var body: some View {
        let highest = max(1, points.map(\.tokensPerSecond).max() ?? 0, baseline ?? 0)
        VStack(spacing: 7) {
            GeometryReader { area in
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(points.indices, id: \.self) { index in
                        let point = points[index]
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(chartColor(point))
                            .frame(maxWidth: .infinity)
                            .frame(height: point.sampleCount > 0 ? max(3, area.size.height * point.tokensPerSecond / highest) : 2)
                            .overlay(RoundedRectangle(cornerRadius: 1.5).stroke(Color.primary.opacity(hovered == index ? 0.7 : 0), lineWidth: 1))
                            .padding(.horizontal, 1)
                            .frame(height: area.size.height, alignment: .bottom)
                            .contentShape(Rectangle())
                            .onHover { inside in
                                if inside { hovered = index } else if hovered == index { hovered = nil }
                            }
                            .accessibilityLabel(Text(point.date, style: .time) + Text("，") + Text(description(point)))
                            .accessibilityHidden(point.sampleCount == 0)
                    }
                }
                if let baseline {
                    Path { path in
                        let y = area.size.height * (1 - baseline / highest)
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: area.size.width, y: y))
                    }
                    .stroke(Color.primary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .allowsHitTesting(false)
                }
            }.frame(height: 72)
            HStack {
                if hovered == nil { Text("60 分钟前") }
                Spacer()
                if let hovered, points.indices.contains(hovered) {
                    let point = points[hovered]
                    Text(point.date.formatted(date: .omitted, time: .shortened) + " · " + description(point)).foregroundStyle(.primary)
                } else {
                    Text("每柱 1 分钟 · \(points.reduce(0) { $0 + $1.sampleCount }) 次响应")
                }
                Spacer()
                if hovered == nil { Text("现在") }
            }.monospacedDigit().lineLimit(1)
            HStack(spacing: 6) {
                if baseline != nil {
                    Path { line in
                        line.move(to: .zero)
                        line.addLine(to: CGPoint(x: 20, y: 0))
                    }.stroke(style: StrokeStyle(lineWidth: 1, dash: [4, 3])).frame(width: 20, height: 1)
                    Text("10 分钟均速")
                }
                Spacer(minLength: 4)
                Circle().fill(Color.orange).frame(width: 6, height: 6)
                Text("低于基准 80%")
                Circle().fill(Color.red).frame(width: 6, height: 6)
                Text("低于 50%")
            }.help("与同一服务商、同一模型此前 30 分钟的均速比较。基准至少需要 3 个样本。")
        }.font(.subheadline).foregroundStyle(Color.supportingText)
    }

    private func description(_ point: CodexSpeedPoint) -> String {
        guard point.sampleCount > 0 else { return "无响应样本" }
        let speed = String(format: "%.1f", point.tokensPerSecond)
        let duration = point.averageResponseSeconds.map { String(format: " · %.1f 秒/次", $0) } ?? ""
        return "\(speed) tok/s\(duration) · \(point.sampleCount) 次 · \(point.outputTokens.formatted()) token"
    }

    private func chartColor(_ point: CodexSpeedPoint) -> Color {
        guard point.sampleCount > 0 else { return Color.primary.opacity(0.09) }
        guard let ratio = point.slowdownRatio else { return .accentColor }
        if ratio < 0.5 { return .red }
        if ratio < 0.8 { return .orange }
        return .accentColor
    }
}
