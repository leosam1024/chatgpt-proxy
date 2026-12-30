import Foundation

extension ProxyModel {
    var currentProxyIdentity: ProxyProbeIdentity {
        let port = Int(preferences.proxyPort).flatMap { (1...65535).contains($0) ? $0 : nil }
        return ProxyProbeIdentity(host: normalizedProxyHost(from: preferences.proxyHost), port: port)
    }

    /// 安装、探测与地址展示只用主机和端口，不把跳过规则带入显式代理请求。
    var endpointConfiguration: ProxyConfiguration? {
        let endpoint = currentProxyIdentity
        guard let host = endpoint.host, let port = endpoint.port else { return nil }
        return ProxyConfiguration(host: host, port: port, bypass: [])
    }

    func lockPort() {
        guard let configuration = validatedConfiguration() else { return }
        persistConfiguration(configuration, markAsManual: true)
        guard settingsStorageError == nil else { return }
        showStatus("已锁定端口，启动时不再自动探测或切换。")
    }

    func persistConfiguration(_ configuration: ProxyConfiguration, markAsManual: Bool) {
        var updated = preferences
        updated.proxyHost = configuration.host
        updated.proxyPort = String(configuration.port)
        updated.bypassEntries = configuration.bypass
        if markAsManual { updated.hasManuallySavedProxySettings = true }
        if updated != preferences { preferences = updated }
    }

    func validatedConfiguration() -> ProxyConfiguration? {
        let endpoint = currentProxyIdentity
        guard let host = endpoint.host else {
            showError("代理地址格式不正确。请填写主机名或 IP，例如 127.0.0.1。")
            return nil
        }
        guard let port = endpoint.port else {
            showError("代理端口必须是 1 到 65535 之间的数字。")
            return nil
        }
        guard preferences.bypassEntries.allSatisfy(isValidBypassEntry) else {
            showError("跳过代理规则包含无效字符，请删除空格、引号或等号。")
            return nil
        }
        return ProxyConfiguration(host: host, port: port, bypass: preferences.bypassEntries)
    }

    // MARK: - 跳过规则

    var builtInBypassCount: Int {
        preferences.bypassEntries.filter { builtInBypassRules.contains($0.lowercased()) }.count
    }

    var visibleBypassEntries: [String] {
        let query = bypassSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? preferences.bypassEntries : preferences.bypassEntries.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    func addBypassEntries() {
        let additions = normalizedEntries(from: newBypassEntry)
        guard !additions.isEmpty else { return }
        guard additions.allSatisfy(isValidBypassEntry) else {
            showError("跳过代理规则不能包含空格、引号、等号或控制字符。多个规则请用逗号、分号或换行分隔。")
            return
        }
        var seen = Set(preferences.bypassEntries.map { $0.lowercased() })
        let added = additions.filter { seen.insert($0.lowercased()).inserted }
        guard !added.isEmpty else {
            showStatus("这些规则已存在，无需重复添加。")
            return
        }
        preferences.bypassEntries += added
        guard settingsStorageError == nil else { return }
        newBypassEntry = ""
        bypassSearch = ""
        showStatus("已添加 \(added.count) 条跳过代理规则。重新启动 ChatGPT 后生效。")
    }

    func removeBypassEntry(_ entry: String) {
        preferences.bypassEntries.removeAll { $0 == entry }
        guard settingsStorageError == nil else { return }
        showStatus("已删除 \(entry)。重新启动 ChatGPT 后生效。")
    }
}
