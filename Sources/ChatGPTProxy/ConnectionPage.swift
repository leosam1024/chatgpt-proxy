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
    let select: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 2) {
                if state == .open {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                }
                Text(verbatim: String(port)).fontWeight(selected ? .semibold : .regular).monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(state == .closed || state == .checking ? Color.supportingText : .primary)
            .frame(width: port >= 10000 ? width + 9 : width, height: 29)
            .background {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                if state == .open { shape.fill(Color.green.opacity(0.14)) }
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
        .help(Text(verbatim: "\(port) · \(detail)。点击选择此端口。"))
        .accessibilityLabel(Text(verbatim: "端口 \(port)"))
        .accessibilityValue("\(state.label)\(selected ? "，已选择" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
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
    var connectionSummary: some View {
        let overview = model.serviceOverview
        let pending = overview.total - overview.failed - overview.reachable
        return HStack(spacing: 9) {
            if model.isAutomaticServiceCheck {
                ProgressView().controlSize(.small)
                Text(model.isCheckingExitIP ? "正在刷新服务和出口 IP…" : "正在刷新服务…")
                Button("取消") { model.cancelNetworkOperation(reportStatus: true) }
                    .controlSize(.small).accessibilityLabel("取消定时检测")
            } else if model.isProbingPorts || !model.checkingServices.isEmpty {
                Text(model.isProbingPorts ? "正在探测端口" : "正在检测服务").font(.headline)
            } else if pending == overview.total {
                Label("尚未检测服务", systemImage: "network").font(.headline)
            } else {
                Image(systemName: overview.failed > 0 ? "exclamationmark.triangle.fill" : pending > 0 ? "circle.dotted" : "checkmark.circle.fill")
                    .foregroundStyle(overview.failed > 0 ? Color.orange : pending > 0 ? Color.supportingText : .green)
                    .font(.title3).accessibilityHidden(true)
                Text("\(overview.reachable) / \(overview.total) 项服务可达").font(.headline).monospacedDigit()
                if overview.failed > 0 {
                    Text("\(overview.failed) 项连接失败").font(.callout)
                } else if pending > 0 {
                    Text("\(pending) 项待确认").font(.callout)
                }
                if let last = model.lastFullServiceCheck {
                    Text("上次全检 " + last.formatted(date: .omitted, time: .standard))
                        .font(.callout).monospacedDigit().foregroundStyle(Color.supportingText)
                }
            }
            Spacer()
            ConnectionDiagnostics(model: model)
        }.frame(minHeight: 28)
    }

    func connectionPage(size: CGSize) -> some View {
        let leftWidth = min(430, max(394, (size.width * 0.46).rounded()))
        return HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 14) {
                proxyFields
                proxyPorts(width: leftWidth)
                proxyAlertSettings
            }.frame(width: leftWidth)
            servicePanel(height: size.height)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var proxyFields: some View {
        let locked = model.hasManuallySavedProxySettings
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeading(title: "代理服务器", symbol: "server.rack")
                Spacer()
                if let port = model.currentProxyIdentity.port, model.portState(port) == .closed {
                    Text("当前端口未通过官网检测")
                        .font(.callout).foregroundStyle(Color.supportingText)
                        .help(model.portResults[port]?.summary ?? "")
                }
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("主机地址").font(.callout).foregroundStyle(Color.supportingText)
                    TextField("127.0.0.1", text: $model.proxyHost)
                        .help("留空使用 127.0.0.1").accessibilityLabel("代理主机地址")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("HTTP / Mixed 端口").font(.callout).foregroundStyle(Color.supportingText)
                    TextField("7890", text: Binding(get: { model.proxyPort }, set: { value in
                        if value.count <= 5 && value.allSatisfy({ $0.isASCII && $0.isNumber }) { model.proxyPort = value }
                    })).accessibilityLabel("HTTP 或 Mixed 代理端口")
                }.frame(width: 128)
            }.textFieldStyle(.roundedBorder)
            if normalizedProxyHost(from: model.proxyHost) == nil {
                InlineWarning(message: "只填主机名或 IP，协议和端口不用填在地址里。")
            } else if model.currentProxyIdentity.port == nil {
                InlineWarning(message: "请输入 1 到 65535 之间的端口。")
            }
            HStack(spacing: 7) {
                Label(locked ? "已锁定，启动时不探测端口" : "启动时探测，仅在当前端口不可用时切换", systemImage: locked ? "lock.fill" : "lock.open")
                    .font(.callout).foregroundStyle(Color.supportingText)
                Spacer(minLength: 0)
                Button(locked ? "解除锁定" : "锁定端口") {
                    if locked {
                        model.hasManuallySavedProxySettings = false
                        model.showStatus("下次启动时自动探测，当前端口不可用时才切换。")
                    } else { model.lockPort() }
                }.controlSize(.small)
            }
        }
        .disabled(model.isBusy)
        .padding(14).settingsSurface()
    }

    private func proxyPorts(width: CGFloat) -> some View {
        let groups = model.displayedProxyPortGroups
        let ports = groups.flatMap(\.ports)
        let results = ports.compactMap { model.portResults[$0] }
        let available = results.filter(\.isReachable).count
        let portWidth = floor((width - 28 - 94 - 5 * 4) / 5)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                SectionHeading(title: "常见代理端口", symbol: "point.3.connected.trianglepath.dotted")
                Spacer()
                if !model.isProbingPorts {
                    Text(results.isEmpty ? "尚未探测" : "可用 \(available) / \(results.count)")
                        .font(.callout).foregroundStyle(Color.supportingText)
                        .help("已检测 \(results.count) 个端口，共 \(ports.count) 个。绿色勾号表示能通过该端口访问官网。")
                }
                Button(model.isProbingPorts ? "探测中…" : "探测全部") {
                    model.startNetworkOperation { await model.probeCandidatePorts(isAutomatic: false) }
                }.disabled(model.isBusy).controlSize(.small)
                .help("通过各 HTTP / Mixed 端口检测官网，并刷新当前端口的服务结果。不自动切换端口。")
            }
            ForEach(groups) { group in
                Spacer(minLength: 9)
                HStack(spacing: 4) {
                    Text(group.name).font(.callout).frame(width: 94, alignment: .leading)
                    ForEach(group.ports, id: \.self) { port in
                        let state = model.portState(port)
                        PortButton(port: port, width: portWidth, state: state, selected: Int(model.proxyPort) == port,
                                   detail: model.isProbingPorts ? state.label : model.portResults[port]?.summary ?? state.label) {
                            model.proxyPort = String(port)
                        }.disabled(model.isBusy)
                    }
                }
            }
            Spacer(minLength: 4)
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).settingsSurface()
    }

    private var proxyAlertSettings: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionHeading(title: "代理异常与恢复通知", symbol: "bell")
                Spacer()
                Toggle("代理异常与恢复通知", isOn: $model.notifyProxyChanges)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(model.settingsStorageError != nil)
            }
            Text("官网连续 \(ProxyHealth.failureThreshold) 次连接失败时提醒，恢复后再通知一次。").font(.callout)
            if model.notifyProxyChanges && !notifications.authorized {
                HStack {
                    Text("未开启系统通知").font(.callout).foregroundStyle(Color.supportingText)
                    Spacer()
                    Button("授权") { notifications.requestAuthorization() }
                    Button("通知设置") { notifications.openNotificationSettings() }
                }.controlSize(.small)
            } else if model.notifyProxyChanges && model.proxyHealth.failures > 0 && model.serviceCheckInterval != .manual {
                InlineWarning(message: proxyAlertDetail)
            } else {
                Text(proxyAlertDetail)
                    .font(.callout)
                    .foregroundStyle(Color.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(14).settingsSurface()
    }

    private var proxyAlertDetail: String {
        if model.serviceCheckInterval == .manual { return "已选「仅手动」，收起后暂停检测。" }
        guard model.notifyProxyChanges else { return "开启后，收起到菜单栏仍\(model.serviceCheckInterval.title)检查官网。" }
        let failures = model.proxyHealth.failures
        if failures > 0 && failures < ProxyHealth.failureThreshold { return "连续失败 \(failures) / \(ProxyHealth.failureThreshold) 次" }
        if !notifications.proxyStatus.isEmpty { return notifications.proxyStatus }
        return "收起后\(model.serviceCheckInterval.title)仅检查官网。"
    }

    private func servicePanel(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                SectionHeading(title: "服务连通性", symbol: "waveform.path.ecg")
                Spacer(minLength: 0)
                Picker("定时检测", selection: $model.serviceCheckInterval) {
                    ForEach(ServiceCheckInterval.allCases, id: \.self) { interval in
                        Text(interval.title).tag(interval)
                    }
                }
                .pickerStyle(.menu).controlSize(.small).fixedSize()
                .disabled(model.settingsStorageError != nil)
                .help("定时检测服务并查询直连与代理出口 IP。收起后暂停出口查询。「仅手动」不影响启动前检查和未锁定的端口发现。")
                Button("检测全部") {
                    model.startNetworkOperation { await model.checkServices(ServiceKind.allCases) }
                }.disabled(model.isBusy).keyboardShortcut("r", modifiers: .command)
                .help("检测全部服务，不扫描端口（⌘R）")
            }
            .padding(.bottom, 12)
            ForEach([ServiceKind.website, .codex, .api], id: \.self) { kind in
                Divider()
                serviceRow(kind)
            }
            if model.customProviderBaseURL != nil {
                Divider()
                serviceRow(.custom)
            }
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "lock").accessibilityHidden(true)
                Text(model.serviceCheckInterval == .manual ? "仅检测网络，不发送密钥或调用模型。" : "定时检测含出口 IP，不发送密钥或调用模型。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout).foregroundStyle(Color.supportingText).padding(.top, 12)
            .help("出口 IP 查询服务可看到相应线路的公网 IP。收起到菜单栏后不再自动查询。")
        }.padding(14)
        .frame(maxWidth: .infinity, minHeight: min(height, 622), maxHeight: .infinity, alignment: .topLeading)
        .settingsSurface()
    }

    private func serviceRow(_ kind: ServiceKind) -> some View {
        let custom = kind == .custom
        let kinds = custom ? [.custom, .customDirect] : [kind]
        let title = custom ? "Codex · " + (model.provider?.name ?? "自定义 Provider") : kind.rawValue
        let url = model.serviceURL(kind) ?? ""
        let checking = kinds.contains { model.checkingServices.contains($0) }
        return VStack(alignment: .leading, spacing: 4) {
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
                Text(url).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(url)
                CopyAddressButton(value: url, label: "复制 \(title) 地址")
            }.font(.callout).foregroundStyle(Color.supportingText)

            if !custom {
                serviceDetail(kind)
            } else {
                let decision = model.customProviderBypassDecision
                Text(decision.routeSummary).font(.callout).lineLimit(2).truncationMode(.middle)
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
                }
            }
        }
        .padding(.vertical, 8)
        .frame(maxHeight: .infinity, alignment: .leading)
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
