import SwiftUI
import AppKit

func chatGPTProxyArguments(endpoint: String, bypass: [String]) -> [String] {
    ["--proxy-server=http=\(endpoint);https=\(endpoint)", "--proxy-bypass-list=\(bypass.joined(separator: ";"))"]
}

func proxyLaunchFlags(_ arguments: [String]) -> [String]? {
    if launchProxyArguments(arguments) == .unknown { return nil }
    var options = arguments.dropFirst().prefix { $0 != "--" }.makeIterator()
    var flags: [String] = []
    while let option = options.next() {
        if option == "--proxy-server" || option == "--proxy-bypass-list" {
            guard let value = options.next(), !value.hasPrefix("--") else { return nil }
            flags.append("\(option)=\(value)")
        } else if option.hasPrefix("--proxy-server=") || option.hasPrefix("--proxy-bypass-list=") {
            flags.append(option)
        }
    }
    return flags
}

enum ProxyApplicationState: String {
    case applied = "已应用"
    case pending = "需重启"
    case unknown = "未确认"

    init(arguments: [[String]?], endpoint: String, bypass: [String]) {
        let expected = chatGPTProxyArguments(endpoint: endpoint, bypass: bypass).sorted()
        if arguments.compactMap({ $0 }).contains(where: { $0.sorted() != expected }) {
            self = .pending
        } else {
            self = arguments.isEmpty || arguments.contains(nil) ? .unknown : .applied
        }
    }

    var symbol: String {
        switch self {
        case .applied: return "checkmark.circle"
        case .pending: return "arrow.clockwise.circle"
        case .unknown: return "questionmark.circle"
        }
    }
}

struct ConsistencyRow: Identifiable {
    let id: String
    let detail: String
}

func environmentComparison(_ contents: String, configuration: ProxyConfiguration) throws -> [ConsistencyRow] {
    var rows: [ConsistencyRow] = []
    let values = try parseDotenv(contents).proxyValues
    for (key, value) in proxyVariables(configuration) {
        let entries = values[key] ?? []
        let match = entries.count == 1 && (entries[0] == value || entries[0] == dotenvQuoted(value) || entries[0] == "'\(value)'")
        rows.append(ConsistencyRow(id: key, detail: entries.isEmpty ? "缺失" : entries.count > 1 ? "重复定义" : match ? "一致" : "冲突或格式无法确认"))
    }
    return rows
}

@MainActor
private func consistencyRows(model: ProxyModel) -> [ConsistencyRow] {
    let url = model.settingsFileURL
    guard let saved = try? readProxySettings(fileURL: url),
          let host = normalizedProxyHost(from: saved.proxyHost), let port = Int(saved.proxyPort), (1...65535).contains(port) else {
        return [ConsistencyRow(id: "保存配置", detail: "未知：配置缺失、无效或无法读取")]
    }
    let configuration = ProxyConfiguration(host: host, port: port, bypass: saved.bypassList)
    let endpoint = proxyEndpoint(for: configuration)
    var rows = [ConsistencyRow(id: "保存配置", detail: "\(endpoint)")]
    if let home = try? codexHomeURL(), let data = try? readCodexEnvironment(homeURL: home).data,
       let contents = configurationText(data), let comparison = try? environmentComparison(contents, configuration: configuration) {
        rows += comparison
    } else {
        rows.append(ConsistencyRow(id: "Codex .env", detail: "未知：缺失或无法解析"))
    }
    let apps = model.runningChatGPTApplications()
    if apps.isEmpty { rows.append(ConsistencyRow(id: "ChatGPT", detail: "未运行")) }
    for (index, app) in apps.enumerated() {
        let title = apps.count == 1 ? "ChatGPT" : "ChatGPT \(index + 1)"
        guard let flags = processArguments(app.processIdentifier).flatMap(proxyLaunchFlags) else {
            rows.append(ConsistencyRow(id: title, detail: "未知：无法确认运行参数")); continue
        }
        for expected in chatGPTProxyArguments(endpoint: endpoint, bypass: saved.bypassList) {
            let flag = expected.dropFirst(2).prefix { $0 != "=" }
            let matches = flags.filter { $0.hasPrefix("--\(flag)=") }
            rows.append(ConsistencyRow(id: "\(title) · \(flag)", detail: matches.isEmpty ? "缺失或未生效" : matches == [expected] ? "一致" : "冲突"))
        }
    }
    return rows
}

struct ProxyConsistencyView: View {
    let model: ProxyModel
    @State private var rows: [ConsistencyRow] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("配置检查").font(.headline)
                Spacer()
                Button("刷新") { rows = consistencyRows(model: model) }
            }
            Divider()
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.id).fontWeight(row.id == "保存配置" ? .semibold : .regular)
                    Spacer(minLength: 8)
                    if row.id != "保存配置" && row.detail != "未运行" {
                        let matches = row.detail == "一致"
                        Image(systemName: matches ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(matches ? .green : .orange).accessibilityHidden(true)
                    }
                    Text(row.detail).multilineTextAlignment(.trailing).textSelection(.enabled)
                }.font(.callout)
            }
            Divider()
            Text("只对照已保存的配置、Codex .env 和运行参数，不检测实际流量。")
                .font(.callout).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 418)
        .onAppear { rows = consistencyRows(model: model) }
    }
}
