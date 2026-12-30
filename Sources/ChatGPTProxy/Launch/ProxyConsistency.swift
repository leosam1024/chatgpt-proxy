import Foundation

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
