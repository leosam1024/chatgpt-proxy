import SwiftUI

struct CopyAddressButton: View {
    let value: String
    let label: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(value, forType: .string)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help(copied ? "已复制" : label).accessibilityLabel(copied ? "已复制" : label)
    }
}

private struct PortButton: View {
    let port: Int
    let width: CGFloat
    let state: PortProbeState
    let selected: Bool
    let detail: String
    let result: HTTPProbeResult?
    let select: () -> Void
    @State private var hovered = false
    @State private var showingDetails = false

    private var inspectsOnClick: Bool {
        result != nil && (selected || state != .open)
    }

    var body: some View {
        Button {
            if inspectsOnClick { showingDetails = true }
            else { select() }
        } label: {
            HStack(spacing: 2) {
                if state == .open || state == .listening {
                    Image(systemName: state == .open ? "checkmark" : "exclamationmark").font(.system(size: 10, weight: .bold))
                }
                Text(verbatim: String(port)).fontWeight(selected ? .semibold : .regular).monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(state == .closed || state == .checking ? Color.supportingText : .primary)
            .frame(width: port >= 10000 ? width + 9 : width, height: 29)
            .background {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                if state == .open { shape.fill(Color.green.opacity(0.14)) }
                if state == .listening { shape.fill(Color.orange.opacity(0.18)) }
                if state == .closed { shape.fill(Color.primary.opacity(0.06)) }
                if hovered { shape.fill(Color.primary.opacity(0.07)) }
                if selected {
                    shape.strokeBorder(Color.accentColor, lineWidth: 2)
                } else if state == .unknown || state == .checking {
                    shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.75)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(Text(verbatim: "\(port) · \(detail)。" + (inspectsOnClick ? "点击查看检测详情。" : "点击选择此端口。")))
        .contextMenu {
            if result != nil { Button("查看检测详情") { showingDetails = true } }
            if !selected { Button("使用端口 " + String(port), action: select) }
        }
        .popover(isPresented: $showingDetails) {
            if let result {
                VStack(alignment: .leading, spacing: 10) {
                    Text("端口 \(String(port)) · 官网检测").font(.body.weight(.semibold))
                    Text(result.summary).font(.callout).foregroundStyle(Color.supportingText)
                    ProbeDiagnosticsView(result: result)
                    Divider()
                    HStack {
                        Text("仅 HTTP / Mixed · 最多 3 秒")
                            .font(.callout).foregroundStyle(Color.supportingText)
                        Spacer()
                        if !selected {
                            Button("使用此端口") {
                                showingDetails = false
                                select()
                            }
                        }
                    }
                }.padding(16).frame(width: 360).background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .accessibilityLabel(Text(verbatim: "端口 \(port)"))
        .accessibilityValue("\(state.label)\(selected ? "，已选择" : "")")
        .accessibilityHint(inspectsOnClick ? "查看检测详情" : "使用此端口")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ProbeDiagnosticsView: View {
    let result: HTTPProbeResult

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(result.diagnostics.indices, id: \.self) { index in
                let step = result.diagnostics[index]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: step.state == .passed ? "checkmark.circle.fill" : step.state == .failed ? "exclamationmark.circle.fill" : "minus.circle")
                        .foregroundStyle(step.state == .passed ? Color.green : step.state == .failed ? Color.orange : .secondary)
                        .accessibilityHidden(true)
                    Text(step.title).frame(width: 62, alignment: .leading)
                    Text(step.detail).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
                }.font(.callout).accessibilityElement(children: .combine)
            }
            if let suggestion = result.suggestion {
                Text(suggestion).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
            }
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

extension ContentView {
    var proxyPage: some View {
        let decision = model.bypassPreviewAddress.isEmpty ? nil : previewProxyBypass(model.bypassPreviewAddress, entries: model.preferences.bypassEntries)
        return VStack(spacing: 12) {
            ProxyPageHeader(model: model)
            GeometryReader { area in
                let leftWidth = min(430, max(394, (area.size.width * 0.46).rounded()))
                HStack(alignment: .top, spacing: 14) {
                    ScrollView {
                        VStack(spacing: 10) {
                            VStack(spacing: 9) {
                                proxyFields
                                Divider()
                                proxyPorts(width: leftWidth)
                            }.padding(12).settingsSurface()
                            environmentTools
                            BypassPreview(decision: decision, address: $model.bypassPreviewAddress)
                        }
                    }.frame(width: leftWidth)
                    BypassRules(model: model, decision: decision)
                }
            }
        }
    }

    private var proxyFields: some View {
        let locked = model.preferences.hasManuallySavedProxySettings
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                SectionHeading(title: "代理服务器", symbol: "server.rack")
                Spacer()
                Label(locked ? "启动时不探测" : "启动时自动探测", systemImage: locked ? "lock.fill" : "lock.open")
                    .font(.callout).foregroundStyle(Color.supportingText)
                Button(locked ? "解除锁定" : "锁定端口") {
                    if locked {
                        model.preferences.hasManuallySavedProxySettings = false
                        model.showStatus("下次启动时自动探测，当前端口不可用时才切换。")
                    } else { model.lockPort() }
                }.controlSize(.small)
                    .help(locked ? "恢复启动时探测，仅在当前端口不可用时切换。" : "固定使用当前端口，启动时不再自动探测。")
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("主机地址").font(.callout).foregroundStyle(Color.supportingText)
                    TextField("127.0.0.1", text: $model.preferences.proxyHost)
                        .help("留空使用 127.0.0.1").accessibilityLabel("代理主机地址")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("HTTP / Mixed 端口").font(.callout).foregroundStyle(Color.supportingText)
                    TextField("7890", text: Binding(get: { model.preferences.proxyPort }, set: { value in
                        if value.count <= 5 && value.allSatisfy({ $0.isASCII && $0.isNumber }) { model.preferences.proxyPort = value }
                    })).accessibilityLabel("HTTP 或 Mixed 代理端口")
                }.frame(width: 128)
            }.textFieldStyle(.roundedBorder)
            if normalizedProxyHost(from: model.preferences.proxyHost) == nil {
                InlineWarning(message: "只填主机名或 IP，协议和端口不用填在地址里。")
            } else if let port = model.currentProxyIdentity.port {
                if model.portState(port) == .closed {
                    InlineWarning(message: "当前端口连接未成功，点按端口查看详情").help(model.portResults[port]?.summary ?? "")
                } else if model.portState(port) == .listening {
                    InlineWarning(message: "端口已连接，官网未通；点按端口查看详情").help(model.portResults[port]?.summary ?? "")
                }
            } else {
                InlineWarning(message: "请输入 1 到 65535 之间的端口。")
            }
        }
        .disabled(model.isBusy)
    }

    private func proxyPorts(width: CGFloat) -> some View {
        let groups = model.displayedProxyPortGroups
        let ports = groups.flatMap(\.ports)
        let results = ports.compactMap { model.portResults[$0] }
        let available = results.filter(\.isReachable).count
        let portWidth = floor((width - 24 - 94 - 5 * 4) / 5)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                SectionHeading(title: "常见代理端口", symbol: "point.3.connected.trianglepath.dotted")
                Spacer()
                if !model.isProbingPorts {
                    Text(results.isEmpty ? "尚未探测" : "已测 \(results.count)/\(ports.count) · 可达 \(available)")
                        .font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
                        .help("已检测 \(results.count) 个端口，共 \(ports.count) 个。绿色：官网可达；橙色：端口已连接但上游未通；灰色：连接未成功；描边：未测。HTTP / Mixed，不支持纯 SOCKS；最多 3 秒。")
                }
                Button(model.isProbingPorts ? "探测中…" : "探测全部") {
                    model.startNetworkOperation(.ports) { await model.probeCandidatePorts() }
                }.disabled(model.isBusy).controlSize(.small)
                .help("通过各 HTTP / Mixed 端口检测官网，并刷新当前端口的服务结果。不自动切换端口。")
            }
            ForEach(groups) { group in
                HStack(spacing: 4) {
                    Text(group.name).font(.callout).frame(width: 94, alignment: .leading)
                    ForEach(group.ports, id: \.self) { port in
                        let state = model.portState(port)
                        PortButton(port: port, width: portWidth, state: state, selected: Int(model.preferences.proxyPort) == port,
                                   detail: model.isProbingPorts ? state.label : model.portResults[port]?.summary ?? state.label, result: model.portResults[port]) {
                            model.preferences.proxyPort = String(port)
                        }.disabled(model.isBusy)
                    }
                }
            }
        }
    }
}

private struct ProxyPageHeader: View {
    @ObservedObject var model: ProxyModel
    @State private var consistency = false

    var body: some View {
        let overview = model.serviceOverview
        let pending = overview.total - overview.failed - overview.reachable
        HStack(spacing: 10) {
            Button { model.selectedPage = .monitor } label: {
                HStack(spacing: 6) {
                    Image(systemName: overview.failed > 0 ? "exclamationmark.triangle.fill" : pending > 0 ? "network" : "checkmark.circle.fill")
                        .foregroundStyle(overview.failed > 0 ? Color.orange : pending > 0 ? Color.supportingText : .green)
                    Text(pending == overview.total ? "尚未检测服务" : "\(overview.reachable) / \(overview.total) 项服务可达")
                        .fontWeight(.medium).monospacedDigit().foregroundStyle(.primary)
                    if overview.failed > 0 { Text("\(overview.failed) 项失败").foregroundStyle(Color.supportingText) }
                    Text("查看监控")
                    Image(systemName: "chevron.right").font(.caption)
                }.frame(minHeight: 26).contentShape(Rectangle())
            }.buttonStyle(.borderless).help("查看延迟、HTTP 响应和线路详情")
            Spacer()
            Button("检测服务", action: model.checkAllServices)
                .disabled(model.isBusy).keyboardShortcut("r", modifiers: .command)
                .help("使用当前代理设置检测全部服务，不扫描端口（⌘R）")
            Button { consistency = true } label: { Label("配置检查", systemImage: "checklist") }
                .disabled(model.isUpdatingCodexEnvironment || model.isWaitingForEnvironmentSync)
                .help("比较已保存的配置、Codex .env 和 ChatGPT 启动参数")
                .popover(isPresented: $consistency) { ProxyConsistencyView(model: model).background(Color(nsColor: .windowBackgroundColor)) }
        }
    }
}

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
        let latency = route.flatMap { model.displayedResult($0)?.latencyMilliseconds }
        let detail = route == nil ? "对比线路" : latency.map { "\($0) ms" } ?? state.label
        return Button { model.inspectedService = kind } label: {
            HStack(spacing: 6) {
                Image(systemName: state.symbol).foregroundStyle(state.color).accessibilityHidden(true)
                Text(title).lineLimit(1).truncationMode(.middle)
                if kind == .custom, let route {
                    Text(route == .customDirect ? "直连" : "代理").font(.caption).foregroundStyle(Color.supportingText).fixedSize()
                }
                Spacer(minLength: 0)
                Text(verbatim: detail).monospacedDigit().foregroundStyle(state == .unreachable ? Color.red : Color.supportingText).fixedSize()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .font(.callout).frame(minHeight: 30).contentShape(Rectangle())
            .background(Color.primary.opacity(hovered == kind ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).onHover { hovered = $0 ? kind : nil }
        .accessibilityValue(state.label)
        .help(title + " · " + state.label + "，点按查看地址和检测详情")
        .popover(isPresented: Binding(get: { model.inspectedService == kind }, set: { presented in
            if !presented && model.inspectedService == kind { model.inspectedService = nil }
        }), arrowEdge: .leading) { serviceDetailPanel(kind) }
    }

    private func serviceDetailPanel(_ kind: ServiceKind) -> some View {
        let custom = kind == .custom
        let kinds = custom ? [.custom, .customDirect] : [kind]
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
