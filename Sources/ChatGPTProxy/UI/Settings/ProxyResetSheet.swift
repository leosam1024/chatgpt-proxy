import SwiftUI

@MainActor
struct ProxyResetSheet: View {
    @ObservedObject var model: ProxyModel
    @State var plan: ProxyReset

    var body: some View {
        let updated = plan.result
        let changed = model.savedSettings != plan.original || model.settingsStorageError != nil
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("重置代理设置").font(.title2.bold())
                Text(atDefaults ? "代理地址、端口和跳过规则都已是默认值。" : "只重置勾选的项目。启动守护、保活和其他偏好保持不变。").note()
            }
            VStack(alignment: .leading, spacing: 12) {
                option("重置代理地址与端口", detail: endpointDetail, selected: $plan.resetEndpoint, available: !plan.endpointIsDefault)
                Divider()
                option("恢复内置跳过规则", detail: builtInDetail, selected: $plan.restoreBuiltIn, available: plan.builtIn != defaultBypassEntries)
                Divider()
                option("删除自定义跳过规则", detail: customDetail, selected: $plan.removeCustom, available: !plan.custom.isEmpty)
                if !plan.custom.isEmpty {
                    ScrollView {
                        Text(plan.custom.joined(separator: "\n"))
                            .font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: CGFloat(min(4, plan.custom.count)) * 17).padding(.leading, 21)
                }
            }
            .toggleStyle(.checkbox).padding(14).settingsSurface()
            if changed {
                InlineWarning(message: "配置已变更或不可用，请取消并重新检查配置。")
            } else if !atDefaults {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.hasConfigurationBackup ? "操作前用当前配置替换上次备份，可在「配置管理」中还原。" : "操作前自动备份当前配置，可在「配置管理」中还原。").note()
                    if plan.original.autoSyncCodexEnvironment == true {
                        Text("地址、端口或规则变更后，会自动同步到 Codex .env。").note()
                    }
                }
            }
            HStack {
                Spacer()
                Button(atDefaults ? "完成" : "取消") { model.pendingReset = nil }.keyboardShortcut(.cancelAction)
                if !atDefaults {
                    Button(confirmTitle, role: plan.removeCustom ? .destructive : nil) { model.resetProxy(plan) }
                        .buttonStyle(.borderedProminent).tint(plan.removeCustom ? .red : .accentColor)
                        .disabled(updated == plan.original || model.isBusy || changed)
                }
            }
        }
        .padding(22).frame(width: 440).background(Color(nsColor: .windowBackgroundColor))
    }

    private var atDefaults: Bool {
        plan.endpointIsDefault && plan.builtIn == defaultBypassEntries && plan.custom.isEmpty
    }

    private var confirmTitle: String {
        if !plan.removeCustom { return "备份并重置" }
        let action = plan.resetEndpoint || plan.restoreBuiltIn ? "重置并删除" : "备份并删除"
        return "\(action) \(plan.custom.count) 条规则"
    }

    @ViewBuilder
    private func option(_ title: String, detail: String, selected: Binding<Bool>, available: Bool) -> some View {
        if available {
            Toggle(isOn: selected) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.medium)
                    Text(detail).note()
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
        } else {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle").frame(width: 16).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(detail).note()
            }
        }
    }

    private var endpointDetail: String {
        let endpoint = "\(defaultProxyHost):\(defaultProxyPort)"
        if plan.endpointIsDefault { return "已使用 \(endpoint)，端口未锁定。" }
        let current = model.endpointConfiguration.map(proxyEndpoint(for:)) ?? "地址或端口无效"
        let address = current == endpoint ? "保留 \(endpoint)" : "\(current) → \(endpoint)"
        let unlock = plan.original.hasManuallySavedProxySettings ? "，解除端口锁定" : ""
        return "\(address)\(unlock)\n下次打开 ChatGPT Proxy 时自动探测端口。"
    }

    private var builtInDetail: String {
        if plan.builtIn == defaultBypassEntries { return "已包含全部 \(defaultBypassEntries.count) 条内置跳过规则。" }
        let existing = Set(plan.builtIn.map { $0.lowercased() })
        let missing = defaultBypassEntries.filter { !existing.contains($0) }
        if missing.isEmpty { return "按默认写法和顺序整理 \(defaultBypassEntries.count) 条内置规则。" }
        return "补回以下 \(missing.count) 条，恢复后共 \(defaultBypassEntries.count) 条：\n\(missing.joined(separator: "、 "))"
    }

    private var customDetail: String {
        if plan.custom.isEmpty { return "没有自定义跳过规则。" }
        let action = plan.removeCustom ? "将删除" : "默认保留"
        return "\(action)以下 \(plan.custom.count) 条规则" + (plan.custom.count > 4 ? "（滚动查看）：" : "：")
    }
}
