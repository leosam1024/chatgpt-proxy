import SwiftUI

struct ServiceHistory {
    enum LatencyBand: CaseIterable {
        case normal, slow, verySlow

        init(milliseconds: Int) {
            switch milliseconds {
            case ...1500: self = .normal
            case ...2500: self = .slow
            default: self = .verySlow
            }
        }

        var range: String {
            switch self {
            case .normal: return "≤ 1500 ms"
            case .slow: return "1501–2500 ms"
            case .verySlow: return "> 2500 ms"
            }
        }

        var color: Color {
            switch self {
            case .normal: return .green
            case .slow: return .yellow
            case .verySlow: return .red
            }
        }
    }

    struct Sample {
        let date: Date
        let reachable: Bool
        let latency: Int?
    }
    private var samples: [Sample] = []

    mutating func record(_ result: HTTPProbeResult, at now: Date = Date()) {
        samples.removeAll { now.timeIntervalSince($0.date) >= 3600 }
        samples.append(Sample(date: now, reachable: result.isReachable, latency: result.latencyMilliseconds))
    }

    func summary(at now: Date = Date()) -> (count: Int, percent: Int, mean: Int?, failures: Int, recent: [Sample])? {
        let hour = samples.filter { now.timeIntervalSince($0.date) < 3600 }
        guard !hour.isEmpty else { return nil }
        let successes = hour.filter(\.reachable)
        let times = successes.compactMap(\.latency)
        return (hour.count, 100 * successes.count / hour.count, times.isEmpty ? nil : times.reduce(0,+) / times.count,
                hour.reversed().prefix { !$0.reachable }.count, Array(hour.suffix(12)))
    }
}

struct ConnectionDiagnostics: View {
    @ObservedObject var model: ProxyModel
    @State private var consistency = false
    @State private var exitIP = false
    @State private var history = false

    var body: some View {
        HStack {
            Button { consistency = true } label: { Label("配置检查", systemImage: "checklist") }
                .popover(isPresented: $consistency) { ProxyConsistencyView(model: model).background(Color(nsColor: .windowBackgroundColor)) }
            Button { exitIP = true } label: { Label("出口 IP", systemImage: "globe") }
                .disabled(model.currentProxyIdentity.host == nil || model.currentProxyIdentity.port == nil)
                .popover(isPresented: $exitIP) {
                    ExitIPView(model: model).background(Color(nsColor: .windowBackgroundColor))
                }
                .onChange(of: model.currentProxyIdentity) { _ in exitIP = false }
            Button { history = true } label: { Label("近 1 小时", systemImage: "chart.bar") }
                .popover(isPresented: $history) { ServiceHistoryView(model: model).background(Color(nsColor: .windowBackgroundColor)) }
        }
    }
}

struct ServiceHistoryView: View {
    @ObservedObject var model: ProxyModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("网络质量 · 近 1 小时").font(.headline)
                    Spacer()
                    Text(model.serviceCheckInterval.title).foregroundStyle(Color.supportingText)
                }
                HStack(spacing: 12) {
                    Text("服务 / 线路")
                    Spacer()
                    Text("检测").frame(width: 40, alignment: .trailing)
                    Text("可达率").frame(width: 52, alignment: .trailing)
                    Text("平均延迟").frame(width: 80, alignment: .trailing)
                    Text("连续失败").frame(width: 58, alignment: .trailing)
                    Text("最近 12 次").frame(width: 118, alignment: .trailing)
                }.font(.callout).foregroundStyle(Color.supportingText)
                ForEach(ServiceKind.allCases.filter { model.serviceURL($0) != nil }, id: \.self) { kind in
                    Divider()
                    HStack(spacing: 12) {
                        Text(routeName(kind)).fontWeight(.medium).lineLimit(1)
                        Spacer()
                        if let s = model.history[kind]?.summary(at: context.date) {
                            Text("\(s.count) 次").frame(width: 40, alignment: .trailing)
                            Text("\(s.percent)%").frame(width: 52, alignment: .trailing)
                            HStack(spacing: 5) {
                                if let mean = s.mean {
                                    latencyDot(.init(milliseconds: mean))
                                    Text(verbatim: "\(mean) ms")
                                } else { Text("—") }
                            }.frame(width: 80, alignment: .trailing)
                            Text("\(s.failures) 次")
                                .fontWeight(s.failures > 0 ? .semibold : .regular)
                                .foregroundStyle(s.failures > 0 ? Color.primary : Color.supportingText)
                                .frame(width: 58, alignment: .trailing)
                            trend(s.recent)
                        } else { Text("暂无检测记录").foregroundStyle(Color.supportingText) }
                    }.monospacedDigit().frame(minHeight: 24)
                }
                Divider()
                HStack(spacing: 18) {
                    ForEach(ServiceHistory.LatencyBand.allCases, id: \.self) { band in
                        HStack(spacing: 5) { latencyDot(band); Text(band.range) }
                    }
                    HStack(spacing: 5) { failureMark; Text("连接失败") }
                }.font(.callout).monospacedDigit()
                Text("统计本次运行近 1 小时的记录，平均延迟只计可达请求。最右侧是最新一次。")
                    .font(.callout).foregroundStyle(Color.supportingText)
                if model.notifyProxyChanges && model.serviceCheckInterval != .manual {
                    Text("收起到菜单栏后仅检测官网，各服务的检测次数可能不同。")
                        .font(.callout).foregroundStyle(Color.supportingText)
                }
            }.padding(18).frame(width: 620)
        }
    }

    private func routeName(_ kind: ServiceKind) -> String {
        switch kind {
        case .custom: return "自定义 · 代理"
        case .customDirect: return "自定义 · 直连"
        default: return kind.rawValue
        }
    }

    private func latencyDot(_ band: ServiceHistory.LatencyBand) -> some View {
        Circle().fill(band.color).overlay(Circle().strokeBorder(Color.black.opacity(0.16), lineWidth: 0.7))
            .frame(width: 8, height: 8).accessibilityHidden(true)
    }

    private var failureMark: some View {
        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.red)
    }

    private func trend(_ samples: [ServiceHistory.Sample]) -> some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(samples.indices, id: \.self) { index in
                let sample = samples[index]
                let label = sample.date.formatted(date: .omitted, time: .standard) + " · " + (sample.latency.map { "\($0) ms" } ?? "不可达")
                Group {
                    if sample.reachable, let ms = sample.latency {
                        let shape = RoundedRectangle(cornerRadius: 2)
                        shape.fill(ServiceHistory.LatencyBand(milliseconds: ms).color)
                            .overlay(shape.strokeBorder(Color.black.opacity(0.16), lineWidth: 0.7))
                            .frame(width: 6, height: min(24, 4 + CGFloat(ms) / 150))
                    } else {
                        failureMark
                    }
                }
                .frame(width: 8, height: 24, alignment: .bottom)
                .contentShape(Rectangle()).help(label).accessibilityLabel(label)
            }
        }.frame(width: 118, alignment: .trailing)
    }
}
