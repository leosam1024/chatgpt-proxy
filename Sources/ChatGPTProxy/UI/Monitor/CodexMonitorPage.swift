import SwiftUI

@MainActor
struct CodexMonitorPage: View {
    @ObservedObject var model: ProxyModel
    let notifications: GuardSystemNotifications
    let availableHeight: CGFloat
    @ObservedObject private var monitor = TaskActivityMonitor.shared
    @State private var now = Date()
    @State private var usageRange = CodexUsageRange.today
    @State private var historyFailed = false

    private var metrics: CodexSnapshot { monitor.metrics }
    private var providerQuotas: [CodexQuotaMetric] { metrics.currentQuotas(provider: model.provider, now: now) }

    var body: some View {
        let refreshSeconds = model.windowVisible && model.windowExposed ? 15 : 0
        let period = CodexUsagePeriod(usageRange, now: Date())
        let usage = monitor.usageHistory.total(for: period, snapshot: metrics)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SectionHeading(title: "Codex 概览", symbol: "chart.bar.xaxis")
                Picker("统计时段", selection: $usageRange) {
                    ForEach(CodexUsageRange.allCases, id: \.self) { range in
                        Text(range.rawValue).tag(range)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 208)
                    .help("按本机日期统计桌面与 CLI 的未压缩会话记录。近 7 天包含今天。")
                Text(usageCaption(period)).font(.callout).foregroundStyle(Color.supportingText)
                Spacer()
                if monitor.usageHistory.isIncomplete(period) {
                    Label("部分记录未读", systemImage: "exclamationmark.triangle")
                        .help("部分会话文件读取失败，点刷新重试。")
                } else if usageRange != .yesterday {
                    Text(monitor.discoveringHistory ? "正在补齐今日用量…" : metrics.observedAt.map { "最近记录 " + $0.formatted(date: .omitted, time: .standard) } ?? "等待本机会话记录")
                        .font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
                }
                Button {
                    if usageRange != .today { monitor.clearUsageHistory() }
                    monitor.refresh()
                    if providerQuotas.isEmpty { CodexLoginQuota.shared.refresh(force: true) }
                } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("刷新 Codex 监控").help("刷新所选时段的用量、当前任务和额度，不检测网络服务")
                    .disabled(usage == nil && !historyFailed)
            }.lineLimit(1)
            if let usage {
                overview(usage)
            } else {
                HStack(spacing: 8) {
                    if historyFailed {
                        Label("无法读取本机会话记录，请刷新重试", systemImage: "exclamationmark.triangle")
                    } else {
                        ProgressView().controlSize(.small)
                        Text("正在统计\(usageRange.rawValue)的用量…")
                    }
                }.frame(maxWidth: .infinity).frame(height: 88).settingsSurface()
                    .task(id: period, priority: .utility) {
                        historyFailed = false
                        do { try await monitor.loadUsageHistory(period) }
                        catch { if !Task.isCancelled { historyFailed = true } }
                    }.id(monitor.usageHistory.id)
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    CodexSpeedPanel(metrics: metrics)
                    CodexTaskList(active: metrics.activeTasks, completed: metrics.recentCompleted, capacity: availableHeight >= 610 ? 5 : 4)
                }.frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 12) {
                    ServicePanel(model: model)
                    CodexQuotaCard(local: providerQuotas, providerName: model.provider?.name, now: now, notifications: notifications)
                }.frame(width: 310)
            }
        }
        .task(id: refreshSeconds) {
            guard refreshSeconds > 0 else { return }
            while !Task.isCancelled {
                now = Date()
                if providerQuotas.isEmpty { CodexLoginQuota.shared.refresh() }
                try? await Task.sleep(nanoseconds: UInt64(refreshSeconds) * 1_000_000_000)
            }
        }
    }

    private func usageCaption(_ period: CodexUsagePeriod) -> String {
        guard let first = period.days.first else { return "本机 · 桌面与 CLI" }
        let format = Date.FormatStyle().month(.twoDigits).day(.twoDigits)
        if period.range == .yesterday { return first.formatted(format) }
        return first.formatted(format) + " – " + period.today.formatted(format)
    }

    private func overview(_ usage: CodexUsage) -> some View {
        let requests = usage.requestCount
        let input = usage.inputTokens, output = usage.outputTokens
        let reported = usage.cacheReportedInput
        let cacheDetail: String
        if reported == 0 {
            cacheDetail = "暂无缓存记录"
        } else if reported < input {
            cacheDetail = String(format: "覆盖 %.1f%% 的输入", 100 * Double(reported) / Double(input))
        } else {
            cacheDetail = "命中 \(codexTokenCount(usage.cachedTokens)) token"
        }
        return HStack(spacing: 0) {
            metric("请求数", value: requests.formatted(),
                   detail: requests == 0 ? "暂无用量记录" : "平均输出 \(codexTokenCount(output / requests)) token")
                .help("按所选时段的非空用量去重。一次提问可能调用模型多次；不含服务检测、普通聊天或未上报用量的请求。")
            Divider()
            metric("平均响应耗时", value: usage.averageResponseSeconds.map(codexElapsed) ?? "—",
                   detail: usage.timedCount > 0 ? "\(usage.timedCount.formatted()) 次有效计时" : "暂无有效计时")
                .help("\(requests) 次请求中，\(usage.timedCount) 次有有效计时。包含等待和生成，不含工具执行和已识别的上下文压缩。仅统计 0.5–300 秒的样本，不是网络延迟。")
            Divider()
            metric("Token 用量", value: codexTokenCount(input + output, precise: true), detail: "输入 \(codexTokenCount(input)) · 输出 \(codexTokenCount(output))")
                .help("输入 \(input.formatted()) token（含缓存），输出 \(output.formatted()) token。")
            Divider()
            metric("缓存命中率", value: usage.cacheHitRatio.map { String(format: "%.1f%%", $0 * 100) } ?? "—", detail: cacheDetail)
                .help("命中 \(usage.cachedTokens.formatted()) ÷ 已上报缓存信息的输入 \(reported.formatted()) token。未报告缓存的请求不参与计算。")
            Divider()
            metric("估算费用", value: costText(usage.costUSD),
                   detail: usage.unpricedResponses > 0 ? "未计入 \(usage.unpricedResponses) 次请求" : "API 等值 · 美元")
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

    private func costText(_ cost: Double?) -> String {
        guard let cost else { return "—" }
        if cost > 0 && cost < 0.01 { return "< $0.01" }
        return String(format: "$%.2f", cost)
    }
}
