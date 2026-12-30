import SwiftUI

struct BypassPreview: View {
    let decision: ProxyBypassDecision?
    @Binding var address: String
    @FocusState private var focused: Bool

    private var result: (String, String, Color) {
        if address.isEmpty { return ("只在本机匹配，默认按 HTTPS 判断。", "info.circle", .supportingText) }
        switch decision {
        case let .direct(rule): return ("预计直连 · 命中 \(rule)", "checkmark.circle.fill", .green)
        case .proxy: return ("预计走代理 · 未命中跳过规则", "arrow.up.right.circle.fill", .accentColor)
        case .unknown: return ("有无法解析的规则，线路不确定", "questionmark.circle", .orange)
        case nil: return ("请输入有效的域名、IP 或 HTTP(S) 网址", "exclamationmark.circle", .orange)
        }
    }

    var body: some View {
        let (message, icon, color) = result
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionHeading(title: "规则试算", symbol: "arrow.triangle.swap")
                TextField("域名、IP 或网址", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onAppear { if !address.isEmpty { focused = true } }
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
                Text(message).font(.callout).lineLimit(2).truncationMode(.middle).help(message)
                    .foregroundStyle(address.isEmpty ? Color.supportingText : .primary)
            }
        }
        .padding(12).settingsSurface()
        .help("按当前浏览器规则估计线路，不发请求，也不保存试算地址。")
    }
}

struct BypassRules: View {
    enum Scope { case all, builtIn, custom }

    @ObservedObject var model: ProxyModel
    let decision: ProxyBypassDecision?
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
        let builtIn = model.builtInBypassCount
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionHeading(title: "跳过代理", symbol: "arrow.triangle.branch")
                    Spacer(minLength: 8)
                    Picker("规则来源", selection: $scope) {
                        Text("全部 \(model.preferences.bypassEntries.count)").tag(Scope.all)
                        Text("内置 \(builtIn)").tag(Scope.builtIn)
                        Text("自定义 \(model.preferences.bypassEntries.count - builtIn)").tag(Scope.custom)
                    }.labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TextField("添加域名或 IP，如 *.example.com", text: $model.newBypassEntry)
                            .textFieldStyle(.roundedBorder).onSubmit(addRules)
                            .accessibilityLabel("新跳过规则")
                        Button("添加", action: addRules)
                            .disabled(model.newBypassEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.disabled(model.isBusy)
                    Text("多个地址用逗号、分号或换行分隔。")
                        .font(.callout).foregroundStyle(Color.supportingText)
                }
                searchField(matches: items.count)
            }
            .padding(12)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            ruleList(items)
            if let removal {
                Divider()
                HStack(spacing: 8) {
                    Text("已删除 \(removal.entry)").lineLimit(1).truncationMode(.middle).help(removal.entry)
                    Spacer(minLength: 0)
                    Button("撤销删除") {
                        model.preferences.bypassEntries.insert(removal.entry, at: removal.index)
                        model.showStatus("已恢复 \(removal.entry)。")
                    }
                    .fixedSize()
                    .disabled(model.isBusy || model.preferences.bypassEntries != removal.remaining)
                }.font(.callout).padding(.horizontal, 14).padding(.vertical, 9)
            }
        }
        .frame(maxWidth: .infinity)
        .settingsSurface()
        .onChange(of: model.preferences.bypassEntries) { rules in
            if removal?.remaining != rules { removal = nil }
        }
    }

    private func searchField(matches: Int) -> some View {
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
                    .accessibilityLabel("当前显示 \(matches) 条")
                Button { model.bypassSearch = "" } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.borderless).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 5).frame(minHeight: 28)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            if searchFocused {
                RoundedRectangle(cornerRadius: 7).stroke(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private func ruleList(_ items: [String]) -> some View {
        let total = model.preferences.bypassEntries.count
        let rowHeight: CGFloat = 27
        return ScrollViewReader { scroll in
            func revealMatch(_ result: ProxyBypassDecision?) {
                guard case let .direct(rule) = result, items.contains(rule) else { return }
                DispatchQueue.main.async { scroll.scrollTo(rule, anchor: .center) }
            }
            return ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items, id: \.self) { entry in
                        rule(entry, matched: decision == .direct(rule: entry)).frame(height: rowHeight)
                            .overlay(alignment: .bottom) {
                                if entry != items.last { Divider() }
                            }
                    }
                }.padding(.horizontal, 12)
            }
            .id(scope)
            .id(model.bypassSearch)
            .onAppear { revealMatch(decision) }
            .onChange(of: decision, perform: revealMatch)
            .onChange(of: total) { [total] count in
                guard count > total, let last = model.preferences.bypassEntries.last else { return }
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
        .frame(maxWidth: .infinity, maxHeight: rowHeight * CGFloat(max(total, 4)))
    }

    private func addRules() {
        model.addBypassEntries()
        if model.newBypassEntry.isEmpty {
            scope = .all
            removal = nil
        }
    }

    private func rule(_ entry: String, matched: Bool) -> some View {
        let isBuiltIn = builtInBypassRules.contains(entry.lowercased())
        return HStack(spacing: 12) {
            Text(entry).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(entry)
            Spacer(minLength: 0)
            if matched {
                Label("命中", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium)).foregroundStyle(Color(nsColor: .linkColor)).fixedSize()
            }
            Text(isBuiltIn ? "内置" : "自定义")
                .font(.callout)
                .foregroundStyle(isBuiltIn ? Color.supportingText : Color(nsColor: .linkColor))
                .fixedSize()
                .help(isBuiltIn ? "软件默认提供的规则，也可以删除。" : "当前默认列表之外的规则，由用户添加或保留。")
            Button {
                guard let index = model.preferences.bypassEntries.firstIndex(of: entry) else { return }
                model.removeBypassEntry(entry)
                removal = (entry, index, model.preferences.bypassEntries)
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
