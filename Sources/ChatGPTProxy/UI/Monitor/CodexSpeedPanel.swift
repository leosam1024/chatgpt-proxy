import SwiftUI

struct CodexSpeedPanel: View {
    let metrics: CodexSnapshot
    @State private var showsProviders = false

    var body: some View {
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
                rate("近 3 秒吞吐", value: metrics.outputTokensPerSecond, estimated: metrics.speedEstimated)
                    .help("活跃任务近 3 秒的合计输出速度。≈ 表示含历史估算，不代表这一刻正在生成。")
                rate("10 分钟均速", value: metrics.averageTokensPerSecond)
                    .help("虚线表示近 10 分钟的总输出 token ÷ 总响应耗时，按时长加权。" + codexConfidence(metrics.measuredSampleCount))
                rate("小时峰值", value: peak)
                    .help("近 1 小时内，单次响应的最高输出速度。")
            }
            if peak != nil {
                SpeedTrend(points: metrics.history, baseline: metrics.averageTokensPerSecond).equatable()
            } else {
                codexEmptyState("近 1 小时没有生成样本", detail: "Codex 完成响应后，这里会按分钟显示输出速度。")
                    .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
            }
        }.padding(14).settingsSurface()
    }

    private func rate(_ label: String, value: Double?, estimated: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(label).font(.callout).foregroundStyle(Color.supportingText)
            Text(codexSpeed(value, estimated: estimated)).font(.system(size: 17, weight: .semibold)).monospacedDigit()
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private var providerPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "今日服务商对比", symbol: "chart.bar.xaxis")
            Text("按服务商和模型分开统计。平均耗时按请求计算，均速按响应时长加权。")
                .font(.caption).foregroundStyle(Color.supportingText)
            if metrics.providerComparisons.isEmpty {
                codexEmptyState("暂无可比较样本", detail: "不同 Provider 的响应完成后，在这里按模型展示。")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        ForEach(metrics.providerComparisons) { comparison in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(comparison.provider).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(comparison.provider)
                                    Spacer()
                                    Text("平均耗时 " + codexElapsed(comparison.averageResponseSeconds)).monospacedDigit().fixedSize()
                                }
                                HStack {
                                    Text(comparison.model).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text("首输出 " + (comparison.firstOutputWaitSeconds.map(codexElapsed) ?? "—")).fixedSize()
                                        .help("首条可观察输出等待均值，\(comparison.firstOutputSampleCount) 个样本。不是网络首字节延迟。")
                                }.font(.callout).foregroundStyle(Color.supportingText)
                                Text("均速 \(codexSpeed(comparison.averageTokensPerSecond, estimated: false)) · 峰值 \(codexSpeed(comparison.peakTokensPerSecond, estimated: false)) tok/s · \(comparison.sampleCount) 次 · \(codexTokenCount(comparison.outputTokens)) token · \(comparison.confidence)")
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
                Text("低于基准的 80%")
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
