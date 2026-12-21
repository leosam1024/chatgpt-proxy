import SwiftUI
import AppKit

struct ConsistencyRow: Identifiable {
    let id: String
    let detail: String
}

func environmentComparison(_ contents: String, configuration: ProxyConfiguration) throws -> [ConsistencyRow] {
    var rows: [ConsistencyRow] = []
    let records = try dotenvRecords(contents)
    let expected = proxyVariables(configuration)
    var values: [String: [String]] = [:]
    for record in records {
        guard let key = record.key, proxyEnvironmentKeys.contains(key.lowercased()), let equal = record.text.firstIndex(of: "=") else { continue }
        let value = record.text[record.text.index(after: equal)...].trimmingCharacters(in: .whitespacesAndNewlines)
        values[key, default: []].append(value)
    }
    for (key, value) in expected {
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
    if let home = try? codexHomeURL(), let data = try? readRegularConfigurationFile(home.appendingPathComponent(".env")),
       let contents = String(data: data, encoding: .utf8), let comparison = try? environmentComparison(contents, configuration: configuration) {
        rows += comparison
    } else {
        rows.append(ConsistencyRow(id: "Codex .env", detail: "未知：缺失或无法解析"))
    }
    let apps = model.runningChatGPTApplications()
    if apps.isEmpty { rows.append(ConsistencyRow(id: "ChatGPT", detail: "未运行")) }
    for (index, app) in apps.enumerated() {
        let title = apps.count == 1 ? "ChatGPT" : "ChatGPT \(index + 1)"
        guard let arguments = processArguments(app.processIdentifier) else {
            rows.append(ConsistencyRow(id: title, detail: "未知：无法读取运行参数")); continue
        }
        for (flag, value) in [("proxy-server", "http=\(endpoint);https=\(endpoint)"), ("proxy-bypass-list", saved.bypassList.joined(separator: ";"))] {
            let matches = arguments.filter { $0.hasPrefix("--\(flag)=") }
            rows.append(ConsistencyRow(id: "\(title) · \(flag)", detail: matches.isEmpty ? "缺失：未显式设置" : matches == ["--\(flag)=\(value)"] ? "一致" : "冲突"))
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
