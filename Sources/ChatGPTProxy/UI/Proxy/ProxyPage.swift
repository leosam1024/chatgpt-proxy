import SwiftUI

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
