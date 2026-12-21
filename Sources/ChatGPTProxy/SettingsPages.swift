import SwiftUI

private struct BypassPreview: View {
    let entries: [String]
    @State private var address = ""

    private var result: (String, String, Color) {
        if address.isEmpty { return ("只在本机匹配，默认按 HTTPS 判断。", "info.circle", .supportingText) }
        switch previewProxyBypass(address, entries: entries) {
        case let .direct(rule): return ("预计直连 · 命中 \(rule)", "checkmark.circle.fill", .green)
        case .proxy: return ("预计走代理 · 未命中跳过规则", "arrow.up.right.circle.fill", .accentColor)
        case .unknown: return ("有无法解析的规则，线路不确定", "questionmark.circle", .orange)
        case nil: return ("请输入有效的域名、IP 或 HTTP(S) 网址", "exclamationmark.circle", .orange)
        }
    }

    var body: some View {
        let (message, icon, color) = result
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "规则试算", symbol: "arrow.triangle.branch")
            HStack {
                TextField("域名、IP 或网址", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("试算跳过代理规则")
                    .onExitCommand { address = "" }
                if !address.isEmpty {
                    Button { address = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.borderless).accessibilityLabel("清空试算地址")
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
                Text(message).font(.callout).lineLimit(3).truncationMode(.middle).help(message)
                    .foregroundStyle(address.isEmpty ? Color.supportingText : .primary)
            }
        }.help("按当前浏览器规则估计线路，不发请求，也不保存试算地址。")
    }
}

struct BypassRules: View {
    enum Scope { case all, builtIn, custom }

    @ObservedObject var model: ProxyModel
    @State private var scope = Scope.all
    @FocusState private var searchFocused: Bool
    @State private var removal: (entry: String, index: Int, remaining: [String])?

    private var entries: [String] {
        model.visibleBypassEntries.filter { entry in
            switch scope {
            case .all: return true
            case .builtIn: return builtInBypassRules.contains(entry.lowercased())
            case .custom: return !builtInBypassRules.contains(entry.lowercased())
            }
        }
    }

    var body: some View {
        let items = entries
        return HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                filters(matches: items.count)
                Divider()
                ruleList(items)
                if let removal {
                    Divider()
                    HStack {
                        Text("已删除 \(removal.entry)").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("撤销删除") {
                            model.bypassEntries.insert(removal.entry, at: removal.index)
                            model.showStatus("已恢复 \(removal.entry)。")
                        }.disabled(model.isBusy || model.bypassEntries != removal.remaining)
                    }.font(.callout).padding(10)
                }
            }
            .settingsSurface()
            .onChange(of: model.bypassEntries) { rules in
                if removal?.remaining != rules { removal = nil }
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 16) {
                    SectionHeading(title: "添加规则", symbol: "plus.circle")
                    HStack {
                        TextField("例如 *.example.com", text: $model.newBypassEntry)
                            .textFieldStyle(.roundedBorder).onSubmit(addRules)
                            .accessibilityLabel("新跳过规则")
                        Button("添加", action: addRules)
                            .disabled(model.newBypassEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.disabled(model.isBusy)
                    Text("多个地址用逗号、分号或换行分隔。").font(.callout).foregroundStyle(Color.supportingText)
                    Divider()
                    BypassPreview(entries: model.bypassEntries)
                }.padding(16).settingsSurface()
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SectionHeading(title: "Codex .env", symbol: "arrow.triangle.2.circlepath")
                        Spacer()
                        Button("同步设置") { model.selectedPage = .tools }
                    }
                    Text(model.autoSyncCodexEnvironment ? "已开启自动同步，修改规则后更新 .env。" : "未开启自动同步，可在工具页手动更新。")
                        .font(.callout).foregroundStyle(Color.supportingText)
                    if model.environmentSyncFailed {
                        Label(model.environmentSyncStatus, systemImage: "exclamationmark.triangle")
                            .font(.callout).lineLimit(3).help(model.environmentSyncStatus)
                    }
                }.padding(16).settingsSurface()
            }
            .frame(width: 300)
        }
    }

    private func filters(matches: Int) -> some View {
        let total = model.bypassEntries.count
        let builtIn = model.builtInBypassCount
        return HStack(spacing: 12) {
            Picker("规则来源", selection: $scope) {
                Text("全部 \(total)").tag(Scope.all)
                Text("内置 \(builtIn)").tag(Scope.builtIn)
                Text("自定义 \(total - builtIn)").tag(Scope.custom)
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Button { searchFocused = true } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.supportingText)
                        .frame(width: 22, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command)
                .help("搜索规则（⌘F）").accessibilityLabel("聚焦搜索规则")
                TextField("搜索规则", text: $model.bypassSearch)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityLabel("搜索跳过代理规则")
                    .onExitCommand {
                        if model.bypassSearch.isEmpty { searchFocused = false }
                        else { model.bypassSearch = "" }
                    }
                if !model.bypassSearch.isEmpty {
                    Text("\(matches) 条").font(.callout).foregroundStyle(Color.supportingText).fixedSize()
                        .accessibilityLabel("匹配 \(matches) 条")
                    Button { model.bypassSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 22, height: 22).contentShape(Rectangle())
                    }.buttonStyle(.borderless).accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 5).frame(maxWidth: 240, minHeight: 28)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if searchFocused {
                    RoundedRectangle(cornerRadius: 7).stroke(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    private func ruleList(_ items: [String]) -> some View {
        let total = model.bypassEntries.count
        return GeometryReader { area in
            let rowHeight = min(34, max(25, floor(area.size.height / CGFloat(max(1, items.count)))))
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items, id: \.self) { entry in
                            rule(entry).frame(height: rowHeight)
                                .overlay(alignment: .bottom) {
                                    if entry != items.last { Divider() }
                                }
                        }
                    }.padding(.horizontal, 14)
                }
                .onChange(of: total) { [total] count in
                    guard count > total, let last = model.bypassEntries.last else { return }
                    let target = removal?.entry ?? last
                    DispatchQueue.main.async { scroll.scrollTo(target) }
                }
            }
            .overlay {
                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Color.supportingText)
                        Text(total == 0 ? "暂无跳过规则" : "没有匹配的规则").font(.headline)
                        if !model.bypassSearch.isEmpty || scope != .all {
                            Button("显示全部规则") { model.bypassSearch = ""; scope = .all }
                        }
                    }
                }
            }
        }
    }

    private func addRules() {
        model.addBypassEntries()
        if model.newBypassEntry.isEmpty {
            scope = .all
            removal = nil
        }
    }

    private func rule(_ entry: String) -> some View {
        let isBuiltIn = builtInBypassRules.contains(entry.lowercased())
        return HStack(spacing: 12) {
            Text(entry).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(entry)
            Spacer(minLength: 0)
            Text(isBuiltIn ? "内置" : "自定义")
                .font(.callout)
                .foregroundStyle(isBuiltIn ? Color.supportingText : Color(nsColor: .linkColor))
                .fixedSize()
                .help(isBuiltIn ? "软件默认提供的规则，也可以删除。" : "当前默认列表之外的规则，由用户添加或保留。")
            Button {
                guard let index = model.bypassEntries.firstIndex(of: entry) else { return }
                model.removeBypassEntry(entry)
                removal = (entry, index, model.bypassEntries)
            } label: {
                Image(systemName: "minus.circle").frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("删除 \(entry)")
            .accessibilityLabel("删除规则 \(entry)")
            .disabled(model.isBusy)
        }
    }
}
