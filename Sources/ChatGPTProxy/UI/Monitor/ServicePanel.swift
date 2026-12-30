import SwiftUI

struct ServicePanel: View {
    @ObservedObject var model: ProxyModel
    @State private var hovered: ServiceKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                SectionHeading(title: "服务连通性", symbol: "network")
                Spacer(minLength: 2)
                Picker("定时检测", selection: $model.preferences.serviceCheckMinutes) {
                    ForEach(ServiceCheckInterval.allCases, id: \.self) { interval in
                        Text(interval.title).tag(interval)
                    }
                }.labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
                    .disabled(model.settingsStorageError != nil)
                    .help("定时检测服务和出口 IP，不扫描端口。收起后暂停查询出口 IP，开启代理提醒时只检查官网。")
                Button("检测全部", action: model.checkAllServices)
                    .disabled(model.isBusy).keyboardShortcut("r", modifiers: .command)
                    .controlSize(.small).help("只检测服务，不扫描代理端口（⌘R）")
            }.padding(.bottom, 7)
            ForEach(model.monitoredServices, id: \.self) { kind in
                Divider()
                summaryRow(kind)
            }
            Divider()
            HStack(spacing: 4) {
                if let last = model.lastFullServiceCheck {
                    Text("全检 " + last.formatted(date: .omitted, time: .shortened))
                        .font(.caption).monospacedDigit().foregroundStyle(Color.supportingText)
                        .help("上次全检：" + last.formatted(date: .numeric, time: .standard)).accessibilityLabel("上次全检 " + last.formatted(date: .omitted, time: .standard))
                }
                Spacer(minLength: 0)
                ConnectionDiagnostics(model: model).controlSize(.small)
            }.padding(.top, 8)
        }.padding(12).settingsSurface()
    }

    private func serviceName(_ kind: ServiceKind) -> String {
        kind == .custom ? "Codex · " + (model.provider?.name ?? "自定义服务") : kind.rawValue
    }

    private func summaryRow(_ kind: ServiceKind) -> some View {
        let state = model.monitoredState(kind)
        let route = model.monitoredRoute(kind)
        let title = serviceName(kind)
        let allowsWS = kind == .custom && model.provider?.supportsWebSockets == true
        let latency = route.flatMap { model.displayedResult($0)?.latencyMilliseconds }
        let detail = route == nil ? "对比线路" : latency.map { "\($0) ms" } ?? state.label
        return Button { model.inspectedService = kind } label: {
            HStack(spacing: 6) {
                Image(systemName: state.symbol).foregroundStyle(state.color).accessibilityHidden(true)
                Text(title).lineLimit(1).truncationMode(.middle)
                if kind == .custom, let route {
                    Text(route == .customDirect ? "直连" : "代理").font(.caption).foregroundStyle(Color.supportingText).fixedSize()
                }
                if allowsWS {
                    Text("允许 WS").font(.caption).foregroundStyle(Color.supportingText).fixedSize()
                }
                Spacer(minLength: 0)
                Text(verbatim: detail).monospacedDigit().foregroundStyle(state == .unreachable ? Color.red : Color.supportingText).fixedSize()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .font(.callout).frame(minHeight: 30).contentShape(Rectangle())
            .background(Color.primary.opacity(hovered == kind ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).onHover { hovered = $0 ? kind : nil }
        .accessibilityValue(state.label)
        .help(allowsWS ? "配置允许 WebSocket，实际使用的协议见「当前任务」。" : title + " · " + state.label + "，点按查看地址和检测详情")
        .popover(isPresented: Binding(get: { model.inspectedService == kind }, set: { presented in
            if !presented && model.inspectedService == kind { model.inspectedService = nil }
        }), arrowEdge: .leading) { serviceDetailPanel(kind) }
    }

    private func serviceDetailPanel(_ kind: ServiceKind) -> some View {
        let custom = kind == .custom
        let kinds = custom ? ServiceKind.customRoutes : [kind]
        let title = serviceName(kind)
        let url = model.serviceURL(kind) ?? ""
        let checking = kinds.contains { model.checkingServices.contains($0) }
        return ScrollView { VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Text(title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle).layoutPriority(1).help(title)
                Spacer(minLength: 0)
                Button {
                    model.startNetworkOperation { await model.checkServices(kinds) }
                } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 26, height: 26).contentShape(Rectangle())
                }.buttonStyle(.borderless).disabled(model.isBusy || checking)
                .help("检测 " + title).accessibilityLabel("检测 " + title)
            }
            HStack(spacing: 4) {
                Text(url).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                CopyAddressButton(value: url, label: "复制 \(title) 地址")
            }.font(.callout).foregroundStyle(Color.supportingText)

            if custom && model.provider?.hasRedactedQuery == true {
                Label("已省略查询参数，复制和检测均不携带。", systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
                    .help("只处理本工具读取的地址，不会改写 config.toml。")
            }
            if !custom {
                serviceDetail(kind)
                if let result = model.displayedResult(kind) { ProbeDiagnosticsView(result: result) }
                if model.serviceState(kind) == .unreachable {
                    Button("检查代理配置") { model.selectedPage = .proxy }
                }
            } else {
                let decision = model.customProviderBypassDecision
                if model.provider?.supportsWebSockets == true {
                    Text("配置允许 WebSocket，实际使用的协议见「当前任务」。")
                        .font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
                }
                Text(decision.routeSummary).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .help(decision.routeSummary + "。按规则推算，不代表客户端已应用。")
                if let ip = model.displayedResult(.customDirect)?.directPeerIP {
                    HStack(spacing: 5) {
                        Text("直连 IP").foregroundStyle(Color.supportingText).fixedSize()
                        Text(verbatim: ip).monospacedDigit().textSelection(.enabled)
                            .lineLimit(1).allowsTightening(true).minimumScaleFactor(0.9)
                            .help("直连节点：\(ip)。可能是 CDN，代理端可能连接到不同地址。")
                        CopyAddressButton(value: ip, label: "复制直连 IP")
                    }.font(.callout)
                }
                ForEach(kinds, id: \.self) { route in
                    let alternate = decision.preferredRoute.map { $0 != route } ?? false
                    HStack(spacing: 8) {
                        Text(route == .custom ? "代理" : "直连")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(alternate ? Color.supportingText : .primary)
                        serviceDetail(route, alternate: alternate)
                    }
                    .frame(minHeight: 22)
                    .accessibilityElement(children: .combine)
                    if let result = model.displayedResult(route) { ProbeDiagnosticsView(result: result) }
                }
                Button("在代理配置中试算此地址") {
                    model.bypassSearch = ""
                    model.bypassPreviewAddress = url
                    model.inspectedService = nil
                    model.selectedPage = .proxy
                }
            }
            Divider()
            Text("仅检测网络，不发送密钥或调用模型；HTTP 响应不等于登录成功或模型可调用。").font(.callout).foregroundStyle(Color.supportingText)
        }
        .padding(16) }.frame(width: 420).frame(maxHeight: custom ? 540 : 420).fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func serviceDetail(_ kind: ServiceKind, alternate: Bool = false) -> some View {
        let state = model.serviceState(kind)
        return HStack(spacing: 5) {
            Image(systemName: state.symbol)
                .foregroundStyle(alternate ? Color.secondary : state.color)
                .accessibilityHidden(true)
            Text(state.label).fontWeight(.medium).fixedSize()
                .foregroundStyle(alternate ? Color.supportingText : .primary)
            if let result = model.displayedResult(kind) {
                Divider().frame(height: 11).padding(.horizontal, 3)
                Text(result.summary).foregroundStyle(Color.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 2)
            latency(kind)
        }.font(.callout).frame(minHeight: 20)
    }

    @ViewBuilder
    private func latency(_ kind: ServiceKind) -> some View {
        if let ms = model.displayedResult(kind)?.latencyMilliseconds {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: String(ms)).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                Text("ms").font(.callout).foregroundStyle(Color.supportingText)
            }.fixedSize().accessibilityElement(children: .combine)
        }
    }
}

private extension ServiceAccessState {
    var symbol: String {
        switch self {
        case .unknown: return "minus.circle"
        case .checking: return "ellipsis.circle"
        case .reachable: return "checkmark.circle.fill"
        case .unreachable: return "xmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .unknown, .checking: return .secondary
        case .reachable: return .green
        case .unreachable: return .red
        }
    }
}
